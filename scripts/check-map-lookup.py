"""Induction checks for Map.get over the compiler's accepted core AST.

Run with python3 scripts/check-map-lookup.py after building bin/main.exe.
No postcondition, assumption or lemma from the input is used as evidence.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MARCH = os.environ.get("MARCH_BIN", ROOT / "_build/default/bin/main.exe")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def load(path, stdlib=False):
    args = [MARCH] + (["--stdlib-source"] if stdlib else [])
    doc = json.loads(subprocess.check_output(args + ["--emit-core-ast", path], text=True))
    require(doc["format_version"] == 3 and doc["verdict"] == "accept", doc["diagnostics"])
    return functions_of(doc, path, stdlib)


def functions_of(doc, path, stdlib):
    decls = doc["module"]["decls"]
    if stdlib and Path(path).name == "map.march":
        variants = {d["name"]["txt"]: {v["name"]["txt"]: len(v["args"])
                    for v in d["def"]["variants"]} for d in decls if d["kind"] == "DType"}
        require(variants["Map"] == {"HamtMap": 1} and variants["MapNode"] ==
                {"MapEmpty": 0, "MapLeaf": 3, "MapBucket": 2, "MapBranch": 2},
                "update the induction cases for the changed representation")
    functions = {}
    for decl in decls:
        if decl["kind"] == "DFn":
            fn = decl["fn"]
            name = fn["name"]["txt"]
            require(name not in functions, f"ambiguous definition of {name}")
            functions[name] = fn["clauses"]
    return functions


# Map calls these helpers of Hamt. Their bodies are read from Hamt's source and
# run under the names Map calls them by.
SHARED = ("hash_slot", "bitmap_has", "bitmap_rank")


def with_shared(functions, hamt):
    return {**functions, **{f"Hamt.{name}": hamt[name] for name in SHARED}}


def word(n):
    return f"(_ bv{n} 63)"


def app(op, *args):
    return f"({op} {' '.join(args)})"


def eq(x, y):
    return app("=", x, y)


def bit(x, i):
    return app(f"(_ extract {i} {i})", x)


def count(x, width):
    return app("bvadd", *(app("(_ zero_extend 62)", bit(x, i)) for i in range(width))) if width else word(0)


# The raw Hash result is any stable word, including negative words. Equal
# inputs have equal hashes by congruence. The converse is deliberately absent.
PRELUDE = """
(set-option :timeout 10000)
(define-sort W () (_ BitVec 63))
(declare-sort Key 0)
(declare-sort Value 0)
(declare-sort Child 0)
(declare-datatypes () ((Answer Miss (Hit (payload Value)))))
(declare-fun raw (Key) W)
(declare-fun lt (Key Key) Bool)
(declare-const q Key)
(declare-const k Key)
(declare-const left Key)
(declare-const right Key)
(declare-const val Value)
(declare-const answer Answer)
(declare-const suffix Answer)
(declare-const stored W)
(declare-const bitmap W)
(declare-const slot W)
(declare-const witness W)
(declare-fun position (W) W)
(declare-fun present (W) Bool)
(define-fun rank () W (position slot))
(define-fun occupied () Bool (present slot))
(declare-const level W)
(declare-const x W)
(declare-const y W)
(declare-const index W)
(declare-const length W)
(declare-const head Child)
(declare-fun rest (W) Child)
(declare-fun contents (W) Answer)
(define-fun masked ((x Key)) W ((_ zero_extend 33) ((_ extract 29 0) (raw x))))
(define-fun pop ((x W)) W %s)
""" % count("x", 63)


class Split(Exception):
    """Continue execution down both arms of a symbolic conditional."""


class Run:
    """Small, fail-closed evaluator for the pure fragment on the lookup path.

    Data spines are concrete constructors with symbolic fields. A recursive
    boundary is callable only through the current case's induction rule.
    """
    def __init__(self, functions, choices):
        self.functions = functions
        self.choices = iter(choices)
        self.path = []
        self.goals = []
        self.rules = {}

    def call(self, name, *args):
        if name in self.rules:
            return self.rules[name](*args)
        if name in self.functions:
            return self.body(name, *args)
        ops = {"==": "=", "<": "bvslt", "<=": "bvsle", ">=": "bvsge", "int_and": "bvand", "int_shr": "bvashr",
               "int_shl": "bvshl", "int_popcount": "pop", "hash": "raw",
               "+": "bvadd", "-": "bvsub", "*": "bvmul"}
        op = ops[name]
        result = app(op, *args)
        if name in ("+", "-", "*"):
            wide = lambda x: app("(_ sign_extend 63)", x)
            self.goals.append(eq(wide(result), app(op, *map(wide, args))))
        if name in ("int_shr", "int_shl"):
            self.goals.append(app("bvult", args[1], word(63)))
        return result

    def body(self, name, *args):
        clause, = self.functions[name]
        guard = clause["guard"]
        require(guard is None or (name in ("get", "raw_get") and guard["kind"] == "ECon"
                and guard["name"]["txt"] == "Hash"), f"unsupported guard in {name}")
        names = [(p["param"] if p["kind"] == "FPNamed" else p["pattern"])["name"]["txt"]
                 for p in clause["params"]]
        return self.eval(clause["body"], dict(zip(names, args, strict=True)))

    def eval(self, expr, env):
        kind = expr["kind"]
        if kind == "EVar":
            return env[expr["name"]["txt"]]
        if kind == "ELit":
            lit = expr["literal"]
            if lit["kind"] == "LitBool":
                return str(lit["value"]).lower()
            require(lit["kind"] == "LitInt", lit)
            return word(lit["value"])
        if kind == "ECon":
            name = expr["name"]["txt"]
            args = [self.eval(x, env) for x in expr["args"]]
            if name == "Some":
                return app("Hit", *args)
            return {"None": "Miss", "Nil": ("Nil",)}[name]
        if kind == "EApp":
            require(expr["fn"]["kind"] == "EVar", "unsupported callee")
            name = expr["fn"]["name"]["txt"]
            args = [self.eval(x, env) for x in expr["args"]]
            return env[name](*args) if name in env else self.call(name, *args)
        if kind == "ELam":
            names = [p["name"]["txt"] for p in expr["params"]]
            return lambda *args: self.eval(expr["body"], {**env, **dict(zip(names, args, strict=True))})
        if kind == "EBlock":
            *bindings, body = expr["exprs"]
            for stmt in bindings:
                require(stmt["kind"] == "ELet", "unexpected statement")
                b = stmt["binding"]
                env = {**env, **bind(b["pattern"], self.eval(b["expr"], env))}
            return self.eval(body, env)
        if kind == "EMatch":
            value = self.eval(expr["scrutinee"], env)
            for branch in expr["branches"]:
                pat = branch["pattern"]
                require(branch["guard"] is None and pat["kind"] == "PatCon", "unsupported match")
                if pat["name"]["txt"] == value[0]:
                    return self.eval(branch["body"], {**env, **bind(pat, value)})
            raise ValueError(f"unmatched constructor {value}")
        if kind == "EIf":
            cond = self.eval(expr["cond"], env)
            take = next(self.choices, None)
            if take is None:
                raise Split()
            self.path.append(cond if take else app("not", cond))
            return self.eval(expr["then_" if take else "else_"], env)
        raise ValueError(f"unsupported expression {kind}")


def bind(pattern, value):
    kind = pattern["kind"]
    if kind == "PatVar":
        return {pattern["name"]["txt"]: value}
    if kind == "PatWild":
        return {}
    require(kind in ("PatTuple", "PatCon"), kind)
    parts = pattern["elements"] if kind == "PatTuple" else pattern["args"]
    fields = value if kind == "PatTuple" else value[1:]
    result = {}
    for part, field in zip(parts, fields, strict=True):
        result.update(bind(part, field))
    return result


def cases(functions, proof):
    pending = [()]
    while pending:
        choices = pending.pop()
        run = Run(functions, choices)
        try:
            proof(run)
        except Split:
            pending.extend([choices + (True,), choices + (False,)])
            continue
        require(run.goals, "empty obligation")
        yield app("=>", app("and", "true", *run.path), app("and", *run.goals))


def verify(obligations, expected="unsat"):
    queries = [PRELUDE]
    for claim in obligations.values():
        queries.append(f"(push)\n(assert (not {claim}))\n(check-sat)\n(pop)")
    result = subprocess.run([os.getenv("MARCH_Z3", "z3"), "-in"], text=True,
                            input="\n".join(queries), capture_output=True, timeout=60)
    require(result.returncode == 0, result.stdout[:500] + result.stderr[:500])
    answers = result.stdout.splitlines()
    require(len(answers) == len(obligations), answers)
    for name, answer in zip(obligations, answers):
        require(answer == expected, f"{name}: expected {expected}, got {answer}")


HASH = "(masked q)"
ZERO = word(0)
ONE = word(1)
BITMAP = app("bvule", "bitmap", word(2**32 - 1))


def root(r):
    # The adapter made by get must implement equality for *any* two keys,
    # independently of the query it closes over. lt need only have equality
    # as its incomparability relation. No injectivity of Hash is required.
    def tree(node, key, h, cmp, level):
        require(node == ("root",), "get changed the root")
        r.goals.extend([eq(key, "q"), eq(h, HASH), eq(level, ZERO),
                        eq(r.call("cmp_eq", cmp, "left", "right"), eq("left", "right"))])
        return "answer"

    r.rules["node_get"] = tree
    cmp = lambda a: lambda b: app("lt", a, b)
    result = r.call("get", ("HamtMap", ("root",)), "q", cmp)
    r.goals.append(eq(result, "answer"))


def int_order(r):
    # Both the shipped comparator and the collision fixture must use
    # signed integer order, including on opposite sides of zero.
    for name in ("int_cmp", "before"):
        ab = r.call(name, "x")("y")
        ba = r.call(name, "y")("x")
        r.goals.extend([eq(ab, "(bvslt x y)"),
                        eq(app("not", app("or", ab, ba)), eq("x", "y"))])


def collision(r, pairs, expected):
    def tail(rest, key, equal):
        require(rest == ("remaining",) and equal is eq, "not the collision tail or changed equality")
        r.goals.append(eq(key, "q"))
        return "suffix"

    r.rules["coll_find"] = tail
    as_equality(r)
    r.goals.append(eq(r.body("coll_find", pairs, "q", eq), expected))


def nth(r):
    # For 0 <= index < length <= 32 only Cons is possible. The arbitrary
    # function rest models every child of the tail, in dense list order.
    def tail(xs, i):
        require(xs == ("remaining",), "not the child-list tail")
        r.goals.append(app("bvult", i, app("bvsub", "length", ONE)))
        return app("rest", i)

    r.rules["child_at"] = tail
    xs = ("Cons", "head", ("remaining",))
    actual = r.body("child_at", xs, "index")
    expected = app("ite", eq("index", ZERO), "head", app("rest", app("bvsub", "index", ONE)))
    r.goals.append(eq(actual, expected))


def bitmap(r, i):
    slot = word(i)
    here = eq(bit("bitmap", i), "#b1")
    rank = count("bitmap", i)
    r.goals.extend([
        eq(r.call("Hamt.bitmap_has", "bitmap", slot), here),
        eq(r.call("Hamt.bitmap_rank", "bitmap", slot), rank),
        app("=>", here, app("bvult", rank, count("bitmap", 32))),
    ])


def as_equality(r):
    # The node functions take the comparator and ask `cmp_eq` of it. Inside a
    # node proof the comparator is the marker `eq`: `cmp_eq` of it is
    # equality. That `cmp_eq` of the real comparator is equality is the
    # root proof's obligation.
    def cmp_eq(cmp, a, b):
        require(cmp is eq, "changed collision equality")
        return eq(a, b)

    r.rules["cmp_eq"] = cmp_eq


def node(r, entry, expected):
    as_equality(r)
    result = r.body("node_get", entry, "q", HASH, eq, "level")
    r.goals.append(eq(result, expected))


def bucket(r):
    # The abstract result is the first binding for q, computed ignoring
    # hashes. A nonempty answer implies q has the bucket's stored hash.
    def find(pairs, key, equal):
        require(equal is eq, "changed collision equality")
        r.goals.append(eq(key, "q"))
        return {("Nil",): "Miss", ("bucket",): "answer"}[pairs]

    r.rules["coll_find"] = find
    node(r, ("MapBucket", "stored", ("bucket",)), "answer")


def branch(r):
    # rank and occupied stand for the prefix count and bit at q's slot.
    # bitmap() proves this substitution for every possible slot. An occupied
    # bit makes the rank a valid index since length(children) = popcount.
    def has(b, i):
        r.goals.extend([eq(b, "bitmap"), eq(i, "slot")])
        return "occupied"

    def rank(b, i):
        r.goals.extend([eq(b, "bitmap"), eq(i, "slot")])
        return "rank"

    def select(children, i):
        require(children == ("children",), "changed child list")
        r.goals.extend(["occupied", eq(i, "rank")])
        return ("child", i)

    def child(entry, key, h, equal, level):
        require(entry[0] == "child" and equal is eq, "not a strict child or changed equality")
        r.goals.extend([eq(key, "q"), eq(h, HASH), eq(level, app("bvadd", "level", ONE))])
        return app("contents", entry[1])

    r.rules.update({"Hamt.bitmap_has": has, "Hamt.bitmap_rank": rank,
                    "child_at": select, "node_get": child})
    result = r.body("node_get", ("MapBranch", "bitmap", ("children",)), "q", HASH, eq, "level")
    # Soundness: a hit has an actual binding in an occupied child.
    # Completeness: an arbitrary child binding for q must be returned.
    r.goals.extend([
        app("=>", app("distinct", result, "Miss"),
            app("and", "occupied", eq("(contents rank)", result))),
        app("=>", "(and (present witness) (= (contents (position witness)) (Hit val)))",
            eq(result, "(Hit val)")),
    ])


def proofs(functions):
    claims = {}

    def prove(name, body, *premises):
        paths = list(cases(functions, body))
        claims[name] = app("=>", app("and", "true", *premises), app("and", *paths))

    prove("integer comparator", int_order)
    prove("Map.get hash, comparator and root",
          root, "(= (not (or (lt left right) (lt right left))) (= left right))")
    prove("collision empty", lambda r: collision(r, ("Nil",), "Miss"))
    prove("collision first match", lambda r: collision(
        r, ("Cons", ("k", "val"), ("remaining",)), "(ite (= k q) (Hit val) suffix)"))
    prove("dense child induction", nth, "(bvult index length)", f"(bvule length {word(32)})")
    for i in range(32):
        prove(f"bitmap slot {i}", lambda r: bitmap(r, i), BITMAP)
    prove("empty node", lambda r: node(r, ("MapEmpty",), "Miss"))
    prove("leaf binding", lambda r: node(
        r, ("MapLeaf", "(masked k)", "k", "val"), "(ite (= k q) (Hit val) Miss)"))
    prove("collision binding", bucket, f"(=> (distinct answer Miss) (= stored {HASH}))")
    # An arbitrary occupied child containing q must be at q's slice.
    # Neither the parent's answer nor existence of a binding is assumed.
    for depth in range(6):
        lo = 5 * depth
        slot = f"((_ zero_extend 58) ((_ extract {lo+4} {lo}) {HASH}))"
        prove(f"branch depth {depth}", branch, BITMAP, eq("level", word(depth)), eq("slot", slot),
              app("bvult", "witness", word(32)),
              "(=> (and (present witness) (distinct (contents (position witness)) Miss)) (= witness slot))")
    return claims


# Typecheck the controls together, then replace just ONE function per proof.
# A parse/type error, timeout, or unsupported term never counts as a rejection.
CONTROLS = [
    ("raw_get", "node_get(node, key, key_hash(key), cmp, 0)", "node_get(node, key, key_hash(key), cmp, 1)",
     "Map.get hash, comparator and root"),
    ("key_hash", "int_and(hash(k), 1073741823)", "int_and(hash(k), 1073741822)",
     "Map.get hash, comparator and root"),
    ("cmp_eq", "lt_ba(a)", "lt_ba(b)", "Map.get hash, comparator and root"),
    # `int_cmp` curries `int_lt` since the comparators were typed: the order
    # itself is in `int_lt`.
    ("int_lt", "fn int_lt(a : Int, b : Int) : Bool do a < b end",
     "fn int_lt(a : Int, b : Int) : Bool do a <= b end", "integer comparator"),
    ("coll_find", "      else coll_find(rest, key, cmp) end\n", "      else None end\n", "collision first match"),
    ("child_at", "child_at(t, n - 1)", "child_at(t, n)", "dense child induction"),
    # The hash and not the level: with a broken level the checker no longer
    # reads `raw_get` at all, and every law that names it (the merge laws, and
    # through them VectorClock's and CRDT's) is refused before the independent
    # check sees the mutant.  A wrong hash in the child keeps the walk's
    # metric and its equation.
    ("node_get", "node_get(child, key, h, cmp, level + 1)",
     "node_get(child, key, h + 1, cmp, level + 1)", "branch depth 0"),
]


# The same for the helpers in Hamt.
HAMT_CONTROLS = [
    ("hash_slot", "int_shr(h, level * 5)", "int_shr(h, level * 4)", "branch depth 1"),
    ("bitmap_rank", "int_shl(1, idx) - 1", "int_shl(1, idx) - 0", "bitmap slot 0"),
]


def broken_hamt(source):
    text = source.read_text()
    for name, old, new, _ in HAMT_CONTROLS:
        require(text.count(old) == 1, f"expected one mutation site in {name}")
        text = text.replace(old, new)
    # Hamt's own laws, all at the end of the module, already reject the
    # broken bodies. Drop them so the independent check gets to see one.
    laws = text.index("  @[lemma]")
    text = text[:laws] + "end\n"
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / source.name
        path.write_text(text)
        return load(path, stdlib=True)


def controls(source, functions, hamt_source):
    text = source.read_text()
    for name, old, new, _ in CONTROLS:
        require(text.count(old) == 1, f"expected one mutation site in {name}")
        text = text.replace(old, new)
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / source.name
        path.write_text(text)
        # Four of Map's own laws reject the mutants before the independent
        # check runs: the three root argument laws catch the mutated hash and
        # starting depth, and `insert_then_get` catches the bucket search
        # that stops at the first entry.  Require exactly those, and read the
        # mutated functions from the typed module the compiler still emits.
        # (Until 2027-01-01 this deleted the three root laws from the copy and
        # cut the file before the merge laws.  VectorClock's and CRDT's laws
        # call lemmas of that section now, so a cut copy no longer checks.)
        roots = ("get_root_arguments", "insert_root_arguments", "remove_root_arguments")
        result = subprocess.run([MARCH, "--stdlib-source", "--emit-core-ast", path],
                                capture_output=True, text=True)
        doc = json.loads(result.stdout)
        errors = [d for d in doc["diagnostics"] if d["severity"] == "error"]
        expected = {("lemma_unproved",
                     f"cannot prove lemma `{name}` by symbolic evaluation: wrong boundary arguments")
                    for name in roots}
        bucket = "refinement violation: the lemma `insert_then_get` does not satisfy the goal"
        seen = {(d["code"], bucket if d["message"].startswith(bucket) else d["message"]) for d in errors}
        require(result.returncode == 1 and doc["format_version"] == 3 and doc["verdict"] == "reject"
                and len(errors) == len(roots) + 1
                and seen == expected | {("refinement_violated", bucket)}, errors)
        changed = functions_of(doc, path, True)
    failures = {}
    for name, _, _, claim in CONTROLS:
        failures[f"{name} / {claim}"] = proofs({**functions, name: changed[name]})[claim]
    changed = broken_hamt(hamt_source)
    for name, _, _, claim in HAMT_CONTROLS:
        failures[f"Hamt.{name} / {claim}"] = proofs({**functions, f"Hamt.{name}": changed[name]})[claim]
    verify(failures, expected="sat")
    print(f"Map.get: found {len(failures)} mutation counterexamples.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mutations", action="store_true", help="also require counterexamples for broken code")
    args = parser.parse_args()
    source = ROOT / "stdlib/map.march"
    hamt_source = ROOT / "stdlib/hamt.march"
    functions = with_shared(load(source, stdlib=True), load(hamt_source, stdlib=True))
    functions["before"] = load(ROOT / "test/refine/quantifiers/hamt_collision.march")["before"]
    obligations = proofs(functions)
    verify(obligations)
    print(f"Map.get: proved {len(obligations)} obligations.")
    if args.mutations:
        controls(source, functions, hamt_source)


if __name__ == "__main__":
    main()

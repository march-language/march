"""Check public operation laws by symbolic evaluation of typed March core.

Each call is a request with a fresh, arbitrary reply. This is an open
semantics: we prove the wrapper's behaviour for *every* interpretation of
its dependencies, without assuming their contracts. A non-returning
request stops the trace. See stdlib/laws/README.md for the statement format.
"""
import json
from pathlib import Path


LAWS = Path(__file__).resolve().parents[1] / "stdlib" / "laws"


class Unsupported(ValueError):
    """This core term has no operation semantics here."""


class Mismatch(ValueError):
    """The supported implementation disagrees with a law."""


def require(test, message):
    if not test:
        raise Unsupported(message)


def name(node):
    return node["name"]["txt"]


def literal(node):
    lit = node["literal"]
    require(lit["kind"] in ("LitString", "LitBool", "LitInt", "LitFloat"), lit["kind"])
    value = lit["value"]
    if lit["kind"] == "LitFloat":
        require(isinstance(value, (int, float)), "non-finite float")
        value = float(value)
    return json.dumps(value, ensure_ascii=False, allow_nan=False)


def pattern(p, env):
    kind = p["kind"]
    if kind == "PatVar":
        key = name(p)
        require(key not in env, "shadowed pattern variable")
        env[key] = key
        return key
    if kind == "PatWild":
        return "_"
    if kind == "PatLit":
        return literal(p)
    if kind == "PatCon":
        return constructor(name(p), [pattern(a, env) for a in p["args"]])
    if kind == "PatTuple":
        return group([pattern(a, env) for a in p["elements"]])
    raise Unsupported(kind)


def group(values):
    return "(" + ",".join(values) + ")"


def constructor(tag, values):
    return tag + (group(values) if values else "")


class Trace:
    def __init__(self, next_reply=0):
        self.next_reply = next_reply
        self.steps = []

    def request(self, op, args):
        reply = f"${self.next_reply}"
        self.next_reply += 1
        self.steps.append(f"{reply}={op}{group(args)}")
        return reply

    def value(self, x, env, tail=False):
        kind = x["kind"]
        short = (kind == "EApp" and x["fn"]["kind"] == "EVar"
                 and name(x["fn"]) in ("&&", "||"))
        if not tail and (short or kind in ("EIf", "EMatch", "ELetQ")):
            # A branch in value position is executed once before any later
            # requests, even if its value is discarded or referenced twice.
            plan = self.fork(x, env)
            reply = f"${self.next_reply}"
            self.next_reply += 1
            self.steps.append(f"{reply}=[{plan}]")
            return reply
        if kind == "ELit":
            return literal(x)
        if kind == "EVar":
            key = name(x)
            return env.get(key, "@" + key)
        if kind == "EField":
            return self.value(x["target"], env) + "." + x["field"]["txt"]
        if short:
            left, right = x["args"]
            condition = self.value(left, env)
            other = self.fork(right, env)
            yes, no = (other, "false") if name(x["fn"]) == "&&" else ("true", other)
            return self.choice(condition, [("true", yes), ("false", no)])
        if kind == "EApp":
            callee = self.value(x["fn"], env)
            return self.request(callee, [self.value(a, env) for a in x["args"]])
        if kind in ("ECon", "EAtom"):
            tag = name(x) if kind == "ECon" else ":" + x["atom"]
            return constructor(tag, [self.value(a, env) for a in x["args"]])
        if kind == "ETuple":
            return group([self.value(a, env) for a in x["elements"]])
        if kind in ("ERecord", "ERecordUpdate"):
            base = self.value(x["base"], env) + " with " if kind == "ERecordUpdate" else ""
            fields = [f["name"]["txt"] + "=" + self.value(f["value"], env) for f in x["fields"]]
            return "{" + base + ",".join(sorted(fields)) + "}"
        if kind == "ELam":
            local = env.copy()
            args = [name(p) for p in x["params"]]
            require(len(set(args)) == len(args) and not set(args).intersection(env), "shadowed lambda")
            local.update({a: a for a in args})
            return "fn" + group(args) + "[" + self.fork(x["body"], local) + "]"
        if kind == "EBlock":
            *stmts, last = x["exprs"]
            local = env.copy()
            for stmt in stmts:
                if stmt["kind"] == "ELet":
                    b = stmt["binding"]
                    value = self.value(b["expr"], local)
                    pat = b["pattern"]
                    require(pat["kind"] in ("PatVar", "PatWild"), "destructuring let")
                    if pat["kind"] == "PatVar":
                        require(name(pat) not in local, "shadowed let")
                        local[name(pat)] = value
                else:
                    self.value(stmt, local)
            return self.value(last, local, tail)
        if kind == "EIf":
            cond = self.value(x["cond"], env)
            return self.choice(cond, [("true", self.fork(x["then_"], env)),
                                      ("false", self.fork(x["else_"], env))])
        if kind == "EMatch":
            subject = self.value(x["scrutinee"], env)
            arms = []
            for branch in x["branches"]:
                require(branch["guard"] is None, "guarded branch")
                local = env.copy()
                pat = pattern(branch["pattern"], local)
                arms.append((pat, self.fork(branch["body"], local)))
            return self.choice(subject, arms)
        if kind == "ELetQ":
            subject = self.value(x["value"], env)
            local = env.copy()
            pat = pattern(x["pattern"], local)
            return self.choice(subject, [(f"Ok({pat})", self.fork(x["cont"], local)),
                                         ("Err(_)", subject)])
        raise Unsupported(kind)

    def choice(self, subject, arms):
        return "case " + subject + " [" + " | ".join(f"{p} -> {r}" for p, r in arms) + "]"

    def fork(self, expr, env):
        return Trace(self.next_reply).run(expr, env)

    def run(self, expr, env):
        result = self.value(expr, env, tail=True)
        return "; ".join(self.steps + [result])


def statement(row):
    clauses = row["core"]["clauses"]
    require(len(clauses) == 1 and clauses[0]["guard"] is None, "guard or multiple clauses")
    clause = clauses[0]
    env = {}
    for p in clause["params"]:
        if p["kind"] == "FPPat":
            require(p["pattern"]["kind"] == "PatVar", "pattern parameter")
            pattern(p["pattern"], env)
        else:
            require(p["kind"] == "FPNamed", "unknown parameter")
            key = name(p["param"])
            require(key not in env, "duplicate parameter")
            env[key] = key
    return group(env) + " => " + Trace().run(clause["body"], env)


# ABI laws. These tables describe the public argument roles independently
# of the implementation. In particular, folds put the seed before the array.
def vector_laws():
    for width in ("f32x4", "f64x2", "i32x4", "i64x2", "u8x16"):
        lanes = int(width.split("x")[1])
        shapes = {
            "v": "splat not any all first_set",
            ",".join(f"v{i}" for i in range(lanes)): "make",
            "v,i": "extract", "v,i,x": "replace", "arr,i": "load",
            "arr,i,v": "store", "a,b": "eq lt gt and or xor", "mask,a,b": "select",
        }
        if width != "u8x16":
            shapes["a,b"] += " add sub mul min max"
            shapes["v"] += " sum hmin hmax"
            if width.startswith("f"):
                shapes["a,b"] += " div"
                shapes["v"] += " sqrt"
                shapes["a,b,c"] = "fma"
            else:
                shapes["v,n"] = "shl shr"
        for params, ops in shapes.items():
            for op in ops.split():
                yield ("Simd", f"{op}_{width}"), forward(params, f"simd_{width}_{op}")
    for width in ("int", "float", "f32", "i32", "u8"):
        shapes = {"n,fill": "make", "arr": "length sum sort to_list", "lst": "from_list",
                  "arr,i": "get", "arr,i,v": "set", "arr,f": "map", "arr1,arr2,f": "map2"}
        for params, ops in shapes.items():
            for op in ops.split():
                yield ("NativeArray", f"{op}_{width}"), forward(params, f"native_{width}_arr_{op}")
        yield ("NativeArray", f"fold_{width}"), forward("arr,acc,f", f"native_{width}_arr_fold", "acc,arr,f")
    yield ("NativeArray", "to_float_arr"), forward("arr", "native_int_arr_to_float_arr")
    for pair in "float_to_f32 f32_to_float int_to_i32 i32_to_int int_to_u8 u8_to_int i32_to_f32 u8_to_f32".split():
        yield ("NativeArray", pair + "_arr"), forward("arr", f"native_{pair}_arr")


def forward(params, op, args=None):
    return f"({params}) => $0=@{op}({params if args is None else args}); $0"


def authorized(params, op, args, checks, unit=False):
    """On each denial propagate the same error without issuing later requests."""
    i = len(checks)
    result = "()" if unit else f"${i}"
    plan = f"${i}=@{op}({args}); Ok({result})"
    for j in reversed(range(i)):
        cap, target = checks[j].split(":", 1)
        plan = (f'${j}=@Authority.check("{cap}",{target}); '
                f'case ${j} [Ok(_) -> {plan} | Err(_) -> ${j}]')
    return f"({params}) => {plan}"


def declarations(directory=LAWS):
    yield from vector_laws()
    for path in sorted(directory.glob("*.laws")):
        for i, line in enumerate(path.read_text().splitlines(), 1):
            if not line or line.startswith("#"):
                continue
            signature, sep, body = line.partition(" => ")
            require(sep and "(" in signature and signature.endswith(")"), f"{path}:{i}")
            qualified, params = signature[:-1].split("(", 1)
            module, fn = qualified.rsplit(".", 1)
            if body.startswith("via "):
                op = body[4:]
                body = forward(params, op)
            elif body.startswith("allow "):
                _, *checks, call = body.split()
                unit = call.endswith("!")
                op, args = call.rstrip("!")[:-1].split("(", 1)
                require(checks and call.rstrip("!").endswith(")"), f"{path}:{i}")
                body = authorized(params, op, args, checks, unit)
            else:
                body = f"({params}) => {body}"
            yield (module, fn), body


def contracts():
    result = {}
    for key, claim in declarations():
        require(key not in result, f"duplicate operation law for {key}")
        result[key] = claim
    return result


def prove(row, expected):
    key = f"{row['module']}.{row['fn']}"
    try:
        actual = statement(row)
    except Unsupported as error:
        raise Unsupported(f"{key} cannot be checked: {error}") from error
    if actual != expected:
        raise Mismatch(f"{key} violates its operation law\nexpected {expected}\nobserved {actual}")

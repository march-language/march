"""Check the native and interpreter word model of Map and Set bitmap helpers."""

import os
import re
import subprocess
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
HELPERS = {
    "bitmap_has": "int_and(int_shr(bitmap, idx), 1) == 1",
    "bitmap_set": "int_or(bitmap, int_shl(1, idx))",
    "bitmap_clear": "int_and(bitmap, int_not(int_shl(1, idx)))",
    "bitmap_rank": "int_popcount(int_and(bitmap, int_shl(1, idx) - 1))",
}


def check_source():
    sources = [
        ROOT / "stdlib/map.march",
        ROOT / "stdlib/set.march",
        ROOT / "test/refine/quantifiers/hamt_bitmap_bridge.march",
    ]
    for path in sources:
        source = path.read_text()
        for name, body in HELPERS.items():
            match = re.search(rf"\bp?fn {name}\(bitmap, idx\) do\s*([^\n]+)\n\s*end", source)
            if not match or match[1].strip() != body:
                raise SystemExit(f"{path}: {name} changed. Review its word model before reusing these proofs.")


def check(queries, expected):
    solver = os.getenv("MARCH_Z3", "z3")
    result = subprocess.run(
        [solver, "-in"], input=queries, text=True, capture_output=True, timeout=30, check=True
    )
    answers = result.stdout.splitlines()
    if answers != expected:
        raise SystemExit(f"Unexpected bitmap proof results: {answers}")


def check_words():
    check(
        """(set-logic QF_BV)
(set-option :rlimit 3000000)
(define-sort Word () (_ BitVec 63))
(define-fun slot ((i Word)) Bool (bvule i (_ bv31 63)))
(define-fun mask ((i Word)) Word (bvshl (_ bv1 63) i))
(define-fun has ((b Word) (i Word)) Bool
  (= (bvand (bvashr b i) (_ bv1 63)) (_ bv1 63)))
(define-fun put ((b Word) (i Word)) Word (bvor b (mask i)))
(define-fun clear ((b Word) (i Word)) Word (bvand b (bvnot (mask i))))
(define-fun lower ((b Word) (j Word)) Word
  (bvand b (bvsub (mask j) (_ bv1 63))))
(declare-const b Word)
(declare-const i Word)
(declare-const j Word)
(assert (bvule b (_ bv4294967295 63)))
(assert (slot i))

; Insertion sets the requested bit.
(push)
(assert (not (has (put b i) i)))
(check-sat)
(pop)

; All other slots retain their old membership.
(push)
(assert (and (slot j) (distinct i j)))
(assert (not (= (has (put b i) j) (has b j))))
(check-sat)
(pop)

; The rank prefix gains the inserted bit exactly when it lies below j.
(push)
(assert (bvule j (_ bv32 63)))
(assert (not (= (lower (put b i) j)
  (ite (bvult i j) (put (lower b j) i) (lower b j)))))
(check-sat)
(pop)

; The prefix ending at 32 covers the whole bitmap.
(push)
(assert (not (= (lower b (_ bv32 63)) b)))
(check-sat)
(pop)

; Deletion clears the requested bit and preserves every other bit.
(push)
(assert (slot j))
(assert (not (= (has (clear b i) j) (and (distinct i j) (has b j)))))
(check-sat)
(pop)

; The rank prefix loses the deleted bit exactly when it lies below j.
(push)
(assert (bvule j (_ bv32 63)))
(assert (not (= (lower (clear b i) j)
  (ite (bvult i j) (clear (lower b j) i) (lower b j)))))
(check-sat)
(pop)

; Both edits stay in the bitmap domain, as does a rank prefix.
(push)
(assert (bvule j (_ bv32 63)))
(assert (or (bvugt (put b i) (_ bv4294967295 63))
            (bvugt (clear b i) (_ bv4294967295 63))
            (bvugt (lower b j) (_ bv4294967295 63))))
(check-sat)
(pop)

; A mask using the slot bit alone includes slot 31, unlike its prefix.
(push)
(assert (= b (_ bv2147483648 63)))
(assert (= i (_ bv31 63)))
(assert (distinct (bvand b (mask i)) (lower b i)))
(check-sat)
(pop)
""",
        ["unsat"] * 7 + ["sat"],
    )


def check_native_width():
    # LLVM lowers operations to i64. March observes a sign-extended Int63,
    # and ctpop masks off the extra sign bit. The HAMT inputs are low words.
    check(
        """(set-logic QF_BV)
(set-option :rlimit 3000000)
(declare-const b (_ BitVec 63))
(declare-const i (_ BitVec 63))
(declare-const j (_ BitVec 63))
(assert (bvule b (_ bv4294967295 63)))
(assert (bvule i (_ bv31 63)))
(assert (bvule j (_ bv32 63)))
(define-fun widen ((w (_ BitVec 63))) (_ BitVec 64) ((_ sign_extend 1) w))
(define-fun mask63 ((k (_ BitVec 63))) (_ BitVec 63) (bvshl (_ bv1 63) k))
(define-fun mask64 ((k (_ BitVec 63))) (_ BitVec 64) (bvshl (_ bv1 64) (widen k)))
(define-fun lower63 () (_ BitVec 63) (bvand b (bvsub (mask63 j) (_ bv1 63))))
(define-fun lower64 () (_ BitVec 64) (bvand (widen b) (bvsub (mask64 j) (_ bv1 64))))
(assert (not (and
  (= (bvand (bvashr (widen b) (widen i)) (_ bv1 64))
     (widen (bvand (bvashr b i) (_ bv1 63))))
  (= (bvor (widen b) (mask64 i)) (widen (bvor b (mask63 i))))
  (= (bvand (widen b) (bvnot (mask64 i))) (widen (bvand b (bvnot (mask63 i)))))
  (= (bvand lower64 (_ bv9223372036854775807 64)) (widen lower63))
  (bvule lower63 (_ bv4294967295 63)))))
(check-sat)
""",
        ["unsat"],
    )


def check_popcount():
    # Use a separate query for each slot, so the bit extraction simplifies
    # before the solver proves the integer sum identity.
    bits = " ".join(f"(ite (= ((_ extract {i} {i}) b) #b1) 1 0)" for i in range(32))
    queries = []
    for i in range(32):
        queries.append(
            f"""(reset)
(set-logic ALL)
(set-option :rlimit 3000000)
(declare-const b (_ BitVec 63))
(define-fun count ((b (_ BitVec 63))) Int (+ {bits}))
(define-fun had-bit () Bool (= ((_ extract {i} {i}) b) #b1))
(assert (not (and
  (= (count (bvor b (_ bv{1 << i} 63))) (+ (count b) (ite had-bit 0 1)))
  (= (count (bvand b (bvnot (_ bv{1 << i} 63)))) (- (count b) (ite had-bit 1 0))))))
(check-sat)"""
        )
    check("\n".join(queries) + "\n", ["unsat"] * 32)


if __name__ == "__main__":
    check_source()
    check_words()
    check_native_width()
    check_popcount()
    print("Proved 40 bitmap model obligations and found the wrong-mask witness.")

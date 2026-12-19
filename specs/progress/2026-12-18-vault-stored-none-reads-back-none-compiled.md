# `[P1]` Vault: a stored `None` reads back as `None` compiled, `Some(None)` interpreted (2026-12-18)

**Fixed (2026-12-19).** The runtime gained `march_vault_get_found` and
`march_vault_ns_get_found` (`runtime/march_extras.c`): the same read, plus a
presence flag written under the same shard lock (`vault_get_in`). Where the
call site boxes the `Option` (`opt_boxed_at_call_site`), the `vault_get` and
`vault_ns_get` arms now call the `_found` twin through `emit_vault_read`
(`lib/tir/llvm_emit.ml`) and build the boxed answer from presence with
`emit_boxed_option`, as RingBuf's readers do. Every niche call site keeps its
IR. `march_vault_update` asks for presence the same way, so `Vault.update`
now applies `f` to a stored `None`/`Dot` (it skipped them before, compiled).
`Vault.has` and `Vault.all` are built on `get` and were fixed with it.
Checked as stored values: `None`, `()`, `false`, `Dot`, an all-nullary enum,
`0`. `()` and `false` were already right (their uniform word is not null).
Not affected: the JS target has no Vault; the WASM runtime traps on every
Vault op (a trap stub for the new symbol was added).

The all-nullary enum found a second, separate bug, fixed in the same PR:
`specs/progress/2026-12-19-escape-stack-value-stored-in-vault.md`.

The compiled `vault_ns_get` builtin arm and `march_vault_ns_get_found` have no
test that reaches them (the builtin is `stdlib_internal` and unused); filed as
`specs/todos/2026-12-19-vault-ns-get-builtin-untested.md`. Edge noted by review,
no action: a `push_capped` key always reports `found = 1`, even if its ring
were empty; unreachable today because a push with `max >= 1` leaves at least
one element. If `max = 0` is ever allowed, check the interpreter agrees.

Pinned by `test/native/vault_null_values.march`, run compiled and
interpreted against one `.expected` (rules in `test/dune`).

Found by the final review of the 2026-12-17 stdlib-fuzz fix PR. Compiled only: the interpreter is
right.

```march
mod Main do
  needs IO.Console
  needs IO.Mut

  fn show(o : Option(Option(Int))) : String do
    match o do
      Some(Some(n)) -> "Some(Some(" ++ int_to_string(n) ++ "))"
      Some(None) -> "Some(None)"
      None -> "None"
    end
  end

  fn main() do
    match Vault.new("t") do
      Ok(v) ->
        let n : Option(Int) = None
        Vault.set(v, "a", n)
        Vault.set(v, "b", Some(4))
        println("a " ++ show(Vault.get(v, "a")))
        println("b " ++ show(Vault.get(v, "b")))
        println("c " ++ show(Vault.get(v, "c")))
      Err(_) -> println("no vault")
    end
  end
end
```

Re-run 2026-12-18 at 3494c1414 (plus the fix-wave edits), interpreted:

```
a Some(None)
b Some(Some(4))
c None
```

compiled (`--compile`):

```
a None
b Some(Some(4))
c None
```

Cause: `march_vault_get` returns the niche word (`None` = null, `Some(v)` = `v`), and
`emit_vault_opt_reencode` (`lib/tir/llvm_emit.ml`) boxes it at a call site whose `Option` is boxed
by testing that word for null. A stored `None` is itself null, so it cannot be told from an absent
key. `specs/progress/2026-08-20-nested-option-vault-boxed-niche-mismatch.md` called this inherent;
it is not.

Fix: what the 2026-12-17 RingBuf fix did for the same ambiguity. Ask the runtime for presence first
(RingBuf: `ring_buf_has(rb, i)`; Vault: a key-presence query, as `Vault.has` already answers in
`stdlib/vault.march`) and build the boxed answer from that with `emit_boxed_option`, at the same
call sites `emit_vault_opt_reencode` handles (`march_vault_get`, `march_vault_ns_get`). Pin it with
a `test/native/` fixture run compiled and interpreted against one `.expected`.

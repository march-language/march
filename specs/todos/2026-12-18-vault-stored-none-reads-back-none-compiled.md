# `[P1]` Vault: a stored `None` reads back as `None` compiled, `Some(None)` interpreted (2026-12-18)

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

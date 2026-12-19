# `[P1]` Escape analysis stack-promoted a value that a Vault then kept (2026-12-19)

Found while fixing `specs/progress/2026-12-18-vault-stored-none-reads-back-none-compiled.md`.
Compiled only.

```march
type Color = Red | Green | Blue
fn main() do
  let vc : Vault(Color) = Authority.must(Vault.new("c"))
  Vault.set(vc, "x", Blue)
  Vault.drop(vc, "x")      -- abort: "pointer being freed was not allocated"
  ...
```

`Blue` in `main` was an `EStackAlloc` (rc 0). `march_vault_set` took its own
reference to the stack cell (rc 1) and kept the address; the reap after the
drop handed it back in a `List(Color)` whose drop glue freed it. Any boxed
constructor value built in one function and handed through a March function
into `vault_set` had the same shape; it also left a dangling pointer in the
table once the frame returned.

Cause: `Escape.escaping_vars` (`lib/tir/escape.ml`) cleared an argument of a
local callee when EITHER `Borrow.is_borrowed` said the parameter was borrowed
OR `may_retain_table` said the callee cannot retain it. The module doc argued
the first implies the second. It does not: `Borrow`'s verdict for a March
function inherits `Borrow.extern_borrow_table`'s entries for the builtins it
calls, and `vault_set` is "borrowed" there because the C side takes its own
reference, which is retention. `Vault.set`'s value parameter was therefore
"borrowed", and the stack cell was cleared through it.

Fix: only the retention answer clears an argument now (`may_retain_table`
already treats every builtin and extern as retaining). `borrow_map` is still
accepted by the pass and no longer consulted. The module doc recorded that the
borrow verdict alone promoted nothing over `bench/`, so no promotion the
retention answer allows is lost.

Pinned by the `Color` block of `test/native/vault_null_values.march`
(`Vault.update`, then `Vault.drop`, on a table holding values built in `main`).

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
table once the frame returned. `Vault.set` is itself the March function in
between, so a plain `Vault.set(v, "x", Blue)` was enough. The same held for
every Vault writer whose value parameter `extern_borrow_table` calls borrowed:
`Vault.set_ttl`, `put_new` / `put_new_ttl`, `push_capped` and `ns_set`; all are
fixed by the same change.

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
accepted by the pass and no longer consulted.

Cost, from `scripts/oracle-base.sh ir`: no `bench/` program's IR moved. Three
`test/native` fixtures lose stack promotions (`hash_containers` 9 stack cells
to 5, `hash_containers_values` 2 to 0, `to_string_ctor_names` 2 to 0). Each was a
constructor handed through a March wrapper to a builtin that only reads it
(`println(Circle(7))`); those builtins are now treated as retaining, like
every other builtin. Getting them back needs a per-builtin "never keeps the
pointer" list that `may_retain_table` can trust, which `extern_borrow_table`
is not. Filed as `specs/todos/2026-12-19-escape-never-retains-builtin-list.md`.
A pre-existing fail-open edge in `retains_param` (an argument index past the
callee's arity counts as not retaining) is filed as
`specs/todos/2026-12-19-escape-retains-param-fail-closed.md`.

Pinned by the `Color` block of `test/native/vault_null_values.march`
(`Vault.update`, then `Vault.drop`, on a table holding values built in `main`).

# `[P3]` Escape: recover stack promotion through builtins that never keep their argument (2026-12-19)

Filed by the review of PR #1582.

Since 2026-12-19 (`specs/progress/2026-12-19-escape-stack-value-stored-in-vault.md`),
`Escape.escaping_vars` (`lib/tir/escape.ml`) clears a local callee's argument only through
`may_retain_table`, which treats every builtin and extern as retaining. A builtin's "borrowed"
entry in `Borrow.extern_borrow_table` cannot be used for this. For some entries it means "the C
side takes its own reference and keeps it": vault_set, vault_set_ttl, vault_put_new,
vault_push_capped, vault_ns_set, actor_register, monitor and ws_send.

Add a separate, audited allowlist of builtins that never store their pointer argument or change
its refcount: println, print, print_stderr, the `*_to_string` family, string_length, and so on.
Consult it in `retains_param`, and give each entry a note from a C-side audit.

Cost today: no `bench/` IR changed. `native_hash_containers` went from 9 stack cells to 5,
`native_hash_containers_values` from 2 to 0 and `native_to_string_ctor_names` from 2 to 0.

Done when those promotions are back and the Color block of `test/native/vault_null_values` still
passes under ASAN.

## Fixed (2026-12-22)

`Escape.never_kept_args` lists the builtin arguments the C side only reads, each with a note
from reading the C function and what it calls: `print`, `println`, `print_stderr`,
`to_string`, `march_hash_atom`, the comparison operators, `string_length`,
`string_byte_length`, `string_join`, `string_from_chars`, `bytes_from_list` and the
`native_*_arr_from_list` family. `retains_param` consults it for a callee this module does
not define, unless a user `extern` has the same name. The `int_to_string` family takes
scalars, so it needs no entry. A builtin called with the value directly still makes it
escape, as before.

`to_string` is excluded when its argument is typed String: it is emitted as the identity
there, so the pointer comes back, and Mono types a dangling variable String.
`atom_to_string` is left off: its argument is passed as owned (see
`specs/todos/2026-12-22-atom-to-string-leaks-payload-cell.md`).

The promotions are back: `native_hash_containers` 5 to 9 stack cells,
`native_hash_containers_values` 0 to 2, `native_to_string_ctor_names` 0 to 2.

Tests (`test/test_eval.ml`, `escape_analysis`): "promoted through a reading builtin" and
"never-kept builtin table" (every listed argument is also borrowed in
`Borrow.extern_borrow_table`; `vault_set` and the other builtins that keep their argument
are not listed). ASAN could not run here (no clang sanitizer runtime);
`test/native/vault_null_values` and the three fixtures above run under valgrind with no
error and the expected output, and a loop of 3 million promoted cells does not grow the
stack.

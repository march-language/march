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

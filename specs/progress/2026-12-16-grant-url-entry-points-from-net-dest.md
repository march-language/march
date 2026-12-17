# ocap p6: the grant literal-target check hard-codes its URL entry points

Logged 2026-11-23 by ocap phase 6, Task 3.

`Scoped_literal_check.url_entry_points` (`lib/typecheck/scoped_literal_check.ml`) lists the
stdlib functions whose argument is a URL, with the argument's index, by hand: `HttpClient.get`,
`post`, `put_request`, `delete`, `with_connection`, `stream_get` and
`HttpTransport.simple_get`. It already misses `HttpTransport.simple_get_scoped(url, scope)`,
so a literal URL outside a scoped grant passed to it is refused at run time but not reported
at compile time (`dep_grant_scope`). Any new `@[net_dest(url)]` entry point is missed the same
way.

What to do: derive the list from the `@[net_dest]` attribute (the same source
`Net_dest.method_of` reads), so an annotated function is covered without a line here, and add
an error-corpus case through `simple_get_scoped`.

## Done 2026-12-16

The hand-kept list is gone. `env.net_dest_params` (`lib/typecheck/typecheck_env.ml`) maps
every function marked `@[net_dest(p)]` to the index of `p`; it is filled where a `DFn`'s
capabilities are recorded (`lib/typecheck/typecheck_caps.ml`), for stdlib and user functions
alike, and lives in the env so the cached (Marshalled) stdlib env carries it.
`Scoped_literal_check.url_arg env` reads it, for the dependency-grant literal check and for
`Capture.literal_scope`. `Net_dest.method_of` now also knows that
`HttpTransport.simple_get_scoped` is a `get` (method names stay a hand-kept table: the
attribute does not carry one).

Test: `test/errors/dep_grant_scope_2.march`, a dependency that fetches a literal URL outside
its grant through `simple_get_scoped` (exit 0 before the fix).

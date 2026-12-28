# A bare record type in a public signature bounds what the record holds

**Landed:** 2026-12-27. Reported in #1703.

`fn go(p : Plugin)` with `type Plugin = { run : Int -> Int }` accepted `go({ run: reads })`, where
`reads` reads a file. The function passed directly, or inside a constructor type, was refused.

**Cause.** `written_positions` (`lib/typecheck/capture.ml`) pairs the type written in the signature
with the annotated type of the value, and returns the sets the signature bounds. A constructor type
is `T.Con` on the value side, with one set of its own. A record is structural: `T.Record`, with a set
in each field and none at the top. The written `Plugin` is still a name, and `TyCon` against
`T.Record` fell through to "nothing to bound". So did a record type written out in the signature.
`Plugin needs ()` worked because a written set of scopes bounds everything the value holds.

**Fix.** The walk now reads the record's declaration and goes through its fields:

- A bare arrow in a field takes the set written on the record, or none (design section 4.2).
- A field that writes a set keeps it, so a bare `Sink` still accepts what `Sink` declares. Building
  the record already checks the field, so the call does not report it again.
- A type parameter stands for the argument written for it: `Box(a)` bounds nothing in `a`,
  `Box(Int -> Int)` does.
- Two modules may declare one record name. The name is looked up from the module that writes it
  (`signature.g_home`). If several declarations fit and none is nearer, everything the record holds
  is bounded.

The same walk feeds `capture_unlisted_call`, so running a function out of a `Plugin needs c`
parameter without listing `c` is reported now, as it was for constructor types.

**Stdlib.** The 8c-2 migration (`scripts/capture-migrate.py`) selects parameters with the same walk, so
it had passed over every record parameter. Run again, it gave capture variables to the public
functions of `ordered_map`, `sorted_set`, `cluster_node`, `control`, `session`, `session_node`,
`node_rpc`, `handshake` and `topology` that take one. Without that their ordinary callers would get
an error they cannot fix. Four result sets were widened by hand (`needs (IO, c)`): `needs IO` does
not cover a parameter's variable. The bare parameters the script already listed before this change
(`datalog`, `gen`, `gpu`, `http_client`, `http_server`, `channel_socket`) are unchanged.
`stdlib/lemmas.verified` is regenerated: the same lemmas, new digests for those whose files changed.

**Packages.** Depot 0.9.0 does not check any more: the public functions of its connection pool take
a bare `PoolState`, whose waiters hold functions that do IO. It needs `needs c` on 15 signatures of
`lib/wire/pool.march`; the edited file checks before and after this change.

**Left alone.** A constructor type whose field writes a set is still refused bare
(`type Sink = Sink(Int -> Int needs IO.FileRead)`, `fn go(s : Sink)`), which section 4.2 of the
design says to accept.

Tests: `test/test_captures.ml`, the record cases at the top of `bare_cases`.

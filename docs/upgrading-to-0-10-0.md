---
layout: docs
title: Upgrading to 0.10.0
nav_order: 2.12
permalink: /docs/upgrading-to-0-10-0/
---

# Upgrading from 0.9.x to 0.10.0

```sh
forge toolchain install v0.10.0
forge toolchain use v0.10.0
```

Projects that pin a toolchain can run `forge toolchain pin v0.10.0` from the
project root. The [changelog](https://github.com/march-language/march/blob/v0.10.0/CHANGELOG.md)
lists the full set of changes.

Start with `forge fix`. It applies the fixes the compiler can verify. Review the
diff, then rerun `forge check` and `forge test`. Most of the changes below are
not covered by `forge fix`.

## Thread the connection through `HttpClient.with_connection`

`HttpClient.with_connection` hands its callback an affine connection, not a
`do_request` function. Send each request with `HttpClient.request_on(conn, req)`.
It returns the connection to use next and the result, so rebind `conn` at each
request:

```march
HttpClient.with_connection(client, "http://api.example.com", fn conn ->
  let (conn, r1) = HttpClient.request_on(conn, users_req)
  let (conn, r2) = HttpClient.request_on(conn, posts_req)
  (r1, r2))
```

Using an old `conn` a second time is `linear_used_twice`. Dropping it, for
example on a `let?` early return, is fine. `HttpClient.close(conn)` is new and
optional: it closes the connection at a known point instead of when the value
is dropped. [Linear types](linear-types.md)

## Use a value that holds an affine value once

An `affine` value, or one marked `linear` where it is bound, keeps its mark when
it is moved. A tuple, list or variant that holds one is affine (or linear) too:

```march
fn f(c : affine Conn) : Int do
  let p = (c, 1)
  let (c1, n) = p
  let (c2, _) = p   -- error: linear_used_twice
  n
end
```

Such a value can no longer pass through a function that is generic in it,
such as `fn dup(x : a) : (a, a)` or a callback that returns its argument. That
is `linear_generic_param`. Use each holder once, or mark the generic parameter
`linear x : a`. This was already the rule for `always_linear` types.

## Update Channel clients and routes

- **Wire names are plain.** The protocol events are `join`, `leave`, `reply`,
  `error` and `close`. They were `phx_join`, `phx_leave`, `phx_reply`,
  `phx_error` and `phx_close`. The heartbeat is the event `heartbeat` on the
  topic `march`; it was on the topic `phoenix`. Update any client written for
  the old names.
- **`Channel.channel_route` takes a handler.** Build it with
  `Channel.handler(join, handle_in, handle_info, leave)` and pass it as
  `channel_route(pattern, name, handler)`. The two-argument form is removed.
- **`ChannelSocket.route_msg` is pure.** It is now
  `route_msg(active, msg, routes)` and returns `(active, action)`. The action
  is `SendMsgs(msgs)`, `StartChannel(handler, old_pid)` or `Forward(pid)`, and
  the function sends nothing itself. Most apps use
  `ChannelSocket.plug_for` and need no change here.

## Expect quoted Strings inside printed containers

`to_string`, `println`, `show`, `inspect`, `debug` and string interpolation
now quote a String inside a list, option, result or tuple, as they already
did inside a record:

| Value | 0.9 | 0.10 |
|---|---|---|
| `["a", "b"]` | `[a, b]` | `["a", "b"]` |
| `Some("a")` | `Some(a)` | `Some("a")` |
| `("a", 1)` | `(a, 1)` | `("a", 1)` |

A String on its own prints as before. Update code or test expectations that
compare or parse the printed form of a container of Strings. A failed
`Check.all` property also shows String inputs quoted: `s = "hello"`.

## Check code that depends on these outputs

- **`String.split(s, "")`** splits into characters (code points), not bytes.
  `String.fold_split` and `String.fold_split_ranges` do the same.
- **JSON numbers** are written as the shortest text that reads back as the same
  Float, laid out as `JSON.stringify` does: `0.1 + 0.2` is
  `0.30000000000000004` (was `0.3`), `1e-7` (was `1e-07`). Integers below
  2^53 are unchanged. Update tests that compare JSON text containing floats.

## Declare `IO.Random` for `Random.int`

`Random.int` now draws from the system's random source instead of the clock, so
it uses `IO.Random`, not `IO.Clock`. A module that calls it with only
`needs IO.Clock` no longer compiles (`cap_ceiling`). Replace the line, or keep
both if the module also reads the clock:

```march
needs IO.Random
```

`forge fix` makes this change, and removes an `IO.Clock` that nothing uses any
more. If you set a `grant` for a dependency that calls `Random.int`, the grant
needs `IO.Random` too. [Capabilities](capabilities.md)

## Recheck dependency and role grants

- **A dependency grant judges every impl a call can reach.** A call of a
  granted package's interface method from generic code is now checked too. A
  program that passed `forge check` before may get `dep_grant_exceeded`. If a
  generic function is only ever called on your own types, annotate its
  parameter with your type, as the error's hint says.
  [Dependency grants](capabilities.md#dependency-grants-grant-in-forgetoml)
- **`role R needs ...` is enforced for roles bound in a topology file.** A body
  named in `[roles]` that reaches a capability outside its role's grant is now
  `role_grant_exceeded`. [Per-role grants](choreography.md#per-role-grants)

## Restart once before hot patches

Hot-reload images use ABI 6. Each node needs one restart on a base built by
0.10.0 before it accepts hot patches from it. `forge deploy`'s preflight
refuses the deploy with that advice until then.
[What still needs a restart](hot-code-reload.md#what-still-needs-a-restart)

## Rename Vault tables that start with `__march.`

Vault table names starting with `__march.` are reserved for the standard
library. Rename any of your own tables that use the prefix.

# Authority capture's split body was never specialized

**Logged:** 2026-11-30 · **Status:** done

## Problem

Found porting forgepm to 0.8.0: the compiled web server segfaulted rendering the
2FA page, in `march_hash_string` called on an `Int`, under
`HashMap.from_list`.

When a program has any run-time authority frame, `Auth_rt.captures` splits a
self-recursive local fn that reaches the authority (or calls a function value)
into a wrapper, which keeps the fn's name, and a body `$authbody<k>_<host>`
bound beside it, so the self tail call survives. The pass runs before `Mono`.
For a generalized local fn (`go` in `HashMap.from_list`), `Mono` derives the
type substitution from the call site, which names only the wrapper. Nothing
calls the body by name, so it kept its type variables, and its interface calls
(`hash(k)`) were bound by name to an arbitrary instance, or to nothing at all.

One frame anywhere turns the pass on for the whole program, so an app was
affected by a dependency's `fn main() needs ...` in a CLI tool it never ran
(bastion's `Forge.Lower` and `Forge.BuildIslands`).

## Change

`lib/tir/mono.ml`, `specialize_auth_split`: when `rewrite_calls` meets a still
generic capture body, it finds the wrapper that calls it in the binding's scope,
derives the substitution from the wrapper's call site and applies it to both.
`Tir_names.is_auth_capture_body` names the shape.

Test (`test/test_auth_rt.ml`, `auth_rt_runtime`): a `restrict` program using
`HashMap` with `String` and `Int` keys, in every runtime; it crashed under the
JIT and compiled before.

## Not covered

A split whose wrapper is never called directly in the binding's scope (stored,
or only passed on) stays generic, as the same fn would without the split.

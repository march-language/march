# Resolution

Named Vault acquisition now checks the requested element type and the table
name together. The compiler supplies the solved element type to both the
interpreter and native runtime, including string namespace reads and writes.
A mismatch is refused before a handle or value crosses the boundary. The
native registry checks the stamp while holding its name lock, and the runtime
keeps its raw tables separate from user Vaults.

An open must be a direct call with a concrete element type so the compiler
can supply the stamp. When inference needs help, annotate the handle or use
a lambda with a concrete type inside it. Untyped lookups can still report a
missing table.

The native REPL carries binding annotations into JIT fragments and uses
distinct source spans for successive inputs. The topology runner's generic
spare-actor table keeps its handle private and creates no name entry.

The backend parity regression covers same-type reuse, conflicting opens and
namespace operations, nested element types, a typed lookup, and reopening a
name after close. The actor-registry fixture checks namespace isolation while
keeping its test-only raw retirement check.
The allocation golden covers repeated namespace operations and closing newly
created names. A leaderless cluster run checks steady-state heap usage.

## Original report

`[P2]` A Vault's element type is not part of its identity: the interpreter can mint a `PeerRegistry.Fd` (2026-11-13)

Found by the ocap phase 2b final re-review (I3,
`.superpowers/sdd/2026-11-10-ocap-p2-handles-plan/final-rereview.md`, probes `mint1`-`mint4`).
`Vault.new(name)` and `Vault.open(name)` / `Vault.whereis(name)` take any string, and the
element type is whatever each caller annotates. A module stores a value of its own type
`type Mine = Fd(Int)` under a name it chooses, reopens the same name as
`Vault(PeerRegistry.Fd)`, and gets a `PeerRegistry.Fd` it could never construct.

- **Interpreter:** constructors match by name, so the user's `Fd(n)` satisfies the stdlib's
  `match f do Fd(n)`. A forged `Peer` built from it reaches `SwimDriver.dispatch`, which
  writes to the guessed descriptor (`mint3`: "server side received 9 bytes").
- **Compiled:** safe only by accident. The constructor tag differs, so the stdlib's match
  panics (`mint1`/`mint3`/`mint4`), and a `Vault(Int)` payload SIGSEGVs (`mint2`).

So any opaque wrapper over plain data (`PeerRegistry.Fd`, and every `opaque type` whose
unforgeability matters) can be forged by an `IO.Mut` holder under the interpreter, and
the compiled behaviour is memory-unsafe rather than refused. This is the general case of
the threat model's "Handles minted from a name" hole; the stdlib-owned-names case is
specs/todos/2026-11-13-reserved-stdlib-vault-names.md.

Expected: a Vault's element type is part of its identity (a type fingerprint stored at
`new` and checked at `open`/`whereis`, refusing a mismatch), or `Fd` wraps a runtime handle
box (`VHandle` in the interpreter cannot be made from a user constructor). The first fixes
the class; the second only `Fd`.

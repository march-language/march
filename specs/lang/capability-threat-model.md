---
layout: docs
title: Capability Threat Model
nav_order: 20.35
permalink: /docs/capability-threat-model/
---

> Part of the March Language Reference; see [specs/lang/index.md](index.md).

# Capability Threat Model

This page describes the protections and assumptions of March's capability
system. The companion pages cover the language, enforcement, and audit tools.

- [Capabilities]({{ site.baseurl }}/docs/capabilities/) is the language feature (`needs`,
  `Cap(X)`, the upper limit, `main`'s grant).
- [Capability Enforcement]({{ site.baseurl }}/docs/capability-enforcement/) covers the OS
  sandbox (`--cap-sandbox`, `forge cap run`) and the hot-deploy admission gate.
- [Capability Audit]({{ site.baseurl }}/docs/capability-audit/) covers `forge audit` and
  `forge cap inspect`.
- The design history is in
  [`specs/2026-08-04-provable-sandbox-design.md`](../2026-08-04-provable-sandbox-design.md).

The sections below describe the boundaries in March 0.8.0. The capability
reference covers the syntax, launch grants, and checked operations in detail.
[Run-time authority]({{ site.baseurl }}/docs/capabilities/#run-time-authority)

## Who the attacker is

The system is built for one situation: **you run code you did not write line by line**,
mostly your dependencies, and want to know and limit what it can touch.

| Party | Trusted? | Why |
|---|---|---|
| You, writing the program and choosing `main`'s grant | Yes | You decide the policy. |
| The March compiler, runtime and standard library | Yes | They do the checking. A bug in them is a bug in the claim (see [Assumptions](#assumptions)). |
| Your dependencies (March source) | **No** | This is the main case. A dependency can be careless or hostile. |
| C code reached through `extern` | **No, and not analysed** | The compiler can't see inside it. See [`IO.Foreign`](#foreign-code-ioforeign). |
| Whoever signs a hot deploy | Partly | The node checks the signature and a policy, but it trusts the patch's own list of capabilities. See [Hot deploys](#hot-deploys). |
| Someone with a shell on the machine | **No, and out of scope** | They can run the binary under a debugger or swap it. |

## What is checked, layer by layer

### 1. At compile time, always on

These checks run on every `march --check` and `march --compile`. There is no flag to skip
the first three.

**Modules declare capability requirements with `needs`.** The compiler checks
declared bounds, proof-capability signatures, and capabilities reached through
imports. User code calls checked APIs such as `File.write`. Calls to raw
capability builtins such as `file_write` are restricted to the standard library.

**The upper limit (the "ceiling").** The compiler checks every module's *emitted* code,
after inlining and specialisation, against that module's own `needs`, and fails the build
(`[cap_ceiling]`) if a module uses a
capability it did not declare, including through a standard-library wrapper such as
`File.write`. This covers dependencies that never opted into anything. It is on by
default; `--no-cap-strict` turns off the emitted-code part (the `needs` check above still
runs). `march --compile` runs the full check; `march --check` runs a subset of it that
doesn't over-report.

**`main`'s grant bounds the whole program.** `main`'s request is the program's grant:
its `needs` clause, or, without one, the module's `needs` line. A program that reaches anything outside the grant fails to build
(`[cap_grant_exceeded]`), no matter
what any module declares. A `main` whose request is empty (`needs ()`, or no clause and no
module `needs` line) is granted nothing, so a program that performs IO without stating its
grant does not compile ([`cap_grant`]({{ site.baseurl }}/docs/errors/cap_grant/)).
`needs IO` grants everything.
Code that is never reached from `main` costs nothing against the grant.

**Proof capabilities are issued by their defining module.** `Cap(Session.Live)`,
`Cap(Actor.Introspect)`, and user-defined proof capabilities remain values. The
defining module can issue one with `mint_cap()` or through a checked operation
such as `Actor.introspect()`. IO operations use the current authority described
below.

**Per-role grants.** A protocol role declared `role Ledger needs IO.FileWrite` gets its
grant checked the same way `main`'s is: its code may reach only what the role names. The
check is compile-time only: at run time a role's body runs under the authority it was made
under, as every function value does.

**Host and method scopes.** A scoped module's reachable destinations must be
visible to the compiler and satisfy its declared scopes. In a compiled binary,
`HttpClient` also checks redirects and step-rewritten requests against the
module's scope. Runtime launch scopes and dependency grants separately apply
to checked operations.
[Host scopes]({{ site.baseurl }}/docs/capabilities/#host-scopes)

### 2. What is checked per function

Inside a module, every function shares that module's `needs` unless it **declares** a
narrower bound in its header: `fn fetch(url) needs IO.NetConnect do`, or `needs ()` for a
function that performs no capability. A declared bound is checked two ways: the function's
transitive reach must lie within it, and it must lie within the module's `needs`. It has
no effect on callers, which stay bounded by their own module and `main`'s grant. See
[Capabilities, per-function bounds]({{ site.baseurl }}/docs/capabilities/#per-function-bounds).

What a declared bound does not cover:

- **Callbacks.** Calling a function that arrived as a parameter is charged to the caller
  that supplied it, so a bound means "my own authority, plus whatever you hand me".
- **Functions without a bound.** An undeclared function is bounded only by its module.
- **Untraceable calls are refused, not certified.** A body that calls a function value
  taken from a record field, a list or a ref cannot be bounded short of all of `IO`; the
  compiler rejects the narrower bound rather than accepting it.

A function's `needs` clause specifies its bound. A `Cap(X)` proof parameter
expresses which proof the caller supplies.

### 3. Reading a binary or a dependency tree

Two tools report what code may do. They do not stop it.

- **`forge audit`** compares your dependencies' capabilities with a recorded baseline
  (`forge.caps.lock`) and exits 1 when one asks for more. `forge add`, `forge deps` and
  `forge outdated` run the same comparison. By default it reads `needs` declarations,
  which the compile-time checks above keep honest; `--inferred` reads what the code uses.
- **`forge cap inspect <binary>`** reads the capability markers and runtime symbols left
  in a compiled binary, says which module is responsible for each, and with `--strict`
  re-checks the upper limit on a binary you didn't build.

<a id="4-at-run-time-opt-in-the-os-sandbox"></a>
### 4. Runtime authority and the opt-in OS sandbox

Checked operations consult the current authority. `--grant` and `MARCH_GRANT`
can narrow `main`'s launch request. `restrict`, applicable dependency grants,
and scoped function `needs` clauses can narrow it further. Function values use
the authority in force when they were created. A refusal is reported as
`CapError`, either directly or through the operation's error type.
[Run-time authority]({{ site.baseurl }}/docs/capabilities/#run-time-authority) · [Dependency grants]({{ site.baseurl }}/docs/capabilities/#dep-grants)

For process-level confinement of foreign code and raw syscalls, enable an OS
sandbox:

- **`march --compile --cap-sandbox`**: the binary installs a deny-by-default sandbox on
  itself before any of your code runs (Seatbelt on macOS, seccomp-bpf on Linux). It
  **fails closed**: if the sandbox can't be installed, or the platform or CPU architecture
  isn't supported, the program exits (status 70) instead of running unconfined.
  **Decided 2026-10-30: it stays opt-in in 1.0, and keeps failing closed.**
- **`forge cap run [--allow-only X] ./binary`**: forge puts the sandbox on from outside
  before the program starts (Seatbelt on macOS, bubblewrap on Linux). With `--allow-only`
  you choose the policy, so a binary that under-reports its capabilities gains nothing.

Not every capability can be enforced by every OS mechanism. The ones that can't are
reported as **advisory**, never silently dropped. In short: `IO.FileRead` is advisory under
`--cap-sandbox` on both platforms (enforced by `forge cap run` on Linux); `IO.NetListen` is
advisory under `forge cap run` on Linux; `IO.Clock`, `IO.Spawn`, `IO.Console`, `IO.Random`
and `IO.Foreign` are advisory everywhere. The full table, capability by capability, is on
[Capability Enforcement]({{ site.baseurl }}/docs/capability-enforcement/#os-primitives-capability-by-capability).

The sandbox works on tier-1 platforms only (darwin-arm64, linux-x86_64, linux-aarch64;
see [Supported Platforms]({{ site.baseurl }}/docs/platforms/)).

### 5. Hot deploys

A hot deploy (`forge deploy hot`) replaces functions in a running program. It has two
gates:

- **On your machine**, a deploy that widens what a function or protocol role may reach
  stops unless you pass `--grant-cap` for the new capabilities.
- **On the node**, each activated function arrives signed (ed25519) with its own list of
  capabilities and a BLAKE3 digest of that list. The node rejects a tampered list, and,
  if `MARCH_DEPLOY_POLICY` names a policy file, rejects a function or role whose
  capabilities fall outside it.

The node gate trusts the patch's *own* list: anyone with the signing key can claim less
than the code uses. With no `MARCH_DEPLOY_POLICY` set, every signed patch is admitted.
**A hot deploy is therefore outside the "the grant bounds the program" claim.** Under
`--cap-sandbox` the OS sandbox installed at startup still applies to patched code, because
it can't be loosened at run time.

A sandboxed reload needs `IO.FileWrite` for CAS uploads, activation state, and audit
writes. The compiler warns when the effective grant lacks it; it does not add a
filesystem exception. Read-only reload and observe queries remain available.

## Foreign code (`IO.Foreign`)

An `extern` block calls C, and the compiler's knowledge stops there. The rules:

- A module with an `extern` block must declare `needs IO.Foreign`. If it doesn't, the
  build fails (`[extern_needs_foreign]`). It was only a warning before 2026-11-06, which
  let a dependency reach C without showing up in `forge audit` or `forge.caps.lock`.
- A program that reaches an `extern` block can't be built under any grant narrower than
  `IO`: a narrow grant over C code would be a lie, so the compiler refuses it.
- `forge audit` and `forge cap inspect` report `IO.Foreign`; read it as "the rest of this
  list is no longer complete".

So the compile-time claim covers March code only. For C code, the OS sandbox is the only
enforcement.

## Assumptions

The compile-time claim holds only if all of these are true:

1. **The compiler, runtime and standard library are correct.** The checks are a
   whole-program static analysis, not a proof. No machine-checked proof covers them (the
   Lean model of the type system has no grant check).
2. **Every language form is visited by the capability walks.** The checks follow a static
   reference graph. A new language form the walk forgets is a hole: five past bugs were
   exactly that. Nothing tests this mechanically yet (see [Gates](#gates)).
3. **You build with the default checks on.** `--no-cap-strict` drops the emitted-code
   check.
4. **The binary you run is the one you built.** Nothing stops someone from replacing it
   after the build. Release archives are checksummed but not yet signed.
5. **No C code, or C code you trust.** See [Foreign code](#foreign-code-ioforeign).

## What is not claimed

- **Bounds on functions that do not declare one.** An undeclared function shares its
  module's authority (see [above](#2-what-is-checked-per-function)).
- **What code does with a capability it holds.** `IO.NetConnect` allows a telemetry ping
  and a data leak equally.
- **Output to the console.** Anything a program may print, it may leak; no capability
  stops that.
- **C code, `dlopen` and raw syscalls**, unless you run under the OS sandbox.
- **Hot-patched code beyond its signed, self-reported list** (see [Hot deploys](#5-hot-deploys)).
- **Against whoever builds the binary.** `--cap-sandbox` is chosen by the person
  compiling, so a hostile publisher simply leaves it out. For code you don't trust, use
  `forge cap run --allow-only`.
  Likewise `--stdlib-source`: it marks the entry file(s) as standard-library source,
  which exempts them from the stdlib-only builtin gate and from `@[stdlib_internal]`,
  the gates that keep a handle unforgeable. It is a builder's switch for the stdlib's
  own cluster tests; a dependency cannot turn it on (only entry files are marked, never
  `MARCH_LIB_PATH` ones; the compiler does not read a `-- compile-flags:` comment; and
  forge never passes it), but a program built with it has no handle guarantee.
- **Capabilities the OS can't tell apart** (the advisory rows above).

## Known holes (open today)

- **Path scopes.** Checked operations resolve symbolic links before matching, but
  the check and the operation are separate system calls: a link swapped between
  them (a time-of-check race) is not seen. The OS sandbox has its own
  platform-specific path enforcement.
  [Filesystem sandbox behavior]({{ site.baseurl }}/docs/capability-enforcement/#os-level-enforcement-sandboxing-the-compiled-binary)
- **Node boundaries.** A remote child runs with the receiving node's launch
  authority. (A non-entry module's scoped path `needs` is checked at run time where
  its code computes a path.)
  [Runtime scope limits]({{ site.baseurl }}/docs/capabilities/#run-time-authority)
- **Named Vaults.** Opening by name checks `IO.Mut` and the table's registered
  element type. Reserving the standard library's internal table names is still
  planned. [Typed Vaults]({{ site.baseurl }}/docs/capabilities/#iomut-shared-mutable-state)
  · [Reserved-name follow-up](../todos/2026-11-13-reserved-stdlib-vault-names.md)

## Gates

What runs in CI today:

- The capability unit tests in the `run_compiler` suite (`test/test_cap_*.ml`, including
  the ceiling, unforgeability and both sandbox tests), on Linux (`test (ubuntu, compiler)`).
  macOS (`test (macos-26, all)`) runs the ones whose result can depend on the OS
  (both sandbox tests, stripping and markers in linked binaries), not the ceiling,
  scope or unforgeability checks, which are compiler logic.
- The capability rejects in the static-semantics corpus (`specs/lang/types/reject/`), run by
  the `conformance` job.
- The runtime authority corpus (`test/cap_conformance/`) runs checked
  operations across the supported execution modes.
- `--cap-sandbox` runs real compiled binaries and checks that withheld operations fail
  (`test/test_cap_sandbox_runtime.ml`).

**Planned, not built:**

- A **walk-completeness test**: every syntax-tree and IR constructor is visited by every
  capability walk, checked mechanically instead of by review.
- A **must-reject corpus**: one program per past capability bypass, run in CI.
- The Lean model of the type system has no grant check, so it can't catch a grant bug.

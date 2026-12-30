---
layout: docs
title: Capability Audit
nav_order: 15.5
permalink: /docs/capability-audit/
---

# Capability Audit

**The question:** a dependency you already trusted ships an update. Did it start
touching the filesystem? Opening sockets? Reading environment variables?

In most ecosystems that question has no mechanical answer. `npm audit`,
`cargo audit` and `pip-audit` answer a different one: *does this version appear
in a vulnerability database?* That is a lookup of what someone has already
reported. No field in a `package.json` or `Cargo.toml` states what a package is
allowed to do, so "what authority does this code hold?" can only be approximated
by sandboxing it, scanning it heuristically, or reading it.

March can answer it by reading declarations, because March has declarations to
read: every module states the capabilities it needs, and the compiler checks
those declarations against what the code does.

The compiler checks declared bounds and charges a call through a checked
stdlib API such as `File.write` to the module that reaches it. Raw capability
builtins are reserved for the standard library. An `extern` block requires a
declaration of `IO.Foreign`.
[Capability upper limit]({{ site.baseurl }}/docs/capabilities/#cap-strict)

So a package's declared capability set is checked by the compiler and cannot
drift silently. Past an `extern` block the declaration is `IO.Foreign` and the C itself is
opaque. See
[what this does not prove](#what-this-does-and-does-not-prove) for what follows
from that, and the [Capability Threat Model]({{ site.baseurl }}/docs/capability-threat-model/)
for the whole system's guarantees and limits.

Two commands use that.

| Command | Asks | Needs a build? | Attributes to a dependency? |
|---|---|---|---|
| `forge audit` | Did my dependencies' **declared** capabilities change? | No | **Yes** |
| `forge cap inspect <binary>` | What does this **compiled artifact** actually hold? | Yes | **Yes** (per module) |

They answer different questions and neither replaces the other. This page is
about the first; see [`forge cap inspect`](#auditing-a-compiled-binary) below for
the second.

---

## `forge audit`: capability diffing on dependency update

Record the capability set of your dependency tree once, and commit it:

```
$ forge audit --record
recorded 4 dependencies to forge.caps.lock
```

`forge.caps.lock` is a small, reviewable file:

```toml
mode = "declared"

[[package]]
name = "liba"
caps = ["IO.FileRead"]
```

`mode` records which extraction produced the sets (`"inferred"` after
`forge audit --inferred --record`). `forge add` and `forge outdated` compare in
that mode, and `forge audit` warns if you check the file in the other one. A
file written before the line existed has no `mode` and is treated as declared.

From then on, `forge audit` compares the tree against that baseline. When
no declaration has changed it is quiet:

```
$ forge audit
capabilities unchanged across 4 dependencies
```

When a dependency asks for more than it used to, it reports it and **exits 1**:

```
$ forge audit
  ! liba — now ALSO needs: IO.FileWrite, IO.NetConnect

1 dependency is asking for capabilities it did not have.
Review the change, then accept it with `forge audit --record`.
```

That is the whole workflow: review the change like any other diff, then
`forge audit --record` to accept it and commit the updated baseline.

### At `forge add` time

Once `forge.caps.lock` exists, `forge add` runs the same comparison for every
dependency the add brings in or changes (a new lock entry, or one whose
source, version, commit or tree hash moved), before it keeps them. Only those
dependencies are analyzed, so an add stays cheap even with `--inferred`
baselines. A dependency asking for a capability it was not granted is refused:
the delta is printed, `forge.toml` and `forge.lock` are restored exactly, and
the command exits 1.

```
$ forge add fs --path ../fs
...
capability changes against forge.caps.lock:
  + fs — new dependency, declares: IO.FileWrite
error: fs asks for capabilities forge.caps.lock does not grant it; forge.toml and forge.lock were left as they were.
Review the change above, then re-run with --accept-caps to add it and record the new set.
```

`forge add … --accept-caps` keeps the dependency and merges its new set into
`forge.caps.lock` (other entries untouched), so the acceptance shows up in the
diff. Without a `forge.caps.lock`, `forge add` only prints what the new
dependency declares.

The gate and `forge audit` read `[deps]`. A package for development or tests is not looked at,
and `forge add --dev` says so: `capabilities: not checked: NAME`.

`forge outdated` previews the same thing for an upgrade: for each outdated
registry dependency it fetches the newer release (through the verified tarball
cache) and prints `caps: asks for NEW capabilities: …` under its row when the
release asks for more than its `forge.caps.lock` entry (or, with no baseline,
the installed copy).

### At `forge deps` time

Upgrading by editing a version (or a tag, or a path) in `forge.toml` and
running `forge deps` goes through the same gate. Only the entries the
re-resolve adds or moves are analyzed; a refused change prints the delta,
writes `forge.lock` back exactly (your `forge.toml` edit is kept) and exits 1,
and `forge deps --accept-caps` keeps it and records the new set. Installing
what `forge.lock` already says (a fresh clone, CI, `--offline`) moves no entry,
so it is never gated and never needs the flag. Without a `forge.caps.lock`,
`forge deps` is a plain install.

### In CI

The exit code is the gate. No plugin, no service:

```yaml
- name: Dependency capability audit
  run: forge audit
```

A pull request that bumps a dependency into new authority fails until someone
records the new baseline, which puts the change in the diff, where a reviewer
sees it.

### What counts as a failure

Only **new** authority fails the audit:

| Change | Reported | Exit code |
|---|---|---|
| A dependency gains a capability | `! name: now ALSO needs: …` | 1 |
| A new dependency that declares capabilities | `+ name: new dependency, declares: …` | 1 |
| A new dependency that declares none | `+ name: new dependency, declares no capabilities` | 0 |
| A dependency drops a capability | `- name: no longer needs: …` | 0 |
| A dependency is removed | `- name: dependency removed` | 0 |

Narrowing does not fail. A gate that fires when a dependency becomes *safer* is
a gate people learn to skip, and skipped gates are a step down from absent ones.

### `--why`: who holds a capability, and how the project reaches them

The baseline check says that a dependency changed. `forge audit --why` answers
the next question: which dependencies hold a capability, and through which
dependencies the project pulls each one in.

```
$ forge audit --why IO.Network
IO.Network: held by 2 dependencies

  http needs IO.Network
    no grant
    app -> http
    app -> web -> http
  sys needs IO, which contains IO.Network
    no grant
    app -> sys

A part of IO.Network is held by 1 dependency

  dns needs IO.NetConnect(a.test), a part of IO.Network
    no grant
    app -> web -> dns
```

A dependency holds the capability when it needs that capability or one that
contains it (`IO` contains `IO.Network`). One that needs a narrower capability
holds a part of it and is listed second. Under each dependency are its grant in
the project's `forge.toml` and every dependency path from the project to it.
Name the capability without a scope: each answer shows the scope the dependency
declares. `--inferred` asks the same question of the inferred sets.

The command only reports, so it exits 0 whatever it finds. A dependency that is
not installed, or (with `--inferred`) cannot be analyzed, has an unknown set. It
is listed after the answer and never counted as holding nothing.

`--explain` prints one proof per answer in place of the paths: the facts it
rests on and the rule behind each step.

```
$ forge audit --why IO.Network --explain
  ...
  dns needs IO.NetConnect(a.test), a part of IO.Network
      part(dns, "IO.NetConnect(a.test)")  [part]
        root(app)
        reaches(app, dns)  [transitive]
          depends(app, web)
          reaches(web, dns)  [direct]
            depends(web, dns)
        needs(dns, "IO.NetConnect(a.test)", "IO.NetConnect")
        asked("IO.Network")
        under("IO.NetConnect", "IO.Network")  [parent]
          parent("IO.NetConnect", "IO.Network")
    no grant
```

The answer is a Datalog query over three sets of facts: the dependency edges,
what each dependency needs, and the compiler's capability lattice. It runs in
the `forge-march` program, the part of forge written in March. Release archives
after 0.10.0 carry it in `libexec/`; a forge that cannot find it says so.

<a id="narrowing"></a>
### `--paths`: which of your calls reach something new
{: #paths }

`forge audit` can tell you that a dependency now asks for the network. `--paths` tells you
which of your calls gets there. `forge audit --record` keeps, at the end of `forge.caps.lock`,
each dependency function your project calls and the capabilities it reaches:

```toml
[calls]
recorded = true

[[call]]
function = "Netlib.parse"
package = "netlib"
reaches = []
```

After an upgrade, `--paths` compares:

```
$ forge audit --paths
netlib
  Netlib.parse now reaches IO.NetConnect
    Shop.main -> Billing.total -> Netlib.parse -> Netlib.fetch -> Socket.connect
  it also uses IO.FileRead in code that yours does not reach:
    Netlib.sync
```

- **`now reaches`**: a call you already made reaches a capability it did not reach before. This
  can happen without the package asking for anything new, when one of its functions starts using
  something that another of them already used. `forge audit` cannot see that.
- **`is a new call, and reaches`**: your own code started calling this function since the
  recording.
- **`it also uses`**: the package asks for a new capability, and this is code of it that uses the
  capability, but that your project cannot reach.

`forge add` and `forge deps` print the same report when they refuse a change, for the packages
they changed. With `--accept-caps` they record the new calls into those packages.

What to know about it:

- It only reports. It exits 0 whatever it finds; `forge audit` is still what fails.
- Your project must typecheck. If it does not, `--record` still writes the capability sets, and
  says that it left the calls out.
- Calls made only by your tests are not included.
- When a function on the way calls a value whose origin the compiler cannot trace, such as a
  function taken out of a data structure, the report says so and names it. There may be a path it
  did not find.
- A `forge.caps.lock` without a `[calls]` section, from an older forge, still works. Then
  `--paths` lists every path, because it cannot tell which are new.
- It runs in the `forge-march` program. Without that program, `--record` leaves the calls out.

### `--narrow`: the smallest grant that still works

`forge audit --narrow` proposes a `grant` for each dependency the project
lists: exactly the capabilities that the code the project reaches in it needs.

```
$ forge audit --narrow
narrow: 2 dependencies, 2 proposals

legacy: no grant
  propose: grant = ["IO.Clock"]
    IO.Clock  App.report → Legacy.stamp → Legacy.now

reader: grant = ["IO.FileSystem", "IO.Clock"]
  propose: grant = ["IO.FileRead"]
  IO.FileSystem: only IO.FileRead is needed
  IO.Clock: nothing the project reaches needs it
    IO.FileRead  App.go → Reader.load

The project's own modules:
  lib/app.march:2: Module `App` declares `needs IO`, which is wider than its code uses.
    help: declare `needs IO.Clock, IO.FileRead` instead.
```

Each capability comes with one chain of calls that needs it, from the project
to the function. Nothing is written: copy a proposal into `forge.toml` if you
agree with it, or let [`--apply`](#narrowing-apply) write them all. `forge check` then accepts the project, and taking any entry
out of the proposal makes it refuse, unless only a test needs the entry.

- **It describes the code as it is.** A call you add later may need more, and
  the build then says so. That refusal is the point of a tight grant.
- **The project's tests count**, because `forge test` runs under the grants
  too. A capability only a test needs shows the test in its chain. Doctests are
  not read.
- **C code counts for the whole package**, called or not, as the grant check
  has it.
- **A call that cannot be traced stops the proposal.** A dependency that calls
  a function it finds in a record, say, gets `no proposal`, the chain to that
  call, and what is known so far.
- **An entry with a scope is kept as written**
  (`IO.FileRead("/srv/data")`). The report compares kinds of capability, not
  paths or hosts.
- **A grant a dependency writes for its own dependencies** is not judged.
  Neither is a package only a dependency lists: its calls count under the
  dependency that makes them.

The last section lists the project's own modules whose `needs` is wider than
their code, the [`wide_needs`]({{ site.baseurl }}/docs/errors/wide_needs/) hint.
Like `--why`, the report is made by the `forge-march` program.

<a id="narrowing-apply"></a>
#### `--apply`: write the changes

`forge audit --narrow --apply` writes every proposal into `forge.toml` and
narrows your own modules' `needs` lines:

```
$ forge audit --narrow --apply
narrow: checking the project as it is
  0.23s
checked 1 file(s) in /home/me/app/lib
narrow: checking it with the changes
  8.89s
checked 1 file(s) in /home/me/app/lib
narrow: 3 changes
  forge.toml: legacy: no grant -> grant = ["IO.Clock"]
  forge.toml: reader: grant = ["IO.FileSystem", "IO.Clock"] -> grant = ["IO.FileRead"]
  lib/app.march:2: needs IO -> needs IO.Clock, IO.FileRead
```

- **All or nothing.** The project must pass `forge check` before the change and
  after it, and its tests must still typecheck. If they do not, every file is
  put back and the command exits 1. It does not run your tests.
- **It never widens.** A grant that is too small for what the project (or its
  tests) reaches is listed under `left as it is`, with what is missing.
- **It leaves what it cannot be sure of.** That is a dependency with `no
  proposal`, and a line whose edit would drop a comment. Each is listed.
- **Only your project's files change**: `forge.toml` and the modules it owns,
  never a dependency's. The rest of each file is kept byte for byte.
- **A dependency with no grant gets one**, which is `grant = []` when the
  project uses none of its capabilities. From then on a new use needs a wider grant.

Review the result with `git diff`. `forge fix --only wide_needs` narrows the
`needs` lines alone.

<a id="auditing-grants"></a>
### Grants

A project can limit a dependency with a `grant` on it in `forge.toml`
(`grant = ['IO.FileRead("/srv/data")']`; see
[Dependency grants]({{ site.baseurl }}/docs/capabilities/#dep-grants)). The audit
shows each dependency's grant beside its capabilities, and `no grant` for one
that has none, so an unlimited dependency stands out:

```
$ forge audit
no capability baseline recorded.

  reader — IO.FileRead — grant: IO.FileRead("/srv/data")
  legacy — IO.Console, IO.NetConnect — no grant
```

`forge audit --record` writes each grant into `forge.caps.lock`, on the
dependency's entry (an ungranted dependency's entry has no `grant` line):

```toml
[[package]]
name = "reader"
caps = ["IO.FileRead"]
grant = ["IO.FileRead(\"/srv/data\")"]
```

From then on the audit compares grants too. A grant the project widens or
removes gives the dependency new authority, so it fails the audit like a
dependency asking for more:

| Change | Reported | Exit code |
|---|---|---|
| A grant gains an entry | `! name — its grant now ALSO allows: …` | 1 |
| A grant is removed | `! name — its grant was REMOVED (no grant: limited only by its own needs)` | 1 |
| A grant loses an entry | `- name — its grant no longer allows: …` | 0 |
| A grant is added to a dependency | `- name — now granted: …` | 0 |

Grants are compared entry by entry, as scopes: replacing `IO.Network` with the
narrower `IO.NetConnect("a.test")` is a narrowing, and a reordered list or a
path with a trailing `/` is no change. An entry that is not `needs` syntax is
compared as text, so it counts as new. A
grant written in a dependency's own `forge.toml` (a nested grant, which limits only
that dependency's calls) is listed as `grant from <pkg>'s forge.toml applied (…)`,
or `not applied: not installed` when the granted package is missing.

### `--inferred`: what the code uses, not what it declares

`forge audit --inferred` runs `march caps` over each dependency to infer the
capabilities its own code uses, instead of reading its `needs` declarations.
A capability reached through a stdlib function counts. One reached through
another dependency's *function* does not: it is listed under that dependency.
It also needs every dependency to typecheck. (It was written to
catch a capability builtin called directly with no matching `needs`, which
the compiler only warned about before 2026-08-06; that is now a compile error.)

- **Toolchain check.** `march caps` first shipped in march 0.3.0 (nightly
  2026-08-05). Before analyzing anything, the audit checks that the toolchain's
  `march` supports it. If it does not, the audit stops with one error that
  names the toolchain's path and version. Without this check, every
  dependency would be reported as not analyzable and nothing would point at
  the compiler.
- **Cache.** Each analysis loads the whole stdlib plus the dependency's tree.
  Results are cached under `.forge/audit-cache/`, keyed on the dependency's
  files, every file on its lib path, and the compiler. A repeat audit therefore
  re-analyzes only a dependency whose inputs changed, or every dependency after
  a toolchain change. A cached result prints exactly what a fresh one would.
  Only successful analyses are cached, and deleting the directory is always
  safe.
- **Dependencies that do not typecheck** are listed as `NOT ANALYZABLE`, with
  the compiler's reason. They fail the audit, and `--record` refuses to write a
  baseline while any exist, because an unknown set must never be recorded as
  "asks for nothing".

To adopt the gate before your whole dependency graph typechecks, pass
`--allow-unanalyzable`:

```
$ forge audit --inferred --allow-unanalyzable
capabilities unchanged across 3 analyzable dependencies

1 dependency NOT ANALYZABLE — capability set unknown (excluded from the gate by --allow-unanalyzable):
  ? conduit — NOT ANALYZABLE
      conduit: capability set could not be computed (march caps exited 1)
      …
```

The gate then covers only the analyzable dependencies. Every unanalyzable one
is still listed with its reason on every run. `--record` leaves unanalyzable
dependencies out of `forge.caps.lock` and keeps any set recorded for them
earlier. The check sets their baseline entries aside, so they are reported
neither as removed nor as unchanged. The flag only applies with `--inferred`.

---

### Which program reads the declarations

`forge audit` asks the project's own toolchain for two things: the `needs`
each dependency's source declares (`march caps --declared DIR...`) and how two
grants compare (`march caps --grant-diff`). Both parse only, so the declared
audit stays fast. A toolchain from before these two commands cannot answer;
forge then reads the declarations with the parser it was built with, and the
report is the same.

## What this does and does not prove

This section is the important one. A capability report that is trusted further
than it deserves is more harmful than no report, because it converts an open question
into a settled one.

### It proves

- **A change in declared authority is surfaced, transitively.** Every
  dependency, including dependencies of dependencies, is traversed and compared.
- **The comparison is exact.** Capability paths are compared as declared. There
  is no fuzzy matching and no heuristic scoring to tune.
- **Attribution is per-dependency.** You learn *which* package changed, not just
  that your application's total authority moved.
- **The default compiler checks back the declarations.** The upper limit
  checks reached capabilities against module `needs`, including calls through
  stdlib wrappers. Its trust assumptions are documented separately.
  [Capability Threat Model]({{ site.baseurl }}/docs/capability-threat-model/)

### It does not prove

- **That a dependency built with `--no-cap-strict` declared everything.**
  With the upper limit turned off, a call through a stdlib wrapper is no
  longer checked against `needs`. `forge audit` reads source, not build
  flags, so it can't tell; `forge cap inspect --strict` on the binary can.
- **What the code does with a capability.** `IO.Network` covers a telemetry ping
  and an exfiltration channel equally. The audit narrows *what is possible*; it
  does not characterise intent.
- **Anything past an `extern` block.** A dependency that calls into C declares
  `IO.Foreign`, and the compiler's knowledge stops at that boundary. The C can
  do anything the process can. Treat `IO.Foreign` as *"the list above is no
  longer complete"* rather than as one more row.
- **That the shipped artifact matches this source.** `forge audit` reads the
  dependency sources resolved into your project. If you want a statement about a
  binary, including one built elsewhere, that is
  [`forge cap inspect`](#auditing-a-compiled-binary), which reads what the
  compiler actually emitted rather than what the source claims.
- **Anything about non-March dependencies.** A package that vendors a shared
  library is described by its March declarations only.

### Threat model

| Threat | Covered? |
|---|---|
| Dependency update silently widens **declared** authority | **Yes**: this is the case it exists for |
| A new transitive dependency arrives with capabilities | **Yes**: reported as an addition |
| A dependency uses a `Cap(X)` value it did not declare | **Yes**: compile error, at build time |
| A dependency calls a capability builtin it did not declare | **Yes**: compile error, at build time (a warning before 2026-08-06) |
| A dependency calls C (`extern`) without declaring `IO.Foreign` | **Yes**: compile error, at build time (a warning before 2026-11-06) |
| Baseline edited to hide a change | Partly: the edit is in your diff, reviewed like any other |
| Effects through `extern` C, `dlopen`, or raw syscalls | **No**: reported as `IO.Foreign`, which constrains no behaviour |
| A dependency that misuses a capability it validly possesses | **No**: out of scope for any capability system |

For a binary built elsewhere, or with checks turned off, `forge cap inspect` on
the built binary is the stronger check: it reads capability markers the compiler
emitted and capability-bearing runtime symbols that persisted through
dead-stripping, so a capability shows up there whether or not it was declared.

---

## Auditing a compiled binary

`forge audit` reads source declarations. To ask what a *built artifact* possesses,
including the effect of dead-stripping, and evidence that does not depend on
trusting the source tree, use `forge cap inspect`:

```
$ forge cap inspect ./build/myapp
$ forge cap inspect ./build/myapp --deny IO.Network
$ forge cap inspect ./build/myapp --allow-only IO.Console,IO.FileRead
```

It cross-checks capability markers the compiler emitted, capability-bearing
runtime symbols remaining after dead-strip, and an embedded manifest when present. The
gate is fail-closed: `--deny` and `--allow-only` fail on a binary with coverage
that is not full, and foreign code requires an explicit `--allow-foreign`.

It also reports **which module** performs each capability's IO, not just that
the binary performs it:

```
Capabilities — ./build/myapp
  IO.Console              [march_print]
  IO.FileRead             [march_file_read]

Attributed to
  IO.Console            MyApp
  IO.FileRead           Conduit.Store
```

That is the difference between "this binary reads files" and "this binary reads
files *because of this dependency*". Attribution is computed before inlining:
by codegen time a small dependency function has been folded into its caller, and
attributing there would credit the dependency's IO to your application. A
capability reached only through an indirect call is reported as *unattributed*
rather than omitted.

Add `--strict` to re-check the capability upper limit on a binary you did not build:

```
$ forge cap inspect --strict ./build/myapp
forge cap inspect: module `HostileDep` uses `IO.FileRead` but does not declare `needs IO.FileRead`
```

Binaries carry each module's declared `needs` alongside its measured use, so the
two can be compared without the source. It fails closed on a binary that includes
no attribution, rather than reporting a clean upper limit for one with an upper
limit that cannot be read.

Use both. `forge audit` tells you which dependency changed and does so before
anything is built; `forge cap inspect` tells you what the artifact you are about
to ship actually includes, and which module in it is responsible.

### Reading is not enforcing

Both commands on this page *read*: they report authority, they do not restrain
it. The one place a capability declaration is *enforced* at build time is the
capability upper limit, which fails the build when any module's emitted code uses
a capability it did not declare, including a dependency that never opted in.
It is on by default; `--no-cap-strict` turns it off.
See [capability upper limits]({{ site.baseurl }}/docs/capabilities/#cap-strict).

The rows above marked "constrains no behaviour" (`IO.Foreign`, raw syscalls) are a limit of *reading a declaration or a symbol
table*, not a limit of what March can enforce. To turn the declared set into an
actual OS-level confinement, one that bounds even `extern` C and raw syscalls
because it confines the whole process, see [OS-level
enforcement]({{ site.baseurl }}/docs/capability-enforcement/#os-level-enforcement-sandboxing-the-compiled-binary):
`forge cap run` (a sandbox forge installs around the binary) and `--cap-sandbox`
(a deny-default profile the binary installs on itself at startup).

---

## See also

- [Capabilities]({{ site.baseurl }}/docs/capabilities/): the language feature
  these tools report on
- [Capability Enforcement]({{ site.baseurl }}/docs/capability-enforcement/):
  [OS-level enforcement]({{ site.baseurl }}/docs/capability-enforcement/#os-level-enforcement-sandboxing-the-compiled-binary)
  (`forge cap run`, `--cap-sandbox`) that turns a declared set into a real sandbox,
  and node-local hot-deploy admission control
- [Capability Threat Model]({{ site.baseurl }}/docs/capability-threat-model/):
  the one page that states what the capability system guarantees, assumes and
  does not cover
- [Safety by Construction]({{ site.baseurl }}/docs/safety-by-construction/):
  how capabilities sit alongside the other safety axes
- [FFI]({{ site.baseurl }}/docs/ffi/): the `extern` boundary, and why analysis
  stops there

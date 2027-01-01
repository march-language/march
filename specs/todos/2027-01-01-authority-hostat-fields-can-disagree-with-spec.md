# `Authority.HostAt`: the decoded fields can disagree with the spec

**Filed:** 2027-01-01, found while proving
`specs/progress/2027-01-01-authority-path-host-walk-laws.md`.

`HostAt(spec, host, wildcard, port)` holds a host scope twice: the spec as written, which
`subset` reads (`arg_subsumes`, `host_subsumes`), and its pattern decoded once, which `admits`
reads (`arg_decides`, `host_at_permits`). `parse` builds the two from one text (`scope_arg`), so
they agree. The constructor is public, and nothing checks a value built by hand:

```
subset([CapEntry("IO.NetConnect", HostAt("a.com", "b.com", false, 0))],
       [CapEntry("IO.NetConnect", Hosts("a.com"))])                       = true
admits([CapEntry("IO.NetConnect", HostAt("a.com", "b.com", false, 0))],
       "IO.NetConnect", "b.com:443", "/")                                 = true
admits([CapEntry("IO.NetConnect", Hosts("a.com"))], "IO.NetConnect", "b.com:443", "/") = false
```

The same in the interpreter and natively (the C twin reads the same fields).

**Where it matters.** Nowhere the compiler or the runtime builds a scope: every layer comes from
`parse`. A program that builds `HostAt` itself and passes it to `Authority.subset` or
`Authority.admits` gets answers that do not fit together. The laws `scope_monotone` and
`subset_admits` are stated for well-formed scopes (`arg_wf`) because of it.

**Options.** (a) `arg_subsumes` answers `false` for a `HostAt` whose fields are not its spec's
pattern, in March and in the C twin; then the laws hold for every value. (b) Make the
constructor private to `Authority` (programs build host scopes with `parse` or `Hosts`). (c)
Document it.

The same note covers a `Hosts` or `HostAt` whose spec does not decode (`Hosts("")`,
`Hosts("a b")`): it is inside nothing, itself included, so `subset(a, a)` is `false` for a list
that holds one.

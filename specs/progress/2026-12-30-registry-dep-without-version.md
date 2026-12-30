# A registry dependency without a `version` is explained

Logged and done 2026-12-30.

`depot = { registry = "forge" }` is read as version `"*"`, and `forge deps` then complained about an
invalid `"*"` that nobody wrote. It now says what is missing and what to write:

```
error: depot: the dependency does not say which version it needs; version = "~> 0.10" would take the newest release
```

It stays an error. Treating it as "any release" would let a later `forge deps` cross a breaking one.
The change is in `forge/lib/cmd_deps.ml`; `forge add` writes the same requirement
(`Registry_query.requirement_for`).

**Tests.** `forge/test/test_outdated.ml`, "no version".

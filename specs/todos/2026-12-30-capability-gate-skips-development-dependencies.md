# The capability gate does not look at development dependencies, and says they are fine

`Cmd_audit.collect` walks `[deps]` only. `forge add --dev evil`, where `evil`
declares `needs IO.Network`, in a project with a `forge.caps.lock`:

```
capabilities: no new authority requested (evil)
done.
```

Nothing read `evil`. The same goes for `[dev-only-deps]` and `[test-deps]`, and for
`forge deps` after an edit of those tables. These packages run on the machine of
whoever runs `forge test`.

Two ways out:

- walk the other tables too, and mark their entries in `forge.caps.lock`; an
  existing baseline then needs a new `forge audit --record`;
- or keep them out, and say so: `not checked: evil (a development dependency)`.

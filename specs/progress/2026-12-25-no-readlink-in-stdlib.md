# The stdlib cannot read where a symbolic link points

`File` and `Dir` have `exists`, `stat`, `list`, `delete`, `rename`, but nothing
that returns the target of a symbolic link (POSIX `readlink`), and nothing
that makes one (`symlink`). `File.exists` follows links, so a program cannot
even tell a dangling link from a missing file.

forge keeps the active toolchain as a link, `~/.march/current ->
versions/<tag>`, and reads the tag from the link's target
(`Toolchain.global_version`). The March port
(`forge/march/toolchain.march`, `link_target`) runs the `readlink` program and
drops the line break it prints:

```march
match Process.run("readlink", [path]) do
  Ok(Ok(r)) -> ...Process.stdout(r)...
  _ -> None
end
```

That costs a process per lookup, needs `readlink` on `PATH`, and is wrong for
a target that ends in a line break.

Wanted, next to `File.exists`:

- `File.read_link(path) : Result(Result(String, FileError), CapError)`
  (`IO.FileRead`);
- `File.symlink(target, path)` (`IO.FileWrite`), which
  `forge toolchain use` needs before it can move.

## Done (2026-12-26)

`File.read_link`, `File.symlink` and `File.real_path` exist
(`specs/progress/2026-12-25-stdlib-run-inherit-links-real-path-write-err.md`).
`forge/march/toolchain.march` reads the active toolchain with
`File.read_link`; the `readlink` program is no longer run.

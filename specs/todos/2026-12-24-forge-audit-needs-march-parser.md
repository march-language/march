# forge in March: `forge audit` needs a way to read `needs` from March source

`forge audit` (`forge/lib/cmd_audit.ml`) cannot move to `forge/march/` by the
steps in `forge/march/README.md` yet. Most of it is logic over files the March
project loader reads or could read (`forge.caps.lock`, the grants in
`forge.toml`, the diff against the baseline). One part is not:

```ocaml
let parse_file path : A.decl list option =
  try ... Some (March_parser.Parse.module_of_lexbuf lexbuf).A.mod_decls
  with _ -> None
```

`caps_of_dir` parses every `.march` file a dependency ships with the
compiler's own parser and collects the `DNeeds` declarations, nested modules
included. A file that does not parse contributes nothing. forge is linked
with the parser; a March program is not, and there is no March parser written
in March.

A scanner that looks for the word `needs` would not be the same command: it
would disagree with the parser on a file that does not parse, on `needs`
inside a string, a comment or a doc block, and on scopes such as
`IO.FileRead("/etc/app")`. The audit is a security check, so "nearly the
same" is not good enough to hand over.

Ways forward, in the order of how little they need:

1. A compiler command that prints a file's declared capabilities, one per
   line (`march --dump-needs FILE`, or a `march query` form), which
   `forge-march` runs once per dependency. Small, but forge then needs the
   `march` binary for the declared mode too, which it does not today, and one
   process per file is slow, so it should take a directory.
2. The March lexer and parser as a March module. This is the same work the
   compiler needs for self-hosting, so it should be done once, there.

The rest of the command also needs, in `forge/march/`:

- `Project.dep_entries` and `Project.grant_of` (the grants; the checks that
  reject a bad grant are ported, the values are not kept);
- `Resolver_lockfile` (reading `forge.lock`), for `gate_dependency_change`;
- writing files (`forge.caps.lock`, the cache under `.forge/audit-cache`) and
  a digest of file contents for the cache key;
- running `march caps` for `--inferred` (`Cap_package`), and `Toolchain`.

The `--laws` and `--release` forms are separate commands in all but name
(`run_laws`, `Cmd_audit_release`) and can move on their own.

`forge lint` (`forge/lib/cmd_lint.ml`) waits for the same thing: its rules
(`lib/lint/`) run over the parser's syntax tree. The rest of the command (the
`.march-lint.toml` reader, the file walk, the report) could move, but the
rules are the command.

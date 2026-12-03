# A path scope on a nested module is not checked

Found 2026-11-10 (ocap phase 3 probes). `cap_scope_violation` fires for a literal path outside
a path scope on the ENTRY module, but not when the scoped `needs` is on a nested module (here the
parent declares the capability unscoped; under `march check`, which nests every file's module in a
synthetic one, the same happens with no parent declaration at all):

```march
mod Main do
  needs IO.Console, IO.FileRead
  mod R do
    needs IO.FileRead("/srv/data/")
    fn r() : String do
      match file_read("/etc/hostname") do
        Ok(s) -> s
        Err(_) -> ""
      end
    end
  end
  fn main(c : Cap(IO.Console), f : Cap(IO.FileRead)) do println(R.r()) end
end
```

Every mode accepts it, `--compile` included. The path-scope walk is in
`lib/typecheck/typecheck_caps.ml` (`literal_path_uses` and the `mod_need_scopes` filter);
check which module's scopes `env.mod_need_scopes` holds when the nested module's bodies are
walked. `test/test_cap_mode_parity.ml` skips `path_scope` under `march_check` for this.

## Done (2026-12-02)

The literal-path check (`lib/typecheck/typecheck_caps.ml`, path-scope violations) judged a
module's code against `env.mod_need_scopes`, which for a nested module holds the enclosing
module's declarations. It now uses the module's own (`declared_scopes_of decls`), as
`check_name_scopes` already did, and reads every body of the module's own code
(`module_own_exprs`: functions, lets, actor handlers, impl methods, tests), not only
functions and lets. A nested module declares its own `needs` (an undeclared use is
`cap_ceiling`), so its own declarations are the whole story.

Red on main: the repro above, and the same with `File.exists` in a nested module and in a
nested actor handler, passed `--check` (re-run with this branch's tests on main 7bb13f328:
"a nested module is judged by its own scope" fails, "should have been rejected but was
accepted"). Now each is `cap_scope_violation` ("... which is
outside it"); `test/test_cap_scope.ml` "a nested module is judged by its own scope", and
`test/test_cap_mode_parity.ml` runs `path_scope` under `march check` and in the REPL (both
skips, which pointed here, removed). No run-time cost: a compile-time check.

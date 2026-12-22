# `[P4]` A `use` in the middle of a module: backends disagree with the typechecker (2026-12-22)

Found while fixing `specs/progress/2026-12-21-later-glob-import-first-wins-compiled.md`. The
typechecker reads a module's declarations in order, so a `use` covers what follows it. With two
file modules `Aa` and `Bb`, each exporting `pick`:

1. A second `use` between two fns.

   ```march
   mod Two do
     use Aa.*
     fn r() : String do pick() end
     use Bb.*
     fn s() : String do pick() end
   end
   ```

   `r` should call `Aa.pick`. Compiled code does. The interpreter calls `Bb.pick` from both: a
   module fn reads the module's final environment (`inner_ref` in `Eval.eval_decl`'s `DMod`
   arm). If the two fns have different types this is a runtime type error in a checked program.

2. A `use` before a nested module of the same name.

   ```march
   mod Aft do
     use Aa.*
     mod Aa do
       fn pick() : String do "Aft.Aa.pick" end
     end
     fn r() : String do pick() end
   end
   ```

   The interpreter calls the file module's `Aa.pick`. Compiled code calls `Aft.Aa.pick`:
   lowering resolves the bare name to `Aa.pick`, then `Lower_decls.rename_scoped_vars` takes
   that for a reference to the nested module and qualifies it.

Fix direction for 1: freeze the names an earlier fn sees when a later `use` rebinds them. For 2:
mark names that came from an import so `rename_scoped_vars` leaves them alone.

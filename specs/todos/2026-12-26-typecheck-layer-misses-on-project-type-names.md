`[P4]` **Adding or renaming a type in the project misses the dependency typecheck layer**

`specs/features/typecheck-layer.md`. The layer key holds the nominal-identity tables
(`Typecheck_nominal.layer_key_view`): the name-keyed tables whole, the span-keyed ones without
the project's own spans. The name-keyed tables list every type of the program, so a new project
type changes the key even when no dependency type is affected. The next two builds are then a
whole-program check and a layer build.

Narrow the view to what the dependency check can read: the identities and display names of types
declared in dependency or stdlib files, plus the short names that collide with one of them. A
project type whose short name no dependency or stdlib type shares would then leave the key alone.
Needs a test in `test/test_typecheck_layer.ml` for both directions: a colliding name must still
miss.

Same shape, smaller: the key holds the whole command line, so adding a file to `march check`'s
list misses.

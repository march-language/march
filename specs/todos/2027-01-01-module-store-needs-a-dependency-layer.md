`[P3]` **The store of typechecked modules works only on top of a dependency layer**

`specs/features/typecheck-module-store.md`. A project with no dependency outside its own directory has
no layer (`Stage_typecheck.dependency_roots` is empty), so `MARCH_TYPECHECK_MODULES=1` does nothing for
it. The store needs two things from the layer: a key for everything the modules are checked on top of,
and a fixed last type-variable number below which numbers mean the same in every build.

The cached stdlib environment could give both: its digest is the key, and its counter the number. What
to check first: that the stdlib's environment and its tables are the same value in every build that
loads the cache, as the layer's are, and that a build which typechecks the stdlib itself keeps out.

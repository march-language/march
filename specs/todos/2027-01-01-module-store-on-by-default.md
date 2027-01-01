`[P2]` **Decide whether the store of typechecked modules is on by default**

`specs/features/typecheck-module-store.md`. It is opt-in (`MARCH_TYPECHECK_MODULES=1`). Before it is the
default: a period of use with `=verify` on real projects, the macOS numbers, and the cost of the first
build that fills the store. The change is one line in `Stage_typecheck.modules_mode`, plus `=0` to turn
it off, and is the maintainer's decision.

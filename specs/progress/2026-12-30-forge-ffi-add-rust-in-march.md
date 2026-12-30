# `forge ffi add-rust` in March

2026-12-30. Part of round 4d of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/cmd_ffi.march` writes the crate; `add_rust_here` in `forge/lib/cmd_ffi.ml` is
the fallback. `forge ffi gen-c` stays in OCaml until D1 of the plan is decided for it.

Fixed in both:

- A second run replaced the author's `src/lib.rs` and `Cargo.toml` with the template. It
  stops, and names the file that is there.
- The `[ffi.rust]` lines it prints had the crate's name for `crate`, which is a path.
- `--dir a/b` failed when `a` did not exist, with an error that named no file.

Test: `forge/test/test_forge_march.ml` ("forge ffi add-rust writes the same crate from both").

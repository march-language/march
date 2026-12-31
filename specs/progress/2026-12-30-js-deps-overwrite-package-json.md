# `forge build --target js` overwrote a hand-written package.json

2026-12-30. Found while porting `ensure_js_deps`; in `forge/lib/cmd_build.ml` and in
`forge/march/prepare.march`.

When package.json did not hold every `[js_deps]` entry, spelled exactly
`"name": "version"`, forge wrote the whole file anew. `scripts`, `devDependencies` and
packages added with `npm install` were lost, and a file with no blank after the colon was
overwritten on every build.

A package.json that is there is the author's now: forge runs
`npm pkg set 'dependencies[NAME]=VERSION'` for the entries that it lacks. npm keeps the
rest and the indentation. When npm cannot read the file, the build stops with npm's
message, and the file stays as it is. Without a package.json, forge writes one as before.

Test: `forge/test/test_forge_march.ml`, "what a build needs before its compile is prepared
the same from both".

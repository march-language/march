# `forge build --target js` overwrites a hand-written package.json

`[P2]` Found 2026-12-30 while porting `ensure_js_deps` (`forge/lib/cmd_build.ml`,
and the same behaviour in `forge/march/prepare.march`).

When package.json does not hold every `[js_deps]` entry, spelled exactly
`"name": "version"`, forge writes the whole file anew: name, version, type and
the dependencies of forge.toml. Everything else in it is lost: `scripts`,
`devDependencies`, packages added with `npm install`.

    # forge.toml: [js_deps] preact = "^10.0.0"
    echo '{ "scripts": { "dev": "vite" } }' > package.json
    forge build --target js     # "scripts" is gone

The entry also counts as missing when it is written without the blank after
the colon, so a file formatted by another tool is overwritten on every build.

Suggested: read the JSON, set only the `[js_deps]` entries under
`dependencies`, and write it back; refuse, with a message, when it is not JSON.

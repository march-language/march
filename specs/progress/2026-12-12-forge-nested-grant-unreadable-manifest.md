# forge no longer drops a nested grant it cannot read

Fixed 2026-12-12. A deferred minor from the nested-grants final review (PR #1484,
specs/progress/2026-11-22-ocap-nested-manifest-grants.md).

`Cmd_build.nested_grant_lines` reads each dependency A's own forge.toml for the grants it
makes. When `Project.load_from_dir` failed on it (a syntax error, a key this forge does not
know), the function returned no lines: A's grants were dropped without a word, and A's calls
into its dependency B ran unlimited. The build went on whenever B was loaded anyway, for
instance because the app depends on B directly.

Now an unreadable dependency manifest that mentions `grant` is a `Grant_error`, naming the
manifest, the package and the parse error. One that mentions no grant is still tolerated,
as the transitive dependency scan (`collect_transitive_deps`) tolerates it, so a build that
worked before and has no grant at stake keeps working.

Ruling kept from the review: a granting package that is not installed stays silent. Its
code is not on the path either, so there is nothing for its grant to limit.

Tests: `forge/test/test_forge_grants.ml`, "a nested grant in an unreadable manifest" and
"an unreadable manifest that grants nothing".

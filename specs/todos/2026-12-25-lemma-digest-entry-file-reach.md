# A stdlib lemma's manifest digest covers different files when a stdlib file is the entry

**Logged:** 2026-12-25. **Found while:** adding the `~dl` sigil
(`specs/progress/2026-12-25-checked-datalog-rules.md`).

## What happens

`stdlib/lemmas.verified` admits a stdlib lemma without proving it again when
the digest of the files the lemma reaches still matches
(`lib/refinecheck/refine_check.ml`, near `lemma_digest`).

CI's `refinecheck` job caps the skipped obligations of

```
march --check --stdlib-source --refine-report stdlib/list.march
```

at 84. In that run `List` is the entry file, not a loaded stdlib module.

A one-line function in `stdlib/sigil.march` that called into `Datalog`
(`fn dl(content) do Datalog.of_string_exn(content) end`) moved that count
from 79 to 96:

- `ValueLaws.law_cli_get_bool` reached 5 files before and 16 after. The
  new ones (`bigint`, `bytes`, `decimal`, `dist_link`, `msgpack`, `option`,
  `prelude`, `result`, `simd`, `udp`, and the synthetic file `<none>`) have
  no call path from `Cli`.
- So its digest no longer matched the manifest, and it was proved again.
- By reduction that cannot work in this run: `unbound variable: List.find`,
  because `List` is the entry module. Same for the other `law_cli_*`,
  `law_stats_*` (`unsupported primitive or effect: List.sort_by`),
  `law_diagnose_*` and `law_frame_agg`: 18 laws in all.
- One law went the other way: `law_sessionap_role_name` is skipped on
  `main` and trusted with the change.

With any other entry file the digests are the same as the manifest's
(`scripts/gen-lemma-manifest.sh --check` was fresh), so user programs are not
affected. The same function body without the call into `Datalog` left the
count at 79.

## What is not known

Why a call from `Sigil` into `Datalog` changes what a `Cli` law reaches when
`List` is the entry. The extra files look like every module that has a
function of some short name, which suggests a bare-name lookup among the
entry module's functions, but that was not traced.

**2027-01-02, one more case, and it points at a bare name.** `println` in `stdlib/prelude.march` now calls
`to_string` instead of `show`. Since then `UnrestrictedLaws.stdout_registration_key`, which reaches `println`, misses
its digest and is proved again when the entry is `bigint`, `bytes`, `char`, `decimal`, `iolist`, `json`, `scope`,
`toml`, `uri`, `uuid`, `xml` or `yaml`. Each of them declares a `to_string`. With any other entry the digest matches.
So the prelude's bare `to_string` seems to reach the entry module's function of that name. Found with
`scripts/oracle-base.sh refine`; small repro: `MARCH_STDLIB=stdlib march --check --refine-report
--refine-report-sites=all stdlib/char.march`. The lemma is proved, so nothing is lost there but time.
A user's program cannot do it: a top-level `to_string` is refused (`prelude_collision`).

## Why it matters

The ceiling is meant to catch contracts that stopped being checked. A count
that moves by 17 for a reason that has nothing to do with any contract makes
a rise hard to read, and it already hides one skip on `main`.

## To do

- Trace the reach of one law (`law_cli_get_bool`) in the `List`-entry run
  and find the edge that should not be there.
- Or measure the ceiling on an entry file that is not a stdlib module, with
  the stdlib's own obligations still counted.

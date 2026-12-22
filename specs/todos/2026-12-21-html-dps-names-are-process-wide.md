`[P3]` **`Html_dps` numbers its names from a counter that lives as long as the process**

`lib/tir/html_dps.ml`'s `counter` (`fresh base` → `<base>$hb<n>`) is never reset and is shared by
every function the pass rewrites. It mints locals (`$xs$hb4`, `$h$hb5`, `$sv$hb7`, `$r$hb9`,
`$panic$hb2`) and, unlike the other passes, **symbols**: `<owner>$slot$hb<n>`,
`<owner>$each$hb<n>` and `<g>$hbslot$hb<n>`. So in a program that renders `Html` natively, an edit
to one template function renames the helper functions of every template after it, and with them
the text of every unit that calls one. It was left out of the 2026-12-21 per-function numbering
(`specs/progress/2026-12-21-tir-counters-per-function.md`) for that reason: restarting the count
per function would give two owners the same symbol.

Why a plain per-function reset is wrong here: `<g>$hbslot$hb<n>` is a clone of **another**
function `g`, made while walking the owner, and its body is translated with `owner = g`, so a
`<g>$slot$hb<n>` minted inside it belongs to whichever template reached `g` first. Two templates
that both specialise `g` would each mint `g$hbslot$hb1`.

What it needs: number per candidate function (the `fd` of `Html_dps.run`'s loop, the root of the
walk) and put that root in every symbol the walk mints, the way `Tir_names.lam_uid` puts the host
in a lambda's uid (`<base>$hb<k>_<structural_tag root>`). Check the consumers of the `$hb` suffix
first (`hb_name`, `Provenance.Clone_of (_, "hb-slot")`, the emitter's `hb_` builtins). Gate it on
`Tir_names.fn_local_counters` so release IR does not move.

Scale: 2 of the 644 programs of the IR corpus carry a `$hb<n>` name
(`test/native/h_sigil_dps.march`, `h_sigil_concat_fusion.march`). An application that renders
pages is where it matters; measure on forgepm before and after
(`specs/plans/2026-12-21-compiler-speed-parallel-plan.md`, package B2b's unit-stability pins).

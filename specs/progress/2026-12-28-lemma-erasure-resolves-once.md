# Lemma and ghost erasure resolves the program once

Before lowering, a compile erases proof code from two lists of declarations: the user's own (for the
allocation contracts) and the whole program. Each erasure resolved names over the whole program again,
stdlib and dependencies included: two scans for lemma names, two ghost checks. On forgepm that was
0.65 s, inside the `lower` stage of `--timings`, where nothing named it.

- `bin/main.ml`'s `lemma_eraser` resolves once and is applied to both lists. `Ghost.erase` is now
  `Ghost.prepare` (resolve) and `Ghost.erase_prepared` (apply).
- The lemma scan built the set of every name the program binds, to ask it about some 130 lemma names.
  It now strikes taken names off a table of the lemma names (`Lemma_erase.iter_binders`), and
  `drop_unreferenced` does the same with mentions.

What is erased does not change.

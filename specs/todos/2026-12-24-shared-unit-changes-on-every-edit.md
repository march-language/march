# The shared unit of a split hot-reload build changes on every edit

Logged 2026-12-24, from package B2b
(`specs/progress/2026-12-24-emitter-counters-per-function.md`).

Under `MARCH_UNITS`, the first unit is the shared unit: `main`, the hot-reload
slot publishes, the manifest, the atom table, and the first part's functions.
In a `--hot-reload` build its text changes on every edit, because it holds

- `@__march_hcr_manifest` (every slot's impl hash),
- one `@.hr_hash<id>` string per slot,
- the `@<fn>$hr_slot` id constants (they move when a slot is added or removed).

With `MARCH_UNITS=module` it also holds the functions of the first source
file, so the object store (package B5) recompiles those on every edit. On
forgepm the shared unit is the largest single unit.

Options, for B4 or B5 to pick from:

1. Give the program-wide tables a unit of their own, with no user functions
   in it (placement, package B4).
2. Number string constants so that a table that changed does not rename the
   constants after it.

Also open: string constants number per unit, so a new literal renames the
later constants of its unit (117 to 619 functions on forgepm). That costs
nothing while the store works per unit; it would matter for a store that
works per function.

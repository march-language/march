(** Which capability builtins are capability OPERATIONS (checked at run time
    through [Authority.check]), which are USES of something already opened,
    and which are runtime-internal.  The ocap phase 1 classification
    (specs/plans/2026-11-10-ocap-p1-result-plan.md, Inventory), from §6 of
    specs/2026-11-10-object-capability-design.md: using a handle needs no
    authority, opening one does.

    Total over [builtin_cap_table] (lib/typecheck/typecheck_builtins.ml): the
    freshness test in test/test_cap_ops.ml fails on a capability builtin with
    no row, or a row naming no builtin. *)

type cls =
  | Checked of { entry : string list; gated : bool }
      (** A capability operation.  Every stdlib function that calls it must
          call [Authority.check] first (test/test_cap_check_coverage.ml).
          [entry] are the public stdlib functions a program calls instead,
          the first being what the stdlib-only gate suggests ([] for a row
          in [no_entry_point]).  [gated] is
          whether user code may no longer call the builtin directly: false
          for builtins ocap phase 2 wraps in handle types and gates itself. *)
  | Use
      (** Operates on a value an earlier, checked operation produced (a
          socket, a table handle, an open process): needs no authority. *)
  | Internal
      (** Runtime plumbing called only from private stdlib functions; the
          authority behind it is checked where the feature starts. *)

val table : (string * cls) list
(** Keyed by builtin (March) name. *)

val classify : string -> cls option

val gated : (string * string list) list
(** The [Checked { gated = true }] rows: builtin name and entry points. *)

val shadowed_by_stdlib : string list
(** The [gated] rows the stdlib-only gate leaves alone
    (specs/progress/2026-11-10-ocap-p1-gate-raw-capability-builtins.md).
    [println]: [Prelude.println] shadows the builtin, so a user call already
    reaches the checked stdlib function.  [random_bytes] used to be listed
    too, but a bare user call resolved to the raw builtin, so it is gated
    like the rest (specs/progress/2026-11-17-ocap-raw-random-bytes-ungated.md). *)

val rename_differs : (string * string) list
(** The [gated] rows whose first entry point lines up in type but is not a
    drop-in replacement, each with why: the [stdlib_internal] diagnostic
    offers no fix for these ([Typecheck.stdlib_only_fix]) and its hint
    carries the reason ([stdlib_only_hint]). *)

val no_entry_point : (string * string) list
(** The [gated] rows with no entry point ([entry = []]), each with the hint
    the stdlib-only gate gives instead of one: [task_spawn_link], whose
    task/actor link only the interpreter implements. *)

val stdlib_only_hint : string -> string option
(** For a [gated] row, the stdlib-only gate's suggestion: [use `E1`], or
    [use `E1` (or `E2`, ...)] when the row lists several entry points; a
    [rename_differs] row appends its reason in parentheses. *)

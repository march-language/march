(* Capability unforgeability (R3) and monotone attenuation (R4).

   The accept/reject corpus under specs/lang/types/ carries most of these
   checks, because it asserts diagnostic TEXT and reads as documentation.
   What it CANNOT express is the absence of a WARNING: check_types.sh only
   inspects exit status, so an accept file passes whether or not it also
   emitted noise.

   That gap matters here. Check B makes a capability named in a type
   declaration or a `let` annotation count as a USE of that capability. If it
   reported the use for the "is it declared?" question but not for the
   "declared but never used" question, then fixing the error from
   reject/t148 would just trade it for a warning — and a check that always
   leaves a diagnostic behind reads as broken whichever way you write the
   program. Only a test asserting SILENCE catches that, so those live here.

   See specs/2026-08-05-cap-unforgeability-design.md. *)

open Test_helpers

let warnings_mentioning ctx needle =
  List.filter (fun d ->
      d.March_errors.Errors.severity = March_errors.Errors.Warning
      && (try
            ignore (Str.search_forward (Str.regexp_string needle)
                      d.March_errors.Errors.message 0);
            true
          with Not_found -> false))
    (March_errors.Errors.sorted ctx)

(* ── Check B: the new positions count as USES ─────────────────────────── *)

(* A capability named only in a type declaration, with a covering `needs`.
   Must be silent in both directions: no "not declared in needs" error (the
   declaration covers it) and no "declared but never used" warning (the field
   IS the use). Before Check B the field was invisible to both questions, so
   this module would have warned that IO.FileWrite was declared and unused. *)
(* Since ocap phase 7b a `Cap(IO.X)` value is retired, so the capability in
   the type is a proof capability, which a module still covers with `needs`
   (accept/t144 has the same shape). *)
let test_type_decl_position_counts_as_a_use () =
  let ctx = typecheck {|mod DeclUse do
  mod Db do
    proof cap Ready
    fn ready() : Cap(Db.Ready) do mint_cap() end
  end
  needs IO.Console
  needs Db.Ready

  type Handle = { id : Int, tok : Cap(Db.Ready) }

  fn main() needs IO.Console do
    println("declared and used")
  end
end|} in
  Alcotest.(check bool) "covering needs: no error" false (has_errors ctx);
  Alcotest.(check int)
    "capability in a type declaration is a use, so no unused-needs warning"
    0 (List.length (warnings_mentioning ctx "Db.Ready"))

(* Same requirement for an annotation inside a BODY (reject/t151's shape),
   which is a different walk (cap_annots_in_expr, over expressions) from the
   type-declaration one.

   A lambda parameter, not a `let` annotation, and the choice is forced. R2
   (2026-08-05) removed the ambient `root_cap`, so obtaining a
   Cap(IO.FileWrite) VALUE now requires narrowing from Cap(IO) — which means
   declaring `needs IO`, which subsumes IO.FileWrite and makes a separate
   IO.FileWrite declaration redundant, destroying the very thing this test
   measures. A lambda parameter names the capability without needing a value,
   so IO.FileWrite is declared, used exactly once, and used only in a body
   annotation. *)
let test_body_annotation_position_counts_as_a_use () =
  let ctx = typecheck {|mod AnnUse do
  mod Db do
    proof cap Ready
    fn ready() : Cap(Db.Ready) do mint_cap() end
  end
  needs IO.Console
  needs Db.Ready

  fn main() needs IO.Console do
    let take = fn (w : Cap(Db.Ready)) -> 1
    let _ = take
    println("declared and used")
  end
end|} in
  Alcotest.(check bool) "covering needs: no error" false (has_errors ctx);
  Alcotest.(check int)
    "capability in a body annotation is a use, so no unused-needs warning"
    0 (List.length (warnings_mentioning ctx "Db.Ready"))

(* ── Check A: derive rejection is a DESUGAR-time error ────────────────── *)

(* The corpus proves the message text. This proves the CHANNEL: the derive
   rejection is raised during desugar, not typecheck, so a driver that only
   inspects typecheck diagnostics would run a program whose codec was never
   generated. bin/main.ml threads a shared errors ctx through desugar_module
   and exits 1; desugar_has_errors mirrors that. *)
let test_derive_json_over_cap_is_a_desugar_error () =
  Alcotest.(check bool)
    "derive Json over a Cap-bearing type is rejected at desugar time"
    true
    (desugar_has_errors {|mod DeriveCap do
  needs IO
  needs IO.Console
  type Loot = Loot(Cap(IO))
  derive Json for Loot
  fn main() needs IO.Console do
    println("x")
  end
end|});
  Alcotest.(check bool)
    "derive Json over a cap-free type is not"
    false
    (desugar_has_errors {|mod DeriveClean do
  needs IO
  needs IO.Console
  type Loot = Loot(Int)
  derive Json for Loot
  fn main() needs IO.Console do
    println("x")
  end
end|})

(* ── R4: monotone attenuation, regression pin ─────────────────────────── *)

(* No production change accompanies these — attenuation is already monotone,
   enforced structurally through unification rather than by a lattice call
   (cap_narrow demands the PARENT Cap(IO) at its argument, so widening fails
   to unify). They are here because the subsumption direction was written
   backwards twice during the sandbox work and shipped once, and because the
   runtime march_cap_narrow (since removed) was `return cap;`, erasure, since the
   gating is entirely compile-time. A property test over that runtime
   function would assert nothing; this pair is what actually holds the
   direction in place. *)
(* Ocap phase 7b retired `cap_narrow`: the narrowing this pinned as accepted
   is now refused, and `restrict` is how code runs under less authority. *)
let test_attenuation_narrowing_is_accepted () =
  let ctx = typecheck {|mod Narrowing do
  needs IO

  fn main() needs IO do
    let w : Cap(IO.FileWrite) = cap_narrow(cap)
    println("root narrows to a descendant")
  end
end|} in
  Alcotest.(check bool) "cap_narrow is retired" true
    (has_error_with ctx "`cap_narrow` was retired")

let test_attenuation_widening_is_rejected () =
  let ctx = typecheck {|mod Widening do
  needs IO
  needs IO.Console

  pfn widen(c : Cap(IO.Console)) : Cap(IO.FileWrite) do
    cap_narrow(c)
  end

  fn main() needs IO.Console do
    println("should not typecheck")
  end
end|} in
  (* The widening check went with `cap_narrow` (removed after 0.8): the
     widen is still refused, now as the retired builtin it calls. *)
  Alcotest.(check bool)
    "Cap(IO.Console) -> Cap(IO.FileWrite) is still rejected"
    true (has_error_with ctx "`cap_narrow` was retired")

(* ── R3 under return-type dispatch (2026-09-09) ───────────────────────────

   `from_json` return-type-directed dispatch landed, and the design note that
   tracked it says plainly what that changes: what limited the blast radius of
   `from_json`'s unconstrained type was that it could not actually PRODUCE a
   value at run time. Now it can. The guard
   ([Typecheck_caps.check_json_cap_sites]) is what stands between a
   compile-clean program and a working capability forge, and the dispatch
   resolution is written INSIDE that guard's clean branch, on the same solved
   type, so a target can never be derived from a type the check did not see.

   The corpus witnesses (reject/t143, t147, t155) pin the guard. These pin it
   in the configuration that only exists now — several `derive Json` types in
   scope, so dispatch is live rather than inert — and assert the DIAGNOSTIC,
   not merely that something failed. That distinction is not pedantry here:
   [typecheck] checks a module with no stdlib in scope, so a test written with
   `Json.parse` in it passes on the unknown-name error alone and would keep
   passing with the capability check deleted. *)

(* These tests once had to use deliberately distinctive type and field names
   (`A` / `a`) because the record-name index leaked across
   [typecheck] calls in one process and a plain `type A = { a : Int }` here
   made test_compiler.ml's "same-name type collision" case lose its note.
   That leak is fixed (the index is per-check now; see
   specs/progress/2026-09-11-typecheck-record-state-per-check.md), so the
   plain names are back -- and the suite staying green with them is the
   third witness for the fix. *)

let errors_mentioning ctx needle =
  List.filter (fun d ->
      d.March_errors.Errors.severity = March_errors.Errors.Error
      && (try
            ignore (Str.search_forward (Str.regexp_string needle)
                      d.March_errors.Errors.message 0);
            true
          with Not_found -> false))
    (March_errors.Errors.sorted ctx)

(* Two Json derives in scope, so the dispatch machinery is live, and a result
   annotated straight to a capability. *)
let test_forge_direct_cap_result_with_dispatch_live () =
  let ctx = typecheck {|mod ForgeDirect do
  needs IO
  type A = { a : Int }
  type FjdBeta = { fjd_beta : Int }
  derive Json for A
  derive Json for FjdBeta
  fn main() needs IO do
    let forged : Cap(IO) = from_json("{}")
    println("forged")
  end
end|} in
  Alcotest.(check bool)
    "from_json to a bare Cap is refused, and refused AS a forge, with \
     dispatch resolvable"
    true (errors_mentioning ctx "cannot be deserialized" <> [])

(* The capability is not the result type — it is a FIELD of it, and the type
   carries no `derive Json`, so the desugar-time refusal never fires and this
   rests entirely on the type-level sweep. A named record solves structurally
   to a TRecord and [cap_in_solved_ty] walks field types, which is why this is
   caught; a sweep that only looked at the head constructor would let it
   through — and the head is exactly what the new dispatch resolution reads. *)
let test_forge_cap_hidden_in_a_record_field () =
  let ctx = typecheck {|mod ForgeHidden do
  needs IO
  type A = { a : Int }
  type FjdHolder = { fjd_cap : Cap(IO), fjd_n : Int }
  derive Json for A
  fn main() needs IO do
    let h : FjdHolder = from_json("{}")
    println("forged")
  end
end|} in
  Alcotest.(check bool)
    "a capability reached through a record field is refused as a forge"
    true (errors_mentioning ctx "cannot be deserialized" <> [])

(* The feature itself, asserted as SILENCE: two derives in scope and two
   decodes at two different types must typecheck clean. Without this, the two
   refusals above are equally satisfied by a check that refuses everything. *)
let test_resolvable_dispatch_is_accepted () =
  let ctx = typecheck {|mod DispatchClean do
  needs IO
  type A = { a : Int }
  type FjdBeta = { fjd_beta : Int }
  derive Json for A
  derive Json for FjdBeta
  fn main() needs IO do
    let x : A = from_json("{}")
    let y : FjdBeta = from_json("{}")
    println("both")
  end
end|} in
  Alcotest.(check bool)
    "two cap-free decodes at two different types raise no forge diagnostic"
    true (errors_mentioning ctx "cannot be deserialized" = [])

let tests =
  [ Alcotest.test_case "type-decl capability counts as a use" `Quick
      test_type_decl_position_counts_as_a_use;
    Alcotest.test_case "body-annotation capability counts as a use" `Quick
      test_body_annotation_position_counts_as_a_use;
    Alcotest.test_case "derive Json over Cap is a desugar error" `Quick
      test_derive_json_over_cap_is_a_desugar_error;
    Alcotest.test_case "attenuation: narrowing is retired (ocap phase 7b)" `Quick
      test_attenuation_narrowing_is_accepted;
    Alcotest.test_case "attenuation: widening rejected" `Quick
      test_attenuation_widening_is_rejected;
    Alcotest.test_case "forge: bare Cap result, dispatch live" `Quick
      test_forge_direct_cap_result_with_dispatch_live;
    Alcotest.test_case "forge: Cap hidden in a record field" `Quick
      test_forge_cap_hidden_in_a_record_field;
    Alcotest.test_case "resolvable from_json dispatch is accepted" `Quick
      test_resolvable_dispatch_is_accepted;
  ]

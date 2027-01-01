(** Globally-unique constructor tags for same-short-name colliding types.

    Task 1 of the FQN impl-dispatch-identity plan: a colliding type's
    constructors (per [Collision_set.is_colliding], computed by Task 0) must
    get a globally-unique [ce_tag] from a dedicated counter, distinct from
    both the per-type 0-based scheme non-colliding types keep AND the
    actor-message global-tag counter (0x0100_0000+) — so a later runtime tag
    switch (Task 4/5) can tell same-short-name types apart by tag alone. See
    specs/plans/2026-07-20-fqn-impl-dispatch-identity.md. *)

open March_tir

let mk_variant name ctors = Tir.TDVariant (name, ctors)

let test_colliding_types_get_global_tags () =
  let defs = [
    mk_variant "NA.Thing" [("TA", [])];
    mk_variant "NB.Thing" [("TB", [])];
    mk_variant "Solo.Other" [("O", [])];   (* non-colliding control *)
  ] in
  let m : Tir.tir_module =
    { tm_name = "test"; tm_types = defs; tm_fns = []; tm_externs = [];
      tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let ctx = Llvm_ctx.make_ctx ~type_defs:defs () in
  Llvm_toplevel.build_ctor_info ctx m;
  let tag_of key = (Hashtbl.find ctx.Llvm_ctx.ctor_info key).Llvm_ctx.ce_tag in
  Alcotest.(check bool) "NA.Thing.TA tag is global-range" true
    (tag_of "NA.Thing.TA" >= 0x0200_0000);
  Alcotest.(check bool) "NB.Thing.TB tag is global-range" true
    (tag_of "NB.Thing.TB" >= 0x0200_0000);
  Alcotest.(check bool) "NA/NB tags distinct" true
    (tag_of "NA.Thing.TA" <> tag_of "NB.Thing.TB");
  Alcotest.(check int) "non-colliding type keeps per-type tag 0" 0
    (tag_of "Solo.Other.O")

let test_noncolliding_program_byte_identical_tags () =
  (* A program with zero collisions must keep the exact pre-Task-1 per-type
     0-based tag assignment — collision-conditional, always. *)
  let defs = [
    mk_variant "List" [("Nil", []); ("Cons", [Tir.TVar "a"; Tir.TCon ("List", [Tir.TVar "a"])])];
    mk_variant "Other.Foo" [("F", [])];
  ] in
  let m : Tir.tir_module =
    { tm_name = "test"; tm_types = defs; tm_fns = []; tm_externs = [];
      tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let ctx = Llvm_ctx.make_ctx ~type_defs:defs () in
  Llvm_toplevel.build_ctor_info ctx m;
  let tag_of key = (Hashtbl.find ctx.Llvm_ctx.ctor_info key).Llvm_ctx.ce_tag in
  Alcotest.(check int) "List.Nil keeps tag 0" 0 (tag_of "List.Nil");
  Alcotest.(check int) "List.Cons keeps tag 1" 1 (tag_of "List.Cons");
  Alcotest.(check int) "Other.Foo.F keeps tag 0" 0 (tag_of "Other.Foo.F")

let test_monitor_down_metadata_is_seeded_without_source_declarations () =
  let defs = [
    mk_variant "Probe_Msg" [("Probe", [])];
    mk_variant "Ordinary" [("Ordinary", [])];
  ] in
  let m : Tir.tir_module =
    { tm_name = "test"; tm_types = defs; tm_fns = []; tm_externs = [];
      tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let ctx = Llvm_ctx.make_ctx ~type_defs:defs () in
  Llvm_toplevel.build_ctor_info ctx m;
  let tag_of key = (Hashtbl.find ctx.Llvm_ctx.ctor_info key).Llvm_ctx.ce_tag in
  Alcotest.(check int) "Down tag" 0x7f00_0000 (tag_of "Down.Down");
  Alcotest.(check int) "Normal tag" 0x7f00_0001
    (tag_of "DownReason.Normal");
  Alcotest.(check int) "Killed tag" 0x7f00_0002
    (tag_of "DownReason.Killed");
  Alcotest.(check int) "Crash tag" 0x7f00_0003
    (tag_of "DownReason.Crash");
  (* Actor-message tags are a stable hash of the qualified constructor name
     (Llvm_toplevel.actor_msg_tag_table), inside the actor-message range. *)
  let probe = tag_of "Probe_Msg.Probe" in
  Alcotest.(check bool) "actor-message range stays disjoint" true
    (probe >= 0x0100_0000 && probe < 0x0200_0000);
  Alcotest.(check int) "ordinary range stays disjoint" 0
    (tag_of "Ordinary.Ordinary");
  Alcotest.(check int) "Down metadata has three fields" 3
    (List.length
       (Hashtbl.find ctx.Llvm_ctx.ctor_info "Down.Down").Llvm_ctx.ce_fields);
  Alcotest.(check int) "Crash metadata has one field" 1
    (List.length
       (Hashtbl.find ctx.Llvm_ctx.ctor_info "DownReason.Crash").Llvm_ctx.ce_fields)

let test_monitor_reserved_malformed_tir_is_rejected () =
  let defs = [mk_variant "Down" [("Down", [Tir.TInt])]] in
  let m : Tir.tir_module =
    { tm_name = "test"; tm_types = defs; tm_fns = []; tm_externs = [];
      tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let ctx = Llvm_ctx.make_ctx ~type_defs:defs () in
  let rejected =
    try Llvm_toplevel.build_ctor_info ctx m; false
    with Failure _ -> true
  in
  Alcotest.(check bool) "malformed reserved TIR rejected" true rejected

let test_monitor_reserved_source_redeclaration_is_rejected () =
  let errors = Test_helpers.typecheck {|
    mod Test do
      type Down(a) = Down(Int)
      type DownReason = Normal | Crash(Int)
    end
  |} in
  Alcotest.(check bool) "reserved source redeclarations rejected" true
    (March_errors.Errors.has_errors errors);
  let dist_errors = Test_helpers.typecheck {|
    mod DistLink do
      type DownReason = Normal | Killed | Crash(Int) | NodeDown
    end
  |} in
  Alcotest.(check bool) "malformed DistLink exception rejected" true
    (March_errors.Errors.has_errors dist_errors)

let suites = [
  ( "ctor_tags", [
      Alcotest.test_case "colliding types get distinct global tags" `Quick
        test_colliding_types_get_global_tags;
      Alcotest.test_case "non-colliding program keeps per-type tags" `Quick
        test_noncolliding_program_byte_identical_tags;
      Alcotest.test_case "monitor metadata is declaration-free" `Quick
        test_monitor_down_metadata_is_seeded_without_source_declarations;
      Alcotest.test_case "malformed reserved TIR is rejected" `Quick
        test_monitor_reserved_malformed_tir_is_rejected;
      Alcotest.test_case "reserved source redeclaration is rejected" `Quick
        test_monitor_reserved_source_redeclaration_is_rejected;
    ] );
]

(* ── Runtime-built stdlib types keep their tags (todo
   2026-12-20-same-short-name-types-unified) ─────────────────────────────

   The C runtime builds some stdlib values itself (a builtin's
   `Err(NotFound(path))`, `Actor.call`'s `CallFailure`, the authority slot's
   `Layer`s) with each constructor's declaration index as its tag.  A user
   type with the same short name used to make the stdlib type colliding,
   which renumbered it into the collision range, and compiled code then
   matched the runtime's tag 0 against 0x02000000..: SIGSEGV.
   [Collision_set.runtime_built_types] lists the types that keep their
   declaration-index tags; these tests keep that list complete. *)

module A = March_ast.Ast

(** The repo's [name]/ directory, recognised by [marker], a file it holds.
    The name alone is not enough: dune runs this from _build/default/test,
    where "stdlib" can be the staged test/stdlib. *)
let find_source_dir name ~marker =
  match List.find_opt (fun d -> Sys.file_exists (Filename.concat d marker))
          [ name; Filename.concat "../../.." name; Filename.concat "../.." name ] with
  | Some d -> d
  | None -> Alcotest.failf "cannot find %s/ from %s" name (Sys.getcwd ())

let rec files_with_suffix suffix dir =
  Array.to_list (Sys.readdir dir) |> List.sort compare |> List.concat_map (fun f ->
      let p = Filename.concat dir f in
      if Sys.is_directory p then files_with_suffix suffix p
      else if Filename.check_suffix f suffix then [ p ] else [])

(* A stdlib declaration's TIR name: the module path, without `Prelude.`
   (the prelude's types are spliced in at the top level, so `CapLimit`). *)
let tir_name_of_path path =
  match path with
  | "Prelude" :: rest -> String.concat "." rest
  | _ -> String.concat "." path

(** Every type the stdlib declares: [(TIR name, Some ctors)] for a variant,
    [(TIR name, None)] for a record or alias. *)
let stdlib_type_decls () : (string * (string * A.ty list) list option) list =
  let out = ref [] in
  let rec walk path decls =
    List.iter (function
        | A.DType (_, n, _, td, _) | A.DAlwaysLinearType (_, _, n, _, td, _) ->
          let q = tir_name_of_path (path @ [ n.A.txt ]) in
          out := (q, (match td with
              | A.TDVariant vs ->
                Some (List.map (fun v -> (v.A.var_name.A.txt, v.A.var_args)) vs)
              | _ -> None)) :: !out
        | A.DMod (n, _, ds, _) -> walk (path @ [ n.A.txt ]) ds
        | _ -> ()) decls in
  List.iter (fun file ->
      let src = In_channel.with_open_bin file In_channel.input_all in
      let m = Test_helpers.parse_module src in
      walk [ m.A.mod_name.A.txt ] m.A.mod_decls)
    (files_with_suffix ".march" (find_source_dir "stdlib" ~marker:"list.march"));
  List.rev !out

(** The type names runtime/*.c registers a type id for
    (`march_type_id_memo(&id, "File.FileError")`): values it builds. *)
let runtime_type_id_names () : string list =
  let re = Str.regexp {|march_type_id_memo([^,]*, *"\([A-Za-z0-9_.]+\)"|} in
  List.concat_map (fun file ->
      let src = In_channel.with_open_bin file In_channel.input_all in
      let rec go pos acc =
        match Str.search_forward re src pos with
        | i -> go (i + 1) (Str.matched_group 1 src :: acc)
        | exception Not_found -> acc in
      go 0 [])
    (files_with_suffix ".c" (find_source_dir "runtime" ~marker:"march_runtime.c"))
  |> List.sort_uniq compare

(** The stdlib variant types the runtime can build or read: every stdlib type
    a builtin's signature names (builtins are what the runtime implements),
    every type [runtime/*.c] registers a type id for, and, transitively, the
    types of their constructors' fields (a `FileStat` holds a `FileKind`). *)
let runtime_facing_variants decls : string list =
  let short = Collision_set.short_name in
  let home q = match String.rindex_opt q '.' with Some i -> String.sub q 0 i | None -> "" in
  let resolve ~home:h n =
    match List.filter (fun (q, _) -> q = n || (h <> "" && q = h ^ "." ^ n)) decls with
    | [] when not (String.contains n '.') -> List.filter (fun (q, _) -> short q = n) decls
    | l -> l in
  let seen = Hashtbl.create 64 in
  let rec visit_ty h = function
    | A.TyCon (n, args) -> visit_name h n.A.txt; List.iter (visit_ty h) args
    | A.TyArrow (a, b) -> visit_ty h a; visit_ty h b
    | A.TyTuple ts -> List.iter (visit_ty h) ts
    | A.TyRecord fs -> List.iter (fun (_, t) -> visit_ty h t) fs
    | A.TyLinear (_, t) | A.TyScoped t -> visit_ty h t
    | _ -> ()
  and visit_name h n =
    List.iter (fun (q, ctors) ->
        if not (Hashtbl.mem seen q) then begin
          Hashtbl.replace seen q (ctors <> None);
          Option.iter (List.iter (fun (_, args) -> List.iter (visit_ty (home q)) args)) ctors
        end) (resolve ~home:h n) in
  let module T = March_typecheck.Typecheck_types in
  let module B = March_typecheck.Typecheck_builtins in
  let rec walk (t : T.ty) = match t with
    | T.TCon (n, args) ->
      (* A builtin type ([builtin_types]: `Map`, `Node`, `Seq`) is the
         compiler's own, not a stdlib declaration of that short name. *)
      if not (List.mem_assoc n B.builtin_types) then visit_name "" n;
      List.iter walk args
    | T.TArrow (a, b) -> walk a; walk b
    | T.TTuple ts -> List.iter walk ts
    | T.TRecord fs -> List.iter (fun (_, t) -> walk t) fs
    | T.TLin (_, t) | T.TRefine (t, _, _) -> walk t
    | T.TVar r -> (match !r with T.Link t -> walk t | T.Unbound _ -> ())
    | _ -> () in
  List.iter (fun (_, sc) -> match sc with T.Mono t -> walk t | T.Poly (_, _, t) -> walk t)
    B.builtin_bindings;
  List.iter (fun n -> visit_name "" n) (runtime_type_id_names ());
  Hashtbl.fold (fun q is_variant acc -> if is_variant then q :: acc else acc) seen []
  |> List.sort compare

(* Runtime-facing variants that are NOT in [runtime_built_types], each with
   why.  Adding one here is a decision; the reason must say why a same-short-
   name user type cannot move its tags or layout under the runtime. *)
let not_tag_pinned = [
  (* The monitor ABI's reserved names: fixed tags from
     [Llvm_builtins.monitor_*], whatever collides. *)
  "DistLink.DownReason", "reserved monitor ABI tags";
  (* Single-constructor C-boxed shells ([Kind.c_boxed_types]) whose only
     tag the runtime never reads; kept Boxed whether or not they collide. *)
  "Bytes.Bytes", "C-boxed single-constructor shell; its tag is never read";
  "Process.LiveProcess", "C-boxed single-constructor shell; its tag is never read";
  (* Never collides, so nothing moves its tags or its niche layout
     ([Collision_set.declared_layout_types]). *)
  "Csv.CsvRow", "declared niche layout; exempt from collisions";
]

let test_runtime_facing_types_are_pinned () =
  let decls = stdlib_type_decls () in
  let facing = runtime_facing_variants decls in
  (* Sanity: the derivation sees the types this fix was written for. *)
  List.iter (fun q ->
      Alcotest.(check bool) ("derivation finds " ^ q) true (List.mem q facing))
    [ "File.FileError"; "Actor.CallFailure"; "Json.JsonValue"; "File.FileKind" ];
  let missing = List.filter (fun q ->
      not (Collision_set.keeps_declared_tags q) && not (List.mem_assoc q not_tag_pinned))
      facing in
  Alcotest.(check (list string))
    "every runtime-facing stdlib variant is in Collision_set.runtime_built_types \
     (or listed, with a reason, in this test's not_tag_pinned)" [] missing

let test_runtime_built_types_are_sound_to_pin () =
  let decls = stdlib_type_decls () in
  List.iter (fun q ->
      match List.assoc_opt q decls with
      | None -> Alcotest.failf "runtime_built_types names %s, which the stdlib does not declare" q
      | Some None -> Alcotest.failf "runtime_built_types names %s, which is not a variant" q
      | Some (Some ctors) ->
        (* Pinning keeps the TAGS only; the type is still forced Boxed like
           its collision group, so its own layout must already be Boxed (the
           layout the runtime builds).  A niche or newtype type cannot be
           made safe this way. *)
        let def = Tir.TDVariant (q, List.map (fun (c, args) ->
            (c, List.map March_tir.Lower_types.lower_ty args)) ctors) in
        let k = Kind.build ~collision_set:(Hashtbl.create 1) [ def ] in
        Alcotest.(check bool) (q ^ " is Boxed without a collision") true
          (Kind.repr_of k (Tir.TCon (q, [])) = Kind.Boxed
           && not (Kind.is_niche_shaped k q)
           && Kind.niche_repr_of_concrete k q = None))
    Collision_set.runtime_built_types;
  (* Two pinned types sharing a short name would both keep tags 0..n, and a
     match on that short name could not tell them apart. *)
  let shorts = List.map Collision_set.short_name Collision_set.runtime_built_types in
  Alcotest.(check (list string)) "no two runtime-built types share a short name"
    (List.sort_uniq compare shorts) (List.sort compare shorts);
  (* A runtime-built type must not collide inside the stdlib itself: then
     every build would make it colliding (as `Actor.CallError` beside
     `RemoteCall.CallError` would have). *)
  List.iter (fun q ->
      let s = Collision_set.short_name q in
      let others = List.filter (fun (d, _) -> d <> q && Collision_set.short_name d = s) decls in
      Alcotest.(check (list string)) (q ^ ": no other stdlib type shares its short name")
        [] (List.map fst others))
    Collision_set.runtime_built_types

(* The tags themselves: beside a same-short-name type, a runtime-built type
   keeps 0..n-1, the other type takes collision-range tags, and the TIR
   verifier's collision check (4c) accepts the pair. *)
let test_runtime_built_type_keeps_tags_beside_collision () =
  let decls = stdlib_type_decls () in
  List.iter (fun q ->
      let ctors = match List.assoc_opt q decls with
        | Some (Some cs) -> List.map (fun (c, args) ->
            (c, List.map March_tir.Lower_types.lower_ty args)) cs
        | _ -> Alcotest.failf "%s: no variant declaration" q in
      let mine = "Mine." ^ Collision_set.short_name q in
      let defs = [ mk_variant mine [ ("Zed", []); ("Yon", [ Tir.TInt ]) ];
                   mk_variant q ctors ] in
      let cs = Collision_set.compute defs in
      Alcotest.(check bool) (q ^ " is colliding here") true (Collision_set.is_colliding cs q);
      let tags = Llvm_toplevel.variant_ctor_tags ~collision_set:cs defs in
      Alcotest.(check (list int)) (q ^ " keeps its declaration-index tags")
        (List.mapi (fun i _ -> i) ctors) (Hashtbl.find tags q);
      List.iter (fun t ->
          Alcotest.(check bool) (mine ^ " takes collision-range tags") true
            (t >= Llvm_builtins.collision_tag_base && t < Llvm_builtins.collision_tag_limit))
        (Hashtbl.find tags mine);
      let m : Tir.tir_module =
        { tm_name = "test"; tm_types = defs; tm_fns = []; tm_externs = [];
          tm_exports = []; tm_tests = []; tm_io_fns = [] } in
      let ctx = Llvm_ctx.make_ctx ~type_defs:defs () in
      Llvm_toplevel.build_ctor_info ctx m;
      let ctor_names n = List.find_map (function
          | Tir.TDVariant (n', cs) when n' = n -> Some (List.map fst cs)
          | _ -> None) defs in
      let tag_of key = Option.map (fun e -> e.Llvm_ctx.ce_tag)
          (Hashtbl.find_opt ctx.Llvm_ctx.ctor_info key) in
      Alcotest.(check (list (pair string string))) (q ^ ": verifier check 4c is clean") []
        (Llvm_toplevel.collision_tag_findings ~collision_set:cs ~ctors:ctor_names ~tag_of))
    Collision_set.runtime_built_types

(* Stdlib variant types that share a short name.  The typechecker keeps each
   one a type of its own (`Config.Error` is not `Compress.Error`:
   [Typecheck_nominal.compute] gives a stdlib variant its module-qualified
   identity when another stdlib module declares the same short name), but
   codegen still treats every such group as colliding in every build: Boxed,
   with collision-range tags.  A new pair is a decision, not an accident:
   add it here on purpose (and never for a type in
   [Collision_set.runtime_built_types], which the test above forbids). *)
let known_stdlib_variant_collisions = [
  "Error", [ "Compress.Error"; "Config.Error" ];
  "Event", [ "Js.Dom.Event"; "JsonStream.Event"; "SwimDriver.Event" ];
  (* `Map`'s node type left this group on 2026-12-31: it is `Map.MapNode` now
     (specs/progress/2026-12-31-map-lookup-laws.md). *)
  "HEntry", [ "Hamt.HEntry"; "HashMap.HEntry" ];
  "Level", [ "Compress.Brotli.Level"; "Compress.Gzip.Level"; "Compress.Zstd.Level"; "Logger.Level" ];
  "T", [ "CRDT.GCounter.T"; "CRDT.LWWRegister.T"; "CRDT.ORSet.T"; "CRDT.PNCounter.T" ];
  "Value", [ "Config.Value"; "DataFrame.Value"; "Msgpack.Value" ];
]

let test_no_new_stdlib_variant_collisions () =
  let decls = stdlib_type_decls () in
  let by_short = Hashtbl.create 64 in
  List.iter (fun (q, ctors) ->
      if ctors <> None then begin
        let s = Collision_set.short_name q in
        let l = Option.value ~default:[] (Hashtbl.find_opt by_short s) in
        if not (List.mem q l) then Hashtbl.replace by_short s (q :: l)
      end) decls;
  let found = Hashtbl.fold (fun s qs acc ->
      if List.length qs >= 2 then (s, List.sort compare qs) :: acc else acc) by_short []
              |> List.sort compare in
  Alcotest.(check (list (pair string (list string))))
    "stdlib variant types sharing a short name (see known_stdlib_variant_collisions)"
    known_stdlib_variant_collisions found

let suites = suites @ [
  ( "ctor_tags_runtime_built", [
      Alcotest.test_case "every runtime-facing stdlib variant is pinned" `Quick
        test_runtime_facing_types_are_pinned;
      Alcotest.test_case "pinned types are Boxed, unique and stdlib-unique" `Quick
        test_runtime_built_types_are_sound_to_pin;
      Alcotest.test_case "pinned types keep their tags beside a collision" `Quick
        test_runtime_built_type_keeps_tags_beside_collision;
      Alcotest.test_case "no new same-short-name stdlib variant pair" `Quick
        test_no_new_stdlib_variant_collisions;
    ] );
]

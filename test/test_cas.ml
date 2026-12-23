(** CAS — Content-Addressed Store test suite.

    Tests follow the migration phases from specs/content_addressed_versioning.md:
    Phase 1: Canonical serialization
    Phase 2: BLAKE3 hashing
    Phase 3: CAS store
    Phase 4: SCC / Tarjan dependency analysis
*)

open March_tir.Tir

(* ──────────────────────────────────────────────────────────────────────────
   Phase 1: Canonical serialization
   ────────────────────────────────────────────────────────────────────────── *)

let test_serialize_int_is_deterministic () =
  let b1 = March_cas.Serialize.serialize_ty TInt in
  let b2 = March_cas.Serialize.serialize_ty TInt in
  Alcotest.(check bool) "same bytes each time" true (Bytes.equal b1 b2)

let test_serialize_distinct_types_produce_distinct_bytes () =
  let bint  = March_cas.Serialize.serialize_ty TInt in
  let bfloat = March_cas.Serialize.serialize_ty TFloat in
  let bbool  = March_cas.Serialize.serialize_ty TBool in
  Alcotest.(check bool) "Int ≠ Float" false (Bytes.equal bint bfloat);
  Alcotest.(check bool) "Int ≠ Bool"  false (Bytes.equal bint bbool);
  Alcotest.(check bool) "Float ≠ Bool" false (Bytes.equal bfloat bbool)

let test_serialize_tvar_includes_name () =
  let ba = March_cas.Serialize.serialize_ty (TVar "a") in
  let bb = March_cas.Serialize.serialize_ty (TVar "b") in
  Alcotest.(check bool) "TVar a ≠ TVar b" false (Bytes.equal ba bb)

let test_serialize_tuple_order_matters () =
  let t1 = March_cas.Serialize.serialize_ty (TTuple [TInt; TBool]) in
  let t2 = March_cas.Serialize.serialize_ty (TTuple [TBool; TInt]) in
  Alcotest.(check bool) "(Int,Bool) ≠ (Bool,Int)" false (Bytes.equal t1 t2)

let test_serialize_record_fields_sorted () =
  (* Records with same fields in different order must produce same bytes *)
  let r1 = March_cas.Serialize.serialize_ty (TRecord [("a", TInt); ("b", TBool)]) in
  let r2 = March_cas.Serialize.serialize_ty (TRecord [("b", TBool); ("a", TInt)]) in
  Alcotest.(check bool) "record field order normalised" true (Bytes.equal r1 r2)

let test_serialize_fn_def_deterministic () =
  let fd : fn_def = {
    fn_name   = "add";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr };
                 { v_name = "y"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EAtom (AVar { v_name = "x"; v_ty = TInt; v_lin = Unr });
    fn_kind   = FnNormal;
  } in
  let b1 = March_cas.Serialize.serialize_fn_def fd in
  let b2 = March_cas.Serialize.serialize_fn_def fd in
  Alcotest.(check bool) "fn_def serialization deterministic" true (Bytes.equal b1 b2)

let test_serialize_fn_def_body_changes_output () =
  let base : fn_def = {
    fn_name   = "id";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EAtom (AVar { v_name = "x"; v_ty = TInt; v_lin = Unr });
    fn_kind   = FnNormal;
  } in
  let changed = { base with fn_body = EAtom (ALit (March_ast.Ast.LitInt 0)) } in
  let b1 = March_cas.Serialize.serialize_fn_def base in
  let b2 = March_cas.Serialize.serialize_fn_def changed in
  Alcotest.(check bool) "different bodies → different bytes" false (Bytes.equal b1 b2)

let test_serialize_type_def_variant () =
  let td = TDVariant ("Option", [("None", []); ("Some", [TInt])]) in
  let b1 = March_cas.Serialize.serialize_type_def td in
  let b2 = March_cas.Serialize.serialize_type_def td in
  Alcotest.(check bool) "TDVariant deterministic" true (Bytes.equal b1 b2)

let test_serialize_sig_excludes_body () =
  (* sig serialization of the same fn but different bodies must produce same bytes *)
  let fd1 : fn_def = {
    fn_name   = "f";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TBool;
    fn_body   = EAtom (ALit (March_ast.Ast.LitBool true));
    fn_kind   = FnNormal;
  } in
  let fd2 = { fd1 with fn_body = EAtom (ALit (March_ast.Ast.LitBool false)) } in
  let s1 = March_cas.Serialize.serialize_fn_sig fd1 in
  let s2 = March_cas.Serialize.serialize_fn_sig fd2 in
  Alcotest.(check bool) "sig same despite body change" true (Bytes.equal s1 s2)

let test_serialize_sig_differs_on_param_type_change () =
  let fd1 : fn_def = {
    fn_name   = "f";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TBool;
    fn_body   = EAtom (ALit (March_ast.Ast.LitBool true));
    fn_kind   = FnNormal;
  } in
  let fd2 = { fd1 with fn_params = [{ v_name = "x"; v_ty = TFloat; v_lin = Unr }] } in
  let s1 = March_cas.Serialize.serialize_fn_sig fd1 in
  let s2 = March_cas.Serialize.serialize_fn_sig fd2 in
  Alcotest.(check bool) "sig changes on param type change" false (Bytes.equal s1 s2)

(* ──────────────────────────────────────────────────────────────────────────
   Phase 2: BLAKE3 hashing
   ────────────────────────────────────────────────────────────────────────── *)

let test_blake3_same_input_same_hash () =
  let h1 = March_cas.Blake3.hash (Bytes.of_string "hello") in
  let h2 = March_cas.Blake3.hash (Bytes.of_string "hello") in
  Alcotest.(check string) "same input → same hash" h1 h2

let test_blake3_different_inputs_different_hashes () =
  let h1 = March_cas.Blake3.hash (Bytes.of_string "hello") in
  let h2 = March_cas.Blake3.hash (Bytes.of_string "world") in
  Alcotest.(check bool) "different inputs → different hashes" false (String.equal h1 h2)

let test_blake3_output_is_64_hex_chars () =
  let h = March_cas.Blake3.hash (Bytes.of_string "test") in
  Alcotest.(check int) "hash is 64 hex chars (32 bytes)" 64 (String.length h)

let test_blake3_known_vector () =
  (* Known BLAKE3 hash of empty input *)
  let h = March_cas.Blake3.hash Bytes.empty in
  let expected = "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262" in
  Alcotest.(check string) "empty input hash matches known vector" expected h

(* Phase5C-C.2: cross-implementation agreement between this OCaml BLAKE3
   (lib/cas/blake3_stubs.c, via libblake3) and the C-runtime helper
   (runtime/march_blake3.c, also via libblake3) that march_reload.c
   (Phase5C-C.3) will use to recompute cap_root server-side. Both sides
   assert the *same* fixture hashes to the *same* literal — see
   test/test_blake3_agreement.c for the C-side half of this check. A
   mismatch here (this test, or the C test) means the two implementations
   have diverged and cap_root tamper checks would silently break. *)
let test_blake3_cross_impl_agreement_fixture () =
  let h = March_cas.Blake3.hash_string "march-hcr-blake3-agreement-fixture" in
  let expected = "24b435176d98631a620c35d049975df9e07dd4d761d89593f1e6b55fe3767717" in
  Alcotest.(check string)
    "OCaml Blake3.hash_string(fixture) matches the literal also asserted by \
     test_blake3_agreement.c's runtime march_blake3_hex(fixture)"
    expected h

let test_hash_fn_def () =
  let fd : fn_def = {
    fn_name   = "add";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr };
                 { v_name = "y"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EAtom (AVar { v_name = "x"; v_ty = TInt; v_lin = Unr });
    fn_kind   = FnNormal;
  } in
  let hashed = March_cas.Hash.hash_fn_def fd in
  Alcotest.(check int) "sig_hash is 64 hex chars"  64 (String.length hashed.March_cas.Hash.sig_hash);
  Alcotest.(check int) "impl_hash is 64 hex chars" 64 (String.length hashed.March_cas.Hash.impl_hash)

let test_impl_hash_changes_with_body () =
  let fd1 : fn_def = {
    fn_name   = "f";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EAtom (AVar { v_name = "x"; v_ty = TInt; v_lin = Unr });
    fn_kind   = FnNormal;
  } in
  let fd2 = { fd1 with fn_body = EAtom (ALit (March_ast.Ast.LitInt 42)) } in
  let h1 = March_cas.Hash.hash_fn_def fd1 in
  let h2 = March_cas.Hash.hash_fn_def fd2 in
  Alcotest.(check bool) "impl_hash changes with body"
    false (String.equal h1.March_cas.Hash.impl_hash h2.March_cas.Hash.impl_hash)

let test_sig_hash_stable_across_body_change () =
  let fd1 : fn_def = {
    fn_name   = "f";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EAtom (AVar { v_name = "x"; v_ty = TInt; v_lin = Unr });
    fn_kind   = FnNormal;
  } in
  let fd2 = { fd1 with fn_body = EAtom (ALit (March_ast.Ast.LitInt 42)) } in
  let h1 = March_cas.Hash.hash_fn_def fd1 in
  let h2 = March_cas.Hash.hash_fn_def fd2 in
  Alcotest.(check string) "sig_hash stable across body change"
    h1.March_cas.Hash.sig_hash h2.March_cas.Hash.sig_hash

(* ──────────────────────────────────────────────────────────────────────────
   Phase 3: CAS store
   ────────────────────────────────────────────────────────────────────────── *)

let with_tmpdir f =
  let dir = Filename.temp_file "march_cas_test" "" in
  Unix.unlink dir;
  Unix.mkdir dir 0o700;
  let cleanup () =
    let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)) in ()
  in
  Fun.protect ~finally:cleanup (fun () -> f dir)

let test_cas_store_and_lookup_def () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let fd : fn_def = {
    fn_name   = "id";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EAtom (AVar { v_name = "x"; v_ty = TInt; v_lin = Unr });
    fn_kind   = FnNormal;
  } in
  let hashed = March_cas.Hash.hash_fn_def fd in
  let hd : March_cas.Cas.hashed_def = {
    hd_sig_hash  = hashed.March_cas.Hash.sig_hash;
    hd_impl_hash = hashed.March_cas.Hash.impl_hash;
    hd_def       = March_cas.Cas.FnDef fd;
  } in
  March_cas.Cas.store_def store hd;
  let result = March_cas.Cas.lookup_def store hashed.March_cas.Hash.impl_hash in
  Alcotest.(check bool) "stored def can be looked up" true (Option.is_some result)

let test_cas_lookup_miss_returns_none () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let result = March_cas.Cas.lookup_def store (String.make 64 'a') in
  Alcotest.(check bool) "unknown hash returns None" true (Option.is_none result)

let test_cas_name_index () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let def_id = { March_cas.Cas.did_name = "List.map"; did_hash = String.make 64 'b' } in
  March_cas.Cas.update_index store [("List.map", def_id)];
  let result = March_cas.Cas.lookup_name store "List.map" in
  Alcotest.(check bool) "name resolves after update_index" true (Option.is_some result);
  let found = Option.get result in
  Alcotest.(check string) "resolves to correct hash" (String.make 64 'b') found.March_cas.Cas.did_hash

let write_file_str path data =
  let oc = open_out_bin path in
  output_string oc data;
  close_out oc

let read_file_str path =
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
    let n = in_channel_length ic in
    really_input_string ic n)

let test_cas_store_artifact_and_lookup () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let ch = March_cas.Cas.compilation_hash (String.make 64 'c')
             ~target:"aarch64-darwin" ~flags:["-O2"] in
  (* An artifact must be real: the store copies its CONTENT into the cache. *)
  let src = Filename.concat root "prog_a.bin" in
  write_file_str src "AAA";
  March_cas.Cas.store_artifact store ch src;
  match March_cas.Cas.lookup_artifact store ch with
  | None -> Alcotest.fail "artifact not found after store"
  | Some blob ->
    (* The blob lives INSIDE the cache — not at the path we compiled to.
       (This assertion is the point: the previous implementation handed back
       the caller's own path, which is what made the cache poisonable.) *)
    Alcotest.(check bool) "blob is stored inside the cache, not the source path"
      true (blob <> src);
    Alcotest.(check string) "artifact content round-trips" "AAA" (read_file_str blob)

(** Regression: overwriting the file an artifact was stored FROM must not
    change what the cache serves for the original key.

    v1 stored a POINTER (the text of the -o path) rather than the binary, so
    this sequence silently returned the wrong program:

      march --compile a.march -o /tmp/x     # key(a) -> "/tmp/x"  (AAA)
      march --compile b.march -o /tmp/x     # key(b) -> "/tmp/x"  (BBB)
      march --compile a.march -o /tmp/y     # hit key(a) -> copies BBB

    reported as "(cached)", with no error. Reusing one -o path across several
    sources is completely ordinary (build scripts, test harnesses, the
    verification loops in this repo), so this was reachable in normal use. *)
let test_cas_artifact_survives_source_overwrite () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let ch_a = March_cas.Cas.compilation_hash (String.make 64 'a')
               ~target:"aarch64-darwin" ~flags:["-O2"] in
  let shared = Filename.concat root "shared_out.bin" in
  (* Compile "A" to the shared output path and cache it. *)
  write_file_str shared "AAA";
  March_cas.Cas.store_artifact store ch_a shared;
  (* Now compile "B" to the SAME output path — overwriting A's binary. *)
  write_file_str shared "BBB";
  (* A later hit on A's key must still yield A. *)
  (match March_cas.Cas.lookup_artifact store ch_a with
   | None -> Alcotest.fail "artifact A vanished after the shared path was overwritten"
   | Some blob ->
     let dest = Filename.concat root "restored_a.bin" in
     Alcotest.(check bool) "copy_artifact succeeds" true
       (March_cas.Cas.copy_artifact ~src:blob ~dest);
     Alcotest.(check string)
       "cached artifact A is still A after its source path was overwritten"
       "AAA" (read_file_str dest));
  (* And removing the original output entirely must not dangle the entry. *)
  Sys.remove shared;
  (match March_cas.Cas.lookup_artifact store ch_a with
   | None -> Alcotest.fail "artifact A vanished after its source file was deleted"
   | Some blob ->
     Alcotest.(check string) "artifact survives deletion of the compiled output"
       "AAA" (read_file_str blob))

let test_cas_runtime_identity_changes_with_sources () =
  with_tmpdir @@ fun dir ->
  let write name data =
    let oc = open_out_bin (Filename.concat dir name) in
    output_string oc data;
    close_out oc
  in
  write "march_runtime.c" "int main() { return 0; }";
  write "march_gc.h" "#define GC 1";
  let h1 = March_cas.Cas.runtime_identity_of_dir dir in
  let h1' = March_cas.Cas.runtime_identity_of_dir dir in
  Alcotest.(check string) "digest is deterministic" h1 h1';
  write "march_runtime.c" "int main() { return 1; }";
  let h2 = March_cas.Cas.runtime_identity_of_dir dir in
  Alcotest.(check bool) "edited .c source → different digest"
    false (String.equal h1 h2)

let test_cas_runtime_identity_ignores_non_c_files () =
  with_tmpdir @@ fun dir ->
  let write name data =
    let oc = open_out_bin (Filename.concat dir name) in
    output_string oc data;
    close_out oc
  in
  write "march_runtime.c" "int main() { return 0; }";
  let h1 = March_cas.Cas.runtime_identity_of_dir dir in
  write "build_wasm.sh" "#!/bin/sh";
  let h2 = March_cas.Cas.runtime_identity_of_dir dir in
  Alcotest.(check string) "non-.c/.h files do not affect digest" h1 h2

let test_cas_runtime_identity_tracks_nested_sources () =
  with_tmpdir @@ fun dir ->
  let third_party = Filename.concat dir "third_party/mimalloc" in
  Unix.mkdir (Filename.concat dir "third_party") 0o755;
  Unix.mkdir third_party 0o755;
  let write name data =
    let oc = open_out_bin (Filename.concat third_party name) in
    output_string oc data;
    close_out oc
  in
  write "mimalloc.c" "int mimalloc_version(void) { return 1; }";
  let h1 = March_cas.Cas.runtime_identity_of_dir dir in
  write "mimalloc.c" "int mimalloc_version(void) { return 2; }";
  let h2 = March_cas.Cas.runtime_identity_of_dir dir in
  Alcotest.(check bool) "edited nested .c source → different digest"
    false (String.equal h1 h2)

let test_cas_runtime_identity_tracks_symlinked_sources () =
  with_tmpdir @@ fun dir ->
  let write path data =
    let oc = open_out_bin path in
    output_string oc data;
    close_out oc
  in
  let linked_file = Filename.concat dir "mimalloc.c" in
  let file_target = Filename.concat dir "mimalloc-target" in
  write file_target "int mimalloc_version(void) { return 1; }";
  Unix.symlink "mimalloc-target" linked_file;
  Unix.symlink "." (Filename.concat dir "loop");
  let h1 = March_cas.Cas.runtime_identity_of_dir dir in
  write file_target "int mimalloc_version(void) { return 2; }";
  let h2 = March_cas.Cas.runtime_identity_of_dir dir in
  Alcotest.(check bool) "edited symlinked .c source → different digest"
    false (String.equal h1 h2);
  let vendor = Filename.temp_file "march_cas_vendor" "" in
  Unix.unlink vendor;
  Unix.mkdir vendor 0o700;
  Fun.protect
    ~finally:(fun () ->
      let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote vendor)) in ())
    (fun () ->
       let header = Filename.concat vendor "mimalloc.h" in
       write header "#define MIMALLOC_VERSION 1";
       Unix.symlink vendor (Filename.concat dir "third_party");
       let h3 = March_cas.Cas.runtime_identity_of_dir dir in
       write header "#define MIMALLOC_VERSION 2";
       let h4 = March_cas.Cas.runtime_identity_of_dir dir in
       Alcotest.(check bool) "edited source under symlinked directory → different digest"
         false (String.equal h3 h4))

(* The compilation_hash must follow the runtime directory the DRIVER says it
   compiles (bin/main.ml registers it via set_runtime_dir), not a directory
   cas.ml guessed for itself.  When those two resolutions disagreed — cas.ml
   searched cwd-first, bin/main.ml exe-relative-first — the key digested
   ./runtime/*.c while clang compiled _build/default/runtime/*.c, so a runtime
   edit produced `compiled <out> (cached)` with none of the new code. *)
let test_cas_compilation_hash_follows_registered_runtime_dir () =
  with_tmpdir @@ fun dir ->
  let mk sub body =
    let d = Filename.concat dir sub in
    Unix.mkdir d 0o755;
    let oc = open_out_bin (Filename.concat d "march_runtime.c") in
    output_string oc body;
    close_out oc;
    d
  in
  let a = mk "rtA" "int march_rt(void) { return 0; }" in
  let b = mk "rtB" "int march_rt(void) { return 1; }" in
  let hash () =
    March_cas.Cas.compilation_hash (String.make 64 'e') ~target:"native" ~flags:[]
  in
  March_cas.Cas.set_runtime_dir a;
  let ha = hash () in
  March_cas.Cas.set_runtime_dir b;
  let hb = hash () in
  Alcotest.(check bool) "different runtime dir → different compilation hash"
    false (String.equal ha hb);
  March_cas.Cas.set_runtime_dir a;
  Alcotest.(check string) "same runtime dir → same compilation hash" ha (hash ());
  (* An edit inside the registered directory must invalidate too — the memo is
     keyed on the directory, so it must not outlive a content change. *)
  let oc = open_out_bin (Filename.concat a "march_runtime.c") in
  output_string oc "int march_rt(void) { return 2; }";
  close_out oc;
  March_cas.Cas.set_runtime_dir a;
  Alcotest.(check bool) "edited runtime source → different compilation hash"
    false (String.equal ha (hash ()));
  March_cas.Cas.clear_runtime_dir ()

(* No registration (unit tests, library embeddings): the fallback must still
   mirror bin/main.ml's order — exe-relative first, cwd LAST — so the two
   cannot drift apart again. *)
let test_cas_runtime_dir_fallback_prefers_exe_relative () =
  with_tmpdir @@ fun dir ->
  let decoy = Filename.concat dir "runtime" in
  Unix.mkdir decoy 0o755;
  let oc = open_out_bin (Filename.concat decoy "march_runtime.c") in
  output_string oc "int decoy(void) { return 0; }";
  close_out oc;
  March_cas.Cas.clear_runtime_dir ();
  let exe_dir = Filename.dirname Sys.executable_name in
  let exe_relative_exists =
    List.exists
      (fun c -> Sys.file_exists (Filename.concat exe_dir (c ^ "/march_runtime.c")))
      ["../runtime"; "../../runtime"; "../../../runtime"]
  in
  if not exe_relative_exists then
    (* Installed/standalone layout — nothing to prefer over cwd. *) ()
  else begin
    let cwd = Sys.getcwd () in
    let same_file p q =
      try Unix.((stat p).st_ino = (stat q).st_ino && (stat p).st_dev = (stat q).st_dev)
      with _ -> false
    in
    Fun.protect ~finally:(fun () -> Sys.chdir cwd) (fun () ->
      Sys.chdir dir;
      match March_cas.Cas.resolve_runtime_dir () with
      | None -> Alcotest.fail "no runtime dir resolved despite an exe-relative one existing"
      | Some d ->
        Alcotest.(check bool)
          (Printf.sprintf "resolved %s, which must not be the cwd decoy" d)
          false (same_file d decoy))
  end

let test_cas_copy_artifact_missing_src_fails () =
  with_tmpdir @@ fun dir ->
  let src  = Filename.concat dir "gone.bin" in
  let dest = Filename.concat dir "out.bin" in
  let ok = March_cas.Cas.copy_artifact ~src ~dest in
  Alcotest.(check bool) "missing cached artifact → copy fails" false ok;
  Alcotest.(check bool) "no output file written" false (Sys.file_exists dest)

let test_cas_copy_artifact_copies () =
  with_tmpdir @@ fun dir ->
  let src  = Filename.concat dir "cached.bin" in
  let dest = Filename.concat dir "out.bin" in
  let oc = open_out_bin src in
  output_string oc "binary-bytes";
  close_out oc;
  let ok = March_cas.Cas.copy_artifact ~src ~dest in
  Alcotest.(check bool) "copy succeeds" true ok;
  let ic = open_in_bin dest in
  let n  = in_channel_length ic in
  let b  = really_input_string ic n in
  close_in ic;
  Alcotest.(check string) "dest has cached contents" "binary-bytes" b

let test_cas_copy_artifact_same_file_ok () =
  (* The stored artifact pointer is the original output path, so recompiling
     with the same -o makes src and dest the same file. `cp x x` fails — the
     helper must treat this as success, not a cache miss. *)
  with_tmpdir @@ fun dir ->
  let path = Filename.concat dir "out.bin" in
  let oc = open_out_bin path in
  output_string oc "binary-bytes";
  close_out oc;
  let ok = March_cas.Cas.copy_artifact ~src:path ~dest:path in
  Alcotest.(check bool) "same src and dest → success" true ok

let test_cas_compilation_hash_differs_by_target () =
  let ch1 = March_cas.Cas.compilation_hash (String.make 64 'd')
              ~target:"aarch64-darwin" ~flags:[] in
  let ch2 = March_cas.Cas.compilation_hash (String.make 64 'd')
              ~target:"x86_64-linux" ~flags:[] in
  Alcotest.(check bool) "different targets → different compilation hashes"
    false (String.equal ch1 ch2)

(* R10: a function's source text is kept under its impl_hash. *)
let test_cas_source_roundtrip () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let h = String.make 64 'a' in
  Alcotest.(check (option string)) "nothing before" None (March_cas.Cas.lookup_source store h);
  March_cas.Cas.store_source store h "fn f() do 1 end";
  Alcotest.(check (option string)) "stored text comes back"
    (Some "fn f() do 1 end") (March_cas.Cas.lookup_source store h);
  (* the key is the code's identity: an entry is never rewritten *)
  March_cas.Cas.store_source store h "something else";
  Alcotest.(check (option string)) "same hash keeps its first text"
    (Some "fn f() do 1 end") (March_cas.Cas.lookup_source store h);
  Alcotest.(check bool) "laid out as sources/<2>/<62>" true
    (Sys.file_exists (root ^ "/.march/cas/sources/aa/" ^ String.make 62 'a'))

let test_cas_source_refuses_bad_keys_and_big_text () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let up = String.make 64 'A' and short = "abc" and dots = "../" ^ String.make 61 'a' in
  List.iter (fun h ->
      March_cas.Cas.store_source store h "x";
      Alcotest.(check (option string)) ("no lookup for " ^ h) None (March_cas.Cas.lookup_source store h))
    [ up; short; dots ];
  Alcotest.(check bool) "nothing written outside sources/" false
    (Sys.file_exists (root ^ "/.march/cas/sources/ab"));
  let h = String.make 64 'b' in
  March_cas.Cas.store_source store h (String.make (March_cas.Cas.source_max_bytes + 1) 'x');
  Alcotest.(check (option string)) "over the limit: not stored" None (March_cas.Cas.lookup_source store h)

let test_cas_gc_removes_unreferenced () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let fd : fn_def = {
    fn_name   = "foo";
    fn_params = [];
    fn_ret_ty = TUnit;
    fn_body   = EAtom (ALit (March_ast.Ast.LitAtom "unit"));
    fn_kind   = FnNormal;
  } in
  let hashed = March_cas.Hash.hash_fn_def fd in
  let hd : March_cas.Cas.hashed_def = {
    hd_sig_hash  = hashed.March_cas.Hash.sig_hash;
    hd_impl_hash = hashed.March_cas.Hash.impl_hash;
    hd_def       = March_cas.Cas.FnDef fd;
  } in
  March_cas.Cas.store_def store hd;
  (* GC with empty keep list removes it *)
  let removed = March_cas.Cas.gc store ~keep_defs:[] ~keep_artifacts:[] in
  Alcotest.(check bool) "gc removed at least 1 object" true (removed > 0);
  let result = March_cas.Cas.lookup_def store hashed.March_cas.Hash.impl_hash in
  Alcotest.(check bool) "def gone after gc" true (Option.is_none result)

(* ──────────────────────────────────────────────────────────────────────────
   Phase 4: Dependency analysis and SCC detection (Tarjan's)
   ────────────────────────────────────────────────────────────────────────── *)

let test_scc_single_non_recursive () =
  (* fn f(x: Int): Int = x   — no references, single SCC *)
  let fd : fn_def = {
    fn_name   = "f";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EAtom (AVar { v_name = "x"; v_ty = TInt; v_lin = Unr });
    fn_kind   = FnNormal;
  } in
  let sccs = March_cas.Scc.compute_sccs [fd] in
  Alcotest.(check int) "one SCC for one fn" 1 (List.length sccs);
  match List.hd sccs with
  | March_cas.Scc.Single name -> Alcotest.(check string) "correct name" "f" name
  | March_cas.Scc.Group _     -> Alcotest.fail "expected Single"

let test_scc_self_recursive_is_single () =
  (* fn f(x: Int): Int = f(x)   — self-recursive, still a Single *)
  let fd : fn_def = {
    fn_name   = "f";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EApp ({ v_name = "f"; v_ty = TFn ([TInt], TInt); v_lin = Unr },
                      [AVar { v_name = "x"; v_ty = TInt; v_lin = Unr }]);
    fn_kind   = FnNormal;
  } in
  let sccs = March_cas.Scc.compute_sccs [fd] in
  Alcotest.(check int) "one SCC for self-recursive fn" 1 (List.length sccs);
  match List.hd sccs with
  | March_cas.Scc.Single name -> Alcotest.(check string) "correct name" "f" name
  | March_cas.Scc.Group _     -> Alcotest.fail "expected Single for self-recursive"

let test_scc_mutual_recursion_is_group () =
  (* fn even(n): Bool = if n=0 then true else odd(n-1)
     fn odd(n): Bool = if n=0 then false else even(n-1)
     Both belong to the same SCC group. *)
  let even_fd : fn_def = {
    fn_name   = "even";
    fn_params = [{ v_name = "n"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TBool;
    fn_body   = EApp ({ v_name = "odd"; v_ty = TFn ([TInt], TBool); v_lin = Unr },
                      [AVar { v_name = "n"; v_ty = TInt; v_lin = Unr }]);
    fn_kind   = FnNormal;
  } in
  let odd_fd : fn_def = {
    fn_name   = "odd";
    fn_params = [{ v_name = "n"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TBool;
    fn_body   = EApp ({ v_name = "even"; v_ty = TFn ([TInt], TBool); v_lin = Unr },
                      [AVar { v_name = "n"; v_ty = TInt; v_lin = Unr }]);
    fn_kind   = FnNormal;
  } in
  let sccs = March_cas.Scc.compute_sccs [even_fd; odd_fd] in
  Alcotest.(check int) "one SCC group for mutual recursion" 1 (List.length sccs);
  match List.hd sccs with
  | March_cas.Scc.Group members ->
    let sorted = List.sort String.compare members in
    Alcotest.(check (list string)) "group contains both" ["even"; "odd"] sorted
  | March_cas.Scc.Single _ -> Alcotest.fail "expected Group for mutual recursion"

let test_scc_topological_order () =
  (* g calls f, so f's SCC must come before g's SCC *)
  let f_fd : fn_def = {
    fn_name   = "f";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EAtom (AVar { v_name = "x"; v_ty = TInt; v_lin = Unr });
    fn_kind   = FnNormal;
  } in
  let g_fd : fn_def = {
    fn_name   = "g";
    fn_params = [{ v_name = "x"; v_ty = TInt; v_lin = Unr }];
    fn_ret_ty = TInt;
    fn_body   = EApp ({ v_name = "f"; v_ty = TFn ([TInt], TInt); v_lin = Unr },
                      [AVar { v_name = "x"; v_ty = TInt; v_lin = Unr }]);
    fn_kind   = FnNormal;
  } in
  let sccs = March_cas.Scc.compute_sccs [g_fd; f_fd] in
  (* f must appear before g in topological order *)
  let names = List.map (function
    | March_cas.Scc.Single n -> n
    | March_cas.Scc.Group members -> String.concat "," members) sccs in
  let find_idx target lst =
    let rec go i = function
      | []                          -> failwith ("not found: " ^ target)
      | x :: _ when String.equal x target -> i
      | _ :: rest                   -> go (i + 1) rest
    in go 0 lst
  in
  let f_idx = find_idx "f" names in
  let g_idx = find_idx "g" names in
  Alcotest.(check bool) "f before g in topo order" true (f_idx < g_idx)

(* ──────────────────────────────────────────────────────────────────────────
   Phase 5: Hash-first name resolution (def_id, ADefRef in TIR)
   ────────────────────────────────────────────────────────────────────────── *)

let test_def_id_equality () =
  let d1 : March_cas.Cas.def_id = { did_name = "List.map"; did_hash = String.make 64 'a' } in
  let d2 : March_cas.Cas.def_id = { did_name = "List.map"; did_hash = String.make 64 'a' } in
  let d3 : March_cas.Cas.def_id = { did_name = "List.map"; did_hash = String.make 64 'b' } in
  Alcotest.(check bool) "same name+hash are equal" true
    (String.equal d1.did_hash d2.did_hash && String.equal d1.did_name d2.did_name);
  Alcotest.(check bool) "different hash → not equal" false
    (String.equal d1.did_hash d3.did_hash)

let test_adefref_serialize_encodes_hash () =
  let did : March_cas.Cas.def_id = { did_name = "add"; did_hash = String.make 64 'f' } in
  let atom = ADefRef did in
  let b = March_cas.Serialize.serialize_atom atom in
  (* First byte must be tag 0x80 for ADefRef *)
  Alcotest.(check int) "ADefRef tag is 0x80" 0x80 (Char.code (Bytes.get b 0))

let test_adefref_serializes_hash_not_name () =
  (* Two ADefRef atoms with same hash but different names must serialize identically
     — the hash is the identity, not the name. *)
  let did1 : March_cas.Cas.def_id = { did_name = "foo"; did_hash = String.make 64 'c' } in
  let did2 : March_cas.Cas.def_id = { did_name = "bar"; did_hash = String.make 64 'c' } in
  let b1 = March_cas.Serialize.serialize_atom (ADefRef did1) in
  let b2 = March_cas.Serialize.serialize_atom (ADefRef did2) in
  Alcotest.(check bool) "same hash → same bytes regardless of name" true (Bytes.equal b1 b2)

let test_adefref_distinct_hash_produces_distinct_bytes () =
  let did1 : March_cas.Cas.def_id = { did_name = "f"; did_hash = String.make 64 'a' } in
  let did2 : March_cas.Cas.def_id = { did_name = "f"; did_hash = String.make 64 'b' } in
  let b1 = March_cas.Serialize.serialize_atom (ADefRef did1) in
  let b2 = March_cas.Serialize.serialize_atom (ADefRef did2) in
  Alcotest.(check bool) "different hashes → different bytes" false (Bytes.equal b1 b2)

let test_impl_hash_changes_when_dependency_hash_changes () =
  (* fn g = ADefRef(did_v1 of f) vs fn g = ADefRef(did_v2 of f)
     The impl_hash of g must differ between the two. *)
  let did_v1 : March_cas.Cas.def_id = { did_name = "f"; did_hash = String.make 64 'a' } in
  let did_v2 : March_cas.Cas.def_id = { did_name = "f"; did_hash = String.make 64 'b' } in
  let g1 : fn_def = {
    fn_name   = "g";
    fn_params = [];
    fn_ret_ty = TInt;
    fn_body   = EAtom (ADefRef did_v1);
    fn_kind   = FnNormal;
  } in
  let g2 = { g1 with fn_body = EAtom (ADefRef did_v2) } in
  let h1 = March_cas.Hash.hash_fn_def g1 in
  let h2 = March_cas.Hash.hash_fn_def g2 in
  Alcotest.(check bool) "impl_hash of g changes when dep hash changes"
    false (String.equal h1.March_cas.Hash.impl_hash h2.March_cas.Hash.impl_hash)

(* ──────────────────────────────────────────────────────────────────────────
   Phase 6: Cache-hit fast path (Pipeline module)
   ────────────────────────────────────────────────────────────────────────── *)

(* Helpers *)
let make_fn name body : fn_def =
  { fn_name = name; fn_params = []; fn_ret_ty = TInt; fn_body = body; fn_kind = FnNormal }

let int_atom n = EAtom (ALit (March_ast.Ast.LitInt n))

let test_scc_impl_hash_single () =
  (* scc_impl_hash of a Single returns the fn's impl_hash *)
  let fd = make_fn "f" (int_atom 1) in
  let hmod = March_cas.Pipeline.hash_module
               { tm_name = "T"; tm_fns = [fd]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  let h_scc = List.hd hmod in
  let impl_hash = March_cas.Pipeline.scc_impl_hash h_scc in
  Alcotest.(check int) "impl_hash is 64 hex chars" 64 (String.length impl_hash)

let test_scc_impl_hash_group () =
  (* Mutually recursive pair → Group → scc_impl_hash returns the group hash *)
  let even_fd = make_fn "even"
    (EApp ({ v_name = "odd"; v_ty = TFn ([], TInt); v_lin = Unr }, [])) in
  let odd_fd  = make_fn "odd"
    (EApp ({ v_name = "even"; v_ty = TFn ([], TInt); v_lin = Unr }, [])) in
  let hmod = March_cas.Pipeline.hash_module
               { tm_name = "T"; tm_fns = [even_fd; odd_fd]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  Alcotest.(check int) "one SCC for mutual recursion" 1 (List.length hmod);
  let h_scc = List.hd hmod in
  let impl_hash = March_cas.Pipeline.scc_impl_hash h_scc in
  Alcotest.(check int) "group impl_hash is 64 hex chars" 64 (String.length impl_hash)

let test_hash_module_independent_fns_two_sccs () =
  (* f and g are independent → two SCCs *)
  let f = make_fn "f" (int_atom 1) in
  let g = make_fn "g" (int_atom 2) in
  let hmod = March_cas.Pipeline.hash_module
               { tm_name = "T"; tm_fns = [f; g]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  Alcotest.(check int) "two independent fns → two SCCs" 2 (List.length hmod)

let test_compile_scc_cache_miss_calls_compiler () =
  (* First call: cache miss → compiler is invoked exactly once *)
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let fd = make_fn "f" (int_atom 42) in
  let hmod = March_cas.Pipeline.hash_module
               { tm_name = "T"; tm_fns = [fd]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  let h_scc = List.hd hmod in
  let calls = ref 0 in
  let fake_compile _scc = incr calls; "/tmp/f.o" in
  let _path = March_cas.Pipeline.compile_scc store ~target:"test" ~flags:[]
                ~compile:fake_compile h_scc in
  Alcotest.(check int) "compiler called once on cache miss" 1 !calls

let test_compile_scc_cache_hit_skips_compiler () =
  (* Second call with same hash: artifact already cached → compiler not called *)
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let fd = make_fn "f" (int_atom 42) in
  let hmod = March_cas.Pipeline.hash_module
               { tm_name = "T"; tm_fns = [fd]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  let h_scc = List.hd hmod in
  let calls = ref 0 in
  (* The fake compiler must produce a REAL file: the store caches artifact
     CONTENT, so a path pointing at nothing is (correctly) not cacheable. *)
  let out = Filename.concat root "f.o" in
  let fake_compile _scc = incr calls; write_file_str out "OBJ"; out in
  (* First call — populates cache *)
  let _ = March_cas.Pipeline.compile_scc store ~target:"test" ~flags:[]
            ~compile:fake_compile h_scc in
  (* Second call — should hit cache *)
  let _ = March_cas.Pipeline.compile_scc store ~target:"test" ~flags:[]
            ~compile:fake_compile h_scc in
  Alcotest.(check int) "compiler NOT called on cache hit (total calls = 1)" 1 !calls

let test_compile_scc_returns_artifact_path () =
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let fd = make_fn "f" (int_atom 7) in
  let hmod = March_cas.Pipeline.hash_module
               { tm_name = "T"; tm_fns = [fd]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  let h_scc = List.hd hmod in
  let expected = "/tmp/expected_path.o" in
  let path = March_cas.Pipeline.compile_scc store ~target:"test" ~flags:[]
               ~compile:(fun _ -> expected) h_scc in
  Alcotest.(check string) "returned path matches compiler output" expected path

let test_compile_scc_cache_hit_returns_cached_path () =
  (* After cache is warm, returned path is the originally stored path *)
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let fd = make_fn "f" (int_atom 7) in
  let hmod = March_cas.Pipeline.hash_module
               { tm_name = "T"; tm_fns = [fd]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  let h_scc = List.hd hmod in
  let original = Filename.concat root "original.o" in
  let _ = March_cas.Pipeline.compile_scc store ~target:"test" ~flags:[]
            ~compile:(fun _ -> write_file_str original "ORIGINAL"; original) h_scc in
  (* Overwrite the compiler's output path, exactly as a second compile to the
     same -o would. The cached artifact must be unaffected (v1 stored a
     pointer here, so this returned the OVERWRITTEN bytes — see
     test_cas_artifact_survives_source_overwrite). *)
  write_file_str original "CLOBBERED";
  let hit_path = March_cas.Pipeline.compile_scc store ~target:"test" ~flags:[]
                   ~compile:(fun _ -> Alcotest.fail "compiler must not run on a cache hit") h_scc in
  Alcotest.(check string) "cache hit serves the artifact stored at first compile"
    "ORIGINAL" (read_file_str hit_path)

let test_changed_body_causes_cache_miss () =
  (* Two fns with same name but different bodies → different hashes → both miss *)
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let fd1 = make_fn "f" (int_atom 1) in
  let fd2 = make_fn "f" (int_atom 2) in
  let hmod1 = March_cas.Pipeline.hash_module
                { tm_name = "T"; tm_fns = [fd1]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  let hmod2 = March_cas.Pipeline.hash_module
                { tm_name = "T"; tm_fns = [fd2]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  let h_scc1 = List.hd hmod1 in
  let h_scc2 = List.hd hmod2 in
  let calls = ref 0 in
  let fake_compile _scc = incr calls; "/tmp/out.o" in
  let _ = March_cas.Pipeline.compile_scc store ~target:"test" ~flags:[]
            ~compile:fake_compile h_scc1 in
  let _ = March_cas.Pipeline.compile_scc store ~target:"test" ~flags:[]
            ~compile:fake_compile h_scc2 in
  Alcotest.(check int) "two different bodies → two cache misses" 2 !calls

let test_different_targets_cause_separate_cache_entries () =
  (* Same SCC, different target → different compilation_hash → two misses *)
  with_tmpdir @@ fun root ->
  let store = March_cas.Cas.create ~use_global:false ~project_root:root () in
  let fd = make_fn "f" (int_atom 5) in
  let hmod = March_cas.Pipeline.hash_module
               { tm_name = "T"; tm_fns = [fd]; tm_types = []; tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] } in
  let h_scc = List.hd hmod in
  let calls = ref 0 in
  let fake_compile _scc = incr calls; "/tmp/out.o" in
  let _ = March_cas.Pipeline.compile_scc store ~target:"aarch64-darwin" ~flags:[]
            ~compile:fake_compile h_scc in
  let _ = March_cas.Pipeline.compile_scc store ~target:"x86_64-linux" ~flags:[]
            ~compile:fake_compile h_scc in
  Alcotest.(check int) "different targets → two cache entries" 2 !calls

(* Find a definition's impl_hash by name within a hashed_scc list. *)
let impl_hash_of name (hmod : March_cas.Pipeline.hashed_scc list) : string =
  let hdefs_of = function
    | March_cas.Pipeline.HSingle { hs_hdef }     -> [hs_hdef]
    | March_cas.Pipeline.HGroup  { hg_hdefs; _ } -> hg_hdefs
  in
  let named hd = match hd.March_cas.Cas.hd_def with
    | March_cas.Cas.FnDef fd -> String.equal fd.fn_name name
    | _ -> false
  in
  match List.find_map (fun h -> List.find_opt named (hdefs_of h)) hmod with
  | Some hd -> hd.March_cas.Cas.hd_impl_hash
  | None    -> Alcotest.fail ("no def named " ^ name)

let test_caller_impl_hash_tracks_callee_body_via_pipeline () =
  (* g calls f; f and g are independent SCCs. Changing f's BODY must change
     g's impl_hash, because g transitively depends on f. Today hash_module
     serializes g's call to f by NAME, so g's hash is invariant across an
     f-body change — the cross-SCC stale-cache bug (HCR spec § Part 1). *)
  let mk f_body =
    let f = make_fn "f" f_body in
    let g = make_fn "g"
      (EApp ({ v_name = "f"; v_ty = TFn ([], TInt); v_lin = Unr }, [])) in
    March_cas.Pipeline.hash_module
      { tm_name = "T"; tm_fns = [f; g]; tm_types = []; tm_externs = [];
        tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let g_v1 = impl_hash_of "g" (mk (int_atom 1)) in
  let g_v2 = impl_hash_of "g" (mk (int_atom 2)) in
  Alcotest.(check bool) "g's impl_hash reflects f's body change"
    false (String.equal g_v1 g_v2)

let test_impl_hash_propagates_transitively_via_pipeline () =
  (* h → g → f. A change to f (two hops away) must move h's impl_hash. *)
  let call name = EApp ({ v_name = name; v_ty = TFn ([], TInt); v_lin = Unr }, []) in
  let mk f_body =
    let f = make_fn "f" f_body in
    let g = make_fn "g" (call "f") in
    let h = make_fn "h" (call "g") in
    March_cas.Pipeline.hash_module
      { tm_name = "T"; tm_fns = [f; g; h]; tm_types = []; tm_externs = [];
        tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let h_v1 = impl_hash_of "h" (mk (int_atom 1)) in
  let h_v2 = impl_hash_of "h" (mk (int_atom 2)) in
  Alcotest.(check bool) "h's impl_hash reflects transitive f change"
    false (String.equal h_v1 h_v2)

let test_impl_hash_unaffected_by_unrelated_def_via_pipeline () =
  (* g depends on f; an unrelated def u must NOT move g's impl_hash
     (guards against over-folding every module def into every hash). *)
  let call name = EApp ({ v_name = name; v_ty = TFn ([], TInt); v_lin = Unr }, []) in
  let mk u_body =
    let f = make_fn "f" (int_atom 1) in
    let g = make_fn "g" (call "f") in
    let u = make_fn "u" u_body in
    March_cas.Pipeline.hash_module
      { tm_name = "T"; tm_fns = [f; g; u]; tm_types = []; tm_externs = [];
        tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let g_v1 = impl_hash_of "g" (mk (int_atom 1)) in
  let g_v2 = impl_hash_of "g" (mk (int_atom 2)) in
  Alcotest.(check bool) "g's impl_hash stable across unrelated change"
    true (String.equal g_v1 g_v2)

let fn_using ty name : fn_def =
  (* a fn whose signature mentions [ty] *)
  { fn_name = name; fn_params = [{ v_name = "u"; v_ty = ty; v_lin = Unr }];
    fn_ret_ty = TInt; fn_body = EAtom (ALit (March_ast.Ast.LitInt 0));
    fn_kind = FnNormal }

let test_work_entry_checks_captured_layout () =
  let fd = fn_using (TCon ("Env", [])) "adapter" in
  let sig_hash = (March_cas.Hash.hash_fn_def fd).sig_hash in
  let hash inner = March_cas.Hash.work_entry_sig_hash fd ~sig_hash
      ~type_defs:[TDRecord ("Env", ["unrelated", TInt]);
                  TDRecord ("Back.Env", ["nested", TCon ("Nested", [])]);
                  TDVariant ("Back.Nested", inner)] in
  let old = hash ["A", [TInt]; "B", []] in
  Alcotest.(check bool) "same nominal env with changed payload is incompatible" false
    (old = hash ["A", [TString]; "B", []]);
  Alcotest.(check bool) "changed constructor tags are incompatible" false
    (old = hash ["B", []; "A", [TInt]]);
  Alcotest.(check bool) "new constructors change captured layout" false
    (old = hash ["A", [TInt]; "B", []; "C", []]);
  Alcotest.(check bool) "ownership mode is part of adapter ABI" false
    (March_cas.Hash.hcr_sig_hash ~sig_hash:old ~modes:"b"
     = March_cas.Hash.hcr_sig_hash ~sig_hash:old ~modes:"o");
  Alcotest.(check string) "ordinary type signature is unchanged" sig_hash
    (March_cas.Hash.hash_fn_def fd).sig_hash;
  let record_hash fields = March_cas.Hash.work_entry_sig_hash fd ~sig_hash
      ~type_defs:[TDRecord ("Env", fields)] in
  Alcotest.(check bool) "record field offsets are part of adapter ABI" false
    (record_hash ["a", TInt; "b", TInt] = record_hash ["b", TInt; "a", TInt]);
  Alcotest.(check string) "unchanged captured layout is compatible" old
    (hash ["A", [TInt]; "B", []])

let test_impl_hash_tracks_referenced_type_layout () =
  (* f takes a User. Changing User's record layout must move f's impl_hash
     (GEP offsets change → f must recompile). Today the type is referenced
     by NAME, so f's hash is invariant — the type-layout stale-cache hole. *)
  let mk fields =
    let f = fn_using (TCon ("User", [])) "f" in
    March_cas.Pipeline.hash_module
      { tm_name = "T"; tm_fns = [f];
        tm_types = [TDRecord ("User", fields)];
        tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let f_v1 = impl_hash_of "f" (mk [("age", TInt)]) in
  let f_v2 = impl_hash_of "f" (mk [("age", TInt); ("name", TString)]) in
  Alcotest.(check bool) "f's impl_hash reflects User layout change"
    false (String.equal f_v1 f_v2)

let test_impl_hash_tracks_transitive_type_layout () =
  (* f references User; User has a field of type Address. Changing Address
     (two type-hops from f) must move f's impl_hash. *)
  let mk addr_fields =
    let f = fn_using (TCon ("User", [])) "f" in
    March_cas.Pipeline.hash_module
      { tm_name = "T"; tm_fns = [f];
        tm_types = [ TDRecord ("User", [("addr", TCon ("Address", []))]);
                     TDRecord ("Address", addr_fields) ];
        tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let f_v1 = impl_hash_of "f" (mk [("zip", TInt)]) in
  let f_v2 = impl_hash_of "f" (mk [("zip", TString)]) in
  Alcotest.(check bool) "f's impl_hash reflects transitive Address change"
    false (String.equal f_v1 f_v2)

let test_impl_hash_isolated_from_unreferenced_type () =
  (* f references User only; changing an unrelated type V must NOT move f. *)
  let mk v_fields =
    let f = fn_using (TCon ("User", [])) "f" in
    March_cas.Pipeline.hash_module
      { tm_name = "T"; tm_fns = [f];
        tm_types = [ TDRecord ("User", [("age", TInt)]);
                     TDRecord ("V", v_fields) ];
        tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] }
  in
  let f_v1 = impl_hash_of "f" (mk [("x", TInt)]) in
  let f_v2 = impl_hash_of "f" (mk [("x", TString)]) in
  Alcotest.(check bool) "f's impl_hash stable across unrelated type change"
    true (String.equal f_v1 f_v2)

(* ──────────────────────────────────────────────────────────────────────────
   Runner
   ────────────────────────────────────────────────────────────────────────── *)


(* ── Runtime_archive: the parallel runtime-object build ───────────────────── *)

module RA = March_cas.Runtime_archive

let ra_tmp_dir prefix =
  let d = Filename.temp_file prefix "" in
  Sys.remove d; Unix.mkdir d 0o755; d

let ra_read path =
  let ic = open_in_bin path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic; s

let ra_write path contents =
  let oc = open_out_bin path in
  output_string oc contents; close_out oc

let test_run_pool_runs_every_command () =
  let d = ra_tmp_dir "ra_pool" in
  let files = List.init 9 (fun i -> Filename.concat d (string_of_int i)) in
  let cmds = List.map (fun f -> "touch " ^ Filename.quote f) files in
  Alcotest.(check (option string)) "no failure" None (RA.run_pool ~jobs:4 cmds);
  List.iter (fun f -> Alcotest.(check bool) f true (Sys.file_exists f)) files

let test_run_pool_reports_the_failed_command () =
  Alcotest.(check (option string)) "the failing command"
    (Some "exit 3") (RA.run_pool ~jobs:2 [ "true"; "exit 3"; "true" ]);
  (* jobs:1 is the old serial loop: nothing after the failure starts. *)
  let d = ra_tmp_dir "ra_pool_fail" in
  let after = Filename.concat d "after" in
  Alcotest.(check (option string)) "serial failure"
    (Some "false") (RA.run_pool ~jobs:1 [ "false"; "touch " ^ Filename.quote after ]);
  Alcotest.(check bool) "nothing started after the failure" false (Sys.file_exists after)

(* Each command waits (up to 20 s) until it sees [n] marker files, so the pool
   passes only if it really runs [n] commands at once. *)
let test_run_pool_runs_jobs_at_once () =
  let d = ra_tmp_dir "ra_pool_par" in
  let q = Filename.quote d in
  let cmd i =
    Printf.sprintf
      "touch %s/%d; n=0; while [ $(ls %s | wc -l) -lt 3 ] && [ $n -lt 2000 ]; \
       do sleep 0.01; n=$((n+1)); done; [ $(ls %s | wc -l) -ge 3 ]" q i q q in
  Alcotest.(check (option string)) "three at once" None
    (RA.run_pool ~jobs:3 (List.init 3 cmd))

(* Each command fails if another one's marker is present: jobs:1 never overlaps. *)
let test_run_pool_respects_the_bound () =
  let d = ra_tmp_dir "ra_pool_bound" in
  let q = Filename.quote d in
  let cmd i =
    Printf.sprintf "[ $(ls %s | wc -l) -eq 0 ] && touch %s/%d && sleep 0.05 && rm %s/%d"
      q q i q i in
  Alcotest.(check (option string)) "one at a time" None
    (RA.run_pool ~jobs:1 (List.init 4 cmd))

let test_largest_first_orders_by_size () =
  let d = ra_tmp_dir "ra_sizes" in
  let mk name n = let p = Filename.concat d name in ra_write p (String.make n 'x'); p in
  let small = mk "small.c" 10 and big = mk "big.c" 1000 and mid = mk "mid.c" 100 in
  let static = mk "static.c" 1 in
  Alcotest.(check (list string)) "slow_first, then by size"
    [ static; big; mid; small ] (RA.largest_first [ small; static; big; mid ])

(* [ensure] end to end with a fake compiler: objects come back in SOURCE order
   whatever order they were built in, one compile per source, none on a second
   call, and a failed compile publishes nothing and returns [Error]. *)
let test_ensure_with_fake_cc () =
  let d = ra_tmp_dir "ra_ensure" in
  let home = Filename.concat d "home" in
  Unix.mkdir home 0o755;
  let log = Filename.concat d "cc.log" in
  let cc = Filename.concat d "fakecc" in
  ra_write cc (Printf.sprintf
    "#!/bin/sh\n\
     if [ \"$1\" = --version ]; then echo fakecc 1.0; exit 0; fi\n\
     src=; out=\n\
     while [ $# -gt 0 ]; do case \"$1\" in\n\
       -o) out=$2; shift;; *.c) src=$1;; esac; shift; done\n\
     echo \"$src\" >> %s\n\
     case \"$src\" in *bad.c) exit 1;; esac\n\
     printf 'obj:%%s' \"$(basename \"$src\")\" > \"$out\"\n" (Filename.quote log));
  Unix.chmod cc 0o755;
  let src name n = let p = Filename.concat d name in ra_write p (String.make n 'x'); p in
  let sources = [ src "a.c" 5; src "static.c" 1; src "c.c" 500; src "b.c" 50 ] in
  let old_home = Sys.getenv_opt "HOME" in
  Unix.putenv "HOME" home;
  Fun.protect ~finally:(fun () ->
      match old_home with Some h -> Unix.putenv "HOME" h | None -> ())
    (fun () ->
       let lines () = String.split_on_char '\n' (ra_read log) |> List.filter (fun l -> l <> "") in
       (match RA.ensure ~cc ~cflags:" -O2" ~sources with
        | Error e -> Alcotest.fail e
        | Ok objs ->
          Alcotest.(check (list string)) "objects in source order"
            [ "a.o"; "static.o"; "c.o"; "b.o" ] (List.map Filename.basename objs);
          List.iter2 (fun s o ->
              Alcotest.(check string) o ("obj:" ^ Filename.basename s) (ra_read o))
            sources objs);
       Alcotest.(check int) "one compile per source" 4 (List.length (lines ()));
       (match RA.ensure ~cc ~cflags:" -O2" ~sources with
        | Ok _ -> () | Error e -> Alcotest.fail e);
       Alcotest.(check int) "second call compiles nothing" 4 (List.length (lines ()));
       (* Other flags are another cache entry; one bad source fails it all. *)
       let bad = sources @ [ src "bad.c" 5 ] in
       (match RA.ensure ~cc ~cflags:" -O0" ~sources:bad with
        | Ok _ -> Alcotest.fail "a failed compile must be an Error"
        | Error msg ->
          Alcotest.(check bool) "error names the failed command" true
            (let needle = "bad.c" in
             let n = String.length needle and m = String.length msg in
             let rec go i = i + n <= m && (String.sub msg i n = needle || go (i + 1)) in
             go 0)))

let () =
  Alcotest.run "cas" [
    ("runtime_archive", [
      Alcotest.test_case "run_pool runs every command"     `Quick test_run_pool_runs_every_command;
      Alcotest.test_case "run_pool reports the failure"    `Quick test_run_pool_reports_the_failed_command;
      Alcotest.test_case "run_pool runs jobs at once"      `Quick test_run_pool_runs_jobs_at_once;
      Alcotest.test_case "run_pool respects the bound"     `Quick test_run_pool_respects_the_bound;
      Alcotest.test_case "largest_first orders by size"    `Quick test_largest_first_orders_by_size;
      Alcotest.test_case "ensure with a fake compiler"     `Quick test_ensure_with_fake_cc;
    ]);
    ("serialize", [
      Alcotest.test_case "TInt serializes deterministically"  `Quick test_serialize_int_is_deterministic;
      Alcotest.test_case "distinct types → distinct bytes"    `Quick test_serialize_distinct_types_produce_distinct_bytes;
      Alcotest.test_case "TVar name included"                 `Quick test_serialize_tvar_includes_name;
      Alcotest.test_case "tuple order matters"                `Quick test_serialize_tuple_order_matters;
      Alcotest.test_case "record fields sorted"               `Quick test_serialize_record_fields_sorted;
      Alcotest.test_case "fn_def deterministic"               `Quick test_serialize_fn_def_deterministic;
      Alcotest.test_case "fn_def body change → new bytes"     `Quick test_serialize_fn_def_body_changes_output;
      Alcotest.test_case "type_def variant deterministic"     `Quick test_serialize_type_def_variant;
      Alcotest.test_case "sig excludes body"                  `Quick test_serialize_sig_excludes_body;
      Alcotest.test_case "sig changes on param type change"   `Quick test_serialize_sig_differs_on_param_type_change;
    ]);
    ("blake3", [
      Alcotest.test_case "same input → same hash"             `Quick test_blake3_same_input_same_hash;
      Alcotest.test_case "different inputs → different hashes" `Quick test_blake3_different_inputs_different_hashes;
      Alcotest.test_case "output is 64 hex chars"             `Quick test_blake3_output_is_64_hex_chars;
      Alcotest.test_case "known empty-input vector"           `Quick test_blake3_known_vector;
      Alcotest.test_case "cross-impl agreement w/ runtime march_blake3_hex" `Quick test_blake3_cross_impl_agreement_fixture;
      Alcotest.test_case "hash_fn_def produces hashes"        `Quick test_hash_fn_def;
      Alcotest.test_case "impl_hash changes with body"        `Quick test_impl_hash_changes_with_body;
      Alcotest.test_case "sig_hash stable across body change" `Quick test_sig_hash_stable_across_body_change;
    ]);
    ("cas_store", [
      Alcotest.test_case "store and lookup def"               `Quick test_cas_store_and_lookup_def;
      Alcotest.test_case "lookup miss returns None"           `Quick test_cas_lookup_miss_returns_none;
      Alcotest.test_case "name index"                         `Quick test_cas_name_index;
      Alcotest.test_case "store and lookup artifact"          `Quick test_cas_store_artifact_and_lookup;
      Alcotest.test_case "artifact survives its source path being overwritten (v1 poisoning)" `Quick
        test_cas_artifact_survives_source_overwrite;
      Alcotest.test_case "runtime identity tracks sources"    `Quick test_cas_runtime_identity_changes_with_sources;
      Alcotest.test_case "runtime identity ignores non-C"     `Quick test_cas_runtime_identity_ignores_non_c_files;
      Alcotest.test_case "runtime identity tracks nested sources" `Quick test_cas_runtime_identity_tracks_nested_sources;
      Alcotest.test_case "runtime identity tracks symlinked sources" `Quick test_cas_runtime_identity_tracks_symlinked_sources;
      Alcotest.test_case "compilation hash follows registered runtime dir" `Quick
        test_cas_compilation_hash_follows_registered_runtime_dir;
      Alcotest.test_case "runtime dir fallback prefers exe-relative over cwd" `Quick
        test_cas_runtime_dir_fallback_prefers_exe_relative;
      Alcotest.test_case "copy_artifact missing src fails"    `Quick test_cas_copy_artifact_missing_src_fails;
      Alcotest.test_case "copy_artifact copies bytes"         `Quick test_cas_copy_artifact_copies;
      Alcotest.test_case "copy_artifact same file ok"         `Quick test_cas_copy_artifact_same_file_ok;
      Alcotest.test_case "compilation hash differs by target" `Quick test_cas_compilation_hash_differs_by_target;
      Alcotest.test_case "gc removes unreferenced"            `Quick test_cas_gc_removes_unreferenced;
      Alcotest.test_case "source text round trip (R10)"       `Quick test_cas_source_roundtrip;
      Alcotest.test_case "source: bad keys and big text (R10)" `Quick test_cas_source_refuses_bad_keys_and_big_text;
    ]);
    ("scc", [
      Alcotest.test_case "single non-recursive fn"            `Quick test_scc_single_non_recursive;
      Alcotest.test_case "self-recursive is Single"           `Quick test_scc_self_recursive_is_single;
      Alcotest.test_case "mutual recursion is Group"          `Quick test_scc_mutual_recursion_is_group;
      Alcotest.test_case "topological order respected"        `Quick test_scc_topological_order;
    ]);
    ("pipeline", [
      Alcotest.test_case "scc_impl_hash Single"               `Quick test_scc_impl_hash_single;
      Alcotest.test_case "scc_impl_hash Group"                `Quick test_scc_impl_hash_group;
      Alcotest.test_case "hash_module independent fns"        `Quick test_hash_module_independent_fns_two_sccs;
      Alcotest.test_case "cache miss calls compiler"          `Quick test_compile_scc_cache_miss_calls_compiler;
      Alcotest.test_case "cache hit skips compiler"           `Quick test_compile_scc_cache_hit_skips_compiler;
      Alcotest.test_case "returns compiler artifact path"     `Quick test_compile_scc_returns_artifact_path;
      Alcotest.test_case "cache hit returns cached path"      `Quick test_compile_scc_cache_hit_returns_cached_path;
      Alcotest.test_case "changed body causes cache miss"     `Quick test_changed_body_causes_cache_miss;
      Alcotest.test_case "different targets separate entries" `Quick test_different_targets_cause_separate_cache_entries;
    ]);
    ("def_id", [
      Alcotest.test_case "work entry captured layout ABI" `Quick test_work_entry_checks_captured_layout;
      Alcotest.test_case "def_id equality via hash"           `Quick test_def_id_equality;
      Alcotest.test_case "ADefRef tag is 0x80"                `Quick test_adefref_serialize_encodes_hash;
      Alcotest.test_case "ADefRef uses hash not name"         `Quick test_adefref_serializes_hash_not_name;
      Alcotest.test_case "ADefRef distinct hash → distinct"   `Quick test_adefref_distinct_hash_produces_distinct_bytes;
      Alcotest.test_case "dep hash change → caller impl_hash" `Quick test_impl_hash_changes_when_dependency_hash_changes;
      Alcotest.test_case "pipeline: callee body → caller hash" `Quick test_caller_impl_hash_tracks_callee_body_via_pipeline;
      Alcotest.test_case "pipeline: transitive dep propagation" `Quick test_impl_hash_propagates_transitively_via_pipeline;
      Alcotest.test_case "pipeline: unrelated def is isolated"  `Quick test_impl_hash_unaffected_by_unrelated_def_via_pipeline;
      Alcotest.test_case "pipeline: type layout → caller hash"  `Quick test_impl_hash_tracks_referenced_type_layout;
      Alcotest.test_case "pipeline: transitive type layout"     `Quick test_impl_hash_tracks_transitive_type_layout;
      Alcotest.test_case "pipeline: unreferenced type isolated" `Quick test_impl_hash_isolated_from_unreferenced_type;
    ]);
  ]

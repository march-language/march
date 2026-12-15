(* Cap_binary reader tests (design §4.2/§4.4, plan Task 5).

   Fixtures are synthesized in-process rather than compiled — the reader's
   contract is over file contents (symbols, magic blobs), not over the
   compiler, and forge's test env may not have a built march compiler.

   The two properties that must never regress:
   - a binary carrying EVERY cap symbol is classified Unstripped and its
     symbol set is NOT reported as capabilities (the app-invariance failure,
     design §3);
   - a binary carrying two manifest blobs is REJECTED (a planted blob must
     not shadow the real one, design §6). *)

open March_forge

let write_tmp content =
  let path = Filename.temp_file "cap_binary" ".bin" in
  let oc = open_out_bin path in
  output_string oc content;
  close_out oc;
  path

let manifest_blob json =
  let len = String.length json in
  let b = Buffer.create (16 + len) in
  Buffer.add_string b "MARCHCAP\x01";
  Buffer.add_char b (Char.chr (len land 0xff));
  Buffer.add_char b (Char.chr ((len lsr 8) land 0xff));
  Buffer.add_char b (Char.chr ((len lsr 16) land 0xff));
  Buffer.add_char b (Char.chr ((len lsr 24) land 0xff));
  Buffer.add_string b json;
  Buffer.contents b

let test_duplicate_manifest_is_an_error () =
  let data =
    "NOT-A-REAL-BINARY " ^ manifest_blob {|{"v":1}|} ^ " padding "
    ^ manifest_blob {|{"v":1,"planted":true}|}
  in
  let path = write_tmp data in
  (match Cap_binary.read path with
  | Ok _ -> Alcotest.fail "must not accept a binary with two manifest blobs"
  | Error msg ->
      Alcotest.(check bool) "error mentions manifest multiplicity" true
        (String.length msg > 0));
  Sys.remove path

let test_single_manifest_is_returned () =
  let json = {|{"v":1,"effective":["IO.Console"]}|} in
  let path = write_tmp ("prefix " ^ manifest_blob json ^ " suffix") in
  (match Cap_binary.read path with
  | Error e -> Alcotest.fail e
  | Ok t ->
      Alcotest.(check (option string)) "manifest json extracted" (Some json)
        t.Cap_binary.manifest);
  Sys.remove path

let test_no_symbols_no_manifest_classified_symbols_removed () =
  (* nm on a non-object file fails; reader must degrade to Symbols_removed
     with an empty cap list — never a clean "no capabilities" verdict at the
     caller's mercy: the build field says the channels were unavailable. *)
  let path = write_tmp "just some bytes, no symbols, no magic" in
  (match Cap_binary.read path with
  | Error e -> Alcotest.fail e
  | Ok t ->
      Alcotest.(check bool) "classified Symbols_removed" true
        (t.Cap_binary.build = Cap_binary.Symbols_removed);
      Alcotest.(check (list string)) "no caps claimed" [] t.Cap_binary.caps);
  Sys.remove path

let test_manifest_truncated_length_is_not_fatal () =
  (* A magic hit whose length field runs past EOF must not crash the reader;
     the blob is treated as absent. *)
  let path = write_tmp ("x " ^ "MARCHCAP\x01" ^ "\xff\xff\xff\x7f") in
  (match Cap_binary.read path with
  | Error e -> Alcotest.fail e
  | Ok t ->
      Alcotest.(check (option string)) "truncated manifest treated as absent"
        None t.Cap_binary.manifest);
  Sys.remove path

let with_c_object write check =
  let c_src = Filename.temp_file "capsyms" ".c" in
  let obj = Filename.temp_file "capsyms" ".o" in
  Fun.protect ~finally:(fun () -> Sys.remove c_src; Sys.remove obj) (fun () ->
    Out_channel.with_open_text c_src write;
    let rc =
      Sys.command
        (Printf.sprintf "clang -c %s -o %s" (Filename.quote c_src) (Filename.quote obj))
    in
    if rc <> 0 then Alcotest.fail "clang -c failed";
    match Cap_binary.read obj with
    | Error e -> Alcotest.fail e
    | Ok t -> check t)

let test_all_cap_symbols_classified_unstripped () =
  (* Defining every cap-bearing runtime symbol models a binary linked without
     dead-strip. That symbol set must never be reported as its capabilities. *)
  with_c_object
    (fun oc ->
      List.iter
        (fun (sym, _) -> Printf.fprintf oc "void %s(void) {}\n" sym)
        March_caps.Cap_symbols.table)
    (fun t ->
      Alcotest.(check bool) "classified Unstripped" true
        (t.Cap_binary.build = Cap_binary.Unstripped);
      Alcotest.(check bool)
        "caps are NOT the full lattice (only markers may contribute)" true
        (List.length t.Cap_binary.caps < List.length March_caps.Cap_symbols.all_caps))

let test_capability_markers_in_native_object () =
  (* The native object is ELF on Linux and Mach-O on macOS. Its three marker
     families have two underscores in C and the usual platform decoration. *)
  with_c_object
    (fun oc ->
      output_string oc
        "const char __march_cap_IO_Gpu_Dispatch = 1;\n\
         const char __march_capfrom_IO_Gpu_Dispatch__GpuAudit = 1;\n\
         const char __march_capdecl_IO_Gpu_Dispatch__GpuAudit = 1;\n\
         void march_gpu_dispatch_check_raw(void) {}\n")
    (fun t ->
      let rows = [ ("IO.Gpu.Dispatch", "GpuAudit") ] in
      Alcotest.(check (list string)) "flat marker" [ "IO.Gpu.Dispatch" ] t.Cap_binary.markers;
      Alcotest.(check (list (pair string string))) "attribution" rows t.Cap_binary.attribution;
      Alcotest.(check (list (pair string string))) "declared needs" rows t.Cap_binary.declarations;
      Alcotest.(check (list string)) "runtime symbol" [ "march_gpu_dispatch_check_raw" ] t.Cap_binary.rt_symbols;
      Alcotest.(check bool) "full coverage" true (t.Cap_binary.build = Cap_binary.Dead_stripped))

(* Declared path scopes (Cap_binary.scope_decls), the manifest channel
   `forge cap run` narrows its sandbox from. *)
let scopes_of data =
  let path = write_tmp data in
  let r =
    match Cap_binary.read path with
    | Error e -> Error e
    | Ok t -> Cap_binary.scope_decls t
  in
  Sys.remove path;
  r

let scopes_t = Alcotest.(result (list (pair string (option string))) string)

let test_scope_manifest_round_trip () =
  (* The writer is the compiler's own Cap_scope.manifest_json, so this pins
     writer and reader to one format. *)
  let json =
    match
      March_caps.Cap_scope.manifest_json
        [ ("IO.FileWrite", Some "/srv/out/"); ("IO", None); ("IO.Console", None) ]
    with
    | Some j -> j
    | None -> Alcotest.fail "a scoped declaration must produce a manifest"
  in
  Alcotest.check scopes_t "scopes read back, unscoped kept as None"
    (Ok [ ("IO", None); ("IO.FileWrite", Some "/srv/out") ])
    (scopes_of ("hdr " ^ manifest_blob json ^ " tail"))

let test_no_manifest_means_no_scopes () =
  (* An old binary (no manifest) and an unscoped program (no manifest either)
     both keep the unscoped sandbox. *)
  Alcotest.check scopes_t "no manifest => Ok []" (Ok [])
    (scopes_of "no manifest here");
  Alcotest.check scopes_t "manifest without a scopes key => Ok []" (Ok [])
    (scopes_of (manifest_blob {|{"v":1,"effective":["IO.Console"]}|}))

let test_malformed_scopes_are_an_error () =
  (* Never silently widen a broken claim to "any path". *)
  List.iter
    (fun json ->
       match scopes_of (manifest_blob json) with
       | Ok _ -> Alcotest.failf "accepted malformed scopes: %s" json
       | Error _ -> ())
    [ {|{"v":1,"scopes":"/etc"}|};
      {|{"v":1,"scopes":[{"cap":"IO.FileRead","scope":"relative/dir"}]}|};
      {|{"v":1,"scopes":[{"scope":"/etc"}]}|};
      {|{"v":1,"scopes":[|} ]

let tests =
  [
    Alcotest.test_case "scope manifest round-trips" `Quick
      test_scope_manifest_round_trip;
    Alcotest.test_case "no manifest => no scopes" `Quick
      test_no_manifest_means_no_scopes;
    Alcotest.test_case "malformed scopes are an error" `Quick
      test_malformed_scopes_are_an_error;
    Alcotest.test_case "duplicate manifest blobs are rejected" `Quick
      test_duplicate_manifest_is_an_error;
    Alcotest.test_case "all-cap-symbols binary is Unstripped, caps withheld"
      `Quick test_all_cap_symbols_classified_unstripped;
    Alcotest.test_case "native object retains all capability marker families"
      `Quick test_capability_markers_in_native_object;
    Alcotest.test_case "single manifest is extracted" `Quick
      test_single_manifest_is_returned;
    Alcotest.test_case "no channels -> Symbols_removed, no caps claimed" `Quick
      test_no_symbols_no_manifest_classified_symbols_removed;
    Alcotest.test_case "truncated manifest length is non-fatal" `Quick
      test_manifest_truncated_length_is_not_fatal;
  ]

let () = Alcotest.run "cap_binary" [ ("cap_binary", tests) ]

(** forge clean [--cas|--all] — remove build artifacts

    Moved to March: forge/march/cmd_clean.march is what a forge with the
    forge-march program beside it runs (forge/lib/march_program.ml).  This is
    the fallback, held equal to it by forge/test/test_forge_march.ml.  A
    change here is a change there. *)

let rm_rf path =
  let _ = Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote path)) in
  ()

(** Remove the dependency-grants files forge writes under [.forge/]
    ([dep-grants-<digest>], content-addressed, never deleted by a build so
    that commands running at once cannot remove each other's) and any
    [dep-grants.*.tmp] a crash left between writing and renaming.  The next
    command that runs march writes the one it needs again.  Every mode of
    [forge clean] does this. *)
let sweep_dep_grants (proj : Project.project) =
  let dir = Filename.concat proj.Project.root ".forge" in
  match Sys.readdir dir with
  | exception Sys_error _ -> ()
  | names ->
    Array.iter (fun n ->
        if String.starts_with ~prefix:"dep-grants-" n
        || (String.starts_with ~prefix:"dep-grants." n && Filename.check_suffix n ".tmp")
        then (try Sys.remove (Filename.concat dir n) with Sys_error _ -> ()))
      names

(** Remove the compiler's store of compiled unit objects,
    [~/.march/cas/objects-v1] ([March_cas.Object_store]).  It is shared by
    every project of this user: the next split build of any of them compiles
    all its units once.  [--cas] and [--all] do this. *)
let clean_object_store () =
  match March_cas.Object_store.root () with
  | Some root when Sys.file_exists root ->
    rm_rf root;
    Printf.printf "cleaned %s\n%!" root
  | _ -> ()

(** Remove the compiler's store of dependency typecheck layers,
    [~/.march/cas/tclayers-v1] ([March_cas.Tc_layer_store]).  Shared by every
    project of this user: the next build of any of them typechecks its
    dependencies once.  [--cas] and [--all] do this. *)
let clean_typecheck_layers () =
  match March_cas.Tc_layer_store.root () with
  | Some root when Sys.file_exists root ->
    rm_rf root;
    Printf.printf "cleaned %s\n%!" root
  | _ -> ()

(** Remove the compiler's store of typechecked project modules,
    [~/.march/cas/tcmodules-v1] ([March_cas.Tc_module_store]).  Shared like the
    layers. *)
let clean_typecheck_modules () =
  match March_cas.Tc_module_store.root () with
  | Some root when Sys.file_exists root ->
    rm_rf root;
    Printf.printf "cleaned %s\n%!" root
  | _ -> ()

let run ~cas ~all =
  match Project.load () with
  | Error msg -> Error msg
  | Ok proj ->
    sweep_dep_grants proj;
    let march_dir = Filename.concat proj.Project.root ".march" in
    if all then begin
      if Sys.file_exists march_dir then rm_rf march_dir;
      Printf.printf "cleaned %s\n%!" march_dir;
      clean_object_store ();
      clean_typecheck_layers ();
      clean_typecheck_modules ();
      Ok ()
    end else if cas then begin
      let build_dir = Filename.concat march_dir "build" in
      let cas_dir   = Filename.concat march_dir "cas" in
      if Sys.file_exists build_dir then rm_rf build_dir;
      if Sys.file_exists cas_dir   then rm_rf cas_dir;
      Printf.printf "cleaned build/ and cas/\n%!";
      clean_object_store ();
      clean_typecheck_layers ();
      clean_typecheck_modules ();
      Ok ()
    end else begin
      let build_dir = Filename.concat march_dir "build" in
      if Sys.file_exists build_dir then rm_rf build_dir;
      Printf.printf "cleaned build/\n%!";
      Ok ()
    end

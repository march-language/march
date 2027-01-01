(** The store of typechecked project modules, [~/.march/cas/tcmodules-v1/]
    (specs/features/typecheck-module-store.md): one file per module group, named
    by the digest of what its check started from.

    This module only keeps bytes.  What is in a file, and the digest inside it
    that tells a whole file from a damaged one, is
    [March_typecheck.Typecheck_modstore]'s.  A file is written to a temporary
    name and renamed, so a reader sees a whole file or none.  The store trims
    itself, least recently used first, to [MARCH_TYPECHECK_MODULES_MAX_MB]
    megabytes (default 64).  [forge clean --cas] removes it. *)

let version = "tcmodules-v1"

let root () : string option =
  Option.map (fun layers -> Filename.concat (Filename.dirname layers) version)
    (Tc_layer_store.root ())

let path root key = Filename.concat root (key ^ ".module")

let find ~(key : string) : string option =
  Option.bind (root ()) (fun root ->
      let p = path root key in
      let found = Tc_layer_store.read_all p in
      (* Mark it used, for the trim. *)
      if found <> None then (try Unix.utimes p 0.0 0.0 with Unix.Unix_error _ -> ());
      found)

let store ~(key : string) (contents : string) : unit =
  Option.iter (fun root ->
      try
        Tc_layer_store.mkdir_p root;
        Tc_layer_store.write_atomic (path root key) contents
      with Unix.Unix_error _ | Sys_error _ -> ()) (root ())

(** Once per build that stored something. *)
let trim () : unit =
  let mb = match Option.bind (Sys.getenv_opt "MARCH_TYPECHECK_MODULES_MAX_MB") int_of_string_opt with
    | Some n when n >= 0 -> n
    | _ -> 64 in
  Option.iter (fun root -> Tc_layer_store.trim_dir ~root ~limit:(mb * 1024 * 1024)) (root ())

(* See path_ops.mli. *)

(* (builtin, [(path argument index, the capability its wrapper checks it
   under)]).  Each stdlib entry point checks exactly these
   (`Authority.check(kind, path)`, stdlib/file.march, dir.march, csv.march):
   `File.copy` reads its source and writes its destination, `File.rename`
   writes both. *)
let r = "IO.FileRead"
let w = "IO.FileWrite"

let builtins : (string * (int * string) list) list = [
  ("file_read", [ (0, r) ]); ("file_open", [ (0, r) ]); ("file_exists", [ (0, r) ]);
  ("file_stat", [ (0, r) ]); ("dir_list", [ (0, r) ]); ("dir_exists", [ (0, r) ]);
  ("file_write", [ (0, w) ]); ("file_append", [ (0, w) ]); ("file_append_sync", [ (0, w) ]); ("file_delete", [ (0, w) ]);
  (* file_symlink(target, path): the link is written at argument 1.  The
     target is text; nothing is opened there. *)
  ("file_symlink", [ (1, w) ]); ("file_read_link", [ (0, r) ]); ("file_real_path", [ (0, r) ]);
  ("file_open_write", [ (0, w) ]); ("dir_open", [ (0, r) ]); ("dir_open_write", [ (0, w) ]);
  ("dir_mkdir", [ (0, w) ]); ("dir_mkdir_p", [ (0, w) ]); ("dir_rmdir", [ (0, w) ]);
  ("dir_rm_rf", [ (0, w) ]);
  (* csv_open(path, delimiter, mode): the path is argument 0 (the mode is
     the atom).  Missing until 2026-09-28, so a scoped IO.FileRead never
     checked it. *)
  ("csv_open", [ (0, r) ]);
  ("file_rename", [ (0, w); (1, w) ]); ("file_copy", [ (0, r); (1, w) ]);
]

let builtin_indices = List.map (fun (b, ps) -> (b, List.map fst ps)) builtins

let entries : (string * (string * (int * string) list)) list =
  List.concat_map (fun (builtin, ps) ->
      match Cap_ops.classify builtin with
      | Some (Cap_ops.Checked { entry; _ }) -> List.map (fun e -> (e, (builtin, ps))) entry
      | _ -> [])
    builtins

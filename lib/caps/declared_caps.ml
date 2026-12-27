(* What a package's source DECLARES, and how two grants compare: the two
   questions `forge audit` asks that take the compiler's parser.  forge is
   linked with this module; `march caps --declared` and `march caps
   --grant-diff` print its answers for a program that is not (the forge
   written in March, forge/march/audit.march). *)

module A = March_ast.Ast

(** Every [needs] path declared anywhere in [decls], including nested modules.
    Paths are dot-joined ("IO.FileRead"), matching how the compiler and
    [forge cap] spell them. *)
let rec needs_in_decls (decls : A.decl list) : string list =
  List.concat_map
    (function
      | A.DNeeds (paths, _) ->
        (* Render the scope into the reported string: a dependency narrowed to
           IO.FileRead("/etc/app") must not audit identically to one that reads
           anywhere, and the baseline diff compares these strings. *)
        List.map
          (fun (path, scope) ->
             let p = String.concat "." (List.map (fun (n : A.name) -> n.A.txt) path) in
             match scope with None -> p | Some sc -> Printf.sprintf "%s(%s)" p sc)
          paths
      | A.DMod (_, _, inner, _) -> needs_in_decls inner
      | _ -> [])
    decls

let parse_file path : A.decl list option =
  try
    let ic = open_in path in
    let src = really_input_string ic (in_channel_length ic) in
    close_in ic;
    let lexbuf = Lexing.from_string src in
    lexbuf.Lexing.lex_curr_p <-
      { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = path };
    let m =
      March_parser.Parse.module_of_lexbuf lexbuf
    in
    Some m.A.mod_decls
  with _ -> None

(** Recursively collect .march files, skipping the build/cache directory so a
    vendored copy of a dependency's own deps is not counted as this package's
    surface. *)
let march_files_under root =
  let acc = ref [] in
  let rec walk ancestors dir =
    match March_fswalk.Fswalk.enter ancestors dir with
    | None -> ()
    | Some ancestors ->
    match Sys.readdir dir with
    | entries ->
      Array.iter
        (fun name ->
          if name <> ".march" && name <> ".git" then begin
            let path = Filename.concat dir name in
            if Sys.is_directory path then walk ancestors path
            else if Filename.check_suffix name ".march" then acc := path :: !acc
          end)
        entries
    | exception Sys_error _ -> ()
  in
  if Sys.file_exists root && Sys.is_directory root then walk March_fswalk.Fswalk.root root;
  List.sort compare !acc

(** The capability set a package declares, across every .march file it ships.
    A file that fails to parse contributes nothing — [forge build] is where a
    broken dependency should be reported, and failing the audit for it would
    conflate "cannot read" with "asks for nothing". *)
let of_dir (dir : string) : string list =
  march_files_under dir
  |> List.filter_map parse_file
  |> List.concat_map needs_in_decls
  |> List.sort_uniq compare

(** Whether grant entry [e] adds nothing to the entries [olds]: it is written
    there, or every scope it names is covered by a scope of some entry there.
    Compared as scopes, with the containment test the compiler uses for
    `needs` ([Capture_set.scope_covers]: the capability lattice, then
    [Cap_scope], [Host_scope] or [Name_scope] on the scope argument), so
    [IO.NetConnect("a.test")] is inside [IO.Network], and a reordered option
    list or a path with a trailing [/] is the same grant.  An entry that does
    not parse as `needs` syntax is compared as text: unknown is "new". *)
let grant_entry_covered ~(olds : string list) (e : string) : bool =
  let module C = Capture_set in
  let scopes_of text =
    match Dep_grants.parse_scope_text text with
    | Error _ -> None
    | Ok entries ->
      Some
        (List.map
           (fun ((path : A.name list), arg) ->
              { C.kind = String.concat "." (List.map (fun (n : A.name) -> n.A.txt) path);
                arg })
           entries)
  in
  List.mem e olds
  ||
  match scopes_of e with
  | None -> false
  | Some need ->
    let have = List.concat (List.filter_map scopes_of olds) in
    List.for_all (fun n -> List.exists (fun h -> C.scope_covers h n) have) need

(** The entries [news] has that add to [olds], and the entries of [olds] that
    [news] no longer covers. *)
let grant_diff ~(olds : string list) ~(news : string list) : string list * string list =
  ( List.filter (fun e -> not (grant_entry_covered ~olds e)) news,
    List.filter (fun e -> not (grant_entry_covered ~olds:news e)) olds )

(* ── The two answers as text ─────────────────────────────────────────── *)

(** One field of a line: tab, newline, carriage return and backslash escaped. *)
let field (s : string) : string =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | '\t' -> Buffer.add_string b "\\t"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\\' -> Buffer.add_string b "\\\\"
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

let line fields = String.concat "\t" (List.map field fields) ^ "\n"

let declared_magic = "declared-caps 1"
let grant_diff_magic = "grant-diff 1"

(** `march caps --declared DIR...`: the magic line, then for each directory a
    [dir] line and one [needs] line per capability, sorted. *)
let declared_text (dirs : string list) : string =
  String.concat ""
    ((declared_magic ^ "\n")
     :: List.concat_map
          (fun d -> line [ "dir"; d ] :: List.map (fun c -> line [ "needs"; c ]) (of_dir d))
          dirs)

(** `march caps --grant-diff`: the magic line, then a [gained] line per entry
    of [news] that adds to [olds] and a [lost] line per entry of [olds] that
    [news] no longer covers. *)
let grant_diff_text ~(olds : string list) ~(news : string list) : string =
  let gained, lost = grant_diff ~olds ~news in
  String.concat ""
    ((grant_diff_magic ^ "\n")
     :: (List.map (fun e -> line [ "gained"; e ]) gained @ List.map (fun e -> line [ "lost"; e ]) lost))

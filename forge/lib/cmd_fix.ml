(** forge fix — apply definitive auto-fixes emitted by the compiler. *)

type fix_kind =
  | FInsert of { after_line : int; text : string }
  | FDelete of { start_line : int; end_line : int }
  | FReplace of { start_line : int; start_col : int;
                  end_line   : int; end_col   : int; text : string }

type fix_item = {
  fi_file     : string;
  fi_severity : string;
  fi_message  : string;
  fi_code     : string;   (** the diagnostic's code, "" when it has none *)
  fi_fix      : fix_kind;
}

let parse_fix_kind fix_j : fix_kind =
  let open Yojson.Basic.Util in
  match fix_j |> member "kind" |> to_string with
  | "insert" ->
    let after_line = fix_j |> member "after_line" |> to_int in
    let text       = fix_j |> member "text"       |> to_string in
    FInsert { after_line; text }
  | "delete" ->
    let start_line = fix_j |> member "start_line" |> to_int in
    let end_line   = fix_j |> member "end_line"   |> to_int in
    FDelete { start_line; end_line }
  | "replace" ->
    let start_line = fix_j |> member "start_line" |> to_int in
    let start_col  = fix_j |> member "start_col"  |> to_int in
    let end_line   = fix_j |> member "end_line"   |> to_int in
    let end_col    = fix_j |> member "end_col"    |> to_int in
    let text       = fix_j |> member "text"       |> to_string in
    FReplace { start_line; start_col; end_line; end_col; text }
  | _ -> raise Exit

(* One item per edit: a multi-edit fix (`{"kind":"multi","edits":[…]}`, one
   diagnostic whose repair touches two places, e.g. a `needs` line and
   `main`'s grant) contributes each of its edits, all positioned against the
   original file like any other fix's. *)
(* A code carries a suffix after a colon (`cap_ceiling:IO.FileRead`). *)
let base_code c = match String.index_opt c ':' with Some i -> String.sub c 0 i | None -> c

let parse_fix_line ?(opt_in = []) line : fix_item list =
  try
    let j = Yojson.Basic.from_string line in
    let open Yojson.Basic.Util in
    let fix_j = j |> member "fix" in
    (* Only a machine-applicable fix is applied unasked: a guess or a fix
       with a placeholder is the programmer's call.  A fix with no tier (an
       older compiler) counts as machine-applicable.  Naming a diagnostic's
       code with `--only` ([opt_in]) is that call: its fixes apply whatever
       their tier (`forge fix --only migrate_rename_suggested` takes the
       compiler's rename guess). *)
    let tier = match fix_j with
      | `Assoc kv -> (match List.assoc_opt "applicability" kv with
          | Some (`String t) -> t | _ -> "machine-applicable")
      | _ -> "machine-applicable" in
    let code = match j |> member "code" with `String c -> base_code c | _ -> "" in
    if fix_j = `Null || (tier <> "machine-applicable" && not (List.mem code opt_in)) then []
    else begin
      let file = j |> member "file" |> to_string in
      let sev  = j |> member "severity" |> to_string in
      let msg  = j |> member "message" |> to_string in
      let code = match j |> member "code" with `String c -> c | _ -> "" in
      (* An edit in another file than the diagnostic's names it
         (`"file"`: the capture fix giving a callee in another module
         `needs c`); the callers apply it only to a file they own. *)
      let file_of e = match e |> member "file" with `String f -> f | _ -> file in
      let fixes =
        match fix_j |> member "kind" |> to_string with
        | "multi" -> List.map (fun e -> (file_of e, parse_fix_kind e)) (fix_j |> member "edits" |> to_list)
        | _ -> [ (file_of fix_j, parse_fix_kind fix_j) ]
      in
      List.map (fun (fi_file, fix) ->
          { fi_file; fi_severity = sev; fi_message = msg; fi_code = code;
            fi_fix = fix }) fixes
    end
  with _ -> []

(* The compiler to ask: [MARCH_BIN] when set (a worktree's freshly built
   compiler, say), else [march] on PATH. *)
let march_bin () =
  match Sys.getenv_opt "MARCH_BIN" with
  | Some b when b <> "" -> Filename.quote b
  | _ -> "march"

(* Run [cmd] and parse every fix line it prints. *)
let fixes_of_command ~opt_in cmd =
  let items = ref [] in
  let ic = Unix.open_process_in cmd in
  (try
    while true do
      let line = input_line ic in
      List.iter (fun fi -> items := fi :: !items) (parse_fix_line ~opt_in line)
    done
  with End_of_file -> ());
  ignore (Unix.close_process_in ic);
  !items

(* A project's fixes from ONE compiler run: `march --check-json F1 F2 ...`
   checks the program its first file (the entry) loads and prints every
   listed file's diagnostics, each file's fixes verified against that file
   just as `march --check-json FILE` would verify them
   (specs/progress/2026-12-03-forge-fix-one-compiler-run.md).  It used to be
   one `--check-json FILE` per file, each typechecking the whole dependency
   graph again: ~10 minutes a pass on a 76-file project. *)
let collect_project_fixes ?(opt_in = []) ?(library = false) ~lib_path_env files : fix_item list =
  if files = [] then []
  else
    fixes_of_command ~opt_in
      (Printf.sprintf "%s%s --check-json%s %s 2>/dev/null"
         lib_path_env (march_bin ()) (if library then " --library" else "")
         (String.concat " " (List.map Filename.quote files)))

(* [contracts] switches the input from the ordinary diagnostic stream
   (`march --check-json`) to the contract-generation one
   (`march --compile --report-contracts`), which emits the same NDJSON shape
   with an `insert` fix per function verified allocation-free.  [scope_globs]
   comes from forge.toml's `[contracts] no_alloc`.  One run per file: the
   files of [forge fix PATH...] are separate programs, and a contracts run
   compiles its file. *)
let collect_all_fixes ?(contracts = false) ?(scope_globs = []) ?(opt_in = []) ~lib_path_env files
  : fix_item list =
  List.concat_map (fun file ->
    let cmd =
      if contracts then
        (* No --no-cap-strict.  This command used to carry one because
           compiling a module with no `main` charged it the prelude's
           `IO.Console` and failed the ceiling, so `forge fix --contracts`
           reported nothing for any lib project.  That was a DCE rooting bug:
           the main-less module's own functions were matched by BARE name, so
           a user `add` also rooted `BigInt.add`, `Forge.add` and every other
           stdlib namesake, whose reachable code includes console IO.  Fixed at
           the root in bin/main.ml; this command now runs the ceiling like any
           other compile.
           (specs/progress/2026-09-18-cap-ceiling-rooted-stdlib-namesakes.md)

           The two earlier "it is String-dependent" / "it is platform-
           dependent" readings were artifacts of hand-repros that happened to
           drop or rename the colliding `add`.  If this ever regresses, check
           the NAMES of the module's functions before anything else. *)
        Printf.sprintf "%s%s --compile --report-contracts%s %s 2>/dev/null"
          lib_path_env (march_bin ())
          (if scope_globs = [] then ""
           else " --contract-scope " ^ Filename.quote (String.concat "," scope_globs))
          (Filename.quote file)
      else
        Printf.sprintf "%s%s --check-json %s 2>/dev/null"
          lib_path_env (march_bin ()) (Filename.quote file) in
    fixes_of_command ~opt_in cmd
  ) (List.rev files)

let read_lines path =
  let ic = open_in path in
  let lines = ref [| "" |] in
  (try
    while true do
      lines := Array.append !lines [| input_line ic |]
    done
  with End_of_file -> ());
  close_in ic;
  !lines

let write_lines path lines =
  (* Write through a symlink to the file it names: renaming the temp file over
     [path] would replace the link with a copy (2026-11-10: the corpus
     migration turned a test's shared node_b -> node_a link into a file). *)
  let path =
    match (Unix.lstat path).Unix.st_kind with
    | Unix.S_LNK -> (try Unix.realpath path with _ -> path)
    | _ -> path
    | exception Unix.Unix_error _ -> path in
  let tmp = path ^ ".fix.tmp" in
  let oc = open_out tmp in
  (* Every line ends with a newline, the last included: [read_lines] cannot
     tell whether the file had a final one, and a source file should. Before
     2026-11-10 the last was dropped, so every fixed file lost its final
     newline. *)
  Array.iteri (fun i line ->
    if i > 0 then begin
      output_string oc line;
      output_char oc '\n'
    end
  ) lines;
  close_out oc;
  Sys.rename tmp path

(* (line, column): bottom-up, and right-to-left within a line, so two
   replaces on one line (both edits of a multi-edit fix, say) each still
   find their columns where the compiler computed them. *)
let fix_sort_key = function
  | FInsert { after_line; _ }    -> (after_line, max_int)
  | FDelete { end_line; _ }      -> (end_line, max_int)
  | FReplace { start_line; start_col; _ } -> (start_line, start_col)

let dedup_fixes items =
  let seen = Hashtbl.create 16 in
  List.filter (fun fi ->
    let key = match fi.fi_fix with
      | FInsert { after_line; text }     -> Printf.sprintf "I:%d:%s" after_line text
      | FDelete { start_line; end_line } -> Printf.sprintf "D:%d:%d" start_line end_line
      | FReplace { start_line; start_col; text; _ } ->
        Printf.sprintf "R:%d:%d:%s" start_line start_col text
    in
    if Hashtbl.mem seen key then false
    else (Hashtbl.add seen key (); true)
  ) items

let describe_fix path fi =
  match fi.fi_fix with
  | FInsert { after_line; text } ->
    Printf.printf "  insert after line %d: %s\n" after_line text
  | FDelete { start_line; end_line } ->
    if start_line = end_line then
      Printf.printf "  delete line %d\n" start_line
    else
      Printf.printf "  delete lines %d-%d\n" start_line end_line
  | FReplace { start_line; start_col; end_col; text; _ } ->
    Printf.printf "  replace %s:%d:%d-%d with: %s\n" path start_line start_col end_col text

let apply_fixes_to_file path items dry_run =
  let deduped = dedup_fixes items in
  let sorted  = List.sort (fun a b ->
    compare (fix_sort_key b.fi_fix) (fix_sort_key a.fi_fix)
  ) deduped in
  if sorted = [] then 0
  else if dry_run then begin
    Printf.printf "would fix %s:\n" path;
    List.iter (describe_fix path) (List.rev sorted);
    List.length sorted
  end else begin
    let lines = read_lines path in
    let lines_ref = ref lines in
    let count = ref 0 in
    List.iter (fun fi ->
      let ls = !lines_ref in
      let n  = Array.length ls - 1 in
      (match fi.fi_fix with
       | FInsert { after_line; text } when after_line >= 1 && after_line <= n ->
         let before = Array.sub ls 0 (after_line + 1) in
         let after  = Array.sub ls (after_line + 1) (Array.length ls - after_line - 1) in
         lines_ref := Array.concat [ before; [| text |]; after ];
         incr count
       | FDelete { start_line; end_line }
         when start_line >= 1 && end_line <= n && start_line <= end_line ->
         let before = Array.sub ls 0 start_line in
         let after  = Array.sub ls (end_line + 1)
                       (Array.length ls - end_line - 1) in
         lines_ref := Array.concat [ before; after ];
         incr count
       | FReplace { start_line; start_col; end_line; end_col; text }
         when start_line >= 1 && start_line <= n ->
         if start_line = end_line then begin
           let orig = ls.(start_line) in
           let safe_col c = max 0 (min c (String.length orig)) in
           let sc = safe_col start_col and ec = safe_col end_col in
           let new_line =
             String.sub orig 0 sc ^ text ^ String.sub orig ec (String.length orig - ec)
           in
           let new_lines = Array.copy ls in
           new_lines.(start_line) <- new_line;
           lines_ref := new_lines;
           incr count
         end
       | _ -> ()
      )
    ) sorted;
    write_lines path !lines_ref;
    !count
  end

(* Apply [items], grouped by file; returns (files changed, fixes applied). *)
let apply_items items dry_run =
  let by_file : (string, fix_item list) Hashtbl.t = Hashtbl.create 8 in
  List.iter (fun fi ->
    let cur = try Hashtbl.find by_file fi.fi_file with Not_found -> [] in
    Hashtbl.replace by_file fi.fi_file (fi :: cur)
  ) items;
  let total_fixes = ref 0 in
  let total_files = ref 0 in
  (* In path order: hash order changed with how the items arrived, so the
     "fixed" lines came out in a different order run to run. *)
  let files = List.sort compare (Hashtbl.fold (fun path _ acc -> path :: acc) by_file []) in
  List.iter (fun path ->
    let file_items = Hashtbl.find by_file path in
    let n = apply_fixes_to_file path file_items dry_run in
    if n > 0 then begin
      incr total_files;
      total_fixes := !total_fixes + n;
      if not dry_run then
        Printf.printf "fixed %s (%d change%s)\n" path n
          (if n = 1 then "" else "s")
    end
  ) files;
  (!total_files, !total_fixes)

(* Every .march file under [p] (a file or a directory), skipping dot
   directories and _build. *)
let march_files_under p =
  let rec go ancestors p =
    if Sys.file_exists p && Sys.is_directory p then
      match March_fswalk.Fswalk.enter ancestors p with
      | None -> []
      | Some ancestors ->
        Sys.readdir p |> Array.to_list |> List.sort compare
        |> List.concat_map (fun f ->
            if f = "" || f.[0] = '.' || f = "_build" then []
            else go ancestors (Filename.concat p f))
    else if Filename.check_suffix p ".march" && Sys.file_exists p then [ p ]
    else []
  in
  go March_fswalk.Fswalk.root p

(* [forge fix PATH...]: fix the .march files under the given paths, outside
   any project (a repository's test corpus, say). A fix can uncover the next
   one (a function's result now typechecks, so its caller's mismatch shows), so
   collect and apply until a pass applies nothing, at most [max_passes]. *)
let max_passes = 5

(* The codes whose fixes can uncover another fix in a project (see [run]):
   the steps of the untyped-call migration
   (specs/progress/2026-12-18-actor-call-untyped-deprecation.md).  A
   [deprecated] warning carries a fix only for an untyped call whose handler
   is typed. *)
let chaining_codes =
  [ "call_not_a_request"; "reply_untyped_rename"; "reply_param_unannotated"; "deprecated" ]

let run_paths ?(dry_run = false) ?(only = []) (paths : string list) =
  (* One name per file: a symlink beside its target (test/two_node's
     node_b.march -> node_a.march) would get every fix twice. *)
  let files =
    let seen = Hashtbl.create 64 in
    List.filter
      (fun f ->
        let key = try Unix.realpath f with Unix.Unix_error _ -> f in
        if Hashtbl.mem seen key then false else (Hashtbl.add seen key (); true))
      (List.concat_map march_files_under paths)
  in
  if files = [] then Error "no .march files under the given paths"
  else begin
    let rec go pass files_acc fixes_acc =
      let items = collect_all_fixes ~opt_in:only ~lib_path_env:"" files in
      let items =
        if only = [] then items
        else List.filter (fun fi -> List.mem (base_code fi.fi_code) only) items in
      (* Only the files asked about: an edit in another (a dependency's
         signature) is not this run's to make. *)
      let reals = List.map (fun f -> try Unix.realpath f with Unix.Unix_error _ -> f) files in
      let items = List.filter (fun fi ->
          List.mem (try Unix.realpath fi.fi_file with Unix.Unix_error _ -> fi.fi_file) reals) items in
      let (nf, nx) = apply_items items dry_run in
      let files_acc = files_acc + nf and fixes_acc = fixes_acc + nx in
      if nx = 0 || dry_run || pass >= max_passes then (files_acc, fixes_acc)
      else go (pass + 1) files_acc fixes_acc
    in
    let (nf, nx) = go 1 0 0 in
    if nx = 0 then Ok "no auto-fixable diagnostics found"
    else
      Ok (Printf.sprintf "%d file change%s, %d fix%s applied%s"
            nf (if nf = 1 then "" else "s")
            nx (if nx = 1 then "" else "es")
            (if dry_run then " (dry run — no files written)" else ""))
  end

(* [files] with the one the compiler should take as the entry first: an
   app's or tool's entry (already first), else a library's root module
   `lib/<package>.march` when there is one.  The entry decides which modules
   the run loads, and the root module is the one that names the rest. *)
let project_entry_first (proj : Project.project) files =
  match proj.Project.project_type with
  | Project.App | Project.Tool -> files
  | Project.Lib ->
    let root_mod =
      Filename.concat (Filename.concat proj.Project.root "lib") (proj.Project.name ^ ".march") in
    let real f = try Unix.realpath f with Unix.Unix_error _ -> f in
    match List.partition (fun f -> real f = real root_mod) files with
    | (r :: _, rest) -> r :: rest
    | ([], _) -> files

(** Is [path] the directory [root] or inside it?  Both are real paths.  A
    longer name that starts with the root's is another directory: `p2` is not
    in `p`, and its files are not this project's to edit. *)
let inside ~root path =
  path = root || String.starts_with ~prefix:(if root = "/" then root else root ^ "/") path

(** The March program's arguments ([forge/march/cmd_fix.march]). *)
let program_args ~dry_run ~contracts ~only paths =
  [ "fix" ] @ (if dry_run then [ "--dry-run" ] else []) @ (if contracts then [ "--contracts" ] else [])
  @ List.concat_map (fun c -> [ "--only"; c ]) only @ ("--" :: paths)

let run ?(dry_run = false) ?(contracts = false) ?(only = []) () =
  match Project.load () with
  | Error msg -> Error msg
  | Ok proj ->
    let lib_dir   = Filename.concat proj.Project.root "lib" in
    let files     = Cmd_build.find_march_files lib_dir in
    let all_files =
      match proj.Project.project_type with
      | Project.Lib -> files
      | Project.App | Project.Tool ->
        match Project.entry proj with
        | Error _ -> files
        | Ok entry_path ->
        let entry_abs = try Unix.realpath entry_path with _ -> entry_path in
        let already   = List.exists (fun f ->
          (try Unix.realpath f with _ -> f) = entry_abs) files in
        if already then files else entry_path :: files
    in
    if all_files = [] then Error (Printf.sprintf "no .march files found in %s" lib_dir)
    else begin
      let lib_path_env = Cmd_build.lib_path_env proj in
      let root = proj.Project.root in
      (* A fix can uncover the next one: the untyped-call migration is a
         chain (old code renamed to the untyped form, the handler typed, its
         calls in other files typed, then the callers' use of the error as
         text).  So when a pass applied a fix of one of those kinds
         ([chaining_codes]), collect and apply again, until a pass applies
         nothing, at most [max_passes].  Any other pass is the last: fixing a
         project stays one compiler run unless a fix can lead to another
         (test_fix_project_one_compiler_run).  The contracts run is one pass:
         it compiles. *)
      let rec go pass files_acc fixes_acc =
        let items =
          if contracts then
            collect_all_fixes ~contracts ~opt_in:only
              ~scope_globs:proj.Project.contracts_no_alloc ~lib_path_env all_files
          else
            collect_project_fixes ~opt_in:only ~lib_path_env
              ~library:(proj.Project.project_type = Project.Lib)
              (project_entry_first proj all_files) in
        let items =
          if only = [] then items
          else List.filter (fun fi -> List.mem (base_code fi.fi_code) only) items in
        let owned = List.filter (fun fi ->
          let abs      = try Unix.realpath fi.fi_file with _ -> fi.fi_file in
          let abs_root = try Unix.realpath root       with _ -> root in
          inside ~root:abs_root abs
        ) items in
        let (nf, nx) = apply_items owned dry_run in
        let files_acc = files_acc + nf and fixes_acc = fixes_acc + nx in
        let chains = List.exists (fun fi -> List.mem (base_code fi.fi_code) chaining_codes) owned in
        if nx = 0 || not chains || dry_run || contracts || pass >= max_passes
        then (files_acc, fixes_acc)
        else go (pass + 1) files_acc fixes_acc in
        let (total_files, total_fixes) = go 1 0 0 in
        let total_files = ref total_files and total_fixes = ref total_fixes in
        if !total_fixes = 0 then
          Ok (if contracts then "no allocation contracts to add"
              else "no auto-fixable diagnostics found")
        else
          Ok (Printf.sprintf "%d file%s changed, %d fix%s applied%s"
            !total_files (if !total_files = 1 then "" else "s")
            !total_fixes (if !total_fixes = 1 then "" else "es")
            (if dry_run then " (dry run — no files written)" else ""))
    end

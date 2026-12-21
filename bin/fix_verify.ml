(** Emit-time verification of machine-applicable fixes
    (specs/progress/2026-11-06-fix-applicability-tiers.md).

    `--check-json` is what `forge fix`, the editor and agents read, and a
    fix marked machine-applicable there may be applied unasked.  So before it
    prints one, the driver tries it: it applies the fix to a copy of the
    source, checks the copy, and keeps the tier only when the fix cleared its
    own diagnostic and brought in nothing new.  Anything else is downgraded to
    maybe-incorrect: still offered, never applied unasked.

    "Brought in nothing new" is a comparison of the diagnostic codes before
    and after, counted with multiplicity: after the fix there must be fewer
    of the fixed diagnostic's code and no more of any other.  The corpus is
    full of programs with two independent mistakes, and a fix for one must
    not be blamed for the other; counting codes rather than matching spans
    also survives the line shifts an inserted or deleted line causes.

    The copy is checked by this same executable, with the same arguments,
    reading the patched text through [--fix-verify-source] while keeping the
    original file name: sibling modules, MARCH_LIB_PATH and the module's own
    identity resolve exactly as they did for the real run.  [MARCH_FIX_VERIFY=0]
    in the child (and for a caller who wants none) turns verification off.

    A parse error is verified in-process instead: the parser is cheap and pure,
    and a later-stage error the fix uncovers could not have been reported
    before it, so the test is only that parsing now gets past the fix. *)

module Err = March_errors.Errors

let enabled () = Sys.getenv_opt "MARCH_FIX_VERIFY" <> Some "0"

(* Individually verified fixes beyond this many are downgraded unchecked, so
   a file with dozens of fixes costs a bounded number of extra checks.  The
   batch check below normally settles them all in one. *)
let max_individual = 8

let code_re = Str.regexp {|"code":"\([^"\\]*\)"|}

(** The error and warning codes in an NDJSON stream, one per line.  A hint
    is advice, not a problem, so one a fix brings in (`needs IO` draws the
    "narrow this" hint) does not count against it. *)
(* A migration step's follow-up.  Moving a call from `Actor.call_untyped`
   to the typed `Actor.call` changes its error from a String to an
   `Actor.CallFailure`, so code that used the error as text now meets
   [call_failure_string], whose own fix moves it on (one more `forge fix`
   pass).  A diagnostic of one of these codes that a fix brings in is
   excused when it carries a machine-applicable fix of its own; it still
   counts when the fixes being judged are of that code themselves.  Such a
   code is read as [code ^ fixable_mark]. *)
let followup_codes = [ "call_failure_string" ]
let fixable_mark = "!fix"

let plain_code c =
  if String.ends_with ~suffix:fixable_mark c
  then String.sub c 0 (String.length c - String.length fixable_mark) else c

(* The first-release migration of old `Actor.call` code renames it to the
   untyped form (`call_not_a_request`, `reply_untyped_rename`), which is
   itself deprecated now; the next pass moves it on to the typed form where
   it can.  The warnings that say so, [deprecated] and
   [reply_param_unannotated], are excused where those renames bring them in
   and are all the fixes being judged. *)
let untyped_form_steps = [ "call_not_a_request"; "reply_untyped_rename" ]

(* The codes compared when judging fixes of [fixed_codes]: an excused
   follow-up left out, every other code plain. *)
let judged ~fixed_codes codes =
  let renames_only =
    fixed_codes <> [] && List.for_all (fun c -> List.mem c untyped_form_steps) fixed_codes in
  List.filter_map (fun c ->
      if String.ends_with ~suffix:fixable_mark c && not (List.mem (plain_code c) fixed_codes)
      then None
      else if renames_only
           && List.mem (plain_code c) [ "deprecated"; "reply_param_unannotated" ] then None
      else Some (plain_code c)) codes

(* A diagnostic's code as [codes_of_ndjson] would read it. *)
let marked_code (d : Err.diagnostic) =
  match d.fix with
  | Some f when f.tier = Err.Machine_applicable && List.mem d.code followup_codes ->
    d.code ^ fixable_mark
  | _ -> d.code

let codes_of_ndjson out =
  List.filter_map (fun l ->
      if String.starts_with ~prefix:{|{"severity":"hint"|} l then None
      else match Str.search_forward code_re l 0 with
        | _ ->
          let c = Str.matched_group 1 l in
          let machine =
            try ignore (Str.search_forward (Str.regexp_string {|"applicability":"machine-applicable"|}) l 0); true
            with Not_found -> false in
          Some (if machine && List.mem c followup_codes then c ^ fixable_mark else c)
        | exception Not_found -> None)
    (String.split_on_char '\n' out)

let count c codes = List.length (List.filter (( = ) c) codes)

(* A child run of this executable checking [patched] as the entry's text,
   with arguments [args] (default: this run's), started but not waited for. *)
type pending = { pid : int; tmps : string list; out : string }

let cleanup p =
  List.iter (fun t -> try Sys.remove t with _ -> ()) p.tmps;
  (try Sys.remove p.out with _ -> ())

(* A patched program: the entry's text, and [(file, text)] for each other
   module a fix edits (a callee's signature), read through
   [--fix-verify-overlay]. *)
type patched = { entry_text : string; overlays : (string * string) list }

let write_tmp text =
  let tmp = Filename.temp_file "march_fix_verify" ".march" in
  let oc = open_out_bin tmp in
  output_string oc text;
  close_out oc;
  tmp

let spawn_patched ?(args = Sys.argv) (p : patched) =
  let tmps = ref [] in
  let out = Filename.temp_file "march_fix_verify" ".json" in
  try
    let tmp = write_tmp p.entry_text in
    tmps := [ tmp ];
    let overlay_args =
      List.concat_map (fun (f, text) ->
          let t = write_tmp text in
          tmps := t :: !tmps;
          [ "--fix-verify-overlay"; f ^ "=" ^ t ]) p.overlays in
    (* [--check-json] whatever the run was: the codes are read from it. *)
    let args =
      Array.concat [ args; [| "--check-json"; "--fix-verify-source"; tmp |]; Array.of_list overlay_args ] in
    let prev = Sys.getenv_opt "MARCH_FIX_VERIFY" in
    Unix.putenv "MARCH_FIX_VERIFY" "0";
    let out_fd = Unix.openfile out [ Unix.O_WRONLY; Unix.O_TRUNC; Unix.O_CREAT ] 0o600 in
    let null = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
    let pid =
      Fun.protect
        ~finally:(fun () ->
            Unix.close out_fd; Unix.close null;
            Unix.putenv "MARCH_FIX_VERIFY" (Option.value prev ~default:""))
        (fun () -> Unix.create_process Sys.executable_name args Unix.stdin out_fd null) in
    Some { pid; tmps = !tmps; out }
  with _ -> cleanup { pid = 0; tmps = !tmps; out }; None

(* The codes the child printed; [None] when it could not be run. *)
let collect = function
  | None -> None
  | Some p ->
    try
      let _ = Unix.waitpid [] p.pid in
      let ic = open_in_bin p.out in
      let s = really_input_string ic (in_channel_length ic) in
      close_in ic;
      cleanup p;
      Some (codes_of_ndjson s)
    with _ -> cleanup p; None

(* The codes of [patched], checked by a child run. *)
let check_patched ?args patched = collect (spawn_patched ?args patched)

(* How many re-checks a multi-file run keeps going at once: each is a whole
   compiler (a few hundred MB on a real project).  MARCH_FIX_VERIFY_JOBS
   overrides. *)
let jobs () =
  match Option.bind (Sys.getenv_opt "MARCH_FIX_VERIFY_JOBS") int_of_string_opt with
  | Some n when n >= 1 -> n
  | _ -> max 1 (min 8 (Domain.recommended_domain_count () / 2))

(* [check_patched] for each [(args, patched)], at most [jobs ()] at a time;
   the results in order. *)
let check_many reqs =
  let jobs = jobs () in
  let rec go acc running = function
    | req :: rest when List.length running < jobs ->
      let (args, patched) = req in
      go acc (running @ [ spawn_patched ~args patched ]) rest
    | pending ->
      (match running with
       | [] -> List.rev acc
       | p :: running -> go (collect p :: acc) running pending)
  in
  go [] [] reqs

let downgrade (d : Err.diagnostic) =
  match d.fix with
  | Some f when f.tier = Err.Machine_applicable ->
    { d with fix = Some { f with tier = Err.Maybe_incorrect } }
  | _ -> d

let is_machine_applicable (d : Err.diagnostic) =
  match d.fix with Some f -> f.tier = Err.Machine_applicable | None -> false

let edits_of ds = List.filter_map (fun (d : Err.diagnostic) ->
    Option.map (fun (f : Err.fix) -> f.edit) d.fix) ds

let realpath p = try Unix.realpath p with Unix.Unix_error _ -> p

(* The file an edit names when it is not [file] (the diagnostic's). *)
let other_file ~file = function
  | Err.FReplace { span; _ } ->
    let f = span.March_ast.Ast.file in
    if f = "" || f = file || realpath f = realpath file then None else Some f
  | _ -> None

(** Whether [d]'s fix edits a file other than its own. *)
let edits_elsewhere (d : Err.diagnostic) =
  match d.fix with
  | None -> []
  | Some f ->
    List.sort_uniq compare
      (List.filter_map (other_file ~file:d.span.March_ast.Ast.file) (Err.fix_edits f.edit))

(* [ds]' fixes applied: those in [file] to [src], the rest to their own
   files' text (unreadable ones are left out, and the check then fails). *)
let patch ~file src ds : patched =
  let edits = List.concat_map Err.fix_edits (edits_of ds) in
  let here, there = List.partition (fun e -> other_file ~file e = None) edits in
  let files = List.sort_uniq compare (List.filter_map (other_file ~file) there) in
  let overlays =
    List.filter_map (fun f ->
        match In_channel.with_open_bin f In_channel.input_all with
        | text -> Some (f, Err.apply_edits text (List.filter (fun e -> other_file ~file e = Some f) there))
        | exception Sys_error _ -> None) files in
  { entry_text = Err.apply_edits src here; overlays }

(* The verdict on all of [fixed] at once: [after] (the codes with them
   applied) has fewer of each fixed code, by as many as were fixed, and no
   more of any other, than [before]. *)
let batch_clean ~before ~fixed = function
  | None -> false
  | Some after ->
    let fixed_codes = List.map (fun (d : Err.diagnostic) -> d.code) fixed in
    let before = judged ~fixed_codes before and after = judged ~fixed_codes after in
    let n_fixed c = count c fixed_codes in
    List.for_all (fun c -> count c after <= count c before - n_fixed c)
      (List.sort_uniq compare (before @ after))

(* The verdict on [d] alone: fewer of its code, no more of any other. *)
let alone_clean ~before (d : Err.diagnostic) = function
  | None -> false
  | Some after ->
    let before = judged ~fixed_codes:[ d.code ] before
    and after = judged ~fixed_codes:[ d.code ] after in
    count d.code after < count d.code before
    && List.for_all (fun c -> c = d.code || count c after <= count c before)
      (List.sort_uniq compare after)

let downgrade_failed failed diags =
  if failed = [] then diags
  else List.map (fun d -> if List.memq d failed then downgrade d else d) diags

(** [diags] (a type-checked program's, as `--check-json` is about to print
    them) with every machine-applicable fix that does not survive a re-check
    downgraded.  [verifiable d] says which diagnostics are this file's own. *)
let verify ?(file = "") ~src ~(verifiable : Err.diagnostic -> bool) (diags : Err.diagnostic list) =
  let is_candidate (d : Err.diagnostic) =
    verifiable d && d.severity <> Err.Hint && is_machine_applicable d in
  let candidates = List.filter is_candidate diags in
  if candidates = [] || not (enabled ()) then diags
  else begin
    let before = List.map marked_code
        (List.filter (fun (d : Err.diagnostic) -> verifiable d && d.severity <> Err.Hint) diags) in
    let run ds = check_patched (patch ~file src ds) in
    (* Every candidate at once: when that is clean, so is each one. *)
    if batch_clean ~before ~fixed:candidates (run candidates) then diags
    else
      downgrade_failed
        (List.filteri (fun i d ->
             not (i < max_individual && alone_clean ~before d (run [ d ]))) candidates)
        diags
  end

(** This run's command line with the listed input [files] taken out: the
    flags a child run of some of them repeats.  An option value spelled
    exactly like an input file would be dropped too; forge passes none. *)
let base_args ~files =
  match Array.to_list Sys.argv with
  | [] -> [| Sys.executable_name |]
  | argv0 :: rest -> Array.of_list (argv0 :: List.filter (fun a -> not (List.mem a files)) rest)

(** [verify] for a multi-file `--check-json F1 F2 ...` run, which checks a
    whole project in one process for `forge fix` (it used to run
    `--check-json FILE` once per file).  Each listed file's
    machine-applicable fixes are tried exactly as that per-file run tried
    them: in the program `--check-json FILE` checks, FILE as the entry (its
    text patched through [--fix-verify-source]), against the codes that
    program has unpatched.  Not against this run's program: which modules a
    run loads, and so which diagnostics it reports, depends on its entry
    (measured on conduit, 2026-12-03: a module's capture error showed up
    under some entries and not others), and a fix judged in another program
    than its own per-file run's got another verdict.

    So a file with fixes costs a re-check for its baseline (none for the
    entry, whose baseline is this run) and one for its fixes together, the
    files' re-checks running side by side ({!jobs}), and a file without
    fixes costs nothing.  When a file's fixes are not clean together, each
    of its first [max_individual] is tried alone, as {!verify} does.  A
    machine-applicable fix in a user file that was not listed (a dependency
    on MARCH_LIB_PATH) is downgraded: nothing tried it.  Hints are left as
    {!verify} leaves them. *)
let verify_files ~entry ~files ~(verifiable : Err.diagnostic -> bool)
    (diags : Err.diagnostic list) =
  if not (enabled ()) then diags
  else begin
    let reals = Hashtbl.create 64 in
    let real f =
      match Hashtbl.find_opt reals f with
      | Some r -> r
      | None -> let r = realpath f in Hashtbl.replace reals f r; r in
    let file_of (d : Err.diagnostic) = real d.span.March_ast.Ast.file in
    (* Each listed file once, by real path, under the spelling it was listed
       with (the spelling its per-file run's entry had). *)
    let listed =
      List.fold_left (fun acc f ->
          if List.mem_assoc (real f) acc then acc else acc @ [ (real f, f) ]) [] files in
    let is_candidate (d : Err.diagnostic) =
      verifiable d && d.severity <> Err.Hint && is_machine_applicable d in
    let diags =
      List.map (fun d ->
          if is_candidate d
             && (not (List.mem_assoc (file_of d) listed)
                 || List.exists (fun f -> not (List.mem_assoc (real f) listed)) (edits_elsewhere d))
          then downgrade d else d)
        diags in
    let entry_before = List.map marked_code
        (List.filter (fun (d : Err.diagnostic) -> verifiable d && d.severity <> Err.Hint) diags) in
    (* (is the entry, single-file arguments, text, candidates) per listed
       file with any; a file that cannot be read has its fixes downgraded. *)
    let unreadable = ref [] in
    let groups =
      List.filter_map (fun (rf, f) ->
          match List.filter (fun d -> is_candidate d && file_of d = rf) diags with
          | [] -> None
          | cs ->
            match In_channel.with_open_bin f In_channel.input_all with
            | src -> Some (rf = real entry, Array.append (base_args ~files) [| f |], (f, src), cs)
            | exception Sys_error _ -> unreadable := cs @ !unreadable; None)
        listed in
    let patched (file, src) ds = patch ~file src ds in
    let unpatched (_, src) = { entry_text = src; overlays = [] } in
    (* Baselines, then each file's fixes together. *)
    let baselines =
      let others = List.filter (fun (is_entry, _, _, _) -> not is_entry) groups in
      let codes = check_many (List.map (fun (_, args, src, _) -> (args, unpatched src)) others) in
      let tbl = List.combine (List.map (fun (_, args, _, _) -> args) others) codes in
      List.map (fun (is_entry, args, _, _) ->
          if is_entry then Some entry_before else List.assq args tbl) groups in
    (* A listed file's fixes are also tried in the program the entry loads,
       when that file is not the entry: a fix that checks in its own file's
       program can still break a caller only the entry reaches (a call
       moved to the typed `Actor.call` changes its result's type, and a
       helper in the entry may take that result and an untyped one alike).
       In the entry's program no code but the fixed ones may grow. *)
    let rentry = real entry in
    let entry_src =
      try Some (In_channel.with_open_bin entry In_channel.input_all) with Sys_error _ -> None in
    let entry_args = Array.append (base_args ~files) [| entry |] in
    let in_entry src ds =
      let p = patched src ds in
      let all = (fst src, p.entry_text) :: p.overlays in
      let etext = match List.find_opt (fun (g, _) -> real g = rentry) all with
        | Some (_, t) -> t
        | None -> Option.value entry_src ~default:"" in
      { entry_text = etext; overlays = List.filter (fun (g, _) -> real g <> rentry) all } in
    let entry_base =
      match entry_src with
      | Some esrc when List.exists (fun (is_entry, _, _, _) -> not is_entry) groups ->
        check_patched ~args:entry_args { entry_text = esrc; overlays = [] }
      | _ -> None in
    let entry_clean ~(fixed : Err.diagnostic list) = function
      | None -> true                          (* the entry's own fixes *)
      | Some None -> false
      | Some (Some after) ->
        (match entry_base with
         | None -> false
         | Some before ->
           let fixed_codes = List.map (fun (d : Err.diagnostic) -> d.code) fixed in
           let before = judged ~fixed_codes before and after = judged ~fixed_codes after in
           List.for_all (fun c -> List.mem c fixed_codes || count c after <= count c before)
             (List.sort_uniq compare after)) in
    (* [check_many] over the requests that are there, the answers back in
       place: [None] where there was none. *)
    let check_opt reqs =
      let res = ref (check_many (List.filter_map Fun.id reqs)) in
      List.map (function
          | None -> None
          | Some _ -> let r = List.hd !res in res := List.tl !res; Some r) reqs in
    (* Every file's fixes at once, in the entry's program.  Fixes in two
       files can need each other: a handler typed in one file changes what
       a function there returns, and the caller in the entry, whose call is
       typed by the other fix, only checks with both.  When the whole set
       leaves the entry's program no worse, each file needs only its own
       batch clean (the entry's own batch is the whole set's). *)
    let all_fixed = List.concat_map (fun (_, _, _, cs) -> cs) groups in
    let global_ok =
      entry_base <> None
      && (let overlays =
            List.concat_map (fun (_, _, src, cs) ->
                let p = patched src cs in (fst src, p.entry_text) :: p.overlays) groups in
          (* One text per file: a file both fixed and named by another's edit
             keeps its own patched text. *)
          let seen = Hashtbl.create 8 in
          let overlays = List.filter (fun (f, _) ->
              let r = real f in
              if Hashtbl.mem seen r then false else (Hashtbl.add seen r (); true)) overlays in
          let etext = match List.find_opt (fun (g, _) -> real g = rentry) overlays with
            | Some (_, t) -> t
            | None -> Option.value entry_src ~default:"" in
          let req = { entry_text = etext;
                      overlays = List.filter (fun (g, _) -> real g <> rentry) overlays } in
          entry_clean ~fixed:all_fixed (Some (check_patched ~args:entry_args req))) in
    let batches =
      check_many (List.map (fun (_, args, src, cs) -> (args, patched src cs)) groups) in
    let entry_batches =
      check_opt (List.map (fun (is_entry, _, src, cs) ->
          if is_entry then None else Some (entry_args, in_entry src cs)) groups) in
    (* The files whose fixes were not clean together, each fix alone. *)
    let alone =
      List.concat
        (List.map2 (fun ((is_entry, args, src, cs), before) (batch, entry_batch) ->
             match before with
             | None -> List.map (fun d -> (d, None)) cs
             | Some _ when global_ok && is_entry -> []
             | Some before when global_ok && batch_clean ~before ~fixed:cs batch -> []
             | Some before when batch_clean ~before ~fixed:cs batch
                             && entry_clean ~fixed:cs entry_batch -> []
             | Some before ->
               List.mapi (fun i d ->
                   (d, if i < max_individual then Some (before, args, src, is_entry) else None)) cs)
            (List.combine groups baselines) (List.combine batches entry_batches)) in
    let tried = List.filter_map (fun (d, t) -> Option.map (fun t -> (d, t)) t) alone in
    let results =
      ref (List.combine
             (check_many (List.map (fun (d, (_, args, src, _)) -> (args, patched src [ d ])) tried))
             (check_opt (List.map (fun (d, (_, _, src, is_entry)) ->
                  if is_entry then None else Some (entry_args, in_entry src [ d ])) tried))) in
    let failed =
      List.filter_map (fun (d, t) ->
          match t with
          | None -> Some d
          | Some (before, _, _, _) ->
            let (r, er) = List.hd !results in
            results := List.tl !results;
            if alone_clean ~before d r && entry_clean ~fixed:[ d ] er then None else Some d)
        alone in
    downgrade_failed (failed @ !unreadable) diags
  end

(** Run [file] as a single-file `--check-json` child of this run (its own
    verification included) and return its NDJSON lines about [file]: for a
    listed file the multi-file run did not load. *)
let single_file_lines ~files file =
  let out = Filename.temp_file "march_check_json" ".json" in
  let cleanup () = try Sys.remove out with _ -> () in
  try
    let out_fd = Unix.openfile out [ Unix.O_WRONLY; Unix.O_TRUNC; Unix.O_CREAT ] 0o600 in
    let null = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
    let pid =
      Fun.protect ~finally:(fun () -> Unix.close out_fd; Unix.close null)
        (fun () ->
           Unix.create_process Sys.executable_name
             (Array.append (base_args ~files) [| file |]) Unix.stdin out_fd null) in
    let _ = Unix.waitpid [] pid in
    let s = In_channel.with_open_bin out In_channel.input_all in
    cleanup ();
    let rf = realpath file in
    let file_re = Str.regexp {|"file":"\([^"\\]*\)"|} in
    List.filter (fun l ->
        match Str.search_forward file_re l 0 with
        | _ -> let f = Str.matched_group 1 l in f = file || realpath f = rf
        | exception Not_found -> false)
      (String.split_on_char '\n' s)
  with _ -> cleanup (); []

(** A parse error's diagnostics, with a machine-applicable fix downgraded
    unless the patched source parses, or parses further: its first error now
    starts after the last line the fix touched. *)
let verify_parse ~filename ~src (diags : Err.diagnostic list) =
  if not (enabled ()) then diags
  else
    List.map (fun (d : Err.diagnostic) ->
        match d.fix with
        | Some f when f.tier = Err.Machine_applicable ->
          let patched = Err.apply_edits src [ f.edit ] in
          let delta =
            List.length (String.split_on_char '\n' patched)
            - List.length (String.split_on_char '\n' src) in
          let last_touched =
            List.fold_left (fun m e -> max m (match e with
                | Err.FInsert { after_line; _ } -> after_line + 1
                | Err.FDelete { start_line; _ } -> start_line
                | Err.FReplace { span; _ } -> span.March_ast.Ast.end_line
                | Err.FMulti _ -> 0)) 0 (Err.fix_edits f.edit) + max 0 delta in
          (match March_parser.Parse.module_ ~filename patched with
           | Ok _ -> d
           | Error (e :: _) when e.Err.span.March_ast.Ast.start_line > last_touched -> d
           | Error _ -> downgrade d)
        | _ -> d)
      diags

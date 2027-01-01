module O = March_refinecheck.Obligation
module Solver = March_refine.Solver
module A = March_ast.Ast
module Trust = March_refinecheck.Proof_trust

let kind_name = function
  | O.Precondition -> "precondition"
  | O.Postcondition -> "postcondition"
  | O.Division -> "division"
  | O.Termination -> "termination"
  | O.Overflow -> "overflow"
  | O.Assertion -> "assertion"

let realpath path = try Unix.realpath path with Unix.Unix_error _ -> path

let selected_sites ~is_user_span =
  let seen = Hashtbl.create 32 in
  let paths = Hashtbl.create 8 in
  let file_path file =
    match Hashtbl.find_opt paths file with
    | Some path -> path
    | None -> let path = realpath file in Hashtbl.add paths file path; path
  in
  O.all () |> List.filter_map (fun (o : O.t) ->
    if not (is_user_span o.span) then None else
    let site = Printf.sprintf "%s:%s@%s:%d:%d" (kind_name o.kind) o.callee
        (file_path o.span.file) o.span.start_line o.span.start_col in
    let index = 1 + Option.value ~default:0 (Hashtbl.find_opt seen site) in
    Hashtbl.replace seen site index;
    Some (Printf.sprintf "%s#%d" site index, o))

(* A counterfactual can change which checker handles a return. Match the
   expected condition and source tail as well as the report selector. *)
let replay_site (id, (o : O.t)) =
  let location = String.sub id 0 (String.rindex id '#') in
  let subject = Option.bind (O.proof_detail o) (fun d -> d.subject) in
  Digest.to_hex (Digest.string (Marshal.to_string (location, o.span, o.predicate, subject) [Marshal.No_sharing]))

let replay_sites sites =
  let index = Hashtbl.create 32 in
  List.iter (fun ((_, o) as site) -> Hashtbl.add index (replay_site site) o.O.verdict) sites;
  index

(* Check that the probe verified the same resolved program, including its
   imported sources, even if a file was edited during diagnostic replay. *)
let input_id (m : A.module_) =
  let compiler = Lazy.force March_cas.Cas.compiler_identity in
  Digest.to_hex (Digest.string (compiler ^ "\000" ^ Marshal.to_string m [Marshal.No_sharing]))

let print_trust_probe ~input ~is_user_span =
  let index = replay_sites (selected_sites ~is_user_span) in
  let rows = Hashtbl.fold (fun site verdict rows ->
    if verdict = O.Proved && Hashtbl.find_all index site = [O.Proved] then `String site :: rows else rows) index [] in
  print_endline (Yojson.Safe.to_string (`Assoc ["input", `String input; "proved", `List rows]))

(* The ids a probe may trust go in a file once they are long.  One
   command-line argument holds at most 128 KiB on Linux (MAX_ARG_STRLEN), an
   id is 33 bytes with its comma, and the standard library alone has about
   four thousand lemmas: at 3972 ids the `execve` failed with E2BIG, every
   probe was lost and each row's `trusted_dependencies` was `null`
   (2027-01-01, when `Map` gained its 3967th to 4017th).  `--proof-trust-probe
   @FILE` reads the same comma-separated list from FILE. *)
let probe_ids_inline_limit = 32768

let run_trust_probe ~filename ~options ~input ids =
  let output = Filename.temp_file "march-trust-probe" ".json" in
  let joined = String.concat "," ids in
  let ids_file =
    if String.length joined <= probe_ids_inline_limit then None
    else begin
      let path = Filename.temp_file "march-trust-probe" ".ids" in
      Out_channel.with_open_bin path (fun oc -> output_string oc joined);
      Some path
    end in
  Fun.protect ~finally:(fun () -> Sys.remove output; Option.iter Sys.remove ids_file) (fun () ->
    let filename = if String.starts_with ~prefix:"-" filename then "./" ^ filename else filename in
    let prog = Sys.executable_name in
    let ids_arg = match ids_file with Some path -> "@" ^ path | None -> joined in
    let argv = Array.of_list ([prog; "--proof-trust-probe"; ids_arg] @ options @ [filename]) in
    let status =
      let null = Unix.openfile "/dev/null" [Unix.O_RDWR; Unix.O_CLOEXEC] 0 in
      Fun.protect ~finally:(fun () -> Unix.close null) (fun () ->
        let out = Unix.openfile output [Unix.O_WRONLY; Unix.O_CLOEXEC] 0 in
        let pid = Fun.protect ~finally:(fun () -> Unix.close out) (fun () ->
          Unix.create_process prog argv null out null) in
        let rec wait () =
          try snd (Unix.waitpid [] pid) with Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
        in
        wait ())
    in
    match status with
    | Unix.WEXITED (0 | 1) ->
      let open Yojson.Safe.Util in
      let report = Yojson.Safe.from_file output in
      if member "input" report <> `String input then None
      else Some (member "proved" report |> to_list |> List.map to_string |> Trust.Ids.of_list)
    | _ -> None)

let trust_attribution ~filename ~options ~is_user_span ~input sites =
  let candidates = Trust.all () in
  let project, library = List.partition (fun (t : Trust.t) -> is_user_span t.span) candidates in
  let index = replay_sites sites in
  let cache = Hashtbl.create 16 in
  let remaining = ref 24 in
  let probe checked key =
    let ids = List.map (fun (t : Trust.t) -> t.id) checked |> List.sort String.compare in
    let verdicts = match Hashtbl.find_opt cache ids with
      | Some answer -> answer
      | None when !remaining = 0 -> None
      | None ->
        decr remaining;
        let answer = try run_trust_probe ~filename ~options ~input:(Lazy.force input) ids with
          Unix.Unix_error _ | Sys_error _ | Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ -> None in
        Hashtbl.replace cache ids answer;
        answer
    in
    Option.map (Trust.Ids.mem key) verdicts
  in
  fun ((_, o) as site) ->
    if o.O.verdict <> O.Proved then None else
    let key = replay_site site in
    if Hashtbl.find_all index key <> [O.Proved] then None
    else if candidates = [] then Some [] else
    match probe [] key with
    | Some true -> Some []
    | None -> None
    | Some false ->
      (* Remove whole groups when the proof survives, and split only a group
         that cannot be removed as a unit. A verified subset is always kept.
         Try library boundaries as one group before splitting local policy. *)
      let rec remove group available =
        match group with
        | [] -> Some available
        | _ ->
          let smaller = List.filter (fun t -> not (List.mem t group)) available in
          match probe smaller key with
          | Some true -> Some smaller
          | None -> None
          | Some false ->
            match group with
            | [_] -> Some available
            | _ ->
              let half = List.length group / 2 in
              let left = List.filteri (fun i _ -> i < half) group in
              let right = List.filteri (fun i _ -> i >= half) group in
              Option.bind (remove left available) (remove right)
      in
      (* A complete replay also guards against source or site changes since
         the original check. Never treat an unconfirmed starting set as evidence. *)
      match probe candidates key with
      | Some true -> Option.bind (remove library candidates) (remove project)
      | _ -> None

let contains needle haystack =
  try ignore (Str.search_forward (Str.regexp_string needle) haystack 0); true
  with Not_found -> false

let failure (o : O.t) replay queries =
  let exhausted (q : March_refine.Refine.proof_query) =
    Option.fold ~none:false ~some:(fun reason ->
      contains "resource limit" reason || contains "rlimit" reason || contains "timeout" reason)
      q.unknown_reason
  in
  match o.verdict with
  | O.Proved | O.Trusted -> None
  | O.Violated -> Some "refuted"
  | O.Skipped _ when replay <> None -> Some "refuted"
  | O.Skipped _ when List.exists exhausted queries -> Some "solver-budget-exhausted"
  | O.Skipped (O.Unreflectable_subject _ | O.Unreflectable_predicate _ | O.Float_sort_gate | O.Sort_conflict | O.Opaque_application _) ->
    Some "unsupported-encoding"
  | O.Skipped O.Reflect_budget -> Some "reflection-budget-exhausted"
  | O.Skipped O.Solver_undecided when List.exists (fun (q : March_refine.Refine.proof_query) -> q.status = "unknown") queries ->
    Some "solver-unknown"
  | O.Skipped r -> Some (O.reason_name r)

let recheck_command ~filename ~options selector =
  let filename = if String.starts_with ~prefix:"-" filename then "./" ^ filename else filename in
  let argv = [realpath Sys.executable_name; "--recheck-proof"; selector] @ options @ [filename] in
  let environment = ["MARCH_STDLIB"; "MARCH_LIB_PATH"; "MARCH_Z3"; "MARCH_DEP_GRANTS"] in
  let assignments = List.filter_map (fun name ->
    Option.map (fun value -> name ^ "=" ^ Filename.quote value) (Sys.getenv_opt name)) environment in
  "cd " ^ Filename.quote (Sys.getcwd ()) ^ " && " ^
  String.concat " " (assignments @ List.map Filename.quote argv)

let json_string s = `String s
let nullable f = function Some v -> f v | None -> `Null

let span_json (span : A.span) =
  `Assoc ["file", json_string span.file; "line", `Int span.start_line; "column", `Int span.start_col;
          "end_line", `Int span.end_line; "end_column", `Int span.end_col]

let query_json (q : March_refine.Refine.proof_query) =
  `Assoc [ "stage", json_string q.stage; "status", json_string q.status; "budget", `Int q.limit;
           "resources", nullable (fun n -> `Int n) q.resources; "cache", json_string q.cache;
           "unknown_reason", nullable json_string q.unknown_reason ]

let print ~filename ~is_user_span ~input ~options ~json ~selector =
  let all_sites = selected_sites ~is_user_span in
  let sites = match selector with None -> all_sites | Some id -> List.filter (fun (k, _) -> k = id) all_sites in
  if selector <> None && sites = [] then begin
    Printf.eprintf "march: proof obligation %s was not found in the full check of %s\n"
      (Option.get selector) filename;
    exit 1
  end;
  let solver_version = lazy (match Solver.health () with
    | Solver.Healthy { version; _ } | Solver.Mismatch { version; _ } -> Some version
    | Solver.Missing _ | Solver.Broken _ -> None) in
  let dependencies = trust_attribution ~filename ~options ~is_user_span ~input all_sites in
  List.iter (fun ((id, (o : O.t)) as site) ->
    let subject, facts, queries, replay = match O.proof_detail o with
      | Some d -> Option.bind d.subject (fun (span : A.span) ->
                    if span.start_line > 0 then Some span else None),
                  Some d.facts, d.queries, d.replay
      | None -> None, None, [], None in
    let failure = failure o replay queries in
    let reason = match o.verdict with O.Skipped r -> Some r | _ -> None in
    let command = recheck_command ~filename ~options id in
    let span = o.span in
    let trusted = if json || selector <> None then dependencies site else None in
    if json then begin
      let strings xs = `List (List.map json_string xs) in
      let row = `Assoc [
        "selector", json_string id; "kind", json_string (kind_name o.kind); "name", json_string o.callee;
        "span", span_json span; "subject_span", nullable span_json subject;
        "scope", json_string "full-check"; "entry", json_string filename;
        "verdict", json_string (O.verdict_name o.verdict); "condition", json_string o.predicate;
        "failure", nullable json_string failure; "reason", nullable (fun r -> json_string (O.reason_name r)) reason;
        "source_facts", nullable strings facts; "interpreter_replay", nullable json_string replay;
        "solver_version", nullable json_string (Lazy.force solver_version);
        "solver_budget", `Int !Solver.default_rlimit; "reflection_solver_budget", `Int !Solver.stage2_rlimit;
        "queries", `List (List.map query_json queries);
        "reflected_definitions", strings (O.uses_of o);
        "trusted_dependencies", nullable (fun entries -> `List (List.map (fun (t : Trust.t) ->
          `Assoc ["name", json_string t.name; "kind", json_string (Trust.kind_name t.kind);
                  "span", span_json t.span]) entries)) trusted;
        "recheck", json_string command ] in
      print_endline (Yojson.Safe.to_string row)
    end else if failure <> None || selector <> None then begin
      Printf.eprintf "Proof obligation %s\n  %s:%d:%d  %s (%s)\n"
        id span.file span.start_line span.start_col o.callee (kind_name o.kind);
      Option.iter (fun (site : A.span) ->
        Printf.eprintf "  Return path: %s:%d:%d\n" site.file site.start_line site.start_col) subject;
      Printf.eprintf "  Expected: %s\n" o.predicate;
      Printf.eprintf "  Verdict: %s%s\n" (O.verdict_name o.verdict)
        (Option.fold ~none:"" ~some:(fun r -> " — " ^ r) failure);
      Option.iter (fun r -> Printf.eprintf "  Detail: %s\n" (O.reason_detail r)) reason;
      (match facts with
       | None -> Printf.eprintf "  Source facts: unavailable\n"
       | Some [] -> Printf.eprintf "  Source facts: no recorded refinements or path conditions\n"
       | Some facts -> Printf.eprintf "  Source facts:\n";
         List.iter (Printf.eprintf "    %s\n") facts);
      (match replay, failure with
       | Some at, _ -> Printf.eprintf "  Interpreter replay: %s\n" at
       | None, Some _ -> Printf.eprintf "  Interpreter replay: no confirmed counterexample\n"
       | None, None -> ());
      List.iter (fun (q : March_refine.Refine.proof_query) ->
        Printf.eprintf "  Z3 %s: %s, budget %d (%s)%s\n" q.stage q.status q.limit q.cache
          (Option.fold ~none:"" ~some:(fun reason -> " " ^ reason) q.unknown_reason)) queries;
      (match trusted with
       | Some [] -> Printf.eprintf "  Trusted dependencies: none\n"
       | Some entries ->
         Printf.eprintf "  Trusted dependencies in the rechecked proof:\n";
         List.iter (fun (t : Trust.t) ->
           Printf.eprintf "    %s (%s) at %s:%d:%d\n" t.name (Trust.kind_name t.kind)
             t.span.file t.span.start_line t.span.start_col) entries
       | None when o.verdict = O.Proved -> Printf.eprintf "  Trusted dependencies: unavailable\n"
       | None -> ());
      Printf.eprintf "  Scope: full check of %s\n  Recheck: %s\n%!" filename command
    end) sites

(** `forge deps` and `forge add` through the March program
    (forge/march/cmd_deps.march, cmd_add.march, gate.march).

    The program installs the packages and compares what the new ones ask for
    with forge.caps.lock. What is left for here needs the compiler's facts
    ([Cmd_audit_paths]): showing which calls reach a new capability, and
    recording the calls once a change is accepted. Both have to happen while
    the new code is in place, so putting the old files back is done here too,
    after them.

    Without the program, [Cmd_audit.deps_with_gate] and [Cmd_add.run] do all of
    it. *)

(* What the program says is to be done ([finish_gated] in forge.march):
   `kept`, `accepted`, `refused` (a package asks for more), `undo` (what one asks
   for is not known), `old` (this toolchain cannot say; ask here), `unresolved`
   (the install failed) or `stopped` (nothing was changed); and the packages it
   looked at. *)
type said = { word : string; names : string list; result : (unit, string) result }

let run_program args : said option =
  let verdict = Filename.temp_file "forge_verdict" ".txt" and printed = Filename.temp_file "forge_warned" ".txt" in
  let read file = try In_channel.with_open_bin file In_channel.input_all with Sys_error _ -> "" in
  Fun.protect
    ~finally:(fun () -> List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ verdict; printed ])
    (fun () ->
       match March_program.run_result (args @ [ "--verdict-file"; verdict; "--printed-file"; printed ]) with
       | None -> None
       | Some result ->
         Project.mark_warned (String.split_on_char '\n' (read printed));
         (match String.split_on_char '\n' (read verdict) with
          | word :: names -> Some { word; names; result }
          | [] -> Some { word = ""; names = []; result }))

(* A file as it is now, and how to put it back. *)
let saved path =
  let old = if Sys.file_exists path then Some (Project.read_file path) else None in
  fun () ->
    match old with
    | Some text -> Out_channel.with_open_bin path (fun oc -> output_string oc text)
    | None -> (try Sys.remove path with Sys_error _ -> ())

(* Do what the program said. *)
let settle ~for_deps ~accept ~undo { word; names; result } : (unit, string) result =
  let on_refused = Cmd_audit_paths.explain_refusal and on_accepted only = Cmd_audit_paths.record ~only () in
  match word with
  | "accepted" -> on_accepted names; result
  | "refused" -> on_refused names; undo (); result
  | "undo" -> undo (); result
  | "old" ->
    (match
       Result.bind (Project.load ()) (Cmd_audit.gate_dependency_change ~for_deps ~on_refused ~on_accepted ~accept ~touched:names)
     with
     | Ok () -> Ok ()
     | Error e -> undo (); Error e)
  | _ -> result

let deps ~accept () : (unit, string) result =
  let here () =
    Cmd_audit.deps_with_gate ~on_refused:Cmd_audit_paths.explain_refusal ~on_accepted:(fun only -> Cmd_audit_paths.record ~only ())
      ~accept ~resolve:Cmd_deps.run in
  if March_program.locate () = None then here ()
  else
    match Project.load () with
    | Error e -> Error e
    | Ok proj ->
      let undo = saved (Filename.concat proj.Project.root "forge.lock") in
      match run_program [ "deps"; (if accept then "--accept-caps" else "--gate") ] with
      | None -> here ()
      | Some said -> settle ~for_deps:true ~accept ~undo said

let add ~accept_caps ~name ~git ~tag ~branch ~rev ~path ~dev ~dev_only ~test_dep ~force () : (unit, string) result =
  let here () = Cmd_add.run ~accept_caps ~name ~git ~tag ~branch ~rev ~path ~dev ~dev_only ~test_dep ~force () in
  (* Offline it refuses all but a path, and two sections are refused always. *)
  let refused =
    (Net_gate.is_offline () && not (git = None && path <> None)) || List.length (List.filter Fun.id [ dev; dev_only; test_dep ]) > 1 in
  if refused || March_program.locate () = None then here ()
  else
    match Project.load () with
    | Error e -> Error e
    | Ok proj ->
      let at file = saved (Filename.concat proj.Project.root file) in
      let toml = at "forge.toml" and lock = at "forge.lock" in
      let value flag = function Some v -> [ flag; v ] | None -> [] and set flag on = if on then [ flag ] else [] in
      let args =
        List.concat
          [ [ "add" ]; value "--git" git; value "--tag" tag; value "--branch" branch; value "--rev" rev; value "--path" path; set "--dev" dev;
            set "--dev-only" dev_only; set "--test" test_dep; set "--force" force; set "--accept-caps" accept_caps; [ "--name"; name ] ] in
      match run_program args with
      | None -> here ()
      | Some said ->
        let r = settle ~for_deps:false ~accept:accept_caps ~undo:(fun () -> toml (); lock ()) said in
        if r = Ok () && said.word <> "unresolved" then print_endline "done.";
        r

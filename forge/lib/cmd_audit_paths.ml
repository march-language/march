(** `forge audit --paths`: which calls into dependencies reach a capability
    they did not reach when forge.caps.lock was recorded.

    The rules, the report and the [calls] section of forge.caps.lock are in
    forge/march/paths.march, and forge/march/dep_change.march runs them. What is
    left here serves the OCaml versions of `forge deps`, `forge add` and `forge
    audit --record`: a toolchain that cannot answer the March program. *)

(* Dependency grants are left out of the compile: an upgrade that exceeds its
   grant is exactly what the report is for. *)
let with_facts k = Cmd_facts.with_facts_file ~grants:false k

let only_args only = List.concat_map (fun p -> [ "--only"; p ]) only

(** `forge audit --paths`.  Returns the exit code. *)
let report () : (int, string) result =
  Cmd_facts.run_program [ "audit-paths"; "--project" ]

(* The line that says what went wrong: a failed compile starts with its exit
   status, and the first error is under it. *)
let reason s =
  match List.filter (fun l -> String.trim l <> "") (String.split_on_char '\n' s) with
  | first :: next :: _ when String.starts_with ~prefix:"march facts exited" first -> String.trim next
  | l :: _ -> String.trim l
  | [] -> "unknown reason"

(** After forge.caps.lock was written: add the calls to it.  Declared mode
    records a project that does not compile, so a failure here is a note and
    not an error. *)
let record ?(only = []) () : unit =
  let has_deps =
    match Project.load () with
    | Ok p -> p.Project.deps <> [] && March_program.locate () <> None
    | Error _ -> false
  in
  if has_deps then
    match with_facts (fun file -> Cmd_facts.run_program ([ "audit-paths"; "--record" ] @ only_args only @ [ file ])) with
    | Ok 0 -> ()
    | Ok n -> Printf.eprintf "note: calls into dependencies were not recorded (exit status %d)\n%!" n
    | Error e ->
      Printf.eprintf "note: calls into dependencies were not recorded, so `forge audit --paths` cannot tell which are new: %s\n%!"
        (reason e)

(** `forge add` or `forge deps` refused [touched]: say which calls reach the
    new capability.  Silent when there is nothing to show or no way to tell:
    the refusal itself has been printed. *)
let explain_refusal (touched : string list) : unit =
  if March_program.locate () <> None then
    match with_facts (fun file -> Cmd_facts.run_program ([ "audit-paths"; "--gate" ] @ only_args touched @ [ file ])) with
    | Ok _ | Error _ -> ()

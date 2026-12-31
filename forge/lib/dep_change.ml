(** `forge deps` and `forge add` through the March program
    (forge/march/dep_change.march), which installs the packages, compares what
    they ask for with forge.caps.lock, and puts the old files back when that is
    refused.

    The OCaml code does it without the program, and when the project's toolchain
    cannot say what a package declares: the program ends with 3 then, before it
    changes anything. *)

let through_program args here : (unit, string) result =
  match March_program.run args with
  | None | Some 3 -> here ()
  | Some 0 -> Ok ()
  | Some status -> exit status

let deps ~accept () : (unit, string) result =
  through_program [ "deps"; (if accept then "--accept-caps" else "--gate") ] (fun () ->
      Cmd_audit.deps_with_gate ~on_refused:Cmd_audit_paths.explain_refusal ~on_accepted:(fun only -> Cmd_audit_paths.record ~only ())
        ~accept ~resolve:Cmd_deps.run)

let add ~accept_caps ~name ~git ~tag ~branch ~rev ~path ~dev ~dev_only ~test_dep ~force () : (unit, string) result =
  (* NAME@REQUIREMENT: a release from the registry. *)
  let name, want =
    match String.index_opt name '@' with
    | Some i when i > 0 -> (String.sub name 0 i, Some (String.trim (String.sub name (i + 1) (String.length name - i - 1))))
    | _ -> (name, None) in
  if want <> None && (git <> None || path <> None) then
    Error (Printf.sprintf "%s@... names a release in the registry; for --git use --tag, --branch or --rev" name)
  else
  let here () = Cmd_add.run ~accept_caps ?want ~name ~git ~tag ~branch ~rev ~path ~dev ~dev_only ~test_dep ~force () in
  (* Offline it refuses all but a path, and two sections are refused always. *)
  let refused =
    (Net_gate.is_offline () && not (git = None && path <> None)) || List.length (List.filter Fun.id [ dev; dev_only; test_dep ]) > 1 in
  if refused then here ()
  else
    let value flag = function Some v -> [ flag; v ] | None -> [] and set flag on = if on then [ flag ] else [] in
    through_program
      (List.concat
         [ [ "add" ]; value "--want" want; value "--git" git; value "--tag" tag; value "--branch" branch; value "--rev" rev; value "--path" path; set "--dev" dev;
           set "--dev-only" dev_only; set "--test" test_dep; set "--force" force; set "--accept-caps" accept_caps; [ "--name"; name ] ])
      here

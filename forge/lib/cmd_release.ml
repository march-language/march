(** forge release [--bump patch|minor|major]

    A guarded release pipeline: require a clean working tree, then build (release)
    and test, then bump the version and commit + tag it. Each step gates the
    next; any failure aborts before the tag is created. (Pushing to a registry
    is future work — see forge_version_manager.md.) *)

let run_here ?(bump = "patch") () =
  let ( let* ) = Result.bind in
  match Project.load () with
  | Error e -> Error e
  | Ok proj ->
    let root = proj.Project.root in
    if not (Cmd_version.git_tree_clean root) then
      Error "working tree is dirty; commit or stash changes before `forge release`"
    else begin
      Printf.printf "release: building (release) ...\n%!";
      let* _ = Cmd_build.build ~release:true () in
      Printf.printf "release: running tests ...\n%!";
      let* () = Cmd_test.run () in
      Printf.printf "release: bumping version (%s) + tagging ...\n%!" bump;
      Cmd_version.run ~spec:bump ~tag:true ()
    end

(* The March program does it when there is one (forge/march/cmd_release.march),
   unless the compiler is too old for the check that a build of a topology app
   starts with. *)
let run ?(bump = "patch") () =
  let here =
    match Project.load () with
    | Ok { Project.root; _ } -> Topology.exists ~root && not (Topology.program_checks ~root)
    | Error _ -> false in
  match
    if here then None
    else March_program.run_checked (March_program.Unchecked { quiet = false }) [ "release-tag"; "--bump"; bump ]
  with
  | Some 0 -> Ok ()
  | Some status -> exit status
  | None -> run_here ~bump ()

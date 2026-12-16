(** `forge notebook FILE` renders the example notebook, every cell evaluated.

    The batch renderer (forge/tasks/notebook.march) is a March program that
    forge runs with `march`; it writes one generated program holding every
    cell and runs that too. It had rotted in four places at once, each enough
    to stop `forge notebook examples/intro_notebook.mnb`:
    - the command was a Cmdliner group, so a file argument was read as an
      unknown subcommand;
    - the shim named the stdlib in MARCH_LIB_PATH, which loads it twice;
    - the renderer no longer typechecked (`FileError` joined to a String);
    - the generated module declared no `needs`, so the first `println` in a
      cell was a `cap_needs` error; and the example called `List.fold_left`
      with its old argument order.

    Hermetic: the just-built forge and march, and the staged stdlib (see
    forge/test/dune). *)

let resolve env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf
      "test_notebook_render: %s is not set. The dune rule must pass it (see \
       forge/test/dune); refusing to fall back to an ambient toolchain.\n"
      env_var;
    exit 2
  | Some rel ->
    let abs = if Filename.is_relative rel then Filename.concat (Sys.getcwd ()) rel else rel in
    if not (Sys.file_exists abs) then begin
      Printf.eprintf "test_notebook_render: %s does not exist\n" abs;
      exit 2
    end;
    abs

let forge_abs = lazy (resolve "FORGE_TEST_BIN")
let example_abs = lazy (resolve "MARCH_TEST_NOTEBOOK")

let setup_hermetic_toolchain () =
  let march_abs = resolve "MARCH_TEST_BIN" in
  let stdlib_dir_abs = resolve "MARCH_TEST_STDLIB_DIR" in
  ignore (Lazy.force forge_abs);
  ignore (Lazy.force example_abs);
  let bindir = Filename.temp_dir "march_hermetic_bin_" "" in
  Unix.symlink march_abs (Filename.concat bindir "march");
  let old_path = Option.value (Sys.getenv_opt "PATH") ~default:"" in
  Unix.putenv "PATH" (bindir ^ ":" ^ old_path);
  Unix.putenv "MARCH_HOME" (Filename.temp_dir "march_hermetic_home_" "");
  Unix.putenv "HOME" (Filename.temp_dir "march_hermetic_userhome_" "");
  Unix.putenv "MARCH_STDLIB" stdlib_dir_abs

let read_file path = In_channel.with_open_bin path In_channel.input_all

let contains s sub =
  let n = String.length s and k = String.length sub in
  let rec go i = i + k <= n && (String.sub s i k = sub || go (i + 1)) in
  go 0

let count s sub =
  let n = String.length s and k = String.length sub in
  let rec go i acc =
    if i + k > n then acc
    else if String.sub s i k = sub then go (i + k) (acc + 1)
    else go (i + 1) acc
  in
  go 0 0

(* Run `forge notebook <args>` in [dir]; returns (exit code, combined output). *)
let forge_notebook dir args =
  let log = Filename.concat dir "forge.log" in
  let cmd =
    Printf.sprintf "cd %s && %s notebook %s > %s 2>&1"
      (Filename.quote dir) (Filename.quote (Lazy.force forge_abs))
      (String.concat " " (List.map Filename.quote args)) (Filename.quote log)
  in
  let rc = Sys.command cmd in
  (rc, read_file log)

let test_example_renders () =
  let dir = Filename.temp_dir "forge_notebook_render_" "" in
  let nb = Filename.concat dir "intro_notebook.mnb" in
  Out_channel.with_open_bin nb (fun oc -> output_string oc (read_file (Lazy.force example_abs)));
  let out = Filename.concat dir "out.html" in
  (* The file first, as the docs write it: `forge notebook FILE -o OUT`. *)
  let rc, log = forge_notebook dir [ nb; "-o"; out ] in
  Alcotest.(check int) ("forge notebook exits 0:\n" ^ log) 0 rc;
  Alcotest.(check bool) ("the HTML was written:\n" ^ log) true (Sys.file_exists out);
  let html = read_file out in
  Alcotest.(check int) "no cell failed" 0 (count html "class=\"cell-err\"");
  Alcotest.(check int) "nine code cells" 9 (count html "class=\"code-src\"");
  (* Eight cells print; the one that only defines functions has no output. *)
  Alcotest.(check int) "eight cells have output" 8 (count html "class=\"cell-out\"");
  List.iter
    (fun (what, text) ->
      Alcotest.(check bool) what true (contains html ("<div class=\"cell-out\">" ^ text ^ "</div>")))
    [ ("a cell prints", "Hello, March notebooks!");
      ("a binding carries to a later cell (nums)", "15");
      ("a function defined in one cell is called in a later one", "55");
      ("several lines of output stay in their cell", "negative\nzero\npositive");
      ("list output", "[2, 4, 6, 8, 10]") ]

let test_failing_cell_is_reported () =
  let dir = Filename.temp_dir "forge_notebook_render_" "" in
  let nb = Filename.concat dir "bad.mnb" in
  Out_channel.with_open_bin nb (fun oc ->
      output_string oc "# Bad\n\n```march\nprintln(1 + \"one\")\n```\n");
  let out = Filename.concat dir "bad.html" in
  let _rc, log = forge_notebook dir [ nb; "-o"; out ] in
  Alcotest.(check bool) ("the HTML was written:\n" ^ log) true (Sys.file_exists out);
  (* The check above (`no cell failed`) means something only if a cell that
     does not typecheck is rendered as an error. *)
  Alcotest.(check int) "the cell is an error" 1 (count (read_file out) "class=\"cell-err\"")

let () =
  setup_hermetic_toolchain ();
  Alcotest.run "notebook_render"
    [ ("forge notebook FILE",
       [ Alcotest.test_case "examples/intro_notebook.mnb renders, every cell evaluated" `Slow
           test_example_renders;
         Alcotest.test_case "a cell that does not typecheck is an error cell" `Slow
           test_failing_cell_is_reported ]) ]

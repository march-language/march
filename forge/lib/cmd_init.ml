(** forge init — create a forge.toml in the current directory

    Moved to March: forge/march/cmd_init.march is what a forge with the
    forge-march program beside it runs (forge/lib/march_program.ml).  This is
    the fallback, held equal to it by forge/test/test_forge_march.ml.  A
    change here is a change there. *)

let run () =
  let path = Filename.concat (Sys.getcwd ()) "forge.toml" in
  if Sys.file_exists path then begin
    Printf.printf "forge.toml already exists\n%!";
    Ok ()
  end else begin
    let name = Filename.basename (Sys.getcwd ()) in
    let content = Printf.sprintf
      "[package]\nname = \"%s\"\nversion = \"0.1.0\"\ntype = \"app\"\ndescription = \"\"\nauthor = \"\"\n\n[deps]\n"
      name
    in
    let oc = open_out path in
    output_string oc content;
    close_out oc;
    Printf.printf "created forge.toml\n%!";
    Ok ()
  end

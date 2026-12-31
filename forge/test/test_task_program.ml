(** [Task_program]: archive tasks run as compiled programs.

    Every case runs the real forge on a project that declares its own task,
    under a private MARCH_HOME.  `march` on PATH is a wrapper around the
    just-built compiler that logs each call, and can be told to fail a
    compile, so "was it compiled, and how often" is read from a log.

    Hermetic: see forge/test/dune. *)

let from_env env_var =
  match Sys.getenv_opt env_var with
  | None | Some "" ->
    Printf.eprintf
      "test_task_program: %s is not set. The dune rule must pass it (see \
       forge/test/dune); refusing to fall back to an ambient toolchain.\n"
      env_var;
    exit 2
  | Some p -> if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p

let march = from_env "MARCH_TEST_BIN"
let forge = from_env "FORGE_TEST_BIN"

let write path s =
  Out_channel.with_open_bin path (fun oc -> output_string oc s)

let read path = try In_channel.with_open_bin path In_channel.input_all with Sys_error _ -> ""

let contains s sub =
  let n = String.length s and k = String.length sub in
  let rec go i = i + k <= n && (String.sub s i k = sub || go (i + 1)) in
  go 0

let wait_for ~timeout f =
  let deadline = Unix.gettimeofday () +. timeout in
  let rec go () = f () || (Unix.gettimeofday () < deadline && (Unix.sleepf 0.05; go ())) in
  go ()

let task_src = {|mod Greet do
  needs IO.Console, IO.Process
  fn main() do
    println(Words.greeting() ++ " " ++ Authority.must(Env.get("FORGE_TASK_ARGS", "")))
    Authority.must(Process.exit(3))
  end
end
|}

(* 300000 bytes on each of stdout and stderr: more than a pipe holds. *)
let loud_src = {|mod Greet do
  needs IO.Console, IO.Process
  fn main() do
    let script = "head -c 300000 /dev/zero | tr '\\0' e >&2; head -c 300000 /dev/zero | tr '\\0' o"
    match Authority.must(Process.run("sh", ["-c", script])) do
      Ok(r) ->
        println(int_to_string(string_byte_length(Process.stdout(r))))
        println(int_to_string(string_byte_length(Process.stderr(r))))
      Err(e) -> println(e)
    end
    Authority.must(Process.exit(3))
  end
end
|}

let words greeting =
  Printf.sprintf "mod Words do\n  fn greeting() : String do \"%s\" end\nend\n" greeting

type world = { dir : string; app : string; home : string; calls : string; fail : string }

let manifest ~compile =
  "[package]\nname = \"greeter\"\nversion = \"0.1.0\"\ntype = \"lib\"\n\n\
   [archive.task.hello]\ncommand = \"greeter.hello\"\nmodule = \"lib/greet.march\"\ndoc = \"Say hello\"\n"
  ^ (if compile then "compile = true\n" else "")

let world () =
  let dir = Filename.temp_dir "forge_task_program_" "" in
  let sub name = let d = Filename.concat dir name in Unix.mkdir d 0o755; d in
  let app = sub "app" and home = sub "home" and bin = sub "bin" in
  let calls = Filename.concat dir "calls" and fail = Filename.concat dir "fail" in
  Unix.mkdir (Filename.concat app "lib") 0o755;
  write (Filename.concat app "forge.toml") (manifest ~compile:true);
  write (Filename.concat app "lib/greet.march") task_src;
  write (Filename.concat app "lib/words.march") (words "hello");
  (* [fail] holds the status a compile ends with. *)
  write (Filename.concat bin "march")
    (Printf.sprintf
       "#!/bin/sh\ncase \" $* \" in *\" --compile \"*) echo compile >> %s; [ -f %s ] && exit $(cat %s);; esac\nexec %s \"$@\"\n"
       (Filename.quote calls) (Filename.quote fail) (Filename.quote fail) (Filename.quote march));
  Unix.chmod (Filename.concat bin "march") 0o755;
  { dir; app; home; calls; fail }

type result = { status : int; out : string; err : string }

let run ?(mode = "") w args =
  let out = Filename.concat w.dir "out" and err = Filename.concat w.dir "err" in
  let status =
    Sys.command
      (Printf.sprintf
         "cd %s && HOME=%s MARCH_HOME=%s PATH=%s:$PATH MARCH_STDLIB=%s MARCH_RUNTIME_DIR=%s \
          FORGE_MARCH_TRACE=1 FORGE_TASK_COMPILE=%s %s greeter.hello %s > %s 2> %s < /dev/null"
         (Filename.quote w.app) (Filename.quote w.home) (Filename.quote w.home)
         (Filename.quote (Filename.concat w.dir "bin"))
         (Filename.quote (from_env "MARCH_TEST_STDLIB_DIR"))
         (Filename.quote (from_env "MARCH_TEST_RUNTIME_DIR"))
         mode (Filename.quote forge) args (Filename.quote out) (Filename.quote err)) in
  { status; out = read out; err = read err }

let entries w =
  let root = Filename.concat w.home "cas/tasks-v1" in
  (try Array.to_list (Sys.readdir root) with Sys_error _ -> [])
  |> List.map (Filename.concat root)

let count name w =
  List.length (List.filter (fun d -> Sys.file_exists (Filename.concat d name)) (entries w))

let compiles w =
  List.length (List.filter (( = ) "compile") (String.split_on_char '\n' (read w.calls)))

(* The background compile runs under nice, so on a busy machine it can take many
   times what it takes alone.  This only bounds a compile that never ends. *)
let compile_timeout = 900.

let idle w = wait_for ~timeout:compile_timeout (fun () -> count "building" w = 0)

let check_run what ~compiled ~out r =
  Alcotest.(check string) (what ^ ": stdout") out r.out;
  Alcotest.(check int) (what ^ ": exit status") 3 r.status;
  Alcotest.(check bool) (what ^ (if compiled then ": ran the program" else ": interpreted")) true
    (contains r.err (if compiled then "cas/tasks-v1/" else "forge: interpreting "))

let test_second_run_is_compiled () =
  let w = world () in
  check_run "first" ~compiled:false ~out:"hello a\nb c\n" (run w "a 'b c'");
  Alcotest.(check bool) "the background compile ended" true (idle w);
  Alcotest.(check int) "one program" 1 (count "program" w);
  check_run "second" ~compiled:true ~out:"hello a\nb c\n" (run w "a 'b c'");
  check_run "other arguments" ~compiled:true ~out:"hello x\n" (run w "x");
  Alcotest.(check int) "compiled once" 1 (compiles w);
  (* Nothing but the program is left. *)
  Alcotest.(check (list string)) "the entry's files" [ "program" ]
    (Array.to_list (Sys.readdir (List.hd (entries w))))

let test_an_edit_is_seen () =
  let w = world () in
  check_run "before" ~compiled:true ~out:"hello x\n" (run ~mode:"wait" w "x");
  (* A module the task uses, not the task's own file. *)
  write (Filename.concat w.app "lib/words.march") (words "goodbye");
  check_run "after, not compiled yet" ~compiled:false ~out:"goodbye x\n" (run w "x");
  Alcotest.(check bool) "the background compile ended" true (idle w);
  check_run "after, compiled" ~compiled:true ~out:"goodbye x\n" (run w "x")

let test_a_task_that_does_not_compile () =
  let w = world () in
  write w.fail "1";
  check_run "first" ~compiled:false ~out:"hello x\n" (run ~mode:"wait" w "x");
  check_run "second" ~compiled:false ~out:"hello x\n" (run ~mode:"wait" w "x");
  Alcotest.(check int) "not compiled again" 1 (compiles w);
  (* A day later forge tries again. *)
  Sys.remove w.fail;
  let long_ago = Unix.gettimeofday () -. 100_000. in
  List.iter (fun d -> Unix.utimes (Filename.concat d "failed") long_ago long_ago) (entries w);
  check_run "a day later" ~compiled:true ~out:"hello x\n" (run ~mode:"wait" w "x");
  Alcotest.(check int) "no longer marked" 0 (count "failed" w)

let test_a_killed_compile_is_tried_again () =
  let w = world () in
  write w.fail "137";
  check_run "first" ~compiled:false ~out:"hello x\n" (run ~mode:"wait" w "x");
  Alcotest.(check int) "not marked as failed" 0 (count "failed" w);
  Sys.remove w.fail;
  check_run "second" ~compiled:true ~out:"hello x\n" (run ~mode:"wait" w "x")

let test_one_compile_at_a_time () =
  let w = world () in
  ignore (run ~mode:"off" w "x");
  Alcotest.(check (list string)) "off keeps nothing" [] (entries w);
  ignore (run ~mode:"wait" w "x");
  let dir = List.hd (entries w) in
  let building = Filename.concat dir "building" in
  Sys.remove (Filename.concat dir "program");
  Unix.mkdir building 0o755;
  check_run "while another forge compiles" ~compiled:false ~out:"hello x\n" (run w "x");
  Alcotest.(check int) "no second compile" 1 (compiles w);
  (* The other forge was killed long ago. *)
  let long_ago = Unix.gettimeofday () -. 10_000. in
  Unix.utimes building long_ago long_ago;
  ignore (run w "x");
  Alcotest.(check bool) "a stale claim is taken over" true
    (wait_for ~timeout:compile_timeout (fun () -> count "program" w = 1))

let test_a_task_must_ask () =
  let w = world () in
  write (Filename.concat w.app "forge.toml") (manifest ~compile:false);
  check_run "without compile = true" ~compiled:false ~out:"hello x\n" (run ~mode:"wait" w "x");
  Alcotest.(check int) "not compiled" 0 (compiles w);
  (* Such a task is the March program's to run, one that asks is not. *)
  Alcotest.(check bool) "forge-march ran it" true (contains (run w "x").err "forge-march");
  write (Filename.concat w.app "forge.toml") (manifest ~compile:true);
  Alcotest.(check bool) "forge ran it itself" false (contains (run ~mode:"wait" w "x").err "forge-march")

(* A compiled Process.run kept the first 64 KB of a child's stdout and 16 KB of
   its stderr, and said nothing about the rest. *)
let test_a_child_s_whole_output () =
  let w = world () in
  write (Filename.concat w.app "lib/greet.march") loud_src;
  check_run "300 KB on both" ~compiled:true ~out:"300000\n300000\n" (run ~mode:"wait" w "x")

let () =
  Alcotest.run "task_program"
    [ ("tasks",
       [ Alcotest.test_case "the second run is the compiled program" `Quick test_second_run_is_compiled;
         Alcotest.test_case "an edit to a module is seen" `Quick test_an_edit_is_seen;
         Alcotest.test_case "a task that does not compile" `Quick test_a_task_that_does_not_compile;
         Alcotest.test_case "a killed compile is tried again" `Quick test_a_killed_compile_is_tried_again;
         Alcotest.test_case "one compile at a time, and off" `Quick test_one_compile_at_a_time;
         Alcotest.test_case "a task must ask to be compiled" `Quick test_a_task_must_ask;
         Alcotest.test_case "a child's whole output" `Quick test_a_child_s_whole_output ]) ]

(* `march caps <files...>` — package-level capability computation.

   Package-level rather than per-file because per-file does not work: most
   files in a real package reference sibling modules and fail standalone
   (measured on real packages: conduit 9/43, depot 14/32, forgepm 15/60), and
   a union over whatever happened to typecheck UNDER-reports.  For a
   capability record that is the dangerous direction — it certifies a package
   as needing less than it does.  Measured concretely on depot: per-file found
   {IO.Console, IO.NetConnect, IO.Random}; whole-package additionally found
   IO.Foreign and IO.Spawn. *)

let compiler_exe =
  let exe_dir = Filename.dirname Sys.executable_name in
  Filename.concat exe_dir "../bin/main.exe"

let with_pkg files f =
  let dir = Filename.temp_file "cap_pkg" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let paths =
    List.map
      (fun (name, src) ->
        let p = Filename.concat dir name in
        let oc = open_out p in
        output_string oc src;
        close_out oc;
        p)
      files
  in
  let r = f dir paths in
  List.iter (fun p -> try Sys.remove p with Sys_error _ -> ()) paths;
  (try Unix.rmdir dir with Unix.Unix_error _ -> ());
  r

let run_caps dir paths =
  let out = Filename.temp_file "cap_pkg_out" ".txt" in
  let err = Filename.temp_file "cap_pkg_err" ".txt" in
  let rc =
    Sys.command
      (Printf.sprintf "MARCH_LIB_PATH=%s %s caps %s > %s 2> %s"
         (Filename.quote dir) (Filename.quote compiler_exe)
         (String.concat " " (List.map Filename.quote paths))
         (Filename.quote out) (Filename.quote err))
  in
  let read p =
    let ic = open_in p in
    let s = really_input_string ic (in_channel_length ic) in
    close_in ic;
    Sys.remove p;
    s
  in
  (rc, read out, read err)

let contains hay needle =
  let n = String.length needle and l = String.length hay in
  let rec go i = i + n <= l && (String.sub hay i n = needle || go (i + 1)) in
  n = 0 || go 0

(* A helper module used by the entry file: the entry alone cannot be analyzed,
   which is exactly why per-file analysis under-reports. *)
(* The helper reaches a capability through a stdlib entry point
   (`File.read`): `march caps` reads each function's own capability closure,
   which charges a call of a gated builtin's entry point as it charges the
   builtin (ocap phase 4, Task 8).  Other stdlib wrappers, such as
   `Socket.connect`, are followed too since 2026-12-14: see
   [test_stdlib_wrapper_caps_counted] below.
   It used `tcp_connect` until ocap phase 2 Task 10 made the raw socket
   builtins stdlib-only, then `file_read` until phase 4 did the same for the
   raw capability operations. *)
let helper_src =
  {|
mod PkgHelper do
  needs IO.FileRead
  fn fetch(path : String) : Bool do
    match Authority.must(File.read(path)) do
      Ok(_)  -> true
      Err(_) -> false
    end
  end
end
|}

let entry_src =
  {|
mod PkgEntry do
  needs IO.Console
  needs IO.FileRead
  fn main() : () needs IO.Console, IO.FileRead do
    if PkgHelper.fetch("/nonexistent/cap_pkg") do
      println("y")
    else
      println("n")
    end
    ()
  end
end
|}

let test_package_union_includes_sibling_caps () =
  with_pkg
    [ ("pkg_helper.march", helper_src); ("pkg_entry.march", entry_src) ]
    (fun dir paths ->
      let rc, out, err = run_caps dir paths in
      if rc <> 0 then Alcotest.failf "march caps failed (rc=%d):\n%s" rc err;
      (* IO.FileRead lives in the HELPER, not the entry: a per-file union
         that could not analyze the helper would miss it entirely. *)
      Alcotest.(check bool) "sibling's IO.FileRead is in the package set" true
        (contains out "IO.FileRead");
      Alcotest.(check bool) "entry's IO.Console is in the package set" true
        (contains out "IO.Console"))

(* A call of an ordinary stdlib wrapper (not a gated entry point) still
   reaches its capability: `Socket.connect` is how a package opens a socket.
   `march caps` used to read only each function's own body builtins and
   reported nothing here, under-reporting the record `forge audit` reads.
   A package that calls only pure stdlib functions must still report none. *)
let socket_helper_src =
  {|
mod PkgSock do
  needs IO.NetConnect
  fn probe(host : String) : Bool do
    match Socket.connect(host, 80) do
      Ok(_)  -> true
      Err(_) -> false
    end
  end
end
|}

let pure_src =
  {|
mod PkgPure do
  fn inc_all(xs : List(Int)) : List(Int) do List.map(xs, fn x -> x + 1) end
  fn fields(s : String) : List(String) do String.split(s, ",") end
end
|}

let test_stdlib_wrapper_caps_counted () =
  with_pkg [ ("pkg_sock.march", socket_helper_src) ] (fun dir paths ->
      let rc, out, err = run_caps dir paths in
      if rc <> 0 then Alcotest.failf "march caps failed (rc=%d):\n%s" rc err;
      Alcotest.(check bool)
        (Printf.sprintf "Socket.connect charges IO.NetConnect (got %s)" (String.trim out))
        true (contains out "IO.NetConnect"));
  with_pkg [ ("pkg_pure.march", pure_src) ] (fun dir paths ->
      let rc, out, err = run_caps dir paths in
      if rc <> 0 then Alcotest.failf "march caps failed (rc=%d):\n%s" rc err;
      Alcotest.(check string) "a pure package reports no caps"
        {|{"caps":[]}|} (String.trim out))

let broken_src =
  {|
mod PkgBroken do
  fn main() : () do
    this_function_does_not_exist()
  end
end
|}

let test_unanalyzable_package_fails_loudly () =
  (* The property that matters: a package that does not typecheck must yield
     NO capability set at all.  Emitting a partial one would certify the
     package as needing less than it does. *)
  with_pkg
    [ ("pkg_broken.march", broken_src) ]
    (fun dir paths ->
      let rc, out, err = run_caps dir paths in
      Alcotest.(check bool) "exits nonzero" true (rc <> 0);
      Alcotest.(check string) "emits NO capability set" "" (String.trim out);
      Alcotest.(check bool) "says why" true (contains err "march caps:"))

(* The two forms that only read (lib/caps/declared_caps.ml).  Their output is
   a contract: forge/march/audit.march parses it, and it may come from a
   compiler of another version. *)
let test_declared_form () =
  with_pkg
    [ ("a.march", "mod A do\n  needs IO.FileRead(\"/etc\")\n  mod B do\n    needs IO.Network\n  end\nend\n");
      (* The word in a comment and in a string declares nothing. *)
      ("b.march", "mod C do\n  -- needs IO.Process\n  fn f() : String do \"needs IO.Random\" end\nend\n");
      ("c.march", "mod D do\n  needs IO.Clock\n  fn (\n") ]
    (fun dir _ ->
      let none = Filename.concat dir "absent" in
      let rc, out, _ = run_caps dir [ "--declared"; dir; none ] in
      Alcotest.(check int) "exits 0" 0 rc;
      Alcotest.(check string) "a file that does not parse declares nothing"
        (Printf.sprintf "declared-caps 1\ndir\t%s\nneeds\tIO.FileRead(/etc)\nneeds\tIO.Network\ndir\t%s\n" dir none)
        out;
      let rc, out, _ = run_caps dir [ "--declared" ] in
      Alcotest.(check (pair int string)) "no directory: the magic line alone" (0, "declared-caps 1\n") (rc, out))

let test_grant_diff_form () =
  with_pkg [] (fun dir _ ->
      let rc, out, _ =
        run_caps dir
          [ "--grant-diff"; "--old"; "IO.Network"; "--old"; "IO.Clock"; "--new"; "IO.NetConnect(\"a.test\")"; "--new"; "not a grant" ]
      in
      Alcotest.(check int) "exits 0" 0 rc;
      Alcotest.(check string) "compared as scopes; text that is not a grant is new"
        "grant-diff 1\ngained\tnot a grant\nlost\tIO.Network\nlost\tIO.Clock\n" out;
      let rc, out, err = run_caps dir [ "--grant-diff"; "IO.Network" ] in
      Alcotest.(check (pair int string)) "an entry with no --old or --new is refused" (2, "") (rc, out);
      Alcotest.(check bool) "says how to call it" true (contains err "usage: march caps --grant-diff"))

let tests =
  [
    Alcotest.test_case "--declared prints each directory's needs" `Quick test_declared_form;
    Alcotest.test_case "--grant-diff compares grants as scopes" `Quick test_grant_diff_form;
    Alcotest.test_case "package union includes sibling capabilities" `Slow
      test_package_union_includes_sibling_caps;
    Alcotest.test_case "unanalyzable package fails loudly" `Slow
      test_unanalyzable_package_fails_loudly;
    Alcotest.test_case "stdlib wrapper caps are counted" `Slow
      test_stdlib_wrapper_caps_counted;
  ]

(* ── bare-constructor ambiguity within a package ───────────────────────
   A package's own constructor must not be reported ambiguous against an
   unimported stdlib type that happens to share the name.  Measured on
   conduit, whose `RateLimiterBackend.Custom` collided with
   `Compress.Gzip.Level.Custom` and made the whole package unanalyzable.

   Both module shapes are covered because they carry the package namespace in
   different places: a dotted top-level `mod Pkg.Sub` puts it in
   current_module, a nested `mod Sub` in enclosing_package, and the multi-file
   check path wraps everything in a synthetic module that clobbers the
   latter. *)

let check_files dir paths =
  let err = Filename.temp_file "ambig" ".txt" in
  let rc =
    Sys.command
      (Printf.sprintf "MARCH_LIB_PATH=%s %s check %s > %s 2>&1"
         (Filename.quote dir) (Filename.quote compiler_exe)
         (String.concat " " (List.map Filename.quote paths))
         (Filename.quote err))
  in
  let ic = open_in err in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  Sys.remove err;
  (rc, s)

let parent_src =
  {|
mod AmbigPkg do
  type Backend = StorageBacked | Custom(Int)
end
|}

let child_src =
  {|
mod AmbigPkg.Sub do
  fn pick(b : Backend) : Int do
    match b do
      StorageBacked -> 1
      Custom(n)     -> n
    end
  end
end
|}

let nested_src =
  {|
mod AmbigNest do
  type Backend2 = Plain | Custom(Int)

  mod Inner do
    fn pick(b : Backend2) : Int do
      match b do
        Plain     -> 1
        Custom(n) -> n
      end
    end
  end
end
|}

let test_own_constructor_is_not_ambiguous_dotted () =
  with_pkg
    [ ("ambig_parent.march", parent_src); ("ambig_child.march", child_src) ]
    (fun dir paths ->
      let rc, out = check_files dir paths in
      if rc <> 0 then
        Alcotest.failf
          "a package's own constructor was reported ambiguous:\n%s" out)

let test_own_constructor_is_not_ambiguous_nested () =
  with_pkg
    [ ("ambig_nested.march", nested_src) ]
    (fun dir paths ->
      let rc, out = check_files dir paths in
      if rc <> 0 then
        Alcotest.failf
          "a nested module's own constructor was reported ambiguous:\n%s" out)

let a_src = {|
mod AmbigA do
  type TA = Custom(Int)
end
|}

let b_src = {|
mod AmbigB do
  type TB = Custom(Int)
end
|}

let c_src =
  {|
mod AmbigC do
  fn pick(n : Int) : Int do
    match Custom(n) do
      Custom(x) -> x
    end
  end
end
|}

let test_genuine_cross_package_ambiguity_still_errors () =
  (* The check must not be disabled wholesale: a constructor owned by two
     OTHER packages, with the current one owning neither, is still ambiguous. *)
  with_pkg
    [ ("ambig_a.march", a_src); ("ambig_b.march", b_src); ("ambig_c.march", c_src) ]
    (fun dir paths ->
      let rc, out = check_files dir paths in
      Alcotest.(check bool) "genuinely ambiguous constructor still errors" true
        (rc <> 0);
      Alcotest.(check bool) "and says it is ambiguous" true
        (contains out "ambiguous"))

let tests =
  tests
  @ [
      Alcotest.test_case "own constructor not ambiguous (dotted module)" `Slow
        test_own_constructor_is_not_ambiguous_dotted;
      Alcotest.test_case "own constructor not ambiguous (nested module)" `Slow
        test_own_constructor_is_not_ambiguous_nested;
      Alcotest.test_case "genuine cross-package ambiguity still errors" `Slow
        test_genuine_cross_package_ambiguity_still_errors;
    ]

(* ── `march check` runs the refinement passes ────────────────────────────
   `forge build` on a library and `forge check` use `march check`, which
   before 2026-12-20 ran none of the refinement passes `march --check` runs:
   a library with a provable division by zero in a `cap no_panic` module
   checked clean and failed only in a consumer's build (todo
   2026-12-16-march-check-runs-no-refinement-checks).  The accept twin guards
   the divisor, which the checker reads as proof.  Both also guard a
   `List.tail`, which `cap no_panic` admits only on that proof (the
   typechecker's by-name ban used to refuse it under `march check`). *)

let div_lib guard =
  Printf.sprintf
    {|
mod DivLib do
  cap no_panic
  fn per(total : Int, n : Int) : Int do
    %s
  end
  fn rest(xs : List(Int)) : List(Int) do
    if List.length(xs) > 0 do List.tail(xs) else xs end
  end
end
|}
    (if guard then "if n == 0 do 0 else total / n end" else "total / n")

let other_lib = {|
mod OtherLib do
  fn two() : Int do 2 end
end
|}

let have_z3 = lazy (Sys.command "command -v z3 > /dev/null 2>&1" = 0)

let test_march_check_runs_refinement () =
  if not (Lazy.force have_z3) then Alcotest.skip ();
  with_pkg
    [ ("other_lib.march", other_lib); ("div_lib.march", div_lib false) ]
    (fun dir paths ->
      let rc, out = check_files dir paths in
      Alcotest.(check bool) "an unguarded division fails `march check`" true (rc <> 0);
      Alcotest.(check bool) "with division_by_zero" true (contains out "[division_by_zero]"))

let test_march_check_refinement_accepts_guard () =
  if not (Lazy.force have_z3) then Alcotest.skip ();
  with_pkg
    [ ("other_lib.march", other_lib); ("div_lib.march", div_lib true) ]
    (fun dir paths ->
      let rc, out = check_files dir paths in
      if rc <> 0 then Alcotest.failf "a guarded division was rejected:\n%s" out)

let tests =
  tests
  @ [
      Alcotest.test_case "march check runs the refinement passes" `Slow
        test_march_check_runs_refinement;
      Alcotest.test_case "march check: a guarded division passes" `Slow
        test_march_check_refinement_accepts_guard;
    ]

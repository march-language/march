(* A call into a module loaded from MARCH_LIB_PATH, typed through that
   function's prebound scheme ([prebind_fn_scheme]).  The prebind read the
   annotation `Unit` as a nominal `TCon "Unit"` while [surface_ty] reads it
   as the unit type `()`, so a match whose arms were a recursive call (`()`)
   and the library call (`Unit`) failed: "expected `()` but got `Unit`".
   It only showed when the library module was NOT also passed on the command
   line (checking both files in one run hid it), which is how an app sees its
   dependencies: every app on Bastion failed to typecheck
   `island_socket.march` this way. *)

let check_with_lib ~lib_name ~lib_src ~app_src =
  let exe = Test_cap_ceiling.compiler_exe in
  if not (Sys.file_exists exe) then Alcotest.failf "compiler not found at %s" exe;
  let dir = Filename.temp_file "lib_path_unit" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let write name text =
    let path = Filename.concat dir name in
    let oc = open_out path in
    output_string oc text;
    close_out oc;
    path
  in
  let lib = write lib_name lib_src in
  let app = write "app_unit.march" app_src in
  let out = Filename.temp_file "lib_path_unit" ".out" in
  (* Only the app goes on the command line: the library module is found
     through MARCH_LIB_PATH, as a dependency is. *)
  let rc =
    Sys.command
      (Printf.sprintf "MARCH_LIB_PATH=%s %s check %s > %s 2>&1"
         (Filename.quote dir) (Filename.quote exe) (Filename.quote app)
         (Filename.quote out))
  in
  let ic = open_in out in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ lib; app; out ];
  (try Unix.rmdir dir with Unix.Unix_error _ -> ());
  (rc, s)

let lib_src = {|
mod Lib.Subs do
  needs IO.Mut

  pfn table() : Vault(Int) do
    Authority.must(Vault.open("lib_path_unit"))
  end

  fn forget(key : String) : Unit do
    if String.is_empty(key) do () else Vault.drop(table(), key) end
  end
end
|}

let test_unit_result_unifies_with_unit () =
  let rc, out =
    check_with_lib ~lib_name:"subs.march" ~lib_src
      ~app_src:{|
mod Lib.App do
  needs IO.Mut
  alias Lib.Subs as Subs

  pfn go(b : Bool, k : String) : Unit do
    match b do
    true -> go(false, k)
    false -> do
      let _ = 1
      Subs.forget(k)
    end
    end
  end
end
|}
  in
  if rc <> 0 then
    Alcotest.failf "a library fn declared `: Unit` did not unify with `()`:\n%s" out

(* The fix must not make `Unit` absorb a real mismatch: a library fn
   declared `: Unit` still cannot stand where an Int is expected. *)
let test_unit_result_still_checked () =
  let rc, out =
    check_with_lib ~lib_name:"subs.march" ~lib_src
      ~app_src:{|
mod Lib.App do
  needs IO.Mut
  alias Lib.Subs as Subs

  fn count(k : String) : Int do
    Subs.forget(k)
  end
end
|}
  in
  Alcotest.(check bool) "a Unit result used as Int is rejected" true (rc <> 0);
  Alcotest.(check bool) "with a type mismatch" true
    (Test_helpers.contains "type_mismatch" out || Test_helpers.contains "expected `Int`" out)

let tests =
  [ Alcotest.test_case "library fn `: Unit` result unifies with ()" `Quick
      test_unit_result_unifies_with_unit;
    Alcotest.test_case "library fn `: Unit` result still type-checked" `Quick
      test_unit_result_still_checked ]

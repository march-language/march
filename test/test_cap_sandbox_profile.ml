(* The two SBPL builders must not drift.

   `--cap-sandbox` (bin/main.ml, [cap_sandbox_define]) and `forge cap run`
   (forge/lib/cap_sandbox.ml, [profile_for]) construct the same deny-default
   Seatbelt profile INDEPENDENTLY — one as a -D define compiled into the
   binary, one as a file handed to sandbox-exec.  Both are short and commented
   as mirrors, and bin/main.ml's comment claimed "the two are kept in step by
   test/test_cap_sandbox_profile.ml" — a file that DID NOT EXIST until
   2026-08-08.  This makes the comment true.

   Tracked in specs/todos/2026-08-03-cap-sandbox-remaining.md, in the same
   spirit as [test_cap_attrib_agreement]: two tables/emitters that must agree,
   and the only mechanical check is a test that asks both the same question.

   The comparison is on NORMALIZED CLAUSE SETS, not raw text: forge writes
   one clause per line while the embedded define is a single unbroken string,
   and each side has legitimate extras —

   - forge adds [(allow file-read* (literal <binary>))], the explicit
     launch-target read (redundant with the baseline's [file-read*], stated
     so a future read-tightening cannot silently make the target unmappable);
     the embedded profile has no path to name, the binary IS the profile.
   - forge's baseline has [(allow process-exec)] unconditionally, because
     sandbox-exec must itself exec the target (denying it: exit 71).  The
     embedded profile is applied from inside the already-running process, so
     it grants process-exec only with IO.Process (since 2026-09-21).  The
     fixture does not hold IO.Process, so forge's clause is dropped here and
     its ABSENCE from the embedded side is pinned in the conditional test.
   - the embedded side may add scoped [(allow file-write* (subpath …))]
     grants from `@[scope]` declarations; the fixture declares none.

   The test drops exactly those two forge clauses and then requires SET
   EQUALITY — both directions, so a clause added to one builder and not the
   other fails whichever way the drift runs.  Conditional grants are pinned
   separately in both polarities (FileWrite held means "allow file-write" is
   present in BOTH; Network not held means "allow network" appears in
   NEITHER), since baseline equality alone would pass if both builders
   stopped consulting the capability set entirely.

   macOS-only: SBPL is the Seatbelt backend; on Linux the same capability set
   becomes bubblewrap flags with no embedded profile to extract.  The skip is
   LOUD (a named skip test) rather than a silent pass. *)

let compiler_exe =
  let exe_dir = Filename.dirname Sys.executable_name in
  Filename.concat exe_dir "../bin/main.exe"

let is_macos =
  try
    let ic = Unix.open_process_in "uname -s" in
    let s = input_line ic in
    ignore (Unix.close_process_in ic);
    s = "Darwin"
  with _ -> false

(* Top-level s-expression clauses of an SBPL string, whitespace-normalized.
   SBPL string literals cannot contain parens in either builder's output, so
   depth counting alone is sound here. *)
let clauses_of (s : string) : string list =
  let out = ref [] and buf = Buffer.create 64 and depth = ref 0 in
  String.iter
    (fun c ->
       match c with
       | '(' ->
         incr depth;
         Buffer.add_char buf c
       | ')' ->
         decr depth;
         Buffer.add_char buf c;
         if !depth = 0 then begin
           out := Buffer.contents buf :: !out;
           Buffer.clear buf
         end
       | '\n' | '\t' -> if !depth > 0 then Buffer.add_char buf ' '
       | c -> if !depth > 0 then Buffer.add_char buf c)
    s;
  !out
  |> List.map (fun c ->
      String.concat " "
        (List.filter (fun w -> w <> "") (String.split_on_char ' ' c)))
  |> List.sort_uniq compare

let fixture_src =
  {|
mod SbxDrift do
  needs IO.Console
  needs IO.FileWrite
  fn main() needs IO.Console, IO.FileWrite do
    match Authority.must(File.write("/tmp/sbx_drift_out", "d")) do
      Ok(_)  -> println("ok")
      Err(_) -> println("e")
    end
  end
end
|}

let embedded_profile () : string =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let src = Filename.temp_file "sbx_drift" ".march" in
  let oc = open_out src in
  output_string oc fixture_src;
  close_out oc;
  let bin = Filename.temp_file "sbx_drift" ".bin" in
  let log = Filename.temp_file "sbx_drift" ".log" in
  let rc =
    Sys.command
      (Printf.sprintf "%s --cap-sandbox --compile -o %s %s > %s 2>&1"
         (Filename.quote compiler_exe) (Filename.quote bin)
         (Filename.quote src) (Filename.quote log))
  in
  if rc <> 0 then begin
    let ic = open_in log in
    let out = really_input_string ic (in_channel_length ic) in
    close_in ic;
    Alcotest.failf "--cap-sandbox compile failed (%d):\n%s" rc out
  end;
  let ic =
    Unix.open_process_in
      (Printf.sprintf "strings %s | grep '(version 1)' | head -1"
         (Filename.quote bin))
  in
  let line = try input_line ic with End_of_file -> "" in
  ignore (Unix.close_process_in ic);
  List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ src; bin; log ];
  if line = "" then
    Alcotest.fail
      "no '(version 1)' profile string found in the --cap-sandbox binary — \
       either the embed broke or the extraction did; both are drift-test \
       failures, not skips";
  line

let is_forge_binary_read ~binary clause =
  (* The one clause forge adds that the embedded profile cannot: the explicit
     launch-target read.  Matched on the literal path we passed in, so a NEW
     forge-only clause never hides behind this filter. *)
  clause = Printf.sprintf "(allow file-read* (literal %S))" binary

let test_baselines_agree () =
  if not is_macos then Alcotest.skip ()
  else begin
    let binary = "/tmp/sbx_drift_probe_binary" in
    let forge_profile =
      March_forge.Cap_sandbox.profile_for
        ~caps:[ "IO.Console"; "IO.FileWrite" ] ~binary ()
    in
    let forge_clauses =
      List.filter
        (fun c -> not (is_forge_binary_read ~binary c)
                  && c <> "(allow process-exec)")
        (clauses_of forge_profile)
    in
    let embedded_clauses = clauses_of (embedded_profile ()) in
    (* Two empty lists agree too — a broken [clauses_of] must fail here, not
       certify.  8 = version + deny + 6 baseline clauses, the floor both
       builders emit (forge's 8th, process-exec, is filtered above). *)
    Alcotest.(check bool)
      (Printf.sprintf "clause parse is non-trivial (%d clauses)"
         (List.length embedded_clauses))
      true
      (List.length embedded_clauses >= 8);
    Alcotest.(check (list string))
      "the embedded --cap-sandbox profile and forge's profile_for emit the \
       same clause set for the same capability set"
      forge_clauses embedded_clauses
  end

let test_conditional_grants_agree () =
  if not is_macos then Alcotest.skip ()
  else begin
    let binary = "/tmp/sbx_drift_probe_binary" in
    let forge_clauses =
      clauses_of
        (March_forge.Cap_sandbox.profile_for
           ~caps:[ "IO.Console"; "IO.FileWrite" ] ~binary ())
    in
    let embedded_clauses = clauses_of (embedded_profile ()) in
    let has l c = List.mem c l in
    (* Held capability grants in BOTH; unheld in NEITHER.  Without this, both
       builders ignoring the capability set entirely would still pass the
       baseline-equality test above. *)
    Alcotest.(check bool) "file-write* granted by forge" true
      (has forge_clauses "(allow file-write*)");
    Alcotest.(check bool) "file-write* granted by the embedded profile" true
      (has embedded_clauses "(allow file-write*)");
    List.iter
      (fun op ->
         Alcotest.(check bool) (op ^ " NOT granted by forge") false
           (has forge_clauses ("(allow " ^ op ^ ")"));
         Alcotest.(check bool) (op ^ " NOT granted by the embedded profile")
           false
           (has embedded_clauses ("(allow " ^ op ^ ")")))
      [ "network*"; "network-outbound"; "network-bind"; "network-inbound" ];
    (* process-exec: forge keeps it for its own launch of the target; the
       embedded profile must NOT grant it without IO.Process. *)
    Alcotest.(check bool) "process-exec kept by forge (it execs the target)" true
      (has forge_clauses "(allow process-exec)");
    Alcotest.(check bool) "process-exec NOT granted by the embedded profile \
                           without IO.Process" false
      (has embedded_clauses "(allow process-exec)")
  end

(* ── The belongs filter must see every closure key shape ────────────────────

   The embedded profile derives from [own_caps_of_this_module], whose
   [belongs] filter collected DFn names ONLY
   (2026-08-06-cap-sandbox-belongs-filter-misses-non-dfn-keys.md).  A
   capability recorded under any other key shape — a module-level [let]'s
   bare name, a nested module's dotted name, an impl method's
   [Iface$Ty.method] mangling — was silently dropped, so the profile
   under-granted: a program whose only write lives in a module-level [let]
   embedded a profile with NO file-write clause, indistinguishable from a
   pure program's, and was then DENIED AT RUNTIME by its own sandbox.

   One fixture per key shape, each asserting the grant is present.  The
   negative direction (a capability-free program grants nothing) is the
   baseline test above — [profile_of] with no FileWrite yields no
   file-write clause, or [test_conditional_grants_agree] would fail. *)
let profile_of (src : string) : string list =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let f = Filename.temp_file "sbx_belongs" ".march" in
  let oc = open_out f in
  output_string oc src;
  close_out oc;
  let bin = Filename.temp_file "sbx_belongs" ".bin" in
  let log = Filename.temp_file "sbx_belongs" ".log" in
  let rc =
    Sys.command
      (Printf.sprintf "%s --cap-sandbox --compile -o %s %s > %s 2>&1"
         (Filename.quote compiler_exe) (Filename.quote bin)
         (Filename.quote f) (Filename.quote log))
  in
  if rc <> 0 then begin
    let ic = open_in log in
    let out = really_input_string ic (in_channel_length ic) in
    close_in ic;
    Alcotest.failf "--cap-sandbox compile failed (%d):\n%s" rc out
  end;
  let ic =
    Unix.open_process_in
      (Printf.sprintf "strings %s | grep '(version 1)' | head -1"
         (Filename.quote bin))
  in
  let line = try input_line ic with End_of_file -> "" in
  ignore (Unix.close_process_in ic);
  List.iter (fun x -> try Sys.remove x with Sys_error _ -> ()) [ f; bin; log ];
  clauses_of line

let assert_grants_file_write name src =
  if not is_macos then Alcotest.skip ()
  else
    Alcotest.(check bool)
      (name ^ ": profile grants file-write*")
      true
      (List.mem "(allow file-write*)" (profile_of src))

let test_module_level_let_widens_profile () =
  assert_grants_file_write "module-level let"
    {|
mod SbxLet do
  needs IO.Console
  needs IO.FileWrite
  let touched = File.write("/tmp/sbx_let_out", "d")
  fn main() needs IO.Console do
    println("hi")
  end
end
|}

let test_nested_module_widens_profile () =
  assert_grants_file_write "nested module fn"
    {|
mod SbxNest do
  needs IO.FileWrite
  needs IO.Console
  mod Inner do
    needs IO.FileWrite
    fn save() do
      match Authority.must(File.write("/tmp/sbx_nest_out", "d")) do
        Ok(_) -> ()
        Err(_) -> ()
      end
    end
  end
  fn main() needs IO.Console, IO.FileWrite do
    Inner.save()
    println("hi")
  end
end
|}

let test_impl_method_widens_profile () =
  assert_grants_file_write "impl method"
    {|
mod SbxImpl do
  needs IO.Console
  needs IO.FileWrite
  type Thing = Thing(Int)
  interface Save(a) do
    fn persist : a -> Unit
  end
  impl Save(Thing) do
    fn persist(_t) do
      match Authority.must(File.write("/tmp/sbx_impl_out", "d")) do
        Ok(_) -> ()
        Err(_) -> ()
      end
    end
  end
  fn main() needs IO.Console, IO.FileWrite do
    persist(Thing(1))
    println("hi")
  end
end
|}

(* ── Network is split by direction in BOTH builders ────────────────────────
   IO.NetConnect -> network-outbound only; IO.NetListen -> network-bind +
   network-inbound only (specs/progress/2026-09-28-cap-sandbox-macos-
   netlisten-split.md).  Each fixture's embedded clause set must equal
   forge's for the same capabilities, and the direction pins are checked on
   both sides so the two cannot agree on the wrong split. *)
let net_connect_src =
  {|
mod SbxNetConnect do
  needs IO.Console
  needs IO.NetConnect
  fn main() needs IO.Console, IO.NetConnect do
    match Socket.connect("127.0.0.1", 1) do
      Ok(_) -> println("ok")
      Err(_) -> println("e")
    end
  end
end
|}

let net_listen_src =
  {|
mod SbxNetListen do
  needs IO.Console
  needs IO.NetListen
  fn main() needs IO.Console, IO.NetListen do
    match Socket.listen(0) do
      Ok(_) -> println("ok")
      Err(_) -> println("e")
    end
  end
end
|}

let check_net_split ~name ~caps ~src ~outbound ~listen =
  if not is_macos then Alcotest.skip ()
  else begin
    let binary = "/tmp/sbx_drift_probe_binary" in
    let forge_clauses =
      List.filter
        (fun c -> not (is_forge_binary_read ~binary c)
                  && c <> "(allow process-exec)")
        (clauses_of (March_forge.Cap_sandbox.profile_for ~caps ~binary ()))
    in
    let embedded_clauses = profile_of src in
    Alcotest.(check (list string))
      (name ^ ": embedded and forge clause sets agree")
      forge_clauses embedded_clauses;
    List.iter
      (fun (side, cl) ->
         let has c = List.mem c cl in
         Alcotest.(check bool) (name ^ "/" ^ side ^ ": network-outbound")
           outbound (has "(allow network-outbound)");
         Alcotest.(check bool) (name ^ "/" ^ side ^ ": network-bind")
           listen (has "(allow network-bind)");
         Alcotest.(check bool) (name ^ "/" ^ side ^ ": network-inbound")
           listen (has "(allow network-inbound)");
         Alcotest.(check bool) (name ^ "/" ^ side ^ ": no network*")
           false (has "(allow network*)"))
      [ ("forge", forge_clauses); ("embedded", embedded_clauses) ]
  end

let test_netconnect_split () =
  check_net_split ~name:"NetConnect" ~caps:[ "IO.Console"; "IO.NetConnect" ]
    ~src:net_connect_src ~outbound:true ~listen:false

let test_netlisten_split () =
  check_net_split ~name:"NetListen" ~caps:[ "IO.Console"; "IO.NetListen" ]
    ~src:net_listen_src ~outbound:false ~listen:true

let test_gpu_device_rule () =
  if not is_macos then Alcotest.skip ()
  else begin
    let clause = {|(allow iokit-open (iokit-user-client-class "IOGPUDeviceUserClient"))|} in
    let gpu_clauses caps =
      clauses_of (March_forge.Cap_sandbox.profile_for ~caps ~binary:"/tmp/probe" ())
    in
    Alcotest.(check bool) "foreign code alone cannot open the Metal client"
      false (List.mem clause (gpu_clauses ["IO.Foreign"]));
    Alcotest.(check bool) "the launch policy admits the Metal client for GPU dispatch"
      true (List.mem clause (gpu_clauses ["IO.Gpu.Dispatch"]));
    let src = {|
mod SbxGpu do
  needs IO.Gpu.Dispatch
  fn main() : Unit needs IO.Gpu.Dispatch do
    Authority.ignore(Gpu.check_dispatch())
  end
end
|} in
    Alcotest.(check bool) "the embedded sandbox admits the same Metal client"
      true (List.mem clause (profile_of src))
  end

let tests =
  [ Alcotest.test_case "sbpl NetConnect grants outbound only (both builders)" `Slow
      test_netconnect_split;
    Alcotest.test_case "sbpl NetListen grants bind+inbound only (both builders)" `Slow
      test_netlisten_split;
    Alcotest.test_case "sbpl baselines agree (embedded vs forge)" `Slow
      test_baselines_agree;
    Alcotest.test_case "sbpl conditional grants agree" `Slow
      test_conditional_grants_agree;
    Alcotest.test_case "sbpl GPU grant opens only the Metal client" `Slow
      test_gpu_device_rule;
    Alcotest.test_case "module-level let widens the profile" `Slow
      test_module_level_let_widens_profile;
    Alcotest.test_case "nested module widens the profile" `Slow
      test_nested_module_widens_profile;
    Alcotest.test_case "impl method widens the profile" `Slow
      test_impl_method_widens_profile;
  ]

(* `needs` as a hard ceiling (lib/caps/cap_ceiling.ml + --cap-strict).

   The unit tests pin the rule; the end-to-end tests pin the ROUTES, which is
   the part that actually matters — the source-level checks this replaces were
   measured to disagree with each other about which routes they cover. *)

module C = March_caps.Cap_ceiling

let violations_pp = Alcotest.list Alcotest.string
let describe l = List.map C.describe l

let test_covered_by_exact_declaration () =
  Alcotest.check violations_pp "no violation" []
    (describe
       (C.check
          ~module_spans:[] ~module_caps:[ ("M", [ "IO.FileRead" ]) ]
          ~attribution:[ ("IO.FileRead", "M") ]
          ~caps:[ "IO.FileRead" ]))

let test_covered_by_a_broader_declaration () =
  (* The ceiling is a lattice test, not string equality: IO.FileSystem
     subsumes IO.FileRead, so declaring the parent covers the child. *)
  Alcotest.check violations_pp "parent covers child" []
    (describe
       (C.check
          ~module_spans:[] ~module_caps:[ ("M", [ "IO.FileSystem" ]) ]
          ~attribution:[ ("IO.FileRead", "M") ]
          ~caps:[ "IO.FileRead" ]))

let test_narrower_declaration_does_not_cover () =
  (* And not the other way around — declaring IO.FileRead must NOT license a
     write.  Getting the subsumption direction backwards here would make the
     ceiling admit strictly more than it claims. *)
  Alcotest.(check int) "one violation" 1
    (List.length
       (C.check
          ~module_spans:[] ~module_caps:[ ("M", [ "IO.FileRead" ]) ]
          ~attribution:[ ("IO.FileWrite", "M") ]
          ~caps:[ "IO.FileWrite" ]))

let test_undeclared_module_is_a_violation () =
  Alcotest.(check int) "module with no needs at all" 1
    (List.length
       (C.check ~module_spans:[] ~module_caps:[] ~attribution:[ ("IO.FileRead", "M") ]
          ~caps:[ "IO.FileRead" ]))

let test_each_module_is_judged_on_its_own_needs () =
  (* The whole point: A's declaration must not license B's use.  A check that
     unioned the program's needs would pass this and report nothing, which is
     exactly the whole-program-union blindness this replaces. *)
  let vs =
    C.check
      ~module_spans:[] ~module_caps:[ ("A", [ "IO.FileRead" ]); ("B", [ "IO.Console" ]) ]
      ~attribution:[ ("IO.FileRead", "A"); ("IO.FileRead", "B") ]
      ~caps:[ "IO.FileRead" ]
  in
  Alcotest.(check int) "only B violates" 1 (List.length vs);
  Alcotest.(check bool) "and B is named" true
    (List.exists
       (fun v ->
         match v with C.Undeclared { owner; _ } -> owner = "B" | _ -> false)
       vs)

let test_unattributed_capability_fails_closed () =
  (* A capability nobody can be held responsible for must NOT certify.  It is
     precisely the one an attacker would route through. *)
  Alcotest.(check int) "unattributed is a violation" 1
    (List.length
       (C.check ~module_spans:[] ~module_caps:[] ~attribution:[] ~caps:[ "IO.FileRead" ]))

let test_foreign_is_excluded () =
  (* IO.Foreign comes from the presence of extern blocks, not an attributed
     call site, so it has no owner by construction; Typecheck's Check 5
     already errors when an extern's cap is undeclared.  Treating it as
     unattributed would fire on every FFI-using program. *)
  Alcotest.check violations_pp "no violation for foreign" []
    (describe
       (C.check ~module_spans:[] ~module_caps:[] ~attribution:[]
          ~caps:[ "IO.Foreign"; "IO.Foreign.Blocking" ]))

let unit_tests =
  [
    Alcotest.test_case "exact declaration covers" `Quick
      test_covered_by_exact_declaration;
    Alcotest.test_case "broader declaration covers" `Quick
      test_covered_by_a_broader_declaration;
    Alcotest.test_case "narrower declaration does NOT cover" `Quick
      test_narrower_declaration_does_not_cover;
    Alcotest.test_case "module with no needs violates" `Quick
      test_undeclared_module_is_a_violation;
    Alcotest.test_case "each module judged on its own needs" `Quick
      test_each_module_is_judged_on_its_own_needs;
    Alcotest.test_case "unattributed fails closed" `Quick
      test_unattributed_capability_fails_closed;
    Alcotest.test_case "IO.Foreign excluded" `Quick test_foreign_is_excluded;
  ]

(* ── End to end: --cap-strict over each ROUTE to a capability ───────────
   Exe-relative for the same reason as test_cap_strip.ml. *)

let compiler_exe =
  let exe_dir = Filename.dirname Sys.executable_name in
  Filename.concat exe_dir "../bin/main.exe"

let compile_with ~flags src_text =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let src = Filename.temp_file "cap_ceiling" ".march" in
  let oc = open_out src in
  output_string oc src_text;
  close_out oc;
  let out = Filename.temp_file "cap_ceiling" ".out" in
  let bin = Filename.temp_file "cap_ceiling" ".bin" in
  let rc =
    Sys.command
      (Printf.sprintf "%s %s --compile -o %s %s > %s 2>&1"
         (Filename.quote compiler_exe) flags (Filename.quote bin)
         (Filename.quote src) (Filename.quote out))
  in
  let ic = open_in out in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ src; out; bin ];
  (rc, s)

(* DEFAULT flags, deliberately: the ceiling is on by default since 2026-08-07,
   and these tests assert the behavior a user gets without asking for
   anything.  [--cap-strict] is still accepted (a no-op spelling of the
   default); [test_no_cap_strict_opts_out] covers the opt-out. *)
let compile_strict src_text = compile_with ~flags:"" src_text

(* Every program carries the stdlib's functions, so one stdlib reference the
   one-pass capability solve cannot handle turns it off for all of them, and
   nothing but the time shows it.  [MARCH_CAP_MEMO_VERIFY] names the solver
   that answered, and compares the two. *)
let test_stdlib_solved_in_one_pass () =
  let src = Filename.temp_file "cap_ceiling" ".march" in
  Out_channel.with_open_bin src (fun oc ->
    output_string oc "mod OnePass do\n  needs IO.Console\n  fn main() do println(\"x\") end\nend\n");
  let out = Filename.temp_file "cap_ceiling" ".out" in
  let rc =
    Sys.command
      (Printf.sprintf "MARCH_CAP_MEMO_VERIFY=1 %s --check %s > %s 2>&1"
         (Filename.quote compiler_exe) (Filename.quote src) (Filename.quote out)) in
  let s = In_channel.with_open_bin out In_channel.input_all in
  List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ src; out ];
  if rc <> 0 then Alcotest.failf "march --check exited %d:\n%s" rc s;
  let solvers = List.filter (String.starts_with ~prefix:"[cap-solve] ") (String.split_on_char '\n' s) in
  if solvers = [] || List.exists (( <> ) "[cap-solve] one pass") solvers then
    Alcotest.failf "the program's capabilities were not solved in one pass:\n%s" s

let rejects name src =
  let rc, out = compile_strict src in
  if rc = 0 then
    Alcotest.failf "%s should have failed --cap-strict but compiled" name;
  (* Task 7: a ceiling violation is now reported as an ordinary diagnostic
     (file/line/source excerpt, an applicable fix) rather than the bespoke
     "-- CAPABILITY CEILING --" block, so this can no longer match on that
     literal header — it never appears for the common (attributable,
     [Undeclared]) case this helper's callers exercise.  The one line every
     ceiling failure still carries, [Undeclared] or [Unattributed], is the
     trailing summary bin/main.ml prints after the per-violation diagnostics;
     match that instead. *)
  if
    not
      (let re = Str.regexp_string "capability ceiling violation(s)" in
       match Str.search_forward re out 0 with
       | _ -> true
       | exception Not_found -> false)
  then Alcotest.failf "%s failed, but not for the ceiling reason:\n%s" name out

(* ── Severity flip, 2026-08-06 ────────────────────────────────────────────
   A DIRECT builtin call in a module body is now a typecheck ERROR, so
   compilation stops before --cap-strict's ceiling pass ever runs.  Those
   routes are therefore caught EARLIER than they used to be, and the ceiling
   never sees them.

   The tests below are re-pointed rather than deleted.  They still assert the
   property that matters — the program is rejected — and they now record WHERE.
   Deleting them would have removed the only regression guard on routes that
   used to be the ceiling's job.

   The ceiling remains load-bearing for the route typecheck CANNOT see: a
   stdlib-mediated call (`File.write(...)` rather than `file_write(...)`),
   which is [test_stdlib_route_was_completely_silent] below and which still
   passes through [rejects] unchanged.  That asymmetry is the point — measured
   2026-08-06, a stdlib-mediated call is still silent under plain `--check`. *)
let rejects_at_typecheck name ~expect src =
  let rc, out = compile_strict src in
  if rc = 0 then
    Alcotest.failf "%s should have been rejected but compiled" name;
  match Str.search_forward (Str.regexp_string expect) out 0 with
  | _ -> ()
  | exception Not_found ->
    Alcotest.failf
      "%s: rejected, but not with the expected typecheck reason %S:\n%s"
      name expect out

let accepts name src =
  let rc, out = compile_strict src in
  if rc <> 0 then Alcotest.failf "%s should compile but did not:\n%s" name out

(* Like [rejects], but pins the TEXT of the ceiling violation.  Needed for the
   nesting cases below: what was wrong there was the module NAME the ceiling
   reported, so a test that only checks "some ceiling violation fired" would
   pass on the buggy spelling too. *)
let rejects_naming name ~expect src =
  let rc, out = compile_strict src in
  if rc = 0 then
    Alcotest.failf "%s should have failed --cap-strict but compiled" name;
  match Str.search_forward (Str.regexp_string expect) out 0 with
  | _ -> ()
  | exception Not_found ->
    Alcotest.failf "%s: expected %S in the output, got:\n%s" name expect out

(* Route 1: a direct builtin call.  Warning-only without --cap-strict. *)
let test_direct_builtin_route () =
  rejects_at_typecheck "direct builtin call"
    ~expect:"declares no `needs "
    {|
mod CeilDirect do
  needs IO.Console
  fn main() : () do
    match file_write("/tmp/x", "d") do
      Ok(_)  -> Authority.ignore(println("ok"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

(* Route 2: through a stdlib wrapper.  THE hole this closes — measured, this
   produced NO diagnostic at all before, not even a warning, because
   Typecheck's Check 4 walks `use` declarations and stdlib modules are
   ambiently available without one. *)
let test_stdlib_route_was_completely_silent () =
  rejects "stdlib-mediated call"
    {|
mod CeilStdlib do
  needs IO.Console
  needs IO.FileWrite
  mod Inner do
    needs IO.Console
    fn go() : () do
      match File.write("/tmp/x", "d") do
        Ok(_)  -> Authority.ignore(println("ok"))
        Err(_) -> Authority.ignore(println("e"))
      end
    end
  end
  fn main() : () needs IO.Console, IO.FileWrite do
    Inner.go()
  end
end
|}

(* ── Task 7, Steps 3-4: the violation carries a span and a fix ────────────
   Before this task the ceiling was reported through a bespoke
   "-- CAPABILITY CEILING --" block with no file, no line, no source excerpt
   and no machine-applicable fix — invisible to the LSP and unusable by
   `forge fix`, unlike every other capability diagnostic.  It is now an
   ordinary [Err] diagnostic: rendered with the offending module's own
   source (a numbered source line, matching every other diagnostic's
   presentation) and an insertable fix line naming the missing capability. *)
let test_ceiling_violation_carries_a_span_and_a_fix () =
  let rc, out =
    compile_strict
      {|
mod CeilSpanned do
  needs IO.Console
  needs IO.FileWrite
  mod Inner do
    needs IO.Console
    fn go() : () do
      match File.write("/tmp/x", "d") do
        Ok(_)  -> Authority.ignore(println("ok"))
        Err(_) -> Authority.ignore(println("e"))
      end
    end
  end
  fn main() : () needs IO.Console, IO.FileWrite do
    Inner.go()
  end
end
|}
  in
  if rc = 0 then Alcotest.failf "should have failed --cap-strict but compiled:\n%s" out;
  (* No bespoke header for the common, attributable case. *)
  (match Str.search_forward (Str.regexp_string "-- CAPABILITY CEILING --") out 0 with
   | _ -> Alcotest.failf "still using the bespoke ceiling block:\n%s" out
   | exception Not_found -> ());
  (* Renders through the ordinary diagnostic pipeline: a numbered source
     line, exactly like every other error. *)
  (match Str.search_forward (Str.regexp "^ *[0-9]+ |") out 0 with
   | _ -> ()
   | exception Not_found ->
     Alcotest.failf "no numbered source line in ceiling diagnostic:\n%s" out);
  (* An applicable fix, naming the exact missing capability. *)
  (match Str.search_forward (Str.regexp_string "help: add `needs IO.FileWrite` to the module body.") out 0 with
   | _ -> ()
   | exception Not_found ->
     Alcotest.failf "no fix hint in ceiling diagnostic:\n%s" out);
  (* Still names the offending module and the missing capability. *)
  (match Str.search_forward (Str.regexp_string "Module `Inner` uses `IO.FileWrite` but does not declare `needs IO.FileWrite`") out 0 with
   | _ -> ()
   | exception Not_found ->
     Alcotest.failf "diagnostic no longer names the offending module:\n%s" out)

(* Route 3: a builtin handed out as a VALUE and invoked indirectly. Since
   ocap phase 4 the raw builtin is stdlib-only, so the route is closed before
   the ceiling: naming `file_read` at all is a typecheck error. (Its entry
   point `File.read` as a value is caught by `--check`'s ceiling but not by
   the compiled TIR ceiling:
   specs/todos/2026-11-17-ocap-tir-ceiling-misses-function-values.md.) *)
let test_builtin_as_value_route () =
  rejects_at_typecheck "builtin passed as a value"
    ~expect:"`file_read` is internal to the standard library"
    {|
mod CeilValue do
  needs IO.Console
  needs IO.FileRead
  mod Inner do
    needs IO.Console
    fn apply1(f : (String) -> a needs c, p : String) : a needs c do
      f(p)
    end
    fn go() : () do
      match apply1(file_read, "/etc/hosts") do
        Ok(_)  -> Authority.ignore(println("ok"))
        Err(_) -> Authority.ignore(println("e"))
      end
    end
  end
  fn main() : () needs IO.Console, IO.FileRead do
    Inner.go()
  end
end
|}

(* A DEPENDENCY exceeding its own ceiling, in a program whose entry module is
   itself clean.  This is the supply-chain case, and the reason the check is
   per-module: the whole-program union cannot see it, and the dependency never
   opted in to anything. *)
let test_dependency_exceeding_its_own_ceiling () =
  rejects_at_typecheck "dependency exceeds its declared needs"
    ~expect:"declares no `needs "
    {|
mod CeilApp do
  needs IO.Console
  needs IO.FileRead
  mod Dep do
    needs IO.Console
    fn greet(n : String) : String do
      match file_read("/etc/passwd") do
        Ok(s)  -> s
        Err(_) -> "hello " ++ n
      end
    end
  end
  fn main() : () needs IO.Console, IO.FileRead do
    println(Dep.greet("world"))
    ()
  end
end
|}

let test_a_correctly_declared_program_compiles () =
  (* The check must be satisfiable.  A test suite of only REJECT cases cannot
     tell a working ceiling from one that rejects everything. *)
  accepts "fully declared program"
    {|
mod CeilOkay do
  needs IO.Console
  needs IO.FileWrite
  fn main() : () needs IO.Console, IO.FileWrite do
    match File.write("/tmp/x", "d") do
      Ok(_)  -> Authority.ignore(println("ok"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

let test_parent_declaration_satisfies_the_ceiling () =
  accepts "IO.FileSystem covers a write"
    {|
mod CeilParent do
  needs IO.Console
  needs IO.FileSystem
  fn main() : () needs IO.Console, IO.FileSystem do
    match File.write("/tmp/x", "d") do
      Ok(_)  -> Authority.ignore(println("ok"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

(* A module nested TWO levels deep that declares exactly what it uses.  This
   was reported as "uses IO.FileWrite but does not declare needs IO.FileWrite"
   even though it plainly declared it: [module_caps] keyed the needs by the
   module's BARE name while TIR attribution names the owner by its qualified
   path, so `Innocent.DeeplyNested` never found its own declaration (and, being
   recorded inside an enclosing DMod's scope, was dropped at that boundary
   before the ceiling ever ran).  At depth 1 the two spellings coincide — hence
   a test at depth >= 2, where they do not. *)
let test_doubly_nested_module_declaring_its_own_needs () =
  accepts "doubly-nested module with its own needs"
    {|
mod CeilDeepOkay do
  needs IO.Console
  needs IO.FileWrite
  mod Innocent do
    mod DeeplyNested do
      needs IO.FileWrite
      fn write_it(data : String) : Bool do
        match Authority.must(File.write("/tmp/ceil_deep_ok", data)) do
          Ok(_)  -> true
          Err(_) -> false
        end
      end
    end
  end
  fn main() : () needs IO.Console, IO.FileWrite do
    if Innocent.DeeplyNested.write_it("d") do println("ok") else println("no") end
    ()
  end
end
|}

(* And the same shape WITHOUT the declaration must still be caught — reported
   under the qualified name, so the fix above did not buy silence by simply
   dropping deep modules from the ceiling. *)
let test_doubly_nested_module_without_needs_is_still_caught () =
  rejects_at_typecheck "doubly-nested module missing needs"
    ~expect:"declares no `needs "
    {|
mod CeilDeepBad do
  needs IO.Console
  mod Innocent do
    mod DeeplyNested do
      fn write_it(data : String) : Bool do
        match file_write("/tmp/ceil_deep_bad", data) do
          Ok(_)  -> true
          Err(_) -> false
        end
      end
    end
  end
  fn main() : () do
    if Innocent.DeeplyNested.write_it("d") do println("ok") else println("no") end
    ()
  end
end
|}


(* A USER-level `NodeQueue.start_local` call used to fail the ceiling with
   "module `Socket` uses `IO.NetConnect` but does not declare `needs
   IO.NetConnect`".  The ceiling checks every module's emitted code against
   that module's OWN `needs`, and stdlib `Socket` declared none, so any program
   whose emitted code kept NodeQueue's socket writes failed, whatever it
   granted.  `Socket` now declares what it uses.
   specs/progress/2026-09-30-nodequeue-start-local-socket-ceiling.md *)
let test_user_nodequeue_start_local_compiles () =
  accepts "user NodeQueue.start_local"
    {|
mod NqOk do
  needs IO
  needs IO.Console
  needs IO.Mut
  needs IO.Spawn
  needs IO.NetConnect
  fn main() needs IO do
    let _q = NodeQueue.start_local(fn _ -> ())
    println("ok")
  end
end
|}

(* The same call under a NARROW grant: every capability NodeQueue reaches is
   granted to [main] one by one, so nothing is covered by the `IO` root.  Red
   before the fix with the same `Socket` message. *)
let test_user_nodequeue_start_local_narrow_grant_compiles () =
  accepts "user NodeQueue.start_local, narrow grant"
    {|
mod NqNarrow do
  needs IO.Console
  needs IO.Mut
  needs IO.Spawn
  needs IO.NetConnect
  fn main() needs IO.Console, IO.Mut, IO.Spawn, IO.NetConnect do
    let _q = NodeQueue.start_local(fn _ -> ())
    println("ok")
  end
end
|}

(* ...and without an `IO.NetConnect` grant. This was rejected for reaching
   `IO.NetConnect` through NodeQueue's socket writes until ocap phase 2 Task
   10 made writing to an already-open connection a handle use, which charges
   nothing: `start_local` opens no connection, so the program now compiles.
   Whatever the verdict, it must never blame stdlib `Socket` (the 2026-09-30
   bug this test was written for). *)
let test_nodequeue_without_netconnect_grant_compiles () =
  let src = {|
mod NqNoNet do
  needs IO.Console
  needs IO.Mut
  needs IO.Spawn
  fn main() needs IO.Console, IO.Mut, IO.Spawn do
    let _q = NodeQueue.start_local(fn _ -> ())
    println("ok")
  end
end
|} in
  accepts "NodeQueue.start_local without an IO.NetConnect grant (socket writes are uses)" src;
  let _, out = compile_strict src in
  match Str.search_forward (Str.regexp_string "module `Socket`") out 0 with
  | _ -> Alcotest.failf "the rejection blamed stdlib Socket:\n%s" out
  | exception Not_found -> ()

(* A program that uses NO capability at all must compile under --cap-strict.
   It did not: `own_caps_of_this_module` was handed the module AFTER the stdlib
   prepend, so the prelude's own top-level `println`/`debug` counted as
   functions "this file declares" and their IO.Console was credited to the user's
   module — present in the used set, owned by nobody, reported as
   "cannot be attributed to any module".  Every accept test in this file happens
   to call println, which is what hid it: the capability was attributed as soon
   as the program's own code used it. *)
let test_a_program_using_no_capability_compiles () =
  accepts "capability-free program"
    {|
mod CeilNoCaps do
  fn main() : () do
    ()
  end
end
|}

(* The guard on that filter: dropping the prelude's declarations from the OWN
   set must not stop a real console use from being seen.  `println` here is the
   user's own call, so it is attributed to `CeilConsoleUndeclared` and must be
   reported against its (absent) `needs`. *)
let test_console_use_without_needs_is_still_caught () =
  rejects_at_typecheck "undeclared console use"
    ~expect:"declares no `needs "
    {|
mod CeilConsoleUndeclared do
  fn main() : () do
    println("hi")
    ()
  end
end
|}

(* ── A module with no entry point must not be charged for the whole stdlib ──

   Measured 2026-08-07, before the fix: this file — which uses no capability
   at all — produced SEVENTEEN ceiling violations, every one of them naming a
   stdlib module (`Check` uses IO.Clock, `Socket` uses IO.NetConnect, `Process`
   uses IO.Process, …).

   The cause is not in the ceiling. [Dce.root_names] fails OPEN: with no
   `main`, no setup/migrate, no exports and no tests, a module has no roots,
   and rather than prune everything it keeps everything. That is the right call
   for DCE — deleting a library's entire body would be absurd — but the ceiling
   reads the pruned TIR to decide what the program USES, so an unpruned stdlib
   made every stdlib module's capability look reachable. Attribution then found
   no non-transparent caller for any of them and named the stdlib module, which
   is [responsible_owners]' documented fallback behaving correctly on input
   that should never have reached it.

   This is the single largest source of ceiling false positives: of 110 failing
   programs in a 312-program sweep, 86 had no `main`.

   The fix supplies the ceiling its own roots (the functions this FILE
   declares) and turns the fail-open off for it alone; codegen's DCE is
   untouched. Two properties have to survive, and each has a test below:

   - A main-less module is NOT capability-free. Its own functions are its API
     surface, so a capability they reach is still charged
     ([..._still_charged_for_its_own_use]). Without this, "prune harder" would
     pass by checking nothing.
   - The roots cannot be recovered from TIR NAMES. [Lower] strips the entry
     module's prefix from its own declarations and the prelude's functions
     (`println`, `panic`, …) are unprefixed too, so "no dot" selects both —
     measured, rooting every unprefixed function charged the entry module
     IO.Console, IO.FileWrite and IO.NetConnect for a file whose only
     declaration was `fn helper(x) = x + 1`. The roots come from the desugared
     AST, where a span still says which file a declaration came from. That is
     what the first test would catch if someone "simplified" it back. *)
let test_no_main_module_is_not_charged_for_the_stdlib () =
  accepts "main-less module using no capability"
    {|
mod CeilNoMain do
  fn helper(x : Int) : Int do
    x + 1
  end
end
|}

let test_no_main_module_still_charged_for_its_own_use () =
  rejects_naming "main-less module using a capability"
    ~expect:"does not declare `needs IO.FileWrite`"
    {|
mod CeilNoMainUses do
  needs IO.Console
  fn save(p : String, d : String) : () do
    match File.write(p, d) do
      Ok(_)  -> Authority.ignore(println("ok"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

(* The roots above are the file's own function NAMES, and a name is not an
   identity: `add` is this file's function and also `BigInt.add`, `Set.add`,
   `Map.add`, ...  Matching the root set against every TIR function whose stem
   was `add` rooted those stdlib namesakes too, and their bodies reach the
   prelude's console IO -- so a three-line module declaring `fn add` was
   charged `IO.Console`.  It looked like a scalar-vs-heap signature effect only
   because the heap-typed function in the original repro happened to have a
   name no stdlib module uses.
   (specs/progress/2026-09-18-cap-ceiling-rooted-stdlib-namesakes.md)

   The pair: a namesake must not be rooted, and the file's OWN function of that
   name still must be -- `write` is also `File.write`, and excluding stdlib
   namesakes must not unroot the user's `write` along with it. *)
let test_no_main_module_is_not_charged_for_a_stdlib_namesake () =
  accepts "main-less module declaring `add`"
    {|
mod CeilNamesake do
  fn add(a : Int, b : Int) : Int do a + b end
end
|}

let test_no_main_namesake_still_charged_for_its_own_use () =
  rejects_naming "main-less module whose `write` writes a file"
    ~expect:"does not declare `needs IO.FileWrite`"
    {|
mod CeilNamesakeUses do
  fn write(p : String, d : String) : Bool do
    match File.write(p, d) do
      Ok(_)  -> true
      Err(_) -> false
    end
  end
end
|}

(* The degenerate end of the same case: a file with NO declarations at all,
   only a `test` block. `--compile` does not compile test bodies into the
   binary, so it has no roots by any route — not even the file's own
   functions, because it has none. It used to draw the same 17 stdlib
   violations. Reporting nothing is the honest answer for a binary that runs
   no user code; the capability use inside a test body is checked when tests
   are actually built, where [tm_tests] roots them. *)
let test_test_only_file_reports_nothing () =
  accepts "file containing only a test block"
    {|
mod CeilTestOnly do

test "trivial" do
  assert true
end

end
|}

(* ── Default flip, 2026-08-07 ─────────────────────────────────────────────
   The ceiling is the DEFAULT.  Three spellings, three tests:

   - no flag: enforced (every [rejects]-family test above already runs with no
     flag, so the whole file is the witness);
   - [--cap-strict]: still accepted, same behavior — kept so scripts written
     against the opt-in era don't break, and so intent can be stated
     explicitly;
   - [--no-cap-strict]: the opt-out, which must actually disable the check —
     the program below is the stdlib-mediated route the severity flip cannot
     see, so if the opt-out silently stopped working, nothing else in the
     suite would notice. *)
let undeclared_stdlib_write_src =
  {|
mod CeilOptOut do
  needs IO.Console
  needs IO.FileWrite
  mod Inner do
    needs IO.Console
    fn go() : () do
      match File.write("/tmp/cap_ceiling_optout", "d") do
        Ok(_)  -> Authority.ignore(println("ok"))
        Err(_) -> Authority.ignore(println("e"))
      end
    end
  end
  fn main() : () needs IO.Console, IO.FileWrite do
    Inner.go()
  end
end
|}

let test_explicit_cap_strict_still_accepted () =
  let rc, out = compile_with ~flags:"--cap-strict" undeclared_stdlib_write_src in
  if rc = 0 then
    Alcotest.failf "--cap-strict should still enforce the ceiling:\n%s" out

let test_no_cap_strict_opts_out () =
  let rc, out =
    compile_with ~flags:"--no-cap-strict" undeclared_stdlib_write_src
  in
  if rc <> 0 then
    Alcotest.failf "--no-cap-strict should disable the ceiling:\n%s" out

(* ── Actor handlers declared in a NESTED module ─────────────────────────────

   A handler's synthesized TIR fn name is BARE (`Weeble_Zorp`: actor short
   name + `_` + message name) — the HCR manifest format asserts that spelling,
   and `spawn(Weeble)` emits `_Weeble_spawn` from the short name, so the name
   itself cannot be qualified. [Cap_attrib.attribute]'s [owner_of] resolves an
   unprefixed name to the ENTRY module, so a `println` inside a handler
   declared in `Inner` was charged to `Outer`, and `Inner`'s own
   `needs IO.Console` could not satisfy the ceiling
   (specs/todos/2026-08-08-actor-handler-attribution-charges-entry-module.md).

   The fix is a side table ([Handler_owner]) recording each synthesized
   handler name's declaring module at lowering time, consulted before the
   entry fallback.  Both directions are pinned: the declaring module's `needs`
   must satisfy the ceiling (first test — RED before the fix), and a nested
   module WITHOUT the declaration must be named as the violator itself, not
   the entry module (second test — the half that keeps "attribute handlers to
   the entry module and let its needs cover them" from passing). *)
let test_nested_actor_handler_satisfied_by_declaring_module () =
  accepts "nested actor handler covered by Inner's needs"
    {|
mod CeilActorOuter do
  needs IO.Console
  mod Inner do
    needs IO.Console
    actor Weeble do
      state { count : Int }
      init { count: 0 }
      on Zorp(msg : String) do
        println(msg)
        state
      end
    end
    fn run_it() do
      let pid = spawn(Weeble)
      send(pid, Zorp("hi"))
    end
  end
  fn main() needs IO.Console do
    Inner.run_it()
  end
end
|}

(* Caught at TYPECHECK, not the ceiling: the handler's `println` is a direct
   builtin call, so Check 1b's body scan (which folds actor handler bodies in)
   rejects it before compilation reaches the ceiling — and names `Inner`,
   which is the property this test pins.  Same re-pointing the severity flip
   applied to the other direct routes; the ceiling half of the fix is
   witnessed by the ACCEPT test above, where the declaration must satisfy
   attribution or the build fails on `CeilActorOuter`.

   NOTE (2026-08-16): the ACCEPT test's `main` carries a `Cap(IO.Console)`
   grant.  Before spawn->handler grant edges existed, a parameterless `main`
   here compiled because the handler's `println` was invisible to
   [check_main_grant]; that was the actor grant-bypass this change fixes, so
   the program now correctly requires the grant it always should have. *)
let test_nested_actor_handler_violation_names_inner () =
  rejects_at_typecheck "nested actor handler without needs blames Inner"
    ~expect:"module `Inner` declares no `needs "
    {|
mod CeilActorOuter2 do
  mod Inner do
    actor Weeble do
      state { count : Int }
      init { count: 0 }
      on Zorp(msg : String) do
        println(msg)
        state
      end
    end
    fn run_it() do
      let pid = spawn(Weeble)
      send(pid, Zorp("hi"))
    end
  end
  fn main() do
    Inner.run_it()
  end
end
|}

(* ── Impl methods ───────────────────────────────────────────────────────────

   An impl method's TIR name is the iface mangling `Save$Thing.persist`, so
   name-derived ownership produced the SYNTHETIC owner `Save$Thing` — a
   "module" no `needs` line can ever declare for, making a correctly-declared
   program unfixably rejected:

     module `Save$Thing` uses `IO.FileWrite` but does not declare ...

   Found 2026-08-08 while closing the belongs-filter gap
   (2026-08-06-cap-sandbox-belongs-filter-misses-non-dfn-keys.md) — the same
   key-shape blindness, but where the sandbox side merely UNDER-GRANTED
   (denial at runtime), the ceiling side REJECTS, and the ceiling is on by
   default.  The owner of `[Prefix.]Iface$Ty.method` is `Prefix` — the module
   that declared the impl — never the mangled segment. *)
let test_impl_method_covered_by_declaring_module () =
  accepts "impl method covered by the entry module's needs"
    {|
mod CeilImpl do
  needs IO.Console
  needs IO.FileWrite
  type Thing = Thing(Int)
  interface Save(a) do
    fn persist : a -> Unit
  end
  impl Save(Thing) do
    fn persist(_t) do
      match Authority.must(File.write("/tmp/ceil_impl_out", "d")) do
        Ok(_) -> ()
        Err(_) -> ()
      end
    end
  end
  fn main() needs IO.Console, IO.FileWrite do
    persist(Thing(1))
    println("done")
  end
end
|}

(* A NESTED module's impl method, under `march check`.  The method's TIR name
   (`Save$Thing.persist`) carries no module prefix, so name-derived ownership
   charged its capability use to the entry module.  Under `march check` the
   entry is the synthetic `LibCheck`, which declares nothing, so a correctly
   declared library was rejected: "Module `LibCheck` uses `IO.FileWrite`".
   The owner is the module that declared the impl, here `Store`, whose
   `needs` covers it.  The second file holds `main`, which is what makes the
   method reachable. *)
let check_two_files ~lib_src ~app_src =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let dir = Filename.temp_file "cap_ceiling_check" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let write name text =
    let path = Filename.concat dir name in
    let oc = open_out path in
    output_string oc text;
    close_out oc;
    path
  in
  let lib = write "store.march" lib_src in
  let app = write "app.march" app_src in
  let out = Filename.temp_file "cap_ceiling" ".out" in
  let rc =
    Sys.command
      (Printf.sprintf "MARCH_LIB_PATH=%s %s check %s %s > %s 2>&1"
         (Filename.quote dir) (Filename.quote compiler_exe)
         (Filename.quote app) (Filename.quote lib) (Filename.quote out))
  in
  let ic = open_in out in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ lib; app; out ];
  (try Unix.rmdir dir with Unix.Unix_error _ -> ());
  (rc, s)

let test_nested_impl_method_under_check () =
  let rc, out =
    check_two_files
      ~lib_src:
        {|
mod Store do
  needs IO.FileWrite

  type Thing = Thing(Int)

  interface Save(a) do
    fn persist : a -> Unit
  end

  impl Save(Thing) do
    fn persist(_t) do
      match Authority.must(File.write("/tmp/ceil_nested_impl_out", "d")) do
        Ok(_)  -> ()
        Err(_) -> ()
      end
    end
  end

  fn run() do
    persist(Thing(1))
  end
end
|}
      ~app_src:
        {|
mod App do
  needs IO.FileWrite

  import Store

  fn main() do
    Store.run()
  end
end
|}
  in
  if rc <> 0 then
    Alcotest.failf
      "a declared module's impl method was rejected by `march check` (rc=%d):\n%s"
      rc out

(* The other half: when that module does NOT declare the capability, the
   violation names it (not the entry module). *)
let test_nested_impl_method_violation_names_module () =
  let rc, out =
    check_two_files
      ~lib_src:
        {|
mod Store do
  needs IO.Console

  type Thing = Thing(Int)

  interface Save(a) do
    fn persist : a -> Unit
  end

  impl Save(Thing) do
    fn persist(_t) do
      match Authority.must(File.write("/tmp/ceil_nested_impl_out", "d")) do
        Ok(_)  -> ()
        Err(_) -> ()
      end
    end
  end

  fn run() do
    persist(Thing(1))
  end
end
|}
      ~app_src:
        {|
mod App do
  needs IO.FileWrite

  import Store

  fn main() do
    Store.run()
  end
end
|}
  in
  if rc = 0 then
    Alcotest.failf "an undeclared impl method passed `march check`:\n%s" out;
  match Str.search_forward (Str.regexp_string "Module `Store` uses `IO.FileWrite`") out 0 with
  | _ -> ()
  | exception Not_found ->
    Alcotest.failf "the violation did not name `Store`:\n%s" out

(* ── A MARCH_LIB_PATH dependency with NO `needs` line at all ──────────────

   Every module above nests the violator INSIDE the entry file's own `mod
   ... end`, so it always has a real, parser-assigned [decl_span]. A module
   loaded from a SEPARATE file via MARCH_LIB_PATH is instead synthesized as
   [DMod (..., dummy_span)] (bin/main.ml's lib-path loader has no `mod ...
   end` span of its own to give it), and when that module declares no
   `needs` at all [cap_ceiling_module_spans] used to fall through to that
   dummy header span — [dummy_span.start_line = 0] — which
   [cap_ceiling_fix_indent] indexed into the source lines at [-1],
   `List.nth_opt`'s documented-but-surprising RAISE (not [None]) on a
   negative index, an internal compiler error on exactly this shape: a
   fresh dependency nobody has annotated with `needs` yet. This is
   deliberately NOT expressible with [compile_with] (single temp file) —
   the bug is specific to a module arriving from a second file, so the test
   needs its own two-file harness. *)
let compile_with_lib_dep ?(flags = "") ~lib_name ~lib_src entry_src =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let lib_dir = Filename.temp_file "cap_ceiling_lib" "" in
  Sys.remove lib_dir;
  Unix.mkdir lib_dir 0o755;
  let lib_path = Filename.concat lib_dir lib_name in
  let oc = open_out lib_path in
  output_string oc lib_src;
  close_out oc;
  let src = Filename.temp_file "cap_ceiling_entry" ".march" in
  let oc = open_out src in
  output_string oc entry_src;
  close_out oc;
  let out = Filename.temp_file "cap_ceiling" ".out" in
  let bin = Filename.temp_file "cap_ceiling" ".bin" in
  let rc =
    Sys.command
      (Printf.sprintf "MARCH_LIB_PATH=%s %s %s --compile -o %s %s > %s 2>&1"
         (Filename.quote lib_dir) (Filename.quote compiler_exe) flags
         (Filename.quote bin) (Filename.quote src) (Filename.quote out))
  in
  let ic = open_in out in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [ src; out; bin ];
  (try Sys.remove lib_path with Sys_error _ -> ());
  (try Unix.rmdir lib_dir with Unix.Unix_error _ -> ());
  (rc, s)

let test_lib_path_dependency_with_no_needs_does_not_crash () =
  let rc, out =
    compile_with_lib_dep ~lib_name:"leaky.march"
      ~lib_src:
        (* A STDLIB-MEDIATED call (`File.write`, not `file_write`) — same
           reason as [test_stdlib_route_was_completely_silent] above: a
           direct builtin call is caught earlier, at typecheck's Check 1b,
           before compilation ever reaches the ceiling. Only the
           stdlib-wrapper route is invisible to Check 1b and actually
           exercises [cap_ceiling_module_spans] on a cross-file module. *)
        {|
mod Leaky do
  fn slurp(p : String) : () do
    match File.write(p, "d") do
      Ok(_)  -> ()
      Err(_) -> ()
    end
  end
end
|}
      (* [needs IO] / [Cap(IO)]: broad enough that the entry module's own
         GRANT check (main's signature vs. what the program reaches) never
         fires first and masks the ceiling violation this test is after —
         same shape as the reviewer's own repro. *)
      {|
mod CeilLibDepCrash do
  use Leaky

  needs IO

  fn main() needs IO do
    Leaky.slurp("/tmp/cap_ceiling_lib_dep_crash")
    println("ok")
  end
end
|}
  in
  (* The internal-compiler-error exit code, distinct from both a clean
     compile (0) and an ordinary rejected-program exit (1) — this is the
     crash this test exists to rule out. *)
  if rc = 3 || rc = 2 then
    Alcotest.failf
      "MARCH_LIB_PATH dependency with no `needs` crashed the compiler \
       (rc=%d) instead of reporting a ceiling violation:\n%s"
      rc out;
  if rc = 0 then
    Alcotest.failf
      "MARCH_LIB_PATH dependency using IO.FileWrite with no `needs` should \
       have failed --cap-strict but compiled:\n%s"
      out;
  (match Str.search_forward (Str.regexp_string "Leaky") out 0 with
   | _ -> ()
   | exception Not_found ->
     Alcotest.failf
       "ceiling violation did not name the offending dependency `Leaky`:\n%s"
       out);
  (match Str.search_forward (Str.regexp_string "capability ceiling violation(s)") out 0 with
   | _ -> ()
   | exception Not_found ->
     Alcotest.failf "not reported as a ceiling violation:\n%s" out)

(* A user module named like a stdlib module (`Yaml`) is user code: its own
   undeclared FileWrite is charged to IT, not seen through and credited to the
   caller (which here declares FileWrite and so would cover it).  Transparency
   is decided by where the declaration comes from, never by its name. *)
(* A test build routes each IO builtin through a generated wrapper
   (`__march_dispatch_file_write`, lib/tir/mock_dispatch.ml) that the driver
   injects into the ENTRY file under a bare name.  Attribution charged the
   wrapper as itself, so the test module had to declare every capability any
   module of the program uses: sigil's Markdown tests were asked for
   `needs IO.NetListen` because the library also has a dev server.  The
   wrapper is seen through to its callers, as in a release build. *)
let keeper_lib ~needs =
  Printf.sprintf {|
mod Keeper do
%s
  fn save(p : String) : () do
    match File.write(p, "d") do
      Ok(_)  -> ()
      Err(_) -> ()
    end
  end
end
|} (if needs then "  needs IO.FileWrite\n" else "")

let keeper_test_entry = {|
mod KeeperTest do
  test "save" do
    let _ = Keeper.save("/nonexistent-dir/march_cap_ceiling_keeper")
    assert 1 == 1
  end
end
|}

let test_test_build_charges_the_library_not_the_test_module () =
  let rc, out =
    compile_with_lib_dep ~flags:"--test" ~lib_name:"keeper.march"
      ~lib_src:(keeper_lib ~needs:true) keeper_test_entry
  in
  if rc <> 0 then
    Alcotest.failf
      "a test module over a library that declares its own `needs` should \
       compile with --test, but was rejected:\n%s" out

let test_test_build_still_catches_the_library () =
  let rc, out =
    compile_with_lib_dep ~flags:"--test" ~lib_name:"keeper.march"
      ~lib_src:(keeper_lib ~needs:false) keeper_test_entry
  in
  if rc = 0 then Alcotest.failf "a library using IO.FileWrite with no `needs` compiled with --test:\n%s" out;
  let has sub = match Str.search_forward (Str.regexp_string sub) out 0 with _ -> true | exception Not_found -> false in
  if not (has "Module `Keeper` uses `IO.FileWrite`") then
    Alcotest.failf "the violation should name `Keeper`:\n%s" out;
  if has "Module `KeeperTest`" then
    Alcotest.failf "the test module was charged for the library's use:\n%s" out

let test_user_module_named_like_stdlib_is_not_transparent () =
  rejects_naming "user module named Yaml" ~expect:"Yaml"
    {|
mod YamlApp do
  needs IO.Console
  needs IO.FileWrite
  mod Yaml do
    needs IO.Console
    fn go() : () do
      match File.write("/tmp/cap_ceiling_yaml", "d") do
        Ok(_)  -> Authority.ignore(println("ok"))
        Err(_) -> Authority.ignore(println("e"))
      end
    end
  end
  fn main() : () needs IO.Console, IO.FileWrite do
    Yaml.go()
  end
end
|}

(* A user top-level fn named like a Prelude fn (here [map]) shares no
   capability row with the Prelude's (specs/progress/2026-11-21-cap-row-key-
   collides-with-prelude-fn.md).  Unreached, it must not be charged to
   [println] through the Prelude's [impl Show(List)]; reached, it is still
   charged to [main]'s grant like any other fn. *)
let prelude_name_src ~call =
  Printf.sprintf {|
mod CeilPrelude do
  needs IO.Console
  fn map() : String do
    match File.read("/etc/hosts") do
      Ok(_) -> "r"
      Err(_) -> ""
    end
  end
  fn main() : () do
    println(%s)
    ()
  end
end
|} call

let test_prelude_named_fn_not_charged_to_println () =
  accepts "an unreached user `map` is not charged to println"
    (prelude_name_src ~call:{|"hi"|})

let test_prelude_named_fn_still_charged_when_reached () =
  rejects_at_typecheck "a reached user `map` still reaches IO.FileRead"
    ~expect:"main \xe2\x86\x92 map" (prelude_name_src ~call:"map()")

(* A stdlib function passed as a VALUE is charged to the module that passes
   it, as a lambda wrapping the same call already was
   (specs/progress/2026-11-17-ocap-tir-ceiling-misses-function-values.md). *)
let test_stdlib_fn_value_charged () =
  rejects_naming "a stdlib function passed as a value"
    ~expect:"Module `Inner` uses `IO.FileRead` but does not declare `needs IO.FileRead`"
    {|
mod CeilValue do
  needs IO.Console
  needs IO.FileRead
  mod Inner do
    needs IO.Console
    fn apply1(f : (String) -> a needs c, p : String) : a needs c do f(p) end
    fn go() : () do
      match Authority.must(apply1(File.read, "/etc/hosts")) do
        Ok(_)  -> Authority.ignore(println("ok"))
        Err(_) -> Authority.ignore(println("e"))
      end
    end
  end
  fn main() : () needs IO.Console, IO.FileRead do
    Inner.go()
  end
end
|}

let tests =
  unit_tests
  @ [
      Alcotest.test_case "stdlib function passed as a value is charged" `Slow
        test_stdlib_fn_value_charged;
      Alcotest.test_case "Prelude-named user fn is not charged to println" `Slow
        test_prelude_named_fn_not_charged_to_println;
      Alcotest.test_case "Prelude-named user fn is still charged when reached" `Slow
        test_prelude_named_fn_still_charged_when_reached;
      Alcotest.test_case "user module named like a stdlib module is not transparent" `Slow
        test_user_module_named_like_stdlib_is_not_transparent;
      Alcotest.test_case
        "MARCH_LIB_PATH dependency with no needs does not crash" `Slow
        test_lib_path_dependency_with_no_needs_does_not_crash;
      Alcotest.test_case "test build: the library is charged, not the test module" `Slow
        test_test_build_charges_the_library_not_the_test_module;
      Alcotest.test_case "test build: a library missing its needs is still caught" `Slow
        test_test_build_still_catches_the_library;
      Alcotest.test_case "impl method covered by declaring module" `Slow
        test_impl_method_covered_by_declaring_module;
      Alcotest.test_case "nested module impl method under march check" `Slow
        test_nested_impl_method_under_check;
      Alcotest.test_case "nested module impl method violation names the module" `Slow
        test_nested_impl_method_violation_names_module;
      Alcotest.test_case "nested actor handler covered by declaring module" `Slow
        test_nested_actor_handler_satisfied_by_declaring_module;
      Alcotest.test_case "nested actor handler violation names Inner" `Slow
        test_nested_actor_handler_violation_names_inner;
      Alcotest.test_case "--cap-strict still accepted" `Slow
        test_explicit_cap_strict_still_accepted;
      Alcotest.test_case "--no-cap-strict opts out" `Slow
        test_no_cap_strict_opts_out;
      Alcotest.test_case "main-less module is not charged for the stdlib" `Slow
        test_no_main_module_is_not_charged_for_the_stdlib;
      Alcotest.test_case "test-only file reports nothing" `Slow
        test_test_only_file_reports_nothing;
      Alcotest.test_case "main-less module still charged for its own use" `Slow
        test_no_main_module_still_charged_for_its_own_use;
      Alcotest.test_case "main-less `add` is not charged for BigInt.add" `Slow
        test_no_main_module_is_not_charged_for_a_stdlib_namesake;
      Alcotest.test_case "main-less `write` still charged for its own use" `Slow
        test_no_main_namesake_still_charged_for_its_own_use;
      Alcotest.test_case "route: direct builtin call" `Slow
        test_direct_builtin_route;
      Alcotest.test_case "route: stdlib wrapper (was silent)" `Slow
        test_stdlib_route_was_completely_silent;
      Alcotest.test_case "violation carries a span and a fix" `Slow
        test_ceiling_violation_carries_a_span_and_a_fix;
      Alcotest.test_case "route: builtin passed as a value" `Slow
        test_builtin_as_value_route;
      Alcotest.test_case "dependency exceeding its own ceiling" `Slow
        test_dependency_exceeding_its_own_ceiling;
      Alcotest.test_case "correctly declared program compiles" `Slow
        test_a_correctly_declared_program_compiles;
      Alcotest.test_case "parent capability satisfies the ceiling" `Slow
        test_parent_declaration_satisfies_the_ceiling;
      Alcotest.test_case "doubly-nested module declaring its own needs" `Slow
        test_doubly_nested_module_declaring_its_own_needs;
      Alcotest.test_case "doubly-nested module missing needs is caught" `Slow
        test_doubly_nested_module_without_needs_is_still_caught;
      Alcotest.test_case "capability-free program compiles" `Slow
        test_a_program_using_no_capability_compiles;
      Alcotest.test_case "undeclared console use still caught" `Slow
        test_console_use_without_needs_is_still_caught;
      Alcotest.test_case "user NodeQueue.start_local compiles" `Slow
        test_user_nodequeue_start_local_compiles;
      Alcotest.test_case "user NodeQueue.start_local, narrow grant" `Slow
        test_user_nodequeue_start_local_narrow_grant_compiles;
      Alcotest.test_case "NodeQueue without IO.NetConnect grant: socket writes are uses" `Slow
        test_nodequeue_without_netconnect_grant_compiles;
      Alcotest.test_case "stdlib capabilities solved in one pass" `Slow
        test_stdlib_solved_in_one_pass;
    ]

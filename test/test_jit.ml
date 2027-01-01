(* test/test_jit.ml *)
let test_dlopen_libc () =
  (* On macOS, dlopen(NULL) gives the main program handle which includes libc *)
  let handle = March_jit.Jit.dlopen "" in
  (* getpid is always available *)
  let _sym = March_jit.Jit.dlsym handle "getpid" in
  March_jit.Jit.dlclose handle;
  Alcotest.(check pass) "dlopen/dlsym/dlclose round-trip" () ()

let test_orc_available_never_raises () =
  let a = March_jit.Jit_orc.available () in
  (* Second call must agree with the first (cached) *)
  Alcotest.(check bool) "stable" a (March_jit.Jit_orc.available ())

(* ── In-process shell-fragment emission (Jit_emit) ─────────────────────────
   Repl_jit.shell_compile emits each fragment's object in-process for the
   NODE's triple, then links it.  Check the object really is for the asked
   target (cross-target from either host), and that bad IR is an [Error]
   (the caller then falls back to clang), not a crash.  A backend this
   libLLVM lacks is skipped, as the shell itself falls back to clang. *)
let emit_ir = {|
define i64 @f(i64 %x) {
  %c = icmp eq i64 %x, 0
  br i1 %c, label %z, label %r
z:
  ret i64 0
r:
  %y = sub i64 %x, 1
  %t = tail call i64 @g(i64 %y)
  ret i64 %t
}
define i64 @g(i64 %x) {
  %t = tail call i64 @f(i64 %x)
  ret i64 %t
}
|}

let test_emit_object_targets () =
  let out = Filename.temp_file "march_emit_test" ".o" in
  let read_header () =
    In_channel.with_open_bin out (fun ic -> really_input_string ic 20) in
  let u16 s o = Char.code s.[o] lor (Char.code s.[o + 1] lsl 8) in
  let u32 s o = u16 s o lor (u16 s (o + 2) lsl 16) in
  List.iter (fun (triple, check) ->
      match March_jit.Jit_emit.target_of_triple triple with
      | None -> Alcotest.failf "%s: no in-process target" triple
      | Some (arch, cpu) ->
        if March_jit.Jit_emit.available ~arch then begin
          (match March_jit.Jit_emit.emit_object ~ir:emit_ir ~triple ~cpu ~out with
           | Ok () -> ()
           | Error m -> Alcotest.failf "%s: %s" triple m);
          check triple (read_header ())
        end)
    [ ("aarch64-unknown-linux-gnu", fun t h ->
          Alcotest.(check string) (t ^ " ELF") "\127ELF" (String.sub h 0 4);
          Alcotest.(check int) (t ^ " EM_AARCH64") 183 (u16 h 18));
      ("x86_64-unknown-linux-gnu", fun t h ->
          Alcotest.(check string) (t ^ " ELF") "\127ELF" (String.sub h 0 4);
          Alcotest.(check int) (t ^ " EM_X86_64") 62 (u16 h 18));
      ("arm64-apple-macosx15.0.0", fun t h ->
          Alcotest.(check int) (t ^ " MH_MAGIC_64") 0xfeedfacf (u32 h 0);
          Alcotest.(check int) (t ^ " CPU_TYPE_ARM64") 0x0100000c (u32 h 4)) ];
  (match March_jit.Jit_emit.target_of_triple "aarch64-unknown-linux-gnu" with
   | Some (arch, cpu) when March_jit.Jit_emit.available ~arch ->
     (match March_jit.Jit_emit.emit_object ~ir:"define i64 @f( {" ~triple:"aarch64-unknown-linux-gnu"
              ~cpu ~out with
      | Error _ -> ()
      | Ok () -> Alcotest.fail "bad IR emitted an object")
   | _ -> ());
  Alcotest.(check (option (pair string string))) "unhandled arch"
    None (March_jit.Jit_emit.target_of_triple "riscv64-unknown-linux-gnu");
  (try Sys.remove out with _ -> ())

(* ── ORC REPL-session regression ──────────────────────────────────────────

   Regression for the SIGSEGV filed as
   specs/progress/2026-08-24-orc-repl-segfault-fn-def-after-let-lambda.md:
   defining a second `fn` in a MARCH_JIT_BACKEND=orc REPL session killed the
   process (exit 139).

   Two stacked defects, both needed for a green run:
     1. every REPL `fn` fragment re-emitted the prev-slot loader
        `define ptr @<prior binding>()` with EXTERNAL linkage, colliding in
        ORC's single shared JITDylib with the real `define … @<fn>(…)` from
        the fragment that defined it ("duplicate definition of symbol");
     2. jit_orc_stubs.c double-freed the ThreadSafeModule on the add-module
        error path, so that recoverable error became a segfault.

   Driven as a SUBPROCESS on purpose: a regression whose failure mode is a
   SIGSEGV must not be able to take the test runner with it, and the crash
   only surfaces through the whole REPL path (stdlib prelude precompile,
   run_decl fn/let sequencing) rather than a single fragment.  The backend is
   forced through Repl_jit's existing startup selector by setting
   MARCH_JIT_BACKEND=orc in the child's environment — no test-only seam
   needed.

   Skips cleanly when libLLVM is absent (Jit_orc.available () = false), which
   is the normal state on a machine without `brew install llvm` /
   `apt-get install llvm-*`.  CI's macOS and Linux images do have it, so the
   test really runs there. *)

(* Session HOME for the child REPL processes.  Deliberately NOT the ambient
   HOME: dune's test rule pins HOME at %{project_root}/_build/jit_home, which
   expands to a RELATIVE path in CI whose parent does not exist from the test
   cwd (a non-recursive mkdir there ENOENTs), and an own tmp directory keeps
   the stdlib-precompile / JIT .so caches out of the developer's real
   ~/.cache.  Per-pid so concurrent test runners never share a half-written
   cache; created lazily once and shared by every session in this file, so
   only the first JIT-backed session pays the stdlib precompile. *)
let session_home = lazy (
  let dir = Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march_jit_test_home.%d" (Unix.getpid ())) in
  List.iter
    (fun d -> try Unix.mkdir d 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())
    [dir; Filename.concat dir ".cache"];
  dir)

let march_bin () =
  match Sys.getenv_opt "MARCH_BIN" with
  | Some p when Sys.file_exists p -> Some p
  | _ -> if Sys.file_exists "../bin/main.exe" then Some "../bin/main.exe" else None

(* Feed [lines] to the REPL on stdin with MARCH_JIT_BACKEND=[backend]; return
   (exit_code, combined_output). *)
let run_jit_repl ~backend bin lines =
  let tmp_in  = Filename.temp_file "march_jit_repl" ".txt" in
  let tmp_out = Filename.temp_file "march_jit_repl" ".out" in
  let oc = open_out tmp_in in
  List.iter (fun l -> output_string oc (l ^ "\n")) lines;
  close_out oc;
  let cmd =
    Printf.sprintf "HOME=%s MARCH_JIT_PRELUDE_SYNC=1 MARCH_JIT_BACKEND=%s %s < %s > %s 2>&1"
      (Filename.quote (Lazy.force session_home)) backend
      (Filename.quote bin) (Filename.quote tmp_in) (Filename.quote tmp_out) in
  let status = Sys.command cmd in
  let ic = open_in_bin tmp_out in
  let n = in_channel_length ic in
  let out = really_input_string ic n in
  close_in ic;
  (try Sys.remove tmp_in with _ -> ());
  (try Sys.remove tmp_out with _ -> ());
  (status, out)

let contains hay needle =
  let hl = String.length hay and nl = String.length needle in
  let rec go i = i + nl <= hl && (String.sub hay i nl = needle || go (i + 1)) in
  nl = 0 || go 0

let check_session ?(backend = "orc") name lines expected =
  if backend = "orc" && not (March_jit.Jit_orc.available ()) then
    (* libLLVM not installed — nothing to regress against.  (The clang
       backend needs no libLLVM, so only ORC sessions skip here.) *)
    Alcotest.(check pass) (name ^ " (skipped: no libLLVM)") () ()
  else
    match march_bin () with
    | None -> Alcotest.(check pass) (name ^ " (skipped: no main.exe)") () ()
    | Some bin ->
      let (code, out) = run_jit_repl ~backend bin lines in
      (* 139 = SIGSEGV, the exact failure this pins. *)
      Alcotest.(check int)
        (Printf.sprintf "%s: exit code (output: %s)" name out) 0 code;
      List.iter (fun e ->
        Alcotest.(check bool)
          (Printf.sprintf "%s: output contains %S (got: %s)" name e out)
          true (contains out e))
        expected

(* The minimal repro from the todo: fn, then a let-bound lambda, then fn. *)
let test_orc_fn_after_let_lambda () =
  check_session "orc fn-after-let-lambda"
    [ "fn fib(n) do if n < 2 do n else fib(n-1) + fib(n-2) end end";
      "let ys = List.map(List.range(1, 10), fn x -> x * 2)";
      "fn sq(x) do x * x end";
      "sq(12)";
      ":quit" ]
    [ "val fib = <fn>";
      "val ys = [2, 4, 6, 8, 10, 12, 14, 16, 18]";
      "val sq = <fn>";
      "= 144" ]

(* Lazy Int normalisation (specs/progress/2026-10-02-lazy-int63-
   normalisation.md): a fragment's Int result is a BARE register value and
   is normalised in [Llvm_repl.emit_store_to_slot] before the C side prints
   it or a later fragment reads it.  Both overflow sums would print as the
   raw 64-bit value (9223372036854775806 / -9223372036854775808) if that
   normalisation went missing.  The bare producer is int_wrapping_add: since
   2026-10-30 a plain `+` that overflows panics. *)
let test_orc_lazy_int_normalisation () =
  check_session "orc lazy int normalisation"
    [ "let mx = 4611686018427387903";
      "int_wrapping_add(mx, mx)";
      "let y = int_wrapping_add(int_wrapping_add(mx, mx), 2)";
      "y";
      "fn big(x) do int_wrapping_add(x, x) end";
      "big(mx) == -2";
      ":quit" ]
    [ "val mx = 4611686018427387903";
      "= -2";
      "val y = 0";
      "= 0";
      "val big = <fn>";
      "= true" ]

(* ocap phase 1: `println` returns `Result((), CapError)`; the REPL does not
   echo its `Ok(())` (it would follow every printed line), but still echoes a
   refusal and any other Result. *)
let test_repl_quiet_cap_ok () =
  check_session "repl quiet Ok(()) of a capability operation"
    [ "println(\"hi from println\")";
      "Ok(1)";
      ":quit" ]
    [ "hi from println"; "= Ok(1)" ];
  match march_bin () with
  | None -> ()
  | Some bin ->
    let (_, out) = run_jit_repl ~backend:"orc" bin [ "println(\"x\")"; ":quit" ] in
    Alcotest.(check bool) (Printf.sprintf "no Ok(()) echo (got: %s)" out) false
      (contains out "= Ok(())")

let test_repl_named_vault () =
  List.iter (fun backend ->
    check_session ~backend "repl keeps a named Vault's annotated type"
      [ "let vault : Vault(Int) = Authority.must(Vault.open(\"repl_type_probe\"))";
        "Vault.set(vault, \"key\", 724)";
        "Vault.get_or(Authority.must(Vault.open(\"repl_type_probe\")), \"key\", 0)";
        "let found : Option(Vault(Int)) = Authority.must(Vault.whereis(\"repl_type_probe\"))";
        "Option.is_some(found)";
        ":quit" ]
      ["= 724"; "= true"])
    ["orc"; "clang"]

(* The narrower control from the todo — two consecutive `fn` definitions.
   The todo believed this was healthy; it in fact crashed too, and it is the
   tightest form of the duplicate-symbol collision, so pin it directly. *)
let test_orc_two_consecutive_fns () =
  check_session "orc two consecutive fns"
    [ "fn f(x) do x + 1 end";
      "fn g(x) do x * 2 end";
      "g(3)";
      ":quit" ]
    [ "val f = <fn>"; "val g = <fn>"; "= 6" ]

(* ── fn calling a previously REPL-defined fn ──────────────────────────────

   Regression for the invalid-IR collision filed as the "Follow-up noticed,
   NOT fixed here" section of
   specs/progress/2026-08-24-orc-repl-segfault-fn-def-after-let-lambda.md:
   a `fn` fragment whose body CALLS a prior REPL binding emitted BOTH the
   prev-slot loader `define ptr @f()` and (via the unknown-function fallback
   in llvm_emit's EApp path) a `declare ptr @f(i64)` for the same symbol in
   one module — "invalid redefinition of function 'f'", after which the REPL
   reported "I cannot find `g`".  Broken identically under both backends, so
   pin both.  The call must route through the slot loader + closure dispatch
   (not a direct extern call) so it follows the slot's current contents. *)
let fn_calls_fn_session =
  [ "fn f(x) do x + 1 end";
    "fn g(x) do f(x) end";
    "g(41)";
    ":quit" ]
let fn_calls_fn_expected =
  [ "val f = <fn>"; "val g = <fn>"; "= 42" ]

let test_clang_fn_calls_prior_fn () =
  check_session ~backend:"clang" "clang fn calls prior fn"
    fn_calls_fn_session fn_calls_fn_expected

let test_orc_fn_calls_prior_fn () =
  check_session "orc fn calls prior fn"
    fn_calls_fn_session fn_calls_fn_expected

(* Same collision, let-bound-lambda flavor: the prior binding is a `let`
   holding a closure rather than a `fn`. *)
let fn_calls_let_lambda_session =
  [ "let h = fn x -> x + 5";
    "fn g2(x) do h(x) end";
    "g2(1)";
    ":quit" ]
let fn_calls_let_lambda_expected =
  [ "val g2 = <fn>"; "= 6" ]

let test_clang_fn_calls_let_lambda () =
  check_session ~backend:"clang" "clang fn calls let-bound lambda"
    fn_calls_let_lambda_session fn_calls_let_lambda_expected

let test_orc_fn_calls_let_lambda () =
  check_session "orc fn calls let-bound lambda"
    fn_calls_let_lambda_session fn_calls_let_lambda_expected

(* A zero-argument lambda bound with `let` and called: `f()` returned 0 and
   `h()` returned 1.  The binding's slot type comes from the typechecker,
   `Unit -> Int` = TFn([TUnit], Int), while the call passes no argument and
   the lambda's apply fn takes none.  [emit_callptr_closure] matched no arity,
   fell back to the fragment's own `()` return and emitted a void call.
   (specs/progress/2026-11-11-repl-zero-arg-closure-returns-zero.md) *)
let zero_arg_closure_session =
  [ "let f = fn -> 41 + 1";
    "f()";
    "let h = fn () -> \"hi\"";
    "h()";
    "let d = fn -> 2.5";
    "d()";
    ":quit" ]
let zero_arg_closure_expected =
  [ "val f = <fn>"; "= 42"; "val h = <fn>"; "= \"hi\""; "val d = <fn>"; "= 2.5" ]

let test_clang_zero_arg_closure () =
  check_session ~backend:"clang" "clang zero-arg let-bound closure"
    zero_arg_closure_session zero_arg_closure_expected

let test_orc_zero_arg_closure () =
  check_session "orc zero-arg let-bound closure"
    zero_arg_closure_session zero_arg_closure_expected

(* A curried named function from the precompiled stdlib passed as a value:
   `Map.int_cmp` is `fn int_cmp(a) do fn b -> a < b end`, one parameter
   returning a closure.  The fragment knew only its use-site type
   `Int -> Int -> Bool`, which [convert_ty] uncurries to two parameters, so
   its `$clo_wrap` trampoline called `@Map.int_cmp` with two arguments and
   returned the closure pointer as a Bool; the first comparison (a lookup
   hit) died with SIGBUS/SIGSEGV.  The compiled path builds the trampoline
   from the definition's signature; the REPL never registered it for
   precompiled functions.
   (specs/progress/2026-11-11-repl-map-named-comparator-crash.md) *)
let named_comparator_session =
  [ "let m = Map.insert(Map.empty(), 1, \"a\", Map.int_cmp)";
    "Map.get(m, 1, Map.int_cmp)";
    "let s = Map.insert(Map.empty(), \"k\", 2, Map.str_cmp)";
    "Map.get(s, \"k\", Map.str_cmp)";
    ":quit" ]
(* A compiled `let`'s value is no longer re-evaluated by the interpreter
   (its effects would run twice), and the JIT's heap printer reads only the
   standard data types reliably, so a Map binding shows its type. *)
let named_comparator_expected =
  [ "val m = <Map(Int, String)>"; "= Some(\"a\")";
    "val s = <Map(String, Int)>"; "= Some(2)" ]

let test_clang_named_comparator () =
  check_session ~backend:"clang" "clang curried stdlib fn as a value"
    named_comparator_session named_comparator_expected

let test_orc_named_comparator () =
  check_session "orc curried stdlib fn as a value"
    named_comparator_session named_comparator_expected

(* ── REPL session subprocess harness ──────────────────────────────────
   Runs the real `march` binary end-to-end with a scripted stdin session.
   A subprocess (rather than in-process Repl_jit calls) for two reasons:
   a backend crash (SIGSEGV) fails the one test instead of taking down the
   whole runner, and MARCH_JIT_BACKEND / MARCH_REPL_INTERP are read once at
   module init, so they can only differ per-PROCESS, not per-test.
   The session HOME is a directory this file creates itself rather than the
   ambient one: the REPL fatals on startup if $HOME/.cache cannot be created
   (so it cannot inherit a HOME that does not exist — dune's action pins one
   under _build that nothing creates), and an own directory keeps the stdlib
   precompile / JIT .so caches out of the developer's real ~/.cache. It is
   created once and shared by every session here, so only the first
   JIT-backed session pays the stdlib precompile. *)

let main_exe =
  Filename.concat (Filename.dirname Sys.executable_name) "../bin/main.exe"

(* [session_home] (defined with the check_session harness above) is shared by
   both harnesses in this file — per-pid, so concurrent test runners never
   share a half-written cache. *)

let clang_available () =
  Sys.command "clang --version >/dev/null 2>&1" = 0

let contains ~needle hay =
  let nl = String.length needle and hl = String.length hay in
  let rec scan i = i + nl <= hl && (String.sub hay i nl = needle || scan (i + 1)) in
  nl = 0 || scan 0

(** Pipe [lines] into the REPL under [env_prefix] (e.g. "MARCH_JIT_BACKEND=orc"),
    returning (combined stdout+stderr, exit code; signals map to 128+n). *)
let run_repl_session ?(args = "") ~env_prefix (lines : string list) : string * int =
  let input = Filename.temp_file "march_repl_session" ".txt" in
  let oc = open_out input in
  List.iter (fun l -> output_string oc l; output_char oc '\n') lines;
  close_out oc;
  (* MARCH_JIT_PRELUDE_SYNC=1: the shared session HOME's prelude cache is
     built before the first session starts, as the cross-process prelude
     test expects; the tiered default has its own test below. *)
  let cmd = Printf.sprintf "HOME=%s MARCH_JIT_PRELUDE_SYNC=1 %s %s %s < %s 2>&1"
      (Filename.quote (Lazy.force session_home))
      env_prefix (Filename.quote main_exe) args (Filename.quote input) in
  let ic = Unix.open_process_in cmd in
  let buf = Buffer.create 1024 in
  (try
     while true do Buffer.add_channel buf ic 1 done
   with End_of_file -> ());
  let status = Unix.close_process_in ic in
  (try Sys.remove input with _ -> ());
  let code = match status with
    | Unix.WEXITED n -> n
    | Unix.WSIGNALED n | Unix.WSTOPPED n -> 128 + n
  in
  (Buffer.contents buf, code)

(* ── modules typed at the prompt or imported ───────────────────────────
   A compiled fragment only declares functions an earlier fragment compiled,
   and a `mod` typed at the prompt (or pulled in by `import`) was evaluated by
   the interpreter alone, so calling one of its functions from a later
   expression failed with Llvm_calls.Unknown_callee under both JIT backends.
   A module fn named like an interface method (`show`) was also dispatched to
   the interface (`Show$Int.show`) instead of the module's own fn.
   Scroll notebooks hit both: a helper module in one cell, used in the next. *)

let module_session =
  [ "mod Util do";
    "  needs IO.Console";
    "  fn inc(x : Int) : Int do x + 1 end";
    "  fn show(x : Int) : Unit do";
    "    let _ = IO.write(\"Util.show \" ++ to_string(x) ++ \"\\n\")";
    "    ()";
    "  end";
    "end";
    "Util.inc(41)";
    "Util.show(7)" ]

let check_module_session ~label (out, code) =
  Alcotest.(check int) (label ^ ": REPL exit code") 0 code;
  if contains ~needle:"Unknown_callee" out then
    Alcotest.failf "%s: a module fn was an unknown callee:\n%s" label out;
  if not (contains ~needle:"42" out) then
    Alcotest.failf "%s: expected Util.inc(41) = 42, got:\n%s" label out;
  if not (contains ~needle:"Util.show 7" out) then
    Alcotest.failf "%s: expected the module's own show, got:\n%s" label out

(* specs/progress/2026-12-16-repl-module-call-unknown-callee.md: the same,
   for a prompt module with `needs` lines whose fn calls a capability
   operation (`File.read`). *)
let test_repl_typed_module_needs_clang () =
  if clang_available () then begin
    let (out, code) = run_repl_session ~env_prefix:"MARCH_REPL_INTERP=0"
        [ "mod Dep do"; "  needs IO.Console"; "  needs IO.FileRead";
          "  fn slurp(p : String) : String do";
          "    match File.read(p) do";
          "      Ok(Ok(s)) -> s";
          "      _ -> \"none\"";
          "    end";
          "  end";
          "end";
          "Dep.slurp(\"/nonexistent-march-repl-probe\")" ] in
    Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
    if contains ~needle:"Unknown_callee" out || not (contains ~needle:"= \"none\"" out) then
      Alcotest.failf "expected Dep.slurp to answer \"none\", got:\n%s" out
  end

let test_repl_typed_module_clang () =
  if clang_available () then
    check_module_session ~label:"clang backend" (run_repl_session ~env_prefix:"" module_session)

let test_repl_typed_module_orc () =
  if clang_available () && March_jit.Jit_orc.available () then
    check_module_session ~label:"ORC backend"
      (run_repl_session ~env_prefix:"MARCH_JIT_BACKEND=orc" module_session)

let test_repl_typed_module_interp () =
  check_module_session ~label:"interpreter"
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" module_session)

(* The same module, but found on MARCH_LIB_PATH by `import`. *)
let test_repl_imported_module_clang () =
  if clang_available () then begin
    let dir = Filename.temp_dir "march_repl_import" "" in
    let oc = open_out (Filename.concat dir "util_mod.march") in
    output_string oc (String.concat "\n"
      ([ "mod UtilMod do" ] @ List.tl (List.filteri (fun i _ -> i < 8) module_session)) ^ "\n");
    close_out oc;
    let session = [ "import UtilMod"; "UtilMod.inc(41)"; "UtilMod.show(7)" ] in
    let (out, code) =
      run_repl_session ~env_prefix:("MARCH_LIB_PATH=" ^ Filename.quote dir) session in
    Alcotest.(check int) "imported module: REPL exit code" 0 code;
    if contains ~needle:"Unknown_callee" out
       || not (contains ~needle:"42" out) || not (contains ~needle:"Util.show 7" out) then
      Alcotest.failf "imported module: expected 42 and the module's show, got:\n%s" out
  end

(* ── a let's right-hand side runs once ─────────────────────────────────
   Under the JIT a simple `let` was compiled and run (run_decl) and then
   evaluated again by the interpreter for display, so any effect in it ran
   twice: `let x = println("a")` printed "a" twice, and a Scroll control built
   in a `let` was shown twice. *)

let let_once_session =
  [ "let r = println(\"ran-the-let\")"; "let n = 41 + 1"; "n" ]

let count_occurrences ~needle hay =
  let nl = String.length needle and hl = String.length hay in
  let rec go i acc =
    if i + nl > hl then acc
    else if String.sub hay i nl = needle then go (i + nl) (acc + 1)
    else go (i + 1) acc in
  go 0 0

let check_let_once ~label (out, code) =
  Alcotest.(check int) (label ^ ": REPL exit code") 0 code;
  Alcotest.(check int) (label ^ ": the let's print ran once (output: " ^ out ^ ")") 1
    (count_occurrences ~needle:"ran-the-let" out);
  if not (contains ~needle:"42" out) then
    Alcotest.failf "%s: expected the bound value 42, got:\n%s" label out

let test_repl_let_once_clang () =
  if clang_available () then
    check_let_once ~label:"clang backend" (run_repl_session ~env_prefix:"" let_once_session)

let test_repl_let_once_orc () =
  if clang_available () && March_jit.Jit_orc.available () then
    check_let_once ~label:"ORC backend"
      (run_repl_session ~env_prefix:"MARCH_JIT_BACKEND=orc" let_once_session)

let test_repl_let_once_interp () =
  check_let_once ~label:"interpreter"
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" let_once_session)

(* ── a record whose fields are known only at run time ──────────────────
   A field read from one is an erased word.  The prompt printed it as it was:
   `r.b` gave 15 for 7, and a String its address.  An update's field type also
   has to survive from one input to the next, since each is its own module. *)

let unknown_record_session =
  [ "let r = record_from_list([(\"a\", 1), (\"b\", 7), (\"c\", 9)])";
    "let s = { r with b: 55 }"; "s.b"; "s.a * 1000 + r.b"; "r.c + 300"; "r.b";
    "let t = record_from_list([(\"m\", \"y\" ++ \"2\"), (\"n\", \"x\" ++ \"1\")])";
    "let u = { t with n: \"new\" ++ \"er\" }"; "u.n"; "u.m";
    "let f = record_put(r, \"f\", 2.5)"; "{ f with f: 3.5 }.f +. f.f" ]

let check_unknown_record ~label (out, code) =
  Alcotest.(check int) (label ^ ": REPL exit code") 0 code;
  List.iter (fun needle ->
      if not (contains ~needle:(needle ^ "\n") out) then
        Alcotest.failf "%s: expected %S, got:\n%s" label needle out)
    [ "= 55"; "= 1007"; "= 309"; "= 7"; "= \"newer\""; "= \"y2\""; "= 6" ]

let test_repl_unknown_record_clang () =
  if clang_available () then
    check_unknown_record ~label:"clang backend"
      (run_repl_session ~env_prefix:"" unknown_record_session)

let test_repl_unknown_record_orc () =
  if clang_available () && March_jit.Jit_orc.available () then
    check_unknown_record ~label:"ORC backend"
      (run_repl_session ~env_prefix:"MARCH_JIT_BACKEND=orc" unknown_record_session)

(* ── tiered prelude on a cold start ────────────────────────────────────
   With no cached stdlib prelude, a session compiles an unoptimized prelude
   for itself and leaves an optimized one building in the background; the
   next session finds that one in the cache.  Own HOME, so the cache starts
   empty. *)
let test_repl_tiered_prelude () =
  if not (clang_available ()) then ()
  else begin
    let home = Filename.temp_dir "march_tiered_home" "" in
    let run () =
      let input = Filename.temp_file "march_tiered" ".txt" in
      let oc = open_out input in
      output_string oc "List.length([1, 2, 3])\n";
      close_out oc;
      let cmd = Printf.sprintf "HOME=%s %s < %s 2>&1"
          (Filename.quote home) (Filename.quote main_exe) (Filename.quote input) in
      let ic = Unix.open_process_in cmd in
      let out = In_channel.input_all ic in
      ignore (Unix.close_process_in ic);
      (try Sys.remove input with _ -> ());
      out in
    let cache = Filename.concat home ".cache/march" in
    let prelude_so () =
      (try Sys.readdir cache with Sys_error _ -> [||]) |> Array.to_list
      |> List.exists (fun f ->
          String.length f > 14 && String.sub f 0 14 = "stdlib_prelude"
          && Filename.check_suffix f ".so") in
    let cold = run () in
    if not (contains ~needle:"= 3" cold) then
      Alcotest.failf "cold tiered session did not evaluate:\n%s" cold;
    (* The optimized build is detached; give it a few minutes. *)
    let deadline = Unix.time () +. 300. in
    while not (prelude_so ()) && Unix.time () < deadline do Unix.sleepf 1.0 done;
    Alcotest.(check bool) "the optimized prelude reached the cache" true (prelude_so ());
    let warm = run () in
    if not (contains ~needle:"= 3" warm) then
      Alcotest.failf "warm session did not evaluate:\n%s" warm;
    ignore (Sys.command ("rm -rf " ^ Filename.quote home))
  end

(* ── a module's own externs, and the stdlib's constructors, under the JIT ──
   A module compiled into the JIT dylib was emitted without its `extern`
   declarations (each C function was an unknown callee), the FFI shim
   holding them was never loaded for compiled fragments, and the module was
   emitted with only its own types, so its code numbered a stdlib type's
   constructors differently from the precompiled prelude that built the
   values (a JsonStream `EvObjStart` never matched).  March ML's Chronos
   forecaster, imported in a notebook, hit all three. *)

let ffi_f32_c = {|#include "march_ffi.h"
march_value repl_test_f32_double(march_value xs) {
    march_f32_slice input = march_f32_arr_borrow(xs);
    float *output;
    march_value ys = march_f32_arr_alloc(input.len, &output);
    for (int64_t i = 0; i < input.len; ++i) output[i] = 2.0f * input.ptr[i];
    return ys;
}
|}

let test_repl_module_extern_clang () =
  if clang_available () then begin
    let c = Filename.temp_file "repl_ffi_f32" ".c" in
    let oc = open_out c in
    output_string oc ffi_f32_c;
    close_out oc;
    let session = [
      "mod F32 do";
      "  needs Ffi";
      "  needs IO.Foreign";
      "  extern \"repl_f32\" : Cap(Ffi) do";
      "    blocking fn twice(xs: NativeF32Arr): NativeF32Arr = \"repl_test_f32_double\"";
      "  end";
      "  fn second_doubled(x: Float): Float do";
      "    NativeArray.get_f32(twice(NativeArray.make_f32(3, x)), 1)";
      "  end";
      "end";
      "F32.second_doubled(1.25)" ] in
    let (out, code) =
      run_repl_session ~args:("--ffi-c " ^ Filename.quote c) ~env_prefix:"" session in
    (try Sys.remove c with _ -> ());
    Alcotest.(check int) "module extern: REPL exit code" 0 code;
    if contains ~needle:"Unknown_callee" out || not (contains ~needle:"2.5" out) then
      Alcotest.failf "module extern: expected F32.second_doubled(1.25) = 2.5, got:\n%s" out
  end

(* A type sharing a short name with a stdlib type (`Chart`, as `Plot.Chart`)
   made the stdlib type "colliding" from then on, renumbering its and later
   stdlib types' constructors in every new fragment, while the precompiled
   prelude kept the old numbers: after `mod UserCharts` below, a JsonStream
   `EvObjStart` built by the prelude no longer matched.  The session's
   collision set is now fixed when the prelude loads. *)
let test_repl_colliding_type_keeps_stdlib_tags_clang () =
  if clang_available () then begin
    let session = [
      "mod UserCharts do";
      "  type Chart = Chart(Int, Int)";
      "  fn area(c: Chart): Int do match c do Chart(w, h) -> w * h end end";
      "end";
      "mod Probe do";
      "  fn first(s: String): String do";
      "    match JsonStream.feed(JsonStream.start(), s) do";
      "      Ok((Cons(JsonStream.EvObjStart, _), _)) -> \"object-start\"";
      "      _ -> \"something-else\"";
      "    end";
      "  end";
      "end";
      "Probe.first(\"{}\")";
      "UserCharts.area(UserCharts.Chart(6, 7))" ] in
    let (out, code) = run_repl_session ~env_prefix:"" session in
    Alcotest.(check int) "colliding type: REPL exit code" 0 code;
    if not (contains ~needle:"object-start" out) || not (contains ~needle:"42" out) then
      Alcotest.failf "colliding type: expected object-start and 42, got:\n%s" out
  end

(* MARCH_REPL_INTERP=0 means the JIT: it used to select the interpreter (any
   value did), which cannot pass FP32 arrays to C. *)
let test_repl_interp_zero_is_jit () =
  if clang_available () then begin
    let c = Filename.temp_file "repl_ffi_f32" ".c" in
    let oc = open_out c in
    output_string oc ffi_f32_c;
    close_out oc;
    let session = [
      "mod F32 do";
      "  needs Ffi";
      "  needs IO.Foreign";
      "  extern \"repl_f32\" : Cap(Ffi) do";
      "    blocking fn twice(xs: NativeF32Arr): NativeF32Arr = \"repl_test_f32_double\"";
      "  end";
      "  fn second_doubled(x: Float): Float do";
      "    NativeArray.get_f32(twice(NativeArray.make_f32(3, x)), 1)";
      "  end";
      "end";
      "F32.second_doubled(1.25)" ] in
    let (out, code) =
      run_repl_session ~args:("--ffi-c " ^ Filename.quote c) ~env_prefix:"MARCH_REPL_INTERP=0" session in
    (try Sys.remove c with _ -> ());
    Alcotest.(check int) "MARCH_REPL_INTERP=0: REPL exit code" 0 code;
    if not (contains ~needle:"2.5" out) then
      Alcotest.failf "MARCH_REPL_INTERP=0 should run compiled (FP32 FFI), got:\n%s" out
  end

let test_repl_module_stdlib_ctor_clang () =
  if clang_available () then begin
    let session = [
      "mod Probe do";
      "  fn first(s: String): String do";
      "    match JsonStream.feed(JsonStream.start(), s) do";
      "      Ok((Cons(JsonStream.EvObjStart, _), _)) -> \"object-start\"";
      "      _ -> \"something-else\"";
      "    end";
      "  end";
      "end";
      "Probe.first(\"{}\")" ] in
    let (out, code) = run_repl_session ~env_prefix:"" session in
    Alcotest.(check int) "stdlib ctor: REPL exit code" 0 code;
    if not (contains ~needle:"object-start" out) then
      Alcotest.failf "stdlib ctor: a module's match on a prelude-built EvObjStart failed:\n%s" out
  end

(* ── fn redefinition sessions ────────────────────────────────────────
   Redefining a REPL `fn` must take effect (Elixir-style rebinding, matching
   interpreter mode).  The JIT's run_decl used to skip ANY already-compiled
   bind_name (a guard meant only for :reset scroll-replay), silently keeping
   the first definition: f(1) = 2 instead of 101. *)

let redefinition_session =
  [ "fn f(x) do x + 1 end";
    "fn f(x) do x + 100 end";
    "f(1)" ]

let check_redefinition ~label (out, code) =
  Alcotest.(check int) (label ^ ": REPL exit code") 0 code;
  if not (contains ~needle:"= 101" out) then
    Alcotest.failf
      "%s: expected redefined f(1) = 101 in session output, got:\n%s"
      label out

let test_repl_session_fn_redefinition_clang () =
  if not (clang_available ()) then ()  (* skip: no clang on PATH *)
  else
    check_redefinition ~label:"clang backend"
      (run_repl_session ~env_prefix:"" redefinition_session)

let test_repl_session_fn_redefinition_orc () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    let (out, code) =
      run_repl_session ~env_prefix:"MARCH_JIT_BACKEND=orc" redefinition_session in
    (* No libLLVM on this machine: the ORC backend can't start at all. *)
    if contains ~needle:"libLLVM not found" out then ()
    else check_redefinition ~label:"orc backend" (out, code)
  end

let test_repl_session_fn_redefinition_interp () =
  check_redefinition ~label:"interpreter mode"
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" redefinition_session)

(* Run [k] with fresh temp dirs named by [prefixes], removed afterwards. *)
let with_temp_dirs (prefixes : string list) (k : string list -> unit) : unit =
  let dirs = List.map (fun p -> Filename.temp_dir p "") prefixes in
  Fun.protect
    ~finally:(fun () ->
        List.iter (fun d -> ignore (Sys.command ("rm -rf " ^ Filename.quote d))) dirs)
    (fun () -> k dirs)

(* ── A preloaded file reaches MARCH_LIB_PATH modules ──────────────────
   `march repl FILE` preloads FILE (as forge interactive and the cap
   conformance suite's REPL mode do).  Its imports used to be resolved with
   library auto-discovery off, so a module the file names only by a
   qualified call (`Libmod.hello()`), found on MARCH_LIB_PATH by every batch
   build, was "Unknown module" at the REPL.  The library and the preloaded
   file sit in two unrelated temp dirs, so only MARCH_LIB_PATH can supply
   the module. *)

(* `march repl FILE` with two functions that call each other: the preload
   checked each declaration alone, so each was `unbound_variable` and neither
   could be called. They are now loaded together as one module, imported, so
   both answer unqualified and qualified, in both engines.
   specs/progress/2026-12-15-repl-preload-mutual-recursion-unbound.md *)
let test_repl_preload_mutual_recursion engine () =
  with_temp_dirs [ "march_repl_mutual" ] @@ fun dirs ->
  let dir = List.hd dirs in
  let entry = Filename.concat dir "mr.march" in
  let oc = open_out entry in
  output_string oc
    "mod MR do\n\
    \  needs IO.Console\n\
    \  fn ev(n : Int) : Bool do if n == 0 do true else od(n - 1) end end\n\
    \  fn od(n : Int) : Bool do if n == 0 do false else ev(n - 1) end end\n\
     end\n";
  close_out oc;
  let (out, code) =
    run_repl_session ~args:("repl " ^ Filename.quote entry)
      ~env_prefix:("MARCH_REPL_INTERP=" ^ engine)
      [ "ev(10)"; "od(3)"; "MR.ev(3)" ] in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  if contains ~needle:"cannot find" out || contains ~needle:"Unknown_callee" out then
    Alcotest.failf "the preloaded functions were not callable:\n%s" out;
  let count needle =
    let n = ref 0 and i = ref 0 and nl = String.length needle in
    while !i + nl <= String.length out do
      if String.sub out !i nl = needle then (incr n; i := !i + nl) else incr i
    done; !n in
  if count "= true" < 2 || count "= false" < 1 then
    Alcotest.failf "expected ev(10) = true, od(3) = true, MR.ev(3) = false, got:\n%s" out

let test_repl_preload_lib_path_interp () =
  with_temp_dirs [ "march_repl_lib"; "march_repl_app" ] @@ fun dirs ->
  let lib = List.nth dirs 0 and app = List.nth dirs 1 in
  let write path s = let oc = open_out path in output_string oc s; close_out oc in
  write (Filename.concat lib "libmod.march")
    "mod Libmod do\n  fn hello() : String do \"hi from the lib path\" end\nend\n";
  let entry = Filename.concat app "pre.march" in
  write entry "mod Pre do\n  fn go() : String do Libmod.hello() end\nend\n";
  let (out, code) =
    run_repl_session ~args:("repl " ^ Filename.quote entry)
      ~env_prefix:("MARCH_REPL_INTERP=1 MARCH_LIB_PATH=" ^ Filename.quote lib)
      [ "go()"; "Libmod.hello()" ] in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  if contains ~needle:"Unknown module" out || contains ~needle:"cannot find" out then
    Alcotest.failf "the preloaded file could not reach Libmod:\n%s" out;
  let n = ref 0 and i = ref 0 in
  let needle = "\"hi from the lib path\"" in
  let nl = String.length needle in
  while !i + nl <= String.length out do
    if String.sub out !i nl = needle then (incr n; i := !i + nl) else incr i
  done;
  if !n < 2 then
    Alcotest.failf "expected both inputs to answer %s, got:\n%s" needle out

(* The same preload, through the default engine (the JIT).  A preloaded
   file's top-level fns went to the interpreter only, so the first prompt
   line calling one, even a one-line `twice`, was
   `Llvm_calls.Unknown_callee` (specs/todos/2026-11-17-repl-jit-runs-no-
   conformance-fixture.md, first item).  [main] is preloaded too and callable;
   [go] reaches a MARCH_LIB_PATH module. *)
let test_repl_preload_fns_jit () =
  with_temp_dirs [ "march_repl_lib"; "march_repl_app" ] @@ fun dirs ->
  let lib = List.nth dirs 0 and app = List.nth dirs 1 in
  let write path s = let oc = open_out path in output_string oc s; close_out oc in
  write (Filename.concat lib "libmod.march")
    "mod Libmod do\n  fn hello() : String do \"hi from the lib path\" end\nend\n";
  let entry = Filename.concat app "pre.march" in
  write entry
    "mod Pre do\n  needs IO.Console\n\n  fn twice(n : Int) : Int do n * 2 end\n\n  \
     fn go() : String do Libmod.hello() end\n\n  \
     fn main() do\n    println(int_to_string(twice(21)))\n  end\nend\n";
  let (out, code) =
    run_repl_session ~args:("repl " ^ Filename.quote entry)
      ~env_prefix:("MARCH_LIB_PATH=" ^ Filename.quote lib)
      [ "twice(3)"; "go()"; "main()" ] in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %S in the JIT session, got:\n%s" needle out)
    [ "= 6"; "= \"hi from the lib path\""; "42" ];
  List.iter (fun needle ->
      if contains ~needle out then
        Alcotest.failf "unexpected %S in the JIT session:\n%s" needle out)
    [ "Unknown_callee"; "not a function in scope"; "error" ]

(* An interface and its impls in a preloaded file: the preload registered
   the file's fns and modules with the JIT but not its impls, so a prompt
   line calling a method was `Llvm_calls.Unknown_callee`.  A default method,
   a written one, a Float result and a call to a fn of the file.
   specs/progress/2026-12-16-jit-repl-loaded-interface-method-unknown-callee.md *)
let test_repl_preload_impl_jit () =
  with_temp_dirs [ "march_repl_impl" ] @@ fun dirs ->
  let entry = Filename.concat (List.hd dirs) "same.march" in
  let oc = open_out entry in
  output_string oc
    "mod Same do\n\
    \  needs IO.Console\n\
    \  interface Hi(a) do\n\
    \    fn hi : a -> String do\n\
    \      fn _x -> \"default hi\"\n\
    \    end\n\
    \    fn area : a -> Float\n\
    \  end\n\
    \  type Mine = Mine(Int)\n\
    \  type Sq = Sq(Float, Int)\n\
    \  fn helper(n : Int) : Int do n * 3 end\n\
    \  impl Hi(Mine) do\n\
    \    fn area(m) do\n\
    \      match m do\n\
    \        Mine(n) -> int_to_float(helper(n)) *. 1.5 +. 0.25\n\
    \      end\n\
    \    end\n\
    \  end\n\
    \  impl Hi(Sq) do\n\
    \    fn hi(s) do\n\
    \      match s do\n\
    \        Sq(f, n) -> \"sq \" ++ float_to_string(f *. 2.0) ++ \" \" ++ int_to_string(n + 1)\n\
    \      end\n\
    \    end\n\
    \    fn area(s) do\n\
    \      match s do\n\
    \        Sq(f, _) -> f *. f\n\
    \      end\n\
    \    end\n\
    \  end\n\
    \  fn main() do println(hi(Mine(1))) end\n\
     end\n";
  close_out oc;
  let (out, code) =
    run_repl_session ~args:("repl " ^ Filename.quote entry) ~env_prefix:"MARCH_REPL_INTERP=0"
      [ "hi(Mine(1))"; "area(Mine(2))"; "hi(Sq(1.25, 4))"; "area(Sq(1.5, 0))"; "hi(Mine(7))" ] in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %S in the JIT session, got:\n%s" needle out)
    [ "= \"default hi\""; "= 9.25"; "= \"sq 2.5 5\""; "= 2.25" ];
  List.iter (fun needle ->
      if contains ~needle out then
        Alcotest.failf "unexpected %S in the JIT session:\n%s" needle out)
    [ "Unknown_callee"; "Ambiguous_iface_call"; "not a function in scope"; "error" ]

(* Session lines typed at the JIT prompt: every [want] appears in the
   output, and no error does. *)
let check_jit_session ~what lines want =
  let (out, code) = run_repl_session ~env_prefix:"" lines in
  Alcotest.(check int) (what ^ ": REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "%s: expected %S in the JIT session, got:\n%s" what needle out)
    want;
  List.iter (fun needle ->
      if contains ~needle out then
        Alcotest.failf "%s: unexpected %S in the JIT session:\n%s" what needle out)
    [ "Unknown_callee"; "not a function in scope"; "error"; "SYNTAX"; "no compiled body" ]

let foo_mod = [ "mod Foo do"; "  fn twice(x : Int) : Int do x * 2 end"; "end" ]

(* `use Foo.{twice}` at the prompt typechecked, but the JIT then lowered the
   bare `twice` without the import: an unknown callee. *)
let test_repl_use_names_jit () =
  check_jit_session ~what:"use Foo.{twice}"
    (foo_mod @ [ "use Foo.{twice}"; "twice(5)" ]) [ "= 10" ]

(* `use Foo.*` ended in `*`, so the REPL read it as an unfinished
   multiplication and swallowed the next line. *)
let test_repl_use_all_jit () =
  check_jit_session ~what:"use Foo.*"
    (foo_mod @ [ "use Foo.*"; "twice(6)"; "40 + 2" ]) [ "= 12"; "= 42" ]

(* `use Json.*` at the prompt binds the bare `to_string` to `Json.to_string`,
   as the typechecker and the interpreter do; the JIT kept calling the
   builtin and printed `Number(1.5)`.  Interpolation still calls the builtin.
   specs/progress/2026-12-20-glob-imported-to-string-bare-call-compiled-builtin.md *)
let test_repl_use_all_builtin_name_jit () =
  check_jit_session ~what:"use Json.* then to_string"
    [ "use Json.*"; "to_string(Number(1.5))"; "\"${Number(2.0)}\"" ]
    [ "= \"1.5\""; "= \"Number(2.)\"" ]

(* A name bound at the prompt after a `use` that brought it in is the new one:
   the import kept winning, so `pick(0)` ran the module's fn and `other + 1`
   added 1 to a function.  A module's own `use` beats the prompt's.
   specs/progress/2026-12-21-later-glob-import-first-wins-compiled.md *)
let test_repl_use_then_bind_jit () =
  check_jit_session ~what:"use, then rebind the name"
    [ "mod PromptA do"; "  fn pick(_x : Int) : Int do 11 end"; "end";
      "mod PromptB do"; "  fn pick(_x : Int) : Int do 22 end";
      "  fn other(_x : Int) : Int do 0 end"; "end";
      "use PromptA.*"; "use PromptB.*"; "pick(0) + 100";
      "mod PromptC do"; "  use PromptA.*"; "  fn r() : Int do pick(0) + 200 end"; "end"; "PromptC.r()";
      "fn pick(_x : Int) : Int do 33 end"; "pick(0) + 300";
      "let other = 5"; "other + 400" ]
    [ "= 122"; "= 211"; "= 333"; "= 405" ]

(* A generic fn declared at the prompt had no compiled body: the JIT
   compiles a fragment's fns only at the types that fragment uses, and a
   declaration alone uses none. *)
let test_repl_poly_fn_jit () =
  check_jit_session ~what:"generic prompt fn"
    [ "fn idf(x) do x end"; "idf(3)"; "idf(\"a\")" ] [ "= 3"; "= \"a\"" ]

(* specs/progress/2026-11-11-repl-nested-fn-decl-jit-error-hd.md: a fn
   with a local helper `fn go`, declared at the prompt, failed with "jit
   error: hd" and later "no compiled body". Fixed with the generic-fn case
   above (an unannotated `len2` is generic). *)
let test_repl_nested_local_fn_jit () =
  check_jit_session ~what:"prompt fn with a local fn"
    [ "fn len2(xs) do"; "  fn go(ys, acc) do"; "    match ys do";
      "      Nil -> acc"; "      Cons(_, t) -> go(t, acc + 1)"; "    end";
      "  end"; "  go(xs, 0)"; "end"; "len2([1, 2, 3])" ]
    [ "val len2 = <fn>"; "= 3" ]

(* A RingBuf element whose Option is boxed at the call site (a Float, an
   Option(Int) None) read at the JIT prompt: compiled code asks
   `ring_buf_has` before the reader and boxes the answer from it
   ([emit_ring_buf_read]), an extern that must resolve against the runtime
   the JIT links, declared once per fragment.  A RingBuf is linear, so it
   cannot be a prompt `let`: each fragment builds its own through fns of
   earlier fragments.  Also the first test of a zero-argument prompt fn
   called from two fragments (`none_buf`), which crashed: see the next case.
   specs/progress/2026-12-18-ringbuf-repl-jit-untested.md *)
let ringbuf_prompt_lines =
  [ "fn first_of(rb : RingBuf(a)) : Option(a) do";
    "  match ring_buf_get(rb, 0) do";
    "    (x, r) ->";
    "      ring_buf_drop(r)";
    "      x";
    "  end";
    "end";
    "fn pop_twice(rb : RingBuf(a)) : (Option(a), Option(a)) do";
    "  match ring_buf_pop(rb) do";
    "    (x, r) ->";
    "      match ring_buf_pop(r) do";
    "        (y, r2) ->";
    "          ring_buf_drop(r2)";
    "          (x, y)";
    "      end";
    "  end";
    "end";
    "fn none_buf() : RingBuf(Option(Int)) do ring_buf_push(ring_buf_make(4), None) end";
    "first_of(ring_buf_push(ring_buf_make(4), 2.5))";
    "pop_twice(ring_buf_push(ring_buf_make(4), 2.5))";
    "first_of(none_buf())";
    "pop_twice(none_buf())" ]

let ringbuf_prompt_want =
  [ "= Some(2.5)"; "= (Some(2.5), None)"; "= Some(None)"; "= (Some(None), None)" ]

let test_repl_ringbuf_jit () =
  check_jit_session ~what:"RingBuf at the prompt" ringbuf_prompt_lines ringbuf_prompt_want

let test_repl_ringbuf_interp () =
  let (out, code) = run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" ringbuf_prompt_lines in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %S in the interpreter session, got:\n%s" needle out)
    ringbuf_prompt_want

(* A zero-argument fn declared at the prompt, called from several later
   fragments and from a fn: its call reaches the emitter as a direct call of
   the slot's closure, whose apply wrapper releases the closure, and nothing
   took a reference for it, so the second call ran through freed memory
   (SIGSEGV, the REPL gone). *)
let test_repl_zero_arg_fn_jit () =
  check_jit_session ~what:"zero-argument prompt fn"
    [ "fn k() : Int do 5 end"; "k()"; "k()"; "fn g() : Int do k() + k() end";
      "g()"; "g()"; "k()" ]
    [ "= 5"; "= 10" ]

(* An impl typed at the prompt: the prompt evaluated it in the interpreter
   only, so the JIT's `show(Mine(2))` took the structural fallback.
   specs/progress/2026-12-16-jit-repl-impl-in-module-or-at-prompt.md *)
let test_repl_prompt_impl_jit () =
  check_jit_session ~what:"impl at the prompt"
    [ "type Mine = Mine(Int)";
      "impl Show(Mine) do fn show(_m) do \"MINE\" end end";
      "show(Mine(2))" ]
    [ "= \"MINE\"" ]

(* A `derive` line typed at the prompt was accepted and did nothing: only
   [Desugar.desugar_module] expanded it, and the prompt desugars one
   declaration at a time.
   specs/progress/2026-12-21-repl-toplevel-derive-ignored.md *)
let derive_session =
  [ "type B = B(Int, Int)";
    "derive Eq, Ord, Show, Hash, Json for B";
    "\"cmp \" ++ int_to_string(compare(B(2, 6), B(1, 5)))";
    "\"show \" ++ show(B(1, 2))";
    "if hash(B(1, 2)) == hash(B(1, 2)) do \"hash same\" else \"hash differs\" end";
    "if B(1, 2) == B(1, 3) do \"eq wrong\" else \"eq right\" end";
    "Json.to_string(to_json(B(1, 2)))";
    (* A generic type. *)
    "type Opt(a) = No | Yes(a)";
    "derive Show for Opt";
    "\"opt \" ++ show(Yes(3))";
    (* A record is structural in the fragment that passes it: the JIT found no
       impl of the type an earlier line declared. *)
    "type Rec = { a : Int, b : Int }";
    "derive Ord, Show for Rec";
    "\"rec cmp \" ++ int_to_string(compare({ a: 1, b: 2 }, { a: 1, b: 3 }))";
    "\"rec \" ++ show({ a: 1, b: 2 })";
    (* `satisfy` had the same gap. *)
    "interface Hi(a) do fn hi : a -> String end";
    "fn hi(_b : B) : String do \"satisfied\" end";
    "satisfy Hi for B";
    "hi(B(1, 2))" ]

let derive_session_want =
  [ "= \"cmp 1\""; "= \"show B(1, 2)\""; "= \"hash same\""; "= \"eq right\"";
    "\\\"tag\\\":\\\"B\\\""; "= \"opt Yes(3)\"";
    "= \"rec cmp -1\""; "= \"rec Rec { a = 1, b = 2 }\""; "= \"satisfied\"" ]

let test_repl_prompt_derive_jit () =
  check_jit_session ~what:"derive at the prompt" derive_session derive_session_want

let test_repl_prompt_derive_interp () =
  let (out, code) =
    run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1"
      (derive_session @ [ "derive Show for Nope" ]) in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %S in the interpreter session, got:\n%s" needle out)
    ("Unknown type `Nope` in `derive`" :: derive_session_want)

(* A user module named like a stdlib one takes its place at the prompt as in a
   build: `import Math` and a `:load`ed file's own import load math.march, with
   the warning, and the stdlib's `Math.abs` is gone; `List` is refused and stays
   the stdlib's.
   specs/progress/2026-12-19-legacy-stdlib-name-user-module-never-preferred.md *)
let check_replaced_stdlib_module ~env_prefix () =
  with_temp_dirs [ "march_repl_stdlib_name" ] @@ fun dirs ->
  let dir = List.hd dirs in
  let write name text =
    let oc = open_out (Filename.concat dir name) in
    output_string oc text; close_out oc in
  write "math.march" "mod Math do\n  fn mine() : Int do 7 end\nend\n";
  write "config.march" "mod Config do\n  fn mine() : Int do 41 end\nend\n";
  write "list.march" "mod List do\n  fn mine() : Int do 7 end\nend\n";
  write "uses.march" "mod Uses do\n  import Config\n  fn go() : Int do Config.mine() + 1 end\nend\n";
  let (out, code) =
    run_repl_session
      ~env_prefix:(Printf.sprintf "%s MARCH_LIB_PATH=%s" env_prefix (Filename.quote dir))
      [ "import Math"; "\"mine \" ++ int_to_string(Math.mine())"; "Math.abs(-1.5)";
        "import List"; "\"len \" ++ int_to_string(List.length([1, 2]))";
        ":load " ^ Filename.concat dir "uses.march"; "\"uses \" ++ int_to_string(Uses.go())" ] in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then Alcotest.failf "expected %S, got:\n%s" needle out)
    [ "math.march` declares `mod Math`"; "[stdlib_module_replaced]"; "= \"mine 7\"";
      "Module `Math` does not export `abs`"; "[stdlib_module_reserved]"; "= \"len 2\"";
      "config.march` declares `mod Config`"; "= \"uses 42\"" ]

(* A `mod` typed at the prompt is checked again as part of a whole program (its
   capabilities), and that check left the type identities it computed behind:
   from then on `Config.Error` in an annotation was not the type of
   `Config.KeyMissing`, and this function was refused. *)
let stdlib_error_session =
  [ "mod Zed do"; "  fn one() : Int do 1 end"; "end";
    "fn describe(e : Config.Error) : String do";
    "  match e do";
    "    Config.KeyMissing(_) -> \"missing\"";
    "    _ -> \"other\"";
    "  end";
    "end";
    "describe(Config.KeyMissing(\"x\"))" ]

let test_repl_stdlib_error_after_mod_jit () =
  check_jit_session ~what:"Config.Error after a typed mod" stdlib_error_session
    [ "= \"missing\"" ]

let test_repl_stdlib_error_after_mod_interp () =
  let (out, code) = run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" stdlib_error_session in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  if not (contains ~needle:"= \"missing\"" out) then
    Alcotest.failf "expected describe to answer \"missing\", got:\n%s" out

(* An impl inside a `:load`ed module: the module was lowered with itself
   already in the lowering context, where its impl was registered without a
   body, so the module's own pass skipped it and `Hi$Mine.hi` was never
   compiled: an ambiguous interface call, at load and at the prompt. *)
let test_repl_load_module_impl_jit () =
  with_temp_dirs [ "march_repl_load_impl" ] @@ fun dirs ->
  let file = Filename.concat (List.hd dirs) "same.march" in
  let oc = open_out file in
  output_string oc
    "mod Same do\n\
    \  needs IO.Console\n\
    \  interface Hi(a) do\n\
    \    fn hi : a -> String do\n\
    \      fn _x -> \"default hi\"\n\
    \    end\n\
    \  end\n\
    \  type Mine = Mine(Int)\n\
    \  fn helper(n : Int) : Int do n * 3 end\n\
    \  impl Hi(Mine) do\n\
    \    fn hi(m) do\n\
    \      match m do\n\
    \        Mine(n) -> \"mine \" ++ int_to_string(helper(n))\n\
    \      end\n\
    \    end\n\
    \  end\n\
    \  fn main() do println(hi(Mine(1))) end\n\
     end\n";
  close_out oc;
  let (out, code) =
    run_repl_session ~env_prefix:"MARCH_REPL_INTERP=0"
      [ ":load " ^ file; "Same.hi(Same.Mine(2))"; "Same.main()" ] in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %S in the JIT session, got:\n%s" needle out)
    [ "= \"mine 6\""; "mine 3" ];
  List.iter (fun needle ->
      if contains ~needle out then
        Alcotest.failf "unexpected %S in the JIT session:\n%s" needle out)
    [ "Ambiguous_iface_call"; "registration failed"; "error" ]

(* An impl of a `:load`ed module that the module itself never calls: its
   method's parameter is unannotated, so the module's own fragment compiled no
   specialisation of it, and a later fragment did not lower its body either.
   specs/progress/2026-12-20-jit-repl-loaded-module-impl-uncalled.md *)
let test_repl_load_module_uncalled_impl_jit () =
  with_temp_dirs [ "march_repl_uncalled_impl" ] @@ fun dirs ->
  let file = Filename.concat (List.hd dirs) "same.march" in
  let oc = open_out file in
  output_string oc
    "mod Same do\n\
    \  needs IO.Console\n\
    \  interface Hi(a) do\n\
    \    fn hi : a -> String do\n\
    \      fn _x -> \"default hi\"\n\
    \    end\n\
    \  end\n\
    \  type Mine = Mine(Int)\n\
    \  type Yours = Yours(Int)\n\
    \  type Theirs = Theirs(Int)\n\
    \  type Box(a) = Box(a)\n\
    \  fn helper(n : Int) : Int do n * 3 end\n\
    \  impl Hi(Mine) do\n\
    \    fn hi(_m) do \"mine\" end\n\
    \  end\n\
    \  impl Hi(Yours) do\n\
    \    fn hi(y) do\n\
    \      match y do\n\
    \        Yours(n) -> \"yours \" ++ int_to_string(helper(n))\n\
    \      end\n\
    \    end\n\
    \  end\n\
    \  impl Hi(Theirs) do\n\
    \  end\n\
    \  impl Hi(Box(a)) when Hi(a) do\n\
    \    fn hi(b) do\n\
    \      match b do\n\
    \        Box(x) -> \"box of \" ++ hi(x)\n\
    \      end\n\
    \    end\n\
    \  end\n\
    \  fn main() do println(hi(Mine(1))) end\n\
     end\n";
  close_out oc;
  (* Each call twice where a second fragment could redefine the first's. *)
  let (out, code) =
    run_repl_session ~env_prefix:"MARCH_REPL_INTERP=0"
      [ ":load " ^ file; "Same.hi(Same.Mine(2))"; "Same.hi(Same.Yours(1))";
        "Same.hi(Same.Yours(2))"; "Same.hi(Same.Theirs(1))";
        "Same.hi(Same.Box(Same.Yours(4)))" ] in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %S in the JIT session, got:\n%s" needle out)
    [ "= \"mine\""; "= \"yours 3\""; "= \"yours 6\""; "= \"default hi\"";
      "= \"box of yours 12\"" ];
  if contains ~needle:"error" out then
    Alcotest.failf "unexpected error in the JIT session:\n%s" out

(* The REPL checks a loaded file's declarations one at a time, where the
   batch driver checks them as one module: a library module that calls one
   checked after it was "Unknown module", and an impl inside a module was
   never registered, so a later fn's `show` of its type was "does not
   implement interface `Show`".  Here `Upper` (first on MARCH_LIB_PATH) calls
   `Lower`, and `Lower` holds the impl. *)
let test_repl_preload_order_and_impls_interp () =
  with_temp_dirs [ "march_repl_liba"; "march_repl_libb"; "march_repl_app" ] @@ fun dirs ->
  let a = List.nth dirs 0 and b = List.nth dirs 1 and app = List.nth dirs 2 in
  let write path s = let oc = open_out path in output_string oc s; close_out oc in
  write (Filename.concat a "upper.march")
    "mod Upper do\n  fn up() : String do Lower.tag(\"up\") end\nend\n";
  write (Filename.concat b "lower.march")
    "mod Lower do\n  type Crate = Crate(String)\n  impl Show(Crate) do\n    fn show(c) do\n      \
     match c do\n      Crate(s) -> \"Crate:\" ++ s\n      end\n    end\n  end\n  \
     fn tag(s : String) : String do s ++ \"/lower\" end\n  \
     fn crate(s : String) : Crate do Crate(s) end\nend\n";
  let entry = Filename.concat app "pre.march" in
  write entry
    "mod Pre do\n  fn go() : String do Upper.up() end\n  \
     fn shown() : String do show(Lower.crate(\"x\")) end\nend\n";
  let (out, code) =
    run_repl_session ~args:("repl " ^ Filename.quote entry)
      ~env_prefix:("MARCH_REPL_INTERP=1 MARCH_LIB_PATH="
                   ^ Filename.quote (a ^ ":" ^ b))
      [ "go()"; "shown()" ] in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %S in the session, got:\n%s" needle out)
    [ "= \"up/lower\""; "= \"Crate:x\"" ];
  List.iter (fun needle ->
      if contains ~needle out then
        Alcotest.failf "unexpected %S in the session:\n%s" needle out)
    [ "Unknown module"; "does not implement"; "cannot find" ]

(* ── Stdlib-only builtins at the REPL ────────────────────────────────────
   The gate (Typecheck_builtins.stdlib_only) fires at name resolution, so the
   REPL's per-input typecheck reports it in both modes and never evaluates
   the fragment. The old test called check_module_with_env directly and
   proved nothing about either REPL: the interpreter REPL answered
   `pid_of_int(0)` with `= Pid(0)` and the JIT REPL with a record
   (2026-09-24-dd-review-repl-not-stdlib-only-gated.md). Every spelling the
   finding lists is one line here. *)

let stdlib_only_session =
  [ "pid_of_int(0)";
    "actor_registered()";
    "let pid_of_int = pid_of_int";
    "fn f() do actor_whereis(\"x\") end";
    "f()";
    "let n = 1 + 2";
    "n" ]

let check_stdlib_only_session ~label (out, code) =
  Alcotest.(check int) (label ^ ": REPL exit code") 0 code;
  List.iter (fun (name, hint) ->
      let needle = Printf.sprintf "`%s` is internal to the standard library; %s." name hint in
      if not (contains ~needle out) then
        Alcotest.failf "%s: expected the gate's error for %s in session output, got:\n%s"
          label name out)
    [ ("pid_of_int", "use `Actor.pid_from_int(n)` (a checked operation under `Actor.Introspect`)");
      ("actor_registered", "use `Actor.registered(cap)` (see `Actor.introspect`)");
      ("actor_whereis", "use `Actor.whereis(cap, name)` (see `Actor.introspect`)") ];
  (* Nothing gated was evaluated: no forged pid, no registry listing, and
     the `fn f` that failed to check was never bound. *)
  List.iter (fun needle ->
      if contains ~needle out then
        Alcotest.failf "%s: a gated builtin was evaluated (%S in output):\n%s" label needle out)
    [ "= Pid("; "node_id"; "= []"; "val f = <fn>" ];
  (* The session itself kept working after the rejections. *)
  if not (contains ~needle:"= 3" out) then
    Alcotest.failf "%s: expected the ungated `n` to print `= 3` after the rejections, got:\n%s"
      label out

let test_repl_session_stdlib_only_interp () =
  check_stdlib_only_session ~label:"interpreter mode"
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" stdlib_only_session)

let test_repl_session_stdlib_only_clang () =
  if not (clang_available ()) then ()  (* skip: no clang on PATH *)
  else
    check_stdlib_only_session ~label:"clang backend"
      (run_repl_session ~env_prefix:"" stdlib_only_session)

let test_repl_session_stdlib_only_orc () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    let (out, code) =
      run_repl_session ~env_prefix:"MARCH_JIT_BACKEND=orc" stdlib_only_session in
    if contains ~needle:"libLLVM not found" out then ()
    else check_stdlib_only_session ~label:"orc backend" (out, code)
  end

(* Redefine-then-call across the two fixes that landed together: the
   slot-loader call routing (this branch) and fn-redefinition rebinding
   (#339).  Pins INTERPRETER PARITY, which is lexical: `g` keeps calling the
   `f` it was defined against (the redefinition gets a fresh slot; g's loader
   reads the slot index captured at g's compile time), while a direct call to
   `f` gets the new body.  MARCH_REPL_INTERP=1 answers 2 / 3 / 101 for this
   session, and both JIT backends must agree.  g(2)=3 (old body x+1, not
   x+100) is the distinguishing value — "= 2" alone could come from the
   pre-redefinition g(1). *)
let redefine_then_call_session =
  [ "fn f(x) do x + 1 end";
    "fn g(x) do f(x) end";
    "g(1)";
    "fn f(x) do x + 100 end";
    "g(2)";
    "f(1)";
    ":quit" ]

let check_redefine_then_call ~label (out, code) =
  Alcotest.(check int) (label ^ ": REPL exit code") 0 code;
  List.iter (fun needle ->
    if not (contains ~needle out) then
      Alcotest.failf
        "%s: expected %S in session output, got:\n%s" label needle out)
    [ "= 2"; "= 3"; "= 101" ]

let test_repl_session_redefine_then_call_clang () =
  if not (clang_available ()) then ()  (* skip: no clang on PATH *)
  else
    check_redefine_then_call ~label:"clang backend"
      (run_repl_session ~env_prefix:"" redefine_then_call_session)

let test_repl_session_redefine_then_call_orc () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    let (out, code) =
      run_repl_session ~env_prefix:"MARCH_JIT_BACKEND=orc"
        redefine_then_call_session in
    if contains ~needle:"libLLVM not found" out then ()
    else check_redefine_then_call ~label:"orc backend" (out, code)
  end

(* `==` through the stdlib's generic container impls in the JIT REPL.  A
   fragment had no body for `Eq$List.eq` / `Eq$Option.eq` / `Eq$Result.eq`
   (declared inside `mod List` &c.) and could not see that the prelude
   compiled `Eq$Decimal.eq`, so Mono kept the structural compare:
   `[Frac(1, 2)] == [Frac(2, 4)]` and Decimal("1.0") == Decimal("1.00") were
   `false`.  The last line is unequal, so an always-true route cannot pass.
   specs/progress/2026-12-18-jit-eq-dispatch-structural-for-containers.md *)
let test_repl_eq_dispatch_containers_jit () =
  with_temp_dirs [ "march_repl_eq" ] @@ fun dirs ->
  let entry = Filename.concat (List.hd dirs) "frac.march" in
  let oc = open_out entry in
  output_string oc
    "mod F do
    \  type Frac = Frac(Int, Int)
    \  impl Eq(Frac) do
    \    fn eq(a, b) do
    \      match (a, b) do (Frac(n1, d1), Frac(n2, d2)) -> n1 * d2 == n2 * d1 end
    \    end
    \  end
     end
";
  close_out oc;
  let lines =
    [ "[Frac(1, 2)] == [Frac(2, 4)]";
      "Some(Frac(1, 2)) == Some(Frac(2, 4))";
      "let r : Result(Frac, Int) = Ok(Frac(1, 2))";
      "r == Ok(Frac(2, 4))";
      "Decimal.from_string(\"1.0\") == Decimal.from_string(\"1.00\")";
      "[Frac(1, 2)] == [Frac(1, 3)]" ] in
  let (out, code) =
    run_repl_session ~args:("repl " ^ Filename.quote entry) ~env_prefix:"MARCH_REPL_INTERP=0"
      lines in
  Alcotest.(check int) ("REPL exit code; " ^ out) 0 code;
  let count needle =
    let n = ref 0 and i = ref 0 and nl = String.length needle in
    while !i + nl <= String.length out do
      if String.sub out !i nl = needle then (incr n; i := !i + nl) else incr i
    done; !n in
  if count "= true" <> 4 || count "= false" <> 1 then
    Alcotest.failf "expected four `= true` and one `= false`, got:\n%s" out

(* ── `march --jit file.march` (whole-program JIT) ─────────────────────────

   Task 4.1: --jit runs a whole program through the in-process ORC JIT
   (Repl_jit.run_program) instead of the tree-walking interpreter.

   Driven as a SUBPROCESS, like [check_session] above, for two reasons:
   --jit is a CLI flag, so a subprocess IS the unit under test; and
   run_program calls the program's `main` on a green thread through
   march_spawn_main/march_run_scheduler, so a miscompile shows up as a
   fatal signal that must not be able to take the test runner with it.

   Uses the same per-pid [session_home] as the REPL harnesses, so the
   stdlib prelude .so is precompiled at most once per test run. *)
let run_jit_file ?home ?(lib_path = "") ?(extra_flags = "") ?in_dir ~env_prefix
    (src : string) : string * int =
  let home = match home with Some h -> h | None -> Lazy.force session_home in
  (* [in_dir]: where the program goes, for one with sibling modules. *)
  let f = Filename.temp_file ?temp_dir:in_dir "march_jit_file" ".march" in
  let oc = open_out f in
  output_string oc src;
  close_out oc;
  let out_path = Filename.temp_file "march_jit_file" ".out" in
  let lib_env =
    if lib_path = "" then ""
    else Printf.sprintf "MARCH_LIB_PATH=%s " (Filename.quote lib_path) in
  let cmd =
    Printf.sprintf "HOME=%s %s%s %s --jit%s %s > %s 2>&1"
      (Filename.quote home)
      lib_env env_prefix (Filename.quote main_exe)
      (if extra_flags = "" then "" else " " ^ extra_flags)
      (Filename.quote f)
      (Filename.quote out_path) in
  let code = Sys.command cmd in
  let ic = open_in_bin out_path in
  let out = really_input_string ic (in_channel_length ic) in
  close_in ic;
  (try Sys.remove f with _ -> ());
  (try Sys.remove out_path with _ -> ());
  (out, code)

let jit_file_fib_src = {|mod JitFileTest do
  needs IO.Console

  fn fib(n : Int) : Int do
    if n < 2 do n else fib(n - 1) + fib(n - 2) end
  end

  fn main() : Unit needs IO.Console do
    println("checksum=" ++ int_to_string(fib(20)))
    ()
  end
end
|}

let check_jit_file ~label (out, code) needles =
  Alcotest.(check int)
    (Printf.sprintf "%s: exit code (output: %s)" label out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "%s: expected %S in output, got:\n%s" label needle out)
    needles

let test_jit_file_orc () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    let (out, code) =
      run_jit_file ~env_prefix:"MARCH_JIT_BACKEND=orc" jit_file_fib_src in
    if contains ~needle:"libLLVM not found" out then ()
    else check_jit_file ~label:"--jit (ORC backend)" (out, code) ["checksum=6765"]
  end

let test_jit_file_clang () =
  if not (clang_available ()) then ()
  else
    check_jit_file ~label:"--jit (clang backend)"
      (run_jit_file ~env_prefix:"MARCH_JIT_BACKEND=clang" jit_file_fib_src)
      ["checksum=6765"]

(* An entry fn named like a builtin under --jit (todo 2026-11-16, fixed by
   fea29eaf4's ~shadow_builtins:true in [run_program]). The two test/native
   shadow fixtures must print their goldens: before, --jit kept the bare
   TIR name, so the builtin ran instead of the user's fn. *)
let test_jit_file_shadowed_builtin fixture () =
  if not (clang_available ()) then ()
  else begin
    let dir = Filename.concat (Filename.dirname Sys.executable_name) "native" in
    let read p =
      let ic = open_in_bin p in
      let s = really_input_string ic (in_channel_length ic) in
      close_in ic; s in
    let src = read (Filename.concat dir (fixture ^ ".march")) in
    let want = read (Filename.concat dir (fixture ^ ".expected")) in
    let (out, code) = run_jit_file ~env_prefix:"MARCH_JIT_BACKEND=clang" src in
    Alcotest.(check int) (fixture ^ " --jit exit code") 0 code;
    Alcotest.(check string) (fixture ^ " --jit output equals its golden") want out
  end

(* The same through `march --jit FILE`: the whole of
   test/native/user_eq_dispatch.march, against its golden. *)
let test_jit_file_user_eq_dispatch () =
  if not (clang_available ()) then ()
  else begin
    let dir = Filename.concat (Filename.dirname Sys.executable_name) "native" in
    let read p =
      let ic = open_in_bin p in
      let s = really_input_string ic (in_channel_length ic) in
      close_in ic; s in
    let src = read (Filename.concat dir "user_eq_dispatch.march") in
    let want = read (Filename.concat dir "user_eq_dispatch.expected") in
    let (out, code) = run_jit_file ~env_prefix:"MARCH_JIT_BACKEND=orc" src in
    if contains ~needle:"libLLVM not found" out then ()
    else begin
      Alcotest.(check int) ("user_eq_dispatch --jit exit code; " ^ out) 0 code;
      Alcotest.(check string) "user_eq_dispatch --jit output equals its golden" want out
    end
  end

(* The later of two imports binds a name under --jit too: the program of the
   three later_import_wins rules in test/dune, in a temp directory with its two
   modules beside it (with modules on MARCH_LIB_PATH, --jit runs interpreted).  A nested module's
   `use Json.*` used to find no fn at all here ("`parse` is not a function in
   scope"): the stdlib is precompiled, so none of it had been lowered.
   specs/progress/2026-12-21-later-glob-import-first-wins-compiled.md *)
let test_jit_file_later_import_wins () =
  if not (clang_available ()) then ()
  else begin
    let imports = Filename.concat (Filename.dirname Sys.executable_name) "imports" in
    let dir = Filename.concat imports "later_import_wins" in
    let read p =
      let ic = open_in_bin p in
      let s = really_input_string ic (in_channel_length ic) in
      close_in ic; s in
    let want = read (Filename.concat imports "later_import_wins.expected") in
    let tmp = Filename.temp_file "march_jit_imports" "" in
    Sys.remove tmp; Unix.mkdir tmp 0o755;
    let copy m =
      let oc = open_out_bin (Filename.concat tmp m) in
      output_string oc (read (Filename.concat (Filename.concat dir "lib") m));
      close_out oc in
    copy "aa.march"; copy "bb.march";
    let (out, code) =
      Fun.protect
        ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote tmp)))
        (fun () ->
           run_jit_file ~in_dir:tmp ~env_prefix:"MARCH_JIT_BACKEND=clang"
             (read (Filename.concat dir "main.march"))) in
    Alcotest.(check int) ("later_import_wins --jit exit code; " ^ out) 0 code;
    Alcotest.(check string) "later_import_wins --jit output equals its golden" want out
  end

(* Two types named `Colour`, one in a library and one in the entry, which is
   also named in full (`App.Shade`) from a nested module: the program of the
   imported_constructor rules in test/dune.  --jit built a value with one
   type's layout and matched it with the other's.  Two types named like a
   variant of the stdlib run interpreted, and say so. *)
let test_jit_file_same_named_types () =
  if not (clang_available ()) then ()
  else begin
    let imports = Filename.concat (Filename.dirname Sys.executable_name) "imports" in
    let dir = Filename.concat imports "imported_constructor" in
    let read p =
      let ic = open_in_bin p in
      let s = really_input_string ic (in_channel_length ic) in
      close_in ic; s in
    let want = read (Filename.concat imports "imported_constructor.expected") in
    let run rename =
      let tmp = Filename.temp_file "march_jit_types" "" in
      Sys.remove tmp; Unix.mkdir tmp 0o755;
      let copy m =
        let oc = open_out_bin (Filename.concat tmp m) in
        output_string oc (rename (read (Filename.concat (Filename.concat dir "lib") m)));
        close_out oc in
      copy "own.march"; copy "third.march";
      Fun.protect
        ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote tmp)))
        (fun () ->
           run_jit_file ~in_dir:tmp ~env_prefix:"MARCH_JIT_BACKEND=clang"
             (rename (read (Filename.concat dir "main.march")))) in
    let (out, code) = run Fun.id in
    Alcotest.(check int) ("same-named types --jit exit code; " ^ out) 0 code;
    Alcotest.(check string) "same-named types --jit output equals its golden" want out;
    let (out, code) =
      run (fun s -> Str.global_replace (Str.regexp_string "Colour") "Tree" s) in
    Alcotest.(check int) ("types named like a stdlib variant, exit code; " ^ out) 0 code;
    Alcotest.(check bool) "it says that it runs interpreted" true
      (contains ~needle:"two types named `Tree`" out);
    Alcotest.(check bool) "and the output is right" true (contains ~needle:want out)
  end

(* The first --jit run after a rebuild, with no cached prelude.  Compiling the
   prelude checks the stdlib between the program's check and its lowering,
   which reset the identities of the program's own types: a user `Option` was
   lowered as the builtin.  Fails on any type with a qualified identity. *)
let test_jit_file_cold_user_type () =
  if not (clang_available ()) then ()
  else begin
    let home = Filename.temp_file "march_jit_cold" "" in
    Sys.remove home; Unix.mkdir home 0o755;
    let src = {|mod ColdJit do
  needs IO.Console
  type Option = Some(Int) | None | Third(String)
  derive Show, Eq for Option
  fn main() do
    println(to_string(Some(4)) ++ " " ++ to_string(Some(1) == Some(1)) ++ " " ++ to_string(Third("a") == None))
  end
end
|} in
    Fun.protect ~finally:(fun () ->
        ignore (Sys.command ("rm -rf " ^ Filename.quote home)))
      (fun () ->
         check_jit_file ~label:"cold --jit, user type Option"
           (run_jit_file ~home ~env_prefix:"MARCH_JIT_BACKEND=clang" src)
           ["Some(4) true false"])
  end

(* The same check of the stdlib also forgot what the program's own check had
   recorded about its typed remote-message calls, so the first --jit run
   panicked with "this call was not resolved by the compiler". *)
let test_jit_file_cold_schema_of () =
  if not (clang_available ()) then ()
  else begin
    let home = Filename.temp_file "march_jit_cold" "" in
    Sys.remove home; Unix.mkdir home 0o755;
    let src = {|mod ColdSchema do
  needs IO.Console
  type Ping = { n : Int }
  derive Json for Ping
  fn main() do
    println(int_to_string(string_length(Node.schema_of(fn (_w : Ping) -> ()))))
  end
end
|} in
    Fun.protect ~finally:(fun () ->
        ignore (Sys.command ("rm -rf " ^ Filename.quote home)))
      (fun () ->
         check_jit_file ~label:"cold --jit, Node.schema_of"
           (run_jit_file ~home ~env_prefix:"MARCH_JIT_BACKEND=clang" src)
           ["32"])
  end

(* A whole program's own `extern` fns under --jit.  [run_program] emitted
   the program's fragment without its `extern` declarations, so the first
   call was an internal compiler error (Unknown_callee "`id_raw` (called
   from `march_jit_user_main_1`) ..."), while --compile and the
   interpreter's --ffi-so ran the same file.  Found by an external field
   report, 2026-12-13. *)
let jit_file_extern_c = {|#include <stdint.h>
int64_t jit_file_shim_id(int64_t x) { return x; }
int64_t jit_file_shim_add(int64_t a, int64_t b) { return a + b; }
|}

let jit_file_extern_src = {|mod JitFileFfi do
  needs IO.Console
  needs IO.Foreign
  needs Ffi

  extern "jitshim" : Cap(Ffi) do
    fn id_raw(x : Int) : Int = "jit_file_shim_id"
    fn add_raw(a : Int, b : Int) : Int = "jit_file_shim_add"
  end

  fn main() : Unit needs IO.Console, IO.Foreign, Ffi do
    println("id=" ++ int_to_string(id_raw(41)))
    println("sum=" ++ int_to_string(add_raw(40, 2)))
    ()
  end
end
|}

let test_jit_file_extern ~backend () =
  if not (clang_available ()) then ()
  else begin
    let c = Filename.temp_file "jit_file_ffi" ".c" in
    let oc = open_out c in
    output_string oc jit_file_extern_c;
    close_out oc;
    let (out, code) =
      run_jit_file ~env_prefix:("MARCH_JIT_BACKEND=" ^ backend)
        ~extra_flags:("--ffi-c " ^ Filename.quote c) jit_file_extern_src in
    (try Sys.remove c with _ -> ());
    if backend = "orc" && contains ~needle:"libLLVM not found" out then ()
    else
      check_jit_file ~label:("--jit --ffi-c (" ^ backend ^ " backend)")
        (out, code) ["id=41"; "sum=42"]
  end

(* The other extern shapes under --jit, beside the plain calls above: an
   extern passed as a function value, a `blocking` extern, a `raises` extern
   (both its Ok and Err results), a libc symbol with no shim at all, a Float
   extern, and the Int range check (a C int64_t outside Int's 63 bits stops
   the program with the error compiled code and the interpreter give).
   ffi_test_dbl / ffi_raise_dbl are the runtime's own test helpers
   (runtime/march_ffi.c), so no --ffi-c shim is needed. *)
let jit_file_extern_shapes_src = {|mod JitFileExternShapes do
  needs IO.Console
  needs IO.Foreign
  needs IO.Foreign.Blocking
  needs Ffi

  extern "m" : Cap(Ffi) do
    fn dbl(n : Int) : Int = "ffi_test_dbl"
    blocking fn dbl_blocking(n : Int) : Int = "ffi_test_dbl"
    raises fn dbl_raises(n : Int) : Result(Int, String) = "ffi_raise_dbl"
    fn labs(n : Int) : Int = "labs"
    fn fsqrt(x : Float) : Float = "sqrt"
  end

  pfn apply(f : Int -> Int, x : Int) : Int do f(x) end

  fn main() : Unit needs IO.Console, IO.Foreign, Ffi do
    println("value=" ++ int_to_string(apply(dbl, 21)))
    println("blocking=" ++ int_to_string(dbl_blocking(21)))
    println("raises=" ++ to_string(dbl_raises(21)) ++ " " ++ to_string(dbl_raises(-1)))
    println("labs=" ++ int_to_string(labs(-5)))
    println("sqrt=" ++ float_to_string(fsqrt(4.0)))
    ()
  end
end
|}

let jit_file_extern_range_src = {|mod JitFileExternRange do
  needs IO.Console
  needs IO.Foreign
  needs Ffi

  extern "m" : Cap(Ffi) do
    fn dbl(n : Int) : Int = "ffi_test_dbl"
  end

  fn main() : Unit needs IO.Console, IO.Foreign, Ffi do
    println(int_to_string(dbl(3000000000000000000)))
    println("unreachable")
    ()
  end
end
|}

let test_jit_file_extern_shapes ~backend () =
  if not (clang_available ()) then ()
  else begin
    let env_prefix = "MARCH_JIT_BACKEND=" ^ backend in
    let (out, code) = run_jit_file ~env_prefix jit_file_extern_shapes_src in
    if backend = "orc" && contains ~needle:"libLLVM not found" out then ()
    else begin
      let label = "--jit extern shapes (" ^ backend ^ " backend)" in
      check_jit_file ~label (out, code)
        ["value=42"; "blocking=42"; "raises=Ok(42) Err(\"negative\")";
         "labs=5"; "sqrt=2."];
      let (out, code) = run_jit_file ~env_prefix jit_file_extern_range_src in
      let msg = "extern `ffi_test_dbl` returned 6000000000000000000, outside Int's range" in
      if code = 0 || not (contains ~needle:msg out)
         || contains ~needle:"unreachable" out then
        Alcotest.failf "%s: expected the Int range error, got (exit %d):\n%s"
          label code out
    end
  end

(* `to_string` of the program's OWN atoms under --jit.  The call lands in
   the precompiled stdlib prelude's Show$Atom.show, whose generated atom
   table only knows the stdlib's atoms; until 2026-10-14 every program atom
   printed ":<atom>".  The fragment now registers its table with the runtime
   (explicitly from its entry, since ORC runs no constructors) and the
   prelude's fallback consults that registry.  :ok is runtime-seeded, so it
   pins that the prelude's own names still win. *)
let jit_file_atoms_src = {|mod JitFileAtoms do
  needs IO.Console

  fn pick(b : Bool) : Atom do
    if b do :left_side else :right_side end
  end

  fn main() : Unit needs IO.Console do
    println("bare=" ++ to_string(:zz))
    println("fn=" ++ to_string(pick(true)) ++ "," ++ to_string(pick(false)))
    println("ok=" ++ to_string(:ok))
    ()
  end
end
|}

let check_jit_file_atoms ~label result =
  check_jit_file ~label result
    ["bare=:zz"; "fn=:left_side,:right_side"; "ok=:ok"];
  if contains ~needle:":<atom>" (fst result) then
    Alcotest.failf "%s: an atom printed as :<atom>:\n%s" label (fst result)

let test_jit_file_atoms_orc () =
  if not (clang_available ()) then ()
  else begin
    let (out, code) =
      run_jit_file ~env_prefix:"MARCH_JIT_BACKEND=orc" jit_file_atoms_src in
    if contains ~needle:"libLLVM not found" out then ()
    else check_jit_file_atoms ~label:"--jit atoms (ORC backend)" (out, code)
  end

let test_jit_file_atoms_clang () =
  if not (clang_available ()) then ()
  else
    check_jit_file_atoms ~label:"--jit atoms (clang backend)"
      (run_jit_file ~env_prefix:"MARCH_JIT_BACKEND=clang" jit_file_atoms_src)

(* A user fn named like an interface method (`show`) or a builtin (`not`).
   --jit lowered the whole program the way it lowers a REPL fragment, without
   renaming such fns, so the user's fn shared the method's TIR name and mono
   sent the user's own `show(Ok(()))` to the `Show` impl for `Result`: a
   SIGSEGV for `show(r : Result(a, String))`, and `1` instead of `mine` for a
   generic `show`.  The stdlib's own `show`/`not` calls must still reach the
   interface impl and the builtin. *)
let jit_file_iface_name_src = {|
mod J do
  needs IO.Console
  fn show(r : Result(a, String)) : String do
    match r do
    Ok(_) -> "allowed"
    Err(e) -> e
    end
  end
  fn not(b : Bool) : Bool do b end
  fn main() do
    println("own=" ++ show(Ok(())))
    println("err=" ++ show(Err("no")))
    println("list=" ++ to_string([Ok(1), Err("e")]))
    println("not=" ++ to_string(not(true)))
    println("none=" ++ to_string(Option.is_none(Some(1))))
  end
end
|}

let check_jit_file_iface_name ~label result =
  check_jit_file ~label result
    ["own=allowed"; "err=no"; "list=[Ok(1), Err(\"e\")]"; "not=true"; "none=false"]

let test_jit_file_iface_name_orc () =
  if not (clang_available ()) then ()
  else begin
    let (out, code) =
      run_jit_file ~env_prefix:"MARCH_JIT_BACKEND=orc" jit_file_iface_name_src in
    if contains ~needle:"libLLVM not found" out then ()
    else check_jit_file_iface_name ~label:"--jit user show (ORC backend)" (out, code)
  end

let test_jit_file_iface_name_clang () =
  if not (clang_available ()) then ()
  else
    check_jit_file_iface_name ~label:"--jit user show (clang backend)"
      (run_jit_file ~env_prefix:"MARCH_JIT_BACKEND=clang" jit_file_iface_name_src)

(* An actor program must not be JIT-compiled yet: it falls back to the
   interpreter with a notice on stderr, and still produces the right answer.
   Pins BOTH halves — a silent fallback would be indistinguishable from
   --jit having grown actor support. *)
let jit_file_actor_src = {|mod JitFileActorTest do
  needs IO.Console
  needs IO.Spawn

  actor Counter do
    state { n : Int }
    init  { n: 0 }

    on Total(reply_to) do
      Actor.reply_untyped(reply_to, state.n)
      state
    end

    on Ping(k : Int) do
      { n: state.n + k }
    end
  end

  type TotalReq = TotalReq

  fn main() needs IO.Console, IO.Spawn do
    let pid = spawn(Counter)
    send(pid, Ping(1))
    send(pid, Ping(1))
    run_until_idle()
    match Actor.call_untyped(pid, TotalReq, 30000) do
      Ok(n)  -> println("checksum=" ++ int_to_string(n))
      Err(e) -> println("call failed: " ++ e)
    end
  end
end
|}

let test_jit_file_actor_falls_back () =
  if not (clang_available ()) then ()
  else
    check_jit_file ~label:"--jit actor fallback"
      (run_jit_file ~env_prefix:"" jit_file_actor_src)
      [ "--jit does not support actor programs yet"; "checksum=2" ]

(* `--jit --debug` must not silently drop the time-travel debugger.  The
   debugger only exists in the tree-walking interpreter ([March_debug.Debug]
   hooks the eval loop), so --jit must fall back to the interpreter with a
   notice, same as the actor and stdlib-shadowing arms above, and the
   debugger banner + the program's own output must both still appear.  Pins
   BOTH halves — a silent fallback (--jit's pre-fix behavior: nothing printed,
   JIT ran anyway) would be indistinguishable from --jit having grown
   debugger support. *)
let test_jit_file_debug_falls_back () =
  if not (clang_available ()) then ()
  else
    check_jit_file ~label:"--jit --debug fallback"
      (run_jit_file ~env_prefix:"" ~extra_flags:"--debug" jit_file_fib_src)
      [ "--jit does not support the debugger; running interpreted";
        "[debug] Trace recording enabled";
        "checksum=6765" ]

(* ── Fix round 1 regressions ──────────────────────────────────────────── *)

(* Finding 1: OCaml's buffered diagnostics were DROPPED when the JIT'd program
   terminated through the C runtime's own `exit()` (panic_, exit_, a fatal
   signal), which never runs OCaml's at_exit.  Measured pre-fix on exactly
   this shape: warnings printed interpreted, ZERO printed under --jit, same
   exit code — so the warning was invisible precisely in the runs where the
   user most needs it.  `main` here warns (structurally-recursive `fib`) and
   then panics; both the warning and the program's own output must survive. *)
let jit_file_warn_then_panic_src = {|mod JitFileWarnPanic do
  needs IO.Console

  fn fib(n : Int) : Int do
    if n < 2 do n else fib(n - 1) + fib(n - 2) end
  end

  fn main() : Unit needs IO.Console do
    println("checksum=" ++ int_to_string(fib(10)))
    panic_("boom")
  end
end
|}

(* This one case gets a PRIVATE HOME rather than the shared [session_home].
   Non-vacuousness originally depended on it: the shared home used to hold a
   stdlib prelude .so whose install-name pointed at a dead subprocess's
   runtime .so, so every later run there printed "stdlib cache load failed …,
   recompiling" — and that notice is written with an explicit flush, which
   incidentally drained the very stderr buffer this test exists to check.  On
   the shared home a pre-fix binary PASSED this test for that reason; on a
   private home it failed (warnings dropped), which is the point.

   That install-name bug is fixed (see
   specs/progress/2026-08-25-macos-install-name-dead-tmp-path.md and
   [test_prelude_so_loads_cross_process] below), so the shared home no longer
   emits the notice.  The private home stays anyway: it costs one stdlib
   precompile and keeps this test's stderr assertion independent of whatever
   the shared cache happens to print. *)
let flush_test_home = lazy (
  let dir = Filename.concat (Filename.get_temp_dir_name ())
      (Printf.sprintf "march_jit_flush_home.%d" (Unix.getpid ())) in
  List.iter
    (fun d -> try Unix.mkdir d 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())
    [dir; Filename.concat dir ".cache"];
  dir)

let test_jit_file_flushes_diagnostics () =
  if not (clang_available ()) then ()
  else begin
    let (out, code) =
      run_jit_file ~home:(Lazy.force flush_test_home) ~env_prefix:""
        jit_file_warn_then_panic_src in
    (* panic_ exits nonzero — that is the whole point of this shape. *)
    Alcotest.(check int)
      (Printf.sprintf "--jit warn-then-panic: exit code (output: %s)" out) 1 code;
    List.iter (fun needle ->
        if not (contains ~needle out) then
          Alcotest.failf
            "--jit warn-then-panic: expected %S in output (host buffers not \
             flushed before handing control to JIT'd code?), got:\n%s"
            needle out)
      [ "not tail-recursive"; "checksum=55"; "The program panicked: boom" ]
  end

(* Finding 2: a file with no `main` raised out of run_program as
   `Fatal error: exception Failure(...)` + an OCaml backtrace with rc=2.
   The interpreter is silent and exits 0 for such a file; --jit must match
   it exactly, and must decide that BEFORE emitting IR or spawning the
   scheduler. *)
let jit_file_no_main_src = {|mod JitFileNoMain do
  fn double(n : Int) : Int do n * 2 end
end
|}

let test_jit_file_no_main () =
  if not (clang_available ()) then ()
  else begin
    let (out, code) = run_jit_file ~env_prefix:"" jit_file_no_main_src in
    Alcotest.(check int)
      (Printf.sprintf "--jit no-main: exit code (output: %s)" out) 0 code;
    (* The program itself must contribute NOTHING — no crash, no backtrace.
       Asserted as "none of these appear" rather than out = "" on purpose:
       [precompile_stdlib] legitimately prints infrastructure notices ("stdlib
       cache load failed …, recompiling") whenever the shared session cache is
       cold or stale, and pinning byte-emptiness would make this test fail for
       a reason that has nothing to do with the no-main path.  Pre-fix output
       was `Fatal error: exception Failure("--jit: no `main` …")` + an OCaml
       backtrace with rc=2, so every needle below is decisive. *)
    List.iter (fun needle ->
        if contains ~needle out then
          Alcotest.failf
            "--jit no-main: output must not contain %S, got:\n%s" needle out)
      [ "Fatal error"; "Raised at"; "no `main`" ]
  end

(* An interpreter-only builtin under --jit.  Lowering refuses `App.stop` with
   a positioned diagnostic (compiled_unsupported), which `--compile` renders
   and exits 1 on.  The --jit driver had no arm for it, so the same exception
   reached the catch-all: "march: internal compiler error: ..." plus an OCaml
   backtrace and exit 3, which told the user to file a compiler bug for a
   program the compiler had correctly refused. *)
let jit_file_unlowerable_src = {|mod Main do
  needs IO.Console
  fn main() needs IO.Console do
    println("before")
    App.stop()
    println("after")
  end
end
|}

let test_jit_file_unlowerable_is_a_diagnostic () =
  if not (clang_available ()) then ()
  else begin
    let (out, code) = run_jit_file ~env_prefix:"" jit_file_unlowerable_src in
    if contains ~needle:"libLLVM not found" out then ()
    else begin
      Alcotest.(check int)
        (Printf.sprintf "--jit unlowerable: exit code (output: %s)" out) 1 code;
      List.iter (fun needle ->
          if not (contains ~needle out) then
            Alcotest.failf "--jit unlowerable: expected %S in output, got:\n%s" needle out)
        [ "`App.stop`"; "App.stop()" ];
      List.iter (fun needle ->
          if contains ~needle out then
            Alcotest.failf "--jit unlowerable: output must not contain %S, got:\n%s" needle out)
        [ "internal compiler error"; "Raised at"; "compiler bug"; "before" ]
    end
  end

(* Finding 3: --jit fed [get_stdlib_tc_env]'s seed env into run_program's
   typecheck unconditionally, bypassing the `no_shadowing` guard — and here
   the resulting type_map feeds LOWERING, so an unsound seed is worse than
   the wrong-diagnostics hazard the guard was originally added for.  A
   stdlib-shadowing program must fall back to the interpreter with a notice.

   Fixture is the shadowed-`Json` shape from test_tcenv_cli_cache.ml. *)
let jit_file_shadow_entry_src = {|mod JitFileShadowEntry do
  needs IO.Console

  fn main() needs IO.Console do
    println(Json.greet())
  end
end
|}

let test_jit_file_shadowing_falls_back () =
  if not (clang_available ()) then ()
  else begin
    let lib_dir =
      Filename.concat (Filename.get_temp_dir_name ())
        (Printf.sprintf "march_jit_shadow_lib.%d" (Unix.getpid ())) in
    (try Unix.mkdir lib_dir 0o755
     with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
    let shadow = Filename.concat lib_dir "json.march" in
    let oc = open_out shadow in
    output_string oc "mod Json do\n  fn greet() do\n    \"shadow json\"\n  end\nend\n";
    close_out oc;
    let res =
      run_jit_file ~lib_path:lib_dir ~env_prefix:"" jit_file_shadow_entry_src in
    (try Sys.remove shadow with _ -> ());
    (try Unix.rmdir lib_dir with _ -> ());
    check_jit_file ~label:"--jit stdlib-shadowing fallback" res
      [ "--jit does not support stdlib-shadowing programs yet"; "shadow json" ]
  end

(* ── Cached stdlib prelude must be loadable from a DIFFERENT process ──────

   Regression for
   specs/progress/2026-08-25-macos-install-name-dead-tmp-path.md.

   Every cached .so in ~/.cache/march is compiled to a pid-suffixed
   "<name>.<pid>.tmp" and renamed into place (atomic publish; a concurrent
   session can never dlopen a half-written file).  The macOS linker stamps
   LC_ID_DYLIB with the path the file was BUILT at — the .tmp, which stops
   existing the instant the rename lands — and the prelude links against the
   runtime .so explicitly, so it recorded that dead path as its dependency and
   NO later process could ever dlopen it.  The failure was silent: the
   cache-hit path swallows the dlopen error and falls back to a full stdlib
   precompile, costing ~9.5s on every REPL / --jit start.

   Run a REPL session to populate the cache, then dlopen the published prelude
   .so from THIS process — a different process than the one that linked it,
   which is precisely what the bug broke.  Platform-neutral: it asserts the
   property (cross-process loadability), not the macOS mechanism.

   The prelude's own runtime symbols (e.g. native_float_arr_sum) are left
   undefined at link time and resolved at dlopen against the runtime .so.  The
   two platforms differ in HOW, and that difference decides both the bug and
   this test:

     - macOS: the prelude records an LC_LOAD_DYLIB dependency naming the
       runtime .so by its install-name (LC_ID_DYLIB).  THIS is what the bug
       corrupts — the runtime's install-name was the dead ".tmp" build path,
       so the prelude depended on a file that no longer exists.  A real
       Repl_jit session dlopens the runtime first, but that does NOT rescue a
       poisoned prelude: dyld matches an already-loaded image by install-name,
       and pre-fix BOTH the runtime's own ID and the prelude's dependency are
       the same ".tmp" string — so preloading the runtime would satisfy the
       dependency and mask the bug.  Hence on macOS we deliberately do NOT
       preload: the prelude must stand on the install-name path recorded in
       it, which is exactly the property under test.

     - Linux: the prelude has NO recorded path dependency on the runtime at
       all — just undefined symbols resolved via RTLD_GLOBAL, with the runtime
       dlopen'd first into the global namespace.  There is no stale path to go
       bad, so the macOS bug cannot occur here; the test only needs the
       runtime symbols present, so we preload the runtime .so to mirror the
       real load order (without it a HEALTHY prelude fails under RTLD_NOW
       purely for the missing symbol). *)
let test_prelude_so_loads_cross_process () =
  match march_bin () with
  | None ->
    Alcotest.(check pass) "prelude cross-process dlopen (skipped: no main.exe)" () ()
  | Some bin ->
    let (code, out) = run_jit_repl ~backend:"clang" bin ["1 + 1"; ":quit"] in
    Alcotest.(check int)
      (Printf.sprintf "populating REPL session exits 0 (output: %s)" out) 0 code;
    let cache_dir = Filename.concat (Lazy.force session_home) ".cache/march" in
    let entries =
      (try Sys.readdir cache_dir with Sys_error _ -> [||]) |> Array.to_list in
    let matching pfx =
      entries
      |> List.filter (fun f ->
          contains ~needle:pfx f && Filename.check_suffix f ".so")
      |> List.map (Filename.concat cache_dir) in
    let is_macos = Sys.file_exists "/System/Library/CoreServices" in
    (* Linux ONLY: load the runtime .so first (RTLD_GLOBAL, via Jit.dlopen) so
       the prelude's undefined runtime symbols resolve.  On macOS this would
       mask the very regression under test (see the note above), so skip it. *)
    if not is_macos then
      List.iter (fun so ->
        try ignore (March_jit.Jit.dlopen so) with _ -> ())
        (matching "libmarch_runtime");
    let preludes = matching "stdlib_prelude" in
    (* No prelude at all means the session never got as far as caching one
       (e.g. no clang on this box) — nothing to regress against. *)
    if preludes = [] then
      Alcotest.(check pass) "prelude cross-process dlopen (skipped: no cached prelude)" () ()
    else
      List.iter (fun so ->
        match March_jit.Jit.dlopen so with
        | handle -> March_jit.Jit.dlclose handle
        | exception exn ->
          Alcotest.failf
            "cached stdlib prelude %s cannot be dlopen'd from another process \
             (the prelude cache is therefore dead weight and every session \
             silently recompiles the stdlib): %s"
            so (Printexc.to_string exn))
        preludes

(* Regression (2026-11-04 todo, release-binary-bakes-homebrew-libblake3):
   the runtime .so the interpreter/JIT dlopens used to link the libblake3
   the compiler's BUILD machine had (March_cas.Blake3_flags), so a release
   binary carried `/opt/homebrew/lib/libblake3.a` into the user's link and
   failed wherever that file was missing.  The .so now compiles the vendored
   portable BLAKE3 instead: it must DEFINE blake3_hasher_init and name no
   libblake3 among its dynamic dependencies.  (A static archive leaves no
   load command, so the dependency check alone would not catch the old
   bug; it guards the -lblake3 dylib tier.  The real proof is that no host
   flags reach the link at all, which only a release build on a machine
   without the archive exercises.) *)
let test_runtime_so_carries_vendored_blake3 () =
  match march_bin () with
  | None ->
    Alcotest.(check pass) "runtime .so blake3 (skipped: no main.exe)" () ()
  | Some bin ->
    let (code, out) = run_jit_repl ~backend:"clang" bin ["1 + 1"; ":quit"] in
    Alcotest.(check int)
      (Printf.sprintf "populating REPL session exits 0 (output: %s)" out) 0 code;
    let cache_dir = Filename.concat (Lazy.force session_home) ".cache/march" in
    let runtimes =
      (try Sys.readdir cache_dir with Sys_error _ -> [||]) |> Array.to_list
      |> List.filter (fun f ->
          contains ~needle:"libmarch_runtime" f && Filename.check_suffix f ".so")
      |> List.map (Filename.concat cache_dir) in
    let capture cmd =
      let ic = Unix.open_process_in (cmd ^ " 2>&1") in
      let buf = Buffer.create 4096 in
      (try while true do Buffer.add_channel buf ic 1 done
       with End_of_file -> ());
      ignore (Unix.close_process_in ic);
      Buffer.contents buf in
    let is_macos = Sys.file_exists "/System/Library/CoreServices" in
    if runtimes = [] then
      Alcotest.(check pass) "runtime .so blake3 (skipped: no cached runtime)" () ()
    else
      List.iter (fun so ->
          let q = Filename.quote so in
          let deps =
            if is_macos then capture ("otool -L " ^ q)
            else capture ("objdump -p " ^ q ^ " | grep NEEDED") in
          Alcotest.(check bool)
            (Printf.sprintf "%s links no host libblake3:\n%s" so deps)
            false (contains ~needle:"blake3" deps);
          let syms =
            capture ((if is_macos then "nm -gU " else "nm -g --defined-only ") ^ q) in
          Alcotest.(check bool)
            (Printf.sprintf "%s defines blake3_hasher_init" so)
            true (contains ~needle:"blake3_hasher_init" syms))
        runtimes

(* Regression: mutually tail-recursive functions must become a LOOP under
   --jit, exactly as they do when compiled.

   [Llvm_repl.emit_fns_fragment] used to emit every function individually,
   never calling [Llvm_tco.find_mutual_tco_groups] /
   [emit_mutual_tco_group] the way [Llvm_emit.emit_module] does.  A
   mutual tail-call cycle therefore compiled to real native recursion in a
   JIT fragment, burning one frame per iteration.  Fragments run on a green
   thread capped at MARCH_STACK_MAX (1 MiB, runtime/march_scheduler.h), so a
   few thousand iterations ran off the stack reservation and the scheduler's
   guard-page handler killed the process via `_exit(128 + sig)` — a bare exit
   138 with NO output and no backtrace.

   `JsonStream`'s tokenizer (`go` / `free_byte` / `str_byte` / `num_byte` /
   `lit_byte` / …) is exactly such a cycle, advancing one input byte per
   mutual tail call, so the default 64 KiB `feed` chunk below needs ~65k
   iterations — far past the cliff.  This is the reduced
   bench/interp/json_stream.march, kept at ITS record count and chunk size so
   the assertion below is the benchmark's own cross-checked value.

   The assertion must pin BOTH halves: exit 0 (the crash was a signal death,
   which produces no output at all) and the checksum (a stack-starved run
   that somehow limped to completion would still be wrong). *)
let jit_file_json_stream_src = {|mod JitFileJsonStream do
  needs IO.Console

pfn build_records(n, acc) do
  if n <= 0 do acc
  else
    build_records(n - 1,
      Cons("{\"id\": " ++ to_string(n) ++ ", \"name\": \"user-" ++ to_string(n)
           ++ "\", \"active\": true, \"tags\": [1, 2, 3]}\n", acc))
  end
end

fn main() needs IO.Console do
  let n = 2000
  let src = string_join(build_records(n, Nil), "")
  let total = run_chunked(src, 0, JsonStream.start_ndjson(), 0)
  println("checksum=" ++ to_string(total))
end

pfn run_chunked(src, off, st, n) do
  let sz = string_byte_length(src)
  if off >= sz do
    match JsonStream.finish(st) do
    Err(_) -> 0 - 1
    Ok(evs) -> n + count_list(evs)
    end
  else
    let take = if sz - off < 65536 do sz - off else 65536 end
    match JsonStream.feed(st, string_slice(src, off, take)) do
    Err(_) -> 0 - 1
    Ok((evs, st2)) -> run_chunked(src, off + take, st2, n + count_list(evs))
    end
  end
end

pfn count_list(evs) do
  count_go(evs, 0)
end

pfn count_go(evs, acc) do
  match evs do
  Nil -> acc
  Cons(_, t) -> count_go(t, acc + 1)
  end
end

end
|}

let test_jit_file_mutual_tco_no_stack_overflow () =
  if not (clang_available ()) then ()
  else begin
    let (out, code) = run_jit_file ~env_prefix:"" jit_file_json_stream_src in
    if contains ~needle:"libLLVM not found" out then ()
    else
      check_jit_file ~label:"--jit mutual-TCO (JsonStream tokenizer)"
        (out, code) ["checksum=28000"]
  end

(* ── stdlib ADT constructor tags ─────────────────────────────────────
   A stdlib constructor typed at the REPL used to be built with tag 0 and
   every `match` arm compared against 0, so the FIRST arm always won:

     match Logger.Warn do Logger.Debug -> 0 | Logger.Info -> 1
                        | Logger.Warn -> 2 | Logger.Error -> 3 end
       JIT:    0   (wrong — and wrong for Info and Error too)
       interp: 2

   A wrong answer, not a rendering defect.  Cause: the warm-cache startup
   path dlopens the prelude .so without lowering stdlib to TIR, so no stdlib
   type_def reached the expression fragment's `~types` list and codegen's
   ctor_entry lookup took its `ce_tag = 0` default; the cold path lowered but
   then dropped tm_types on the floor.  See
   specs/progress/2026-08-24-repl-jit-stdlib-adt-ctor-tags.md.

   Run TWICE against the same HOME on purpose: the first session may build
   the prelude cache (cold), the second is guaranteed to hit it (warm), and
   the warm path is the one that was broken. *)

let stdlib_ctor_tags_session =
  [ "match Logger.Debug do Logger.Debug -> 0 | Logger.Info -> 1 | Logger.Warn -> 2 | Logger.Error -> 3 end";
    "match Logger.Info do Logger.Debug -> 0 | Logger.Info -> 1 | Logger.Warn -> 2 | Logger.Error -> 3 end";
    "match Logger.Warn do Logger.Debug -> 0 | Logger.Info -> 1 | Logger.Warn -> 2 | Logger.Error -> 3 end";
    "match Logger.Error do Logger.Debug -> 0 | Logger.Info -> 1 | Logger.Warn -> 2 | Logger.Error -> 3 end";
    "match Http.Post do Http.Get -> \"get\" | Http.Post -> \"post\" | _ -> \"other\" end";
    "Http.Post" ]

let check_stdlib_ctor_tags ~label (out, code) =
  Alcotest.(check int) (label ^ ": REPL exit code") 0 code;
  (* Each level must reach its OWN arm.  All four asserted together: with the
     bug every one of them answered 0, so checking only Debug (which answers
     0 correctly by luck, being variant 0) would pass on the broken build. *)
  List.iter (fun (needle, what) ->
    if not (contains ~needle out) then
      Alcotest.failf "%s: expected %s (%s) in session output, got:\n%s"
        label needle what out)
    [ "= 0", "Logger.Debug -> 0";
      "= 1", "Logger.Info -> 1";
      "= 2", "Logger.Warn -> 2";
      "= 3", "Logger.Error -> 3";
      "= \"post\"", "match Http.Post takes the Post arm";
      "= Post", "Http.Post renders as its constructor, not #<tag:N>" ]

let test_repl_stdlib_ctor_tags_jit () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    (* Cold (or at least first) session — also writes the prelude cache. *)
    check_stdlib_ctor_tags ~label:"JIT, first session"
      (run_repl_session ~env_prefix:"" stdlib_ctor_tags_session);
    (* Warm session against the same HOME: the cache-hit path. *)
    check_stdlib_ctor_tags ~label:"JIT, warm cache"
      (run_repl_session ~env_prefix:"" stdlib_ctor_tags_session)
  end

(* Parity control: the tree-walking interpreter was always right here, so a
   failure in THIS case means the witness itself broke, not the JIT. *)
let test_repl_stdlib_ctor_tags_interp () =
  check_stdlib_ctor_tags ~label:"interpreter mode"
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" stdlib_ctor_tags_session)

(* ── Floats at the JIT prompt (2026-09-24) ──────────────────────────────
   Two bugs, one session.  specs/progress/2026-09-24-jit-to-list-float.md.

   1. Printer: a Float in an ERASED slot (a List's Cons head, Option/Result
      payload, tuple slot) is a march_alloc_float box pointer, but the REPL
      printer read the slot as raw double bits, so every List(Float) printed
      denormal garbage (`[2.15e-313, 2.15e-313, ...]`) while `List.head` of
      the same list printed the right value.

   2. Slot release: a Float result is stored in the "v" slot as raw bits; the
      NEXT heap-returning expression decrc'd the old slot word as a pointer
      (IS_HEAP_PTR passes 3.5's bits), so `get_float` then `to_list_float`
      — or just `3.5` then `[1, 2]` — SIGSEGV'd the REPL (exit 139).

   Non-integral values on purpose: the JIT prints `%g` (2.0 -> "2") while
   the interpreter prints "2.", and neither spelling should be pinned here. *)

let float_session =
  [ "let a = NativeArray.from_list_float([3.5, 1.25, 0.5])";
    "NativeArray.get_float(a, 0)";
    "NativeArray.to_list_float(a)";
    "NativeArray.to_list_f32(NativeArray.from_list_f32([3.5, 0.25]))";
    "Some(2.5)";
    "(1.5, 7)";
    "[Some(0.75)]" ]

let check_float_session ~label (out, code) =
  Alcotest.(check int)
    (Printf.sprintf "%s: REPL exit code (139 = SIGSEGV from the slot release; output: %s)"
       label out) 0 code;
  List.iter (fun (needle, what) ->
    if not (contains ~needle out) then
      Alcotest.failf "%s: expected %s (%s) in session output, got:\n%s"
        label needle what out)
    [ "= 3.5", "get_float reads the element";
      "= [3.5, 1.25, 0.5]", "to_list_float after a Float result";
      "= [3.5, 0.25]", "to_list_f32";
      "= Some(2.5)", "Option(Float) payload";
      "= (1.5, 7)", "tuple Float slot";
      "= [Some(0.75)]", "nested erased Float" ]

let test_repl_floats_jit () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else
    check_float_session ~label:"JIT"
      (run_repl_session ~env_prefix:"" float_session)

(* ── A stdlib Int result printed tagged (2026-11-11) ──────────────────
   specs/progress/2026-11-11-repl-int-result-printed-tagged.md.
   [Presence.entry_count] calls [list_len_pr], defined below a [type]
   declaration, and the checker gave it the type [PresenceEntry -> b]: the
   REPL then printed its Int result as the tagged word (5 for 2), and
   [let k = ...] followed by [k] segfaulted. *)
let stdlib_int_result_session =
  [ {|Presence.entry_count(Presence.make_entry([Presence.make_meta(1, "{}"), Presence.make_meta(2, "{}")]))|};
    {|let k = Presence.entry_count(Presence.make_entry([]))|};
    "k + 40" ]

let test_repl_stdlib_int_result_jit () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    let (out, code) = run_repl_session ~env_prefix:"" stdlib_int_result_session in
    Alcotest.(check int)
      (Printf.sprintf "REPL exit code (output: %s)" out) 0 code;
    List.iter (fun (needle, what) ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %s (%s) in session output, got:\n%s" needle what out)
      [ "= 2\n", "entry_count of two metas, untagged";
        "val k = 0", "the let binding";
        "= 40", "k read back from its slot" ]
  end

(* ── A registry-loaded module's function has its annotated type ────────
   specs/progress/2026-11-25-registry-loaded-module-fn-untyped.md.
   A function of a lazily loaded module (LazyNicheProbe, the only one) was
   bound as a fresh type variable, so any call typechecked: the ill-typed
   call below was accepted and crashed the REPL (exit 139), and the well-typed
   one printed its Int result as the tagged word (15 for 7). *)
let test_repl_registry_fn_is_typed () =
  if not (clang_available ()) then ()
  else begin
    let (out, code) = run_repl_session ~env_prefix:""
        [ "LazyNicheProbe.first_or([7, 8], 3)";
          {|LazyNicheProbe.first_or(true, "x")|};
          "1 + 1";
          (* binding the result used to be "unbound variable" at run time *)
          "let n = LazyNicheProbe.first_or([7, 8], 3)" ] in
    Alcotest.(check int)
      (Printf.sprintf "REPL exit code (output: %s)" out) 0 code;
    List.iter (fun (needle, what) ->
      if not (contains ~needle out) then
        Alcotest.failf "expected %s (%s) in session output, got:\n%s" needle what out)
      [ "= 7\n", "first_or's Int result, untagged";
        "expected `List(Int)` but got `Bool`", "the ill-typed call is a type error";
        "= 2\n", "the session goes on after the type error";
        "val n = 7", "a let of the call binds its result" ]
  end

(* The same in a batch check: `march --check` refuses the ill-typed call. *)
let test_check_registry_fn_is_typed () =
  let f = Filename.temp_file "march_registry_fn" ".march" in
  let out_path = Filename.temp_file "march_registry_fn" ".out" in
  let oc = open_out f in
  output_string oc {|mod Main do
  needs IO.Console
  fn main() needs IO.Console do
    println(to_string(LazyNicheProbe.first_or(true, "x")))
  end
end
|};
  close_out oc;
  let code = Sys.command (Printf.sprintf "HOME=%s %s --check %s > %s 2>&1"
      (Filename.quote (Lazy.force session_home)) (Filename.quote main_exe)
      (Filename.quote f) (Filename.quote out_path)) in
  let ic = open_in_bin out_path in
  let out = really_input_string ic (in_channel_length ic) in
  close_in ic;
  (try Sys.remove f with _ -> ());
  (try Sys.remove out_path with _ -> ());
  Alcotest.(check int) (Printf.sprintf "--check exit code (output: %s)" out) 1 code;
  if not (contains ~needle:"expected `List(Int)` but got `Bool`" out) then
    Alcotest.failf "--check: expected the argument's type error, got:\n%s" out

(* ── Local REPL fragment leaks (2026-10-11) ───────────────────────────
   specs/progress/2026-10-08-repl-jit-fragment-leaks.md.  The local REPL's
   fragments ran Perceus without [Drop.run], so a [dec_rc] of a list the
   code did not take apart freed its top cell and orphaned the rest:
   `string_length(to_string(List.range(1, 100)))` left ~200 objects per
   input.  The remote shell had the same causes and was fixed first.

   Each input runs once as a warm-up, then three times between two
   `live_allocs()` readings; the readings must agree.  The inputs read
   heap bindings ([xs], [k]) through the slot bridge and build capturing
   closures, so the other two ported fixes run on the measured path too. *)
let repl_leak_session =
  [ "let k = 500";
    "let xs = List.range(1, 1000)";
    "string_length(to_string(List.range(1, 100)))";
    "List.length(List.filter(xs, fn x -> x > k))";
    "List.length(List.map(xs, fn x -> x + k))";
    "live_allocs()";
    "string_length(to_string(List.range(1, 100)))";
    "string_length(to_string(List.range(1, 100)))";
    "string_length(to_string(List.range(1, 100)))";
    "List.length(List.filter(xs, fn x -> x > k))";
    "List.length(List.filter(xs, fn x -> x > k))";
    "List.length(List.filter(xs, fn x -> x > k))";
    "List.length(List.map(xs, fn x -> x + k))";
    "List.length(List.map(xs, fn x -> x + k))";
    "List.length(List.map(xs, fn x -> x + k))";
    "live_allocs()";
    "List.length(xs)" ]

let test_repl_fragment_leaks_jit () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    let (out, code) = run_repl_session ~env_prefix:"" repl_leak_session in
    Alcotest.(check int) (Printf.sprintf "REPL exit code (output: %s)" out) 0 code;
    (* The two `live_allocs()` results are the "= N" answers of inputs 6
       and 16 (the "march(N)> " prompt numbers the inputs). *)
    let answer n =
      let re = Str.regexp (Printf.sprintf "march(%d)> = \\([0-9]+\\)" n) in
      (try ignore (Str.search_forward re out 0)
       with Not_found -> Alcotest.failf "no answer for input %d in:\n%s" n out);
      int_of_string (Str.matched_group 1 out) in
    let before = answer 6 and after = answer 16 in
    Alcotest.(check int)
      (Printf.sprintf "live objects left by nine REPL inputs (%d -> %d)" before after)
      0 (after - before);
    if not (contains ~needle:"march(17)> = 999" out) then
      Alcotest.failf "the binding read back after the inputs, got:\n%s" out
  end

(* Parity control: the interpreter was always right, so a failure here means
   the witness broke, not the JIT. *)
let test_repl_floats_interp () =
  check_float_session ~label:"interpreter mode"
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" float_session)

(* ── Native-REPL quirks found by the doc-example checks (2026-11-18) ────
   specs/progress/2026-11-18-native-repl-quirks.md.  Each session below
   failed on main before its fix.

   [check_quirk_session] requires every [present] needle and no [absent]
   one.  Under ORC the session runs only when libLLVM loads. *)
let check_quirk_session ~label ~present ~absent (out, code) =
  Alcotest.(check int)
    (Printf.sprintf "%s: REPL exit code (output: %s)" label out) 0 code;
  List.iter (fun (needle, what) ->
      if not (contains ~needle out) then
        Alcotest.failf "%s: expected %S (%s) in session output, got:\n%s"
          label needle what out) present;
  List.iter (fun (needle, what) ->
      if contains ~needle out then
        Alcotest.failf "%s: did not expect %S (%s) in session output, got:\n%s"
          label needle what out) absent

let run_quirk_session ~label ~env_prefix ~present ~absent lines =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    let (out, code) = run_repl_session ~env_prefix lines in
    if env_prefix = "MARCH_JIT_BACKEND=orc" && contains ~needle:"libLLVM not found" out
    then ()
    else check_quirk_session ~label ~present ~absent (out, code)
  end

(* Unit was lowered as the empty tuple, which the result printer's
   small-word fallback showed as its tagged word: `= 1`. *)
let test_repl_unit_prints_unit () =
  run_quirk_session ~label:"unit" ~env_prefix:""
    ~present:[ "= ()\n", "a unit result" ]
    ~absent:[ "= 1\n", "unit printed as its tagged word" ]
    [ "()"; "let u = ()"; "u" ]

(* Two causes, one symptom: (1) the REPL registered no stdlib [impl], so
   `Some(1) == Some(1)` did not typecheck at all; (2) every `==` fragment
   defined `__march_eq_<ty>` again, ORC rejected the duplicate, and the
   REPL silently re-ran the input in the interpreter, whose Vault tables are
   not the JIT's: the second `Vault.get(c, "h") == Some(1)` was false.  The
   list-then-option pair is the record-list shape of the original report
   (its helper for the element type is defined twice too). *)
let vault_eq_session =
  [ {|let c : Vault(Int) = Authority.must(Vault.new("quirks"))|};
    {|Vault.set(c, "h", 1)|};
    {|Vault.get(c, "h") == Some(1)|};
    {|Vault.get(c, "h") == Some(1)|};
    {|[Vault.get(c, "h")] == [Some(1)]|};
    {|Vault.get(c, "h") == Some(1)|};
    {|Vault.get(c, "h") == Some(2)|};
    "[1, 2] == [1, 2]" ]

let vault_eq_expect ~label ~env_prefix =
  run_quirk_session ~label ~env_prefix
    ~present:[ "= true\n", "an equal comparison";
               "= false\n", "the unequal Some(2)" ]
    ~absent:[ "does not implement interface", "a stdlib Eq impl unknown to the REPL";
              "jit error", "a fragment that failed to compile" ]
    vault_eq_session

let test_repl_vault_eq_orc () =
  vault_eq_expect ~label:"orc" ~env_prefix:"MARCH_JIT_BACKEND=orc"

let test_repl_vault_eq_clang () =
  vault_eq_expect ~label:"clang" ~env_prefix:"MARCH_JIT_BACKEND=clang"

(* The four `true`s and two `false`s in order: [vault_eq_expect]'s
   needles cannot see that the fourth comparison stayed true. *)
let test_repl_vault_eq_order () =
  if not (clang_available ()) then ()
  else begin
    let (out, _) = run_repl_session ~env_prefix:"" vault_eq_session in
    let answers = List.filter_map (fun l ->
        let l = String.trim l in
        match String.index_opt l '=' with
        | Some i when String.length l > i + 2 ->
          let v = String.trim (String.sub l (i + 1) (String.length l - i - 1)) in
          if v = "true" || v = "false" then Some v else None
        | _ -> None) (String.split_on_char '\n' out) in
    Alcotest.(check (list string)) ("== answers in order; output:\n" ^ out)
      [ "true"; "true"; "true"; "true"; "false"; "true" ] answers
  end

(* specs/progress/2026-11-11-repl-eq-on-option-list-result-rejected.md: the
   todo's own repro.  `==` on Option, List and Result literals failed fragment
   typechecking ("does not implement interface Eq") until the REPL registered
   the stdlib impls (#1294).  The Vault session above has no Result and no
   bare-literal Option; this pins all three plus the tuple control, in order. *)
let stdlib_eq_session =
  [ "Some(1) == Some(1)"; "[1] == [1]"; "Ok(1) == Ok(1)"; "(1, 2) == (1, 2)";
    "Some(1) == None"; "[1] == [2]"; "Ok(1) == Err(1)" ]

let test_repl_stdlib_eq_literals () =
  if not (clang_available ()) then ()
  else begin
    let (out, _) = run_repl_session ~env_prefix:"" stdlib_eq_session in
    Alcotest.(check bool)
      ("no stdlib Eq impl unknown to the REPL; output:\n" ^ out) false
      (contains ~needle:"does not implement interface" out);
    let answers = List.filter_map (fun l ->
        let l = String.trim l in
        match String.index_opt l '=' with
        | Some i when String.length l > i + 2 ->
          let v = String.trim (String.sub l (i + 1) (String.length l - i - 1)) in
          if v = "true" || v = "false" then Some v else None
        | _ -> None) (String.split_on_char '\n' out) in
    Alcotest.(check (list string)) ("== on Option/List/Result literals; output:\n" ^ out)
      [ "true"; "true"; "true"; "true"; "false"; "false"; "false" ] answers
  end

(* OCaml's [%S] spelled every byte >= 0x80 as a decimal escape, in both
   REPLs: "café" printed as "caf\195\169". *)
let non_ascii_session = [ {|"café"|}; {|["naïve", "a\tb"]|} ]
let non_ascii_present =
  [ {|= "café"|}, "a UTF-8 String result";
    {|= ["naïve", "a\tb"]|}, "UTF-8 in a list, a tab still escaped" ]

let test_repl_non_ascii_jit () =
  run_quirk_session ~label:"JIT" ~env_prefix:""
    ~present:non_ascii_present ~absent:[ "\\195", "a decimal byte escape" ]
    non_ascii_session

let test_repl_non_ascii_interp () =
  check_quirk_session ~label:"interpreter mode"
    ~present:non_ascii_present ~absent:[ "\\195", "a decimal byte escape" ]
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" non_ascii_session)

(* A panic went to the runtime's unhandled path: report, exit(1), and the
   rest of the session was never read.  Now it is reported like the
   interpreter REPL's and the session goes on; a panicking `let` binds
   nothing. *)
let test_repl_panic_continues () =
  run_quirk_session ~label:"panic" ~env_prefix:""
    ~present:[ "runtime error: panic: boom", "the panic, reported";
               "= 2\n", "the input after the panic";
               "runtime error: panic: in let", "a panicking let";
               "val q = 7", "a let after it";
               "= 8\n", "q read back" ]
    ~absent:[ "The program panicked", "the runtime's exit report" ]
    [ {|panic("boom")|}; "1 + 1"; {|let p = panic("in let")|};
      "let q = 7"; "q + 1" ]

(* The guard above caught the panic but left the authority slot as the panic
   found it: after a panic inside a function with a `needs` clause, every
   later input ran under that function's needs. The interpreter REPL puts the
   launch authority back (its frames restore on the way out); so must this
   one. specs/progress/2026-11-24-repl-jit-panic-leaves-frame-authority.md *)
let panic_authority_session =
  [ "fn probe(t : String) : String do\n\
    \  match Authority.check(\"IO.FileRead\", t) do\n\
    \  Ok(_) -> \"allowed \" ++ t\n\
    \  Err(e) -> Authority.describe(e)\n\
    \  end\n\
     end";
    "fn boom(p : String) : Int needs IO.FileRead(\"/srv/\") do\n\
    \  panic(\"boom \" ++ probe(p))\n\
     end";
    {|probe("/etc/hosts")|}; {|boom("/etc/hosts")|}; {|probe("/etc/hosts")|};
    {|probe("/etc/passwd")|} ]

let panic_authority_present =
  [ "runtime error: panic: boom IO.FileRead", "the panic, raised inside the frame";
    {|= "allowed /etc/passwd"|}, "the launch authority after the panic" ]
let panic_authority_absent =
  [ {|= "IO.FileRead|}, "an input answered under the panicked function's needs" ]

let test_repl_panic_restores_authority_jit () =
  run_quirk_session ~label:"panic authority (JIT)" ~env_prefix:""
    ~present:panic_authority_present ~absent:panic_authority_absent
    panic_authority_session

let test_repl_panic_restores_authority_interp () =
  check_quirk_session ~label:"panic authority (interpreter mode)"
    ~present:panic_authority_present ~absent:panic_authority_absent
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" panic_authority_session)

(* ── Negative Ints in a tagged slot (2026-10-14) ───────────────────────
   specs/progress/2026-10-14-repl-jit-negative-tagged-int.md.

   The JIT REPL printer untagged a tagged scalar word ((v<<1)|1) with a
   LOGICAL shift, so every negative Int inside a List / Option / tuple /
   ctor payload printed as max_int-ish garbage: `[-1]` showed
   `[9223372036854775807]`, and so did
   `NativeArray.to_list_i32(NativeArray.from_list_i32([3, -1, 2]))`.  The
   runtime and the generated code were right all along (a bare `-1`, or
   `get_i32`, printed fine); only the printer was wrong. *)

let negative_int_session =
  [ "NativeArray.to_list_i32(NativeArray.from_list_i32([3, -1, 2]))";
    "NativeArray.to_list_i32(NativeArray.sort_i32(NativeArray.from_list_i32([30, -10, 20])))";
    "NativeArray.get_i32(NativeArray.from_list_i32([3, -7, 2]), 1)";
    "NativeArray.to_list_i32(NativeArray.make_i32(2, -5))";
    "NativeArray.to_list_u8(NativeArray.from_list_u8([3, -1, 256]))";
    "Some(-42)";
    "(-3, 4)";
    "[[-8, 9]]" ]

let check_negative_int_session ~label (out, code) =
  Alcotest.(check int) (Printf.sprintf "%s: REPL exit code (output: %s)" label out) 0 code;
  List.iter (fun (needle, what) ->
    if not (contains ~needle out) then
      Alcotest.failf "%s: expected %s (%s) in session output, got:\n%s"
        label needle what out)
    [ "= [3, -1, 2]", "from_list_i32 / to_list_i32 round trip";
      "= [-10, 20, 30]", "sort_i32 with a negative element";
      "= -7", "get_i32 of a negative element";
      "= [-5, -5]", "make_i32 with a negative fill";
      "= [3, 255, 0]", "u8 wraps -1 to 255";
      "= Some(-42)", "Option(Int) payload";
      "= (-3, 4)", "tuple Int slot";
      "= [[-8, 9]]", "nested List(Int)" ];
  if contains ~needle:"922337203685477" out then
    Alcotest.failf "%s: a negative Int was untagged with a logical shift:\n%s" label out

let test_repl_negative_ints_jit () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else
    check_negative_int_session ~label:"JIT"
      (run_repl_session ~env_prefix:"" negative_int_session)

(* Parity control: the interpreter was always right. *)
let test_repl_negative_ints_interp () =
  check_negative_int_session ~label:"interpreter mode"
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" negative_int_session)

(* ── `to_string` on a generic container (2026-09-25) ───────────────────
   specs/progress/2026-09-25-jit-file-to-string-list.md.

   Every `to_string`/`show` of a List, Option, Result or tuple was an
   internal compiler error under --jit AND at the JIT prompt (exit 3,
   `Ambiguous_iface_call ... Show$List.show`), while the interpreter and
   --compile printed the value.  The prelude's generic Show impls
   (`impl Show(List(a)) when Show(a)` &c.) are never in the precompiled
   prelude .so -- Mono only emits specialisations -- and Lower registered
   stdlib-context impls WITHOUT lowering their bodies, so no fragment ever
   had a body to specialise and the bare `Show$List.show` reached LLVM emit.

   Every shape is asserted: all of them failed, not only Float lists.  The
   `2.` spelling is Show$Float's (to_string goes through the impl, not the
   REPL printer), and matches the interpreter and --compile. *)
let jit_file_to_string_src = {|mod JitFileToString do
  needs IO.Console
  fn main() needs IO.Console do
    let xs = NativeArray.to_list_float(NativeArray.from_list_float([3.5, 1.25, 2.0]))
    println(to_string(xs))
    println(to_string([1, 2, 3]))
    println(to_string(["a", "b"]))
    println(to_string(Some(7)))
    let r : Result(Int, String) = Err("no")
    println(to_string(r))
    println(to_string((1, 2.5)))
    println(to_string([[1, 2], [3]]))
    println(to_string([Some(1), None]))
  end
end
|}

let test_jit_file_to_string_generic () =
  if not (clang_available ()) then ()  (* skip: stdlib precompile needs clang *)
  else begin
    let (out, code) = run_jit_file ~env_prefix:"" jit_file_to_string_src in
    if contains ~needle:"libLLVM not found" out then ()
    else
      check_jit_file ~label:"--jit to_string of generic containers" (out, code)
        [ "[3.5, 1.25, 2.]"; "[1, 2, 3]"; "[\"a\", \"b\"]"; "Some(7)"; "Err(\"no\")";
          "(1, 2.5)"; "[[1, 2], [3]]"; "[Some(1), None]" ]
  end

let to_string_session =
  [ "to_string([1, 2])";
    "to_string(Some(2))";
    "to_string((1, 2.5))" ]

let check_to_string_session ~label (out, code) =
  Alcotest.(check int) (label ^ ": REPL exit code") 0 code;
  if contains ~needle:"Ambiguous_iface_call" out then
    Alcotest.failf "%s: unresolved Show dispatch:\n%s" label out;
  List.iter (fun needle ->
    if not (contains ~needle out) then
      Alcotest.failf "%s: expected %s in session output, got:\n%s"
        label needle out)
    [ "= \"[1, 2]\""; "= \"Some(2)\""; "= \"(1, 2.5)\"" ]

let test_repl_to_string_generic_jit () =
  if not (clang_available ()) then ()
  else
    check_to_string_session ~label:"JIT"
      (run_repl_session ~env_prefix:"" to_string_session)

(* Parity control: the interpreter was always right. *)
let test_repl_to_string_generic_interp () =
  check_to_string_session ~label:"interpreter mode"
    (run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" to_string_session)

(* ── Atoms inside a value at the JIT prompt (2026-10-14) ────────────────
   specs/progress/2026-10-14-repl-atom-payload-segfault.md.  Two bugs:

   1. Printer: [Repl_jit.pp_word] had no Atom arm, so an atom in a cell
      (`Err(:invalid)`, `[:a, :b]`, `(:a, 1)`) fell through to
      [pp_heap_value], which read a constructor tag at the atom's HASH:
      the REPL died with SIGSEGV (exit 139).  A bare `:a` printed only
      because its fragment failed to emit and fell back to the interpreter.
      `UUID.parse` is the original report: the atom comes from a
      precompiled stdlib fn, so its name is only in the runtime's table.

   2. Codegen: `Some(:a)` with a LITERAL atom was allocated as a boxed cell
      (the literal's type fell to TUnit, niche-unsafe) while every decode
      site reads Option(Atom) as a niche, and [Kind.payload_needs_tag] said
      an atom is stored untagged though [Llvm_ctx.coerce] tags it.  The
      [--compile] case below pins it: `x == :a` was false and
      `to_string` printed `Some(:<atom>)`. *)

let atom_session =
  [ "Err(:invalid)";
    "Ok(:a)";
    "Some(:b)";
    "[:c, :d]";
    "(:e, 1)";
    "[Some(:f), None]";
    "UUID.parse(\"not-a-uuid\")";
    (* Payload atoms, printed as a value and by the program.  The value
       printer read the slots itself and could not name a tuple or a list
       (`t(#<tag:0>)`); `println` could not name an atom of its own fragment
       (`<atom>(42)`)
       (specs/progress/2026-12-20-jit-repl-payload-atom-render.md). *)
    ":t((1 + 1, \"s\"))";
    "[:u([1 + 1])]";
    "let p = :w(Some(2 + 3), [true], :k)";
    "p";
    "println(p)";
    "println(:x(40 + 2))";
    "to_string(:y(40 + 2))";
    "p == :w(Some(5), [true], :k)" ]

let atom_expected =
  [ "= Err(:invalid)"; "= Ok(:a)"; "= Some(:b)"; "= [:c, :d]"; "= (:e, 1)";
    "= [Some(:f), None]"; "= t((2, \"s\"))"; "= [u([2])]";
    "= w(Some(5), [true], :k)"; "> w(Some(5), [true], :k)"; "x(42)";
    "= \"y(42)\""; "= true" ]

let test_repl_atoms_orc () =
  check_session "orc atom payloads" atom_session atom_expected

let test_repl_atoms_clang () =
  if not (clang_available ()) then ()
  else
    check_session ~backend:"clang" "clang atom payloads" atom_session
      atom_expected

(* Parity control: the interpreter was always right. *)
let test_repl_atoms_interp () =
  let (out, code) =
    run_repl_session ~env_prefix:"MARCH_REPL_INTERP=1" atom_session in
  Alcotest.(check int) ("interpreter atom payloads: exit code; " ^ out) 0 code;
  List.iter (fun needle ->
      if not (contains ~needle out) then
        Alcotest.failf "interpreter atom payloads: expected %S, got:\n%s"
          needle out)
    atom_expected

let option_atom_src = {|mod OptionAtom do
  needs IO.Console
  fn pick(b : Bool) : Option(Atom) do
    if b do Some(:a) else None end
  end
  fn main() needs IO.Console do
    match pick(true) do
      Some(x) -> println("matched=" ++ to_string(x == :a))
      None -> println("matched=none")
    end
    println(to_string(pick(true)))
    println(to_string([Some(:c), None]))
  end
end
|}

(* AOT, not --jit: the boxed-encode/niche-decode split needs [pick] inlined
   into [main] at --compile's optimisation level; under --jit the same
   program happened to match correctly even before the fix. *)
let test_compiled_option_atom () =
  if not (clang_available ()) then ()
  else begin
    let src = Filename.temp_file "march_option_atom" ".march" in
    let exe = Filename.temp_file "march_option_atom" ".exe" in
    let out_path = Filename.temp_file "march_option_atom" ".out" in
    let oc = open_out src in
    output_string oc option_atom_src;
    close_out oc;
    let cmd =
      Printf.sprintf "HOME=%s %s --compile -o %s %s > /dev/null 2>&1 && %s > %s 2>&1"
        (Filename.quote (Lazy.force session_home)) (Filename.quote main_exe)
        (Filename.quote exe) (Filename.quote src) (Filename.quote exe)
        (Filename.quote out_path) in
    let code = Sys.command cmd in
    let ic = open_in_bin out_path in
    let out = really_input_string ic (in_channel_length ic) in
    close_in ic;
    List.iter (fun f -> try Sys.remove f with _ -> ()) [src; exe; out_path];
    check_jit_file ~label:"--compile Option(Atom) niche" (out, code)
      [ "matched=true"; "Some(:a)"; "[Some(:c), None]" ]
  end

let () =
  Alcotest.run "march_jit" [
    "jit", [
      Alcotest.test_case "dlopen_libc" `Quick test_dlopen_libc;
      Alcotest.test_case "orc_available" `Quick test_orc_available_never_raises;
      Alcotest.test_case "shell emit_object targets" `Quick test_emit_object_targets;
      Alcotest.test_case "prelude .so loads cross-process" `Slow
        test_prelude_so_loads_cross_process;
      Alcotest.test_case "runtime .so carries vendored blake3" `Slow
        test_runtime_so_carries_vendored_blake3;
      Alcotest.test_case "orc_two_consecutive_fns" `Slow
        test_orc_two_consecutive_fns;
      Alcotest.test_case "repl does not echo a capability operation's Ok(())" `Quick
        test_repl_quiet_cap_ok;
      Alcotest.test_case "orc_lazy_int_normalisation" `Slow
        test_orc_lazy_int_normalisation;
      Alcotest.test_case "orc_fn_after_let_lambda" `Slow
        test_orc_fn_after_let_lambda;
      Alcotest.test_case "clang_fn_calls_prior_fn" `Slow
        test_clang_fn_calls_prior_fn;
      Alcotest.test_case "orc_fn_calls_prior_fn" `Slow
        test_orc_fn_calls_prior_fn;
      Alcotest.test_case "clang_fn_calls_let_lambda" `Slow
        test_clang_fn_calls_let_lambda;
      Alcotest.test_case "orc_fn_calls_let_lambda" `Slow
        test_orc_fn_calls_let_lambda;
      Alcotest.test_case "REPL keeps a named Vault's annotated type" `Slow
        test_repl_named_vault;
    ];
    "repl_session", [
      Alcotest.test_case "a module's FFI extern runs (clang JIT)" `Slow
        test_repl_module_extern_clang;
      Alcotest.test_case "a module matches stdlib constructors (clang JIT)" `Slow
        test_repl_module_stdlib_ctor_clang;
      Alcotest.test_case "a same-named type keeps stdlib constructor tags (clang JIT)" `Slow
        test_repl_colliding_type_keeps_stdlib_tags_clang;
      Alcotest.test_case "MARCH_REPL_INTERP=0 runs the JIT" `Slow
        test_repl_interp_zero_is_jit;
      Alcotest.test_case "a cold start compiles a tiered prelude" `Slow
        test_repl_tiered_prelude;
      Alcotest.test_case "a let's right-hand side runs once (clang JIT)" `Slow
        test_repl_let_once_clang;
      Alcotest.test_case "a let's right-hand side runs once (ORC JIT)" `Slow
        test_repl_let_once_orc;
      Alcotest.test_case "a let's right-hand side runs once (interpreter)" `Quick
        test_repl_let_once_interp;
      Alcotest.test_case "fields of a record of unknown shape (clang JIT)" `Slow
        test_repl_unknown_record_clang;
      Alcotest.test_case "fields of a record of unknown shape (ORC JIT)" `Slow
        test_repl_unknown_record_orc;
      Alcotest.test_case "module typed at the prompt is callable (clang JIT)" `Slow
        test_repl_typed_module_clang;
      Alcotest.test_case "prompt module with needs and a capability call (clang JIT)" `Slow
        test_repl_typed_module_needs_clang;
      Alcotest.test_case "module typed at the prompt is callable (ORC JIT)" `Slow
        test_repl_typed_module_orc;
      Alcotest.test_case "module typed at the prompt is callable (interpreter)" `Quick
        test_repl_typed_module_interp;
      Alcotest.test_case "imported module is callable (clang JIT)" `Slow
        test_repl_imported_module_clang;
      Alcotest.test_case "fn redefinition (clang JIT)" `Slow
        test_repl_session_fn_redefinition_clang;
      Alcotest.test_case "fn redefinition (ORC JIT)" `Slow
        test_repl_session_fn_redefinition_orc;
      Alcotest.test_case "fn redefinition (interpreter)" `Quick
        test_repl_session_fn_redefinition_interp;
      Alcotest.test_case "a preloaded file reaches MARCH_LIB_PATH modules (interpreter)" `Quick
        test_repl_preload_lib_path_interp;
      Alcotest.test_case "a preloaded file's fns are callable (JIT)" `Quick
        test_repl_preload_fns_jit;
      Alcotest.test_case "a preloaded file's interface methods are callable (JIT)" `Slow
        test_repl_preload_impl_jit;
      Alcotest.test_case "`==` on containers of a hand-written-Eq type and Decimal (JIT)" `Slow
        test_repl_eq_dispatch_containers_jit;
        Alcotest.test_case "use Foo.{f} at the prompt (JIT)" `Quick test_repl_use_names_jit;
        Alcotest.test_case "use Foo.* at the prompt (JIT)" `Quick test_repl_use_all_jit;
        Alcotest.test_case "use Json.* binds bare to_string (JIT)" `Quick
          test_repl_use_all_builtin_name_jit;
        Alcotest.test_case "a prompt binding replaces an imported one (JIT)" `Quick
          test_repl_use_then_bind_jit;
        Alcotest.test_case "a generic fn at the prompt (JIT)" `Quick test_repl_poly_fn_jit;
        Alcotest.test_case "a prompt fn with a local fn (JIT)" `Quick
          test_repl_nested_local_fn_jit;
        Alcotest.test_case "RingBuf Float and Option elements at the prompt (JIT)" `Quick
          test_repl_ringbuf_jit;
        Alcotest.test_case "RingBuf Float and Option elements at the prompt (interpreter)" `Quick
          test_repl_ringbuf_interp;
        Alcotest.test_case "a zero-argument prompt fn called twice (JIT)" `Quick
          test_repl_zero_arg_fn_jit;
        Alcotest.test_case "an impl typed at the prompt (JIT)" `Quick test_repl_prompt_impl_jit;
        Alcotest.test_case "a derive typed at the prompt (JIT)" `Quick test_repl_prompt_derive_jit;
        Alcotest.test_case "a derive typed at the prompt (interpreter)" `Quick
          test_repl_prompt_derive_interp;
        Alcotest.test_case "a user module replaces a stdlib one (JIT)" `Quick
          (check_replaced_stdlib_module ~env_prefix:"");
        Alcotest.test_case "a user module replaces a stdlib one (interpreter)" `Quick
          (check_replaced_stdlib_module ~env_prefix:"MARCH_REPL_INTERP=1");
        Alcotest.test_case "Config.Error after a typed mod (JIT)" `Quick
          test_repl_stdlib_error_after_mod_jit;
        Alcotest.test_case "Config.Error after a typed mod (interpreter)" `Quick
          test_repl_stdlib_error_after_mod_interp;
        Alcotest.test_case "an impl in a :load-ed module (JIT)" `Quick
          test_repl_load_module_impl_jit;
        Alcotest.test_case "an impl a :load-ed module never calls (JIT)" `Quick
          test_repl_load_module_uncalled_impl_jit;
      Alcotest.test_case "a loaded file's modules load in dependency order, impls too (interpreter)"
        `Quick test_repl_preload_order_and_impls_interp;
      Alcotest.test_case "stdlib-only builtins rejected (interpreter)" `Quick
        test_repl_session_stdlib_only_interp;
      Alcotest.test_case "stdlib-only builtins rejected (clang JIT)" `Slow
        test_repl_session_stdlib_only_clang;
      Alcotest.test_case "stdlib-only builtins rejected (ORC JIT)" `Slow
        test_repl_session_stdlib_only_orc;
      Alcotest.test_case "redefine then call through prior fn (clang JIT)" `Slow
        test_repl_session_redefine_then_call_clang;
      Alcotest.test_case "redefine then call through prior fn (ORC JIT)" `Slow
        test_repl_session_redefine_then_call_orc;
      Alcotest.test_case "stdlib ADT ctor tags, cold and warm cache (JIT)" `Slow
        test_repl_stdlib_ctor_tags_jit;
      Alcotest.test_case "stdlib ADT ctor tags (interpreter)" `Quick
        test_repl_stdlib_ctor_tags_interp;
      Alcotest.test_case "Floats print and survive the v slot (JIT)" `Slow
        test_repl_floats_jit;
      Alcotest.test_case "stdlib Int result prints untagged and binds (JIT)" `Slow
        test_repl_stdlib_int_result_jit;
      Alcotest.test_case "REPL: a registry-loaded module's function has its annotated type" `Slow
        test_repl_registry_fn_is_typed;
      Alcotest.test_case "REPL FILE: mutually recursive functions load (JIT)" `Slow
        (test_repl_preload_mutual_recursion "0");
      Alcotest.test_case "REPL FILE: mutually recursive functions load (interpreter)" `Slow
        (test_repl_preload_mutual_recursion "1");
      Alcotest.test_case "--check: an ill-typed call into a registry-loaded module is refused" `Quick
        test_check_registry_fn_is_typed;
      Alcotest.test_case "REPL fragments leak nothing per input (JIT)" `Slow
        test_repl_fragment_leaks_jit;
      Alcotest.test_case "Floats print and survive the v slot (interpreter)"
        `Quick test_repl_floats_interp;
      Alcotest.test_case "unit prints as () (JIT)" `Slow test_repl_unit_prints_unit;
      Alcotest.test_case "Vault values compare equal every time (ORC JIT)" `Slow
        test_repl_vault_eq_orc;
      Alcotest.test_case "Vault values compare equal every time (clang JIT)" `Slow
        test_repl_vault_eq_clang;
      Alcotest.test_case "== answers stay right across a session (JIT)" `Slow
        test_repl_vault_eq_order;
      Alcotest.test_case "== on Option/List/Result literals typechecks (JIT)" `Slow
        test_repl_stdlib_eq_literals;
      Alcotest.test_case "non-ASCII strings print as text (JIT)" `Slow
        test_repl_non_ascii_jit;
      Alcotest.test_case "non-ASCII strings print as text (interpreter)" `Quick
        test_repl_non_ascii_interp;
      Alcotest.test_case "a panic does not end the session (JIT)" `Slow
        test_repl_panic_continues;
      Alcotest.test_case "a panic inside a frame leaves the launch authority (JIT)" `Slow
        test_repl_panic_restores_authority_jit;
      Alcotest.test_case "a panic inside a frame leaves the launch authority (interpreter)"
        `Quick test_repl_panic_restores_authority_interp;
      Alcotest.test_case "negative Ints in List/Option/tuple slots print (JIT)"
        `Slow test_repl_negative_ints_jit;
      Alcotest.test_case "negative Ints in List/Option/tuple slots print (interpreter)"
        `Quick test_repl_negative_ints_interp;
      Alcotest.test_case "to_string of List/Option/tuple (JIT)" `Slow
        test_repl_to_string_generic_jit;
      Alcotest.test_case "to_string of List/Option/tuple (interpreter)"
        `Quick test_repl_to_string_generic_interp;
      Alcotest.test_case "atoms inside values print (ORC JIT)" `Slow
        test_repl_atoms_orc;
      Alcotest.test_case "atoms inside values print (clang JIT)" `Slow
        test_repl_atoms_clang;
      Alcotest.test_case "atoms inside values print (interpreter)" `Quick
        test_repl_atoms_interp;
    ];
    "jit_file", [
      Alcotest.test_case "march --jit runs a whole program (ORC JIT)" `Slow
        test_jit_file_orc;
      Alcotest.test_case "march --jit runs a whole program (clang JIT)" `Slow
        test_jit_file_clang;
      Alcotest.test_case "entry fn named like a builtin (shadowed_negate_not)" `Slow
        (test_jit_file_shadowed_builtin "shadowed_negate_not");
      Alcotest.test_case "entry fn named like a builtin (cross-module)" `Slow
        (test_jit_file_shadowed_builtin "shadowed_builtin_cross_module");
      Alcotest.test_case "the later of two imports wins under --jit" `Slow
        test_jit_file_later_import_wins;
      Alcotest.test_case "same-named types of two modules under --jit" `Slow
        test_jit_file_same_named_types;
      Alcotest.test_case "a user type keeps its identity on a cold cache under --jit" `Slow
        test_jit_file_cold_user_type;
      Alcotest.test_case "Node.schema_of on a cold cache under --jit" `Slow
        test_jit_file_cold_schema_of;
      Alcotest.test_case "`==` calls hand-written Eq impls, also in containers (ORC JIT)" `Slow
        test_jit_file_user_eq_dispatch;
      Alcotest.test_case "a program's own extern fns (clang backend)" `Slow
        (test_jit_file_extern ~backend:"clang");
      Alcotest.test_case "a program's own extern fns (ORC backend)" `Slow
        (test_jit_file_extern ~backend:"orc");
      Alcotest.test_case "extern as value, blocking, raises, libc, Int range (clang backend)" `Slow
        (test_jit_file_extern_shapes ~backend:"clang");
      Alcotest.test_case "extern as value, blocking, raises, libc, Int range (ORC backend)" `Slow
        (test_jit_file_extern_shapes ~backend:"orc");
      Alcotest.test_case "march --jit names the program's atoms (ORC JIT)" `Slow
        test_jit_file_atoms_orc;
      Alcotest.test_case "march --jit names the program's atoms (clang JIT)" `Slow
        test_jit_file_atoms_clang;
      Alcotest.test_case "march --jit runs a user fn named like an interface method (ORC JIT)" `Slow
        test_jit_file_iface_name_orc;
      Alcotest.test_case "march --jit runs a user fn named like an interface method (clang JIT)" `Slow
        test_jit_file_iface_name_clang;
      Alcotest.test_case "march --jit falls back to the interpreter for actors"
        `Slow test_jit_file_actor_falls_back;
      Alcotest.test_case
        "march --jit --debug falls back to the interpreter for the debugger"
        `Slow test_jit_file_debug_falls_back;
      Alcotest.test_case
        "march --jit flushes host diagnostics before JIT'd code exits"
        `Slow test_jit_file_flushes_diagnostics;
      Alcotest.test_case "clang: zero-arg let-bound closure returns its value" `Quick
        test_clang_zero_arg_closure;
      Alcotest.test_case "orc: zero-arg let-bound closure returns its value" `Quick
        test_orc_zero_arg_closure;
      Alcotest.test_case "clang: curried stdlib fn passed as a value" `Quick
        test_clang_named_comparator;
      Alcotest.test_case "orc: curried stdlib fn passed as a value" `Quick
        test_orc_named_comparator;
      Alcotest.test_case "march --jit on a file with no main is silent, exit 0"
        `Slow test_jit_file_no_main;
      Alcotest.test_case
        "march --jit renders a refused interpreter-only builtin, exit 1"
        `Slow test_jit_file_unlowerable_is_a_diagnostic;
      Alcotest.test_case
        "march --jit falls back to the interpreter when stdlib is shadowed"
        `Slow test_jit_file_shadowing_falls_back;
      Alcotest.test_case
        "march --jit loops mutual tail calls instead of overflowing the stack"
        `Slow test_jit_file_mutual_tco_no_stack_overflow;
      Alcotest.test_case
        "march --jit to_string of List/Option/Result/tuple values"
        `Slow test_jit_file_to_string_generic;
      Alcotest.test_case
        "--compile Option(Atom) literal payload matches and prints"
        `Slow test_compiled_option_atom;
    ];
  ]

(** The back-end stage of [compile]: LLVM emission, the clang commands (unit
    compiles, the C runtime, the WASM build) and the link.

    Lifted from [bin/main.ml] as code motion (plan
    specs/plans/2026-12-21-compiler-speed-parallel-plan.md, §9.2 and B5 PR 1).
    [run] is the part of [compile] that follows a post-TIR cache miss; the
    helpers above it are the toolchain decisions it and the cache-key code in
    [bin/main.ml] share.  [scripts/backend-oracle.sh] is its guard: it
    compares the clang command lines, the cache behaviour and the built
    program between two compilers. *)

open Toolchain
open Flags

(* The sanitizer MARCH_SANITIZE selects, or [None] when it is unset.
   [Some "thread"] is TSAN; every other value (1, address, "", ...) is
   ASAN+UBSan.  THE one reading of MARCH_SANITIZE: the clang flag
   ([sanitize_clang_flag]) and the CAS tag ([codegen_cas_tags]) both derive
   from it, so the key can never be coarser than the build.  It was: the tag
   was a bare "sanitize" for any value, so a MARCH_SANITIZE=1 compile after a
   MARCH_SANITIZE=thread one of the same program hit the cache and was handed
   the TSAN binary, reported as "(cached)". *)
let sanitize_mode () =
  match Sys.getenv_opt "MARCH_SANITIZE" with
  | None -> None
  | Some "thread" -> Some "thread"
  | Some _ -> Some "address"

(** Inline refcount fast path (lib/tir/llvm_rc_inline.ml): rewrite a finished
    module's refcount calls to inline twins. Off for wasm (its runtime's
    refcount entry points are no-ops), for sanitizer builds (they keep the
    runtime's accesses visible), and with MARCH_NO_INLINE_RC=1. *)
let maybe_inline_rc target ir =
  if March_tir.Llvm_emit.is_wasm_target target
  || sanitize_mode () <> None
  || Lazy.force March_tir.Llvm_rc_inline.env_disabled
  then ir
  else March_tir.Llvm_rc_inline.rewrite ir

(** --rc-trace (or MARCH_RC_TRACE=1): site ids before every refcount /
    alloc / free call plus the site table (lib/tir/llvm_rc_trace.ml). Native
    targets only: the wasm/js runtimes have no trace. THE one reading of the
    switch; the CAS tag ([codegen_cas_tags]) derives from it too. *)
let rc_trace_enabled () =
  !rc_trace || Sys.getenv_opt "MARCH_RC_TRACE" = Some "1"

(** Every post-emission text rewrite, in order: site ids first (they tag the
    runtime calls by name), then the inline refcount twins (which rename
    those calls). *)
(* MARCH_UNITS=1|<n>|module|provenance: emit the program as that many LLVM
   units and compile them separately (lib/tir/llvm_units.ml;
   specs/plans/2026-12-21-compiler-speed-parallel-plan.md, B3).  `provenance`
   (B4) is two units, the program's and the stdlib's, by where each
   function's code came from.  Unset or empty, a dev `--compile` build
   chooses the count from the program's size ([default_units]); 1 is one
   unit, always. *)
type units_req =
  | Units_auto                                   (* unset: [default_units] *)
  | Units_one                                    (* MARCH_UNITS=1, the opt-out *)
  | Units_spec of March_tir.Llvm_units.spec      (* MARCH_UNITS=<n>|module|provenance *)

let units_request : unit -> units_req =
  let v = lazy (
    match Sys.getenv_opt "MARCH_UNITS" with
    | None -> Units_auto
    | Some s when String.trim s = "" -> Units_auto
    | Some s ->
      (match March_tir.Llvm_units.spec_of_string s with
       | Ok (Some spec) -> Units_spec spec
       | Ok None -> Units_one
       | Error msg -> Printf.eprintf "march: %s\n%!" msg; exit 2)) in
  fun () -> Lazy.force v

let finish_ir target ir =
  let ir =
    if rc_trace_enabled ()
    && not (March_tir.Llvm_emit.is_wasm_target target)
    && target <> March_tir.Llvm_emit.Js
    then March_tir.Llvm_rc_trace.rewrite ir else ir in
  maybe_inline_rc target ir

(* [finish_ir] for the units of a split build other than the shared one,
   handed to the emitter so that it runs where the unit is emitted (in a
   child process when units are emitted in parallel).  [None] when the driver
   must see those units' text as emitted first: a shell node's identity table
   is built from it. *)
let units_finish target : (string -> string) option =
  if !shell_ident_decls <> None then None else Some (finish_ir target)

(* A shell node's identity table lists the functions a fragment may call,
   with the signatures this build emitted.  It is built from the units'
   `define` lines as emitted, before [finish_ir]; the emitter takes them from
   each unit's text where the unit is emitted ([Llvm_units.emit_units]'s
   [summarize]) and keeps them with the unit's record, so the driver needs
   no unit's text for the table. *)
let shell_summarize () : (string -> string) option =
  if !shell_ident_decls = None then None
  else Some (fun text -> Marshal.to_string (March_jit.Shell_ident.signatures text) [])

let shell_signatures (summary : string) : (string * string) list =
  if summary = "" then [] else (Marshal.from_string summary 0 : (string * string) list)

(* -DMARCH_RC_CHECKS turns on the runtime's checked extras (a march_free of a
   shared object aborts; the TRMC hole fill is verified, see
   Llvm_toplevel.rc_checks); it rides on the sanitize flag so the runtime
   objects and the IR that calls into them are built from one predicate. *)
let sanitize_clang_flag () =
  match sanitize_mode () with
  | Some "thread" -> " -fsanitize=thread -g -DMARCH_RC_CHECKS"
  | Some _ -> " -fsanitize=address,undefined -DMARCH_RC_CHECKS"
  | None -> ""

(* ---- Sanitizer toolchain probe (macOS) ---------------------------------
   Apple clang 17 (Xcode 26.x) and Homebrew LLVM 21 ship an ASAN runtime that
   DEADLOCKS before main() on macOS 26: AsanInitInternal ->
   InitializeShadowMemory -> get_dyld_hdr -> dyld_shared_cache_iterate_text_swift
   -> _Block_copy -> malloc -> the ASAN malloc zone -> AsanInitFromRtl, which
   spins forever on the init lock its own caller holds.  A plain C hello world
   built with `clang -fsanitize=address` hangs the same way, so it is not
   March's runtime; the same toolchain's TSAN runtime segfaults at startup.
   Homebrew LLVM 22's compiler-rt starts fine.  Measured 2026-10-07, M3 Max,
   macOS 26.6.1 (see specs/progress/2026-10-07-macos-asan-hang.md).

   So on a macOS host a sanitizer build first proves its C compiler's
   sanitizer runtime can start: it compiles and runs a trivial C program with
   the same -fsanitize flags, bounded by a deadline.  If the default `clang`
   fails, a Homebrew LLVM clang that passes is used instead (with a note);
   if none passes, the driver stops with an explanation instead of emitting a
   binary that hangs silently.  MARCH_SANITIZE_CC names the compiler to use
   (still probed).  Verdicts are cached on disk, keyed on the compiler's
   `--version`, the flags and the kernel release, so the probe costs one
   C compile per toolchain/OS combination.  Linux hosts are not probed (their
   sanitizer runtimes work; CI's sanitize-gate covers them). *)

let host_is_darwin =
  let v = lazy (
    try
      let ic = Unix.open_process_in "uname -s 2>/dev/null" in
      let l = try input_line ic with End_of_file -> "" in
      ignore (Unix.close_process_in ic);
      String.trim l = "Darwin"
    with _ -> false) in
  fun () -> Lazy.force v

let host_kernel_release =
  let v = lazy (
    try
      let ic = Unix.open_process_in "uname -r 2>/dev/null" in
      let l = try input_line ic with End_of_file -> "" in
      ignore (Unix.close_process_in ic);
      String.trim l
    with _ -> "") in
  fun () -> Lazy.force v

(* Run [prog] with stdout/stderr discarded; [true] iff it exits 0 within
   [deadline] seconds.  A hung probe gets SIGTERM, then SIGKILL. *)
let run_bounded ~(deadline : float) (prog : string) : bool =
  let devnull = Unix.openfile "/dev/null" [Unix.O_RDWR] 0 in
  let pid =
    try Some (Unix.create_process prog [| prog |] devnull devnull devnull)
    with Unix.Unix_error _ -> None in
  Unix.close devnull;
  match pid with
  | None -> false
  | Some pid ->
    let t0 = Unix.gettimeofday () in
    let rec wait () =
      match Unix.waitpid [Unix.WNOHANG] pid with
      | 0, _ ->
        if Unix.gettimeofday () -. t0 > deadline then begin
          (try Unix.kill pid Sys.sigterm with Unix.Unix_error _ -> ());
          Unix.sleepf 0.5;
          (match Unix.waitpid [Unix.WNOHANG] pid with
           | 0, _ ->
             (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
             ignore (Unix.waitpid [] pid)
           | _ -> ());
          false
        end else (Unix.sleepf 0.02; wait ())
      | _, Unix.WEXITED 0 -> true
      | _, _ -> false
      | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
    in
    wait ()

let sanitizer_probe_cache_dir () =
  match Sys.getenv_opt "HOME" with
  | Some h when h <> "" ->
    Some (Filename.concat (Filename.concat (Filename.concat h ".march") "cache")
            "sanitizer-probe")
  | _ -> None

(* Does [cc]'s sanitizer runtime (for [flag]) start on this host? *)
let sanitizer_runtime_works (cc : string) (flag : string) : bool =
  match March_cas.Runtime_archive.cc_identity cc with
  | None -> false   (* `cc --version` failed: not a usable compiler *)
  | Some ident ->
    let key = March_cas.Blake3.hash_string
        (String.concat "\x00" ["v1"; ident; flag; host_kernel_release ()]) in
    let cache_file =
      Option.map (fun d -> Filename.concat d key) (sanitizer_probe_cache_dir ()) in
    let cached =
      match cache_file with
      | Some f when Sys.file_exists f ->
        (try
           let ic = open_in f in
           let l = try input_line ic with End_of_file -> "" in
           close_in ic; Some (String.trim l = "ok")
         with Sys_error _ -> None)
      | _ -> None in
    match cached with
    | Some v -> v
    | None ->
      let dir = Filename.temp_dir "march_sanprobe" "" in
      let src = Filename.concat dir "probe.c" in
      let exe = Filename.concat dir "probe" in
      let ok =
        try
          let oc = open_out src in
          output_string oc
            "#include <stdio.h>\n#include <stdlib.h>\n\
             int main(void){char *p=malloc(16);p[0]='o';\
             printf(\"%c\\n\",p[0]);free(p);return 0;}\n";
          close_out oc;
          let rc = Sys.command (Printf.sprintf "%s%s -o %s %s > /dev/null 2>&1"
                                  cc flag (Filename.quote exe) (Filename.quote src)) in
          rc = 0 && run_bounded ~deadline:10.0 exe
        with Sys_error _ -> false in
      List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) [src; exe];
      (try Sys.rmdir dir with Sys_error _ -> ());
      (match cache_file, sanitizer_probe_cache_dir () with
       | Some f, Some d ->
         (try
            ignore (Sys.command (Printf.sprintf "mkdir -p %s" (Filename.quote d)));
            let tmp = f ^ Printf.sprintf ".%d.tmp" (Unix.getpid ()) in
            let oc = open_out tmp in
            output_string oc (if ok then "ok\n" else "fail\n");
            close_out oc;
            Sys.rename tmp f
          with Sys_error _ -> ())
       | _ -> ());
      ok

(* The C compiler for a NATIVE build: plain "clang", except for a sanitizer
   build on a macOS host, where it is the first candidate whose sanitizer
   runtime passes [sanitizer_runtime_works].  Memoized: both the CAS key
   ([build_cas_key]) and the clang invocation read it. *)
let native_cc =
  let v = lazy (
    match sanitize_mode () with
    | None -> "clang"
    | Some _ when not (host_is_darwin ()) -> "clang"
    | Some mode ->
      let flag = sanitize_clang_flag () in
      let explicit = match Sys.getenv_opt "MARCH_SANITIZE_CC" with
        | Some s when String.trim s <> "" -> Some (String.trim s)
        | _ -> None in
      let candidates = match explicit with
        | Some cc -> [cc]
        | None ->
          "clang"
          :: List.filter Sys.file_exists
               ["/opt/homebrew/opt/llvm/bin/clang"; "/usr/local/opt/llvm/bin/clang"] in
      match List.find_opt (fun cc -> sanitizer_runtime_works cc flag) candidates with
      | Some cc ->
        if explicit = None && cc <> "clang" then
          Printf.eprintf
            "march: MARCH_SANITIZE: the default clang's %s runtime does not start \
             on this macOS; using %s instead (set MARCH_SANITIZE_CC to choose)\n%!"
            mode cc;
        cc
      | None ->
        let tried = String.concat ", " candidates in
        Printf.eprintf
          "march: MARCH_SANITIZE=%s: no C compiler on this host builds a \
           program with the %s sanitizer that starts (tried: %s).\n\
          \  A trivial C program built with `<cc>%s` hangs or crashes before \
           main().\n\
          \  Known cause: Apple clang 17 / LLVM 21 compiler-rt on macOS 26 \
           deadlock in ASAN init (and their TSAN segfaults).\n\
          \  Fix: `brew install llvm` (LLVM 22+ works) or point \
           MARCH_SANITIZE_CC at a clang whose sanitizer runtime works.\n%!"
          (Option.value (Sys.getenv_opt "MARCH_SANITIZE") ~default:"")
          mode tried flag;
        exit 1) in
  fun () -> Lazy.force v

(* CAS cache-key fragments for the remaining toggles that alter the emitted
   binary: MARCH_SANITIZE adds -fsanitize to the clang link (the tag carries
   the mode; see [sanitize_mode]), MARCH_HTTP_EVLOOP adds
   -DMARCH_HTTP_USE_EVLOOP, --fast-math changes IR emission, and
   --debug/--debug-tui add -g. Any toggle missing here lets a cached artifact
   silently shadow the requested codegen. (MARCH_DEBUG_RUNTIME is deliberately
   absent: it only affects the interpreter/JIT runtime .so, which is keyed by
   its own flags_sig content key.) *)
(* Version of the C-runtime compilation FLAGS (as opposed to its source, which
   compiler_identity/runtime_identity already digest).  compilation_hash mixes in
   the compiler executable's bytes, but a released/cached toolchain can serve a
   binary built with a DIFFERENT set of runtime cflags (e.g. before/after adding
   -fno-strict-aliasing -fwrapv) whenever the exe digest happens to match — the
   flags themselves are not otherwise in the key.  Bump this whenever the runtime
   clang/cc invocation flags change so no stale artifact can shadow the new ABI.
   v2 = runtime now built with -fno-strict-aliasing -fwrapv. *)
(* Whether a native build links the vendored mimalloc as march_alloc's
   allocator (runtime/march_alloc.h).  Off under any sanitizer (ASAN/TSAN
   replace malloc and must see every allocation), for --compile-so patches
   (they carry no runtime), and when MARCH_MALLOC=libc asks for plain libc
   malloc (A/B and debugging).  Whether the vendored sources are actually
   present is checked where the link line is built; this is the part the CAS
   key needs. *)
let mimalloc_requested () =
  sanitize_mode () = None
  && not !compile_so
  && Sys.getenv_opt "MARCH_MALLOC" <> Some "libc"

(** Parse --target string into Llvm_emit.target_config. *)
let parse_target s =
  match String.lowercase_ascii s with
  | "native" -> March_tir.Llvm_emit.Native
  | "wasm64-wasi" | "wasm64" -> March_tir.Llvm_emit.Wasm64Wasi
  | "wasm32-wasi" | "wasm32" -> March_tir.Llvm_emit.Wasm32Wasi
  | "wasm32-unknown-unknown" | "wasm-browser" | "browser" -> March_tir.Llvm_emit.Wasm32Unknown
  | "js" | "javascript" -> March_tir.Llvm_emit.Js
  (* glibc floor 2.36 matches the deploy image (debian:bookworm-slim ships glibc
     2.36) and, crucially, is the minimum that TLS builds need: the target
     libcrypto.so.3 references GLIBC_2.34 symbols (pthread_getspecific@2.34,
     dlsym/dlclose@2.34 — that's where libdl merged into libc) plus stat@2.33,
     which a lower floor's libc doesn't provide, so `ld.lld
     --no-allow-shlib-undefined` rejects the link.  Bumping from 2.31→2.36 trades
     pre-bookworm portability (which the hot-deploy target does not need) for a
     TLS-capable cross link.  See specs/…cross-compile-linux-hot-deploy-design.md
     §5 (P3). *)
  | "linux/amd64" | "linux/x86_64" | "linux-x86_64" ->
    March_tir.Llvm_emit.(LinuxGnu { arch = X86_64; glibc_min = "2.36" })
  | "linux/arm64" | "linux/aarch64" | "linux-arm64" ->
    March_tir.Llvm_emit.(LinuxGnu { arch = Arm64; glibc_min = "2.36" })
  | other ->
    Printf.eprintf "march: unknown target '%s'\n  Valid targets: native, linux/amd64, linux/arm64, wasm64-wasi, wasm32-wasi, wasm32-unknown-unknown, js\n" other;
    exit 1

(* ------------------------------------------------------------------ *)
(* CAS cache key                                                       *)
(* ------------------------------------------------------------------ *)

(** Whether an executable `ld.lld` is on PATH (what `clang -fuse-ld=lld`
    runs).  Looked up once per process. *)
let ld_lld_on_path : bool Lazy.t = lazy (
  match Sys.getenv_opt "PATH" with
  | None -> false
  | Some path ->
    List.exists (fun dir ->
        dir <> ""
        && (let p = Filename.concat dir "ld.lld" in
            try Unix.access p [ Unix.X_OK ]; true with Unix.Unix_error _ -> false))
      (String.split_on_char ':' path))

(** True on an arm64/aarch64 host (the [Native] target's architecture). *)
let host_is_arm64 =
  let v = lazy (
    try
      let ic = Unix.open_process_in "uname -m 2>/dev/null" in
      let l = try input_line ic with End_of_file -> "" in
      ignore (Unix.close_process_in ic);
      let l = String.lowercase_ascii (String.trim l) in
      l = "arm64" || l = "aarch64"
    with _ -> false) in
  fun () -> Lazy.force v

(** The clang -O level the program's IR is compiled at: [!opt_level] when
    explicitly set in range; otherwise 2 under [--release] and 0 without it.
    A plain [--compile] is a dev build: on a 200-line program clang -O0 takes
    0.56 s where -O2 takes 2.3 s, and forge's own dev builds were already -O0.
    Shared by [build_cas_key] and the clang invocation so the cached-under
    level and the compiled-at level cannot drift apart. *)
let explicit_opt () = !opt_level >= 0 && !opt_level <= 3

let effective_opt () =
  if explicit_opt () then !opt_level else if !release then 2 else 0

(** The -O level of the cached runtime objects (GC, scheduler, allocator,
    HTTP, ...).  They are compiled once and reused across builds, so a dev
    build gains nothing from an -O0 runtime and its programs would run with an
    unoptimised allocator.  An explicit [--opt N] still applies to the runtime
    too, as it always has (an -O0 runtime is what you want under a debugger). *)
(* The unit count a dev build gets when MARCH_UNITS is unset: one unit per
   [units_default_weight] of TIR weight ([Llvm_units.partition]'s own
   measure: 8 per function plus its expression nodes), at most
   [units_default_max], and one unit (the count 1 or 0 gives) for a program
   below two shares.  A function of the program alone: the CPU count decides
   how many of the units compile at once ([units_jobs]), not how many there
   are, so two machines build the same binary from the same source.
   The numbers behind both constants:
   specs/progress/2026-12-24-march-units-default.md. *)
let units_default_weight = 2500
let units_default_max = 8

let default_units (tir : March_tir.Tir.tir_module) : March_tir.Llvm_units.spec option =
  let weight = List.fold_left (fun acc (f : March_tir.Tir.fn_def) ->
      acc + 8 + March_tir.Llvm_units.expr_weight f.March_tir.Tir.fn_body)
      0 tir.March_tir.Tir.tm_fns in
  let n = min units_default_max (weight / units_default_weight) in
  if n >= 2 then Some (March_tir.Llvm_units.Count n) else None

(* The unit split a build actually uses.  One unit, whatever MARCH_UNITS
   says, for: an optimised build (the plan's Global constraints: release
   keeps single-unit emission), --debug-info (its metadata ids are one
   program-wide sequence), --rc-trace (site ids restart per unit), a
   --compile-so patch (its slot cells and epoch are private to one module)
   and every non-native target.  With the switch unset, a `--compile` build
   splits by [default_units]; `--emit-llvm` alone still writes one file. *)
let effective_units target (tir : March_tir.Tir.tir_module)
  : March_tir.Llvm_units.spec option =
  if effective_opt () >= 2 || !debug_info || rc_trace_enabled ()
     || !compile_so
     || March_tir.Llvm_emit.is_wasm_target target
     || target = March_tir.Llvm_emit.Js
  then None
  else match units_request () with
    | Units_one -> None
    | Units_spec s -> Some s
    | Units_auto ->
      if !do_compile then default_units tir else None

(* How many unit compiles run at once (B3p, experimental): MARCH_UNITS_JOBS,
   else one per CPU, never more than there are units.  1 is serial. *)
let units_jobs (n_units : int) : int =
  let wanted =
    match Option.bind (Sys.getenv_opt "MARCH_UNITS_JOBS") int_of_string_opt with
    | Some j when j >= 1 -> j
    | Some _ | None -> Domain.recommended_domain_count () in
  max 1 (min wanted n_units)

(* How many processes emit a split build's units (experimental):
   MARCH_UNITS_EMIT_JOBS, else [MARCH_UNITS_JOBS], else one per CPU.  1 is
   serial emission in this process.  [Llvm_units.emit] never starts more
   children than there are units to give them. *)
let units_emit_jobs () : int =
  match Option.bind (Sys.getenv_opt "MARCH_UNITS_EMIT_JOBS") int_of_string_opt with
  | Some j when j >= 1 -> j
  | Some _ | None -> units_jobs max_int

(* [March_tir.Llvm_units.fork_map]: each thunk in a forked child, its result
   read back over a pipe; [meanwhile] here while they run.

   A child is this process at the moment of the fork, so it needs no
   arguments and shares nothing afterwards.  It leaves with [Unix._exit]: the
   parent's [at_exit] actions (publishing the IR file, removing temporaries)
   and its buffered output are not the child's to run or flush.  Any failure
   (fork refused, a child that raised, exited non-zero or was killed, a short
   read) gives [None], and the caller does the work in this process, where an
   exception is raised as it always was.  An exception in [meanwhile] is
   re-raised once the children are gone.

   MARCH_UNITS_EMIT_DEBUG, for the tests: any value prints one line saying
   how many children ran and whether their results were used; [fail] also
   makes every child exit before it emits, to exercise the fall-back. *)
let units_fork_map ~(meanwhile : unit -> unit) (thunks : (unit -> string) list)
  : string list option =
  let debug = Sys.getenv_opt "MARCH_UNITS_EMIT_DEBUG" in
  let report ok =
    if debug <> None then
      Printf.eprintf "[units] emit: %d children, %s\n%!" (List.length thunks)
        (if ok then "ok" else "failed; emitting in this process") in
  flush stdout; flush stderr;
  let started : (int * Unix.file_descr) list ref = ref [] in     (* newest first *)
  let abandon () =
    List.iter (fun (pid, fd) ->
        (try Unix.close fd with Unix.Unix_error _ -> ());
        (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
        (try ignore (Unix.waitpid [] pid) with Unix.Unix_error _ -> ());
        Proof_overlap.untrack pid)
      !started;
    started := [] in
  let spawn (thunk : unit -> string) =
    let r, w = Unix.pipe () in
    match Unix.fork () with
    | 0 ->
      (try
         Unix.close r;
         (* The child's own allocation is small beside the heap it shares
            with the parent copy-on-write; a major collection would mark, and
            so copy, all of it.  Let the heap grow instead. *)
         Gc.set { (Gc.get ()) with Gc.space_overhead = 1000 };
         if debug = Some "fail" then Unix._exit 3;
         let s = thunk () in
         let oc = Unix.out_channel_of_descr w in
         output_string oc s;
         flush oc;
         Unix._exit 0
       with _ -> Unix._exit 3)
    | pid -> Proof_overlap.track pid; Unix.close w; started := (pid, r) :: !started
    | exception e -> Unix.close r; Unix.close w; raise e in
  match List.iter spawn thunks with
  | exception (Unix.Unix_error _ | Failure _ | Invalid_argument _) -> abandon (); report false; None
  | () ->
    (match meanwhile () with
     | exception e -> abandon (); raise e
     | () ->
       let chunk = Bytes.create 65536 in
       let read_all fd =
         let b = Buffer.create (1 lsl 20) in
         let rec go () =
           match Unix.read fd chunk 0 (Bytes.length chunk) with
           | 0 -> ()
           | n -> Buffer.add_subbytes b chunk 0 n; go ()
           | exception Unix.Unix_error (Unix.EINTR, _, _) -> go () in
         go ();
         Buffer.contents b in
       (* In start order.  A later child that finishes first waits with its
          pipe full; it has done its work by then. *)
       let results =
         List.map (fun (pid, fd) ->
             let s = try Some (read_all fd) with Unix.Unix_error _ -> None in
             (try Unix.close fd with Unix.Unix_error _ -> ());
             let rec wait () =
               match Unix.waitpid [] pid with
               | _, Unix.WEXITED 0 -> true
               | _ -> false
               | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
               | exception Unix.Unix_error _ -> false in
             let ok = wait () in
             Proof_overlap.untrack pid;
             if ok then s else None)
           (List.rev !started) in
       started := [];
       let ok = List.for_all (function Some s -> s <> "" | None -> false) results in
       report ok;
       if ok then Some (List.filter_map Fun.id results) else None)

(* Run each (unit, shell command, log file) with its output in the log, at
   most [jobs] at a time, in the order given.  The result pairs each unit
   with its exit status ([None]: never started, because an earlier unit had
   already failed).  A command killed by a signal counts as 128 + the signal
   number, as a shell reports it. *)
let run_unit_compiles ~(jobs : int) (cmds : (int * string * string) list)
  : (int * int option) list =
  let results : (int, int) Hashtbl.t = Hashtbl.create 16 in
  let running : (int * int) list ref = ref [] in      (* pid, unit *)
  let failed = ref false in
  let reap ~block =
    let still = ref [] in
    List.iter (fun (pid, k) ->
        match Unix.waitpid [ Unix.WNOHANG ] pid with
        | 0, _ -> still := (pid, k) :: !still
        | _, st ->
          let rc = match st with
            | Unix.WEXITED c -> c
            | Unix.WSIGNALED sg | Unix.WSTOPPED sg -> 128 + abs sg in
          if rc <> 0 then failed := true;
          Proof_overlap.untrack pid;
          Hashtbl.replace results k rc
        | exception Unix.Unix_error (Unix.EINTR, _, _) -> still := (pid, k) :: !still)
      !running;
    let progressed = List.length !still < List.length !running in
    running := List.rev !still;
    if block && not progressed && !running <> [] then Unix.sleepf 0.002
  in
  let start (k, cmd, log) =
    let fd = Unix.openfile log [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
    let devnull = Unix.openfile "/dev/null" [ Unix.O_RDONLY ] 0 in
    let pid =
      Fun.protect ~finally:(fun () -> Unix.close fd; Unix.close devnull) (fun () ->
          (* [exec]: the compiler takes the shell's place, so that the process
             id is the one to stop. *)
          Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; "exec " ^ cmd |] devnull fd fd) in
    Proof_overlap.track pid;
    running := !running @ [ (pid, k) ]
  in
  List.iter (fun cmd ->
      while List.length !running >= jobs do reap ~block:true done;
      reap ~block:false;
      if not !failed then start cmd)
    cmds;
  while !running <> [] do reap ~block:true done;
  List.map (fun (k, _, _) -> (k, Hashtbl.find_opt results k)) cmds

let runtime_opt () =
  if explicit_opt () then !opt_level else max 2 (effective_opt ())

(* The host-library probes of a native link: the OpenSSL flags (Homebrew
   prefixes, else pkg-config) and the compression flags (zlib always; zstd
   and brotli when the build host has their headers, which also switches
   their implementations on in march_compress.c).  Shared by the link
   command and the CAS key: the probe result changes both the binary's
   dependency set and, for zstd/brotli, what it does, so a binary linked
   under one result must never be served for another (it was, measured:
   specs/2026-09-23-static-compile-output-design.md §2.4).  Lazy: a probe
   runs once per invocation, and pkg-config only when no Homebrew prefix
   matched. *)
(* MARCH_TEST_LIBPROBE_ROOT (test hook, test_compiler.ml's libprobe_cas_key
   case): prefix every probed header path with it, and skip pkg-config, so a
   test can make the probe find nothing without touching the host. *)
let probe_test_root = Sys.getenv_opt "MARCH_TEST_LIBPROBE_ROOT"
let probe_exists p =
  Sys.file_exists (match probe_test_root with Some r -> r ^ p | None -> p)

(* MARCH_OPENSSL_PREFIX=DIR builds against the OpenSSL installed there, and runs
   with it (an rpath): for a host whose own is too old for QUIC.  The flags are
   part of the cache key (probe_cas_tag), so the switch needs none of its own. *)
let openssl_probe_flags : string Lazy.t = lazy (
  match find_runtime_file "march_tls.c", Sys.getenv_opt "MARCH_OPENSSL_PREFIX" with
  | None, _ -> ""
  | Some _, Some d when d <> "" ->
    (* lib64 is where OpenSSL's own build puts them on 64-bit Linux. *)
    let has dir = List.exists (fun f -> Sys.file_exists (Filename.concat dir f))
        [ "libssl.so"; "libssl.dylib"; "libssl.a" ] in
    (match List.find_opt has [ Filename.concat d "lib"; Filename.concat d "lib64" ] with
     | Some lib -> Printf.sprintf " -I%s/include -L%s -Wl,-rpath,%s -lssl -lcrypto" d lib lib
     | None ->
       Printf.eprintf "march: MARCH_OPENSSL_PREFIX=%s: no libssl in its lib or lib64 directory\n" d;
       exit 1)
  | Some _, _ ->
    let dirs = [
      "/opt/homebrew/opt/openssl@3";
      "/opt/homebrew/opt/openssl";
      "/usr/local/opt/openssl@3";
      "/usr/local/opt/openssl";
    ] in
    let found = List.find_opt (fun d ->
        probe_exists (Filename.concat d "include/openssl/ssl.h")) dirs in
    match found with
    | Some d -> Printf.sprintf " -I%s/include -L%s/lib -lssl -lcrypto" d d
    | None ->
      if probe_test_root = None
         && Sys.command "pkg-config --exists openssl 2>/dev/null" = 0
      then " -lssl -lcrypto" else "")

(* zstd and brotli, each [Some link-flags] when the build host has the
   library's header, else [None].  Since the per-codec split (static-output
   design, Stage 3) this decides only whether march_compress_zstd.c /
   march_compress_brotli.c are compiled at all; a program that reaches a
   codec whose library is [None] is refused ([check_codecs_available]), so
   what a binary DOES no longer depends on the host. *)
let zstd_probe : string option Lazy.t = lazy (
  if probe_exists "/opt/homebrew/include/zstd.h" then
    Some " -I/opt/homebrew/include -L/opt/homebrew/lib -lzstd"
  else if probe_exists "/usr/include/zstd.h" then Some " -lzstd"
  else None)

let brotli_probe : string option Lazy.t = lazy (
  if probe_exists "/opt/homebrew/include/brotli/encode.h" then
    Some " -I/opt/homebrew/include -L/opt/homebrew/lib -lbrotlienc -lbrotlidec"
  else if probe_exists "/usr/include/brotli/encode.h" then Some " -lbrotlienc -lbrotlidec"
  else None)

let compress_probe_flags : string Lazy.t = lazy (
  match find_runtime_file "march_compress.c" with
  | None -> ""
  | Some _ ->
    " -lz" ^ Option.value ~default:"" (Lazy.force zstd_probe)
    ^ Option.value ~default:"" (Lazy.force brotli_probe))

(* A program that reaches Compress.Zstd / Compress.Brotli on a host (or a
   target) without that library is a compile error naming the package, not a
   binary that answers Err("... not available") at run time (static-output
   design, decision D3).  Read from the C symbols the emitted code calls
   (Llvm_builtins.called_c_symbols), so a program that never calls a codec
   is never refused for lacking it.  [cross]: cross targets link zlib from
   the sysroot and neither of the others. *)
let check_codecs_available ~(cross : bool) : unit =
  let called = March_tir.Llvm_builtins.called_c_symbols () in
  let uses prefix = List.exists (fun s ->
      String.length s >= String.length prefix
      && String.sub s 0 (String.length prefix) = prefix) called in
  let missing =
    (if uses "march_zstd_" && (cross || Lazy.force zstd_probe = None) then
       [ ("Compress.Zstd", "libzstd",
          "apk add zstd-dev | apt install libzstd-dev | brew install zstd") ] else [])
    @ (if uses "march_brotli_" && (cross || Lazy.force brotli_probe = None) then
         [ ("Compress.Brotli", "libbrotlienc/libbrotlidec",
            "apk add brotli-dev | apt install libbrotli-dev | brew install brotli") ] else [])
  in
  if missing <> [] then begin
    List.iter (fun (m, lib, pkgs) ->
        if cross then
          Printf.eprintf "march: %s is used, but %s is not available for cross targets\n" m lib
        else
          Printf.eprintf "march: %s is used, but %s was not found on this host (%s)\n" m lib pkgs)
      missing;
    exit 1
  end

(* QUIC (stdlib/quic.march) needs what OpenSSL added in 3.5: a TLS stack that a
   QUIC library can drive.  Like a missing codec, an older OpenSSL is a compile
   error for a program that reaches QUIC, and nothing to any other. *)
let calls prefix =
  List.exists (String.starts_with ~prefix) (March_tir.Llvm_builtins.called_c_symbols ())
(* HttpServer.http3: HTTP/3 (march_h3_host.c, nghttp3) on the same QUIC. *)
let reaches_h3 () = calls "march_http_server_set_http3"
let reaches_quic () = calls "march_quic_" || reaches_h3 ()

(* The version of the OpenSSL the probe found: from the header its -I names,
   else what pkg-config says. *)
let openssl_version () : (int * int * string) option =
  let version text =
    match Scanf.sscanf_opt text "%d.%d" (fun a b -> (a, b)) with
    | Some (a, b) -> Some (a, b, String.trim text)
    | None -> None in
  let line_of ic f =
    let rec go () = match In_channel.input_line ic with
      | None -> None
      | Some l -> (match f l with Some v -> Some v | None -> go ()) in
    go () in
  let flags = String.split_on_char ' ' (Lazy.force openssl_probe_flags) in
  match List.find_opt (String.starts_with ~prefix:"-I") flags with
  | Some i ->
    let dir = String.sub i 2 (String.length i - 2) in
    (try
       In_channel.with_open_text (Filename.concat dir "openssl/opensslv.h") (fun ic ->
           line_of ic (fun l ->
               Option.bind
                 (Scanf.sscanf_opt l " # define OPENSSL_VERSION_STR \"%s@\"" Fun.id) version))
     with Sys_error _ -> None)
  | None when flags = [ "" ] -> None
  | None ->
    let ic = Unix.open_process_in "pkg-config --modversion openssl 2>/dev/null" in
    let v = line_of ic version in
    ignore (Unix.close_process_in ic);
    v

let check_quic_available ~(cross : bool) : unit =
  if reaches_quic () && not !keeps_whole_stdlib then begin
    let refuse why =
      Printf.eprintf "march: %s is used, but %s\n"
        (if calls "march_quic_" then "Quic" else "HttpServer.http3") why;
      exit 1 in
    if cross then refuse "it is not available for cross targets";
    match openssl_version () with
    | Some (3, minor, _) when minor >= 5 -> ()
    | found ->
      refuse (Printf.sprintf
                "it needs OpenSSL 3.5 or later (3.x) and this host has %s \
                 (MARCH_OPENSSL_PREFIX=DIR names another one)"
                (match found with Some (_, _, v) -> v | None -> "none"))
  end

(* The QUIC runtime of a program that reaches it, as one archive: march_quic.c,
   the engine and the vendored ngtcp2, which no other program compiles.  They
   have flags of their own (ngtcp2's headers and its config.h), hence their own
   entry in the object cache.  [cflags]: what the rest of the runtime gets.
   A build that holds quic.march only because it keeps the whole stdlib gets
   march_quic.c without MARCH_QUIC: the same symbols, no engine and no OpenSSL. *)
let quic_fail why = Printf.eprintf "march: cannot build the QUIC runtime: %s\n" why; exit 1

let archive_of ~cc ~cflags ~sources : string =
  match March_cas.Runtime_archive.ensure ~cc ~cflags ~sources with
  | Error e -> quic_fail e
  | Ok objs ->
    match March_cas.Runtime_archive.ensure_opt_archive ~objs with
    | Error e -> quic_fail e
    | Ok a -> a

let c_files dir =
  match Sys.readdir dir with
  | files ->
    Array.sort compare files;
    Array.to_list files
    |> List.filter (fun f -> Filename.check_suffix f ".c")
    |> List.map (Filename.concat dir)
  | exception Sys_error e -> quic_fail e

let include_flags dir subs =
  String.concat "" (List.map (fun d -> " -I" ^ Filename.quote (Filename.concat dir d)) subs)

let quic_archive ~cc ~cflags ~runtime_dir : string =
  let ng = Filename.concat runtime_dir "third_party/ngtcp2" in
  let sources =
    List.map (Filename.concat runtime_dir) [ "march_quic.c"; "march_quic_engine.c"; "march_quic_sock.c" ]
    @ List.map (Filename.concat ng) [ "crypto/shared.c"; "crypto/ossl/ossl.c" ]
    @ c_files (Filename.concat ng "lib") in
  let sources, cflags =
    if !keeps_whole_stdlib then ([ Filename.concat runtime_dir "march_quic.c" ], cflags)
    else sources, cflags ^ " -DMARCH_QUIC -DHAVE_CONFIG_H -DNGTCP2_STATICLIB"
    ^ include_flags ng [ "."; "lib/includes"; "lib"; "crypto/includes"; "crypto" ] in
  archive_of ~cc ~cflags ~sources

(* HTTP/3's own archive, before QUIC's in the link: march_h3_host.c, the engine
   and the vendored nghttp3, whose config.h is not ngtcp2's.  The stub alone in a
   build that keeps the whole stdlib. *)
let h3_archive ~cc ~cflags ~runtime_dir : string =
  let ng = Filename.concat runtime_dir "third_party/nghttp3" in
  let host = Filename.concat runtime_dir "march_h3_host.c" in
  if !keeps_whole_stdlib then archive_of ~cc ~cflags ~sources:[ host ]
  else
    archive_of ~cc
      ~cflags:(cflags ^ " -DMARCH_QUIC -DHAVE_CONFIG_H -DBUILDING_NGHTTP3 -DNGHTTP3_STATICLIB"
               ^ include_flags ng [ "."; "lib/includes"; "lib" ])
      ~sources:([ host; Filename.concat runtime_dir "march_h3_conn.c" ]
                @ c_files (Filename.concat ng "lib")
                @ [ Filename.concat ng "lib/sfparse/sfparse.c" ])

(* ── The object store (package B5, lib/cas/object_store.ml) ──────────────

   A split dev build compiles each unit with its own `clang -c`.  With the
   store, a unit whose key is already stored is not compiled: the build links
   the stored object.  The key is the unit's exact IR text plus
   [object_key_fields].

   MARCH_NO_OBJECT_STORE=1     compile every unit, as before the store
   MARCH_OBJECT_STORE_VERIFY=1 on a hit, compile the unit anyway and require
                               the stored object to be byte-identical; a
                               difference fails the build (exit 1).  It also
                               bypasses the whole-binary caches
                               ([source_cache_bypass] in bin/main.ml), so the
                               build always reaches this stage.
   MARCH_OBJECT_STORE_MAX_MB   size limit for the automatic trim (2048). *)
let object_store_disabled () = Sys.getenv_opt "MARCH_NO_OBJECT_STORE" <> None
let object_store_verify () = Sys.getenv_opt "MARCH_OBJECT_STORE_VERIFY" <> None

(* ── Emission skipped for a stored unit (specs/progress/2026-12-26-emit-skip.md) ──

   The store's key is a unit's IR text, so every unit had to be emitted
   before the store could be asked.  A build now also stores, per unit, a
   RECORD under a key computed before emission ([March_cas.Unit_key]): the
   name of the text the unit was emitted to and what the shared unit needs
   from it.  The next build leaves the unit out when it finds the record and
   the object ([March_tir.Llvm_units.emit_units]); it writes no IR for it and
   runs no clang on it.

   MARCH_NO_EMIT_SKIP=1        emit every unit; the object store still works
                               as before (it matches IR texts)
   MARCH_OBJECT_STORE_VERIFY=1 also emits every unit a record was found for,
                               and fails the build (exit 1) when the record
                               names another text, or holds another unit
                               record, than emission gives now
   MARCH_EMIT_SKIP_LOG=<file>  append one line per emitted unit: pre-emit
                               key, digest of its traced reads, name of its
                               text, digest of its unit record (the test that
                               no two texts share a key reads it)
   MARCH_EMIT_SKIP_WEAKEN=own|program|unit
                               test hook: leave that input out of the key.
                               Such a build reads and writes no record. *)
let emit_skip_disabled () = Sys.getenv_opt "MARCH_NO_EMIT_SKIP" <> None

let emit_skip_weaken () : March_cas.Unit_key.weaken option =
  Option.bind (Sys.getenv_opt "MARCH_EMIT_SKIP_WEAKEN") March_cas.Unit_key.weaken_of_string

let emit_skip_log (key : string) (e : March_tir.Llvm_units.emitted) : unit =
  match Sys.getenv_opt "MARCH_EMIT_SKIP_LOG" with
  | Some path when path <> "" ->
    (try
       let kept : March_tir.Llvm_units.kept = Marshal.from_string e.March_tir.Llvm_units.e_kept 0 in
       let h v = March_cas.Blake3.hash_string (Marshal.to_string v [ Marshal.No_sharing ]) in
       let oc = open_out_gen [ Open_wronly; Open_append; Open_creat ] 0o644 path in
       Printf.fprintf oc "%s\t%s\t%s\t%s\n" key
         (h kept.March_tir.Llvm_units.k_reads)
         (March_cas.Object_store.string_of_ir_name
            (March_cas.Object_store.ir_name e.March_tir.Llvm_units.e_text))
         (h kept.March_tir.Llvm_units.k_meta);
       close_out oc
     with Sys_error _ | Failure _ -> ())
  | _ -> ()

(* A unit of a split build other than the shared one, as the driver holds
   it: emitted (its text), or left out on a record ([u_reused]) until
   something needs the text ([unit_text] emits it then). *)
type unit_state = {
  mutable u_emitted : March_tir.Llvm_units.emitted option;
  u_reused : (string * string * (unit -> March_tir.Llvm_units.emitted)) option;
  (* [Llvm_units.emit_units]'s [summarize] of the unit's text. *)
  u_summary : string;
}

let unit_text (u : unit_state) : string =
  match u.u_emitted, u.u_reused with
  | Some e, _ -> e.March_tir.Llvm_units.e_text
  | None, Some (_, _, force) ->
    let e = force () in
    u.u_emitted <- Some e;
    e.March_tir.Llvm_units.e_text
  | None, None -> assert false

(* The file the C compiler command resolves to, with its size and
   modification time: `cc --version` alone does not tell two builds of one
   version apart.  The command's first word is looked up on PATH as a shell
   would. *)
let cc_file_identity (cc : string) : string =
  let word = match String.split_on_char ' ' (String.trim cc) with w :: _ -> w | [] -> cc in
  let candidates =
    if String.contains word '/' then [ word ]
    else
      String.split_on_char ':' (Option.value ~default:"" (Sys.getenv_opt "PATH"))
      |> List.filter (fun d -> d <> "")
      |> List.map (fun d -> Filename.concat d word) in
  match List.find_opt (fun p -> Sys.file_exists p && not (Sys.is_directory p)) candidates with
  | None -> "unresolved:" ^ word
  | Some p ->
    let real = try Unix.realpath p with Unix.Unix_error _ -> p in
    (match Unix.stat real with
     | st -> Printf.sprintf "%s|%d|%.6f" real st.Unix.st_size st.Unix.st_mtime
     | exception Unix.Unix_error _ -> "unreadable:" ^ real)

(* Environment variables that change what clang makes of an IR file. *)
let object_key_env = [ "CCC_OVERRIDE_OPTIONS"; "MACOSX_DEPLOYMENT_TARGET"; "SDKROOT" ]

(** Everything besides the IR text that decides a unit's object.  [None]
    when the C compiler cannot be identified: no store then.

    [unit_flags] is the whole unit compile command with its two paths
    replaced, so a flag added to that command is in the key without anyone
    remembering to add it here.  The target, the optimisation level and the
    build modes are in it already (or in the IR text); they are listed again
    by name because a field too many costs one compile and a field too few
    links a stale object.  With `-g` the working directory joins the key:
    debug information records it. *)
let object_key_fields ~(target : March_tir.Llvm_emit.target_config) ~(cc_driver : string)
    ~(unit_flags : string) ~(debug : bool) : (string * string) list option =
  match March_cas.Runtime_archive.cc_identity cc_driver with
  | None -> None
  | Some cc_version ->
    Some ([
      "compiler", Lazy.force March_cas.Cas.compiler_identity;
      "cc", cc_driver;
      "cc-version", cc_version;
      "cc-file", cc_file_identity cc_driver;
      "target", !target_str;
      "triple", March_tir.Llvm_emit.target_triple target;
      "target-cpu", !target_cpu;
      "opt", string_of_int (effective_opt ());
      "sanitize", Option.value ~default:"" (sanitize_mode ());
      "hot-reload", Option.value ~default:"" !hot_reload_prefix;
      "compile-so", string_of_bool !compile_so;
      "rc-trace", string_of_bool (rc_trace_enabled ());
      "flags", unit_flags;
      "input", March_cas.Object_store.input_name;
    ]
    @ List.map (fun v ->
        ("env:" ^ v, match Sys.getenv_opt v with Some x -> "=" ^ x | None -> "unset"))
      object_key_env
    @ (if debug then [ "cwd", Sys.getcwd () ] else []))

(* Put the unit's IR at the store's fixed input name: a symbolic link to the
   IR file this process wrote, or a copy where a link cannot be made. *)
let place_unit_ir ~(ll : string) ~(text : string) ~(at : string) : unit =
  let abs = if Filename.is_relative ll then Filename.concat (Sys.getcwd ()) ll else ll in
  try Unix.symlink abs at
  with Unix.Unix_error _ ->
    let oc = open_out_bin at in
    Fun.protect ~finally:(fun () -> close_out_noerr oc) (fun () -> output_string oc text)

(** Run [cmd]; its exit code and what it wrote to stderr. *)
let run_capturing_stderr (cmd : string) : int * string =
  let err = Filename.temp_file "march_cc" ".err" in
  let rc = Sys.command (Printf.sprintf "( %s ) 2> %s" cmd (Filename.quote err)) in
  let text = In_channel.with_open_bin err In_channel.input_all in
  Sys.remove err;
  rc, text

(** Emit [tir], compile it and link [out_bin], then store the binary under
    the post-TIR key [ch] (and the source-level key, when there is one).
    Called by [compile] on a post-TIR cache miss.  The labelled arguments are
    [compile]'s own values and the [bin/main.ml] helpers the stage still
    reads, under the names they have there.  Exits the process on a clang or
    link failure, as it did in place. *)
let run ~target ~tir ~pre_opt_tir ~entry ~is_user_file ~report_diags ~pipe ~typecheck_env ~desugared ~stdlib_decls ~user_files ~is_wasm ~target_label ~basename ~out_bin ~ll_tmp ~write_ll_tmp ~write_unit_lls ~publish_ll ~stamp ~store ~ch ~source_cas_state ~hcr_manifest ~embed_hcr_metadata ~hr_impl_hashes ~rpc_impl_hashes ~remote_sig_hashes ~hr_sig_hashes ~cap_attrib ~cap_decls ~cap_manifest ~replay_log ~depend_store ~hr_config ~shell_linker_flag ~own_caps_of_this_module ~stdlib_span_files ~emit_key_extra () =
  let () = March_tir.Llvm_toplevel.rc_checks := sanitize_mode () <> None in
  let () = if Sys.getenv_opt "MARCH_EMIT_PROF" <> None then begin
      let t0 = ref (Unix.gettimeofday ()) in
      March_tir.Llvm_units.prof_hook := (fun l ->
          let t = Unix.gettimeofday () in
          Printf.eprintf "[emit-prof] %7.3fs %s\n%!" (t -. !t0) l; t0 := t) end in
  (* The store, opened before emission, when this build may leave units
     out: every condition under which the store is not used further down
     ([obj_store]), and the builds that need every unit's emission (the
     verifier's and the representation audit's findings accumulate as units
     are emitted; debug information and RC tracing are one unit anyway). *)
  let weaken = emit_skip_weaken () in
  let skip_store =
    if object_store_disabled () || emit_skip_disabled () || is_wasm
       || String.lowercase_ascii !target_cpu = "native"
       || March_tir.Tir_verify.enabled () || March_tir.Llvm_ctx.repr_audit_on_now ()
       || !March_tir.Llvm_toplevel.debug_info || rc_trace_enabled ()
    then None
    else March_cas.Object_store.open_store () in
  (if Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" <> None then
     Printf.eprintf "[emit-skip] store=%b no-store=%b no-skip=%b wasm=%b verify-tir=%b audit=%b dbg=%b rc-trace=%b\n%!"
       (skip_store <> None) (object_store_disabled ()) (emit_skip_disabled ()) is_wasm
       (March_tir.Tir_verify.enabled ())
       (March_tir.Llvm_ctx.repr_audit_on_now ()) !March_tir.Llvm_toplevel.debug_info
       (rc_trace_enabled ()));
  let skip : March_tir.Llvm_units.skip option =
    match skip_store, weaken, Sys.getenv_opt "MARCH_EMIT_SKIP_LOG" with
    | None, None, _ -> None
    | None, Some _, None -> None
    | _ ->
      (* The key's [extra]: the compiler and every switch that changes
         emitted code, as the binary cache keys them, and the rewrites the
         driver applies to a unit's text ([units_finish]). *)
      let extra = lazy (String.concat "|" [
          emit_key_extra ();
          (match !shell_ident_decls with Some _ -> "shell-node" | None -> "no-shell");
          string_of_bool (rc_trace_enabled ());
          Option.value ~default:"" (sanitize_mode ()) ]) in
      Some { March_tir.Llvm_units.
             sk_key = (fun view -> March_cas.Unit_key.make ?weaken ~extra:(Lazy.force extra) view);
             sk_find = (fun key ->
                 match skip_store, weaken with
                 | Some st, None ->
                   Option.bind (March_cas.Object_store.get_record st ~key) (fun payload ->
                       match (Marshal.from_string payload 0 : string * string) with
                       | r -> Some r
                       | exception _ -> None)
                 | _ -> None);
             sk_verify = object_store_verify () } in
  (* The shared unit first; [units] are the others. *)
  let ir, units =
    match effective_units target tir with
    | None ->
      March_tir.Llvm_emit.emit_module ~fast_math:!fast_math ~pmap_threshold:!pmap_threshold ~target ~hot_reload:(hr_config ()) ~impl_hashes:hr_impl_hashes ~remote_impl_hashes:rpc_impl_hashes ~remote_sig_hashes:remote_sig_hashes ~hr_sig_hashes ~emit_main:(not !compile_so) ~cap_attrib ~cap_decls ?cap_manifest
        ~k_table:pipe.March_tir.Contract_pipeline.k_table tir, []
    | Some units ->
      March_tir.Llvm_emit.emit_module_units_skip ~units ~fork_map:units_fork_map ~jobs:(units_emit_jobs ()) ~finish:(finish_ir target) ?summarize:(shell_summarize ()) ?skip ~fast_math:!fast_math ~pmap_threshold:!pmap_threshold ~target ~hot_reload:(hr_config ()) ~impl_hashes:hr_impl_hashes ~remote_impl_hashes:rpc_impl_hashes ~remote_sig_hashes:remote_sig_hashes ~hr_sig_hashes ~emit_main:(not !compile_so) ~cap_attrib ~cap_decls ?cap_manifest
        ~k_table:pipe.March_tir.Contract_pipeline.k_table tir in
  let units : unit_state list = List.map (function
      | March_tir.Llvm_units.Emitted e ->
        { u_emitted = Some e; u_reused = None; u_summary = e.March_tir.Llvm_units.e_summary }
      | March_tir.Llvm_units.Reused { r_key; r_text; r_summary; r_force } ->
        { u_emitted = None; u_reused = Some (r_key, r_text, r_force); u_summary = r_summary })
      units in
  !March_tir.Llvm_units.prof_hook "emit_module_units returned";
  (if Sys.getenv_opt "MARCH_EMIT_SKIP_DEBUG" <> None then
     Printf.eprintf "[emit-skip] hashed inputs that emission changed: [%s]\n%!"
       (String.concat "; " (March_cas.Unit_key.changed_since_make ())));
  let ir = embed_hcr_metadata (hcr_manifest ch) ir in
  let ir = match !shell_ident_decls with
    | Some decls ->
      (* The functions a shell fragment may call instead of copying:
         this build's, with the signatures it emitted and the
         parameter modes its Perceus placed RC against. *)
      let is_slot n = match hr_config () with
        | Some cfg -> March_tir.Hot_reload.is_slot_fn cfg n
        | None -> false in
      ir ^ March_jit.Shell_ident.ir_global
        { March_jit.Shell_ident.decls;
          tags = March_jit.Shell_ident.tags_of_types tir.March_tir.Tir.tm_types;
          fns = March_jit.Shell_ident.node_fns_of_signatures
              ~signatures:(March_jit.Shell_ident.signatures ir
                           @ List.concat_map (fun u -> shell_signatures u.u_summary) units)
              ~is_slot
              ~modes:March_tir.Clo_flags.borrowed_params }
    | None -> ir in
  let ir = finish_ir target ir in
  !March_tir.Llvm_units.prof_hook "post";
  stamp "llvm-emit";
  (* clang reads the per-process temp, never the shared [ll_file]
     another concurrent compile of this source may be rewriting; see
     [ll_tmp] above. *)
  write_ll_tmp ir;
  let unit_lls =
    write_unit_lls (List.map (fun u ->
        Option.map (fun e -> e.March_tir.Llvm_units.e_text) u.u_emitted) units) in
  (* The IR text of unit [k] >= 1, emitting it now if it was left out; the
     text then goes to the unit's IR file as the others' did. *)
  let force_unit (k : int) : string =
    let u = List.nth units (k - 1) in
    let was_out = u.u_emitted = None in
    let text = unit_text u in
    if was_out then begin
      let oc = open_out (List.nth unit_lls (k - 1)) in
      output_string oc text;
      close_out oc
    end;
    text in
  if is_wasm then begin
    (* ── WASM compilation path ──────────────────────────────────── *)
    let wasm_runtime = match find_runtime_file "march_runtime_wasm.c" with
      | Some p -> p
      | None ->
        (* Fall back to main runtime with -DMARCH_WASM *)
        (match find_runtime_file "march_runtime.c" with
         | Some p -> p
         | None ->
           Printf.eprintf "march: cannot find runtime for WASM target\n"; exit 1)
    in
    let triple = March_tir.Llvm_emit.target_triple target in
    let opt_flag = Printf.sprintf " -O%d" (effective_opt ()) in
    let clang, target_flags, extra_sources, ffi_links = match target with
      | March_tir.Llvm_emit.Wasm64Wasi | March_tir.Llvm_emit.Wasm32Wasi ->
        let wasi_sdk = match Sys.getenv_opt "WASI_SDK_PATH" with
          | Some p -> p
          | None ->
            if Sys.file_exists "/opt/wasi-sdk" then "/opt/wasi-sdk"
            else begin
              Printf.eprintf "march: wasi-sdk not found. Set WASI_SDK_PATH or install to /opt/wasi-sdk\n";
              exit 1
            end
        in
        (Filename.concat wasi_sdk "bin/clang",
         " --sysroot=" ^ Filename.quote (Filename.concat wasi_sdk "share/wasi-sysroot"),
         [], [])
      | _ ->
        (* Prefer the existing SDK and Homebrew candidates, and support
           an explicit Clang or a wasm32 toolchain installed on PATH. *)
        let clang =
          match Sys.getenv_opt "MARCH_WASM_CLANG" with
          | Some p when p <> "" -> p
          | _ ->
            let candidates =
              Option.to_list (Option.map
                (fun p -> Filename.concat p "bin/clang") (Sys.getenv_opt "WASI_SDK_PATH"))
              @ ["/opt/wasi-sdk/bin/clang"; "/opt/homebrew/opt/llvm/bin/clang";
                 "/usr/local/opt/llvm/bin/clang"] in
            Option.value ~default:"clang" (List.find_opt Sys.file_exists candidates)
        in
        let tracing_flag, heap_sources =
          if !wasm_tracing_heap then
            match find_runtime_file "march_wasm_heap.c" with
            | Some p -> " -DMARCH_WASM_TRACING_HEAP", [p]
            | None ->
              prerr_endline "march: cannot find march_wasm_heap.c for --wasm-tracing-heap";
              exit 1
          else "", [] in
        let ffi_inc =
          if !ffi_c_files = [] then ""
          else " -I" ^ Filename.quote (Filename.dirname wasm_runtime) in
        (* wasm-ld gives a module 64 KiB of stack, above its static data, so
           an overflow silently overwrites that data (a dev build releasing a
           500-level JSON value did).  With the stack first an overflow runs
           below address 0 and traps.  256 KiB is twice what a dev build
           needs to parse and release a 512-level JSON value, and leaves room in
           a module whose embedder caps its memory at 1 MiB; it is zeroed
           address space, not file size.
           An `--ffi-link` flag comes later on the line and overrides both. *)
        let flags =
          " -ffreestanding -nostdlib -Wl,--no-entry"
          ^ " -Wl,--stack-first -Wl,-z,stack-size=262144"
          ^ " -Wl,--export-memory -Wl,--fatal-warnings -Wl,--error-limit=0" ^ tracing_flag ^ ffi_inc in
        (* Ed25519, X25519 and the post-quantum functions take a second to
           compile, so only a program that calls one gets them. *)
        let crypto_sources, crypto_inc =
          let called = March_tir.Llvm_builtins.called_c_symbols () in
          let wants p = List.exists (String.starts_with ~prefix:p) called in
          if List.exists wants [ "march_ed25519_"; "march_x25519"; "march_mlkem768_"; "march_mldsa65_" ]
          then match find_runtime_file "march_wasm_crypto.c" with
            | Some p ->
              [p], " -I" ^ Filename.quote (Filename.concat (Filename.dirname p) "third_party/freestanding")
            | None -> prerr_endline "march: cannot find march_wasm_crypto.c"; exit 1
          else [], "" in
        let flags = flags ^ crypto_inc in
        (clang, flags, crypto_sources @ heap_sources @ List.rev !ffi_c_files, List.rev !ffi_link_flags)
    in
    let wasm_dbg_flag = if !debug_mode || !debug_tui_mode || !debug_info then " -g" else "" in
    let inputs = String.concat " " (List.map Filename.quote
      (wasm_runtime :: ll_tmp :: extra_sources @ ffi_links)) in
    let cmd = Printf.sprintf
      "%s --target=%s%s%s%s -DMARCH_WASM -Wno-unused-command-line-argument %s -o %s"
      (Filename.quote clang) triple target_flags opt_flag wasm_dbg_flag inputs
      (Filename.quote out_bin) in
    Proof_overlap.join ();
    let rc, cc_stderr = run_capturing_stderr cmd in
    publish_ll ();
    let undefined, only_undefined = Wasm_report.undefined_symbols cc_stderr in
    let diags, other =
      if rc = 0 then [], []
      else
        Wasm_report.diagnose ~target:triple ~entry
          ~is_user_file
          ~decls:desugared.March_ast.Ast.mod_decls pre_opt_tir undefined in
    if diags <> [] && other = [] && only_undefined then begin
      report_diags diags; exit 1
    end;
    prerr_string cc_stderr;
    if rc <> 0 then begin
      report_diags diags;
      Printf.eprintf "march: WASM compilation failed (exit %d)\n  cmd: %s\n" rc cmd; exit 1
    end else begin
      stamp "clang";
      March_cas.Cas.store_artifact store ch out_bin;
      (match source_cas_state with
       | Some (src_store, src_ch) ->
         March_cas.Cas.store_artifact src_store src_ch out_bin;
         March_cas.Cas.store_diagnostics src_store src_ch
           (Buffer.contents replay_log);
         Option.iter (fun f -> f ~user_files ~artifact:out_bin
                         ~diag:(Buffer.contents replay_log)) !depend_store
       | None -> ());
      Printf.eprintf "compiled %s (%s)\n" out_bin target_label;
      (match target with
       | March_tir.Llvm_emit.Wasm32Unknown ->
         Option.iter prerr_string (Wasm_report.import_note (Wasm_report.runtime_imports out_bin))
       | _ -> ())
    end
  end else begin
    (* ── Native compilation path ────────────────────────────────── *)
    (* Before any runtime C is compiled: a program that reaches a codec
       this host (or target) lacks stops here with the package name,
       not at a link error (or, before Stage 3, a run-time Err). *)
    check_codecs_available ~cross:(linux_arch_str (parse_target !target_str) <> None);
    check_quic_available ~cross:(linux_arch_str (parse_target !target_str) <> None);
    if !static_build then
      Static_link.check_supported ~hot_reload:(!hot_reload_prefix <> None)
        ~compile_so:!compile_so
        ~cross:(linux_arch_str (parse_target !target_str) <> None)
        ~macos:(host_is_darwin ()) ~musl:(Static_link.cc_targets_musl (native_cc ()));
    (* --static: the archives the program needs, resolved now, before
       any runtime C is compiled, so a missing one is the named-package
       error and nothing else. *)
    let static_libs_for r =
      if host_is_darwin () then
        Static_link.macos_link_args ~r ~openssl_flags:(Lazy.force openssl_probe_flags)
          ~zstd_flags:(Option.value ~default:"" (Lazy.force zstd_probe))
          ~brotli_flags:(Option.value ~default:"" (Lazy.force brotli_probe))
      else Static_link.musl_link_args ~r ~openssl_flags:(Lazy.force openssl_probe_flags) in
    let static_reached =
      Static_link.reached (March_tir.Llvm_builtins.called_c_symbols ()) in
    let static_libs_reached =
      if !static_build then static_libs_for static_reached else "" in
    let runtime = match find_runtime_file "march_runtime.c" with
      | Some p -> p
      | None ->
        Printf.eprintf "march: cannot find runtime/march_runtime.c\n"; exit 1
    in
    let opt_flag = Printf.sprintf " -O%d" (effective_opt ()) in
    let runtime_dir = Filename.dirname runtime in
    let http_c      = Filename.concat runtime_dir "march_http.c" in
    let extras_c2   = Filename.concat runtime_dir "march_extras.c" in
    let compress_c2 = Filename.concat runtime_dir "march_compress.c" in
    let blake3_c2 = Filename.concat runtime_dir "march_blake3.c" in
    let blake3_impl_c2 = Filename.concat runtime_dir "third_party/blake3/blake3.c" in
    let blake3_dispatch_c2 = Filename.concat runtime_dir "third_party/blake3/blake3_dispatch.c" in
    let blake3_portable_c2 = Filename.concat runtime_dir "third_party/blake3/blake3_portable.c" in
    let hcr_identity_c2 = Filename.concat runtime_dir "march_hcr_identity.c" in
    let target_hcr_abi = March_tir.Hcr_abi.of_target target in
    let hcr_identity_flags =
      match target_hcr_abi, !hot_reload_prefix with
      | Ok abi, Some prefix ->
        let macro name value =
          " -D" ^ name ^ "=" ^ Filename.quote ("\"" ^ value ^ "\"") in
        macro "MARCH_HCR_ABI_ID" (March_tir.Hcr_abi.abi_id abi)
        ^ macro "MARCH_HCR_TRIPLE" abi.llvm_triple
        ^ macro "MARCH_HCR_TARGET" abi.canonical_target
        ^ macro "MARCH_HCR_PREFIX" prefix
      | _ -> "" in
    let opt_file2 f = if Sys.file_exists f then Printf.sprintf " %s" f else "" in
    (* One file per optional codec, compiled only when its library
       resolves (cross targets: never); see check_codecs_available. *)
    let codec_c2 =
      let is_cross = linux_arch_str (parse_target !target_str) <> None in
      (if not is_cross && Lazy.force zstd_probe <> None then
         opt_file2 (Filename.concat runtime_dir "march_compress_zstd.c") else "")
      ^ (if not is_cross && Lazy.force brotli_probe <> None then
           opt_file2 (Filename.concat runtime_dir "march_compress_brotli.c") else "") in
    let sched_c2  = Filename.concat runtime_dir "march_scheduler.c" in
    let ffi_c2    = Filename.concat runtime_dir "march_ffi.c" in
    let sha1_c2   = Filename.concat runtime_dir "sha1.c" in
    let base64_c2 = Filename.concat runtime_dir "base64.c" in
    (* Runtime-owned C sources, kept separate from the user's own FFI
       shims below: only these are eligible for the precompiled-object
       cache (Stage A, see the runtime_objs binding further down) —
       user shims are per-project and must stay per-invocation. *)
    (* Vendored mimalloc as march_alloc's allocator (see
       runtime/march_alloc.h).  Needs the vendored sources AND the
       shim header staged next to the runtime (a partially staged
       _build/default/runtime silently falls back to libc), a native
       target, and no sanitizer / --compile-so / MARCH_MALLOC=libc
       ([mimalloc_requested]). *)
    let mimalloc_dir = Filename.concat runtime_dir "third_party/mimalloc" in
    let mimalloc_c = Filename.concat mimalloc_dir "src/static.c" in
    let alloc_h = Filename.concat runtime_dir "march_alloc.h" in
    let use_mimalloc =
      mimalloc_requested ()
      && (match parse_target !target_str with
          | March_tir.Llvm_emit.Native -> true | _ -> false)
      && Sys.file_exists mimalloc_c && Sys.file_exists alloc_h
      && Sys.file_exists (Filename.concat mimalloc_dir "include/mimalloc.h") in
    (* -Dfree=march_free_any -Drealloc=march_realloc_any go into EVERY
       translation unit (runtime, user FFI shims, mimalloc itself,
       which never calls free()/realloc() by those names) so that every
       free()/realloc() routes by provenance; see runtime/march_alloc.h
       for why this is a -D and not a force-included header.
       MI_DEBUG=0: mimalloc defaults to its debug build unless NDEBUG,
       and the runtime's own asserts need NDEBUG unset. *)
    (* MI_TLS_SLOT=89 (macOS only): mimalloc finds the calling thread's
       heap through a TLS variable, and on Darwin every _Thread_local
       access is a call to _tlv_get_addr -- one per mi_malloc, ~10% of
       bench/binary_trees.  With MI_TLS_SLOT it reads the heap pointer
       straight from a reserved pthread TSD slot instead, which is what
       upstream mimalloc does in every macOS build that overrides malloc
       (prim.h, MI_MALLOC_OVERRIDE; slot 89 is libpthread's
       __PTK_FRAMEWORK_OLDGC_KEY9, unused since the Objective-C GC was
       removed).  Linux keeps the TLS variable, which is a
       thread-pointer-relative load there.  See
       specs/progress/2026-10-07-alloc-free-fast-path.md. *)
    let mimalloc_tls_flag =
      if Sys.file_exists "/System/Library/CoreServices"
         && not (Sys.file_exists "/proc/version")
         (* Not in a library: the process that loads it may have a mimalloc
            of its own (a March program, another March library), and two
            would share the slot. *)
         && not (C_exports.building ())
      then " -DMI_TLS_SLOT=89" else "" in
    let alloc_flags =
      if use_mimalloc then
        Printf.sprintf
          " -DMARCH_USE_MIMALLOC -DMI_DEBUG=0%s -Dfree=march_free_any -Drealloc=march_realloc_any -I%s -I%s"
          mimalloc_tls_flag
          (Filename.quote runtime_dir)
          (Filename.quote (Filename.concat mimalloc_dir "include"))
      else "" in
    let runtime_extra_c =
      (if use_mimalloc then " " ^ mimalloc_c else "") ^
      (if Sys.file_exists http_c then
        let simd_c    = Filename.concat runtime_dir "march_http_parse_simd.c" in
        let resp_c    = Filename.concat runtime_dir "march_http_response.c" in
        let io_c      = Filename.concat runtime_dir "march_http_io.c" in
        let evloop_c  = Filename.concat runtime_dir "march_http_evloop.c" in
        let udp_c     = Filename.concat runtime_dir "march_udp.c" in
        let tls_c2    = Filename.concat runtime_dir "march_tls.c" in
        Printf.sprintf " %s %s %s%s%s%s%s%s%s%s%s%s" http_c sha1_c2 base64_c2
          (opt_file2 simd_c) (opt_file2 sched_c2) (opt_file2 resp_c)
          (opt_file2 io_c) (opt_file2 evloop_c ^ opt_file2 (Filename.concat runtime_dir "march_hpack.c") ^ opt_file2 (Filename.concat runtime_dir "march_h2_frame.c") ^ opt_file2 (Filename.concat runtime_dir "march_h2_conn.c")) (opt_file2 udp_c)
          (opt_file2 tls_c2 ^ opt_file2 (Filename.concat runtime_dir "march_tls_session.c") ^ opt_file2 (Filename.concat runtime_dir "march_tls_server.c") ^ opt_file2 (Filename.concat runtime_dir "march_https.c") ^ opt_file2 (Filename.concat runtime_dir "march_https_tls.c")) (opt_file2 extras_c2) (opt_file2 compress_c2 ^ codec_c2)
      else
        (* march_extras.c references base64_encode (base64.c) and sha1
           (sha1.c), so link them whenever extras is linked — independent
           of the HTTP stack (else an extras-but-no-http build tree fails
           with undefined _base64_encode / _sha1). opt_file2-guarded. *)
        Printf.sprintf "%s%s%s%s%s" (opt_file2 sched_c2) (opt_file2 extras_c2)
          (opt_file2 compress_c2 ^ codec_c2) (opt_file2 base64_c2) (opt_file2 sha1_c2))
      ^ (opt_file2 ffi_c2)
      ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_dispatch.c") else "")  (* HCR dispatch table *)
      ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_trace.c") else "")  (* R8 trace sessions *)
      ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_reload.c")    else "")  (* HCR reload server *)
      ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_shell.c")     else "")  (* shell listener: signed EVAL of fragments *)
      ^ (if not !compile_so then
           opt_file2 blake3_c2 ^ opt_file2 blake3_impl_c2
           ^ opt_file2 blake3_dispatch_c2 ^ opt_file2 blake3_portable_c2
         else "")  (* BLAKE3 for server-side cap_root recompute *)
      ^ (if not !compile_so then opt_file2 (Filename.concat runtime_dir "march_cap_lattice.c") else "")  (* cap subsumption/normalize for ACTIVATE4 admission *)
      ^ opt_file2 (Filename.concat runtime_dir "march_ctx_escape.c")  (* ~H contextual escapers; referenced by march_extras.c *)
      ^ opt_file2 (Filename.concat runtime_dir "march_handle.c")  (* handle boxes; referenced by march_runtime.c *)
      ^ opt_file2 (Filename.concat runtime_dir "march_file_beneath.c")  (* File.Dir: opens beneath a directory fd *)
      ^ opt_file2 (Filename.concat runtime_dir "tweetnacl.c")  (* ed25519 (ACTIVATE verification) + X25519; core since the node-certificate builtins (march_nacl.c) *)
      ^ opt_file2 (Filename.concat runtime_dir "march_nacl.c") (* ed25519_* / x25519 builtins *)
      ^ opt_file2 (Filename.concat runtime_dir "pqc.c")        (* vendored ML-KEM-768 / ML-DSA-65 (third_party/) *)
      ^ opt_file2 (Filename.concat runtime_dir "march_pqc.c")  (* mlkem768_* / mldsa65_* builtins over pqc.c *)
      ^ (opt_file2 (Filename.concat runtime_dir "march_remote_registry.c"))  (* L4 remote registry *)
      ^ (opt_file2 (Filename.concat runtime_dir "march_monitor_registry.c")) (* dist monitor registry *)
      ^ (opt_file2 (Filename.concat runtime_dir "march_observe.c")) (* observe socket *)
      ^ (opt_file2 (Filename.concat runtime_dir "march_observe_snapshot.c")) (* observe verbs *)
      ^ (opt_file2 (Filename.concat runtime_dir "march_observe_debug.c")) (* signed debug verbs *)
      ^ (opt_file2 (Filename.concat runtime_dir "march_sig.c")) (* deploy-key signatures, nonces, audit log *)
      ^ (opt_file2 (Filename.concat runtime_dir "march_authority.c")) (* the run-time authority's policy (ocap p4) *)
      ^ (if hcr_identity_flags <> "" then opt_file2 hcr_identity_c2 else "")
      ^ (opt_file2 (Filename.concat runtime_dir "march_reclaim.c"))  (* epoch reclamation of dead procs; referenced by march_scheduler.c *)
    in
    (* User FFI shim sources from forge.toml [[ffi]] (--ffi-c). *)
    let user_ffi_c =
      String.concat "" (List.rev_map (fun f -> " " ^ Filename.quote f) !ffi_c_files) in
    let extra_c_files = runtime_extra_c ^ user_ffi_c in
    (* OpenSSL flags for TLS *)
    let openssl_flags2 = Lazy.force openssl_probe_flags in
    let evloop_flag =
      let evloop_c = Filename.concat runtime_dir "march_http_evloop.c" in
      (* Event-loop HTTP server is opt-in: it runs handlers on non-blocking
 loop threads that cannot perform blocking I/O (e.g. a synchronous DB
 connect), which hangs DB-backed apps. Default to thread-per-connection
 (blocking sockets, works on any worker thread); set MARCH_HTTP_EVLOOP=1
 to opt back into the event-loop server. *)
if Sys.file_exists evloop_c
 && (try Sys.getenv "MARCH_HTTP_EVLOOP" = "1" with Not_found -> false)
then " -DMARCH_HTTP_USE_EVLOOP" else ""
    in
    let compress_flags2 = Lazy.force compress_probe_flags in
    let math_flag = if Sys.unix then " -lm" else "" in
    (* musl needs an explicit -lucontext for the scheduler's green
       threads; glibc has them in libc. See ucontext_link_flags. *)
    let ucontext_flag = ucontext_link_flags () in
    let dbg_flag = if !debug_mode || !debug_tui_mode || !debug_info then " -g" else "" in
    let san_flag = sanitize_clang_flag () in
    (* User FFI linker flags from forge.toml [[ffi]] (--ffi-link), e.g. -lz. *)
    let ffi_link = String.concat "" (List.rev_map (fun f -> " " ^ shell_linker_flag f) !ffi_link_flags) in
    (* When compiling user FFI shims, put the runtime dir on the include
       path so their `#include "march_ffi.h"` resolves with no config. *)
    let ffi_inc = if !ffi_c_files = [] then ""
                  else Printf.sprintf " -I%s" (Filename.quote runtime_dir) in
    (* Target-derived C compiler + linker decisions (cross-compilation).
       [xtarget] is re-parsed locally so nothing here depends on the
       build host: a cross Linux .so/binary needs Linux linker flags even
       when built on macOS, and vice versa. *)
    let xtarget = parse_target !target_str in
    let hcr_abi =
      match March_tir.Hcr_abi.of_target xtarget with
      | Ok abi -> Some abi
      | Error _ -> None
    in
    let link_is_linux =
      match hcr_abi with
      | Some abi -> abi.platform = March_tir.Hcr_abi.Elf
      | None ->
        March_tir.Llvm_emit.target_is_linux xtarget
        || (match xtarget with
            | March_tir.Llvm_emit.Native -> Sys.file_exists "/proc/version"
            | _ -> false) in
    let rdynamic_flag =
      (* Export all symbols so dlopen'd patch .so can resolve back to server.
         Pass via -Wl, so the flag goes straight to the linker, not the clang driver.
         Linux (GNU ld): --export-dynamic. macOS (ld64): -export_dynamic. *)
      if !hot_reload_prefix <> None && not !compile_so then
        if link_is_linux then " -Wl,--export-dynamic"
        else " -Wl,-export_dynamic"
      else "" in
    let so_flag =
      if !compile_so then
        (* A patch .so carries NO runtime (see patch_inputs below):
           every march_* symbol it references stays undefined and
           binds at dlopen time to the host process, whose baseline
           was linked with -export_dynamic/--export-dynamic above.
           Linux (GNU ld/lld): a -shared link leaves undefined symbols
           undefined by default; --allow-shlib-undefined only covers
           the shared libraries on the link line.  macOS (ld64) needs
           -undefined dynamic_lookup or the link fails.
           -Bsymbolic (Linux): the patch's references to its OWN
           default-visible symbols (the exported boundary functions,
           e.g. the direct fallback a dispatched call site keeps for
           the table-not-ready window) bind inside the patch at link
           time instead of through the global scope, where the
           baseline's same-named v1 would win.  This replaces the
           RTLD_DEEPBIND the reload server used to dlopen with, which
           AddressSanitizer refuses; macOS's two-level namespace
           binds intra-image references the same way by default. *)
        let undef = if link_is_linux
                    then " -Wl,--allow-shlib-undefined -Wl,-Bsymbolic"
                    else " -undefined dynamic_lookup" in
        " -shared -fPIC" ^ undef
      else if C_exports.building () then begin
        (* A `--export` library carries its runtime.  Only its entry points
           and the calls that make and release a String are visible, so two
           March libraries, or a library and a March program that loads it, do
           not see each other's runtime. *)
        let symbols =
          [ "march_string_lit"; "march_decrc" ]
          @ List.map (fun x -> x.March_tir.Llvm_toplevel.x_symbol)
              !March_tir.Llvm_toplevel.c_exports in
        let list = Filename.temp_file "march-exports" ".txt" in
        at_exit (fun () -> try Sys.remove list with Sys_error _ -> ());
        Out_channel.with_open_text list (fun oc ->
            if link_is_linux then
              Printf.fprintf oc "{ global: %s; local: *; };\n" (String.concat "; " symbols)
            else List.iter (Printf.fprintf oc "_%s\n") symbols);
        if link_is_linux then
          " -shared -Wl,-Bsymbolic -Wl,-z,defs -Wl,--version-script=" ^ Filename.quote list
        else " -shared -Wl,-exported_symbols_list," ^ Filename.quote list
      end
      else "" in
    let reload_ldl =
      (* -ldl is needed on Linux for dlopen; macOS has it in libc. *)
      if !hot_reload_prefix <> None && not !compile_so
         && link_is_linux then " -ldl" else "" in
    let cap_sandbox_define =
      (* --cap-sandbox: embed a DENY-DEFAULT SBPL profile derived from
         this module's own inferred capabilities, applied by
         march_sandbox_install() before any user code runs
         (the MARCH_CAP_PROFILE block in runtime/march_runtime.c).

         Defense in depth only: whoever builds the binary chooses
         whether to compile it in, so a hostile publisher omits it.
         Its value is a binary you built and trust, deployed where
         forge is not the launcher (systemd, a supervisor) --- the
         case `forge cap run` cannot reach.  Externally imposed
         enforcement stays the stronger mechanism.

         Baseline mirrors forge/lib/cap_sandbox.ml's sbpl_baseline,
         minus process-exec (gated on IO.Process below; forge needs it
         unconditionally for a different reason); the two are kept in
         step by test/test_cap_sandbox_profile.ml. *)
      if not !cap_sandbox then ""
      else begin
        (* Filter to THIS module's own functions.  Using the whole
           closure table unions in every linked stdlib function and
           yields the app-invariant "needs everything" set --- which
           would grant a pure program network and filesystem write
           access, i.e. a sandbox that sandboxes nothing.  Same
           filtering as `march caps`. *)
        let caps = own_caps_of_this_module
  ~stdlib_files:(stdlib_span_files stdlib_decls) typecheck_env desugared in
        let declared_scopes =
          March_typecheck.Typecheck.declared_cap_scopes typecheck_env in
        let holds klass =
          List.exists (fun c ->
              March_caps.Cap_lattice.cap_subsumes klass c
              || March_caps.Cap_lattice.cap_subsumes c klass) caps
        in
        let b = Buffer.create 512 in
        Buffer.add_string b "(version 1)(deny default)";
        Buffer.add_string b "(allow file-read* file-read-metadata)";
        Buffer.add_string b
          "(allow file-write-data (literal \\\"/dev/null\\\") \
           (literal \\\"/dev/stdout\\\") (literal \\\"/dev/stderr\\\") \
           (literal \\\"/dev/tty\\\"))";
        Buffer.add_string b "(allow sysctl-read)(allow mach*)(allow signal)";
        Buffer.add_string b "(allow ipc-posix-shm)";
        if holds "IO.Gpu" then
          Printf.bprintf b "(allow iokit-open (iokit-user-client-class \\\"%s\\\"))"
            March_forge.Cap_sandbox.metal_user_client;
        (* Scoped filesystem grants.
           WRITE only, and that asymmetry is measured, not assumed:

           - file-write is not granted by the baseline, so narrowing it
             to a subpath genuinely enforces.  Verified both ways: an
             in-scope write succeeds, an out-of-scope one is refused.
           - file-read IS granted by the baseline, unconditionally,
             because dyld must map system libraries before any user
             code exists.  A scoped read allow would therefore be
             DECORATIVE — it adds nothing to a blanket grant already
             present.  Narrowing the baseline was tried and aborts the
             runtime (SIGABRT) even with /usr/lib, /System, /usr/share
             and /dev/urandom explicitly allowed.  So IO.FileRead stays
             advisory here rather than shipping a rule that looks like
             enforcement and is not.  Linux scopes reads properly via
             the mount-namespace allow-list in forge/lib/cap_sandbox.ml.

           Symlinks: the kernel matches subpaths AFTER resolving
           symlinks, while normalization here is lexical (the build
           machine's filesystem is not the deployment machine's).  A
           "/tmp/x" subpath baked in here would match nothing on macOS
           (/tmp -> /private/tmp) and deny every in-scope write.  So
           the scoped clauses are NOT part of the compile-time profile
           text: the lexical scopes travel separately as
           MARCH_CAP_WRITE_SCOPES, and march_sandbox_install()
           realpath()s each one on the deployment machine (longest
           existing prefix, rest re-appended) and appends the subpath
           clauses before sandbox_init. *)
        let write_scopes =
          List.filter_map (fun (cap, sc) ->
              if March_caps.Cap_lattice.cap_subsumes "IO.FileWrite" cap
                 || March_caps.Cap_lattice.cap_subsumes cap "IO.FileWrite"
              then Some sc else None)
            declared_scopes
        in
        (* C string literals for the scopes, comma-separated, used as
           an array initializer by the runtime.  Escapes only what C
           needs (quote, backslash, controls as octal); UTF-8 bytes
           pass through untouched. *)
        let c_string_lit (str : string) : string =
          let buf = Buffer.create (String.length str + 2) in
          Buffer.add_char buf '"';
          String.iter (fun c ->
              match c with
              | '"' -> Buffer.add_string buf "\\\""
              | '\\' -> Buffer.add_string buf "\\\\"
              | c when Char.code c < 0x20 || Char.code c = 0x7f ->
                Buffer.add_string buf (Printf.sprintf "\\%03o" (Char.code c))
              | c -> Buffer.add_char buf c) str;
          Buffer.add_char buf '"';
          Buffer.contents buf
        in
        let scoped_write_lits =
          if not (holds "IO.FileWrite") then []
          (* An unscoped grant among them means any path: narrowing
             would be a lie if one declaration is unrestricted. *)
          else if write_scopes = []
               || List.exists (fun sc -> sc = None) write_scopes then begin
            Buffer.add_string b "(allow file-write*)";
            []
          end else
            List.sort_uniq compare
              (List.filter_map (Option.map March_caps.Cap_scope.normalize)
                 write_scopes)
            |> List.map c_string_lit
        in
        (* Network is split by direction, not granted as network*.
           holds is bidirectional, so a program holding only
           IO.NetConnect makes holds "IO.Network" true; granting
           network* on that would hand it network-bind too.  Measured
           2026-09-28 (macOS 26, arm64) with sandbox-exec and real
           March binaries:
           - a NetConnect-only client (tcp_connect by hostname, then
             Tls.https_get) runs under network-outbound alone.
             Name resolution needs it too: getaddrinfo talks to
             mDNSResponder over a unix socket, which is
             network-outbound, not mach-lookup ((allow mach* ) alone
             gives "getaddrinfo failed").
           - a NetListen-only HttpServer runs under network-bind +
             network-inbound, and fails to bind (EPERM) under
             network-outbound alone.
           Holding IO.Network (or IO) makes both true.  forge's
           profile_for makes the same split. *)
        if holds "IO.NetConnect" then
          Buffer.add_string b "(allow network-outbound)";
        if holds "IO.NetListen" then
          Buffer.add_string b "(allow network-bind)(allow network-inbound)";
        (* process-exec is gated with process-fork, NOT baseline.
           forge's profile_for keeps it unconditional because
           sandbox-exec must itself exec the target (deny -> exit 71);
           here the profile is applied from INSIDE the already-running
           process (march_sandbox_install), so nothing needs to exec
           it again.  Measured 2026-09-21 (macOS 26, arm64): without
           process-exec a sandboxed binary starts, spawns threads and
           allocates normally, and execve() returns EPERM.  This makes
           IO.Process cover exec on both backends (Linux denies
           execve/execveat via MARCH_CAP_DENY_EXEC below). *)
        if holds "IO.Process"   then
          Buffer.add_string b "(allow process-fork)(allow process-exec)";
        (* Per-capability DENY flags, consumed by the Linux
           seccomp-bpf builder in runtime/march_runtime.c.  Emitted on
           both platforms so the two backends are driven by one
           decision rather than two copies of it. *)
        let deny name held =
          if held then "" else " -DMARCH_CAP_DENY_" ^ name in
        let deny_flags =
          deny "NET"   (holds "IO.Network")
          (* holds is bidirectional, so IO.NetConnect alone makes
             holds "IO.Network" true and clears NET (socket() is
             needed to connect).  LISTEN is the narrower deny that
             still stops such a program from binding a listener. *)
          ^ deny "LISTEN" (holds "IO.NetListen")
          ^ deny "EXEC"  (holds "IO.Process")
          ^ deny "WRITE" (holds "IO.FileWrite")
        in
        (* Filename.quote the ALREADY-quoted C literal so the shell
           hands clang a real string; without the inner quotes the
           macro expands as bare SBPL tokens and the runtime will not
           compile. *)
        let scopes_define =
          if scoped_write_lits = [] then ""
          else
            " -DMARCH_CAP_WRITE_SCOPES="
            ^ Filename.quote (String.concat "," scoped_write_lits)
        in
        " -DMARCH_CAP_PROFILE="
        ^ Filename.quote ("\"" ^ Buffer.contents b ^ "\"")
        ^ scopes_define
        ^ deny_flags
      end in
    let strip_flag =
      (* Capability-by-absence (specs/2026-08-03-forge-cap-audit-design.md
         §4.1): drop runtime functions the program never references, so a
         binary physically cannot perform a capability it does not use —
         and `forge cap inspect` can read capabilities from what remains.

         Executables only.  A hot-reload .so resolves __march_init and
         __migrate_<Actor> via dlsym (runtime/march_reload.c:318-351),
         which the linker cannot see, so stripping would break hot
         deploy; the --hot-reload server build likewise exports symbols
         (-Wl,--export-dynamic above) for the dlopen'd patch .so to
         resolve against. *)
      if !compile_so || !hot_reload_prefix <> None then ""
      else if link_is_linux then " -Wl,--gc-sections"
      else " -Wl,-dead_strip" in
    let section_cflags =
      (* ELF --gc-sections only drops whole sections; without
         -ffunction-sections each object's .text is one section and
         individual functions survive (verified with gcc 11 and
         clang 18 — design §4.1).  Mach-O gets function granularity
         for free via .subsections_via_symbols.  Runtime_archive.ensure
         folds cflags into its cache key, so stale non-sectioned
         runtime objects are invalidated automatically. *)
      (if strip_flag <> "" && link_is_linux
       then " -ffunction-sections -fdata-sections"
       else "")
      (* Allocator flags ride along with the section flags: this
         binding is spliced into BOTH the cached-runtime-object cflags
         and the monolithic link command, which is exactly where the
         allocator selection has to be identical. *)
      ^ alloc_flags
      (* A `--export` library: position-independent code, in the runtime's
         objects and in the program's.  initial-exec makes a thread-local
         access one load instead of a call; the library's thread-locals then
         come out of the space the C library keeps for dlopen. *)
      ^ (if C_exports.building () then " -fPIC -ftls-model=initial-exec" else "") in
    (* Cleanup pads (lib/tir/unwind.ml): only a program that has some
       gets the runtime half, and with it a reference to the unwinder.
       clang finds that in libgcc (libgcc_eh under -static) or
       libSystem; zig links its libunwind only when asked. *)
    let unwind_define =
      if !March_tir.Unwind.active then " -DMARCH_UNWIND_PADS=1" else "" in
    let unwind_libs =
      if !March_tir.Unwind.active
         && March_tir.Llvm_emit.zig_target (parse_target !target_str) <> None
      then " -lunwind" else "" in
    let signing_define =
      if !hot_reload_prefix <> None && not !compile_so && !signing_pubkey <> "" then
        match b64_decode_pubkey !signing_pubkey with
        | Some hex -> Printf.sprintf " -DMARCH_SIGNING_PUBKEY_HEX=\\\"%s\\\"" hex
        | None ->
          Printf.eprintf "march: --signing-pubkey: invalid base64 or not 32 bytes\n";
          ""
      else "" in
    (* Target-derived C compiler + arch flags (cross-compilation). *)
    let cc_driver =
      match March_tir.Llvm_emit.zig_target xtarget with
      | Some zt -> Printf.sprintf "zig cc -target %s" zt
      | None    -> native_cc ()
    in
    let arch_cflags =
      (* --target-cpu replaces the baseline ISA flag.  The spelling is
         per ARCH, not per host: clang rejects -march=<x86 cpu> on
         arm64 and vice versa, and Native means "this host". *)
      let cpu = !target_cpu in
      let x86 = if cpu <> "" then " -march=" ^ cpu else " -msse4.2" in
      (* -mno-outline: clang's AArch64 machine outliner (on by default
         for Apple arm64 even at -O2) turned common instruction runs in
         the runtime's hottest paths -- mimalloc's mi_free above all --
         into bl/ret round trips through OUTLINED_FUNCTION_n stubs.
         Turning it off saved ~9% of bench/binary_trees' CPU time on
         an M3 (specs/progress/2026-10-07-alloc-free-fast-path.md); the
         price is a few KB of text. *)
      let arm = (if cpu <> "" then " -mcpu=" ^ cpu else "") ^ " -mno-outline" in
      match xtarget with
      | March_tir.Llvm_emit.(LinuxGnu { arch = Arm64; _ }) -> arm   (* NEON by default; SSE flags are x86-only *)
      | March_tir.Llvm_emit.(LinuxGnu { arch = X86_64; _ }) -> x86
      | March_tir.Llvm_emit.Native -> if host_is_arm64 () then arm else x86
      | March_tir.Llvm_emit.(Wasm64Wasi | Wasm32Wasi | Wasm32Unknown | Js) -> ""
    in
    (* Cross Linux link (P3): link TLS (OpenSSL 3) + gzip (zlib) against a
       TARGET sysroot instead of the host's homebrew libs.  march_tls.c
       and march_compress.c cross-compile cleanly given the target
       headers, so KEEP them; but drop march_blake3.c (needs a target
       libblake3 we don't vendor) and march_reload.c (the HCR reload
       server — hot-reload-over-cross is out of scope; its symbols are the
       only thing that pulled in blake3).  Host-discovered link flags are
       replaced wholesale so no -L/opt/homebrew/lib leaks into the cross
       link.  See specs/2026-07-04-cross-compile-linux-hot-deploy-design.md
       §5 (P3). *)
    let is_cross = March_tir.Llvm_emit.target_is_linux xtarget in
    let cross_sysroot =
      if not is_cross || !compile_so then None
      else match linux_arch_str xtarget with
        | None -> None
        | Some arch ->
          (match cross_sysroot_dir arch with
           | Some d -> Some d
           | None ->
             Printf.eprintf
               "march: cross-compile target sysroot for linux/%s not found.\n\
               \  TLS (OpenSSL) + gzip (zlib) cross-linking needs target \
                libssl/libcrypto/libz + headers.\n\
               \  Populate the cache with:\n\
               \      scripts/fetch-cross-sysroot.sh %s\n\
               \  or point MARCH_CROSS_SYSROOT_%s (or MARCH_CROSS_SYSROOT) \
                at a prepared sysroot\n\
               \  (a dir with lib/{libssl.so.3,libcrypto.so.3,libz.so.1} + \
                include/openssl + include/zlib.h).\n"
               arch arch (String.uppercase_ascii arch);
             exit 1)
    in
    (* Direct positional .so paths (NOT -l:/-L): lld can't find the target
       .sos via -l:libssl.so.3, but a direct path links and records the
       correct DT_NEEDED soname.  zstd/brotli stay off for cross (zlib is
       the only mandatory codec; gzip/deflate is pure zlib). *)
    let openssl_flags2 = match cross_sysroot with
      | None -> if !compile_so then "" else openssl_flags2
      | Some sr ->
        Printf.sprintf " -I%s/include %s/lib/libssl.so.3 %s/lib/libcrypto.so.3"
          sr sr sr
    in
    let compress_flags2 = match cross_sysroot with
      | None -> if !compile_so then "" else compress_flags2
      | Some sr ->
        Printf.sprintf " -I%s/include %s/lib/libz.so.1" sr sr
    in
    (* The vendored portable implementation is used for every target;
       never probe or link a host libblake3 during a cross build. *)
    let blake3_flags2 =
      if Sys.file_exists blake3_c2 then
        " -DBLAKE3_NO_SSE2 -DBLAKE3_NO_SSE41 -DBLAKE3_NO_AVX2"
        ^ " -DBLAKE3_NO_AVX512 -DBLAKE3_USE_NEON=0"
      else "" in
    (* A hot-reload patch (--compile-so) links NONE of the runtime and
       none of the user's FFI shims: only its own generated IR plus
       march_hcr_identity.c, the three constant strings the reload
       server reads with dlsym(handle, ...) to preflight the patch's
       target identity (dlsym on a handle does not search the host
       executable, so the patch must carry them itself).

       Before this rule a patch carried a full second copy of the C
       runtime (everything but march_dispatch.c/march_reload.c), so
       code the patch ran used a second scheduler table, a second
       vault registry and every other runtime file-static: the first
       task a new-code handler spawned died with "no green thread
       running on this scheduler", and Vault.whereis from new code
       could not see state the old code created
       (specs/progress/2026-09-25-hcr-patch-so-private-runtime-copy.md).
       Every march_* reference the patch makes is left undefined
       (so_flag above) and binds to the host process at dlopen time:
       the --hot-reload baseline is linked with -export_dynamic /
       --export-dynamic (rdynamic_flag) for exactly that.  User FFI
       shims are in the same position: they are linked (and exported)
       by the baseline, and a second copy in the patch would duplicate
       their state too; a patch that needs a NEW shim fails to dlopen
       with an undefined symbol rather than silently carrying one.
       The cross-compiled patch (--target linux/amd64 or arm64) is the same rule
       with no exceptions left to make. *)
    let patch_inputs =
      if hcr_identity_flags <> "" then String.trim (opt_file2 hcr_identity_c2) else "" in
    (* -fno-strict-aliasing -fwrapv: the C runtime pervasively type-puns
       (tagged pointers, reading a march_value cell's fields as different
       types, int<->ptr casts), which is strict-aliasing UB. Without these
       flags an aggressive -O2 optimizer (notably stock Linux clang, unlike
       Apple/zig clang) miscompiles the FFI Result/Option decoders and reads
       a neighboring constant — e.g. an Err("nan") payload surfaced as
       "bad int". The test-runner C rules already pass these; the production
       --compile path must too. *)
    (* Stage A: reuse precompiled runtime objects when this build's
       flags admit it, so clang only has to compile the (small)
       generated .ll instead of the whole ~20-file C runtime.  See
       lib/cas/runtime_archive.ml for the cache key and why the
       whole-binary CAS above cannot serve this.

       Deliberately narrow eligibility — every excluded case either
       bakes a per-invocation -D into the runtime sources or changes
       how they compile, and none of them is on any CI path (verified
       by grep over test/dune + ci.yml), so the fallback staying on
       today's exact monolithic command costs nothing measurable:
         - non-Native targets: cross builds swap in a target sysroot
           and drop sources (see the is_cross filter above); wasm/js
           never reach here at all;
         - --compile-so: adds -fPIC to every runtime object;
         - MARCH_HTTP_EVLOOP=1: -DMARCH_HTTP_USE_EVLOOP is read from
           march_http.h, so it changes more than march_http_evloop.c.
       A --hot-reload server build is eligible except for
       [per_build_runtime_srcs], the files that read its
       --signing-pubkey and HCR-identity -Ds: those stay sources on
       the final command line, which still carries both -Ds.
       MARCH_NO_RUNTIME_CACHE=1 forces the fallback for A/B checks. *)
    let per_build_runtime_srcs =
      if signing_define = "" && hcr_identity_flags = "" then []
      else [ "march_sig.c"; "march_reload.c"; "march_shell.c"; "march_hcr_identity.c" ] in
    (* What every runtime object is compiled with, minus the pieces that only
       matter to a link or to user FFI: -L/-l are inert under -c (and
       -Wno-unused-command-line-argument is passed), while the -D/-I inside the
       openssl/compress/blake3 flags genuinely affect codegen and so must be in
       the key. *)
    let runtime_cflags =
      (* cap_sandbox_define MUST be here, not only on the link
         line: these objects are precompiled and cached, so a
         define applied at link time never reaches
         the runtime and --cap-sandbox silently becomes a
         no-op.  Runtime_archive.ensure keys on cflags, so
         including it also invalidates objects built without it. *)
      Printf.sprintf
        "%s%s%s%s%s -Wno-unused-command-line-argument -fno-strict-aliasing -fwrapv%s%s%s%s"
        (Printf.sprintf " -O%d" (runtime_opt ())) dbg_flag san_flag arch_cflags section_cflags
        openssl_flags2 compress_flags2 blake3_flags2 (cap_sandbox_define ^ unwind_define) in
    let runtime_objs =
      let eligible =
        (match xtarget with March_tir.Llvm_emit.Native -> true | _ -> false)
        && not !compile_so
        && evloop_flag = ""
        && Sys.getenv_opt "MARCH_NO_RUNTIME_CACHE" = None
      in
      if not eligible then None
      else begin
        let all_srcs =
          runtime
          :: (String.split_on_char ' ' runtime_extra_c
              |> List.filter (fun s -> s <> "")) in
        let per_build src = List.mem (Filename.basename src) per_build_runtime_srcs in
        let srcs = List.filter (fun src -> not (per_build src)) all_srcs in
        match March_cas.Runtime_archive.ensure ~cc:cc_driver ~cflags:runtime_cflags ~sources:srcs with
        | Ok objs ->
          (* Each per-build source back where it sat, between the
             objects, so the link order is the monolithic one. *)
          let rec weave srcs objs = match srcs, objs with
            | src :: srcs, _ when per_build src -> src :: weave srcs objs
            | _ :: srcs, o :: objs -> o :: weave srcs objs
            | [], _ | _ :: _, [] -> objs in
          Some (weave all_srcs objs)
        | Error msg ->
          (if Sys.getenv_opt "MARCH_ECHO_CC" <> None then
             Printf.eprintf
               "march: runtime object cache unavailable (%s); \
                falling back to full recompile\n%!" msg);
          None
      end
    in
    (* Static-output design Stage 2 (specs/2026-09-23-static-compile-
       output-design.md §5.1): the members that alone need a library
       (march_tls.o: OpenSSL; march_compress.o: zlib/zstd/brotli) go
       into an archive linked AFTER the program's object, so a program
       that never reaches TLS or Compress links neither member and,
       with as-needed, records neither library.  Executables only, with
       the cached objects (runtime_objs' own eligibility: native, no
       --compile-so, no event-loop build), and not a hot-reload
       server ([rdynamic_flag]): that keeps the whole runtime, because a patch
       .so resolves every runtime symbol against it (design D6).
       Every other member stays a loose object; see
       Runtime_archive.ensure_opt_archive for why. *)
    let opt_archive =
      match runtime_objs with
      | Some objs when rdynamic_flag = ""
                    && Sys.getenv_opt "MARCH_NO_RUNTIME_ARCHIVE" = None ->
        let members = List.filter (fun o ->
            List.mem (Filename.basename o) March_cas.Runtime_archive.archived_members) objs in
        (match March_cas.Runtime_archive.ensure_opt_archive ~objs:members with
         | Ok a -> Some (members, a)
         | Error msg ->
           (if Sys.getenv_opt "MARCH_ECHO_CC" <> None then
              Printf.eprintf "march: runtime archive unavailable (%s); \
                              linking every member\n%!" msg);
           None)
      | _ -> None
    in
    (* Objects go exactly where their sources used to sit, in the same
       order; under [opt_archive], minus the archived members. *)
    let runtime_inputs =
      if !compile_so then patch_inputs
      else match runtime_objs with
        | Some objs ->
          let loose = match opt_archive with
            | Some (members, _) -> List.filter (fun o -> not (List.mem o members)) objs
            | None -> objs in
          String.trim (String.concat "" (List.map (fun o -> " " ^ Filename.quote o) loose))
          ^ user_ffi_c
        | None      -> runtime ^ extra_c_files
    in
    (* Under [opt_archive] the runtime's libraries follow the archive
       (GNU ld with --as-needed records a library only for symbols
       already undefined when it reaches it), bracketed by
       --as-needed / --no-as-needed so a user's --ffi-link libraries
       keep today's semantics.  ld64's -dead_strip_dylibs is global, so
       it is passed only when there is no --ffi-link. *)
    let static_reach =
      match opt_archive with
      | Some _ -> static_reached
      | None -> Static_link.everything   (* every member is linked loose *)
    in
    let pre_ll_libs, post_ll_libs =
      if !static_build then begin
        (* Only the -I part of the probes: their -L/-l would link the
           dylibs.  The archives come from Static_link. *)
        let includes flags =
          String.split_on_char ' ' flags
          |> List.filter (fun t -> String.length t > 2 && String.sub t 0 2 = "-I")
          |> List.map (fun t -> " " ^ t) |> String.concat "" in
        let libs =
          if opt_archive <> None then static_libs_reached
          else static_libs_for static_reach in
        (includes openssl_flags2 ^ includes compress_flags2,
         (match opt_archive with Some (_, a) -> " " ^ Filename.quote a | None -> "") ^ libs)
      end else
      match opt_archive with
      | None -> (openssl_flags2 ^ compress_flags2, "")
      | Some (_, a) ->
        let libs = openssl_flags2 ^ compress_flags2 in
        let bracketed =
          if link_is_linux then " -Wl,--as-needed" ^ libs ^ " -Wl,--no-as-needed"
          else if !ffi_link_flags = [] then " -Wl,-dead_strip_dylibs" ^ libs
          else libs in
        ("", " " ^ Filename.quote a ^ bracketed)
    in
    (* QUIC goes before the archive and the libraries it needs.  Without
       [opt_archive] those came first, so OpenSSL is named again. *)
    let post_ll_libs =
      if !compile_so || not (reaches_quic ()) then post_ll_libs
      else
        (if reaches_h3 () then " " ^ Filename.quote (h3_archive ~cc:cc_driver ~cflags:runtime_cflags ~runtime_dir)
         else "")
        ^ " " ^ Filename.quote (quic_archive ~cc:cc_driver ~cflags:runtime_cflags ~runtime_dir)
        ^ (if opt_archive = None && not !static_build then openssl_flags2 else "")
        ^ post_ll_libs in
    (* [ffi_link] goes AFTER the program's own object ([ll_tmp]).
       GNU ld resolves an archive only against symbols already
       undefined when it reaches it, so an `--ffi-link lib.a` (an
       [ffi.rust] crate) placed before the object that calls into it
       contributed nothing: "undefined reference to `rusty_add'" on
       Linux, while macOS's ld64, which is order-insensitive, linked
       fine.  Measured 2026-09-28, Ubuntu 24.04 arm64. *)
    (* lld for the ordinary native Linux link, when `ld.lld` is on
       PATH: linking forgepm took 0.26-0.28 s with the default linker
       and 0.10 s with lld (warm).  Only the case that was measured:
       a native executable on Linux.  Not macOS (ld64), not a cross
       build (zig cc and the glibc-floor rules in [parse_target]),
       not --static, a sanitizer build, a --hot-reload server or a
       --compile-so patch (their export and undefined-symbol rules
       were not checked under lld).  MARCH_NO_LLD=1 turns it off. *)
    let lld_flag =
      if link_is_linux
         && (match xtarget with March_tir.Llvm_emit.Native -> true | _ -> false)
         && not !static_build && san_flag = ""
         && !hot_reload_prefix = None && not !compile_so
         && Sys.getenv_opt "MARCH_NO_LLD" = None
         && Lazy.force ld_lld_on_path
      then " -fuse-ld=lld" else "" in
    (* MARCH_UNITS: each unit is compiled to an object first, with
       the flags the one-unit command compiles the IR under, and the
       objects take the IR file's place on the link line, the shared
       unit first.  A unit that fails to compile fails the build,
       after clang's diagnostics for it. *)
    let program_inputs =
      if unit_lls = [] then Filename.quote ll_tmp
      else begin
        let pairs = List.mapi (fun k ll ->
            (k, ll, Printf.sprintf "%s.%d.u%d.tmp.o" basename (Unix.getpid ()) k))
            (ll_tmp :: unit_lls) in
        at_exit (fun () ->
            List.iter (fun (_, _, o) ->
                if Sys.file_exists o then (try Sys.remove o with Sys_error _ -> ()))
              pairs);
        let unit_cmd_raw ll o = Printf.sprintf
            "%s%s%s%s%s%s -Wno-unused-command-line-argument -fno-strict-aliasing -fwrapv -c %s -o %s"
            cc_driver opt_flag dbg_flag san_flag arch_cflags section_cflags ll o in
        let unit_cmd ll o = unit_cmd_raw (Filename.quote ll) (Filename.quote o) in
        let n_units = List.length pairs in
        (* B5: the object store.  A unit whose key is stored is pinned at
           its object path [o] and not compiled; the others (all of them
           without a store) are compiled, into a private slot of the store
           when there is one.  [texts] is what the IR files hold. *)
        let obj_store =
          if object_store_disabled () then None
          (* `--target-cpu native`: the object depends on the CPU of the
             machine that compiled it, which no key field names, and a HOME
             can be shared between machines.  No store. *)
          else if String.lowercase_ascii !target_cpu = "native" then None
          else
            match March_cas.Object_store.open_store (),
                  object_key_fields ~target ~cc_driver ~debug:(dbg_flag <> "")
                    ~unit_flags:(unit_cmd_raw "<ll>" "<o>") with
            | Some st, Some fields -> Some (st, fields)
            | _ -> None in
        let verify = object_store_verify () in
        let echo = Sys.getenv_opt "MARCH_ECHO_CC" <> None in
        let verify_failed k fmt =
          Printf.ksprintf (fun msg ->
              Printf.eprintf "march: object store verify FAILED on unit %d of %d\n  %s\n%!"
                k n_units msg;
              exit 1) fmt in
        (* Units left out of emission whose object the store still has. *)
        let skipped = ref 0 and claims_ok = ref 0 in
        (* unit, IR file, object path, the unit's text (the shared unit's and
           every emitted unit's; [None] for a unit left out and found), and
           with a store: key and whether the lookup pinned the stored
           object. *)
        let looked = List.map (fun (k, ll, o) ->
            let state = if k = 0 then None else Some (List.nth units (k - 1)) in
            (* The key of a text, and what its emission claims. *)
            let of_text (st, fields) text =
              let name = March_cas.Object_store.ir_name text in
              (match Option.bind state (fun u -> u.u_emitted) with
               | Some { March_tir.Llvm_units.e_claim = Some c; _ } ->
                 let got = March_cas.Object_store.string_of_ir_name name in
                 if c.March_tir.Llvm_units.c_text <> got then
                   verify_failed k
                     "its pre-emit record names the text %s, and emitting the unit gives %s\n  \
                      (a hole in the pre-emit key: lib/cas/unit_key.ml)"
                     c.March_tir.Llvm_units.c_text got;
                 if not c.March_tir.Llvm_units.c_meta_same then
                   verify_failed k
                     "its pre-emit record holds another unit record (atoms, C symbols, \
                      record drops or slots) than emitting the unit gives";
                 incr claims_ok
               | _ -> ());
              let key = March_cas.Object_store.key_of_name ~ir:name ~fields in
              let hit = March_cas.Object_store.find st ~key ~dest:o in
              (k, ll, o, Some text, Some (st, key, hit)) in
            let r =
              match obj_store, state with
              | None, None -> (k, ll, o, Some ir, None)
              | None, Some _ -> (k, ll, o, Some (force_unit k), None)
              | Some sf, None -> of_text sf ir
              | Some ((st, fields) as sf), Some u ->
                (match u.u_emitted, u.u_reused with
                 | None, Some (_, text_name, _) ->
                   (* Left out of emission: the record names the text. *)
                   let key = Option.map (fun ir -> March_cas.Object_store.key_of_name ~ir ~fields)
                       (March_cas.Object_store.ir_name_of_string text_name) in
                   (match key with
                    | Some key when March_cas.Object_store.find st ~key ~dest:o ->
                      incr skipped;
                      (if echo then
                         Printf.eprintf "MARCH_EMIT_SKIP: unit %d of %d\n%!" k n_units);
                      (k, ll, o, None, Some (st, key, true))
                    | _ ->
                      (* The object is gone (a trim, another C compiler):
                         emit the unit after all. *)
                      of_text sf (force_unit k))
                 | _ -> of_text sf (force_unit k)) in
            (match r with
             | (_, _, _, _, Some (_, key, true)) when echo ->
               Printf.eprintf "MARCH_OBJ_HIT: unit %d of %d %s\n%!" k n_units key
             | _ -> ());
            r) pairs in
        (* A unit that was emitted and has a pre-emit key: what the next
           build needs to leave it out, stored once its object is. *)
        let store_record k =
          match skip_store, weaken, (if k >= 1 then List.nth_opt units (k - 1) else None) with
          | Some st, None, Some { u_emitted = Some ({ March_tir.Llvm_units.e_key = Some key; _ } as e); _ } ->
            March_cas.Object_store.put_record st ~key
              (Marshal.to_string
                 (March_cas.Object_store.string_of_ir_name
                    (March_cas.Object_store.ir_name e.March_tir.Llvm_units.e_text),
                  e.March_tir.Llvm_units.e_kept) [])
          | _ -> () in
        List.iter (fun u ->
            match u.u_emitted with
            | Some ({ March_tir.Llvm_units.e_key = Some key; _ } as e) -> emit_skip_log key e
            | _ -> ()) units;
        (if obj_store <> None then begin
           (* The hit count is in the label, so `--timings` shows it; then
              how many of the hits were not emitted either. *)
           stamp (Printf.sprintf "object-store(%d/%d)"
                    (List.length (List.filter (fun (_, _, _, _, s) ->
                         match s with Some (_, _, true) -> true | _ -> false) looked))
                    n_units);
           stamp (Printf.sprintf "emit-skip(%d/%d)" !skipped n_units);
           (* An interrupted build still removes its pins and slots. *)
           if not (Proof_overlap.signals_handled ()) then
             List.iter (fun (sg, code) ->
                 try Sys.set_signal sg (Sys.Signal_handle (fun _ -> exit code))
                 with Invalid_argument _ | Sys_error _ -> ())
               [ Sys.sigint, 130; Sys.sigterm, 143 ]
         end);
        (* A hit on a text that was emitted: its record, for the next build. *)
        List.iter (fun (k, _, _, _, st) ->
            match st with Some (_, _, true) -> store_record k | _ -> ()) looked;
        (* What clang has to run on: (unit, input, output, slot). *)
        let builds = List.filter_map (fun (k, ll, o, text, st) ->
            match st, text with
            | None, _ -> Some (k, ll, o, None)
            | Some (_, _, true), _ when not verify -> None
            (* Under verify every unit was emitted, so every unit has text. *)
            | Some (_, _, _), None -> None
            | Some (store, key, _), Some text ->
              let s = March_cas.Object_store.slot ~label:(Printf.sprintf "u%d" k) store ~key in
              at_exit (fun () -> March_cas.Object_store.discard s);
              place_unit_ir ~ll ~text ~at:s.March_cas.Object_store.ll;
              Some (k, s.March_cas.Object_store.ll, s.March_cas.Object_store.obj, Some s))
            looked in
        (* B3p (experimental): the unit compiles run side by side,
           [units_jobs] at a time.  Each clang writes to its own log,
           and the logs are printed in unit order once all have
           stopped, so the diagnostics read the same whatever order
           the compiles finished in.  One failure fails the build:
           no further unit is started, the running ones finish, and
           every failed unit is named. *)
        let jobs = units_jobs (max 1 (List.length builds)) in
        let cmds = List.map (fun (k, ll, o, _) ->
            let ucmd = unit_cmd ll o in
            (if Sys.getenv_opt "MARCH_ECHO_CC" <> None then
               Printf.eprintf "MARCH_CC_CMD: %s\n%!" ucmd);
            let log = Printf.sprintf "%s.%d.u%d.tmp.log" basename (Unix.getpid ()) k in
            at_exit (fun () ->
                if Sys.file_exists log then (try Sys.remove log with Sys_error _ -> ()));
            (k, ucmd, log)) builds in
        let results = run_unit_compiles ~jobs cmds in
        List.iter (fun (_, _, log) ->
            (try
               let ic = open_in_bin log in
               let text = really_input_string ic (in_channel_length ic) in
               close_in ic;
               prerr_string text
             with Sys_error _ -> ())) cmds;
        let failed = List.filter (fun (_, rc) -> rc <> Some 0) results in
        if failed <> [] then begin
          List.iter (fun (k, rc) ->
              match rc with
              | Some rc ->
                Printf.eprintf "march: clang failed (exit %d) on unit %d of %d\n"
                  rc k n_units
              | None -> ()) failed;
          flush stderr;
          exit 1
        end;
        (* Each compiled unit: pin its object at [o] and publish it.  Under
           MARCH_OBJECT_STORE_VERIFY a unit that was a hit was compiled
           again, and the two objects must be the same bytes. *)
        let stored = ref 0 in
        List.iter (fun (k, _, o, _, st) ->
            match st, List.find_opt (fun (k', _, _, _) -> k' = k) builds with
            | Some (store, key, hit), Some (_, _, _, Some s) ->
              if hit then begin
                if not (March_cas.Object_store.same_bytes s.March_cas.Object_store.obj o) then begin
                  let kept = o ^ ".verify-rebuilt" in
                  (try Sys.rename s.March_cas.Object_store.obj kept with Sys_error _ -> ());
                  let stored_copy = o ^ ".verify-stored" in
                  ignore (March_cas.Cas.copy_file_exec ~src:o ~dest:stored_copy);
                  Printf.eprintf
                    "march: object store verify FAILED on unit %d of %d (key %s)\n\
                    \  the stored object is not what clang builds from this unit's IR\n\
                    \  stored:  %s\n  rebuilt: %s\n%!" k n_units key stored_copy kept;
                  exit 1
                end;
                March_cas.Object_store.discard s
              end else begin
                match March_cas.Object_store.commit store s ~dest:o with
                | Ok () -> incr stored; store_record k
                | Error msg ->
                  Printf.eprintf "march: unit %d of %d: %s\n%!" k n_units msg;
                  exit 1
              end
            | _ -> ()) looked;
        (match obj_store with
         | Some (st, _) ->
           (if verify && echo then begin
              Printf.eprintf "MARCH_OBJ_VERIFY: %d of %d units were stored and are byte-identical to a rebuild\n%!"
                (List.length (List.filter (fun (_, _, _, _, s) ->
                     match s with Some (_, _, true) -> true | _ -> false) looked)) n_units;
              Printf.eprintf "MARCH_EMIT_SKIP_VERIFY: %d of %d units had a pre-emit record, and each names the text and unit record that emitting the unit gives\n%!"
                !claims_ok n_units
            end);
           (* Test hook: every object is pinned.  Wait here until the test
              has trimmed the store from another process. *)
           (match Sys.getenv_opt "MARCH_OBJECT_STORE_TEST_PAUSE" with
            | Some path when path <> "" ->
              (try close_out (open_out (path ^ ".pinned")) with Sys_error _ -> ());
              let waited = ref 0 in
              while not (Sys.file_exists (path ^ ".go")) && !waited < 60_000 do
                Unix.sleepf 0.01; waited := !waited + 10
              done
            | _ -> ());
           (* Keep the store under its size limit; the pins above are this
              build's own names for its objects, so trimming here is safe. *)
           if !stored > 0 && March_cas.Object_store.max_bytes () > 0 then
             ignore (March_cas.Object_store.trim st)
         | None -> ());
        stamp "clang-units";
        String.concat " " (List.map (fun (_, _, o) -> Filename.quote o) pairs)
      end in
    let cmd = Printf.sprintf
      "%s%s%s%s%s%s%s%s -Wno-unused-command-line-argument -fno-strict-aliasing -fwrapv%s%s%s%s%s %s%s%s %s%s%s -o %s%s%s%s%s%s"
      cc_driver opt_flag dbg_flag san_flag rdynamic_flag so_flag arch_cflags section_cflags evloop_flag ffi_inc signing_define (cap_sandbox_define ^ unwind_define) hcr_identity_flags runtime_inputs pre_ll_libs blake3_flags2
      program_inputs (post_ll_libs ^ unwind_libs) ffi_link (Filename.quote out_bin)
      math_flag ucontext_flag reload_ldl strip_flag lld_flag in
    (* The link writes [out_bin], and everything after it is stored under
       the source: from here on the proofs must have passed. *)
    Proof_overlap.join ();
    stamp "proofs-joined";
    (if Sys.getenv_opt "MARCH_ECHO_CC" <> None then
       Printf.eprintf "MARCH_CC_CMD: %s\n%!" cmd);
    let rc = Sys.command cmd in
    publish_ll ();
    if rc <> 0 then begin
      Printf.eprintf "march: clang failed (exit %d)\n" rc; exit 1
    end else begin
      (* --static: the binary must prove it, before it is cached. *)
      if !static_build then begin
        Static_link.verify ~macos:(host_is_darwin ()) out_bin;
        Static_link.openssl_notice static_reach
      end;
      stamp "clang";
      March_cas.Cas.store_artifact store ch out_bin;
      (match source_cas_state with
       | Some (src_store, src_ch) ->
         March_cas.Cas.store_artifact src_store src_ch out_bin;
         March_cas.Cas.store_diagnostics src_store src_ch
           (Buffer.contents replay_log);
         Option.iter (fun f -> f ~user_files ~artifact:out_bin
                         ~diag:(Buffer.contents replay_log)) !depend_store
       | None -> ());
      Printf.eprintf "compiled %s\n" out_bin
    end
  end

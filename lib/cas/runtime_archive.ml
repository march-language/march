(** Precompiled C-runtime object cache — Stage A of the two-stage native
    compile.

    Why this exists
    ───────────────
    [bin/main.ml]'s native [--compile] path used to hand clang the generated
    [.ll] file AND every [runtime/**/*.c] file in a single command, so every
    invocation recompiled the whole ~20-file C runtime from source.  Measured
    at ~6.5s per invocation on GitHub Actions hardware, essentially all of it
    clang — and it is paid by all 232 native-compiling rules in [test/dune]
    plus every one of the differential oracle's 1090 generated programs.

    The whole-binary CAS in [cas.ml] does NOT help here: it keys on the March
    source, so two distinct programs (or any fuzzer-generated one) never share
    an entry, even though they link a byte-identical C runtime.

    What this caches
    ────────────────
    The runtime object files themselves, keyed on what actually determines
    their compilation:
      - [Cas.runtime_identity] — content digest of every runtime/**/*.{c,h}
        (reused verbatim, so editing any runtime source invalidates this the
        same way it already invalidates the whole-binary CAS);
      - [Cas.compiler_identity] — the march executable's own bytes, so a march
        upgrade invalidates the entry even when the runtime C is byte-identical;
      - the C toolchain's own [--version] output — NOT covered by
        [Cas.compiler_identity], which hashes only the march executable's
        bytes.  A runner-image clang bump with an unchanged march binary must
        invalidate these objects, and otherwise would not;
      - the exact compile flag string (opt level, -g, sanitizers, -march,
        and the -D/-I bearing openssl/zlib/blake3 discovery flags).

    A cache entry is a DIRECTORY of [.o] files, and [ensure] returns their
    paths in the same order the [.c] files were given.  Stage B then passes
    those objects positionally exactly where the sources used to sit, so the
    resulting link is object-for-object identical to the old single-command
    build, except for the members [ensure_opt_archive] (below) puts in an
    archive so a program links them only when it reaches them.

    Concurrency
    ───────────
    [dune runtest] compiles many rules in parallel, so a cold cache has
    several march processes racing to build the same entry.  Each builds into
    a private temp directory, then publishes each object with its own
    [Unix.rename], which is atomic on POSIX.  Racers write byte-equivalent
    content for a given key, so whoever lands last is equally correct, and a
    reader either sees a complete set (uses it) or does not (falls back).
    Publishing per-file rather than renaming the directory also makes the
    cache self-healing: an entry missing one [.o] — a pruning script, a
    partial cache restore — gets exactly that object rebuilt, where a
    whole-directory rename would fail [ENOTEMPTY] against the incomplete
    directory and silently fall back on every future build forever.  (The
    whole-binary store, [Cas.store_artifact], uses the same temp+rename
    pattern through [Cas.copy_file_exec], which writes a per-pid temp file
    beside the destination and [Sys.rename]s it into place.) *)

let read_file path =
  try
    let ic  = open_in_bin path in
    Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
      let len = in_channel_length ic in
      let s   = Bytes.create len in
      really_input ic s 0 len;
      Some (Bytes.to_string s))
  with Sys_error _ -> None

let mkdir_p path =
  let parts = String.split_on_char '/' path in
  let _ = List.fold_left (fun acc part ->
    if part = "" then acc
    else begin
      let p = if acc = "" then "/" ^ part else acc ^ "/" ^ part in
      (try Unix.mkdir p 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
      p
    end) "" parts in
  ()

let rm_rf path =
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote path)))

(* Identity of the C toolchain driver ("clang", "zig cc -target ...", ...).
   Memoized per driver string: `cc --version` is a subprocess, and the native
   compile path would otherwise pay it on every invocation. *)
let cc_identity_tbl : (string, string) Hashtbl.t = Hashtbl.create 4

(* [None] when `cc --version` can't be read.  Deliberately NOT degraded to
   hashing the driver string: that would silently drop the toolchain out of
   the key, so a later compiler upgrade would serve stale objects.  Losing
   the cache (falling back to the full recompile) is the safe failure. *)
let cc_identity (cc : string) : string option =
  match Hashtbl.find_opt cc_identity_tbl cc with
  | Some h -> Some h
  | None ->
    let tmp = try Some (Filename.temp_file "march_ccver" ".txt")
              with Sys_error _ -> None in
    (match tmp with
     | None -> None
     | Some tmp ->
       let rc =
         Sys.command (Printf.sprintf "%s --version > %s 2>&1" cc (Filename.quote tmp)) in
       let raw = if rc = 0 then read_file tmp else None in
       (try Sys.remove tmp with Sys_error _ -> ());
       (match raw with
        | None -> None
        | Some raw ->
          let h = Blake3.hash_string raw in
          Hashtbl.replace cc_identity_tbl cc h;
          Some h))

(* Runtime objects depend only on the runtime sources + toolchain + flags —
   nothing project-specific — so they live under $HOME rather than in a
   project's .march/, which also keeps them out of dune's build sandboxes.

   [None] when HOME is unset.  Deliberately NOT falling back to the cwd: that
   drops a .march/ directory wherever march happens to run — into a user's
   project root, or into a dune sandbox / test CWD, where a stray .march/ is
   a known hazard for the readdir in test/native's IR-validity gate. *)
let cache_root () =
  match Sys.getenv_opt "HOME" with
  | Some h when h <> "" -> Some (Filename.concat h ".march/cache/runtime-objs")
  | _ -> None

let obj_name (src : string) =
  Filename.remove_extension (Filename.basename src) ^ ".o"

(* Representative system headers the runtime's TLS/compress/hash sources compile
   against (march_tls.c → openssl, march_compress.c → zlib/zstd/brotli,
   march_blake3.c → blake3). Their include DIRECTORIES appear in [cflags] as
   `-I` flags and their feature toggles as `-D` defines, all folded into the key
   already — but the header CONTENTS are not. A `brew upgrade openssl@3` (or a CI
   base-image library bump that leaves clang's `--version` string unchanged)
   keeps the path, the define, and `cc --version` all identical, so the stale
   `.o` is served. Folding a digest of the resolved header files closes that
   hole. This only ever ADDS entropy to the key, so the failure mode is an extra
   (correct) recompile, never a wrong serve — a header that cannot be resolved
   is simply recorded as absent rather than skipped silently. *)
let representative_system_headers =
  [ "openssl/opensslv.h"; "zlib.h"; "zstd.h"; "brotli/encode.h"; "blake3.h" ]

(* The `-I<dir>` / `-I <dir>` include directories named in [cflags], plus the
   conventional default search roots, in search order. *)
let include_dirs_of (cflags : string) : string list =
  let toks =
    String.split_on_char ' ' cflags
    |> List.filter (fun s -> s <> "")
  in
  let rec collect acc = function
    | [] -> List.rev acc
    | tok :: rest ->
      if String.length tok > 2 && String.sub tok 0 2 = "-I" then
        collect (String.sub tok 2 (String.length tok - 2) :: acc) rest
      else if tok = "-I" then
        (match rest with
         | dir :: rest' -> collect (dir :: acc) rest'
         | [] -> List.rev acc)
      else collect acc rest
  in
  collect [] toks
  @ [ "/usr/include"; "/usr/local/include"; "/opt/homebrew/include" ]

(* A stable fingerprint of the resolved system headers, for the cache key. *)
let system_header_identity (cflags : string) : string =
  let dirs = include_dirs_of cflags in
  let fingerprint name =
    match
      List.find_opt
        (fun d -> Sys.file_exists (Filename.concat d name))
        dirs
    with
    | Some d ->
      (try name ^ "=" ^ Digest.to_hex (Digest.file (Filename.concat d name))
       with _ -> name ^ "=unreadable")
    | None -> name ^ "=absent"
  in
  String.concat ";" (List.map fingerprint representative_system_headers)

(** How many runtime sources to compile at once: [MARCH_BUILD_JOBS] when it is
    a positive number (the same switch [Toolchain.parallel_jobs] reads for the
    REPL's runtime .so), else the CPU count.  1 gives the old serial build. *)
let compile_jobs () =
  match Sys.getenv_opt "MARCH_BUILD_JOBS" with
  | Some s when (try int_of_string s > 0 with _ -> false) -> int_of_string s
  | _ -> max 1 (Domain.recommended_domain_count ())

(** [sources] with the slowest compiles first, so that the last worker is not
    left running a long compile alone.  File size is the estimate, except for
    [slow_first]: mimalloc's static.c is a 1 KB file of #includes that takes
    the second longest of all (2.5 s at -O2, where march_runtime.c takes 4.4 s
    and the median file 0.1 s).  The order has no other effect: each object is
    published under its own name, and a stale name here costs nothing. *)
let slow_first = [ "static.c" ]

let largest_first (sources : string list) : string list =
  let weight s =
    if List.mem (Filename.basename s) slow_first then max_int
    else try (Unix.stat s).Unix.st_size with Unix.Unix_error _ -> 0 in
  List.stable_sort (fun (a, _) (b, _) -> compare b a)
    (List.map (fun s -> (weight s, s)) sources)
  |> List.map snd

(** Run the shell [cmds] with at most [jobs] at a time.  [None] when all of
    them exited 0, else [Some cmd] for the first one seen to fail; after a
    failure no new command starts, and the ones already running are waited
    for.  Each child is reaped by its own pid ([waitpid], never [wait]), so a
    child some other part of the driver started is left alone. *)
let run_pool ~(jobs : int) (cmds : string list) : string option =
  let jobs = max 1 jobs in
  let running : (int * string) list ref = ref [] in
  let failed = ref None in
  let reap_one () =
    (* Poll our own pids; sleep a little when none has finished. *)
    let rec go () =
      let done_ =
        List.find_map (fun (pid, cmd) ->
          match Unix.waitpid [ Unix.WNOHANG ] pid with
          | 0, _ -> None
          | _, st -> Some (pid, cmd, st)
          | exception Unix.Unix_error (Unix.EINTR, _, _) -> None
          | exception Unix.Unix_error (Unix.ECHILD, _, _) ->
            Some (pid, cmd, Unix.WEXITED 127))
          !running
      in
      match done_ with
      | None -> Unix.sleepf 0.002; go ()
      | Some (pid, cmd, st) ->
        running := List.filter (fun (p, _) -> p <> pid) !running;
        if st <> Unix.WEXITED 0 && !failed = None then failed := Some cmd
    in
    go ()
  in
  List.iter (fun cmd ->
    while List.length !running >= jobs do reap_one () done;
    if !failed = None then begin
      let pid =
        Unix.create_process "/bin/sh" [| "/bin/sh"; "-c"; cmd |]
          Unix.stdin Unix.stdout Unix.stderr in
      running := (pid, cmd) :: !running
    end)
    cmds;
  while !running <> [] do reap_one () done;
  !failed

(** Compile [sources] to objects once per (runtime, toolchain, flags) triple
    and return the object paths in the same order as [sources].

    [cflags] is the full compile-flag string, leading space included, exactly
    as it would have appeared in the monolithic command.  Link-only flags
    (-L/-l) may be present; they are inert under -c (and the caller already
    passes -Wno-unused-command-line-argument), and including them in the key
    is harmless.

    Returns [Error] rather than raising if anything goes wrong, so the caller
    can fall back to the original single-command compile. *)
let ensure_exn ~(cc : string) ~(cflags : string) ~(sources : string list)
  : (string list, string) result =
  if sources = [] then Ok []
  else match cache_root (), cc_identity cc with
  | None, _ -> Error "HOME unset"
  | _, None -> Error (Printf.sprintf "could not read `%s --version`" cc)
  | Some root, Some cc_id ->
    let key =
      Blake3.hash_string
        (String.concat "\x00"
           ([ "march-runtime-objs-v2";
              Cas.runtime_identity ();
              (* The march executable's own identity.  Not strictly required
                 for runtime-source changes any more — [runtime_identity] now
                 digests the very directory the driver compiles (registered via
                 [Cas.set_runtime_dir]) — but a march upgrade can change how
                 these objects are used even with byte-identical runtime C, and
                 the whole-binary CAS folds it in (see Cas.compilation_hash), so
                 match it. *)
              Lazy.force Cas.compiler_identity;
              cc_id;
              cflags;
              (* Header CONTENTS, not just the -I paths already in [cflags] —
                 catches a system-library upgrade that leaves the path and
                 `cc --version` unchanged (see [system_header_identity]). *)
              system_header_identity cflags ]
            @ List.map Filename.basename sources))
    in
    let dir =
      Filename.concat root
        (String.sub key 0 2 ^ "/" ^ String.sub key 2 (String.length key - 2))
    in
    let objs = List.map (fun s -> Filename.concat dir (obj_name s)) sources in
    let all_present () = List.for_all Sys.file_exists objs in
    if all_present () then Ok objs
    else begin
      mkdir_p dir;
      let tmp =
        Filename.concat (Filename.dirname dir)
          (Printf.sprintf "tmp-%d-%d" (Unix.getpid ())
             (int_of_float (Unix.gettimeofday () *. 1000.)))
      in
      rm_rf tmp;
      mkdir_p tmp;
      (* Only build what's actually missing, so a partially-pruned entry
         repairs itself instead of being rebuilt-then-discarded forever. *)
      let missing =
        List.filter (fun s -> not (Sys.file_exists (Filename.concat dir (obj_name s))))
          sources
      in
      let cmds =
        List.map (fun src ->
          Printf.sprintf "%s -c%s %s -o %s"
            cc cflags (Filename.quote src)
            (Filename.quote (Filename.concat tmp (obj_name src))))
          (largest_first missing)
      in
      let failure = run_pool ~jobs:(compile_jobs ()) cmds in
      match failure with
      | Some cmd ->
        rm_rf tmp;
        Error (Printf.sprintf "object compile failed: %s" cmd)
      | None ->
        (* Publish each object with its own rename, which is atomic on POSIX.
           Per-file (rather than renaming the whole directory into place)
           makes this self-healing: an entry missing one .o gets exactly that
           .o restored, where a directory rename would fail ENOTEMPTY against
           the existing incomplete dir and fall back on every future build.
           Racing processes are writing byte-equivalent content for this key,
           so whoever lands last is equally correct. *)
        List.iter (fun src ->
          let from = Filename.concat tmp (obj_name src) in
          let into = Filename.concat dir (obj_name src) in
          if Sys.file_exists from then
            (try Unix.rename from into with Unix.Unix_error _ -> ())
        ) missing;
        rm_rf tmp;
        if all_present () then Ok objs
        else Error "objects missing after build (cache raced or was pruned)"
    end

(** Wrapper guaranteeing the [Error]-not-raise contract above.  [mkdir_p],
    [Filename.temp_file] and friends raise on EACCES/EROFS/ENOSPC/ENOTDIR
    (e.g. HOME set to an unwritable or non-existent path, as in `docker run
    --read-only`, nix builds, or systemd's ProtectHome), and the caller does
    a bare match on the result — so without this, a compile that previously
    succeeded dies with an internal-compiler-error exit 3 instead of quietly
    falling back to the full recompile. *)
let ensure ~(cc : string) ~(cflags : string) ~(sources : string list)
  : (string list, string) result =
  try ensure_exn ~cc ~cflags ~sources
  with e -> Error (Printexc.to_string e)

(** The runtime members a program links only when it reaches them, as one
    static archive (static-output design, Stage 2:
    specs/2026-09-23-static-compile-output-design.md §5.1).

    Everything above links the runtime object-for-object, so every program
    loads every library any member needs: [march_tls.o] made a pure-compute
    program depend on libssl/libcrypto, [march_compress.o] on zlib, zstd and
    brotli (one file per codec since Stage 3: march_compress.o is gzip/deflate
    over zlib, march_compress_zstd.o and march_compress_brotli.o the others).
    These members are referenced only from generated code (the
    stdlib's TLS and Compress builtins), never from other runtime C, so the
    driver passes them through this archive, after the program's object:
    the linker pulls a member only for a symbol the program left undefined,
    and with [-Wl,--as-needed] / [-Wl,-dead_strip_dylibs] a library nothing
    pulled is not recorded either.

    Only these members, deliberately: a member that strongly defines a
    symbol another member defines weakly (the trace, observe-debug and epoch
    hooks in march_scheduler.c / march_observe_snapshot.c) must stay a loose
    object, because an archive member is pulled only for an UNDEFINED symbol
    and the weak default already defines it: the override would silently
    never link.  [archived_members] is the list the driver partitions on.

    Built beside the objects it holds (same cache entry, same key), into a
    per-pid temp file renamed into place, so racing builds are as safe as
    the per-object publish above.  [Error] rather than raise: the caller
    falls back to linking the members as loose objects. *)
let archived_members =
  [ "march_tls.o"; "march_compress.o"; "march_compress_zstd.o"; "march_compress_brotli.o";
    (* the HTTPS server's OpenSSL side; the always-linked HTTP runtime reaches
       it only through runtime/march_tls_ops.h's table *)
    "march_tls_session.o"; "march_tls_server.o"; "march_https_tls.o" ]

let ensure_opt_archive ~(objs : string list) : (string, string) result =
  match objs with
  | [] -> Error "no members"
  | first :: _ ->
    let dir = Filename.dirname first in
    let ar_path = Filename.concat dir "libmarch_rt_opt.a" in
    if Sys.file_exists ar_path then Ok ar_path
    else
      try
        let tmp = Filename.concat dir
            (Printf.sprintf "libmarch_rt_opt.%d.tmp.a" (Unix.getpid ())) in
        (try Sys.remove tmp with Sys_error _ -> ());
        let ar = match Sys.getenv_opt "MARCH_AR" with Some a when a <> "" -> a | _ -> "ar" in
        let cmd = Printf.sprintf "%s rcs %s %s > /dev/null 2>&1" ar (Filename.quote tmp)
            (String.concat " " (List.map Filename.quote objs)) in
        if Sys.command cmd <> 0 then begin
          (try Sys.remove tmp with Sys_error _ -> ());
          Error (Printf.sprintf "`%s` failed" cmd)
        end else begin
          Unix.rename tmp ar_path;
          Ok ar_path
        end
      with e -> Error (Printexc.to_string e)

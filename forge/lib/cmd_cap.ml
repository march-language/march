(** forge cap query [--dir DIR]

    Walk all .march files in the project (or a given directory) and print
    a capability / typestate summary: every [needs], [always_linear type],
    [transitions], and [proof cap] declaration found in the source.

    This is a static analysis pass — it parses files but does not typecheck. *)

module Scan = March_caps.Cap_scan

(* ------------------------------------------------------------------ *)
(* Output of [query]                                                    *)
(* ------------------------------------------------------------------ *)

let render_summary ~root ~file (es : Scan.entry list) : string option =
  let section title lines = if lines = [] then "" else "  " ^ title ^ ":\n" ^ String.concat "" lines in
  let named pick = List.filter_map (fun e -> Option.map (Printf.sprintf "    %s\n") (pick e)) es in
  let body =
    section "needs" (named (function Scan.Needs c -> Some c | _ -> None))
    ^ section "always_linear" (named (function Scan.Always_linear n -> Some n | _ -> None))
    ^ section "transitions"
        (List.filter_map (function
             | Scan.Transitions n -> Some (Printf.sprintf "    %s:\n" n)
             | Scan.Step { resource; from; to_; via } ->
               Some (Printf.sprintf "      %s: %s -> %s  via %s\n" resource from to_ via)
             | _ -> None) es)
    ^ section "proof_caps" (named (function Scan.Proof_cap n -> Some n | _ -> None)) in
  if body = "" then None
  else
    let n = String.length root in
    let shown =
      if n < String.length file && String.sub file 0 n = root then "." ^ String.sub file n (String.length file - n)
      else file in
    Some (shown ^ "\n" ^ body)

(* ------------------------------------------------------------------ *)
(* Coverage                                                             *)
(* ------------------------------------------------------------------ *)

(** Each capability the project's modules declare, with the tests that reach a
    file declaring it: the reasoning of `forge cap coverage`, over [files].  A
    function reaches the file it is in, and so do the functions that call it.
    The `needs` of a test file are the test's own, so they are not capabilities
    of the project that a test should reach. *)
let capability_tests (files : (string * Scan.entry list) list) : (string * string list) list =
  let calls_of = Hashtbl.create 64 and caps_of = Hashtbl.create 64 in
  let all_caps =
    List.concat_map (fun (path, es) ->
        let caps =
          if Cmd_build.is_test_file (Filename.basename path) then []
          else List.filter_map (function Scan.Needs c -> Some c | _ -> None) es in
        List.iter (function
            | Scan.Fn { name; calls } ->
              Hashtbl.replace calls_of name calls;
              Hashtbl.replace caps_of name caps
            | _ -> ()) es;
        caps) files
    |> List.sort_uniq String.compare in
  let reached entry_calls =
    let seen = Hashtbl.create 32 in
    let rec visit n =
      if not (Hashtbl.mem seen n) then begin
        Hashtbl.replace seen n ();
        List.iter visit (Option.value ~default:[] (Hashtbl.find_opt calls_of n))
      end in
    List.iter visit entry_calls;
    Hashtbl.fold (fun n () acc -> Option.value ~default:[] (Hashtbl.find_opt caps_of n) @ acc) seen [] in
  let tests =
    List.concat_map (fun (_, es) ->
        List.filter_map (function Scan.Test { name; calls } -> Some (name, reached calls) | _ -> None) es) files in
  List.map (fun cap ->
      (cap, List.sort_uniq String.compare
              (List.filter_map (fun (test, caps) -> if List.mem cap caps then Some test else None) tests)))
    all_caps

(* The March program does it when there is one (forge/march/cmd_cap.march); it
   ends with 3, having printed nothing, when the toolchain has no
   `march cap-scan`. *)
let through_program command ~dir here =
  match March_program.run (command :: (match dir with Some d -> [ "--dir"; d ] | None -> [])) with
  | Some 0 -> Ok ()
  | None | Some 3 -> here ()
  | Some status -> exit status

let coverage ~dir () =
  through_program "cap-coverage" ~dir @@ fun () ->
  let root = match dir with
    | Some d -> d
    | None ->
      (match Project.load () with
       | Ok proj -> proj.Project.root
       | Error _ -> Sys.getcwd ())
  in
  (* Not [Cmd_build.find_march_files]: it leaves the tests out. *)
  let files = March_refactor.Refactor.discover_march_files root in
  if files = [] then
    Error (Printf.sprintf "no .march files found under %s" root)
  else begin
    let parsed = List.filter_map (fun path ->
        match Scan.scan path with
        | Ok es -> Some (path, es)
        | Error msg ->
          Printf.eprintf "forge cap: %s: %s\n%!" path msg; None
      ) files in
    match capability_tests parsed with
    | [] -> Printf.printf "no `needs` declarations found under %s\n%!" root; Ok ()
    | caps ->
      let covered, uncovered = List.partition (fun (_, tests) -> tests <> []) caps in
      if covered <> [] then begin
        Printf.printf "Covered:\n";
        List.iter (fun (cap, tests) ->
            let n = List.length tests in
            Printf.printf "  %-30s  %d test%s\n%!" cap n (if n = 1 then "" else "s"))
          covered
      end;
      if uncovered <> [] then begin
        if covered <> [] then Printf.printf "\n";
        Printf.printf "Uncovered:\n";
        List.iter (fun (cap, _) -> Printf.printf "  %s\n%!" cap) uncovered
      end;
      let total = List.length caps and n = List.length covered in
      Printf.printf "\n%d/%d capabilities covered (%d%%)\n%!" n total (n * 100 / total);
      Ok ()
  end

let query ~dir () =
  through_program "cap-query" ~dir @@ fun () ->
  let root = match dir with
    | Some d -> d
    | None ->
      (match Project.load () with
       | Ok proj -> proj.Project.root
       | Error _ -> Sys.getcwd ())
  in
  let is_dir = try Sys.is_directory root with Sys_error _ -> false in
  let files = if is_dir then Cmd_build.find_march_files root else [] in
  if files = [] then
    Error (Printf.sprintf "no .march files found under %s" root)
  else begin
    let any = ref false in
    List.iter (fun path ->
        match Scan.scan path with
        | Error msg ->
          Printf.eprintf "forge cap: %s: %s\n%!" path msg
        | Ok es ->
          (match render_summary ~root ~file:path es with
           | None -> ()
           | Some output -> any := true; print_string output)
      ) files;
    if not !any then
      Printf.printf "no capability declarations found under %s\n%!" root;
    Ok ()
  end

(* ------------------------------------------------------------------ *)
(* forge cap inspect <binary> — read capabilities from a compiled       *)
(* executable (specs/2026-08-03-forge-cap-audit-design.md §5).        *)
(* ------------------------------------------------------------------ *)

let foreign_caps = ["IO.Foreign"; "IO.Foreign.Blocking"]

let is_foreign c = List.mem c foreign_caps

(* Witness column: which runtime symbols back a cap (from the symbol
   channel), so the report is actionable rather than a bare list. *)
let witnesses_for (t : Cap_binary.t) cap =
  List.filter
    (fun s ->
       match March_caps.Cap_symbols.cap_of_symbol s with
       | Some c -> c = cap
       | None -> false)
    t.Cap_binary.rt_symbols

let build_str = function
  | Cap_binary.Dead_stripped -> "dead-stripped"
  | Cap_binary.Unstripped -> "UNSTRIPPED"
  | Cap_binary.Symbols_removed -> "symbols-removed"

(* coverage: "full" only when every channel we rely on is intact and no
   foreign code is present.  Anything else names its limitation — the gate
   fails closed on all of them (design §5.2, §8). *)
let coverage_of (t : Cap_binary.t) =
  match t.Cap_binary.build with
  | Cap_binary.Unstripped -> `Limited "unstripped build"
  | Cap_binary.Symbols_removed -> `Limited "symbols removed"
  | Cap_binary.Dead_stripped ->
    if List.exists is_foreign t.Cap_binary.caps then `Partial "foreign code"
    else if t.Cap_binary.markers = [] then
      (* Symbols alone never certify.  Raw symbol presence cannot separate
         "stripped, genuinely uses this" from "linked whole by a compiler
         that predates markers" — measured on a real artifact carrying 79 of
         82 cap symbols while reporting coverage:full.  Only markers, emitted
         from the symbols codegen resolved and pinned through dead-strip,
         support a full-coverage claim. *)
      `Limited "no capability markers (pre-marker compiler, or not a March binary)"
    else `Full

let coverage_str = function
  | `Full -> "full"
  | `Partial r -> Printf.sprintf "partial (%s)" r
  | `Limited r -> Printf.sprintf "limited (%s)" r

let render_report ~bin (t : Cap_binary.t) =
  let buf = Buffer.create 512 in
  let non_foreign = List.filter (fun c -> not (is_foreign c)) t.Cap_binary.caps in
  Buffer.add_string buf (Printf.sprintf "Capabilities — %s\n" bin);
  (match t.Cap_binary.build with
   | Cap_binary.Unstripped ->
     Buffer.add_string buf
       "  (not listed: this binary was linked without dead-strip, so every\n\
       \   runtime capability symbol is present regardless of use.  Rebuild\n\
       \   with a current compiler for a meaningful capability list.)\n"
   | Cap_binary.Symbols_removed ->
     Buffer.add_string buf
       "  (not listed: symbol names were stripped from this binary; the\n\
       \   marker and symbol channels are unavailable.)\n"
   | Cap_binary.Dead_stripped ->
     if non_foreign = [] then
       Buffer.add_string buf "  (none — no capability-bearing runtime entries present)\n"
     else
       List.iter
         (fun cap ->
            let w = witnesses_for t cap in
            let w_str = match w with
              | [] -> "" | l -> "  [" ^ String.concat ", " l ^ "]" in
            Buffer.add_string buf (Printf.sprintf "  %-22s%s\n" cap w_str))
         non_foreign);
  if List.exists is_foreign t.Cap_binary.caps then begin
    let blocking = List.mem "IO.Foreign.Blocking" t.Cap_binary.caps in
    Buffer.add_string buf
      (Printf.sprintf
         "\nForeign code (IO.Foreign%s) — extern C declarations present\n\
         \  Capability analysis stops at the FFI boundary. The caps above\n\
         \  describe March code only; what the linked C code does is outside\n\
         \  the compiler's knowledge and is not covered by this report.\n"
         (if blocking then ", includes blocking externs" else ""));
  end;
  (* Per-module attribution: which module's code actually performs the IO.
     Only meaningful when the capability list itself is meaningful, so it is
     suppressed for the build kinds whose caps are withheld above. *)
  if t.Cap_binary.build = Cap_binary.Dead_stripped
     && t.Cap_binary.attribution <> [] then begin
    Buffer.add_string buf "\nAttributed to\n";
    List.iter
      (fun cap ->
         let owners =
           List.filter_map
             (fun (c, o) -> if c = cap then Some o else None)
             t.Cap_binary.attribution
           |> List.sort_uniq String.compare
         in
         if owners <> [] then
           Buffer.add_string buf
             (Printf.sprintf "  %-22s%s\n" cap (String.concat ", " owners)))
      non_foreign;
    (* A capability with no owner row is unattributed, NOT unused — an
       indirect call through a closure has no statically known callee.
       Saying so is the difference between a gap and a clean bill. *)
    let unattributed =
      List.filter
        (fun c ->
           not (List.exists (fun (c', _) -> c' = c) t.Cap_binary.attribution))
        non_foreign
    in
    if unattributed <> [] then
      Buffer.add_string buf
        (Printf.sprintf
           "  (unattributed: %s — reached only through indirect calls, whose\n\
           \   callee is not statically known)\n"
           (String.concat ", " unattributed))
  end;
  Buffer.add_string buf
    (Printf.sprintf "\nbuild: %s    coverage: %s\n"
       (build_str t.Cap_binary.build)
       (coverage_str (coverage_of t)));
  (* Say what this does and does not cover.  This is the SOUND check — it is
     read after codegen, so it sees capabilities reached through stdlib and
     dependency code that a source-level audit misses.  Since attribution
     landed it can also name the module responsible, but only the module that
     directly calls the builtin: a dependency reaching IO through a stdlib
     wrapper is attributed to that wrapper.  `forge audit` answers the
     per-package question from source, less soundly. Neither subsumes the
     other. *)
  Buffer.add_string buf
    "\nnote: read from the built artifact, so this covers capabilities reached\n\
    \      through stdlib and dependency code as well as your own. Attribution\n\
    \      names the module that directly calls the capability — code reaching\n\
    \      it through a stdlib wrapper is attributed to the wrapper.\n";
  Buffer.contents buf

let render_json ~bin (t : Cap_binary.t) =
  let strs l = `List (List.map (fun s -> `String s) l) in
  Yojson.Safe.pretty_to_string
    (`Assoc [
        ("binary", `String bin);
        ("caps", strs t.Cap_binary.caps);
        ("markers", strs t.Cap_binary.markers);
        ("attribution",
         `List (List.map (fun (c, o) ->
             `Assoc [ ("cap", `String c); ("module", `String o) ])
             t.Cap_binary.attribution));
        ("declarations",
         `List (List.map (fun (c, o) ->
             `Assoc [ ("cap", `String c); ("module", `String o) ])
             t.Cap_binary.declarations));
        ("rt_symbols", strs t.Cap_binary.rt_symbols);
        ("build", `String (build_str t.Cap_binary.build));
        ("coverage", `String (coverage_str (coverage_of t)));
        ("manifest",
         match t.Cap_binary.manifest with
         | None -> `Null
         | Some j ->
           (try Yojson.Safe.from_string j with _ -> `String j));
      ])

(* Gate evaluation.  Fail-closed: any coverage other than `Full fails unless
   the specific limitation was explicitly allowed (--allow-foreign covers
   exactly the foreign-code case, nothing else). *)
let gate_violations ~deny ~allow_only ~allow_foreign (t : Cap_binary.t) =
  let subsumes = March_caps.Cap_lattice.cap_subsumes in
  let violations = ref [] in
  (match coverage_of t with
   | `Full -> ()
   | `Partial _ when allow_foreign -> ()
   | (`Partial _ | `Limited _) as c ->
     violations :=
       Printf.sprintf
         "coverage is %s — gate requires full coverage%s"
         (coverage_str c)
         (match c with
          | `Partial _ -> " (pass --allow-foreign to accept FFI)"
          | _ -> "")
       :: !violations);
  let effective = List.filter (fun c -> not (is_foreign c)) t.Cap_binary.caps in
  List.iter
    (fun d ->
       List.iter
         (fun c ->
            if subsumes d c then
              violations :=
                Printf.sprintf "denied capability: %s (via --deny %s)" c d
                :: !violations)
         effective)
    deny;
  (match allow_only with
   | None -> ()
   | Some allowed ->
     List.iter
       (fun c ->
          if not (List.exists (fun a -> subsumes a c) allowed) then
            violations :=
              Printf.sprintf "capability not in --allow-only set: %s" c
              :: !violations)
       effective);
  List.rev !violations

(* --strict: re-check the capability ceiling from the ARTIFACT.  The compiler
   applies the same rule at build time (--cap-strict), but this runs on a
   binary you did not build, using the two channels the binary carries: what
   each module was measured to use, and what it declared.

   Refuses rather than passes when the declaration channel is missing.  A
   binary from a pre-attribution compiler has no capdecl markers at all, and
   reporting "no violations" for it would turn absence of evidence into a
   clean bill — the failure mode this whole feature exists to avoid. *)
let ceiling_violations (t : Cap_binary.t) =
  let module_caps =
    List.fold_left
      (fun acc (cap, owner) ->
         let prev = try List.assoc owner acc with Not_found -> [] in
         (owner, cap :: prev) :: List.remove_assoc owner acc)
      [] t.Cap_binary.declarations
  in
  (* No AST is available for an artifact read back from disk — this runs on a
     binary the caller did not build, not on source — so no span can be
     attributed to a violation here.  [describe] (the only consumer of this
     list's [Undeclared] case in this module) never reads [span], only
     [cap]/[owner], so the fallback [March_ast.Ast.dummy_span] is inert. *)
  March_caps.Cap_ceiling.check ~module_caps ~module_spans:[]
    ~attribution:t.Cap_binary.attribution ~caps:t.Cap_binary.caps

let inspect_here ~bin ~json ~deny ~allow_only ~allow_foreign ~strict () =
  match Cap_binary.read bin with
  | Error e -> Error e
  | Ok t ->
    if json then print_string (render_json ~bin t)
    else print_string (render_report ~bin t);
    let strict_vs =
      if not strict then []
      else if t.Cap_binary.attribution = [] && t.Cap_binary.declarations = []
      then
        [ "--strict: this binary carries no capability attribution — it was \
           built by a compiler that predates it, or is not a March binary. \
           Refusing to report a clean ceiling for a binary whose ceiling \
           cannot be read." ]
      else List.map March_caps.Cap_ceiling.describe (ceiling_violations t)
    in
    List.iter
      (fun v -> Printf.eprintf "forge cap inspect: %s\n%!" v)
      strict_vs;
    (match gate_violations ~deny ~allow_only ~allow_foreign t @ strict_vs with
     | [] -> Ok ()
     | vs ->
       List.iter (fun v -> Printf.eprintf "forge cap inspect: %s\n%!" v)
         (gate_violations ~deny ~allow_only ~allow_foreign t);
       Error (Printf.sprintf "%d gate violation(s)" (List.length vs)))

(* ------------------------------------------------------------------ *)
(* forge cap run — execute a binary under an externally imposed        *)
(* capability sandbox (design §4.3, mechanism B).                      *)
(* ------------------------------------------------------------------ *)

(* Policy source.  For an UNTRUSTED binary the caller supplies --allow-only:
   deriving the policy from the binary's own claim only defeats
   under-claiming, since a hostile binary can over-claim freely. *)
let run_here ~bin ~args ~allow_only () =
  match Cap_binary.read bin with
  | Error e -> Error e
  | Ok t ->
  match Cap_binary.scope_decls t with
  | Error e -> Error (Printf.sprintf "%s: %s" bin e)
  | Ok scopes ->
    let caps = match allow_only with Some l -> l | None -> t.Cap_binary.caps in
    let advisory =
      List.filter
        (fun c ->
           match Cap_sandbox.enforceability c with
           | Cap_sandbox.Advisory _ -> true
           | Cap_sandbox.Enforced -> false)
        caps
    in
    (* Report what is NOT being enforced before running, so a green run is
       never mistaken for full containment (design §8). *)
    if allow_only = None then
      Printf.eprintf
        "forge cap run: policy taken from the binary's own claim; pass \
         --allow-only for untrusted code\n%!";
    (* An empty policy is the TIGHTEST possible sandbox, which fails safe but
       fails confusingly: the program breaks and nothing says why.  Name the
       reason, and distinguish "genuinely needs nothing" from "we could not
       read what it needs". *)
    if caps = [] then begin
      let why =
        match allow_only with
        | Some _ -> "--allow-only was given an empty capability list"
        | None -> (
            match t.Cap_binary.build with
            | Cap_binary.Symbols_removed ->
                "the binary's symbols were stripped, so its capabilities \
                 could not be read"
            | Cap_binary.Unstripped ->
                "the binary was linked without dead-strip, so its capability \
                 list was withheld as unreliable"
            | Cap_binary.Dead_stripped ->
                "the binary genuinely declares no capabilities")
      in
      Printf.eprintf
        "forge cap run: running with NO capabilities granted — %s.\n\
         forge cap run: if the program misbehaves, this is why; pass \
         --allow-only to grant explicitly.\n%!"
        why
    end;
    List.iter
      (fun c ->
         match Cap_sandbox.enforceability c with
         | Cap_sandbox.Advisory why ->
           Printf.eprintf "forge cap run: %s is ADVISORY — %s\n%!" c why
         | Cap_sandbox.Enforced -> ())
      advisory;
    (* Declared path scopes from the binary's manifest.  Applied even under
       --allow-only: a scope only NARROWS a granted class, so a binary's own
       claim can make its sandbox tighter, never looser.  A declared scope is
       enough for enforcement — the sandbox blocks everything outside it, so
       it needs no proof from emitted code. *)
    List.iter
      (fun n -> Printf.eprintf "forge cap run: %s\n%!" n)
      (Cap_sandbox.scope_notes ~caps ~scopes ());
    (match Cap_sandbox.run ~scopes ~caps ~binary:bin ~args () with
     | Error e -> Error e
     | Ok 0 -> Ok ()
     | Ok rc -> Error (Printf.sprintf "process exited %d" rc))

(* ------------------------------------------------------------------ *)
(* What the March program asks (forge/march/cap_binary.march)          *)
(* ------------------------------------------------------------------ *)

(** What `march cap-binary FILE` prints: the line `march-cap-binary 1`, then a
    line for each fact, its fields between tabs and escaped as `march facts`
    escapes them. Reading a binary, the tables of symbols and the ceiling stay
    here; what the facts mean for a report, a gate and a sandbox is decided
    there. The last line is [end]: an answer that was cut short must not pass for
    a program that can do less. A file that cannot be read is the one line [error]. *)
let binary_text bin : string =
  let b = Buffer.create 4096 in
  let line fields = Buffer.add_string b (March_typecheck.Typecheck_facts.line fields ^ "\n") in
  Buffer.add_string b "march-cap-binary 1\n";
  (match Cap_binary.read bin with
   | Error e -> line [ "error"; e ]
   | Ok t ->
     line [ "build"; build_str t.Cap_binary.build ];
     line [ "coverage"; (match coverage_of t with `Full -> "full" | `Partial _ -> "partial" | `Limited _ -> "limited");
            coverage_str (coverage_of t) ];
     List.iter (fun c -> line ("cap" :: c :: witnesses_for t c)) t.Cap_binary.caps;
     List.iter (fun (c, o) -> line [ "uses"; c; o ]) t.Cap_binary.attribution;
     List.iter (fun (c, o) -> line [ "declares"; c; o ]) t.Cap_binary.declarations;
     List.iter (fun v -> line [ "ceiling"; March_caps.Cap_ceiling.describe v ]) (ceiling_violations t);
     (match Cap_binary.scope_decls t with
      | Error e -> line [ "scope-error"; e ]
      | Ok scopes ->
        List.iter (fun klass ->
            Option.iter (fun dirs -> line ("scoped" :: klass :: dirs)) (Cap_sandbox.class_scopes ~scopes klass))
          [ "IO.FileRead"; "IO.FileWrite" ]);
     line [ "json"; render_json ~bin t ];
     List.iter (fun (k, parents) -> List.iter (fun p -> line [ "parent"; k; p ]) parents)
       (List.map (fun (k, _) -> (k, List.filter (( <> ) k) (March_caps.Cap_lattice.cap_ancestors k))) March_caps.Cap_lattice.hierarchy);
     line [ "end" ]);
  Buffer.contents b

(* The March program does these when there is one and the compiler it asks has
   `cap-binary` (it exits with 3 otherwise, having done nothing). It prints
   its own errors. *)
let in_march args here =
  match March_program.run args with
  | None | Some 3 -> here ()
  | Some 0 -> Ok ()
  | Some status -> exit status

let allowed = function
  | None -> []
  | Some caps -> "--allow-only" :: List.concat_map (fun c -> [ "--allow"; c ]) caps

let inspect ~bin ~json ~deny ~allow_only ~allow_foreign ~strict () =
  let flag on name = if on then [ name ] else [] in
  in_march
    ([ "cap-inspect" ] @ flag json "--json" @ List.concat_map (fun c -> [ "--deny"; c ]) deny @ allowed allow_only
     @ flag allow_foreign "--allow-foreign" @ flag strict "--strict" @ [ "--"; bin ])
    (inspect_here ~bin ~json ~deny ~allow_only ~allow_foreign ~strict)

let cap_run ~bin ~args ~allow_only () =
  in_march ([ "cap-run" ] @ allowed allow_only @ ("--" :: bin :: args)) (run_here ~bin ~args ~allow_only)

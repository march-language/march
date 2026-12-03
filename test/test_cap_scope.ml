(* Path scope algebra (lib/caps/cap_scope.ml).

   Pure functions, so these are the cheap tests that must catch the subtle
   cases before anything downstream trusts them: a `..` escape, a raw-prefix
   near-miss, and the subsumption direction (which has been gotten backwards
   twice already in the sandbox work). *)

module S = March_caps.Cap_scope

let test_normalize () =
  Alcotest.(check string) "collapses //" "/etc/ssl" (S.normalize "/etc//ssl");
  Alcotest.(check string) "strips trailing /" "/etc/ssl"
    (S.normalize "/etc/ssl/");
  Alcotest.(check string) "resolves ." "/etc/ssl" (S.normalize "/etc/./ssl");
  Alcotest.(check string) "resolves .." "/shadow"
    (S.normalize "/etc/ssl/../../shadow");
  Alcotest.(check string) "root stays root" "/" (S.normalize "/");
  (* ".." at the root drops rather than escaping above it, matching how the
     kernel resolves "/..". *)
  Alcotest.(check string) ".. at root does not escape" "/etc"
    (S.normalize "/../etc")

let test_within_basic () =
  Alcotest.(check bool) "scope contains itself" true
    (S.within ~scope:"/etc/ssl" "/etc/ssl");
  Alcotest.(check bool) "scope contains a descendant" true
    (S.within ~scope:"/etc" "/etc/ssl/cert.pem");
  Alcotest.(check bool) "scope does not contain an ancestor" false
    (S.within ~scope:"/etc/ssl" "/etc");
  Alcotest.(check bool) "unrelated path" false
    (S.within ~scope:"/etc" "/var/log/x")

let test_within_is_segmentwise () =
  (* The near-miss that a raw string-prefix test would wrongly accept, and the
     reason this compares whole segments. *)
  Alcotest.(check bool) "/etcpasswd is NOT within /etc" false
    (S.within ~scope:"/etc" "/etcpasswd");
  Alcotest.(check bool) "/etc-backup is NOT within /etc" false
    (S.within ~scope:"/etc" "/etc-backup")

let test_within_normalizes_first () =
  (* Without normalization this escapes the scope, which is the whole point of
     normalizing before comparing. *)
  Alcotest.(check bool) "..-escape is not within the scope" false
    (S.within ~scope:"/etc/ssl" "/etc/ssl/../shadow");
  Alcotest.(check bool) "..-that-stays-inside is within" true
    (S.within ~scope:"/etc" "/etc/ssl/../hosts");
  Alcotest.(check bool) "redundant separators still match" true
    (S.within ~scope:"/etc" "/etc//ssl/./cert.pem")

let test_absolute_vs_relative () =
  Alcotest.(check bool) "absolute is absolute" true (S.is_absolute "/etc");
  Alcotest.(check bool) "relative is not" false (S.is_absolute "etc");
  (* Mixing them would compare unrelated roots. *)
  Alcotest.(check bool) "relative path not within absolute scope" false
    (S.within ~scope:"/etc" "etc/ssl")

let test_scope_subsumption_both_directions () =
  (* Unscoped permits everything, including other unscoped. *)
  Alcotest.(check bool) "None subsumes a scope" true
    (S.scope_subsumes None (Some "/etc"));
  Alcotest.(check bool) "None subsumes None" true (S.scope_subsumes None None);
  (* And a scope NEVER subsumes unscoped: narrowing grants strictly less.
     Getting this backwards would let a scoped declaration silently satisfy a
     requirement for unrestricted access. *)
  Alcotest.(check bool) "a scope does NOT subsume None" false
    (S.scope_subsumes (Some "/etc") None);
  Alcotest.(check bool) "broader scope subsumes narrower" true
    (S.scope_subsumes (Some "/etc") (Some "/etc/ssl"));
  Alcotest.(check bool) "narrower does NOT subsume broader" false
    (S.scope_subsumes (Some "/etc/ssl") (Some "/etc"));
  Alcotest.(check bool) "siblings do not subsume" false
    (S.scope_subsumes (Some "/etc") (Some "/var"))

let test_is_scopable () =
  List.iter
    (fun c ->
      Alcotest.(check bool)
        (Printf.sprintf "%s is scopable" c)
        true (S.is_scopable c))
    [ "IO.FileRead"; "IO.FileWrite"; "IO.FileSystem" ];
  (* A scope on a non-filesystem capability is rejected by the caller rather
     than ignored — an ignored scope reads as enforcement that is not there. *)
  List.iter
    (fun c ->
      Alcotest.(check bool)
        (Printf.sprintf "%s is NOT scopable" c)
        false (S.is_scopable c))
    [ "IO.Network"; "IO.Console"; "IO.Process"; "IO" ]

(* The scope manifest embedded in binaries for `forge cap run`. *)
let test_effective_scopes () =
  let eff decls k = S.effective_scopes ~decls k in
  let opt = Alcotest.(option (list string)) in
  Alcotest.check opt "no related declaration => not narrowed" None
    (eff [ ("IO.Console", None) ] "IO.FileRead");
  Alcotest.check opt "scoped write narrows writes" (Some [ "/srv/out" ])
    (eff [ ("IO.FileWrite", Some "/srv/x/../out/") ] "IO.FileWrite");
  Alcotest.check opt "a write scope does not narrow reads" None
    (eff [ ("IO.FileWrite", Some "/srv") ] "IO.FileRead");
  Alcotest.check opt "IO.FileSystem scope narrows reads too" (Some [ "/srv" ])
    (eff [ ("IO.FileSystem", Some "/srv") ] "IO.FileRead");
  Alcotest.check opt "union of scopes" (Some [ "/a"; "/b" ])
    (eff [ ("IO.FileRead", Some "/b"); ("IO.FileRead", Some "/a") ] "IO.FileRead");
  Alcotest.check opt "one unscoped related grant => not narrowed" None
    (eff [ ("IO.FileRead", Some "/a"); ("IO", None) ] "IO.FileRead")

let test_manifest_json () =
  Alcotest.(check (option string)) "unscoped program => no manifest" None
    (S.manifest_json [ ("IO.FileRead", None); ("IO.Console", None) ]);
  Alcotest.(check (option string)) "scoped => manifest, unrelated caps dropped"
    (Some
       {|{"v":1,"scopes":[{"cap":"IO","scope":null},{"cap":"IO.FileWrite","scope":"/srv/a\"b"}]}|})
    (S.manifest_json
       [ ("IO.Console", None); ("IO.FileWrite", Some "/srv/a\"b/"); ("IO", None) ])

let tests =
  [
    Alcotest.test_case "normalize" `Quick test_normalize;
    Alcotest.test_case "within: basic containment" `Quick test_within_basic;
    Alcotest.test_case "within: segment-wise, not raw prefix" `Quick
      test_within_is_segmentwise;
    Alcotest.test_case "within: normalizes before comparing" `Quick
      test_within_normalizes_first;
    Alcotest.test_case "absolute vs relative" `Quick test_absolute_vs_relative;
    Alcotest.test_case "scope subsumption in both directions" `Quick
      test_scope_subsumption_both_directions;
    Alcotest.test_case "only filesystem caps are scopable" `Quick
      test_is_scopable;
    Alcotest.test_case "effective scopes per OS class" `Quick
      test_effective_scopes;
    Alcotest.test_case "scope manifest json" `Quick test_manifest_json;
  ]

(* ── The static check, end to end through the real compiler ───────────
   A literal path outside every declared scope is a definite violation and an
   error.  Everything else must stay SILENT: false positives here would make
   the feature unusable, and the analysis is deliberately narrow — literals
   only, with computed paths left to runtime enforcement. *)

let compiler_exe =
  let exe_dir = Filename.dirname Sys.executable_name in
  Filename.concat exe_dir "../bin/main.exe"

let check_src src =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let f = Filename.temp_file "cap_scope" ".march" in
  let oc = open_out f in
  output_string oc src;
  close_out oc;
  let out = Filename.temp_file "cap_scope" ".out" in
  let rc =
    Sys.command
      (Printf.sprintf "%s --check %s > %s 2>&1" (Filename.quote compiler_exe)
         (Filename.quote f) (Filename.quote out))
  in
  let ic = open_in out in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  Sys.remove f;
  Sys.remove out;
  (rc, s)

let accepts name src =
  let rc, out = check_src src in
  if rc <> 0 then Alcotest.failf "%s should typecheck but did not:\n%s" name out

let rejects name src =
  let rc, out = check_src src in
  if rc = 0 then Alcotest.failf "%s should have been rejected but was accepted" name;
  let re = Str.regexp_string "outside it" in
  match Str.search_forward re out 0 with
  | _ -> ()
  | exception Not_found ->
    Alcotest.failf "%s was rejected, but not for the scope reason:\n%s" name out

let test_literal_outside_scope_is_rejected () =
  rejects "read outside the declared scope"
    {|
mod ScopeViol do
  needs IO.Console
  needs IO.FileRead("/etc/myapp")
  fn main() : () needs IO.Console, IO.FileRead do
    match Authority.must(File.read("/etc/shadow")) do
      Ok(_) -> Authority.ignore(println("o"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

let test_literal_inside_scope_is_accepted () =
  accepts "read inside the declared scope"
    {|
mod ScopeOkay do
  needs IO.Console
  needs IO.FileRead("/etc/myapp")
  fn main() : () needs IO.Console, IO.FileRead do
    match Authority.must(File.read("/etc/myapp/db.conf")) do
      Ok(_) -> Authority.ignore(println("o"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

let test_dotdot_escape_is_rejected () =
  (* Without normalization this walks straight out of the scope, which is why
     both sides normalize before comparison. *)
  rejects "..-escape from the scope"
    {|
mod ScopeEscape do
  needs IO.Console
  needs IO.FileRead("/etc/myapp")
  fn main() : () needs IO.Console, IO.FileRead do
    match Authority.must(File.read("/etc/myapp/../shadow")) do
      Ok(_) -> Authority.ignore(println("o"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

let test_computed_path_is_silent () =
  (* The analysis reports only DEFINITE violations. A computed path is left to
     runtime enforcement rather than guessed at — guessing would produce false
     positives on the most common real shape. *)
  accepts "computed path is not second-guessed"
    {|
mod ScopeDyn do
  needs IO.Console
  needs IO.FileRead("/etc/myapp")
  fn load(p : String) : String do
    match Authority.must(File.read(p)) do
      Ok(s) -> s
      Err(_) -> ""
    end
  end
  fn main() : () needs IO.Console, IO.FileRead do
    println(load("/anything/at/all"))
    ()
  end
end
|}

let test_unscoped_declaration_permits_any_path () =
  (* Backward compatibility: every existing `needs IO.FileRead` in the wild
     must keep meaning "any path". *)
  accepts "unscoped needs permits any path"
    {|
mod ScopeUnscoped do
  needs IO.Console
  needs IO.FileRead
  fn main() : () needs IO.Console, IO.FileRead do
    match Authority.must(File.read("/etc/shadow")) do
      Ok(_) -> Authority.ignore(println("o"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

let test_scope_union () =
  accepts "a path in the second of two declared scopes"
    {|
mod ScopeUnion do
  needs IO.Console
  needs IO.FileRead("/etc/app"), IO.FileRead("/usr/share/app")
  fn main() : () needs IO.Console, IO.FileRead do
    match Authority.must(File.read("/usr/share/app/x")) do
      Ok(_) -> Authority.ignore(println("o"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

let test_parent_capability_scope_applies () =
  (* IO.FileSystem subsumes IO.FileRead, so a scope declared on the parent
     scopes the child too. *)
  accepts "scope on IO.FileSystem covers a read beneath it"
    {|
mod ScopeParent do
  needs IO.Console
  needs IO.FileSystem("/srv")
  needs IO.FileRead
  fn main() : () needs IO.Console, IO.FileRead do
    match Authority.must(File.read("/srv/data/x")) do
      Ok(_) -> Authority.ignore(println("o"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

let test_second_path_argument_is_checked () =
  (* file_rename takes TWO paths; checking only the first would let the
     destination escape the scope entirely. *)
  rejects "the destination of a rename is checked"
    {|
mod ScopeTwoPath do
  needs IO.Console
  needs IO.FileWrite("/var/tmp")
  fn main() : () needs IO.Console, IO.FileWrite do
    match Authority.must(File.rename("/var/tmp/a", "/etc/passwd")) do
      Ok(_) -> Authority.ignore(println("o"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|}

(* csv_open(path, delimiter, mode) reads a FILE: its first argument is a path
   String (the mode is the atom), and it is declared IO.FileRead.  It was
   missing from [path_arg_builtins], so a scoped `needs IO.FileRead(...)`
   never checked it: this program compiled clean.  The accept case below is
   the control that the rejection is about the path, not about csv_open. *)
let csv_open_src path =
  Printf.sprintf {|
mod ScopeCsv do
  needs IO.Console
  needs IO.FileRead("/srv/data")
  fn main() : () needs IO.Console, IO.FileRead do
    match csv_open("%s", ",", :simple) do
      Ok(_) -> Authority.ignore(println("o"))
      Err(_) -> Authority.ignore(println("e"))
    end
  end
end
|} path

let test_csv_open_outside_scope_is_rejected () =
  rejects "csv_open outside the declared scope" (csv_open_src "/etc/passwd")

(* The control. Since ocap phase 2 (Task 10) `csv_open` is stdlib-only, so a
   user call is refused by the stdlib-only gate whatever its path; the
   control is that the in-scope path draws that refusal ALONE, never the
   scope error, so the rejection above is still about the path. *)
let test_csv_open_inside_scope_is_accepted () =
  let rc, out = check_src (csv_open_src "/srv/data/users.csv") in
  Alcotest.(check bool) "the raw builtin is refused as stdlib-internal" true
    (rc <> 0
     && (try ignore (Str.search_forward (Str.regexp_string "[stdlib_internal]") out 0); true
         with Not_found -> false));
  Alcotest.(check bool) "but an in-scope path draws no scope error" false
    (try ignore (Str.search_forward (Str.regexp_string "outside it") out 0); true
     with Not_found -> false)

(* A nested module is judged by its OWN scoped `needs`, not its parent's
   (specs/progress/2026-11-10-nested-path-scope-unchecked.md): under an
   unscoped parent, a literal path outside the nested module's scope is
   rejected, in a function and in an actor handler alike; inside it is
   accepted. *)
let nested_src path =
  Printf.sprintf {|mod Main do
  needs IO.Console, IO.FileRead, IO.Spawn
  mod R do
    needs IO.FileRead("/srv/data/")
    fn r() : Bool do
      match File.exists("%s") do
        Ok(b) -> b
        Err(_) -> false
      end
    end
  end
  fn main() do println(bool_to_string(R.r())) end
end
|} path

let nested_actor_src path =
  Printf.sprintf {|mod Main do
  needs IO.Console, IO.FileRead, IO.Spawn
  mod R do
    needs IO.FileRead("/srv/data/")
    actor A do
      state { n : Int }
      init { n: 0 }
      on Go() do
        let _ = File.exists("%s")
        state
      end
    end
  end
  fn main() do println("x") end
end
|} path

let test_nested_module_own_scope () =
  rejects "a nested module's literal path outside its own scope" (nested_src "/etc/hostname");
  accepts "a nested module's literal path inside its own scope" (nested_src "/srv/data/a.txt");
  rejects "a nested actor handler's literal path outside the scope" (nested_actor_src "/etc/hostname")

(* ── The scope itself must be meaningful ─────────────────────────────
   A scope that cannot constrain anything used to parse and be silently
   ignored, which reads as enforcement that is not there. Asserted on the
   message, so an unrelated error cannot make these pass. *)

let rejects_for name needle src =
  let rc, out = check_src src in
  if rc = 0 then Alcotest.failf "%s should have been rejected but was accepted" name;
  match Str.search_forward (Str.regexp_string needle) out 0 with
  | _ -> ()
  | exception Not_found ->
    Alcotest.failf "%s was rejected, but not for the expected reason (%S):\n%s"
      name needle out

let scope_decl_src decl =
  Printf.sprintf
    {|
mod ScopeDecl do
  needs IO.Console
  %s
  fn main() : () needs IO.Console do
    println("x")
    ()
  end
end
|}
    decl

let test_relative_scope_is_rejected () =
  rejects_for "relative scope" "is a relative path"
    (scope_decl_src {|needs IO.FileRead("etc/myapp")|});
  rejects_for "dot-relative scope" "is a relative path"
    (scope_decl_src {|needs IO.FileWrite("./out")|})

let test_scope_on_non_filesystem_cap_is_rejected () =
  rejects_for "scope on IO.Network" "does not take a path scope"
    (scope_decl_src {|needs IO.Network("/etc")|});
  (* The root IO subsumes the filesystem caps, but its scope would not narrow
     anything else it grants; say the filesystem capability explicitly. *)
  rejects_for "scope on IO" "does not take a path scope"
    (scope_decl_src {|needs IO("/srv")|})

let test_absolute_filesystem_scope_is_accepted () =
  (* Control for the two above: the same fixture with a well-formed scope is
     accepted, so their failures are the scope's, not the fixture's. *)
  accepts "absolute scope on a filesystem cap"
    (scope_decl_src {|needs IO.FileRead("/etc/myapp")|});
  accepts "absolute scope on IO.FileSystem"
    (scope_decl_src {|needs IO.FileSystem("/srv")|})

(* ── Name scopes (lib/caps/name_scope.ml, ocap p2b Task 12) ────────── *)

module N = March_caps.Name_scope

let parsed enc =
  match N.parse enc with
  | Ok t -> t
  | Error e -> Alcotest.failf "parse %S: %s" enc e

let test_name_scope_parse () =
  let t = parsed "logger;prefix=worker." in
  Alcotest.(check (list string)) "names" [ "logger" ] t.N.names;
  Alcotest.(check (list string)) "prefixes" [ "worker." ] t.N.prefixes;
  let t = parsed "a;name=b;name=c.1" in
  Alcotest.(check (list string)) "several names" [ "a"; "b"; "c.1" ] t.N.names;
  let t = parsed ";prefix=w." in
  Alcotest.(check (list string)) "prefix alone: no names" [] t.N.names;
  Alcotest.(check (list string)) "prefix alone" [ "w." ] t.N.prefixes;
  let t = parsed {|a"q\b|} in
  Alcotest.(check (list string)) "quote and backslash are legal" [ {|a"q\b|} ] t.N.names;
  List.iter (fun enc ->
      match N.parse enc with
      | Ok _ -> Alcotest.failf "%S should not parse" enc
      | Error _ -> ())
    [ ""; "a=b"; "a,b"; "a;name="; "a;name=b,c"; ";prefix="; "a;no_redirects";
      "a;methods=get"; "a;bogus=x" ]

let test_name_scope_admits () =
  let t = parsed "logger;prefix=worker." in
  List.iter (fun (n, want) ->
      Alcotest.(check bool) n want (N.admits t n))
    [ ("logger", true); ("worker.1", true); ("worker.", true); ("other", false);
      ("worker", false); ("workers.1", false); ("logger2", false) ]

let test_name_scope_subsumes () =
  let s x = Some (parsed x) in
  Alcotest.(check bool) "None subsumes a scope" true (N.subsumes None (s "a"));
  Alcotest.(check bool) "None subsumes None" true (N.subsumes None None);
  Alcotest.(check bool) "a scope never subsumes None" false (N.subsumes (s "a") None);
  Alcotest.(check bool) "a prefix covers a name under it" true
    (N.subsumes (s ";prefix=w.") (s "w.1"));
  Alcotest.(check bool) "a prefix covers a longer prefix" true
    (N.subsumes (s ";prefix=w.") (s ";prefix=w.x."));
  Alcotest.(check bool) "a shorter prefix is not covered" false
    (N.subsumes (s ";prefix=w.x.") (s ";prefix=w."));
  Alcotest.(check bool) "names never cover a prefix" false
    (N.subsumes (s "w.;name=w.1") (s ";prefix=w."));
  Alcotest.(check bool) "a name outside is not covered" false
    (N.subsumes (s "a") (s "a;name=b"))

let test_name_scope_surface () =
  Alcotest.(check string) "surface"
    {|IO.Registry("logger", prefix("worker."))|}
    (N.to_surface "IO.Registry" (parsed "logger;prefix=worker."));
  Alcotest.(check string) "escapes" {|IO.Mut("a\"b\\c")|}
    (N.to_surface "IO.Mut" (parsed {|a"b\c|}))

let tests =
  tests
  @ [
      Alcotest.test_case "name scope parse" `Quick test_name_scope_parse;
      Alcotest.test_case "name scope admits" `Quick test_name_scope_admits;
      Alcotest.test_case "name scope subsumes" `Quick test_name_scope_subsumes;
      Alcotest.test_case "name scope surface" `Quick test_name_scope_surface;
      Alcotest.test_case "relative scope is rejected" `Slow
        test_relative_scope_is_rejected;
      Alcotest.test_case "scope on a non-filesystem cap is rejected" `Slow
        test_scope_on_non_filesystem_cap_is_rejected;
      Alcotest.test_case "absolute filesystem scope is accepted" `Slow
        test_absolute_filesystem_scope_is_accepted;
      Alcotest.test_case "literal outside scope is rejected" `Slow
        test_literal_outside_scope_is_rejected;
      Alcotest.test_case "literal inside scope is accepted" `Slow
        test_literal_inside_scope_is_accepted;
      Alcotest.test_case "..-escape is rejected" `Slow
        test_dotdot_escape_is_rejected;
      Alcotest.test_case "computed path is silent" `Slow
        test_computed_path_is_silent;
      Alcotest.test_case "unscoped declaration permits any path" `Slow
        test_unscoped_declaration_permits_any_path;
      Alcotest.test_case "union of declared scopes" `Slow test_scope_union;
      Alcotest.test_case "parent capability scope applies" `Slow
        test_parent_capability_scope_applies;
      Alcotest.test_case "second path argument is checked" `Slow
        test_second_path_argument_is_checked;
      Alcotest.test_case "csv_open outside scope is rejected" `Slow
        test_csv_open_outside_scope_is_rejected;
      Alcotest.test_case "csv_open inside scope is accepted" `Slow
        test_csv_open_inside_scope_is_accepted;
      Alcotest.test_case "a nested module is judged by its own scope" `Slow
        test_nested_module_own_scope;
    ]

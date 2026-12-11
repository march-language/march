(** `march --topology <json>`: the compiler's half of a topology app
    (distributed-deploys plan, build steps 7 and 3). It reads a forge topology
    digest (.forge/topology.json), refuses any schema version but 1, checks
    that every name the digest binds is declared (step 7) and has the shape
    its binding needs (step 3: a body's arity and environment, a bound
    actor's `init` and handlers, a hook's signature, a role's grant and a
    pool's reach against its written `caps`), generates `main` when the
    entry module has none, and reports each pool's derived caps and
    initiated roles in `--emit-core-ast`'s JSON as a `topology` object.

    The generated `main` itself is exercised by compiling and running
    examples/topology_app (forge/test/test_topology_run.ml) and by
    test/two_node/cluster_ap_local. *)

let compiler_exe =
  let exe_dir = Filename.dirname Sys.executable_name in
  Filename.concat exe_dir "../bin/main.exe"

let write path content =
  let oc = open_out_bin path in
  output_string oc content;
  close_out oc

let read path =
  let ic = open_in_bin path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s

(** The entry module. [back] is the body of `mod Back` after its `Env` type;
    [extra] goes at the entry's top level (a hand-written `main`, say). *)
let entry_src ?(back = "") ?(extra = "") ?(needs = "") () =
  Printf.sprintf {|mod App do
  import Other
  needs IO
  needs IO.Console
  needs Session.Live
  needs ClusterNode.Live
%s
  @[endpoints]
  protocol Checkout do
    role Ledger needs IO.Console
    order: Client -> Ledger : Int
    receipt: Ledger -> Client : Int
  end

  mod Back do
    needs IO.Console
    needs Session.Live
    needs ClusterNode.Live
    type Env = { factor : Int }
%s
  end

  mod Front do
    needs IO
    needs Session.Live
    needs ClusterNode.Live
    fn start(node : Cap(ClusterNode.Live)) : Int do
      let _ = Task.async(fn () -> buy(node))
      0
    end
    fn buy(node : Cap(ClusterNode.Live)) : Int do
      match Checkout_Run.initiate_Client(node, fn (s, st) ->
          Checkout_Client.recv_Receipt(s, Checkout_Client.send_Order(s, st, 1), fn (_m, st2) ->
            Checkout_Client.close(s, st2))) do
        Ok(_) -> 1
        Err(_) -> 0
      end
    end
  end
%s
end
|} needs back extra

let hook = {|
    fn start(_node : Cap(ClusterNode.Live)) : Env do { factor: 10 } end
|}

let serve_one = {|
    fn serve_one(env : Env, s : Cap(Session.Live), st : Checkout_Ledger.Entry) : Checkout_Ledger.Yield do
      Checkout_Ledger.recv_Order(s, st, fn (n, st1) ->
        Checkout_Ledger.close(s, Checkout_Ledger.send_Receipt(s, st1, n * env.factor)))
    end
|}

let actor = {|
    actor Ledger do
      state { factor : Int }
      init(env : Env) { factor: env.factor }
      on Start(_sid : String, _s : Cap(Session.Live)) do state end
      on Deliver(_sid : String, _s : Cap(Session.Live), _from : Int, _msg : Bytes, _ep : Int) do state end
      on Cancel(_sid : String, _s : Cap(Session.Live), _role : Int, _cause : String, _ep : Int) do state end
    end
|}

(* A sibling module the entry imports; its declarations arrive wrapped in
   DMod, unlike the entry's flat ones. *)
let other_src = {|mod Other do
  fn hello(n : Int) : Int do n + 1 end
end
|}

let digest ?(version = 1) ?(body = {|"App.Back.serve_one"|}) ?(actor = "null")
    ?(back_start = {|"App.Back.start"|}) ?(caps = "null") ?(isolate = "false") ?(control = "") () =
  Printf.sprintf {|{
  "version": %d,
  "env": null,
  "sources": ["topology.toml"],
  "roles": [
    { "name": "Checkout.Ledger", "protocol": "Checkout", "role": "Ledger",
      "body": %s, "actor": %s, "capacity": 4, "place": null, "set": false }
  ],
  "pools": [
    { "name": "back", "start": %s, "serves": ["Checkout.Ledger"], "serves_all": false,
      "initiates": null, "caps": %s, "isolate": %s, "public": [],
      "main": null, "replicas": null, "hosts": [] },
    { "name": "front", "start": "App.Front.start", "serves": [], "serves_all": false,
      "initiates": null, "caps": null, "isolate": false, "public": [],
      "main": null, "replicas": null, "hosts": [] }
  ],
  "drain": { "soft_ms": 1000, "hard_ms": 2000 },
  "backend": null%s
}
|} version body actor back_start caps isolate control

(** Run `march <mode> --topology <digest> app.march` in a scratch dir;
    returns (exit code, stdout, stderr). *)
let run ?(mode = "--check") ?(flags = "") ~src ~digest_text () =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let dir = Filename.temp_dir "topology_flag_" "" in
  Fun.protect
    ~finally:(fun () -> ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir))))
    (fun () ->
       write (Filename.concat dir "app.march") src;
       write (Filename.concat dir "other.march") other_src;
       let dpath = Filename.concat dir "topology.json" in
       write dpath digest_text;
       let out = Filename.concat dir "stdout.txt" and err = Filename.concat dir "stderr.txt" in
       let cmd =
         (* [mode] last: `--emit-core-ast` takes the file as its own argument. *)
         Printf.sprintf "%s %s --topology %s %s %s > %s 2> %s"
           (Filename.quote compiler_exe) flags (Filename.quote dpath) mode
           (Filename.quote (Filename.concat dir "app.march")) (Filename.quote out) (Filename.quote err)
       in
       let rc = Sys.command cmd in
       (rc, read out, read err))

let contains hay needle =
  let ln = String.length needle and lh = String.length hay in
  let rec at i = i + ln <= lh && (String.sub hay i ln = needle || at (i + 1)) in
  at 0

let expect_ok (rc, _, err) =
  if rc <> 0 then Alcotest.failf "expected exit 0, got %d:\n%s" rc err;
  if contains err "error" then Alcotest.failf "expected no error:\n%s" err

let expect_error (rc, _, err) msg =
  Alcotest.(check int) "exit 1" 1 rc;
  if not (contains err msg) then Alcotest.failf "expected %S in:\n%s" msg err

let ok_src = entry_src ~back:(hook ^ serve_one) ()

let test_function_role_generates_main () =
  expect_ok (run ~src:ok_src ~digest_text:(digest ()) ())

let test_actor_role_generates_main () =
  expect_ok (run ~src:(entry_src ~back:(hook ^ actor) ())
               ~digest_text:(digest ~body:"null" ~actor:{|"App.Back.Ledger"|} ()) ())

let test_derived_caps_and_initiates () =
  let (rc, out, err) = run ~mode:"--emit-core-ast" ~src:ok_src ~digest_text:(digest ()) () in
  if rc <> 0 then Alcotest.failf "expected exit 0, got %d:\n%s" rc err;
  let j = Yojson.Safe.from_string out in
  let open Yojson.Safe.Util in
  let pools = j |> member "topology" |> member "pools" in
  let strs p k = pools |> member p |> member k |> to_list |> List.map to_string in
  (* Since ocap phase 7b the hook no longer takes `Cap(IO.Console)`, which
     was the only console in this pool; nothing in it performs IO. *)
  Alcotest.(check (list string)) "back reaches nothing" [] (strs "back" "caps");
  Alcotest.(check (list string)) "back initiates nothing" [] (strs "back" "initiates");
  Alcotest.(check (list string)) "front initiates Checkout.Client, through a helper"
    [ "Checkout.Client" ] (strs "front" "initiates");
  Alcotest.(check bool) "main was generated" true
    (j |> member "topology" |> member "generated_main" |> to_bool)

let test_emit_without_topology_has_no_object () =
  if not (Sys.file_exists compiler_exe) then Alcotest.failf "compiler not found";
  let dir = Filename.temp_dir "topology_flag_" "" in
  let f = Filename.concat dir "p.march" in
  write f "mod P do\n  fn main() do () end\nend\n";
  let out = Filename.concat dir "out.json" in
  ignore (Sys.command (Printf.sprintf "%s --emit-core-ast %s > %s 2>/dev/null"
                         (Filename.quote compiler_exe) (Filename.quote f) (Filename.quote out)));
  let j = Yojson.Safe.from_string (read out) in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  Alcotest.(check bool) "no topology key" true (Yojson.Safe.Util.member "topology" j = `Null)

let test_hand_written_main_warns () =
  let (rc, _, err) =
    run ~src:(entry_src ~back:(hook ^ serve_one) ~extra:"  fn main() needs IO do () end" ())
      ~digest_text:(digest ()) ()
  in
  Alcotest.(check int) "exit 0" 0 rc;
  Alcotest.(check bool) "warns about the escape hatch" true (contains err "has its own `main`, so none is generated")

let test_unbound_name_is_rejected () =
  expect_error
    (run ~src:ok_src ~digest_text:(digest ~body:{|"App.Back.serve_two"|} ~back_start:{|"Other.goodbye"|} ()) ())
    "role \"Checkout.Ledger\": body 'App.Back.serve_two' is not a function in the loaded modules";
  expect_error
    (run ~src:ok_src ~digest_text:(digest ~back_start:{|"Other.goodbye"|} ()) ())
    "pool \"back\": start 'Other.goodbye' is not a function in the loaded modules"

let test_wrong_version_is_rejected () =
  expect_error (run ~src:ok_src ~digest_text:(digest ~version:2 ()) ())
    "topology schema version 2, but this build reads version 1"

let test_missing_file_is_rejected () =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let dir = Filename.temp_dir "topology_flag_" "" in
  write (Filename.concat dir "app.march") ok_src;
  let rc =
    Sys.command (Printf.sprintf "%s --check --topology %s %s > /dev/null 2>&1"
                   (Filename.quote compiler_exe)
                   (Filename.quote (Filename.concat dir "nope.json"))
                   (Filename.quote (Filename.concat dir "app.march")))
  in
  ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir)));
  Alcotest.(check int) "exit 1" 1 rc

(* Ocap phase 7b: a granted role's body takes no grant parameters, so a body
   that still takes one has the wrong arity. *)
let test_body_arity () =
  let body = {|
    fn serve_one(env : Env, s : Cap(Session.Live), extra : Int, st : Checkout_Ledger.Entry) : Checkout_Ledger.Yield do
      Checkout_Ledger.recv_Order(s, st, fn (n, st1) ->
        Checkout_Ledger.close(s, Checkout_Ledger.send_Receipt(s, st1, n * env.factor + extra)))
    end
|} in
  expect_error (run ~src:(entry_src ~back:(hook ^ body) ()) ~digest_text:(digest ()) ())
    "body 'App.Back.serve_one' takes 4 parameter(s); a body of this role takes 3: the pool's environment, the session, and the entry state"

let test_body_env_mismatch () =
  let body = {|
    fn serve_one(env : Int, s : Cap(Session.Live), st : Checkout_Ledger.Entry) : Checkout_Ledger.Yield do
      Checkout_Ledger.recv_Order(s, st, fn (n, st1) ->
        Checkout_Ledger.close(s, Checkout_Ledger.send_Receipt(s, st1, n * env)))
    end
|} in
  expect_error (run ~src:(entry_src ~back:(hook ^ body) ()) ~digest_text:(digest ()) ())
    "body 'App.Back.serve_one' takes its environment as `Int`, but pool \"back\"'s hook returns `App.Back.Env`"

let test_actor_shape () =
  let bad = {|
    actor Ledger do
      state { factor : Int }
      init(n : Int) { factor: n }
      on Start(_sid : String, _s : Cap(Session.Live)) do state end
      on Cancel(_sid : String, _s : Cap(Session.Live), _role : Int, _cause : String, _ep : Int) do state end
    end
|} in
  let r = run ~src:(entry_src ~back:(hook ^ bad) ()) ~digest_text:(digest ~body:"null" ~actor:{|"App.Back.Ledger"|} ()) () in
  expect_error r "actor 'App.Back.Ledger''s `init` takes `Int`, but pool \"back\"'s hook returns `App.Back.Env`";
  expect_error r "actor 'App.Back.Ledger' has no `on Deliver` handler"

let test_hook_signature () =
  let h = {|
    fn start(n : Int, _node : Cap(ClusterNode.Live)) : Env do { factor: n } end
|} in
  expect_error (run ~src:(entry_src ~back:(h ^ serve_one) ()) ~digest_text:(digest ()) ())
    "hook 'App.Back.start' takes 2 parameters; it takes one, the node, `Cap(ClusterNode.Live)`";
  let h1 = {|
    fn start(n : Int) : Env do { factor: n } end
|} in
  expect_error (run ~src:(entry_src ~back:(h1 ^ serve_one) ()) ~digest_text:(digest ()) ())
    "hook 'App.Back.start': parameter `n : Int` is not a capability"

let test_grant_beyond_written_caps () =
  expect_error (run ~src:ok_src ~digest_text:(digest ~caps:{|["IO.Clock"]|} ()) ())
    "role \"Checkout.Ledger\" is granted `IO.Console` (`role Ledger needs ...` in protocol Checkout), beyond pool \"back\"'s written caps [IO.Clock]"

(* Ocap phase 7b: a hook takes no `Cap(P)` any more; one that still does is
   refused by its signature (the retired parameter is its own error). *)
let test_hook_cap_beyond_written_caps () =
  let h = {|
    fn start(_c : Cap(IO.Console), _node : Cap(ClusterNode.Live)) : Env do { factor: 10 } end
|} in
  expect_error (run ~src:(entry_src ~back:(h ^ serve_one) ()) ~digest_text:(digest ~caps:{|["IO.FileRead"]|} ()) ())
    "hook 'App.Back.start' takes 2 parameters; it takes one, the node"

let test_reach_beyond_written_caps () =
  (* The hook takes only the handle but prints: its REACH is IO.Console,
     which the pool's written caps do not cover. Found after typechecking. *)
  let h = {|
    fn start(_node : Cap(ClusterNode.Live)) : Env do
      println("hi")
      { factor: 1 }
    end
|} in
  let body = {|
    fn serve_one(env : Env, s : Cap(Session.Live), st : Checkout_Ledger.Entry) : Checkout_Ledger.Yield do
      Checkout_Ledger.recv_Order(s, st, fn (n, st1) ->
        Checkout_Ledger.close(s, Checkout_Ledger.send_Receipt(s, st1, n * env.factor)))
    end
|} in
  let src =
    Str.global_replace (Str.regexp_string "    role Ledger needs IO.Console\n") ""
      (entry_src ~back:(h ^ body) ())
  in
  expect_error (run ~src ~digest_text:(digest ~caps:{|["IO.Clock"]|} ()) ())
    "pool \"back\": its hook App.Back.start reaches `IO.Console`, beyond the pool's written caps [IO.Clock]"

(* The top-level actor kinds (ocap phase 7) in a topology app: a role may be
   granted `Actor.Introspect`, the generated `main` requests it, a pool's
   written caps bound it, and a pool whose code reaches it beyond them is
   refused, as with the IO kinds. *)
let introspect_body = {|
    fn serve_one(env : Env, s : Cap(Session.Live), st : Checkout_Ledger.Entry) : Checkout_Ledger.Yield do
      let _ = Actor.introspect()
      Checkout_Ledger.recv_Order(s, st, fn (n, st1) ->
        Checkout_Ledger.close(s, Checkout_Ledger.send_Receipt(s, st1, n * env.factor)))
    end
|}

let introspect_src () =
  entry_src ~back:("    needs Actor.Introspect\n" ^ hook ^ introspect_body) ()
  |> Str.global_replace (Str.regexp_string "role Ledger needs IO.Console") "role Ledger needs IO.Console, Actor.Introspect"
  |> fun s -> Str.replace_first (Str.regexp_string "  needs ClusterNode.Live\n") "  needs ClusterNode.Live\n  needs Actor.Introspect\n" s

let test_actor_kind_role_grant_ok () =
  expect_ok (run ~src:(introspect_src ()) ~digest_text:(digest ()) ())

let test_actor_kind_grant_beyond_written_caps () =
  expect_error (run ~src:(introspect_src ()) ~digest_text:(digest ~caps:{|["IO.Console"]|} ()) ())
    "role \"Checkout.Ledger\" is granted `Actor.Introspect` (`role Ledger needs ...` in protocol Checkout), beyond pool \"back\"'s written caps [IO.Console]"

let test_actor_kind_reach_beyond_written_caps () =
  let src =
    (* No grant line: a role with one that lacks `Actor.Introspect` is
       refused by its own grant first. *)
    Str.global_replace (Str.regexp_string "    role Ledger needs IO.Console, Actor.Introspect\n") ""
      (introspect_src ())
  in
  expect_error (run ~src ~digest_text:(digest ~caps:{|["IO.Console"]|} ()) ())
    "pool \"back\": its body App.Back.serve_one reaches `Actor.Introspect`, beyond the pool's written caps [IO.Console]"

(* `role R needs ...` bounds a body bound in the topology file, as it bounds
   one passed to a runner front by hand.  The error is at the author's body
   function, not in the generated `main`. *)
let writing_body = {|
    needs IO.FileWrite
    fn serve_one(env : Env, s : Cap(Session.Live), st : Checkout_Ledger.Entry) : Checkout_Ledger.Yield do
      let _ = File.write("/nonexistent/topology_role", "x")
      Checkout_Ledger.recv_Order(s, st, fn (n, st1) ->
        Checkout_Ledger.close(s, Checkout_Ledger.send_Receipt(s, st1, n * env.factor)))
    end
|}

let test_role_grant_exceeded () =
  let (rc, _, err) as r =
    run ~src:(entry_src ~back:(hook ^ writing_body) ()) ~digest_text:(digest ()) () in
  ignore rc;
  expect_error r "[role_grant_exceeded]";
  expect_error r "fn serve_one(env : Env";
  expect_error r "IO.FileWrite";
  List.iter (fun internal ->
      if contains err internal then Alcotest.failf "the error names generated code (%s):\n%s" internal err)
    [ "<topology>"; "__topology_entry_" ]

(* What the pool's hook does is the pool's authority, not the role's: the
   environment it builds reaches the role's body as a value. *)
let test_hook_not_charged_to_role () =
  let h = {|
    needs IO.FileWrite
    fn start(_node : Cap(ClusterNode.Live)) : Env do
      let _ = File.write("/nonexistent/topology_hook", "x")
      { factor: 10 }
    end
|} in
  expect_ok (run ~src:(entry_src ~back:(h ^ serve_one) ()) ~digest_text:(digest ()) ())

(* The recorded decision, with a closure: one the hook stores in the pool's
   environment is the pool's too, even when the body calls it and its field's
   type says what it needs.  The role's line does not bound it. *)
let test_env_closure_not_charged_to_role () =
  let body = {|
    needs IO.FileWrite
    type Pool = { factor : Int, w : String -> Int needs IO.FileWrite }
    fn start(_node : Cap(ClusterNode.Live)) : (Pool needs IO.FileWrite) do
      { factor: 10, w: fn p -> do
          let _ = File.write(p, "x")
          1
        end }
    end
    fn serve_one(env : (Pool needs IO.FileWrite), s : Cap(Session.Live), st : Checkout_Ledger.Entry) : Checkout_Ledger.Yield do
      let k = env.w("/nonexistent/topology_env")
      Checkout_Ledger.recv_Order(s, st, fn (n, st1) ->
        Checkout_Ledger.close(s, Checkout_Ledger.send_Receipt(s, st1, n * k)))
    end
|} in
  let (_, out, err) as r =
    run ~flags:"--dump-role-authority" ~src:(entry_src ~back:body ()) ~digest_text:(digest ()) () in
  expect_ok r;
  if not (contains out "role authority: Checkout.Ledger") then
    Alcotest.failf "the role was not checked:\n%s\n%s" out err;
  if contains out "reaches: IO.FileWrite" then
    Alcotest.failf "the environment's closure is charged to the role:\n%s" out

let test_role_authority_lists_topology_role () =
  let (_, out, err) =
    run ~flags:"--dump-role-authority" ~src:(entry_src ~back:(hook ^ writing_body) ())
      ~digest_text:(digest ()) () in
  if not (contains out "role authority: Checkout.Ledger") then
    Alcotest.failf "no report for Checkout.Ledger:\n%s\n%s" out err;
  if not (contains out "reaches: IO.FileWrite") then Alcotest.failf "wrong reach:\n%s" out

let test_foreign_needs_isolation () =
  let src = Str.global_replace (Str.regexp_string "role Ledger needs IO.Console") "role Ledger needs IO.Foreign" ok_src in
  let d = digest () in
  expect_error (run ~flags:"--topology-isolate-foreign" ~src ~digest_text:d ())
    "role \"Checkout.Ledger\" is granted `IO.Foreign`, but pool \"back\" is not isolated";
  (* Not opted in: no such error (the body's shape is then what fails, if anything). *)
  let (_, _, err) = run ~src ~digest_text:d () in
  Alcotest.(check bool) "only with the flag" false (contains err "is not isolated")

(* The hook half: a hook asks for `IO.Foreign` with its `needs` clause (it once
   took a `Cap(IO.Foreign)` parameter; ocap phase 7b retired those). *)
let test_foreign_hook_needs_isolation () =
  let h = {|
    fn start(_node : Cap(ClusterNode.Live)) : Env needs IO.Foreign do { factor: 10 } end
|} in
  let src = entry_src ~back:(h ^ serve_one) () in
  let d = digest () in
  expect_error (run ~flags:"--topology-isolate-foreign" ~src ~digest_text:d ())
    "hook 'App.Back.start' asks for `needs IO.Foreign`, but the pool is not isolated";
  let (_, _, err) = run ~src ~digest_text:d () in
  Alcotest.(check bool) "only with the flag" false (contains err "is not isolated")

let test_unknown_pool_flag () =
  expect_error (run ~flags:"--topology-pools nope" ~src:ok_src ~digest_text:(digest ()) ())
    "--topology-pools: no pool \"nope\" in the topology"

(* A [control] section splices the control plane's wiring
   (lib/desugar/control_wiring.march) into the entry module under the file
   tag "<control>".  The driver dropped every diagnostic with that tag (as it
   does the stdlib's), so an ill-typed wiring compiled: a lambda parameter the
   checker typed as the one-field record [{ detail : String }] read and updated
   a 12-field report with that layout and the leader died with SIGSEGV, and
   two `"..." ++ e` with [e : FileError] sat on the certificate-save error
   path.  Errors there are shown now, so the wiring must typecheck: this is
   the cheap guard (the two-node control_* scenarios compile it too, slowly).
   specs/progress/2026-10-01-compiled-record-with-projection-sigsegv.md *)
let test_control_wiring_typechecks () =
  let (rc, _, err) =
    run ~src:ok_src
      ~digest_text:(digest ~control:{|,
  "control": { "candidates": "control", "port": 7947 }|} ()) () in
  if contains err "<control>" then
    Alcotest.failf "a diagnostic in the control plane's wiring:\n%s" err;
  expect_ok (rc, "", err)

(* A protocol branch labelled like a prelude constructor (`none`, `some`,
   `ok`, `err`, `nil`, `cons`) gives its message type a constructor of that
   name. The control plane's wiring, spliced into the same entry module, used
   bare `None`/`Some`/`Ok`/`Err`/`Nil`/`Cons`, which then became ambiguous:
   49 errors in the wiring, each calling itself a compiler bug, though the
   same protocol built fine without [control]. The wiring qualifies them now.
   specs/progress/2026-10-04-lab-control-wiring-none-ctor-ambiguous.md *)
let labels_protocol = {|
  @[endpoints]
  protocol Labels do
    choose by A:
      none -> A -> B : Int
      some -> A -> B : Int
      ok -> A -> B : Int
      err -> A -> B : Int
      nil -> A -> B : Int
      cons -> A -> B : Int
    end
  end
|}

let test_control_wiring_survives_prelude_labels () =
  let (rc, _, err) =
    run ~src:(entry_src ~back:(hook ^ serve_one) ~extra:labels_protocol ())
      ~digest_text:(digest ~control:{|,
  "control": { "candidates": "control", "port": 7947 }|} ()) () in
  if contains err "ambiguous" then
    Alcotest.failf "a prelude-named protocol branch made the wiring ambiguous:\n%s" err;
  expect_ok (rc, "", err)

(** Cold vs warm `$HOME` stdlib caches must give the same program.  On a cold
    HOME the typechecker used to be handed the live stdlib env, whose tvars the
    entry module's pass 2 could link (here `Topology.actor_role`'s
    `Pid(a)` to the generated hosting actor's record); a warm HOME got a
    Marshal round trip that severs that sharing.  Lowering then saw two
    different stdlib signatures: an extra mono clone of `actor_role`, shifted
    `$apply$N` lambda uids, and a different post-TIR CAS key for an unchanged
    source.  `--emit-llvm --opt 2` exposes it as differing IR. *)
let test_cold_and_warm_home_emit_same_ir () =
  if not (Sys.file_exists compiler_exe) then
    Alcotest.failf "compiler not found at %s" compiler_exe;
  let dir = Filename.temp_dir "topology_flag_" "" in
  Fun.protect
    ~finally:(fun () -> ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote dir))))
    (fun () ->
       let home = Filename.concat dir "home" in
       Unix.mkdir home 0o755;
       write (Filename.concat dir "app.march") (entry_src ~back:(hook ^ actor) ());
       write (Filename.concat dir "other.march") other_src;
       let dpath = Filename.concat dir "topology.json" in
       write dpath (digest ~body:"null" ~actor:{|"App.Back.Ledger"|} ());
       let app = Filename.concat dir "app.march" in
       let ll = Filename.concat dir "app.ll" in
       let compile () =
         let cmd = Printf.sprintf "HOME=%s %s --opt 2 --topology %s --emit-llvm %s > /dev/null 2>&1"
             (Filename.quote home) (Filename.quote compiler_exe)
             (Filename.quote dpath) (Filename.quote app) in
         Alcotest.(check int) "emit-llvm exits 0" 0 (Sys.command cmd);
         read ll in
       let cold = compile () in
       let warm = compile () in
       Alcotest.(check bool) "cold and warm HOME emit byte-identical IR" true (cold = warm))

let test_captured_environment_changes_entry_abi ~hosted () =
  let dir = Filename.temp_dir "topology_work_abi_" "" in
  Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote dir)))
    (fun () ->
      let source = if hosted then entry_src ~back:(hook ^ actor) () else ok_src in
      let digest_text = if hosted then digest ~body:"null" ~actor:{|"App.Back.Ledger"|} ()
        else digest () in
      let signature label src =
        let output = Filename.concat dir (label ^ ".so") in
        expect_ok (run ~mode:"--compile"
          ~flags:("--compile-so --hot-reload App -o " ^ Filename.quote output)
          ~src ~digest_text ());
        let lines = String.split_on_char '\n' (read (output ^ ".hcr_manifest")) in
        let entries = List.filter (String.starts_with ~prefix:"__topology_entry_") lines in
        Alcotest.(check bool) "compiled adapter metadata exists" true (entries <> []);
        List.map (fun line ->
          match String.split_on_char ' ' line with
          | name :: _impl :: abi :: fields ->
            let field prefix = List.find_map (fun f ->
                if String.starts_with ~prefix f then
                  Some (String.sub f (String.length prefix) (String.length f - String.length prefix))
                else None) fields |> Option.get in
            Alcotest.(check string) "manifest reconstructs published entry ABI" abi
              (March_cas.Hash.hcr_sig_hash ~sig_hash:(field "tsig=") ~modes:(field "modes="));
            name, abi
          | _ -> Alcotest.fail "malformed generated entry manifest") entries in
      let baseline = signature "base" source in
      let changed = source
        |> Str.global_replace (Str.regexp_string "type Env = { factor : Int }")
             "type Env = { factor : Int, label : String }"
        |> Str.global_replace (Str.regexp_string "{ factor: 10 }")
             "{ factor: 10, label: \"new\" }" in
      let updated = signature "changed" changed in
      let captured_entries = if hosted then
          List.filter (fun (name, _) -> String.ends_with ~suffix:"_spawn" name) baseline
        else baseline in
      Alcotest.(check bool) "captured environment has guarded entry" true (captured_entries <> []);
      List.iter (fun (name, abi) ->
        Alcotest.(check bool) (name ^ " rejects changed captured Env") false
          (abi = List.assoc name updated)) captured_entries)

let tests = [
  Alcotest.test_case "captured environment changes generated work-entry ABI" `Slow (test_captured_environment_changes_entry_abi ~hosted:false);
  Alcotest.test_case "hosted captured environment changes generated spawn ABI" `Slow
    (test_captured_environment_changes_entry_abi ~hosted:true);
  Alcotest.test_case "a function role: main is generated and typechecks" `Quick test_function_role_generates_main;
  Alcotest.test_case "an actor role: main is generated and typechecks" `Quick test_actor_role_generates_main;
  Alcotest.test_case "--emit-core-ast reports derived caps and initiates" `Quick test_derived_caps_and_initiates;
  Alcotest.test_case "--emit-core-ast without --topology has no topology key" `Quick test_emit_without_topology_has_no_object;
  Alcotest.test_case "a hand-written main warns and is kept" `Quick test_hand_written_main_warns;
  Alcotest.test_case "an unbound body or hook is an error naming it" `Quick test_unbound_name_is_rejected;
  Alcotest.test_case "schema version 2 is refused" `Quick test_wrong_version_is_rejected;
  Alcotest.test_case "a missing digest file is an error" `Quick test_missing_file_is_rejected;
  Alcotest.test_case "a body with the wrong arity" `Quick test_body_arity;
  Alcotest.test_case "a body whose environment is not the hook's" `Quick test_body_env_mismatch;
  Alcotest.test_case "an actor's init and handlers" `Quick test_actor_shape;
  Alcotest.test_case "a hook parameter that is not a cap" `Quick test_hook_signature;
  Alcotest.test_case "a role grant beyond the pool's written caps" `Quick test_grant_beyond_written_caps;
  Alcotest.test_case "a hook that still takes a Cap(P) is refused" `Quick test_hook_cap_beyond_written_caps;
  Alcotest.test_case "a hook that reaches beyond the written caps" `Quick test_reach_beyond_written_caps;
  Alcotest.test_case "IO.Foreign in a non-isolated pool, when opted in" `Quick test_foreign_needs_isolation;
  Alcotest.test_case "a hook asking for IO.Foreign in a non-isolated pool, when opted in" `Quick test_foreign_hook_needs_isolation;
  Alcotest.test_case "a topology role's body is held to its grant" `Quick test_role_grant_exceeded;
  Alcotest.test_case "a pool hook is not charged to the role" `Quick test_hook_not_charged_to_role;
  Alcotest.test_case "a closure in the pool's environment is not charged to the role" `Quick
    test_env_closure_not_charged_to_role;
  Alcotest.test_case "--dump-role-authority reports a topology role" `Quick test_role_authority_lists_topology_role;
  Alcotest.test_case "a role granted Actor.Introspect: main requests it" `Quick test_actor_kind_role_grant_ok;
  Alcotest.test_case "an Actor.Introspect grant beyond the pool's written caps" `Quick test_actor_kind_grant_beyond_written_caps;
  Alcotest.test_case "a role that reaches Actor.Introspect beyond the written caps" `Quick test_actor_kind_reach_beyond_written_caps;
  Alcotest.test_case "--topology-pools names a pool that exists" `Quick test_unknown_pool_flag;
  Alcotest.test_case "the control plane's generated wiring typechecks" `Quick test_control_wiring_typechecks;
  Alcotest.test_case "a branch labelled none/some/ok/err/nil/cons leaves the wiring well-typed" `Quick test_control_wiring_survives_prelude_labels;
  Alcotest.test_case "cold and warm HOME stdlib caches emit the same IR" `Quick test_cold_and_warm_home_emit_same_ir;
]

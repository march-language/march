(** [Deploy_plan.classify] on fixture pairs (distributed-deploys build step
    10b, item 3; the todo's acceptance): one case per classification
    branch, each an (old, new) pair of manifests, schemas, protocol
    declarations, topologies, derived caps and base-image identities, and
    the six-block rendering. In-process; no toolchain. *)

open March_forge

(* ── the March port (forge/march/deploy_plan.march) ────────────────────── *)

(** Every input a case of this file classifies also goes to the March program,
    as the files forge would have kept of it, and its plan has to be the same
    text. [MARCH_TEST_FORGE_MARCH_BIN] is set by the dune rule. *)
module March_side = struct
  module J = Yojson.Safe

  let asked = ref 0

  let bin () =
    match Sys.getenv_opt "MARCH_TEST_FORGE_MARCH_BIN" with
    | Some b when Sys.file_exists b -> if Filename.is_relative b then Filename.concat (Sys.getcwd ()) b else b
    | _ -> Alcotest.fail "MARCH_TEST_FORGE_MARCH_BIN does not name the forge-march program"

  let write path text = Out_channel.with_open_bin path (fun oc -> output_string oc text)

  let manifest_text (m : Cmd_deploy_hot.manifest) =
    let b = Buffer.create 4096 in
    let header k = Option.iter (fun v -> Printf.bprintf b "# %s %s\n" k v) in
    Buffer.add_string b "# march-hcr-manifest v2\n";
    header "cas_hash" (Some m.cas_hash); header "target" m.target; header "hcr_abi" m.hcr_abi;
    header "module_prefix" m.module_prefix; header "stdlib_hash" m.stdlib_hash;
    header "slots" (Option.map (String.concat ",") m.slots);
    List.iter (fun (r : Cmd_deploy_hot.role_manifest) ->
        Printf.bprintf b "ROLE %s caps=%s\n" r.role_name (String.concat "," r.role_caps)) m.roles;
    List.iter (fun (f : Cmd_deploy_hot.fn_manifest) ->
        Printf.bprintf b "%s %s %s%s%s\n" f.fn_name f.fn_impl_hash f.fn_sig_hash
          (if f.fn_callers = [] then "" else " callers:" ^ String.concat "," f.fn_callers)
          (if f.fn_has_caps then " caps=" ^ String.concat "," f.fn_caps else "")) m.functions;
    Buffer.contents b

  let write_manifest path (m : Cmd_deploy_hot.manifest) =
    write path (manifest_text m);
    (* The file says what the case said, or the comparison is of something else. *)
    match Cmd_deploy_hot.parse_manifest path with
    | Error e -> Alcotest.failf "the written manifest does not read back: %s" e
    | Ok back ->
      let plain (m : Cmd_deploy_hot.manifest) =
        { m with version = 2; roles = List.map (fun (r : Cmd_deploy_hot.role_manifest) -> { r with role_chains = [] }) m.roles } in
      if plain back <> plain m then Alcotest.failf "the written manifest reads back as another one:\n%s" (manifest_text m)

  let schemas_json (ss : (string * Schema_diff.actor_schema) list) : J.t =
    let str s = `String s in
    let opt f = function Some x -> f x | None -> `Null in
    let ctors cs = `List (List.map (fun (c : Schema_diff.ctor) ->
        `Assoc [ ("name", str c.cname); ("params", `List (List.map str c.params));
                 ("refines", `List (List.map (opt str) c.refines)); ("tag", opt (fun n -> `Int n) c.tag) ]) cs) in
    `Assoc (List.map (fun (actor, (s : Schema_diff.actor_schema)) ->
        (actor, `Assoc [ ("compat", str s.compat);
                         ("state_fields", `List (List.map (fun (f : Schema_diff.field) ->
                              `Assoc [ ("name", str f.name); ("ty", str f.ty); ("refine", opt str f.refine) ]) s.state_fields));
                         ("handlers", opt ctors s.handlers); ("migrate_msg_from", opt ctors s.migrate_msg_from);
                         ("contracts", if s.contracts then `Bool true else `Null);
                         ("migrate_not_derived", opt str s.not_derived) ])) ss)

  let digest_of (t : Topology.t) path =
    write path (Topology.digest_text t)

  (** The plan the March program prints for [i]. [spoil] changes the written
      files before it runs; its status is then the answer. *)
  let run ?(spoil = fun _ -> ()) (i : Deploy_plan.input) : int * string =
    let dir = Filename.temp_dir "deploy_plan_" "" in
    let ( / ) = Filename.concat in
    let deployed = dir / "deployed" and now = dir / "now" and protocols = dir / "protocols" in
    List.iter (fun d -> Unix.mkdir d 0o755) [ deployed; now; protocols; deployed / "protocols" ];
    List.iter (fun (b : Deploy_plan.build_in) ->
        Option.iter (write_manifest (deployed / (b.b_name ^ ".hcr_manifest"))) b.b_old;
        write_manifest (now / (b.b_name ^ ".so.hcr_manifest")) b.b_new;
        J.to_file (deployed / (b.b_name ^ ".schemas.json")) (schemas_json b.b_old_schemas);
        J.to_file (now / (b.b_name ^ ".so.schemas.json")) (schemas_json b.b_new_schemas);
        J.to_file (deployed / (b.b_name ^ ".base.json"))
          (`Assoc [ ("runtime", match b.b_old_runtime with Some r -> `String r | None -> `Null) ])) i.i_builds;
    List.iter (fun (n, o, v) ->
        let put d = Option.iter (fun v ->
            write (d / (n ^ ".json"))
              (March_desugar.Desugar_endpoints.baseline_to_string { current = v; previous = None })) in
        put (deployed / "protocols") o; put protocols v) i.i_protocols;
    if i.i_pending <> [] then J.to_file (deployed / "pending_split.json") (Deploy_plan.pending_json i.i_pending);
    Option.iter (fun d -> J.to_file (deployed / "derived.json") (Pool_caps.derived_json d)) i.i_old_derived;
    Option.iter (fun t -> digest_of t (deployed / "topology.json")) i.i_old_topology;
    digest_of i.i_new_topology (dir / "topology.json");
    J.to_file (dir / "ask.json")
      (Deploy_plan.ask_json ~deployed ~topology:(dir / "topology.json") ~protocols
         ~files:(fun n -> (now / (n ^ ".so.hcr_manifest"), now / (n ^ ".so.schemas.json"))) i);
    spoil dir;
    let out = dir / "out.txt" in
    let status =
      Sys.command (Printf.sprintf "%s deploy-plan %s > %s 2>&1" (Filename.quote (bin ()))
                     (Filename.quote (dir / "ask.json")) (Filename.quote out)) in
    let text = In_channel.with_open_bin out In_channel.input_all in
    (* A crash keeps its input. *)
    if status > 3 then Printf.printf "forge-march ended with status %d on %s\n" status (dir / "ask.json")
    else ignore (Sys.command ("rm -rf " ^ Filename.quote dir));
    (status, text)

  let agrees (i : Deploy_plan.input) (p : Deploy_plan.plan) =
    incr asked;
    let (status, text) = run i in
    Alcotest.(check int) "forge-march deploy-plan" 0 status;
    Alcotest.(check string) "the plan, from OCaml and from March" (Deploy_plan.render p) text
end

module P = struct
  include Deploy_plan

  let classify i =
    let p = Deploy_plan.classify i in
    March_side.agrees i p;
    p
end

let contains s sub =
  let n = String.length s and k = String.length sub in
  let rec go i = i + k <= n && (String.sub s i k = sub || go (i + 1)) in
  go 0

let expect what text subs =
  List.iter (fun s -> if not (contains text s) then Alcotest.failf "%s: expected %S in:\n%s" what s text) subs

let refuse what text subs =
  List.iter (fun s -> if contains text s then Alcotest.failf "%s: did not expect %S in:\n%s" what s text) subs

(* ── fixtures ──────────────────────────────────────────────────────────── *)

let fm ?(sig_ = "s") ?(caps = []) name impl =
  { Cmd_deploy_hot.fn_name = name; fn_impl_hash = impl; fn_sig_hash = sig_; fn_callers = []; fn_caps = caps;
    fn_has_caps = true; fn_type_sig = ""; fn_modes = ""; fn_logic = "" }

let abi_arm = "march-hcr-v2;triple=aarch64-unknown-linux-gnu;ptr=8"

let manifest ?(target = "linux/arm64") ?(abi = abi_arm) ?(roles = []) fns =
  { Cmd_deploy_hot.version = 2; cas_hash = "c"; target = Some target; hcr_abi = Some abi; module_prefix = Some "App"; stdlib_hash = None; slots = None;
    functions = fns; roles }

(** The base program: two pools' hooks, a role body, an actor, a protocol. *)
let base_fns =
  [ fm "Back.start" "h1"; fm "Front.start" "h2"; fm "Back.serve" "b1"; fm "Back.helper" "x1";
    fm "Counter_dispatch" "d1"; fm "Echo_Msg.fingerprint" "fp1"; fm "Echo_Server.recv_Ask" "r1";
    fm "Echo_Client.send_Ask" "c1" ]

let replace_fn name impl fns = List.map (fun (f : Cmd_deploy_hot.fn_manifest) -> if f.fn_name = name then { f with fn_impl_hash = impl } else f) fns

let schema ?(compat = "full") ?handlers ?migrate_msg_from fields =
  { Schema_diff.compat; invariant = None;
    state_fields = List.map (fun (name, ty) -> { Schema_diff.name; ty; refine = None }) fields; handlers; migrate_msg_from;
    contracts = true; unsupported = false; accepted = []; derived = None; not_derived = None;
    derived_drops = []; derived_clause = []; derived_moves = []; consented_drops = [] }

let ctor cname params = { Schema_diff.cname; params; refines = []; tag = None }

let topology_text = {|
[roles]
"Echo.Server" = { body = "App.Back.serve", capacity = 8 }

[pool.back]
start = "App.Back.start"
serves = ["Echo.Server"]
hosts = [{ host = "root@b1", labels = ["x"] }]

[pool.front]
start = "App.Front.start"
initiates = ["Echo.Client"]
hosts = ["root@f1"]

[backend]
kind = "ssh"
|}

let topo ?(text = topology_text) () =
  match Topology.of_strings [ ("topology.toml", text) ] with
  | Ok t -> t
  | Error ds -> Alcotest.failf "fixture topology: %s" (String.concat "; " (List.map Topology.render_diag ds))

let replace ~sub ~by s = Str.global_replace (Str.regexp_string sub) by s

let build ?(name = "shared") ?(pools = [ "back"; "front" ]) ?old ?(old_schemas = []) ?(new_schemas = [])
    ?(old_runtime = Some "rt1") ?(new_runtime = Some "rt1") ?slots nw =
  { P.b_name = name; b_pools = pools; b_old = old; b_new = nw; b_old_schemas = old_schemas; b_new_schemas = new_schemas;
    b_old_runtime = old_runtime; b_new_runtime = new_runtime; b_slots = slots }

(** A protocol's version from March source, the way the compiler records it
    for `--emit-protocols` ([Desugar_endpoints.expand]): parsed, annotated,
    the wire view and the fingerprint. *)
module E = March_desugar.Desugar_endpoints

let version_of_source ~proto src : E.version =
  match Topology.parse_source ~path:"p.march" src with
  | Error e -> Alcotest.failf "fixture protocol does not parse: %s" e
  | Ok m ->
    let rec decls (ds : March_ast.Ast.decl list) =
      List.concat_map (function March_ast.Ast.DMod (_, _, inner, _) as d -> d :: decls inner | d -> [ d ]) ds
    in
    let all = decls m.March_ast.Ast.mod_decls in
    let steps =
      match List.find_map (function
          | March_ast.Ast.DProtocol (n, pd, _) when n.March_ast.Ast.txt = proto -> Some pd.March_ast.Ast.proto_steps
          | _ -> None) all with
      | Some s -> s
      | None -> Alcotest.failf "no protocol %s in the fixture" proto
    in
    let errors = March_errors.Errors.create () in
    let annotated =
      match E.annotate errors ~proto ~span:March_ast.Ast.dummy_span steps with
      | Some a -> a
      | None -> Alcotest.failf "protocol %s does not annotate" proto
    in
    let types = E.ty_defs_of all in
    { E.v_proto = proto; v_fingerprint = E.fingerprint_of ~proto ~types (E.roles_of annotated) annotated;
      v_roles = E.roles_of annotated; v_steps = E.wire_of ~types annotated }

let echo_v1 = {|mod App do
  protocol Echo do
    ask: Client -> Server : Int
    answer: Server -> Client : Int
  end
end
|}

let proto_named name src = version_of_source ~proto:name src

let echo = proto_named "Echo" echo_v1

let derived_v1 = [ ("back", ([ "IO.Console" ], [])); ("front", ([ "IO.Console" ], [ "Echo.Client" ])) ]

let input ?(old_t = Some (topo ())) ?(new_t = topo ()) ?(protocols = [ ("Echo", Some echo, Some echo) ])
    ?(old_derived = Some derived_v1) ?(new_derived = Some derived_v1) ?(grant = []) ?(live = []) ?(compact = false)
    ?compact_after ?(pending = []) ?(new_slots = true) builds =
  { P.i_env = Some "prod"; i_old_topology = old_t; i_new_topology = new_t; i_builds = builds;
    i_protocols = protocols; i_pending = pending; i_old_derived = old_derived; i_new_derived = new_derived; i_grant_caps = grant;
    i_live = live; i_compact = compact; i_compact_after = compact_after; i_new_slots = new_slots }

let mech (p : P.plan) pool =
  match List.find_opt (fun (pp : P.pool_plan) -> pp.pp_pool = pool) p.pools with
  | Some pp -> pp
  | None -> Alcotest.failf "no pool %s in the plan" pool

let is_restart = function P.Restart _ -> true | _ -> false
let is_blocked = function P.Blocked _ -> true | _ -> false

let check_mech what (pp : P.pool_plan) f =
  if not (f pp.pp_mechanism) then
    Alcotest.failf "%s: pool %s got %s (%s)" what pp.pp_pool (P.mechanism_text pp.pp_mechanism) (String.concat "; " pp.pp_why)

(* ── cases ─────────────────────────────────────────────────────────────── *)

let test_first_deploy () =
  let p = P.classify (input ~old_t:None ~old_derived:None [ build (manifest base_fns) ]) in
  Alcotest.(check bool) "first" true p.first;
  check_mech "back" (mech p "back") is_restart;
  check_mech "front" (mech p "front") is_restart;
  expect "render" (P.render p) [ "nothing has been deployed to this environment yet"; "first deploy";
                                 "nothing is deployed yet: install the base build and start it" ]

let test_nothing_changed () =
  let p = P.classify (input [ build ~old:(manifest base_fns) (manifest base_fns) ]) in
  List.iter (fun pool -> check_mech pool (mech p pool) (fun m -> m = P.Nothing)) [ "back"; "front" ];
  expect "render" (P.render p) [ "1. What changed\n  nothing"; "no capability widens" ]

let test_hot_patch () =
  let nw = manifest (replace_fn "Back.helper" "x2" base_fns @ [ fm "Back.helper2" "y1" ]) in
  let old = manifest (base_fns @ [ fm "Back.gone" "g1" ]) in
  let p = P.classify (input [ build ~old nw ]) in
  check_mech "back" (mech p "back") (fun m -> m = P.Hot);
  check_mech "front" (mech p "front") (fun m -> m = P.Hot);
  expect "render" (P.render p)
    [ "1 function(s) changed, 1 added, 1 removed"; "changed: Back.helper"; "added: Back.helper2";
      "removed: Back.gone"; "pool back (build shared, 1 host): hot patch" ]

(** Only dispatch slots can be swapped: a changed function with no slot
    must be reached through a changed slotted caller (the manifest's
    [callers:]), else the pool restarts. *)
(* A slot of the new build the running one lacks (new since its last
   restart) changes: no caller's hash says so (a slot's hash stops at a slot
   callee), so its running-slot callers carry it (2026-10-02,
   protocol_expand_contract: the contract changed `may_choose_later`, new in
   the expand, and `shop_phase`, its caller, kept the expand's copy). *)
let with_callers cs f = { f with Cmd_deploy_hot.fn_callers = cs }

(** The protocol_expand_contract shape: `may_choose_later` is a slot of this
    build the running one (slots host_tick, shop, shop_phase) lacks; its
    callers are `shop_phase` and a closure of `shop`. *)
let shop_v2 ?(slots = [ "host_tick"; "may_choose_later"; "shop"; "shop_phase" ]) ?(shop_caps = [])
    ?(mcl_caps = []) mcl =
  { (manifest [ fm ~caps:shop_caps "shop" "s1" |> with_callers [ "$lam1$apply" ];
                fm "$lam1$apply" "l1" |> with_callers [ "shop" ];
                fm "shop_phase" "p1" |> with_callers [ "$lam1$apply"; "host_tick" ];
                fm "host_tick" "h1";
                fm ~caps:mcl_caps "may_choose_later" mcl |> with_callers [ "$lam1$apply"; "shop_phase" ] ])
    with Cmd_deploy_hot.slots = Some slots }

let shop_registered n = List.mem n [ "host_tick"; "shop"; "shop_phase" ]

(** What a node running [m] answers for a slot's impl hash. *)
let slot_hash_of (m : Cmd_deploy_hot.manifest) n =
  match List.find_opt (fun (f : Cmd_deploy_hot.fn_manifest) -> f.fn_name = n) m.functions with
  | Some f -> f.fn_impl_hash
  | None -> ""

let names (fs : Cmd_deploy_hot.fn_manifest list) = List.map (fun (f : Cmd_deploy_hot.fn_manifest) -> f.fn_name) fs

let test_unslotted_carriers () =
  let v2 mcl = shop_v2 mcl in
  let registered = shop_registered in
  let carriers ?prior m = Cmd_deploy_hot.unslotted_carriers ~registered ~prior m in
  let pairs = Alcotest.(list (pair string string)) in
  Alcotest.check pairs "changed since what runs: every running caller carries it"
    [ ("shop", "may_choose_later"); ("shop_phase", "may_choose_later") ]
    (carriers ~prior:(v2 "m1") (v2 "m2"));
  Alcotest.check pairs "unchanged: nothing to carry" [] (carriers ~prior:(v2 "m1") (v2 "m1"));
  Alcotest.check pairs "no prior manifest: counted as changed"
    [ ("shop", "may_choose_later"); ("shop_phase", "may_choose_later") ] (carriers (v2 "m1"));
  Alcotest.check pairs "a manifest without # slots: nothing" []
    (carriers ~prior:(v2 "m1") { (v2 "m2") with Cmd_deploy_hot.slots = None });
  (* The planner agrees: a changed new slot is deliverable once a running
     slot calls it, changed or not; before `# slots` it was a restart. *)
  Alcotest.(check (list string)) "deliverable through its carriers" []
    (Deploy_plan.undeliverable ~new_slots:false ~slots:[ "host_tick"; "shop"; "shop_phase" ] ~changed:[ "may_choose_later" ] (v2 "m2"));
  Alcotest.(check (list string)) "without # slots: undeliverable, a restart" [ "may_choose_later" ]
    (Deploy_plan.undeliverable ~new_slots:false ~slots:[ "host_tick"; "shop"; "shop_phase" ] ~changed:[ "may_choose_later" ]
       { (v2 "m2") with Cmd_deploy_hot.slots = None })

(* ── the planner and new slots (D7a, D10) ──────────────────────────────── *)

let test_new_slot_is_hot () =
  let m = { (manifest [ fm "host_tick" "h1"; fm "orphan" "o1" ]) with Cmd_deploy_hot.slots = Some [ "host_tick"; "orphan" ] } in
  let und ~new_slots m = Deploy_plan.undeliverable ~new_slots ~slots:[ "host_tick" ] ~changed:[ "orphan" ] m in
  Alcotest.(check (list string)) "a new slot with no slotted caller is hot" [] (und ~new_slots:true m);
  Alcotest.(check (list string)) "--no-new-slots: undeliverable" [ "orphan" ] (und ~new_slots:false m);
  let m' = { m with Cmd_deploy_hot.slots = Some [ "host_tick" ] } in
  Alcotest.(check (list string)) "not a slot: a restart (new slots)" [ "orphan" ] (und ~new_slots:true m');
  Alcotest.(check (list string)) "not a slot: a restart (no new slots)" [ "orphan" ] (und ~new_slots:false m')

let test_render_added_registered () =
  let old = manifest [ fm "host_tick" "h1" ] in
  (* [extra] gets a dispatch slot; [helper] (inlined, or a private helper
     without one) does not, so nothing registers it: it ships inside its
     callers. *)
  let nw = { (manifest [ fm "host_tick" "h1"; fm "extra" "e1"; fm "helper" "x1" ]) with
             Cmd_deploy_hot.slots = Some [ "host_tick"; "extra" ] } in
  let p = P.classify (input [ build ~old nw ]) in
  let text = P.render p in
  expect "render with new slots" text
    [ "added: extra (registered at deploy)"; "added, no dispatch slot: helper (they ship inside their callers)" ];
  refuse "render with new slots" text [ "helper (registered at deploy)"; "extra, helper" ];
  let p = P.classify (input ~new_slots:false [ build ~old nw ]) in
  let text = P.render p in
  expect "render without" text
    [ "added: extra (they ship inside the patch; their dispatch slots come with the next restart)";
      "added, no dispatch slot: helper (they ship inside their callers)" ];
  (* A legacy manifest (no caps= fields) deploys with ACTIVATE3, which
     registers nothing. *)
  let legacy (m : Cmd_deploy_hot.manifest) = { m with Cmd_deploy_hot.functions =
                            List.map (fun (f : Cmd_deploy_hot.fn_manifest) -> { f with fn_has_caps = false }) m.functions } in
  let p = P.classify (input [ build ~old:(legacy old) (legacy nw) ]) in
  refuse "render, legacy manifest" (P.render p) [ "registered at deploy" ]

(** The planner registers a new slot only when the executor would:
    a legacy manifest is sent with ACTIVATE3 ([Cmd_deploy_hot.chooses_activate7]
    is false), so a changed function with no running slot and no slotted
    caller stays a restart. *)
let test_legacy_manifest_registers_nothing () =
  let mk h = { (manifest [ fm "host_tick" "h1"; fm "orphan" h ]) with Cmd_deploy_hot.slots = Some [ "host_tick"; "orphan" ] } in
  let legacy (m : Cmd_deploy_hot.manifest) = { m with Cmd_deploy_hot.functions =
                            List.map (fun (f : Cmd_deploy_hot.fn_manifest) -> { f with fn_has_caps = false }) m.functions } in
  let p = P.classify (input [ build ~slots:[ "host_tick" ] ~old:(mk "o1") (mk "o2") ]) in
  check_mech "current manifest: registered at deploy" (mech p "back") (fun m -> m = P.Hot);
  let p = P.classify (input [ build ~slots:[ "host_tick" ] ~old:(legacy (mk "o1")) (legacy (mk "o2")) ]) in
  check_mech "legacy manifest: no registration, a restart" (mech p "back") is_restart

let test_more_than_one_batch_restarts () =
  let names = List.init 300 (fun i -> Printf.sprintf "f%d" i) in
  let mk h = { (manifest (List.map (fun n -> fm n h) names)) with Cmd_deploy_hot.slots = Some names } in
  let p = P.classify (input [ build ~slots:names ~old:(mk "a") (mk "b") ]) in
  check_mech "300 changed slots" (mech p "back") is_restart;
  expect "render" (P.render p) [ "one batch holds 256" ]

(* ── registering new slots at deploy (HCR ABI 6, D7/D7a)───────────────── *)

let pairs = Alcotest.(list (pair string string))
let strings = Alcotest.(list string)

let activation ?(new_slots = true) ?(declared = fun _ -> true) ?(registered = shop_registered)
    ?(running = shop_v2 "m1") ?prior m =
  Cmd_deploy_hot.activation_set ~new_slots ~declared ~registered ~slot_hash:(slot_hash_of running) ~prior m

let mcl_carriers = [ ("shop", "may_choose_later"); ("shop_phase", "may_choose_later") ]

let test_registers_new_slot () =
  List.iter (fun (what, prior) ->
      let a = activation ?prior (shop_v2 "m1") in
      Alcotest.check strings (what ^ ": registered now") [ "may_choose_later" ] (names a.registered_now);
      Alcotest.check pairs (what ^ ": its running callers carry it") mcl_carriers a.carriers;
      Alcotest.check strings (what ^ ": nothing changed") [] (names a.changed);
      Alcotest.(check bool) (what ^ ": not unreachable") false (List.mem "may_choose_later" (names a.unreachable)))
    [ ("the prior build has the same hash", Some (shop_v2 "m1"));
      ("the prior build has another hash", Some (shop_v2 "m0"));
      ("no prior build", None) ]

let test_registered_is_ordinary () =
  let registered n = shop_registered n || n = "may_choose_later" in
  let a = activation ~registered ~prior:(shop_v2 "m1") (shop_v2 "m2") in
  Alcotest.check strings "changed" [ "may_choose_later" ] (names a.changed);
  Alcotest.check pairs "no carriers" [] a.carriers;
  Alcotest.check strings "nothing registered" [] (names a.registered_now)

let test_no_new_slots_is_today () =
  let prior = shop_v2 "m1" and m = shop_v2 "m2" in
  let a = activation ~new_slots:false ~prior m in
  Alcotest.check strings "nothing registered" [] (names a.registered_now);
  Alcotest.check strings "unreachable" [ "may_choose_later" ] (names a.unreachable);
  Alcotest.check pairs "the carriers unslotted_carriers names"
    (Cmd_deploy_hot.unslotted_carriers ~registered:shop_registered ~prior:(Some prior) m) a.carriers;
  Alcotest.check pairs "which are its running callers" mcl_carriers a.carriers

let test_not_a_slot_never_registered () =
  let m = shop_v2 ~slots:[ "host_tick"; "shop"; "shop_phase" ] "m2" in
  let a = activation ~prior:(shop_v2 "m1") m in
  Alcotest.check strings "nothing registered" [] (names a.registered_now);
  Alcotest.check strings "unreachable" [ "may_choose_later" ] (names a.unreachable)

(* The recorder path has no prior manifest.  Then every function counted as
   changed and the NOTE listed each one without a slot (~9,100 stdlib
   internals in a real release); only the [# slots] names count now.
   specs/progress/2026-12-15-cluster-release-not-registered-noise.md *)
let test_no_prior_unreachable_is_slots_only () =
  let a = activation ~new_slots:false (shop_v2 "m2") in
  Alcotest.check strings "no prior: only a [# slots] name" [ "may_choose_later" ] (names a.unreachable);
  let a = activation ~new_slots:false ~prior:(shop_v2 "m1") (shop_v2 "m2") in
  Alcotest.check strings "with a prior: what changed" [ "may_choose_later" ] (names a.unreachable)

let test_not_registered_note_is_capped () =
  let ns = List.init 25 (fun i -> Printf.sprintf "f%d" i) in
  let lines = Cmd_deploy_hot.not_registered_note ~new_slots:true ~why:"" ns in
  Alcotest.(check int) "header, 20 names, the rest counted" 22 (List.length lines);
  Alcotest.(check string) "the count line" "  ... and 5 more" (List.nth lines 21);
  Alcotest.(check bool) "the header has the full count" true
    (String.starts_with ~prefix:"NOTE: 25 function(s)" (List.hd lines));
  Alcotest.(check int) "a short list in full" 4
    (List.length (Cmd_deploy_hot.not_registered_note ~new_slots:false ~why:"x" [ "a"; "b"; "c" ]));
  Alcotest.(check int) "nothing to say" 0
    (List.length (Cmd_deploy_hot.not_registered_note ~new_slots:true ~why:"" []))

let test_undeclared_not_registered () =
  let a = activation ~declared:(fun n -> n <> "may_choose_later") ~prior:(shop_v2 "m1") (shop_v2 "m2") in
  Alcotest.check strings "nothing registered" [] (names a.registered_now);
  Alcotest.check strings "unreachable" [ "may_choose_later" ] (names a.unreachable);
  Alcotest.check pairs "its callers carry it" mcl_carriers a.carriers

let test_no_activate7_no_registration () =
  let m = shop_v2 "m1" in
  let legacy = { m with Cmd_deploy_hot.functions =
                          List.map (fun (f : Cmd_deploy_hot.fn_manifest) -> { f with fn_has_caps = false }) m.functions } in
  Alcotest.(check bool) "a current manifest sends ACTIVATE7" true (Cmd_deploy_hot.chooses_activate7 ~no_cap_gate:false m);
  Alcotest.(check bool) "--no-cap-gate does not" false (Cmd_deploy_hot.chooses_activate7 ~no_cap_gate:true m);
  Alcotest.(check bool) "a legacy manifest does not" false (Cmd_deploy_hot.chooses_activate7 ~no_cap_gate:false legacy);
  List.iter (fun (what, no_cap_gate, m) ->
      let a = activation ~new_slots:(Cmd_deploy_hot.chooses_activate7 ~no_cap_gate m) m in
      Alcotest.check strings (what ^ ": nothing registered") [] (names a.registered_now))
    [ ("--no-cap-gate", true, m); ("legacy manifest", false, legacy) ]

(** The reload test's stub patch (test/hcr_stub.so, built by test/dune's
    rule for it), found next to this executable in the build tree. *)
let hcr_stub_so () =
  let p = Filename.concat (Filename.dirname Sys.executable_name) "../../test/hcr_stub.so" in
  if not (Sys.file_exists p) then
    Alcotest.failf "%s is missing: build it (dune build --root . test/hcr_stub.so)" p;
  p

let test_so_declared_slots () =
  (match Cmd_deploy_hot.so_declared_slots (hcr_stub_so ()) with
   | Ok ns ->
     (* test/hcr_stub_long_name.h: "long_name_x" 64 times, 704 characters. *)
     let long_name = String.concat "" (List.init 64 (fun _ -> "long_name_x")) in
     Alcotest.check strings "the stub's __march_hcr_sigs table"
       [ "added_fn"; long_name; "test_fn_digest"; "test_fn_epoch" ]
       (List.sort compare ns)
   | Error e -> Alcotest.failf "so_declared_slots: %s" e);
  (match Cmd_deploy_hot.so_declared_slots "/nonexistent/patch.so" with
   | Ok _ -> Alcotest.fail "a missing file read as a table"
   | Error _ -> ());
  Alcotest.(check int) "max_batch is the server's MARCH_MAX_BATCH" 256 Cmd_deploy_hot.max_batch

(** D8: a registered function's callers ship in the same batch, so its caps
    widen the deploy only when no activated function had them before. *)
let test_new_function_caps () =
  let prior = shop_v2 ~slots:[ "host_tick"; "shop"; "shop_phase" ] ~shop_caps:[ "IO.Console" ] "m1" in
  let prior = { prior with Cmd_deploy_hot.functions =
                             List.filter (fun (f : Cmd_deploy_hot.fn_manifest) -> f.fn_name <> "may_choose_later")
                               prior.functions } in
  let scoped m =
    let a = activation ~running:prior ~prior m in
    let by_name n = List.find (fun (f : Cmd_deploy_hot.fn_manifest) -> f.fn_name = n) m.functions in
    Cmd_deploy_hot.compute_scoped_caps
      ~to_activate:(a.changed @ a.registered_now @ List.map (fun (c, _) -> by_name c) a.carriers) ~prior:(Some prior)
  in
  let (p, n) = scoped (shop_v2 ~shop_caps:[ "IO.Console" ] ~mcl_caps:[ "IO.Console" ] "m1") in
  Alcotest.check strings "the same caps: no widening" p n;
  Alcotest.check strings "no widening computed" [] (Cmd_deploy_hot.compute_cap_widening ~prior:p ~new_caps:n);
  let (p, n) = scoped (shop_v2 ~shop_caps:[ "IO.Console" ] ~mcl_caps:[ "IO.FileWrite" ] "m1") in
  Alcotest.(check bool) "the new set has IO.FileWrite" true (List.mem "IO.FileWrite" n);
  Alcotest.(check bool) "the prior set does not" false (List.mem "IO.FileWrite" p)

let test_renders_slot_limit () =
  (match Cmd_deploy_hot.slot_refusal_message ~backend:`Ssh ~node:"back-1" ~env:"prod" ~names:[ "Back.retry" ]
           "ERR slot_limit 1048576 1048576" with
   | Some m ->
     expect "slot_limit" m [ "node back-1 cannot register Back.retry"; "all 1048576 function slots are in use";
                              "Nothing was changed"; "Retrying without new slots"; "forge deploy --compact --env prod" ]
   | None -> Alcotest.fail "ERR slot_limit not recognised");
  (match Cmd_deploy_hot.slot_refusal_message ~backend:`Ssh ~node:"back-1" ~env:"prod" ~names:[ "Back.retry" ]
           "ERR slot_alloc" with
   | Some m -> expect "slot_alloc" m [ "node back-1 is out of memory for new function slots"; "Nothing was changed";
                                       "Retrying without new slots" ]
   | None -> Alcotest.fail "ERR slot_alloc not recognised");
  (match Cmd_deploy_hot.slot_refusal_message ~backend:`Cluster ~node:"back-1" ~env:"prod" ~names:[]
           "ERR slot_limit 1048576 1048576" with
   | Some m -> expect "cluster" m [ "Nothing was changed"; "Redeploy with --no-new-slots"; "forge deploy --compact --env prod" ];
     refuse "cluster" m [ "Retrying" ]
   | None -> Alcotest.fail "ERR slot_limit not recognised (cluster)");
  Alcotest.(check (option string)) "another answer is not a slot refusal" None
    (Cmd_deploy_hot.slot_refusal_message ~backend:`Ssh ~node:"back-1" ~env:"prod" ~names:[] "ERR unknown_name x")

let test_too_many_for_one_batch () =
  let fms prefix n = List.init n (fun i -> fm (Printf.sprintf "%s%d" prefix i) "h") in
  let act ?(registered_now = []) ?(carriers = []) changed =
    { Cmd_deploy_hot.changed; registered_now; carriers; unreachable = [] } in
  (match Cmd_deploy_hot.check_batch (act (fms "f" 300)) with
   | Error m -> expect "300 changed" m [ "this deploy activates 300 functions; one batch holds 256"; "Deploy by restart" ];
     refuse "300 changed" m [ "--no-new-slots" ]
   | Ok () -> Alcotest.fail "300 functions fit one batch");
  let regs = fms "r" 30 in
  let carriers = List.init 30 (fun i -> (Printf.sprintf "c%d" i, "r0")) in
  (match Cmd_deploy_hot.check_batch (act ~registered_now:regs ~carriers (fms "f" 200)) with
   | Error m -> expect "registrations pass the limit" m [ "one batch holds 256"; "Deploy with --no-new-slots, or by restart" ]
   | Ok () -> Alcotest.fail "260 functions fit one batch");
  (match Cmd_deploy_hot.check_batch (act ~registered_now:regs (fms "f" 200)) with
   | Ok () -> ()
   | Error m -> Alcotest.failf "230 functions refused: %s" m)

let test_unslotted_changes () =
  let callers name cs fns = List.map (fun (f : Cmd_deploy_hot.fn_manifest) ->
      if f.fn_name = name then { f with fn_callers = cs } else f) fns in
  let base = callers "$lam1$apply" [ "Counter_dispatch" ] (base_fns @ [ fm "$lam1$apply" "l1"; fm "$lam2$apply" "k1" ]) in
  let slots = [ "Counter_dispatch"; "Anchor_dispatch" ] in
  (* a closure body alone: nothing slotted changes, so it cannot be delivered *)
  let nw = replace_fn "$lam2$apply" "k2" base in
  let p = P.classify (input [ build ~slots ~old:(manifest base) (manifest nw) ]) in
  check_mech "closure only" (mech p "back") is_restart;
  expect "render" (P.render p) [ "1 changed function(s) have no dispatch slot in the running base build"; "$lam2$apply" ];
  (* a helper under a changed actor dispatch travels inside the patch *)
  let nw = replace_fn "Counter_dispatch" "d2" (replace_fn "$lam1$apply" "l2" base) in
  let p = P.classify (input [ build ~slots ~old:(manifest base) (manifest nw) ]) in
  check_mech "under a changed slot" (mech p "back") (fun m -> m = P.Hot);
  (* no node reported its slots: no judgement *)
  let p = P.classify (input [ build ~old:(manifest base) (manifest (replace_fn "$lam2$apply" "k2" base)) ]) in
  check_mech "slots unknown" (mech p "back") (fun m -> m = P.Hot)

(** A stdlib change is a restart (owner decision 2026-09-30: stdlib actors
    are not hot-reload slots).  The manifests record the stdlib they were
    compiled against ([# stdlib_hash]); here the only difference between the
    running build and this one is the stdlib: two of its actor's functions
    changed, nothing of the app did.  The stdlib's `Writer_dispatch` has no
    slot, so no patch can deliver the change.  Before the check, with the
    running nodes' slots unknown this planned a hot patch that activates
    nothing; with them known, only the generic "no dispatch slot" reason. *)
let test_stdlib_change_restart () =
  let stdlib_fns = [ fm "Writer_dispatch" "w1"; fm "Writer_Wait" "ww1"; fm "NodeQueue.start" "ns1" ] in
  let with_stdlib h fns = { (manifest fns) with Cmd_deploy_hot.stdlib_hash = h } in
  let old = with_stdlib (Some "aaaaaaaaaaaa1111") (base_fns @ stdlib_fns) in
  let nw_fns = base_fns @ replace_fn "Writer_Wait" "ww2" (replace_fn "Writer_dispatch" "w2" stdlib_fns) in
  let nw = with_stdlib (Some "bbbbbbbbbbbb2222") nw_fns in
  let app_slots = [ "Counter_dispatch"; "Back.serve"; "Back.helper"; "Back.start"; "Front.start" ] in
  List.iter (fun (what, slots) ->
      let p = P.classify (input [ build ?slots ~old nw ]) in
      List.iter (fun pool -> check_mech (what ^ ": " ^ pool) (mech p pool) is_restart) [ "back"; "front" ];
      expect what (P.render p)
        [ "the standard library changed (stdlib aaaaaaaaaaaa -> bbbbbbbbbbbb)";
          "a stdlib change ships with a toolchain change and deploys by restart" ])
    [ ("slots unknown", None); ("slots known", Some app_slots) ];
  (* the same stdlib: no stdlib reason; the app change is a hot patch *)
  let same = with_stdlib (Some "aaaaaaaaaaaa1111") (replace_fn "Back.helper" "x2" base_fns @ stdlib_fns) in
  let p = P.classify (input [ build ~slots:app_slots ~old same ]) in
  check_mech "same stdlib" (mech p "back") (fun m -> m = P.Hot);
  refuse "same stdlib" (P.render p) [ "the standard library changed" ];
  (* a manifest from before the header: not detectable, not claimed *)
  let legacy = { old with Cmd_deploy_hot.stdlib_hash = None } in
  let p = P.classify (input [ build ~old:legacy nw ]) in
  refuse "legacy baseline" (P.render p) [ "the standard library changed" ]

(** [forge deploy hot --target]/[--module-prefix] reach the patch build.
    They used to be parsed and dropped, so [--target linux/amd64] built a
    native patch that the Linux server refused.  The flags override
    forge.toml's [hot-reload] values; without them the toml's stay. *)
let test_deploy_hot_cli_overrides () =
  let dir = Filename.temp_dir "deploy_hot_cli_" "" in
  Out_channel.with_open_bin (Filename.concat dir "forge.toml") (fun oc ->
      output_string oc "[package]\nname = \"app\"\nversion = \"0.1.0\"\n\n\
                        [hot-reload]\nmodule_prefix = \"App\"\nsocket = \"/tmp/app.sock\"\n");
  let proj = match Project.load_from_dir dir with
    | Ok p -> p | Error m -> Alcotest.failf "forge.toml: %s" m in
  let hr p = match p.Project.hot_reload with
    | Some hr -> (hr.Project.hr_target, hr.Project.hr_module_prefix)
    | None -> Alcotest.fail "no [hot-reload]" in
  let pair = Alcotest.(pair (option string) (option string)) in
  Alcotest.check pair "no flags: forge.toml's values" (None, Some "App")
    (hr (Cmd_deploy_hot.with_cli_overrides proj));
  Alcotest.check pair "--target overrides, the prefix stays" (Some "linux/amd64", Some "App")
    (hr (Cmd_deploy_hot.with_cli_overrides ~target:"linux/amd64" proj));
  Alcotest.check pair "--module-prefix overrides" (None, Some "Other")
    (hr (Cmd_deploy_hot.with_cli_overrides ~module_prefix:"Other" proj))

(** `forge deploy hot` ([Cmd_deploy_hot.run], also the path of `forge test
    --upgrade-from` and the two-node scenarios' hcr_deploy) refuses a stdlib
    change before it connects, instead of finding nothing to activate and
    reporting the server up to date.  The socket does not exist: a refusal
    names the stdlib, anything that got past the check fails to connect. *)
let test_deploy_hot_refuses_stdlib_change () =
  let dir = Filename.temp_dir "deploy_hot_stdlib_" "" in
  let write_manifest name h =
    let path = Filename.concat dir name in
    Out_channel.with_open_bin path (fun oc ->
        Printf.fprintf oc "# march-hcr-manifest v2\n# cas_hash c1\n# module_prefix App\n%s\
                           Counter_dispatch d1 s caps=\nWriter_dispatch w1 s caps=\n"
          (match h with Some h -> "# stdlib_hash " ^ h ^ "\n" | None -> ""));
    path
  in
  let parse path = match Cmd_deploy_hot.parse_manifest path with
    | Ok m -> m | Error e -> Alcotest.failf "manifest: %s" e in
  let old_path = write_manifest "old.hcr_manifest" (Some "aaaa") in
  Alcotest.(check (option string)) "the header parses" (Some "aaaa") (parse old_path).Cmd_deploy_hot.stdlib_hash;
  let run manifest =
    Cmd_deploy_hot.run ~tunnel:false ~ssh_host:"local" ~remote_socket:(Filename.concat dir "no.sock")
      ~signing_pubkey:"" ~sk:Bytes.empty ~manifest ~so_path:(Filename.concat dir "p.so")
      ~old_manifest_path:old_path ()
  in
  (match run (parse (write_manifest "new.hcr_manifest" (Some "bbbb"))) with
   | Error m -> expect "refusal" m [ "the standard library changed" ]
   | Ok n -> Alcotest.failf "a stdlib change deployed hot (%d activated)" n);
  (match run (parse (write_manifest "same.hcr_manifest" (Some "aaaa"))) with
   | Error m -> refuse "same stdlib gets past the check" m [ "standard library" ]
   | Ok _ -> Alcotest.fail "connected to a socket that does not exist")

let test_signature_change_noted () =
  let nw = manifest (List.map (fun (f : Cmd_deploy_hot.fn_manifest) ->
      if f.fn_name = "Back.helper" then { f with fn_impl_hash = "x2"; fn_sig_hash = "s2" } else f) base_fns) in
  let p = P.classify (input [ build ~old:(manifest base_fns) nw ]) in
  expect "render" (P.render p) [ "signature changed: Back.helper" ]

let test_migration () =
  let old_s = [ ("Counter", schema [ ("n", "Int") ]) ] in
  let new_s = [ ("Counter", schema [ ("n", "Int"); ("hist", "List(Int)") ]) ] in
  let nw = manifest (replace_fn "Counter_dispatch" "d2" base_fns @ [ fm "Back.counter_migrate_state" "m1" ]) in
  let p = P.classify (input [ build ~old:(manifest base_fns) ~old_schemas:old_s ~new_schemas:new_s nw ]) in
  check_mech "back" (mech p "back") (function P.Hot_migrate [ "Counter" ] -> true | _ -> false);
  expect "render" (P.render p) [ "actor Counter: state changed (+hist : List(Int))"; "hot patch + migration";
                                 "Counter: state changed, migrate_state found" ];
  (* no migrate_state under @compat(full): the deploy would be refused *)
  let nw = manifest (replace_fn "Counter_dispatch" "d2" base_fns) in
  let p = P.classify (input [ build ~old:(manifest base_fns) ~old_schemas:old_s ~new_schemas:new_s nw ]) in
  check_mech "blocked" (mech p "back") is_blocked;
  Alcotest.(check bool) "plan is blocked" true (P.blocked p);
  expect "render" (P.render p) [ "BLOCKED"; "@compat(full) violated"; "no counter_migrate_state" ];
  (* No policy waives the migration: with none, the live actors would keep
     their old state under the new handlers (an added field is read past the
     end of the record). @compat(forward) and @compat(any) used to plan Hot. *)
  List.iter (fun compat ->
      let new_s = [ ("Counter", schema ~compat [ ("n", "Int"); ("hist", "List(Int)") ]) ] in
      let p = P.classify (input [ build ~old:(manifest base_fns) ~old_schemas:old_s ~new_schemas:new_s nw ]) in
      check_mech ("compat " ^ compat) (mech p "back") is_blocked;
      expect "render" (P.render p)
        [ "BLOCKED"; "@compat(" ^ compat ^ ") does not waive a migration"; "no counter_migrate_state" ])
    [ "forward"; "any" ]

let test_message_types () =
  let old_h = [ ctor "Add" [ "Int" ]; ctor "Legacy" [ "Int" ] ] and new_h = [ ctor "Add" [ "Int" ] ] in
  let old_s = [ ("Counter", schema ~handlers:old_h [ ("n", "Int") ]) ] in
  let nw = manifest (replace_fn "Counter_dispatch" "d2" base_fns) in
  let run new_s = P.classify (input [ build ~old:(manifest base_fns) ~old_schemas:old_s ~new_schemas:new_s nw ]) in
  let p = run [ ("Counter", schema ~handlers:new_h [ ("n", "Int") ]) ] in
  check_mech "no migrate_msg: hot, with a loss" (mech p "back") (fun m -> m = P.Hot);
  expect "loss" (P.render p) [ "5. What may be lost\n  build shared: actor Counter's message type changed and it has no counter_migrate_msg" ];
  let p = run [ ("Counter", schema ~handlers:new_h ~migrate_msg_from:old_h [ ("n", "Int") ]) ] in
  refuse "migrate_msg converts them" (P.render p) [ "has no counter_migrate_msg" ];
  let p = run [ ("Counter", schema ~handlers:new_h ~migrate_msg_from:[ ctor "Other" [] ] [ ("n", "Int") ]) ] in
  check_mech "wrong old type" (mech p "back") is_blocked;
  expect "render" (P.render p) [ "counter_migrate_msg's old type is not the running version's handlers" ]

let echo_v2_breaking = {|mod App do
  protocol Echo do
    ask: Client -> Server : String
    answer: Server -> Client : Int
  end
end
|}

let short8 (v : E.version) = String.sub v.v_fingerprint 0 8

let test_protocol_drain () =
  let v2 = proto_named "Echo" echo_v2_breaking in
  let nw = manifest (replace_fn "Echo_Msg.fingerprint" "fp2" (replace_fn "Echo_Server.recv_Ask" "r2" base_fns)) in
  let live = [ { P.l_node = "back-b1"; l_pool = "back"; l_up = true; l_running = 3; l_offers = [ "Echo.Server" ]; l_stack = None; l_slots = None } ] in
  let p = P.classify (input ~live ~protocols:[ ("Echo", Some echo, Some v2) ] [ build ~old:(manifest base_fns) nw ]) in
  check_mech "back serves Echo" (mech p "back") (function P.Hot_drain [ "Echo" ] -> true | _ -> false);
  check_mech "front initiates Echo" (mech p "front") (function P.Hot_drain [ "Echo" ] -> true | _ -> false);
  Alcotest.(check int) "no split" 0 (List.length p.splits);
  expect "render" (P.render p)
    [ Printf.sprintf "protocol Echo: fingerprint %s -> %s (" (short8 echo) (short8 v2);
      "hot patch + protocol drain"; "4. Drains\n  pool back: offers close: Echo.Server; sessions live on the pool's nodes: 3";
      "pool front: offers close: (none: it only initiates)"; "pool back: 3 live session(s) of Echo run to their end";
      (* breaking: both fingerprints are offered while it rolls through (6.4) *)
      "protocol Echo: a breaking change"; "every node offers both fingerprints while the deploy rolls through" ]

(** An environment an older forge deployed has no deploy baseline in the
    compiler's format: the fingerprint function's impl hash still tells a
    change happened, not what kind. *)
let test_fingerprint_moved_no_baseline () =
  let nw = manifest (replace_fn "Echo_Msg.fingerprint" "fp2" base_fns) in
  let p = P.classify (input ~protocols:[ ("Echo", None, Some echo) ] [ build ~old:(manifest base_fns) nw ]) in
  check_mech "unknown change: drain" (mech p "back") (function P.Hot_drain _ -> true | _ -> false);
  expect "render" (P.render p) [ "protocol Echo: fingerprint fp1 -> fp2"; "no deploy baseline to compare it against" ];
  let p = P.classify (input ~protocols:[ ("Echo", None, Some echo) ] [ build ~old:(manifest base_fns) (manifest base_fns) ]) in
  List.iter (fun pool -> check_mech pool (mech p pool) (fun m -> m = P.Nothing)) [ "back"; "front" ]

let retry_v1 = {|mod App do
  protocol Echo do
    ask: Client -> Server : Int
    choose by Server:
      ok -> Server -> Client : Int
      fail -> Server -> Client : String
    end
  end
end
|}

let retry_v2 = {|mod App do
  protocol Echo do
    ask: Client -> Server : Int
    choose by Server:
      ok -> Server -> Client : Int
      fail -> Server -> Client : String
      retry -> Server -> Client : Int
    end
  end
end
|}

(* The deployed and the new build of the retry change: the expand patch
   (Server's side pinned to the old fingerprint) and, after it, the contract. *)
let retry_expand_fns =
  replace_fn "Echo_Msg.fingerprint" "fp2"
    (replace_fn "Back.serve" "b2" base_fns @ [ fm "Echo_Server.send_Retry" "s1"; fm "Echo_Client.recv_Retry" "q1" ])
let retry_contract_fns = replace_fn "Echo_Server.send_Retry" "s2" retry_expand_fns

let test_choice_added_monolith_split () =
  let old_p = proto_named "Echo" retry_v1 and new_p = proto_named "Echo" retry_v2 in
  (match P.classify_proto (Some old_p) (Some new_p) with
   | P.Choice_added ca ->
     Alcotest.(check string) "chooser" "Server" ca.ca_by;
     Alcotest.(check (list string)) "receivers" [ "Client" ] ca.ca_receivers;
     Alcotest.(check string) "label" "retry" ca.ca_label
   | _ -> Alcotest.fail "one added branch must classify as Choice_added");
  (* back serves Server (the chooser), front initiates Client (the receiver);
     both are in the shared build: the monolith split (D21), deploy one. *)
  let protocols = [ ("Echo", Some old_p, Some new_p) ] in
  let p = P.classify (input ~protocols [ build ~old:(manifest base_fns) (manifest retry_expand_fns) ]) in
  (match p.splits with
   | [ sp ] ->
     Alcotest.(check (list string)) "builds" [ "shared" ] sp.sp_builds;
     Alcotest.(check bool) "this is the expand" true (sp.sp_phase = `Expand);
     Alcotest.(check string) "the chooser stays on" old_p.v_fingerprint sp.sp_old_fp
   | l -> Alcotest.failf "expected one split, got %d" (List.length l));
  (match p.verdict with
   | Protocol_split.Split (a, b) ->
     Alcotest.(check (list string)) "expand flags" [ "--protocol-expand Echo:retry" ] a.d_flags;
     Alcotest.(check (list string)) "contract flags" [] b.d_flags
   | v -> Alcotest.failf "verdict:\n%s" (Protocol_split.render v));
  Alcotest.(check (list string)) "the builds' flags" [ "--protocol-expand Echo:retry" ] (P.expand_flags p.splits);
  let r = P.render p in
  expect "render expand" r
    [ "the branch `retry` added to `choose by Server`";
      "SPLIT (D21): build shared both makes and receives Echo's changed choice (`choose by Server` gained `retry`)";
      "deploy one (expand) <- this deploy: every build compiled with --protocol-expand Echo:retry";
      "The receivers (Echo.Client) run the new version";
      "guard it with Echo_Server.may_choose_retry()";
      Printf.sprintf "Echo.Server keeps offering and initiating under the previous fingerprint %s" (short8 old_p);
      "deploy two (contract): the plain build, once every host runs deploy one";
      "run it again for deploy two";
      "Echo: the expand of a D21 split: its receivers' offers reopen under the new fingerprint and drain the old; Echo.Server's stay";
      (* the chooser's offer stays open under the old fingerprint *)
      "pool back: offers close: (none: its offers stay under the previous fingerprint until the contract)" ];
  refuse "no receivers-first ordering within one build" r [ "go before pools choosing it" ];
  (* deploy two: the same version, its expand recorded as done *)
  let pending = P.pending_after p.splits in
  Alcotest.(check int) "one pending" 1 (List.length pending);
  let back = P.pending_of_json (P.pending_json pending) in
  Alcotest.(check bool) "pending round trip" true (back = Some pending);
  let p2 = P.classify (input ~protocols ~pending
                         [ build ~old:(manifest retry_expand_fns) (manifest retry_contract_fns) ]) in
  (match p2.splits with
   | [ sp ] -> Alcotest.(check bool) "this is the contract" true (sp.sp_phase = `Contract)
   | l -> Alcotest.failf "expected one split, got %d" (List.length l));
  Alcotest.(check (list string)) "the contract is the plain build" [] (P.expand_flags p2.splits);
  Alcotest.(check (list string)) "nothing pending after it" [] (List.map (fun pe -> pe.P.pe_protocol) (P.pending_after p2.splits));
  check_mech "the chooser's pool re-offers" (mech p2 "back") (function P.Hot_drain [ "Echo" ] -> true | _ -> false);
  expect "render contract" (P.render p2)
    [ "deploy one (expand), done"; "deploy two (contract) <- this deploy";
      "Echo: the contract of a D21 split: Echo.Server's offers reopen under the new fingerprint";
      Printf.sprintf "Echo.Server moves to fingerprint %s and may choose `retry`" (short8 new_p);
      "pool back: offers close: Echo.Server" ];
  (* a pending expand for another version is stale: plan the expand again *)
  let stale = [ { (List.hd pending) with P.pe_fingerprint = "0123456789abcdef" } ] in
  let p3 = P.classify (input ~protocols ~pending:stale [ build ~old:(manifest base_fns) (manifest retry_expand_fns) ]) in
  Alcotest.(check (list string)) "expand again" [ "--protocol-expand Echo:retry" ] (P.expand_flags p3.splits);
  expect "stale pending" (P.render p3) [ "note: Echo's pending contract (deploy two, for `retry` at fingerprint 01234567) no longer applies" ]

let test_choice_added_order_across_builds () =
  (* front is isolated: its own build receives; back (shared) chooses. No
     split; the receiving pool goes first. *)
  let text = replace ~sub:"[pool.front]\n" ~by:"[pool.front]\nisolate = true\n" topology_text in
  let t = topo ~text () in
  let old_p = proto_named "Echo" retry_v1 and new_p = proto_named "Echo" retry_v2 in
  let shared_new = manifest (replace_fn "Echo_Msg.fingerprint" "fp2" (replace_fn "Back.serve" "b2" base_fns)) in
  let front_new = manifest (replace_fn "Echo_Msg.fingerprint" "fp2" (replace_fn "Echo_Client.send_Ask" "c2" base_fns)) in
  let p = P.classify (input ~old_t:(Some t) ~new_t:t ~protocols:[ ("Echo", Some old_p, Some new_p) ]
                        [ build ~pools:[ "back" ] ~old:(manifest base_fns) shared_new;
                          build ~name:"front" ~pools:[ "front" ] ~old:(manifest base_fns) front_new ]) in
  Alcotest.(check int) "no split" 0 (List.length p.splits);
  Alcotest.(check (list string)) "no expand flags" [] (P.expand_flags p.splits);
  (match p.verdict with
   | Protocol_split.One d -> Alcotest.(check (list string)) "receivers' build first" [ "front"; "shared" ] d.d_builds
   | v -> Alcotest.failf "expected one deploy:\n%s" (Protocol_split.render v));
  Alcotest.(check (list string)) "receivers first" [ "front"; "back" ] (List.map (fun (pp : P.pool_plan) -> pp.pp_pool) p.pools);
  expect "render" (P.render p) [ "3. Order and splits\n  1. pool front"; "pools receiving it (Echo.Client) go before pools choosing it" ];
  refuse "render" (P.render p) [ "SPLIT (D21)" ]

let unlabelled_v1 = {|mod App do
  protocol Echo do
    Client -> Server : Int
    choose by Server:
      ok -> Server -> Client : Int
    end
    Server -> Client : Int
  end
end
|}

let unlabelled_v2 = {|mod App do
  protocol Echo do
    Client -> Server : Int
    choose by Server:
      ok -> Server -> Client : Int
      more -> Server -> Client : Int
        Server -> Client : Int
    end
    Server -> Client : Int
  end
end
|}

(** A branch whose unlabelled message renumbers a later one is not rule one
    (the wire tag moved): breaking, the moved tag named, a label suggested,
    and no split. *)
let test_renumbered_wire_tags () =
  let old_p = proto_named "Echo" unlabelled_v1 and new_p = proto_named "Echo" unlabelled_v2 in
  (match P.classify_proto (Some old_p) (Some new_p) with
   | P.Breaking why -> expect "why" why [ "Msg_Server_Client_1 is now Msg_Server_Client_2"; "Label them" ]
   | _ -> Alcotest.fail "a renumbering branch is breaking");
  let p = P.classify (input ~protocols:[ ("Echo", Some old_p, Some new_p) ]
                        [ build ~old:(manifest base_fns) (manifest (replace_fn "Echo_Msg.fingerprint" "fp2" base_fns)) ]) in
  Alcotest.(check int) "no split" 0 (List.length p.splits);
  expect "render" (P.render p)
    [ "5. What may be lost\n  protocol Echo: unlabelled messages change their wire tags (Msg_Server_Client_1 is now Msg_Server_Client_2)";
      "no session forms between its old and new fingerprints"; "every node offers both fingerprints" ]

let test_protocol_structure () =
  Alcotest.(check bool) "same" true (P.classify_proto (Some echo) (Some echo) = P.Same);
  Alcotest.(check bool) "added" true (P.classify_proto None (Some echo) = P.Added);
  Alcotest.(check bool) "removed" true (P.classify_proto (Some echo) None = P.Removed);
  (match P.classify_proto (Some echo) (Some (proto_named "Echo" echo_v2_breaking)) with
   | P.Breaking _ -> () | _ -> Alcotest.fail "a payload change is breaking");
  (* removing a branch is not rule one *)
  (match P.classify_proto (Some (proto_named "Echo" retry_v2)) (Some (proto_named "Echo" retry_v1)) with
   | P.Breaking _ -> () | _ -> Alcotest.fail "a removed branch is breaking");
  (* a branch added inside a loop *)
  let in_loop v = Printf.sprintf "mod App do\n  protocol L do\n    loop do\n      a: A -> B : Int\n      choose by B:\n        x -> B -> A : Int\n%s      end\n    end\n  end\nend\n" v in
  match P.classify_proto (Some (proto_named "L" (in_loop ""))) (Some (proto_named "L" (in_loop "        y -> B -> A : Int\n"))) with
  | P.Choice_added ca -> Alcotest.(check string) "label inside a loop" "y" ca.ca_label
  | _ -> Alcotest.fail "a branch added inside a loop is Choice_added"

let test_hook_changed_restart () =
  let nw = manifest (replace_fn "Back.start" "h9" (replace_fn "Back.helper" "x2" base_fns)) in
  let p = P.classify (input [ build ~old:(manifest base_fns) nw ]) in
  check_mech "back restarts" (mech p "back") is_restart;
  check_mech "front is hot-patched" (mech p "front") (fun m -> m = P.Hot);
  expect "render" (P.render p) [ "hook: App.Back.start (pool back) changed"; "hook App.Back.start changed (hooks run once, at start)" ]

let test_placement () =
  let new_t = topo ~text:(replace ~sub:"capacity = 8" ~by:"capacity = 2" topology_text) () in
  let p = P.classify (input ~new_t [ build ~old:(manifest base_fns) (manifest base_fns) ]) in
  check_mech "capacity only: a push" (mech p "back") (fun m -> m = P.Placement);
  expect "render" (P.render p) [ "placement: Echo.Server: capacity 8 -> 2"; "topology push only" ];
  let new_t = topo ~text:(replace ~sub:{|labels = ["x"]|} ~by:{|labels = ["x", "y"]|} topology_text) () in
  let p = P.classify (input ~new_t [ build ~old:(manifest base_fns) (manifest base_fns) ]) in
  check_mech "labels: restart" (mech p "back") is_restart;
  check_mech "front untouched" (mech p "front") (fun m -> m = P.Nothing)

let test_derived_caps_widening () =
  let new_derived = [ ("back", ([ "IO.Console"; "IO.FileWrite" ], [])); ("front", ([ "IO.Console" ], [ "Echo.Client" ])) ] in
  let b = build ~old:(manifest base_fns) (manifest (replace_fn "Back.helper" "x2" base_fns)) in
  let p = P.classify (input ~new_derived:(Some new_derived) [ b ]) in
  check_mech "ungranted widening" (mech p "back") is_blocked;
  expect "render" (P.render p) [ "back derived caps (D26) widens to IO.FileWrite: needs --grant-cap IO.FileWrite";
                                 "pool back: caps IO.Console, IO.FileWrite  [changed]" ];
  let p = P.classify (input ~new_derived:(Some new_derived) ~grant:[ "IO.FileWrite" ] [ b ]) in
  check_mech "granted" (mech p "back") (fun m -> m = P.Hot);
  expect "render" (P.render p) [ "granted by --grant-cap" ]

let test_role_closure_widening () =
  let role caps = { Cmd_deploy_hot.role_name = "Echo.Server"; role_caps = caps; role_chains = [] } in
  let old = manifest ~roles:[ role [ "IO.Console" ] ] base_fns in
  let nw = manifest ~roles:[ role [ "IO.Console"; "IO.FileWrite" ] ] (replace_fn "Back.helper" "x2" base_fns) in
  let p = P.classify (input [ build ~old nw ]) in
  check_mech "role widened" (mech p "back") is_blocked;
  expect "render" (P.render p) [ "role Echo.Server's closure widens to IO.FileWrite" ]

let test_runtime_identity_restart () =
  let p = P.classify (input [ build ~old:(manifest base_fns) ~new_runtime:(Some "rt2") (manifest base_fns) ]) in
  check_mech "C runtime changed" (mech p "back") is_restart;
  expect "render" (P.render p) [ "base image of build shared: C runtime rt1 -> rt2" ];
  let p = P.classify (input [ build ~old:(manifest base_fns) (manifest ~abi:"march-hcr-v3;triple=aarch64-unknown-linux-gnu;ptr=8" base_fns) ]) in
  check_mech "ABI changed" (mech p "front") is_restart;
  let p = P.classify (input [ build ~old:(manifest base_fns) (manifest ~target:"linux/amd64" base_fns) ]) in
  expect "target" (P.render p) [ "target linux/arm64 -> linux/amd64" ]

let test_compaction () =
  let b = build ~old:(manifest base_fns) (manifest base_fns) in
  let p = P.classify (input ~compact:true [ b ]) in
  check_mech "--compact" (mech p "back") is_restart;
  expect "render" (P.render p) [ "compaction: --compact; the base image is rebuilt from the current version" ];
  let live n = [ { P.l_node = "back-b1"; l_pool = "back"; l_up = true; l_running = 0; l_offers = []; l_stack = Some n; l_slots = None } ] in
  let p = P.classify (input ~live:(live 12) ~compact_after:10 [ b ]) in
  check_mech "above compact_after" (mech p "back") is_restart;
  expect "render" (P.render p) [ "a persisted patch stack of 12 entries is above compact_after = 10" ];
  let p = P.classify (input ~live:(live 3) ~compact_after:10 [ b ]) in
  check_mech "below compact_after" (mech p "back") (fun m -> m = P.Nothing)

let usage = { Cmd_deploy_hot.base = 412; added = 37; max = 1048164; slot_bytes = 736; images = 90 }

let test_slot_usage () =
  let line = "SLOTS base:412 added:37 max:1048164 slot_bytes:736 images:90" in
  Alcotest.(check bool) "parse" true (Cmd_deploy_hot.parse_slots line = Some usage);
  Alcotest.(check bool) "older server" true (Cmd_deploy_hot.parse_slots "ERR unknown_command" = None);
  Alcotest.(check string) "render" "Slots: 412 base, 37 added; 90 patch images mapped"
    (Cmd_deploy_hot.render_slot_usage usage);
  Alcotest.(check bool) "not nearly full" false (Cmd_deploy_hot.slots_nearly_full usage);
  Alcotest.(check bool) "nearly full" true
    (Cmd_deploy_hot.slots_nearly_full { usage with added = 950000 });
  (* A node reporting no table (max 0, nothing added) is not full: 0 >= 0
     must not trigger a compaction. *)
  Alcotest.(check bool) "max 0: not nearly full" false
    (Cmd_deploy_hot.slots_nearly_full { usage with added = 0; max = 0 })

let test_nearly_full_compacts () =
  let b = build ~old:(manifest base_fns) (manifest base_fns) in
  let live s = [ { P.l_node = "back-b1"; l_pool = "back"; l_up = true; l_running = 0; l_offers = []; l_stack = None; l_slots = s } ] in
  let p = P.classify (input ~live:(live (Some { usage with added = 950000 })) [ b ]) in
  check_mech "nearly full" (mech p "back") is_restart;
  expect "render" (P.render p) [ "the slot table is nearly full" ];
  let p = P.classify (input ~live:(live (Some usage)) [ b ]) in
  check_mech "roomy" (mech p "back") (fun m -> m = P.Nothing)

(* ── many inputs, both versions ────────────────────────────────────────── *)

(** A protocol of random steps, and the next version of it: changed in none,
    one or two places. *)
let random_versions st : E.version * E.version =
  let int n = Random.State.int st n in
  let pick xs = List.nth xs (int (List.length xs)) in
  let roles = [ "Client"; "Server"; "Third" ] in
  let fresh = ref 0 in
  let msg () =
    incr fresh;
    let f = pick roles in
    let t = pick (List.filter (( <> ) f) roles) in
    E.WMsg (f, t, (if int 3 = 0 then Printf.sprintf "Msg_%s_%s_%d" f t !fresh else Printf.sprintf "M%d" !fresh), pick [ "Int"; "String" ]) in
  let rec step depth =
    match if depth = 0 then 0 else int 7 with
    | 0 | 1 | 2 -> msg ()
    | 3 -> E.WLoop (steps (depth - 1))
    | 4 -> E.WCrashOr (msg (), steps (depth - 1))
    | 5 -> if int 2 = 0 then E.WStop else msg ()
    | _ -> choice depth
  and choice depth = E.WChoice (pick roles, List.map (fun l -> (l, steps (depth - 1))) (List.filter (fun _ -> int 3 > 0) [ "ok"; "fail"; "more" ]))
  and steps depth = List.init (1 + int 2) (fun _ -> step depth) in
  (* At the [n]th place met, a change. *)
  let at = ref 0 in
  let hit () = decr at; !at = 0 in
  let rec edit_all ws = List.concat_map edit ws
  and edit w =
    if hit () && int 2 = 0 then pick [ [ msg (); w ]; []; [ msg () ] ]
    else match w with
      | E.WMsg (f, t, c, k) -> if hit () then [ E.WMsg (f, t, c ^ "x", k) ] else [ w ]
      | E.WLoop ws -> [ E.WLoop (edit_all ws) ]
      | E.WCrashOr (m, c) -> [ E.WCrashOr (m, edit_all c) ]
      | E.WStop -> [ w ]
      | E.WChoice (by, bs) ->
        let bs = List.map (fun (l, arm) -> (l, edit_all arm)) bs in
        let extra = if int 2 = 0 then [ (pick [ "new"; "new"; "new"; "crash"; "ok" ], steps 1) ] else [] in
        let extra = List.filter (fun (l, _) -> not (List.mem_assoc l bs)) extra in
        [ E.WChoice (by, if int 2 = 0 then extra @ bs else bs @ extra) ] in
  let old_steps = if int 3 = 0 then steps 2 else choice 2 :: steps 1 in
  at := 1 + int 12;
  let new_steps = edit_all old_steps in
  let print steps = Digest.to_hex (Digest.string (Yojson.Safe.to_string (`List (List.map E.wstep_to_json steps)))) in
  let version roles steps = { E.v_proto = "Echo"; v_fingerprint = print steps; v_roles = roles; v_steps = steps } in
  let n = version (if int 25 = 0 then List.tl roles else roles) new_steps in
  (* A fingerprint can change when nothing on the wire does. *)
  (version roles old_steps, if int 20 = 0 then { n with v_fingerprint = "other" } else n)

(** A plan's input put together at random from parts that each matter to some
    rule: slots and callers, changed hashes, actors, protocols, topologies,
    capabilities, nodes. *)
let random_input st : P.input =
  let pick xs = List.nth xs (Random.State.int st (List.length xs)) in
  let some_of n xs = List.filter (fun _ -> Random.State.int st n = 0) xs in
  let maybe n f = if Random.State.int st n = 0 then Some (f ()) else None in
  let usually n f = if Random.State.int st n = 0 then None else Some (f ()) in
  (* Two in three change little: with a change of every kind at once, almost
     every pool is restarted or blocked. *)
  let calm = Random.State.int st 3 > 0 in
  let often n f = if calm then Some (f ()) else usually n f in
  let caps = [ "IO.Console"; "IO.FileRead"; "IO.FileWrite"; "IO.FileSystem"; "IO.NetConnect"; "LibC" ] in
  let pool_names = [ "Back.start"; "Front.start"; "Back.serve"; "Back.helper"; "$lam1$apply"; "Echo_Msg.fingerprint"; "extra"; "orphan";
                     "App.Deep.Echo_Msg.fingerprint"; "counter_migrate_state"; "App.Deep.ledger_migrate_state"; "tick"; "f1"; "f2"; "f3" ] in
  let fns = List.map (fun n -> (n, some_of 5 pool_names)) (List.filter (fun _ -> Random.State.int st 8 > 0) pool_names) in
  let legacy = Random.State.int st 8 = 0 in
  let many = if Random.State.int st 6 = 0 then List.init (250 + Random.State.int st 12) (Printf.sprintf "many%d") else [] in
  let slots_of () = if Random.State.int st 6 = 0 then None else Some (many @ some_of 2 pool_names) in
  let change = pick [ 0; 1; 4 ] in
  let closures = List.map (fun r -> (r, some_of 2 caps)) [ "Echo.Server"; "Echo.Client" ] in
  let stdlib = pick [ None; Some "0123456789abcdef" ] in
  let mk ~is_new () =
    let touched () = is_new && change > 0 && Random.State.int st (5 - change) = 0 in
    let gone () = (not calm) && Random.State.int st 20 = 0 in
    let f (n, callers) =
      { (fm ~sig_:(if touched () then pick [ "s"; "t"; "" ] else "s") ~caps:(some_of 6 caps) n (if touched () then "h2" else "h1")) with
        Cmd_deploy_hot.fn_callers = callers; fn_has_caps = not legacy } in
    let f x = let f = f x in if legacy then { f with Cmd_deploy_hot.fn_caps = [] } else f in
    let m = manifest
        ~target:(if (not calm) && Random.State.int st 25 = 0 then "linux/amd64" else "linux/arm64")
        ~abi:(if (not calm) && Random.State.int st 25 = 0 then "march-hcr-v3;ptr=8" else abi_arm)
        ~roles:(List.map (fun (r, cs) -> { Cmd_deploy_hot.role_name = r; role_caps = (if calm then cs else some_of 2 caps); role_chains = [] })
                  (if calm then closures else some_of 2 closures))
        (List.filter_map (fun x -> if gone () then None else Some (f x)) fns
         @ List.map (fun n -> fm n (if is_new then "h2" else "h1")) many) in
    { m with Cmd_deploy_hot.slots = slots_of ();
             target = often 20 (fun () -> Option.get m.target); hcr_abi = often 20 (fun () -> Option.get m.hcr_abi);
             module_prefix = pick [ Some "App"; None; Some "App.Deep"; Some "Other" ];
             stdlib_hash = if calm then stdlib else pick [ None; Some "0123456789abcdef"; Some "0123456789abcdef"; (if Random.State.int st 4 = 0 then Some "fedcba9876543210" else None) ] }
  in
  let msgs () = some_of 2 [ ctor "Inc" [ "Int" ]; ctor "Inc2" [ pick [ "Int"; "String" ] ]; { (ctor "Get" []) with refines = [ Some "p0 > 0"; None ] } ] in
  let schemas () =
    List.map (fun a ->
        let handlers = usually 6 msgs in
        (a, { (schema ~compat:(pick [ "full"; "forward"; "any" ]) ?handlers ?migrate_msg_from:(maybe 2 msgs)
                 (some_of 2 [ ("count", pick [ "Int"; "Int"; "Float" ]); ("hist", "List(Int)"); ("name", "String") ])) with
              Schema_diff.not_derived = pick [ None; Some "it removes count"; Some "it removes count (a list)"; Some "no init" ] }))
      (some_of 2 [ "Counter"; "App.Ledger"; "other" ]) in
  let same = calm || Random.State.bool st in
  let build name pools =
    let old = often 8 (mk ~is_new:false) in
    let old_schemas = schemas () in
    let old_schemas = if old = None then [] else old_schemas in
    { P.b_name = name; b_pools = pools; b_old = old; b_new = mk ~is_new:true (); b_old_schemas = old_schemas;
      b_new_schemas =
        (if calm && Random.State.int st 3 = 0 then
           List.map (fun (a, (s : Schema_diff.actor_schema)) ->
               (* Counter gets a field, or loses a message and converts the old
                  ones, perhaps with a refinement the running version lacks. *)
               if a <> "Counter" then (a, s)
               else match s.handlers with
                 | Some (_ :: rest as old) when Random.State.bool st ->
                   let refined = List.map (fun (c : Schema_diff.ctor) -> { c with refines = [ Some "p0 > 1" ] }) old in
                   (a, { s with handlers = Some rest; migrate_msg_from = Some (pick [ old; refined ]) })
                 | _ -> (a, { s with state_fields = { name = "fresh"; ty = "Int"; refine = None } :: s.state_fields }))
             old_schemas
         else if same then old_schemas else schemas ());
      b_old_runtime = if calm then Some "rt1" else pick [ Some "rt1"; Some "rt1"; Some "rt1"; Some "0123456789abcdef"; None ];
      b_new_runtime = Some "rt1"; b_slots = (if calm then None else usually 3 (fun () -> many @ some_of 2 (List.map fst fns))) } in
  let base =
    pick [ topology_text; topology_text;
           replace ~sub:"[pool.front]\n" ~by:"[pool.front]\nisolate = true\n" topology_text;
           replace ~sub:"capacity = 8" ~by:"place = { on = \"x\", count = 2 }" topology_text ^ "\n[drain]\nsoft_ms = 10\n";
           replace ~sub:"labels = [\"x\"]" ~by:"labels = [\"x\", \"y\"]" topology_text;
           replace ~sub:"initiates = [\"Echo.Client\"]" ~by:"caps = [\"IO.Console\"]" topology_text ^ "\n[drain]\nhard_ms = 99\n" ] in
  let other = if Random.State.int st 3 > 0 then base else if calm then replace ~sub:"capacity = 8" ~by:"capacity = 9" base else
      pick [ topology_text; replace ~sub:"[pool.front]" ~by:"[pool.web]" base; replace ~sub:"App.Back.serve" ~by:"App.Back.helper" base;
             replace ~sub:"capacity = 8" ~by:"capacity = 9" base; replace ~sub:"serves = [\"Echo.Server\"]\n" ~by:"" base ] in
  let new_t = topo ~text:base () in
  let builds =
    let (alone, shared) = List.partition (fun (p : Topology.pool) -> p.isolate) new_t.pools in
    List.map (fun (p : Topology.pool) -> build p.pool_name [ p.pool_name ]) alone
    @ (if Random.State.int st 20 = 0 then [] else [ build "shared" (List.map (fun (p : Topology.pool) -> p.pool_name) shared) ]) in
  let versions = List.map (proto_named "Echo") [ echo_v1; echo_v2_breaking; retry_v1; retry_v2; unlabelled_v1; unlabelled_v2 ] in
  let pair () = match Random.State.int st 3 with
    | 0 -> (List.nth versions 2, List.nth versions 3)
    | 1 -> random_versions st
    | _ ->
      let a = pick versions in (a, if Random.State.bool st then a else pick versions) in
  let (o, n) = pair () in
  let ca_pending = { P.pe_protocol = "Echo"; pe_label = "retry"; pe_fingerprint = pick [ n.v_fingerprint; "0123456789" ]; pe_builds = [ "shared" ] } in
  let derived () = List.map (fun p -> (p, (some_of 2 caps, pick [ []; [ "Echo.Client" ] ]))) (some_of 8 [ "gone" ] @ [ "back"; "front" ]) in
  let old_derived = usually 5 derived in
  let live = List.map (fun (node, pool) ->
      { P.l_node = node; l_pool = pool; l_up = true; l_running = pick [ 0; 3 ]; l_offers = []; l_stack = pick [ None; Some 2; Some 12 ];
        l_slots = maybe 3 (fun () -> { Cmd_deploy_hot.base = 4; added = pick [ 1; 89; 90 ]; max = pick [ 0; 100 ]; slot_bytes = 8; images = pick [ 1; 2 ] }) })
      (some_of 2 [ ("back-b1", "back"); ("back-b2", "back"); ("front-f1", "front") ]) in
  { P.i_env = pick [ None; Some "prod" ]; i_old_topology = often 8 (fun () -> topo ~text:other ()); i_new_topology = new_t; i_builds = builds;
    (* forge lists a protocol that one side has at least *)
    i_protocols = if calm && Random.State.bool st then [ ("Echo", Some o, Some o) ] else pick [ []; [ ("Echo", None, Some n) ]; [ ("Echo", Some o, None) ]; [ ("Echo", Some o, Some n) ]; [ ("Echo", Some o, Some n) ];
                         [ ("Echo", Some o, Some n) ]; [ ("Echo", Some o, Some n) ] ];
    i_pending = some_of 3 [ ca_pending ]; i_old_derived = old_derived;
    i_new_derived = (if calm || Random.State.bool st then old_derived else usually 6 derived);
    i_grant_caps = some_of 4 caps; i_live = live; i_compact = (not calm && Random.State.int st 12 = 0); i_compact_after = (if calm then None else maybe 2 (fun () -> 10));
    i_new_slots = Random.State.int st 4 > 0 }

let test_random_inputs_agree () =
  let st = Random.State.make [| 20270101 |] in
  let seen = Hashtbl.create 8 in
  for _ = 1 to 600 do
    let p = P.classify (random_input st) in
    List.iter (fun (pp : P.pool_plan) -> Hashtbl.add seen (P.mechanism_text pp.pp_mechanism) ()) p.pools
  done;
  (* The inputs reach every kind of answer, or agreement says little. *)
  List.iter (fun m ->
      let n = List.length (Hashtbl.find_all seen m) in
      Printf.printf "%s: %d\n" m n;
      if n < 10 then Alcotest.failf "only %d random pools got %S" n m)
    [ "nothing to do"; "topology push only"; "hot patch"; "hot patch + migration"; "hot patch + protocol drain"; "restart"; "BLOCKED" ]

(** A file it cannot read: nothing is printed, and forge's OCaml code answers. *)
let test_unreadable_is_left_to_ocaml () =
  let i = input [ build ~old:(manifest base_fns) (manifest base_fns) ] in
  List.iter (fun (what, file, text) ->
      let (status, out) = March_side.run ~spoil:(fun dir -> March_side.write (Filename.concat dir file) text) i in
      Alcotest.(check int) what 3 status;
      Alcotest.(check string) (what ^ ": nothing printed") "" out)
    [ ("the question is not JSON", "ask.json", "{"); ("a schema of another shape", "now/shared.so.schemas.json", {|{"Counter": {"state_fields": 1}}|});
      ("no manifest", "now/shared.so.hcr_manifest", "Back.start h1 s\n"); ("a topology of another version", "topology.json", {|{"version": 2}|}) ]

let test_six_blocks () =
  let p = P.classify (input [ build ~old:(manifest base_fns) (manifest (replace_fn "Back.helper" "x2" base_fns)) ]) in
  let r = P.render p in
  let headers = [ "1. What changed"; "2. Mechanism and why"; "3. Order and splits"; "4. Drains"; "5. What may be lost";
                  "6. Authority and derived values" ] in
  let positions = List.map (fun h ->
      let n = String.length r and k = String.length h in
      let rec find i = if i + k > n then Alcotest.failf "no %S in:\n%s" h r else if String.sub r i k = h then i else find (i + 1) in
      find 0) headers in
  Alcotest.(check bool) "in order" true (List.sort compare positions = positions)

(* ── the cluster backend (step 12a) ─────────────────────────────────── *)

(** A plan's pools become segments in plan order: consecutive hot pools share
    a release, a restart closes the release before it and runs over ssh, the
    topology rides in the last release. *)
let test_cluster_segments () =
  let p = P.classify (input [ build ~old:(manifest base_fns) (manifest (replace_fn "Back.helper" "x2" base_fns)) ]) in
  let pp name m push = { (mech p "back") with P.pp_pool = name; pp_mechanism = m; pp_push = push } in
  let show segs =
    String.concat " | " (List.map (function
        | Cmd_deploy.Release { pools; topology } ->
          "release[" ^ String.concat "," (List.map (fun (x : P.pool_plan) -> x.pp_pool) pools) ^ "]" ^ (if topology then "+topology" else "")
        | Cmd_deploy.Process (x, _) -> "ssh:" ^ x.pp_pool) segs)
  in
  let seg pools = show (Cmd_deploy.segments { p with P.pools }) in
  Alcotest.(check string) "hot, restart, hot, push"
    "release[a] | ssh:b | release[c,d]+topology"
    (seg [ pp "a" P.Hot false; pp "b" (P.Restart [ "why" ]) false; pp "c" (P.Hot_drain [ "Echo" ]) true;
           pp "d" (P.Hot_migrate [ "Tally" ]) false ]);
  Alcotest.(check string) "a restart last, then the topology on its own"
    "ssh:a | release[]+topology" (seg [ pp "a" (P.Restart [ "why" ]) true ]);
  Alcotest.(check string) "nothing to do" "" (seg [ pp "a" P.Nothing false; pp "b" (P.Blocked [ "x" ]) false ]);
  Alcotest.(check string) "a placement push alone" "release[]+topology" (seg [ pp "a" P.Placement true ])

(** A first deploy whose restarts succeed and whose release then halts
    records the restarted build (2026-10-05 lab finding): the retry's plan
    sees it deployed and only sends the release again, instead of planning a
    first deploy and restarting every node a second time. *)
let test_cluster_halted_release_records_restarts () =
  let dir = Filename.temp_dir "deploy_resume_" "" in
  let deploy = Filename.concat dir "deploy" in
  let mpath = Filename.concat dir "patch.so.hcr_manifest" in
  Out_channel.with_open_bin mpath (fun oc ->
      Printf.fprintf oc "# march-hcr-manifest v2\n# cas_hash c\n# target linux/arm64\n# hcr_abi %s\n# module_prefix App\n%s"
        abi_arm (String.concat "" (List.map (fun (f : Cmd_deploy_hot.fn_manifest) ->
            Printf.sprintf "%s %s %s caps=\n" f.fn_name f.fn_impl_hash f.fn_sig_hash) base_fns)));
  let parse path = match Cmd_deploy_hot.parse_manifest path with
    | Ok m -> m | Error e -> Alcotest.failf "manifest %s: %s" path e in
  let nw = parse mpath in
  let show segs =
    String.concat " | " (List.map (function
        | Cmd_deploy.Release { pools; topology } ->
          "release[" ^ String.concat "," (List.map (fun (x : P.pool_plan) -> x.pp_pool) pools) ^ "]" ^ (if topology then "+topology" else "")
        | Cmd_deploy.Process (x, _) -> "ssh:" ^ x.pp_pool) segs)
  in
  let first = Cmd_deploy.segments (P.classify (input ~old_t:None [ build nw ])) in
  Alcotest.(check string) "the first deploy" "ssh:back | ssh:front | release[]+topology" (show first);
  let artifacts = [ { Cmd_deploy.a_build = "shared"; a_target = "linux/arm64"; a_so = Filename.concat dir "patch.so";
                      a_manifest = nw; a_manifest_path = mpath; a_schemas = Filename.concat dir "none.schemas.json" } ] in
  let settled = ref [] in
  let r =
    Cmd_deploy.run_segments first
      ~step:(fun _ _ -> function Cmd_deploy.Process _ -> Ok () | Cmd_deploy.Release _ -> Error "the release halted")
      ~settle:(fun builds ->
          settled := !settled @ [ builds ];
          Cmd_deploy.record_builds ~dir:deploy ~artifacts ~restarted:[ "shared" ] builds)
  in
  (match r with
   | Error m -> expect "the deploy fails on the release" m [ "the release halted"; "(3 of 3; this was the last part)" ]
   | Ok () -> Alcotest.fail "a halted release passed");
  (* Both pools run build shared: it is deployed once the second restart is done, not before. *)
  Alcotest.(check (list (list string))) "settled after the restarts" [ [ "shared" ] ] !settled;
  Alcotest.(check bool) "its base image is recorded" true (Sys.file_exists (Filename.concat deploy "shared.base.json"));
  let old = parse (Filename.concat deploy "shared.hcr_manifest") in
  let retry = P.classify (input ~old_t:None [ build ~old nw ]) in
  Alcotest.(check string) "the retry only sends the release" "release[]+topology" (show (Cmd_deploy.segments retry))

(** Following a release through a leader change: every candidate answering
    [ERR no_leader] for a while (longer than the old 30-poll allowance) is a
    handover, not a failure; a candidate that never answers again still
    ends the follow, after [leader_wait_s]. A fake clock: no sleeping. *)
let test_cluster_follow_rides_out_leader_change () =
  let clock = ref 0. in
  let sleep s = clock := !clock +. s and now () = !clock in
  let st ~leader state =
    { Cluster_deploy.head_seq = 7; head_digest = "d"; state; leader; decision = "step 1: " ^ state; nodes = []; notes = [] } in
  let script =
    ref ([ Ok (st ~leader:"work-lab-3" "running") ]
         @ List.init 60 (fun i -> Error (if i = 0 then "connection closed; ERR no_leader" else "ERR no_leader; ERR no_leader"))
         @ [ Ok (st ~leader:"work-lab-1" "running"); Ok (st ~leader:"work-lab-1" "complete") ]) in
  let poll () = match !script with
    | x :: rest -> script := rest; x
    | [] -> Alcotest.fail "polled past the end of the script" in
  (match Cluster_deploy.follow ~poll ~sleep ~now [] ~seq:7 ~timeout_s:1800. with
   | Ok report -> expect "the report" report [ "leader work-lab-1: complete" ]
   | Error m -> Alcotest.failf "gave up on a leader change: %s" m);
  clock := 0.;
  (match Cluster_deploy.follow ~poll:(fun () -> Error "ERR no_leader") ~sleep ~now [] ~seq:7 ~timeout_s:1800. with
   | Ok _ -> Alcotest.fail "no leader at all, and the follow succeeded"
   | Error m ->
     expect "bounded" m [ "ERR no_leader"; "no leader for 120 s" ];
     if !clock > 130. then Alcotest.failf "waited %.0f s for a leader, not about 120" !clock)

let test_cluster_backend_choice () =
  let with_control = { (topo ()) with Topology.control = Some { Topology.candidates = "ctl"; control_port = 7947 } } in
  let pick via t = match Cmd_deploy.choose_backend ~via t with Ok `Cluster -> "cluster" | Ok `Ssh -> "ssh" | Error _ -> "error" in
  Alcotest.(check (list string)) "auto follows [control]; ssh always; cluster needs [control]"
    [ "cluster"; "ssh"; "ssh"; "cluster"; "error" ]
    [ pick `Auto with_control; pick `Auto (topo ()); pick `Ssh with_control; pick `Cluster with_control; pick `Cluster (topo ()) ]

let test_cluster_endpoints () =
  let a = Cluster_deploy.address_of_ssh_target in
  Alcotest.(check (list string)) "ssh targets to addresses" [ "10.0.0.5"; "10.0.0.5"; "web-1"; "::1" ]
    [ a "deploy@10.0.0.5:22"; a "10.0.0.5"; a "root@web-1"; a "root@[::1]:22" ];
  let t = topo () in
  let t = { t with Topology.control = Some { Topology.candidates = "ctl"; control_port = 9000 }; pools = List.map (fun (p : Topology.pool) ->
      { p with Topology.hosts = [ { Topology.host = "root@c1"; labels = [ "ctl" ] }; { Topology.host = "root@w1"; labels = [] } ] })
      t.Topology.pools } in
  (match Cluster_deploy.endpoints_of_topology t with
   | Ok eps -> Alcotest.(check (list string)) "the labelled hosts, at the control port" [ "c1:9000" ]
                 (List.map Cluster_deploy.show_endpoint eps)
   | Error m -> Alcotest.fail m);
  (match Cluster_deploy.endpoints_of_topology ~override:"127.0.0.1:1,127.0.0.1:2" t with
   | Ok eps -> Alcotest.(check int) "the override wins" 2 (List.length eps)
   | Error m -> Alcotest.fail m);
  Alcotest.(check bool) "a bad override is an error" true
    (Result.is_error (Cluster_deploy.endpoints_of_topology ~override:"nope" t))

(** The recorder's baseline keeps only the nodes' slots (and the headers); a
    manifest none of whose functions is a slot, or unknown slots, is kept whole. *)
let test_restrict_manifest () =
  let dir = Filename.temp_dir "restrict_" "" in
  let path = Filename.concat dir "shared.hcr_manifest" in
  Out_channel.with_open_bin path (fun oc ->
      output_string oc "# march-hcr-manifest v2\n# cas_hash c\nServe.one i1 s1 caps=\nctl_status i2 s2 caps=\n$jp1$apply i3 s3 caps=\n");
  let read p = In_channel.with_open_bin p In_channel.input_all in
  let r = Cluster_deploy.restrict_manifest ~slots:[ "Serve.one"; "Other" ] ~dir path in
  Alcotest.(check bool) "a new file" true (r <> path);
  Alcotest.(check string) "headers and slots only" "# march-hcr-manifest v2\n# cas_hash c\nServe.one i1 s1 caps=\n" (read r);
  Alcotest.(check string) "no slots known: unchanged" path (Cluster_deploy.restrict_manifest ~slots:[] ~dir path);
  Alcotest.(check string) "no slot in it: unchanged" path (Cluster_deploy.restrict_manifest ~slots:[ "X" ] ~dir path)


(* ── D26 for [forge deploy hot] and [forge build]: Pool_caps ─────────────── *)

(** A throwaway topology project; [f root proj]. *)
let with_topology_project f =
  let root = Filename.temp_dir "pool_caps_" "" in
  Fun.protect ~finally:(fun () -> ignore (Sys.command (Printf.sprintf "rm -rf %s" (Filename.quote root))))
    (fun () ->
       let write path text = Out_channel.with_open_bin (Filename.concat root path) (fun oc -> output_string oc text) in
       write "forge.toml" "[package]\nname = \"app\"\nversion = \"0.1.0\"\ntype = \"app\"\n";
       Sys.mkdir (Filename.concat root "lib") 0o755;
       write "lib/app.march" "mod App do\n  mod Edge do\n    fn start() do () end\n  end\n  fn main() do () end\nend\n";
       write "topology.toml" "[pool.edge]\nstart = \"App.Edge.start\"\nhosts = [\"root@e1\"]\n";
       let proj = match Project.load_from_dir root with Ok p -> p | Error m -> Alcotest.fail m in
       f root proj)

let derived_v1 : P.derived = [ ("edge", ([ "IO.Console" ], [])); ("back", ([ "IO.NetConnect" ], [])) ]
let derived_wide : P.derived = [ ("edge", ([ "IO.Console"; "IO.FileWrite" ], [])); ("back", ([ "IO.NetConnect" ], [])) ]
let derived_narrow : P.derived = [ ("edge", ([], [])); ("back", ([ "IO.NetConnect" ], [])) ]

let derive_as d = fun (_ : Project.project) -> Ok d

(** Run [f] with stderr captured into a string. *)
let capture_stderr f =
  let tmp = Filename.temp_file "pool_caps_err" ".txt" in
  flush stderr;
  let saved = Unix.dup Unix.stderr in
  let fd = Unix.openfile tmp [ Unix.O_WRONLY; Unix.O_TRUNC ] 0o600 in
  Unix.dup2 fd Unix.stderr; Unix.close fd;
  let r = Fun.protect ~finally:(fun () -> flush stderr; Unix.dup2 saved Unix.stderr; Unix.close saved) f in
  let text = In_channel.with_open_bin tmp In_channel.input_all in
  Sys.remove tmp;
  (r, text)

let gate ?(grant = []) ?env ~d proj =
  capture_stderr (fun () -> Pool_caps.deploy_gate ~derive:(derive_as d) ~proj ~env ~grant_caps:grant ())

let test_pool_caps_widening_refused () =
  with_topology_project (fun root proj ->
      Pool_caps.record ~root None derived_v1;
      let (r, err) = gate ~d:derived_wide proj in
      (match r with
       | Ok _ -> Alcotest.fail "a widened pool deployed without --grant-cap"
       | Error m -> expect "error" m [ "pool capability widening" ]);
      expect "diagnostic" err [ "error: hot deploy would widen pool edge's derived capabilities (D26)";
                                "last deployed caps:    IO.Console";
                                "new version adds:      IO.FileWrite";
                                "forge deploy hot --grant-cap IO.FileWrite" ];
      refuse "diagnostic" err [ "pool back" ];
      Alcotest.(check bool) "the baseline is untouched" true (Pool_caps.read_baseline ~root None = Some derived_v1);
      (* an env's suggestion carries its --env *)
      Pool_caps.record ~root (Some "prod") derived_v1;
      let (_, err) = gate ~env:"prod" ~d:derived_wide proj in
      expect "env diagnostic" err [ "forge deploy hot --env prod --grant-cap IO.FileWrite"; "(env prod)" ])

let test_pool_caps_granted_recorded () =
  with_topology_project (fun root proj ->
      Pool_caps.record ~root None derived_v1;
      (* a broader grant covers it, by subsumption *)
      List.iter (fun g ->
          let (r, err) = gate ~grant:[ g ] ~d:derived_wide proj in
          match r with
          | Error m -> Alcotest.failf "--grant-cap %s refused: %s\n%s" g m err
          | Ok record ->
            Alcotest.(check bool) "not recorded before the deploy completes" true
              (Pool_caps.read_baseline ~root None = Some derived_v1);
            record ();
            Alcotest.(check bool) "recorded" true (Pool_caps.read_baseline ~root None = Some derived_wide);
            Pool_caps.record ~root None derived_v1)
        [ "IO.FileWrite"; "IO" ];
      (* a grant of something else is inert *)
      let (r, _) = gate ~grant:[ "IO.Process" ] ~d:derived_wide proj in
      Alcotest.(check bool) "an unrelated grant does not authorize it" true (Result.is_error r);
      let ws = Pool_caps.widenings ~prior:derived_v1 ~current:derived_wide ~grant_caps:[ "IO.FileWrite" ] in
      Alcotest.(check (list string)) "granted line"
        [ "  granted widening: pool edge gains IO.FileWrite (via --grant-cap IO.FileWrite)" ] (Pool_caps.granted_lines ws))

let test_pool_caps_narrow_unchanged_first () =
  with_topology_project (fun root proj ->
      (* first deploy: no baseline, permissive, recorded on completion *)
      (match gate ~d:derived_wide proj with
       | (Ok record, _) -> record ()
       | (Error m, _) -> Alcotest.failf "first deploy refused: %s" m);
      Alcotest.(check bool) "first deploy recorded" true (Pool_caps.read_baseline ~root None = Some derived_wide);
      (match gate ~d:derived_wide proj with
       | (Ok _, _) -> ()
       | (Error m, _) -> Alcotest.failf "unchanged refused: %s" m);
      (match gate ~d:derived_narrow proj with
       | (Ok record, _) -> record ()
       | (Error m, _) -> Alcotest.failf "narrowed refused: %s" m);
      Alcotest.(check bool) "narrowing recorded" true (Pool_caps.read_baseline ~root None = Some derived_narrow);
      (* the plan's file format: [forge deploy] and [forge deploy hot] share it *)
      Alcotest.(check bool) "same file as forge deploy's derived.json" true
        (Pool_caps.read_file (Filename.concat (Filename.concat (Filename.concat root ".forge") "deploy")
                                 (Filename.concat "default" "derived.json")) = Some derived_narrow);
      (* a baseline but no derivation: refuse rather than pass blind *)
      let (r, _) = capture_stderr (fun () ->
          Pool_caps.deploy_gate ~derive:(fun _ -> Error "no compiler") ~proj ~env:None ~grant_caps:[] ()) in
      Alcotest.(check bool) "fails closed" true (Result.is_error r))

let test_pool_caps_build_warning () =
  with_topology_project (fun root proj ->
      Alcotest.(check (list string)) "no deploy recorded: nothing to compare" []
        (Pool_caps.build_warnings ~derive:(derive_as derived_wide) ~proj ());
      Pool_caps.record ~root None derived_v1;
      Pool_caps.record ~root (Some "prod") derived_wide;
      Alcotest.(check (list string)) "warns against the default env only"
        [ "warning: pool edge's derived caps widen since the last deploy to the default environment: \
           adds IO.FileWrite; deploying it needs --grant-cap IO.FileWrite" ]
        (Pool_caps.build_warnings ~derive:(derive_as derived_wide) ~proj ());
      Alcotest.(check (list string)) "narrowed: silent" []
        (Pool_caps.build_warnings ~derive:(derive_as derived_narrow) ~proj ()))

(** The hook runs before anything is built: a refusing gate stops
    [forge deploy hot] even in a project with no [hot-reload] section. *)
let test_pool_gate_runs_before_build () =
  with_topology_project (fun root _ ->
      let cwd = Sys.getcwd () in
      Sys.chdir root;
      let r = Fun.protect ~finally:(fun () -> Sys.chdir cwd) (fun () ->
          let calls = ref [] in
          let pool_gate _ ~env = calls := env :: !calls; Error "pool gate said no" in
          let a = Cmd_deploy_hot.deploy ~pool_gate () in
          let b = Cmd_deploy_hot.deploy_env ~env:"prod" ~pool_gate () in
          (a, b, List.rev !calls)) in
      match r with
      | (Error a, Error b, calls) ->
        Alcotest.(check string) "deploy" "pool gate said no" a;
        Alcotest.(check string) "deploy_env" "pool gate said no" b;
        Alcotest.(check (list (option string))) "env passed" [ None; Some "prod" ] calls
      | _ -> Alcotest.fail "deploy went ahead past a refusing pool gate")

(** The pool gate and the later refusals of [forge deploy hot] do not mask
    each other: the gate passing (a granted widening) only RETURNS its
    recorder, and [deploy] calls it once every server has taken the patch.
    A refusal after the gate, at any later stage (here a missing
    [hot-reload] section; in a real deploy the borrow-mode refusal, which
    [run] turns into an [Error], or a failed server), leaves the recorded
    pool caps alone, so the next deploy still has to grant the widening. *)
let test_pool_gate_not_recorded_when_later_refused () =
  with_topology_project (fun root _ ->
      let cwd = Sys.getcwd () in
      Sys.chdir root;
      let r = Fun.protect ~finally:(fun () -> Sys.chdir cwd) (fun () ->
          let gated = ref 0 and recorded = ref 0 in
          let pool_gate _ ~env:_ =
            incr gated; Ok (fun () -> incr recorded) in
          let a = Cmd_deploy_hot.deploy ~grant_caps:[ "IO.FileWrite" ] ~pool_gate () in
          let b = Cmd_deploy_hot.deploy_env ~env:"prod" ~grant_caps:[ "IO.FileWrite" ]
              ~pool_gate () in
          (a, b, !gated, !recorded)) in
      match r with
      | (Error a, Error b, gated, recorded) ->
        Alcotest.(check int) "the gate ran for both" 2 gated;
        Alcotest.(check int) "a refused deploy records no pool caps" 0 recorded;
        Alcotest.(check bool) "the later refusal is the one reported (deploy)" false
          (contains a "pool");
        Alcotest.(check bool) "the later refusal is the one reported (deploy_env)" false
          (contains b "pool")
      | _ -> Alcotest.fail "a deploy with no [hot-reload] section went ahead")

let () =
  Alcotest.run "deploy-plan" [
    ("mechanism", [
        Alcotest.test_case "first deploy: restart everything" `Quick test_first_deploy;
        Alcotest.test_case "no change: nothing" `Quick test_nothing_changed;
        Alcotest.test_case "functions changed/added/removed: hot patch" `Quick test_hot_patch;
        Alcotest.test_case "a signature change is shown" `Quick test_signature_change_noted;
        Alcotest.test_case "changes the running base cannot swap restart" `Quick test_unslotted_changes;
        Alcotest.test_case "a changed slot the running base lacks: its callers carry it" `Quick test_unslotted_carriers;
        Alcotest.test_case "a stdlib change restarts (stdlib actors are not slots)" `Quick test_stdlib_change_restart;
        Alcotest.test_case "deploy hot refuses a stdlib change" `Quick test_deploy_hot_refuses_stdlib_change;
        Alcotest.test_case "state change: migrate_state, @compat, blocked" `Quick test_migration;
        Alcotest.test_case "message types: loss, migrate_msg, wrong old type" `Quick test_message_types;
        Alcotest.test_case "a breaking protocol change: hot patch + drain, live sessions" `Quick test_protocol_drain;
        Alcotest.test_case "fingerprint moved with no deploy baseline" `Quick test_fingerprint_moved_no_baseline;
        Alcotest.test_case "a changed hook restarts its pool only" `Quick test_hook_changed_restart;
        Alcotest.test_case "placement: push; labels: restart" `Quick test_placement;
        Alcotest.test_case "C runtime, ABI and target changes restart" `Quick test_runtime_identity_restart;
        Alcotest.test_case "compaction: --compact and compact_after" `Quick test_compaction;
        Alcotest.test_case "slot usage: parse, render, nearly full" `Quick test_slot_usage;
        Alcotest.test_case "a nearly full table plans a compaction" `Quick test_nearly_full_compacts;
      ]);
    ("new slots", [
        Alcotest.test_case "registers a new slot function" `Quick test_registers_new_slot;
        Alcotest.test_case "once registered it is an ordinary slot" `Quick test_registered_is_ordinary;
        Alcotest.test_case "--no-new-slots is today's behaviour" `Quick test_no_new_slots_is_today;
        Alcotest.test_case "a function that is not a slot is never registered" `Quick test_not_a_slot_never_registered;
        Alcotest.test_case "no prior manifest: only slot names are unreachable" `Quick test_no_prior_unreachable_is_slots_only;
        Alcotest.test_case "the not-registered note is capped" `Quick test_not_registered_note_is_capped;
        Alcotest.test_case "a slot the image does not declare is not registered" `Quick test_undeclared_not_registered;
        Alcotest.test_case "no ACTIVATE7, no registration" `Quick test_no_activate7_no_registration;
        Alcotest.test_case "so_declared_slots reads the stub's table" `Quick test_so_declared_slots;
        Alcotest.test_case "a new function's caps are a widening only when new to the batch" `Quick test_new_function_caps;
        Alcotest.test_case "renders slot_limit" `Quick test_renders_slot_limit;
        Alcotest.test_case "too many for one batch" `Quick test_too_many_for_one_batch;
      ]);
    ("protocols", [
        Alcotest.test_case "versions: same, added, removed, breaking, loops" `Quick test_protocol_structure;
        Alcotest.test_case "an added branch in a monolith: expand, then contract (D21)" `Quick test_choice_added_monolith_split;
        Alcotest.test_case "an added branch across builds: receivers first" `Quick test_choice_added_order_across_builds;
        Alcotest.test_case "renumbered unlabelled messages: breaking, named" `Quick test_renumbered_wire_tags;
      ]);
    ("authority", [
        Alcotest.test_case "derived caps widening needs --grant-cap (D26)" `Quick test_derived_caps_widening;
        Alcotest.test_case "a role closure widening blocks" `Quick test_role_closure_widening;
        Alcotest.test_case "deploy hot: a widened pool without --grant-cap is refused (D26)" `Quick test_pool_caps_widening_refused;
        Alcotest.test_case "deploy hot: --grant-cap authorizes and records (D26)" `Quick test_pool_caps_granted_recorded;
        Alcotest.test_case "deploy hot: first, unchanged, narrowed pass; no derivation fails closed" `Quick test_pool_caps_narrow_unchanged_first;
        Alcotest.test_case "forge build warns about a widened pool (D26)" `Quick test_pool_caps_build_warning;
        Alcotest.test_case "deploy hot runs the pool gate before building" `Quick test_pool_gate_runs_before_build;
        Alcotest.test_case "deploy hot: --target and --module-prefix reach the build" `Quick test_deploy_hot_cli_overrides;
        Alcotest.test_case "a granted widening is not recorded when a later stage refuses" `Quick test_pool_gate_not_recorded_when_later_refused;
      ]);
    ("render", [ Alcotest.test_case "the six blocks of 6.8, in order" `Quick test_six_blocks ]);
    ("in March", [
        Alcotest.test_case "600 random inputs get the same plan" `Slow test_random_inputs_agree;
        Alcotest.test_case "what it cannot read is left to OCaml" `Quick test_unreadable_is_left_to_ocaml;
      ]);
    ("cluster backend", [
        Alcotest.test_case "segments: releases between restarts, the topology last" `Quick test_cluster_segments;
        Alcotest.test_case "a halted release after restarts: the retry skips them" `Quick test_cluster_halted_release_records_restarts;
        Alcotest.test_case "following a release through a leader change" `Quick test_cluster_follow_rides_out_leader_change;
        Alcotest.test_case "which backend: [control], --via" `Quick test_cluster_backend_choice;
        Alcotest.test_case "control API endpoints" `Quick test_cluster_endpoints;
        Alcotest.test_case "a new slot function with no slotted caller is hot" `Quick test_new_slot_is_hot;
        Alcotest.test_case "render: added functions are registered at deploy" `Quick test_render_added_registered;
        Alcotest.test_case "a legacy manifest registers no new slot" `Quick test_legacy_manifest_registers_nothing;
        Alcotest.test_case "more than one batch is a restart" `Quick test_more_than_one_batch_restarts;
        Alcotest.test_case "the recorder's baseline is the nodes' slots" `Quick test_restrict_manifest;
      ]);
  ]

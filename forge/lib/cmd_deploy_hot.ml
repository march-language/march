(** forge deploy hot — CAS-native, ed25519-signed hot code replacement.

    Flow:
      1. Load forge.toml + [hot-reload] config
      2. Build with --compile-so  → <output>.so + <output>.so.hcr_manifest
      3. Open SSH tunnel to the server's Unix socket
      4. VERSIONS — detect crash-restart drift
      5. ABI_QUERY — get current (id, name, impl_hash, sig_hash) per slot
      6. Read manifest — new (name → impl_hash, sig_hash)
      7. Set-diff — find names where new impl_hash ≠ current impl_hash
      8. CAS_CHECK + CAS_PUT the .so artifact  (if any function changed)
      9. Sign + ACTIVATE each changed function
     10. Report
*)

open Unix

(* ─── Manifest parsing ───────────────────────────────────────────────────── *)

type fn_manifest = {
  fn_name      : string;
  fn_impl_hash : string;
  fn_sig_hash  : string;
  fn_callers   : string list;  (* Phase 8: functions that call this one *)
  fn_caps      : string list;  (* Phase 5C: IO-capability authority required (this
                                   function's OWN caps as of the 2026-07-04
                                   granularity revision — no longer an
                                   artifact-wide union) *)
  fn_has_caps  : bool;  (* true iff the manifest FN line carried a `caps=`
                           field at all (even `caps=`, empty). Distinguishes
                           a genuinely pre-Phase-5C legacy manifest (no fn
                           has this field) from a current manifest where a
                           capless function legitimately has fn_caps = []. *)
  fn_type_sig  : string;  (* `tsig=`: the type-only signature hash; "" for a
                             manifest from before 2026-10-13 *)
  fn_modes     : string;  (* `modes=`: one char per parameter, 'b' borrowed /
                             'o' owned ("-": not inferred); fn_sig_hash is
                             March_cas.Hash.hcr_sig_hash over tsig and these.
                             "" for a manifest from before 2026-10-13 *)
  fn_logic     : string;  (* `logic=`: the D17 logic hash of a reflected
                             function (refinement reflection §7.2, I9),
                             folded into fn_sig_hash
                             (March_cas.Hash.hcr_slot_sig_hash); "" when the
                             function is not reflected or the manifest
                             predates 2026-10-31 *)
}

(** One [ROLE <Proto.Role> caps=<csv> [via=<cap>:<frame>>...;...]] line
    (distributed-deploys build step 10): a role's FULL capability closure,
    everything its code reaches, from the same solve the compiler's
    [check_role_grants] runs.  [role_chains] maps a cap of the closure to its
    reach chain (callback position first), when the compiler recorded one. *)
type role_manifest = {
  role_name   : string;
  role_caps   : string list;
  role_chains : (string * string list) list;
}

type manifest = {
  version  : int;
  cas_hash  : string;
  target : string option;
  hcr_abi : string option;
  module_prefix : string option;
  stdlib_hash : string option;
    (** [# stdlib_hash]: digest of the standard library source the artifact
        was compiled against; None for a manifest written before 2026-09-30 *)
  slots : string list option;
    (** [# slots]: the artifact's own dispatch slots; None for a manifest
        written before 2026-10-02 (see [unslotted_carriers]) *)
  functions : fn_manifest list;
  roles     : role_manifest list;  (** [] for a manifest written before step 10 *)
}

(** Parse the fields after [ROLE <name>]: [caps=<csv>] and [via=...]. *)
let parse_role_line (rest : string list) (name : string) : role_manifest =
  let field prefix =
    let pl = String.length prefix in
    List.find_map (fun f ->
        if String.length f >= pl && String.sub f 0 pl = prefix
        then Some (String.sub f pl (String.length f - pl)) else None) rest
  in
  let csv = function None | Some "" -> [] | Some s -> String.split_on_char ',' s in
  let chains =
    match field "via=" with
    | None | Some "" -> []
    | Some s ->
      List.filter_map (fun entry ->
          match String.index_opt entry ':' with
          | Some i ->
            let cap = String.sub entry 0 i in
            let chain = String.sub entry (i + 1) (String.length entry - i - 1) in
            Some (cap, if chain = "" then [] else String.split_on_char '>' chain)
          | None -> None)
        (String.split_on_char ';' s)
  in
  { role_name = name; role_caps = csv (field "caps="); role_chains = chains }

let parse_manifest path : (manifest, string) result =
  try
    let ic = open_in path in
    let cas_hash = ref "" in
    let version = ref 1 in
    let target = ref None and hcr_abi = ref None and module_prefix = ref None in
    let stdlib_hash = ref None in
    let slots = ref None in
    let fns = ref [] in
    let roles = ref [] in
    (try while true do
       let line = String.trim (input_line ic) in
       if String.length line = 0 || line.[0] = '#' then begin
         if line = "# march-hcr-manifest v2" then version := 2;
         (* # cas_hash <hex> *)
         if String.length line > 10 && String.sub line 0 10 = "# cas_hash" then
           cas_hash := String.trim (String.sub line 10 (String.length line - 10))
         else if String.length line > 8 && String.sub line 0 8 = "# target" then
           target := Some (String.trim (String.sub line 8 (String.length line - 8)))
         else if String.length line > 9 && String.sub line 0 9 = "# hcr_abi" then
           (* 9 characters: an 8-character prefix could never equal it, so
              hcr_abi was never read before 10b. *)
           hcr_abi := Some (String.trim (String.sub line 9 (String.length line - 9)))
        else if String.length line > 15 && String.sub line 0 15 = "# module_prefix" then
           module_prefix := Some (String.trim (String.sub line 15 (String.length line - 15)))
        else if String.length line > 13 && String.sub line 0 13 = "# stdlib_hash" then
           stdlib_hash := Some (String.trim (String.sub line 13 (String.length line - 13)))
        else if String.length line >= 7 && String.sub line 0 7 = "# slots" then begin
           let v = String.trim (String.sub line 7 (String.length line - 7)) in
           slots := Some (if v = "" then [] else String.split_on_char ',' v)
         end
       end else if String.length line >= 5 && String.sub line 0 5 = "ROOT " then begin
         (* Legacy pre-2026-07-04 manifests may still carry a
            "ROOT cap_root=<hex>" line (whole-artifact union, now retired).
            Recognize and skip it so `String.split_on_char ' '` doesn't
            otherwise fall into the FN-line branches below and fabricate a
            phantom function named "ROOT". *)
         ()
       end else if String.length line >= 5 && String.sub line 0 5 = "ROLE " then begin
         (match String.split_on_char ' ' line with
          | _ :: name :: rest when name <> "" -> roles := parse_role_line rest name :: !roles
          | _ -> ())
       end else begin
         let has_prefix field prefix =
           let plen = String.length prefix in
           String.length field >= plen && String.sub field 0 plen = prefix
         in
         let parse_callers field =
           if has_prefix field "callers:" then
             let s = String.sub field 8 (String.length field - 8) in
             if s = "" then [] else String.split_on_char ',' s
           else []
         in
         let parse_caps field =
           if has_prefix field "caps=" then
             let s = String.sub field 5 (String.length field - 5) in
             if s = "" then [] else String.split_on_char ',' s
           else []
         in
         (* caps= is not at a fixed field index — it sits after `callers:`
            only when a `callers:` token is present, so scan the trailing
            tokens for whichever one carries the `caps=` prefix instead of
            indexing positionally. *)
         let extract_from_tail tail =
           let callers =
             match List.find_opt (fun f -> has_prefix f "callers:") tail with
             | Some f -> parse_callers f
             | None -> []
           in
           let has_caps = List.exists (fun f -> has_prefix f "caps=") tail in
           let caps =
             match List.find_opt (fun f -> has_prefix f "caps=") tail with
             | Some f -> parse_caps f
             | None -> []
           in
           let field p =
             match List.find_opt (fun f -> has_prefix f p) tail with
             | Some f -> String.sub f (String.length p) (String.length f - String.length p)
             | None -> ""
           in
           (callers, caps, has_caps, field "tsig=", field "modes=", field "logic=")
         in
         (match String.split_on_char ' ' line with
         | name :: impl_h :: sig_h :: tail when tail <> [] ->
           let (callers, caps, has_caps, tsig, modes, logic) = extract_from_tail tail in
           fns := { fn_name = name; fn_impl_hash = impl_h; fn_sig_hash = sig_h;
                    fn_callers = callers; fn_caps = caps; fn_has_caps = has_caps;
                    fn_type_sig = tsig; fn_modes = modes; fn_logic = logic } :: !fns
         | [name; impl_h; sig_h] ->
           fns := { fn_name = name; fn_impl_hash = impl_h; fn_sig_hash = sig_h;
                    fn_callers = []; fn_caps = []; fn_has_caps = false;
                    fn_type_sig = ""; fn_modes = ""; fn_logic = "" } :: !fns
         | [name; impl_h] ->
           fns := { fn_name = name; fn_impl_hash = impl_h; fn_sig_hash = "";
                    fn_callers = []; fn_caps = []; fn_has_caps = false;
                    fn_type_sig = ""; fn_modes = ""; fn_logic = "" } :: !fns
         | _ -> ())  (* skip malformed lines *)
       end
     done with End_of_file -> ());
    close_in ic;
    if !cas_hash = "" then Error (path ^ ": missing # cas_hash line")
    else Ok { version = !version; cas_hash = !cas_hash; target = !target;
              hcr_abi = !hcr_abi; module_prefix = !module_prefix;
              stdlib_hash = !stdlib_hash; slots = !slots;
              functions = List.rev !fns; roles = List.rev !roles }
  with Sys_error m -> Error m

(** Did the standard library change between the running build ([prior]) and
    this one?  [Some reason] when both manifests record a [# stdlib_hash] and
    the two differ.

    A stdlib actor has no dispatch slot (owner decision 2026-09-30,
    [Hot_reload.is_slot_actor_dispatch] in the compiler), and no stdlib
    function is on the boundary, so no hot patch can deliver a stdlib change:
    a stdlib change comes with a toolchain or language change, which is a
    restart deploy.  Without this check `forge deploy hot` found nothing to
    activate (every changed function was unslotted) and reported the server
    up to date, silently leaving the old stdlib running.  [Deploy_plan]
    classifies the affected pools as a restart with this reason; [run]
    refuses with it.  A manifest written before the header existed gives
    None: that case is not detectable from the manifests. *)
let stdlib_change ~(prior : manifest) ~(current : manifest) : string option =
  match prior.stdlib_hash, current.stdlib_hash with
  | Some o, Some n when o <> n ->
    let short h = if String.length h > 12 then String.sub h 0 12 else h in
    Some (Printf.sprintf
            "the standard library changed (stdlib %s -> %s): stdlib code, its actors included, \
             has no hot-reload slot, so a patch cannot deliver it; a stdlib change ships with a \
             toolchain change and deploys by restart"
            (short o) (short n))
  | _ -> None

(** The running build's slots that must be redeployed to carry a change it
    has no slot for: [(carrier, via)] pairs, sorted, [via] the changed
    function each carrier reaches.

    A slot's impl_hash folds in its unslotted callees but stops at a slot
    callee: the callee is swapped on its own.  A slot of THIS build that the
    running one has no slot for ([registered] false: a function new since
    its last restart) cannot be: a patch's call to it falls back to the
    patch's own copy (Llvm_ctx.hr_slot_id in the compiler), so its code
    reaches the running program only inside a new version of a caller.  And
    no caller's hash says it changed (2026-10-02: protocol_expand_contract's
    contract build changed `may_choose_later`, new in the expand, and
    activated `shop` but not its caller `shop_phase`, which kept the
    expand's copy: the Shop chose `later` while reporting the expand's
    phase).  So a changed one names its callers (the manifest's [callers:],
    up through unregistered ones) that the running build does have a slot
    for, to activate with the rest.  Changed means its impl_hash differs
    from [prior]'s, the manifest of what runs; without [prior] (or for a
    function [prior] lacks) it counts as changed, the safe side.  A manifest
    without [# slots] (written before 2026-10-02) gives []. *)
let unslotted_carriers ~(registered : string -> bool) ~(prior : manifest option)
    (m : manifest) : (string * string) list =
  let callers = Hashtbl.create 4096 and hash = Hashtbl.create 4096 in
  List.iter (fun f -> Hashtbl.replace callers f.fn_name f.fn_callers;
              Hashtbl.replace hash f.fn_name f.fn_impl_hash) m.functions;
  let prior_hash = Hashtbl.create 4096 in
  Option.iter (fun p ->
      List.iter (fun f -> Hashtbl.replace prior_hash f.fn_name f.fn_impl_hash) p.functions)
    prior;
  let changed n =
    match Hashtbl.find_opt prior_hash n with
    | Some h -> Hashtbl.find_opt hash n <> Some h
    | None -> true
  in
  let carriers_of f =
    let seen = Hashtbl.create 16 and out = ref [] in
    let rec up = function
      | [] -> ()
      | n :: rest when Hashtbl.mem seen n -> up rest
      | n :: rest ->
        Hashtbl.replace seen n ();
        if registered n then (out := n :: !out; up rest)
        else up (Option.value ~default:[] (Hashtbl.find_opt callers n) @ rest)
    in
    up (Option.value ~default:[] (Hashtbl.find_opt callers f));
    List.map (fun c -> (c, f)) !out
  in
  Option.value ~default:[] m.slots
  |> List.filter (fun f -> Hashtbl.mem hash f && not (registered f) && changed f)
  |> List.concat_map carriers_of
  |> List.sort_uniq compare

(** True iff [manifest] is a genuine pre-Phase-5C legacy manifest — i.e. NO
    function line carries a `caps=` field at all. A current manifest always
    has `caps=` on every FN line (possibly `caps=` empty for a capless
    function), so this only fires for manifests written before Phase 5C
    Part A landed. *)
let is_legacy_manifest (m : manifest) : bool =
  not (List.exists (fun fm -> fm.fn_has_caps) m.functions)

(* ─── Registering new slots at deploy (HCR ABI 6) ────────────────────────────

   A node running HCR ABI 6 registers a dispatch slot for a function it has
   none for when an ACTIVATE7 names it and the patch image declares it in
   its __march_hcr_sigs table (runtime/march_reload.c, activate_items).  Only
   ACTIVATE7 registers (it signs the image's bytes); every older verb answers
   [ERR unknown_name].  A registered function's running callers still hold
   their own copy of it, so the slots that reach it through unslotted code
   are activated with it (its carriers), exactly as for a function shipped
   inside its callers. *)

(** The functions one node's deploy activates, and why. *)
type activation = {
  changed        : fn_manifest list;       (** the node has a slot; hash differs *)
  registered_now : fn_manifest list;       (** no slot on the node; in manifest.slots *)
  carriers       : (string * string) list; (** (carrier, via) *)
  unreachable    : fn_manifest list;       (** no slot, not registered: ships in callers *)
}

(** The server's MARCH_MAX_BATCH (runtime/march_reload.c): one batch, and so
    one deploy, activates at most this many functions. *)
let max_batch = 256

(** Will [run] send ACTIVATE7 for [m]?  Not for a legacy manifest (no caps=
    fields: ACTIVATE3) nor under --no-cap-gate (ACTIVATE3); only ACTIVATE7
    registers a slot, so neither registers anything. *)
let chooses_activate7 ~(no_cap_gate : bool) (m : manifest) : bool =
  (not (is_legacy_manifest m)) && not no_cap_gate

(** [activation_set ~new_slots ~declared ~registered ~slot_hash ~prior m]:
    what a deploy of [m] activates on a node whose slots are [registered]
    (each running [slot_hash n]).  [prior] is the manifest of what runs.

    [new_slots] false: the carrier path (--no-new-slots, a retry after
    [ERR slot_...], or a deploy that will not send ACTIVATE7): nothing is
    registered, and the result is today's ([unslotted_carriers]).
    [declared n]: the image's __march_hcr_sigs has a line for [n]; only those
    are registered.  The manifest's [# slots] set can name a generated
    function with no emitted definition, which the node would refuse.

    A function registered now is registered whatever its hash in [prior]:
    the node has no slot for it, and its running callers each carry a copy,
    so they are activated with it.  [unreachable] are the functions the node
    has no slot for and this deploy does not register that changed since
    [prior] (all of them without it); they reach the node only inside their
    carriers. *)
let activation_set ~(new_slots : bool) ~(declared : string -> bool) ~(registered : string -> bool)
    ~(slot_hash : string -> string) ~(prior : manifest option) (m : manifest) : activation =
  let slot_set = Hashtbl.create 64 in
  List.iter (fun n -> Hashtbl.replace slot_set n ()) (Option.value ~default:[] m.slots);
  let changed = List.filter (fun f -> registered f.fn_name && slot_hash f.fn_name <> f.fn_impl_hash) m.functions in
  let registered_now =
    if not new_slots then []
    else List.filter (fun f ->
        not (registered f.fn_name) && Hashtbl.mem slot_set f.fn_name && declared f.fn_name) m.functions
  in
  let now = Hashtbl.create 16 in
  List.iter (fun f -> Hashtbl.replace now f.fn_name ()) registered_now;
  let reg n = registered n || Hashtbl.mem now n in
  let prior_hash = Hashtbl.create 1024 in
  Option.iter (fun p -> List.iter (fun f -> Hashtbl.replace prior_hash f.fn_name f.fn_impl_hash) p.functions) prior;
  let changed_since_prior f =
    match Hashtbl.find_opt prior_hash f.fn_name with Some h -> h <> f.fn_impl_hash | None -> true in
  (* With no [prior] (the recorder path reads what runs from VERSIONS, which
     has no per-function hashes) every function counts as changed, and the
     list was every function without a slot: ~9,000 stdlib internals that
     can never have one.  Then only the manifest's [# slots] names count:
     those are the ones a node could have had a slot for.
     specs/progress/2026-12-15-cluster-release-not-registered-noise.md *)
  let unreachable =
    List.filter (fun f ->
        not (reg f.fn_name) && changed_since_prior f
        && (prior <> None || Hashtbl.mem slot_set f.fn_name)) m.functions in
  (* The carriers of what is registered now (whatever changed), then those of
     what ships inside its callers (what changed); the walk stops at a slot
     registered now too, which is in the batch. *)
  let callers = Hashtbl.create 1024 in
  List.iter (fun f -> Hashtbl.replace callers f.fn_name f.fn_callers) m.functions;
  let carriers_of fname =
    let seen = Hashtbl.create 16 and out = ref [] in
    let rec up = function
      | [] -> ()
      | n :: rest when Hashtbl.mem seen n -> up rest
      | n :: rest ->
        Hashtbl.replace seen n ();
        if reg n then (out := n :: !out; up rest)
        else up (Option.value ~default:[] (Hashtbl.find_opt callers n) @ rest)
    in
    up (Option.value ~default:[] (Hashtbl.find_opt callers fname));
    List.map (fun c -> (c, fname)) !out
  in
  let in_batch = Hashtbl.create 64 in
  List.iter (fun f -> Hashtbl.replace in_batch f.fn_name ()) (changed @ registered_now);
  let carriers =
    List.concat_map (fun f -> carriers_of f.fn_name) registered_now
    @ unslotted_carriers ~registered:reg ~prior m
    |> List.filter (fun (c, _) -> not (Hashtbl.mem in_batch c))
    |> List.sort_uniq compare
  in
  { changed; registered_now; carriers; unreachable }

(** The NOTE lines for functions a deploy does not register: a header, then
    at most [limit] names, then how many more. *)
let not_registered_note ?(limit = 20) ~(new_slots : bool) ~(why : string)
    (names : string list) : string list =
  match names with
  | [] -> []
  | _ ->
    let n = List.length names in
    let header =
      if new_slots then
        Printf.sprintf "NOTE: %d function(s) have no slot on the node and are not registered; \
                        they ship inside their callers:" n
      else Printf.sprintf "NOTE: %d function(s) are new; they ship inside their callers (%s):" n why in
    let shown = List.filteri (fun i _ -> i < limit) names in
    (header :: List.map (fun x -> "  " ^ x) shown)
    @ (if n > limit then [ Printf.sprintf "  ... and %d more" (n - limit) ] else [])

(** The distinct functions [a] activates. *)
let activation_names (a : activation) : string list =
  List.sort_uniq String.compare
    (List.map (fun f -> f.fn_name) (a.changed @ a.registered_now) @ List.map fst a.carriers)

(** Refuse, before anything is sent, a deploy that one batch cannot hold.
    [fallback] is the same deploy on the carrier path (no registrations):
    --no-new-slots is suggested only when it would fit.  Without it, the
    carriers that exist only for a registration are left out. *)
let check_batch ?(fallback : activation option) (a : activation) : (unit, string) result =
  let n = List.length (activation_names a) in
  if n <= max_batch then Ok ()
  else begin
    let without =
      match fallback with
      | Some f -> List.length (activation_names f)
      | None ->
        let regs = List.map (fun f -> f.fn_name) a.registered_now in
        List.length (activation_names
                       { a with registered_now = [];
                                carriers = List.filter (fun (_, via) -> not (List.mem via regs)) a.carriers })
    in
    let advice =
      if a.registered_now <> [] && without <= max_batch then "Deploy with --no-new-slots, or by restart."
      else "Deploy by restart."
    in
    Error (Printf.sprintf "this deploy activates %d functions; one batch holds %d. %s" n max_batch advice)
  end

(** The remedy for a node's refusal to register ([ERR slot_limit <used>
    <max>] / [ERR slot_alloc]); [None] for any other answer.  [`Ssh]: forge
    retries that node on the carrier path itself.  [`Cluster]: the signed
    lines were relayed as recorded, so the operator redeploys. *)
let slot_refusal_message ~(backend : [ `Ssh | `Cluster ]) ~(node : string) ~(env : string) ~(names : string list)
    (resp : string) : string option =
  let compact = "forge deploy --compact" ^ (if env = "" then "" else " --env " ^ env) in
  let what = match names with [] -> "new functions" | ns -> String.concat ", " ns in
  let remedy =
    match backend with
    | `Ssh ->
      Printf.sprintf "Retrying without new slots (the function ships inside its callers); run %s to free them." compact
    | `Cluster -> Printf.sprintf "Redeploy with --no-new-slots, or run %s." compact
  in
  match String.split_on_char ' ' (String.trim resp) with
  | "ERR" :: "slot_limit" :: rest ->
    let max = match rest with [ _; m ] -> m | _ -> "the" in
    Some (Printf.sprintf "node %s cannot register %s: all %s function slots are in use. Nothing was changed. %s"
            node what max remedy)
  | "ERR" :: w :: _ when String.length w >= 5 && String.sub w 0 5 = "slot_" ->
    Some (Printf.sprintf "node %s is out of memory for new function slots. Nothing was changed. %s" node remedy)
  | _ -> None

let is_hex64 s =
  String.length s = 64 && String.for_all (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) s

(** The file offset of virtual address [addr] in the image [data]: through
    its PT_LOAD program headers (ELF64, little-endian) or its LC_SEGMENT_64
    commands (Mach-O 64); [addr] itself for any other format (a dylib's
    __TEXT segment starts at address 0, offset 0). *)
let image_offset (data : string) (addr : int) : int option =
  let len = String.length data in
  let u16 o = if o + 2 <= len then Some (String.get_uint16_le data o) else None in
  let u32 o = if o + 4 <= len then Some (Int32.to_int (String.get_int32_le data o) land 0xffffffff) else None in
  let u64 o = if o + 8 <= len then Some (Int64.to_int (String.get_int64_le data o)) else None in
  let ( let* ) = Option.bind in
  let in_seg ~vaddr ~size ~off = if addr >= vaddr && addr < vaddr + size then Some (addr - vaddr + off) else None in
  if len >= 64 && String.sub data 0 4 = "\127ELF" && data.[4] = '\002' && data.[5] = '\001' then begin
    let* phoff = u64 0x20 in
    let* phentsize = u16 0x36 in
    let* phnum = u16 0x38 in
    let rec go i =
      if i >= phnum then None
      else
        let h = phoff + (i * phentsize) in
        match u32 h, u64 (h + 8), u64 (h + 16), u64 (h + 32) with
        | Some 1, Some off, Some vaddr, Some filesz ->
          (match in_seg ~vaddr ~size:filesz ~off with Some o -> Some o | None -> go (i + 1))
        | _ -> go (i + 1)
    in
    go 0
  end else if len >= 32 && u32 0 = Some 0xfeedfacf then begin
    let* ncmds = u32 16 in
    let rec go i at =
      if i >= ncmds then None
      else
        let* cmd = u32 at in
        let* size = u32 (at + 4) in
        let found =
          if cmd = 0x19 then
            match u64 (at + 24), u64 (at + 40), u64 (at + 48) with
            | Some vaddr, Some off, Some filesz -> in_seg ~vaddr ~size:filesz ~off
            | _ -> None
          else None
        in
        match found with Some o -> Some o | None -> if size = 0 then None else go (i + 1) (at + size)
    in
    go 0 32
  end else Some addr

(** The names in an image's __march_hcr_sigs table, read from the .so file.

    The table is one NUL-terminated string of ["<name> <64 hex>\n"] lines
    (lib/tir/llvm_toplevel.ml). [nm] gives the symbol's address (as
    [so_exports_symbol] asks it: [-D] for ELF, [-g] for Mach-O, whose leading
    underscore is accepted), the image's segments give its offset, and the
    string there must be made of such lines only. Read from the bytes, never
    by loading the image (its constructors, its references into the runtime).
    An image with no table (an older ABI) or an empty one gives [Ok []]:
    nothing is registered, the carrier path. *)
let so_declared_slots (path : string) : (string list, string) result =
  match In_channel.with_open_bin path In_channel.input_all with
  | exception Sys_error m -> Error m
  | data ->
    let nm_out =
      let cmd = Printf.sprintf "{ nm -D %s 2>/dev/null; nm -g %s 2>/dev/null; }"
          (Filename.quote path) (Filename.quote path) in
      let ic = Unix.open_process_in cmd in
      let out = In_channel.input_all ic in
      ignore (Unix.close_process_in ic);
      out
    in
    let addr =
      List.find_map (fun l ->
          match List.filter (( <> ) "") (String.split_on_char ' ' (String.trim l)) with
          | [ a; _; ("__march_hcr_sigs" | "___march_hcr_sigs") ] -> int_of_string_opt ("0x" ^ a)
          | _ -> None)
        (String.split_on_char '\n' nm_out)
    in
    match addr with
    | None -> Ok []
    | Some a ->
      match image_offset data a with
      | None -> Error (Printf.sprintf "%s: __march_hcr_sigs (address 0x%x) is in no segment of the file" path a)
      | Some off when off < 0 || off >= String.length data ->
        Error (Printf.sprintf "%s: __march_hcr_sigs (address 0x%x) is outside the file" path a)
      | Some off ->
        let stop = Option.value ~default:(String.length data) (String.index_from_opt data off '\000') in
        let tbl = String.sub data off (stop - off) in
        let lines = List.filter (( <> ) "") (String.split_on_char '\n' tbl) in
        let names = List.map (fun l ->
            match String.split_on_char ' ' l with
            | [ n; h ] when n <> "" && is_hex64 h -> Some n
            | _ -> None) lines in
        if (tbl = "" || tbl.[String.length tbl - 1] = '\n') && List.for_all Option.is_some names then
          Ok (List.sort_uniq String.compare (List.filter_map Fun.id names))
        else Error (Printf.sprintf "%s: __march_hcr_sigs is not a slot table" path)

(** [fn_cap_root own_caps] — per-function cap_root, matching byte-for-byte the
    server's recompute recipe in runtime/march_reload.c's compute_cap_root:
    split → sort_uniq → march_cap_normalize → join "\n" → blake3. Mirrored
    here as: Cap_lattice.normalize (order-preserving) then List.sort (to
    match the server's sort-before-normalize canonical order) then
    concat "\n" then Blake3.hash_string. *)
let fn_cap_root (own_caps : string list) : string =
  let normalized = March_caps.Cap_lattice.normalize own_caps in
  let sorted = List.sort String.compare normalized in
  March_cas.Blake3.hash_string (String.concat "\n" sorted)

(* ─── Capability monotonicity gate (Phase 5C Part B, Task 4/5) ───────────────

   A hot deploy may narrow the running system's IO-capability authority
   freely, but widening it is blocked unless the operator explicitly
   authorizes the widening with one or more repeatable `--grant-cap <C>`
   flags (Task 5; see `filter_granted_widening` below).

   [compute_cap_widening ~prior ~new_caps] returns the subset of [new_caps]
   not already subsumed by some cap in [prior] — i.e. the caps a hot deploy
   would newly introduce.  Both lists are expected to already be
   [March_caps.Cap_lattice.normalize]d, but this function does not require that. *)
let compute_cap_widening ~(prior : string list) ~(new_caps : string list) : string list =
  List.filter (fun c -> not (List.exists (fun p -> March_caps.Cap_lattice.cap_subsumes p c) prior)) new_caps

(** [compute_cap_narrowing ~prior ~new_caps] — prior caps no longer present in
    the new build.  Log-only: narrowing is always allowed.

    I2 fix: use [Cap_lattice.cap_subsumes] (the same way [compute_cap_widening]
    above already does) rather than exact-match [List.mem].  Both lists are
    normalized (subsumed-duplicate caps already dropped), so an exact-match
    filter misreports narrowing whenever the new build still holds a broader
    cap that covers the prior one — e.g. new build holds [IO] (root), prior
    held [IO.FileRead]: exact match would report [IO.FileRead] as "narrowed
    away" even though [IO] still covers it, so no narrowing actually
    occurred.  A prior cap only counts as genuinely narrowed if nothing in
    [new_caps] subsumes it. *)
let compute_cap_narrowing ~(prior : string list) ~(new_caps : string list) : string list =
  List.filter (fun p -> not (List.exists (fun n -> March_caps.Cap_lattice.cap_subsumes n p) new_caps)) prior

(** [compute_scoped_caps ~to_activate ~prior] — pure factoring of the
    per-function-scoped monotonicity gate (Granularity revision, 2026-07-04).

    Returns [(prior_caps, new_caps)], both normalized, ready to hand to
    [compute_cap_widening] / [compute_cap_narrowing]:

      - [prior = None] (no baseline — first deploy / legacy): returns
        [([], normalize (union of to_activate's own caps))], matching the
        permissive "NOTE" branch in [run].
      - [prior = Some prior_manifest]: for each function being activated,
        look up that SAME function's own caps in the prior baseline by name
        ([] if the function is new relative to the baseline — not present in
        the prior manifest at all), union and normalize across all activated
        functions for [prior_caps]; union and normalize each activated
        function's CURRENT own caps for [new_caps]. This is scoped to
        [to_activate] only — deliberately not the whole-artifact union, which
        is dominated by the linked stdlib and app-invariant, so it can't
        discriminate a real widening. *)
let compute_scoped_caps ~(to_activate : fn_manifest list) ~(prior : manifest option)
  : string list * string list =
  let new_caps =
    March_caps.Cap_lattice.normalize
      (List.concat_map (fun fm -> fm.fn_caps) to_activate)
  in
  match prior with
  | None -> ([], new_caps)
  | Some prior_manifest ->
    let prior_by_name : (string, string list) Hashtbl.t = Hashtbl.create 16 in
    List.iter (fun fm -> Hashtbl.replace prior_by_name fm.fn_name fm.fn_caps)
      prior_manifest.functions;
    let prior_caps =
      March_caps.Cap_lattice.normalize
        (List.concat_map (fun fm ->
             Option.value ~default:[] (Hashtbl.find_opt prior_by_name fm.fn_name))
            to_activate)
    in
    (prior_caps, new_caps)

(* ─── ACTIVATE3 / ACTIVATE4 wire-line builders (Phase 5C Part C, Task C4) ────

   Factored into pure functions (no socket I/O) so the wire shape is
   unit-testable without a live server. Each returns the `signed` message
   (the exact string that gets ed25519-signed) and the `wire_prefix` — the
   unsigned command line MINUS the trailing " <sig_b64> ..." suffix that the
   caller appends once it has computed the signature (avoids duplicating the
   signing step inside this pure helper). Concretely:

     wire_line = wire_prefix ^ " " ^ sig_b64 ^ " " ^ <rest>

   where <rest> is protocol-specific (see each builder). *)

(** ACTIVATE3 (legacy / --no-cap-gate fallback; byte-for-byte unchanged shape).
    Returns [(signed, wire_head)] where:
      signed   = "ACTIVATE3 <name> <impl> <cas> <migrate> epoch:<N> callers:<csv>"
      wire_head = "ACTIVATE3 <name> <impl> <cas>"  (caller appends " <sig_b64> <migrate> epoch:<N> callers:<csv>") *)
let build_activate3_lines ~name ~impl ~cas ~migrate ~epoch ~callers_csv : string * string =
  let signed = Printf.sprintf "ACTIVATE3 %s %s %s %d epoch:%d callers:%s"
    name impl cas migrate epoch callers_csv in
  let wire_head = Printf.sprintf "ACTIVATE3 %s %s %s" name impl cas in
  (signed, wire_head)

(** ACTIVATE4 (Phase 5C Part C): adds cap_root (signed) + caps (unsigned).
    Returns [(signed, wire_head)] where:
      signed    = "ACTIVATE4 <name> <impl> <cas> <migrate> epoch:<N> cap_root:<hex> callers:<csv>"
                  — caps is deliberately NOT in the signed message (see
                  runtime/march_reload.c ACTIVATE4 handler: trust comes from
                  the server recomputing cap_root over the received caps and
                  matching it against this signed value).
      wire_head = "ACTIVATE4 <name> <impl> <cas>"  (caller appends
                  " <sig_b64> <migrate> epoch:<N> cap_root:<hex> caps:<csv> callers:<csv>")
    cap_root and caps both precede callers on the wire (server scans
    `callers:` to end-of-line, so nothing may follow it). *)
let build_activate4_lines ~name ~impl ~cas ~migrate ~epoch ~cap_root ~callers_csv : string * string =
  let signed = Printf.sprintf "ACTIVATE4 %s %s %s %d epoch:%d cap_root:%s callers:%s"
    name impl cas migrate epoch cap_root callers_csv in
  let wire_head = Printf.sprintf "ACTIVATE4 %s %s %s" name impl cas in
  (signed, wire_head)

(** ACTIVATE5 (the epoch model, plan II.4.6): ACTIVATE4 with [migrate] a
    bitmask — 1 = the actor's state schema changed, 2 = its message type
    changed.  Same shapes as {!build_activate4_lines}; a separate verb because
    the signed integer changes meaning (an older server answers
    [ERR unknown_command] instead of misreading 3 as "no migration"). *)
let build_activate5_lines ~name ~impl ~cas ~migrate ~epoch ~cap_root ~callers_csv : string * string =
  let signed = Printf.sprintf "ACTIVATE5 %s %s %s %d epoch:%d cap_root:%s callers:%s"
    name impl cas migrate epoch cap_root callers_csv in
  let wire_head = Printf.sprintf "ACTIVATE5 %s %s %s" name impl cas in
  (signed, wire_head)

(** ACTIVATE6 (distributed-deploys build step 10): ACTIVATE5 plus the
    per-role closures.  [role_caps] is the SIGNED block,
    ["<Proto.Role>=<root>;..."] sorted by role; [roles] the unsigned
    ["<Proto.Role>=<csv>;..."] the server recomputes each root from (see
    {!role_blocks}).  Returns [(signed, wire_head)]; the caller appends
    [" <sig_b64> <migrate> epoch:<N> cap_root:<hex> role_caps:<..> caps:<csv> roles:<..> callers:<csv>"].
    A new verb because an older server rebuilds the signed line without
    [role_caps] and parses [callers:] to end of line. *)
let build_activate6_lines ~name ~impl ~cas ~migrate ~epoch ~cap_root ~role_caps ~callers_csv
  : string * string =
  let signed = Printf.sprintf "ACTIVATE6 %s %s %s %d epoch:%d cap_root:%s role_caps:%s callers:%s"
    name impl cas migrate epoch cap_root role_caps callers_csv in
  let wire_head = Printf.sprintf "ACTIVATE6 %s %s %s" name impl cas in
  (signed, wire_head)

(** ACTIVATE7 (review 2026-10-04, dd12 P1): ACTIVATE5, or with [role_caps]
    ACTIVATE6, plus [so] — the BLAKE3 (hex) of the patch .so's BYTES — in the
    signed message, between epoch and cap_root.  [cas] stays the compilation
    hash (the CAS key); nothing before v7 signed the bytes, so whoever could
    write a node's CAS chose what a signed line loaded.  The server hashes the
    artifact and refuses bytes that are not [so] before mapping any of them.
      signed    = "ACTIVATE7 <name> <impl> <cas> <migrate> epoch:<N> so_blake3:<so>
                   cap_root:<hex>[ role_caps:<..>] callers:<csv>"
      wire_head = "ACTIVATE7 <name> <impl> <cas>"  (caller appends
                  " <sig_b64> <migrate> epoch:<N> so_blake3:<so> cap_root:<hex>
                   [role_caps:<..> ]caps:<csv> [roles:<..> ]callers:<csv>", see
                  {!activate7_command}) *)
let build_activate7_lines ~name ~impl ~cas ~so ~migrate ~epoch ~cap_root ?role_caps ~callers_csv ()
  : string * string =
  let roles = match role_caps with Some rc -> " role_caps:" ^ rc | None -> "" in
  let signed = Printf.sprintf "ACTIVATE7 %s %s %s %d epoch:%d so_blake3:%s cap_root:%s%s callers:%s"
    name impl cas migrate epoch so cap_root roles callers_csv in
  let wire_head = Printf.sprintf "ACTIVATE7 %s %s %s" name impl cas in
  (signed, wire_head)

(** The ACTIVATE7 wire line for [wire_head] and its signature.  [roles] is
    the (role_caps, roles) pair of {!role_blocks}, when the manifest has
    ROLE lines. *)
let activate7_command ~wire_head ~sig_b64 ~so ~migrate ~epoch ~cap_root ~caps_csv ?roles ~callers_csv ()
  : string =
  match roles with
  | None ->
    Printf.sprintf "%s %s %d epoch:%d so_blake3:%s cap_root:%s caps:%s callers:%s"
      wire_head sig_b64 migrate epoch so cap_root caps_csv callers_csv
  | Some (role_caps, roles) ->
    Printf.sprintf "%s %s %d epoch:%d so_blake3:%s cap_root:%s role_caps:%s caps:%s roles:%s callers:%s"
      wire_head sig_b64 migrate epoch so cap_root role_caps caps_csv roles callers_csv

(** The BLAKE3 (hex) of the file at [path]: what ACTIVATE7 signs and what
    CAS_CHECK/CAS_PUT carry as [so_blake3:]. *)
let artifact_digest (path : string) : string =
  March_cas.Blake3.hash_string (In_channel.with_open_bin path In_channel.input_all)

(** The two role blocks of an ACTIVATE6 from a manifest's ROLE lines:
    [(role_caps, roles)], both sorted by role name.  Each root is
    {!fn_cap_root} over the role's closure, the recipe the server's
    [compute_cap_root] reproduces; each closure is sent sorted. *)
let role_blocks (roles : role_manifest list) : string * string =
  let sorted = List.sort (fun a b -> String.compare a.role_name b.role_name) roles in
  let root r = r.role_name ^ "=" ^ fn_cap_root r.role_caps in
  let csv r = r.role_name ^ "=" ^ String.concat "," (List.sort String.compare r.role_caps) in
  (String.concat ";" (List.map root sorted), String.concat ";" (List.map csv sorted))

(** A reload-server WAIT answer (plan II.4.2):
    ["WAIT epoch:<E> pins:<n> deadline_ms:<t>"], optionally followed by
    [" table_full"].  [Some (epoch, pins, deadline_ms, table_full)], or
    [None] if [resp] is not a WAIT. *)
let parse_wait (resp : string) : (int * int * int * bool) option =
  if String.length resp < 5 || String.sub resp 0 5 <> "WAIT " then None
  else
    try
      Scanf.sscanf resp "WAIT epoch:%d pins:%d deadline_ms:%d%s@\n"
        (fun e p d rest -> Some (e, p, d, String.trim rest = "table_full"))
    with _ -> None

(** The line forge prints for a WAIT, in the plan's words ("waiting on 3
    units pinned to epoch 5, deadline 40s"). *)
let describe_wait (e, p, d, full) =
  let deadline =
    if d < 0 then "no hard drain deadline armed (send DRAIN to arm one)"
    else Printf.sprintf "hard deadline in %ds" ((d + 999) / 1000) in
  if full then
    Printf.sprintf "waiting: the epoch pin table is full; oldest pinned epoch %d has %d unit(s), %s" e p deadline
  else
    Printf.sprintf "waiting on %d unit(s) pinned to epoch %d, %s" p e deadline

(** Send [cmd] and return the server's answer, re-sending while it answers
    WAIT: the activation is queued server side (a batch stays staged; a
    single ACTIVATE is simply re-sent), so polling is re-asking.  Gives up
    after [$MARCH_DEPLOY_WAIT_S] seconds (default 600) and returns the last
    WAIT line. *)
let send_waiting ~send_line ~recv_line conn cmd : string =
  let limit =
    match Sys.getenv_opt "MARCH_DEPLOY_WAIT_S" with
    | Some v -> (match float_of_string_opt v with Some f -> f | None -> 600.)
    | None -> 600. in
  let t0 = Unix.gettimeofday () in
  let rec go last_msg =
    send_line conn cmd;
    let resp = recv_line conn in
    match parse_wait resp with
    | None -> resp
    | Some w ->
      let msg = describe_wait w in
      if msg <> last_msg then Printf.printf "  %s\n%!" msg;
      if Unix.gettimeofday () -. t0 >= limit then resp
      else (Unix.sleepf 1.0; go msg)
  in
  go ""

(** For each widened cap, find a function in [functions] whose [fn_caps]
    contains (or subsumes-would-need) that cap — used to attribute the
    widening to a specific manifest line in the diagnostic.  Picks the first
    function (in manifest name order) that literally lists the cap.

    M5 fix: [functions] arrives here in [manifest.functions]'s order, which
    the manifest-file writer emits via [Hashtbl.iter] (unspecified order) —
    so which function got blamed in the diagnostic could vary build-to-build
    for the exact same source.  Sort by [fn_name] first so the search (and
    thus the diagnostic) is deterministic and reproducible. *)
let attribute_widening (functions : fn_manifest list) (widening : string list) : (string * string) list =
  let sorted_functions =
    List.sort (fun a b -> String.compare a.fn_name b.fn_name) functions in
  List.map (fun cap ->
    let introducer =
      match List.find_opt (fun fm -> List.mem cap fm.fn_caps) sorted_functions with
      | Some fm -> fm.fn_name
      | None -> "?"
    in
    (cap, introducer)
  ) widening

(** [filter_granted_widening ~widening ~grant_caps] — Phase 5C Part B, Task 5.
    Removes from [widening] every cap authorized by some entry in
    [grant_caps], via subsumption (not exact string match): a grant of a
    broader cap (e.g. [IO.FileSystem]) covers a narrower widened cap (e.g.
    [IO.FileWrite]). Grants for caps that aren't actually being widened are
    simply inert — they have no effect and produce no error. *)
let filter_granted_widening ~(widening : string list) ~(grant_caps : string list) : string list =
  List.filter (fun c -> not (List.exists (fun g -> March_caps.Cap_lattice.cap_subsumes g c) grant_caps)) widening

(** [compute_role_widening ~prior ~current] — the per-role gate
    (distributed-deploys build step 10, plan II.2 "Hot deploys").  For every
    role of [current], the caps of its closure no cap of the SAME role's
    closure in [prior] subsumes; a role absent from [prior] widens by its
    whole closure (its code is new authority).  [None] when [prior] carries no
    ROLE line at all: a baseline written before step 10 says nothing about
    roles, so the gate is permissive for that deploy, as the per-function
    gate is with no baseline.  Roles that did not widen are left out. *)
let compute_role_widening ~(prior : manifest) ~(current : manifest)
  : (role_manifest * string list) list option =
  if prior.roles = [] then None
  else
    Some (List.filter_map (fun (r : role_manifest) ->
        let before =
          match List.find_opt (fun (p : role_manifest) -> p.role_name = r.role_name) prior.roles with
          | Some p -> March_caps.Cap_lattice.normalize p.role_caps
          | None -> []
        in
        match compute_cap_widening ~prior:before
                ~new_caps:(March_caps.Cap_lattice.normalize r.role_caps) with
        | [] -> None
        | w -> Some (r, w)) current.roles)

(** Print the "hot deploy would add authority" diagnostic to stderr in the
    fixed shape depended on by tooling/tests:

      error: hot deploy would add authority not held by the running version
        running version caps:  IO.Console, IO.NetConnect
        new version adds:      IO.Process   (from MyApp.Server.handle)
        A hot deploy may only narrow authority. To authorize this widening, re-run with:
            forge deploy hot --grant-cap IO.Process
        The grant is signed and recorded in the audit log.

    Only caps still ungranted (after `filter_granted_widening` has removed
    any covered by `--grant-cap`) are ever passed in via [attributed]. *)
let print_widening_diagnostic ?role ~(prior_caps : string list) ~(attributed : (string * string) list) () =
  (match role with
   | None ->
     Printf.eprintf "error: hot deploy would add authority not held by the running version\n";
     Printf.eprintf "  running version caps:  %s\n"
       (if prior_caps = [] then "(none)" else String.concat ", " prior_caps)
   | Some (r : role_manifest) ->
     (* The per-role gate: [attributed] pairs each cap with its reach chain
        (from the manifest's via= field), or "?" when the compiler recorded
        none. *)
     Printf.eprintf "error: hot deploy would widen role %s's capability closure\n" r.role_name;
     Printf.eprintf "  running version caps:  %s\n"
       (if prior_caps = [] then "(none)" else String.concat ", " prior_caps));
  (* M3 fix: the padding width used to be a hardcoded 12, which misaligned
     for caps longer than 12 chars (e.g. "IO.NetConnect.TLS",
     "IO.Foreign.Blocking"). Compute it dynamically from the longest cap name
     actually being printed so alignment holds regardless of cap length. *)
  let pad_width =
    List.fold_left (fun acc (cap, _) -> max acc (String.length cap)) 12 attributed in
  List.iter (fun (cap, fn_name) ->
    match role with
    | None ->
      Printf.eprintf "  new version adds:      %-*s (from %s)\n" pad_width cap fn_name
    | Some _ ->
      Printf.eprintf "  new version adds:      %-*s (reached: %s)\n" pad_width cap fn_name
  ) attributed;
  Printf.eprintf "  A hot deploy may only narrow authority. To authorize this widening, re-run with:\n";
  List.iter (fun (cap, _) ->
    Printf.eprintf "      forge deploy hot --grant-cap %s\n" cap
  ) attributed

(** Pair each widened cap of [r] with its reach chain, rendered as the
    compiler renders it ("body \u{2192} cons \u{2192} save"), or "?" when the
    manifest carries no chain for it. *)
let attribute_role_widening (r : role_manifest) (widening : string list) : (string * string) list =
  List.map (fun cap ->
      let chain =
        match List.assoc_opt cap r.role_chains with
        | Some (_ :: _ as ch) -> String.concat " \xe2\x86\x92 " ch
        | _ ->
          (* the closure may hold a broader cap that normalize kept; find a
             chain recorded for a cap it subsumes *)
          (match List.find_opt (fun (c, _) -> March_caps.Cap_lattice.cap_subsumes cap c) r.role_chains with
           | Some (_, (_ :: _ as ch)) -> String.concat " \xe2\x86\x92 " ch
           | _ -> "?")
      in
      (cap, chain)) widening

(** The per-role gate as [run] applies it: for each widened role, print the
    grants that cover it and the diagnostic for what is left.  Returns true
    iff some role still has an ungranted widening (the deploy must stop). *)
let role_gate ~(prior : manifest option) ~(current : manifest) ~(grant_caps : string list) : bool =
  match prior with
  | None -> false
  | Some prior ->
    match compute_role_widening ~prior ~current with
    | None ->
      if current.roles <> [] then
        Printf.printf
          "NOTE: the capability baseline has no ROLE lines (written before per-role closures) — the per-role gate is permissive for this deploy.\n%!";
      false
    | Some widened ->
      List.fold_left (fun blocked ((r : role_manifest), widening) ->
          let ungranted = filter_granted_widening ~widening ~grant_caps in
          List.iter (fun cap ->
              if not (List.mem cap ungranted) then
                let g =
                  Option.value ~default:cap
                    (List.find_opt (fun g -> March_caps.Cap_lattice.cap_subsumes g cap) grant_caps) in
                Printf.printf "  granted widening: role %s gains %s (via --grant-cap %s)\n%!"
                  r.role_name cap g) widening;
          if ungranted = [] then blocked
          else begin
            let prior_caps =
              match List.find_opt (fun (p : role_manifest) -> p.role_name = r.role_name) prior.roles with
              | Some p -> p.role_caps
              | None -> []
            in
            print_widening_diagnostic ~role:r ~prior_caps
              ~attributed:(attribute_role_widening r ungranted) ();
            true
          end) false widened

(** After a successful deploy, copy the just-deployed .hcr_manifest over the
    baseline file, so next time's "prior" is this time's "new" — mirrors
    [save_schemas_baseline] exactly. *)
let save_manifest_baseline ~new_manifest_path ~prev_manifest_path =
  if Sys.file_exists new_manifest_path then
    (try
      let ic = open_in new_manifest_path in
      let content = In_channel.input_all ic in
      close_in ic;
      let march_dir = Filename.dirname prev_manifest_path in
      (if not (Sys.file_exists march_dir) then
         try Unix.mkdir march_dir 0o755 with Unix_error _ -> ());
      let oc = open_out prev_manifest_path in
      output_string oc content;
      close_out oc
    with Sys_error _ -> ())

(* ─── Socket I/O ─────────────────────────────────────────────────────────── *)

(** What a server said about sequenced releases (DD step 12-pre): not asked
    yet, a server that predates them, or the highest release it holds. *)
type release_head = Head_unknown | Head_unsupported | Head of int

type conn = {
  fd  : file_descr;
  buf : Buffer.t;
  mutable release : release_head;
}

type hcr_info = { target : string; abi : string; prefix : string; key_hex : string }

let parse_hcr_info line : (hcr_info, string) result =
  match String.split_on_char ' ' line with
  | ["HCR_INFO"; t; a; p; k] ->
    let field prefix s =
      if String.length s >= String.length prefix && String.sub s 0 (String.length prefix) = prefix
      then Some (String.sub s (String.length prefix) (String.length s - String.length prefix)) else None
    in
    (match field "target:" t, field "abi:" a, field "prefix:" p, field "key:" k with
     | Some target, Some abi, Some prefix, Some key_hex -> Ok { target; abi; prefix; key_hex }
     | _ -> Error "malformed HCR_INFO response")
  | ["ERR"; "unknown_command"] -> Error "legacy server: target identity cannot be verified"
  | _ -> Error "invalid HCR_INFO response"

let conn_of_fd fd = { fd; buf = Buffer.create 256; release = Head_unknown }

let send_line conn s =
  let msg = s ^ "\n" in
  let rec loop off remaining =
    if remaining > 0 then
      let n = write conn.fd (Bytes.of_string msg) off remaining in
      loop (off + n) (remaining - n)
  in
  loop 0 (String.length msg)

let recv_line conn =
  (* A line is complete only once its newline has arrived: a read may end in
     the middle of one (a long answer such as ABI_QUERY's), and handing back
     the fragment loses the rest of the line and, at the end of a list, the
     END that stops the reader. *)
  let rec loop () =
    let s = Buffer.contents conn.buf in
    match String.index_opt s '\n' with
    | Some i ->
      let rest = String.sub s (i + 1) (String.length s - i - 1) in
      Buffer.clear conn.buf;
      Buffer.add_string conn.buf rest;
      if i > 0 then String.sub s 0 i else loop ()
    | None ->
      let tmp = Bytes.create 65536 in
      let n = read conn.fd tmp 0 65536 in
      if n = 0 then failwith "connection closed";
      Buffer.add_subbytes conn.buf tmp 0 n;
      loop ()
  in
  loop ()

(* ─── Sequenced releases (DD step 12-pre) ─────────────────────────────────

   A signed line alone can be replayed for ever, so every signed line forge
   sends to a server that knows releases is wrapped as

     SEQ <seq> <id> <sig64> <signed line>

   signed over "SEQ <seq> <id> <signed line>" (runtime/march_reload.c,
   "Sequenced releases").  One forge invocation is one release: [id] is
   random, [seq] is fixed at first use as max(now in ms, the first server's
   head + 1), so releases from one operator only grow and two operators'
   concurrent releases differ in id (a server that already holds a release
   with the same number refuses the other as a fork).  A server that holds a
   newer release answers [ERR stale_release]: another deploy got there first,
   or this machine's clock is behind; re-run. *)

let release_id = lazy (
  let st = Random.State.make_self_init () in
  String.init 32 (fun _ -> "0123456789abcdef".[Random.State.int st 16]))

let release_seq : int option ref = ref None

(** The server's release head, asked once per connection. *)
let release_head conn =
  match conn.release with
  | Head_unknown ->
    let h =
      try
        send_line conn "RELEASE_HEAD";
        match String.split_on_char ' ' (recv_line conn) with
        | "HEAD" :: n :: _ -> (match int_of_string_opt n with Some n -> Head n | None -> Head_unsupported)
        | _ -> Head_unsupported
      with Failure _ -> Head_unsupported in
    conn.release <- h;
    h
  | h -> h

(** [wrap_release ~seq ~id ~sk line]: the SEQ wrapper, a pure function. *)
let wrap_release ~seq ~id ~sk (line : string) : string =
  let signed = Printf.sprintf "SEQ %d %s %s" seq id line in
  let sig_b64 =
    March_ed25519.Ed25519.sig_to_base64 (March_ed25519.Ed25519.sign_str signed sk) in
  Printf.sprintf "SEQ %d %s %s %s" seq id sig_b64 line

(** [line] as this invocation's release when the server knows releases,
    unchanged for a server that predates them. *)
let as_release conn ~sk (line : string) : string =
  match release_head conn with
  | Head_unknown | Head_unsupported -> line
  | Head h ->
    let seq = match !release_seq with
      | Some s -> s
      | None ->
        let s = max (int_of_float (Unix.gettimeofday () *. 1000.)) (h + 1) in
        release_seq := Some s; s in
    wrap_release ~seq ~id:(Lazy.force release_id) ~sk line

(** A refusal of a release, in words; [None] for any other answer. *)
let describe_release_refusal (resp : string) : string option =
  let starts p = String.length resp >= String.length p && String.sub resp 0 (String.length p) = p in
  if starts "ERR stale_release" then
    Some (resp ^ ": the node holds a newer release (another deploy got there first, or this machine's clock is behind); re-run")
  else if starts "ERR release_fork" then
    Some (resp ^ ": the node holds a different release with the same number (a concurrent deploy); re-run")
  else if resp = "ERR release_required" then
    Some (resp ^ ": the node only accepts sequenced releases; this forge sent an unwrapped line")
  else if resp = "ERR artifact_digest_required" then
    Some (resp ^ ": the node only accepts activations that sign the artifact's bytes (ACTIVATE7); \
                 --no-cap-gate sends ACTIVATE3, which does not")
  else None

let query_hcr_info_connected conn : (hcr_info, string) result =
  try send_line conn "HCR_INFO"; parse_hcr_info (recv_line conn)
  with Failure msg -> Error msg

(* ─── Target identity (#606; checked before anything is uploaded) ─────────

   A v2 manifest records the patch's identity (# target, # hcr_abi,
   # module_prefix); a current server reports its own with HCR_INFO.  The
   runtime repeats the check after dlopen, so this preflight is about a
   clear, early refusal (no artifact uploaded, no batch opened), not about
   safety.  distributed-deploys 10b: `forge deploy hot` itself did not call
   HCR_INFO before this; `run` now does. *)

(** The LLVM triple inside an ABI id ["march-hcr-v2;triple=<t>;ptr=<n>"]. *)
let triple_of_abi (abi : string) : string option =
  List.find_map (fun part ->
      let p = "triple=" in
      let n = String.length p in
      if String.length part > n && String.sub part 0 n = p
      then Some (String.sub part n (String.length part - n)) else None)
    (String.split_on_char ';' abi)

(** ["linux/amd64"]-style name for a triple or a [uname -sm] answer, when
    it is one forge can build for over ssh. *)
let canonical_of_triple (triple : string) : string option =
  let t = String.lowercase_ascii triple in
  let has sub =
    let n = String.length t and k = String.length sub in
    let rec go i = i + k <= n && (String.sub t i k = sub || go (i + 1)) in
    go 0
  in
  let arch =
    if has "x86_64" || has "amd64" then Some "amd64"
    else if has "aarch64" || has "arm64" then Some "arm64"
    else None
  in
  let os = if has "linux" then Some "linux" else if has "darwin" || has "apple" || has "macos" then Some "darwin" else None in
  match os, arch with
  | Some o, Some a -> Some (o ^ "/" ^ a)
  | _ -> None

(** The [N] of an ABI id ["march-hcr-vN;..."]. *)
let abi_version (abi : string) : int option =
  let p = "march-hcr-v" in
  let n = String.length p in
  match String.index_opt abi ';' with
  | Some i when i > n && String.sub abi 0 n = p -> int_of_string_opt (String.sub abi n (i - n))
  | _ -> None

(** Two ABI ids that differ only in their version (same triple, same pointer size). *)
let same_abi_rest (a : string) (b : string) : bool =
  let rest s = match String.index_opt s ';' with
    | Some i -> String.sub s i (String.length s - i) | None -> s in
  rest a = rest b

(** What a version bump that a running server predates changed, in words. *)
let abi_change_note (patch_version : int) : string =
  if patch_version >= 8 then
    " (march-hcr-v8 changes the error of Actor.call from String to Actor.CallFailure, \
     which this patch reads)"
  else if patch_version >= 7 then
    " (march-hcr-v7 adds the runtime entry points of typed Actor.call, which this \
     patch calls)"
  else if patch_version >= 6 then
    " (march-hcr-v6 registers new dispatch slots at deploy and re-resolves a patch's \
     slot ids through runtime entry points this patch requires)"
  else if patch_version >= 5 then
    " (march-hcr-v5 adds per-frame routing and closure lifetime hooks required by this patch)"
  else if patch_version >= 4 then
    " (from march-hcr-v4, a boundary function's signature hash covers its parameters' \
     borrow modes, so a v3 server's hashes cannot be checked against this patch's)"
  else ""

(** Compare a patch's manifest identity with a running server's HCR_INFO.
    A v1 manifest carries no identity (the legacy native path): nothing to
    compare. *)
let check_identity ~(manifest : manifest) ~(info : hcr_info) : (unit, string) result =
  if manifest.version < 2 then Ok ()
  else begin
    let mism what patch server =
      Error (Printf.sprintf
               "the patch's %s (%s) is not the running server's (%s): rebuild the patch for the server's identity"
               what patch server)
    in
    match manifest.target, manifest.hcr_abi, manifest.module_prefix with
    | Some t, _, _ when t <> info.target -> mism "target" t info.target
    | _, Some a, _ when a <> info.abi ->
      (match abi_version a, abi_version info.abi with
       | Some pv, Some sv when pv > sv && same_abi_rest a info.abi ->
         Error (Printf.sprintf
                  "the running server was built by an older March toolchain (HCR ABI %s) than this patch (%s). \
                   The hot-reload ABI changed in between%s, so this server cannot take hot patches from this \
                   toolchain, and nothing was deployed. Restart the server once on a base build from this \
                   toolchain (a cold deploy); hot deploys work again after that"
                  info.abi a (abi_change_note pv))
       | Some pv, Some sv when pv < sv && same_abi_rest a info.abi ->
         Error (Printf.sprintf
                  "this patch was built by an older March toolchain (HCR ABI %s) than the running server (%s): \
                   rebuild the patch with the toolchain that built the server"
                  a info.abi)
       | _ -> mism "HCR ABI" a info.abi)
    | _, _, Some p when p <> "" && p <> info.prefix -> mism "module prefix" p info.prefix
    | _ -> Ok ()
  end

(** The target a host was initialised with ([forge host init] records it)
    against a patch's: a patch built for another target never leaves this
    machine. [recorded] is canonical ("linux/arm64"). *)
let check_host_target ~(recorded : string) ~(manifest : manifest) : (unit, string) result =
  match manifest.target with
  | None -> Ok ()
  | Some t when t = recorded -> Ok ()
  | Some "native" ->
    (match Option.bind manifest.hcr_abi triple_of_abi with
     | Some tr when canonical_of_triple tr = Some recorded -> Ok ()
     | Some tr ->
       Error (Printf.sprintf "the patch was built for this machine (%s), but the host is %s" tr recorded)
     | None -> Error (Printf.sprintf "the patch was built natively, but the host is %s" recorded))
  | Some t -> Error (Printf.sprintf "the patch was built for %s, but the host is %s" t recorded)

(** HCR_INFO over an open connection, checked against [manifest]. A server
    that predates HCR_INFO is accepted for a native (or v1) patch, with a
    note; a cross-target patch needs it. *)
let preflight_identity conn ~(manifest : manifest) : (unit, string) result =
  match query_hcr_info_connected conn with
  | Ok info -> check_identity ~manifest ~info
  | Error "legacy server: target identity cannot be verified" ->
    (match manifest.version, manifest.target with
     | 2, Some t when t <> "native" ->
       Error (Printf.sprintf
                "the server does not answer HCR_INFO, so a %s patch's identity cannot be verified; \
                 restart it on a current base build" t)
     | _ ->
       Printf.printf "NOTE: the server predates HCR_INFO; its target identity is not preflighted\n%!";
       Ok ())
  | Error m -> Error ("HCR_INFO: " ^ m)

let send_binary conn data offset len =
  let rec loop off remaining =
    if remaining > 0 then begin
      let n = write conn.fd data off remaining in
      loop (off + n) (remaining - n)
    end
  in
  loop offset len


(* ─── SSH tunnel ─────────────────────────────────────────────────────────── *)

(** Run [f] with SIGPIPE ignored. A reload socket reached through an ssh
    tunnel is closed by ssh when the remote server is not (yet) listening,
    and a write to it then raises SIGPIPE, whose default action kills forge
    (a node restarting under the health gate). Ignored, the write fails with
    EPIPE instead, which the callers already turn into an error. *)
let without_sigpipe f =
  let old = Sys.signal Sys.sigpipe Sys.Signal_ignore in
  Fun.protect ~finally:(fun () -> Sys.set_signal Sys.sigpipe old) f

(** [FORGE_SSH_CONFIG=<file>]: extra [-F <file>] for every ssh forge starts
    (a test points it at a config naming a container's port and key). *)
let ssh_config_args () =
  match Sys.getenv_opt "FORGE_SSH_CONFIG" with
  | Some f when f <> "" -> [ "-F"; f ]
  | _ -> []

let open_tunnel ~ssh_host ~remote_socket ~local_socket =
  let pid = Unix.create_process "ssh"
    (Array.of_list
       ([ "ssh" ] @ ssh_config_args ()
        @ [ "-N"; "-o"; "StrictHostKeyChecking=no"; "-o"; "ExitOnForwardFailure=yes";
            "-L"; Printf.sprintf "%s:%s" local_socket remote_socket;
            ssh_host ]))
    Unix.stdin Unix.stdout Unix.stderr
  in
  (* Wait for the tunnel socket to appear (up to 5 seconds). *)
  let ready = ref false in
  for i = 1 to 50 do
    if not !ready then begin
      Unix.sleepf 0.1;
      if Sys.file_exists local_socket then ready := true
      else if i = 50 then
        Printf.eprintf "forge deploy hot: warning: tunnel socket not appearing after 5s\n%!"
    end
  done;
  (pid, local_socket)

let close_tunnel pid local_socket =
  (try Unix.kill pid Sys.sigterm with Unix_error _ -> ());
  (try Unix.waitpid [] pid |> ignore with Unix_error _ -> ());
  (try Sys.remove local_socket with Sys_error _ -> ())

let connect_socket path =
  let fd = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  let addr = Unix.ADDR_UNIX path in
  Unix.connect fd addr;
  fd

(* ─── Protocol helpers ───────────────────────────────────────────────────── *)

(** Only explicit lack of schema reporting permits legacy fallback. An invalid
    response must not turn a state-changing deploy into an unchecked swap. *)
let parse_schema_response line =
  if line = "ERR unknown_command" || line = "ERR schemas_unavailable" then Ok None
  else if not (String.starts_with ~prefix:"SCHEMAS " line) then
    Error ("cannot read running schemas: " ^ line)
  else
    try
      let open Yojson.Safe.Util in
      let json = Yojson.Safe.from_string (String.sub line 8 (String.length line - 8)) in
      if member "version" json <> `Int 1 then failwith "unsupported schema response version";
      let unique_fields value =
        let fields = to_assoc value in
        let names = List.map fst fields in
        if List.length names <> List.length (List.sort_uniq String.compare names) then
          failwith "duplicate schema response field";
        fields in
      ignore (unique_fields json);
      let schemas = member "schemas" json in
      let actor_names = unique_fields schemas |> List.map fst |> List.sort String.compare in
      ignore (Schema_diff.parse_schemas_json schemas);
      let releases = member "releases" json |> unique_fields in
      if actor_names <> (List.map fst releases |> List.sort String.compare) then
        failwith "schema release actors do not match schemas";
      List.iter (fun (_, release) ->
          ignore (unique_fields release);
          let seq = match member "seq" release with
            | `Int n when n >= 0 -> string_of_int n
            | `Intlit s -> s
            | _ -> failwith "invalid schema release sequence" in
          let max_seq = "18446744073709551614" in
          if seq = "" || not (String.for_all (fun c -> c >= '0' && c <= '9') seq)
             || (String.length seq > 1 && seq.[0] = '0')
             || String.length seq > String.length max_seq
             || (String.length seq = String.length max_seq && String.compare seq max_seq > 0) then
            failwith "invalid schema release sequence";
          let id = member "id" release |> to_string in
          let valid_id = String.length id = 32 && String.for_all (function
              | '0'..'9' | 'a'..'f' -> true | _ -> false) id in
          if (seq = "0" && id <> "-") || (seq <> "0" && not valid_id) then
            failwith "invalid schema release identifier") releases;
      Ok (Some schemas)
    with Yojson.Json_error m | Failure m -> Error ("invalid SCHEMAS response: " ^ m)
       | Yojson.Safe.Util.Type_error (m, _) -> Error ("invalid SCHEMAS response: " ^ m)

let running_schemas conn ~local_path =
  send_line conn "SCHEMAS";
  match parse_schema_response (recv_line conn) with
  | Error m -> Error m
  | Ok None ->
    if local_path <> "" && Sys.file_exists local_path then
      (try
         let json = Yojson.Safe.from_file local_path in
         ignore (Schema_diff.parse_schemas_json json);
         Ok json
       with _ -> Error ("invalid prior schema file: " ^ local_path))
    else Error "this server predates schema reporting: restart it on a current build or pass --old-schemas"
  | Ok (Some json) ->
    let local = if local_path <> "" && Sys.file_exists local_path then
        try Some (Schema_diff.parse_schemas_file local_path) with _ -> None
      else None in
    (match local with
     | Some prior when List.sort compare prior <> List.sort compare (Schema_diff.parse_schemas_json json) ->
       Printf.eprintf "Warning: local schema baseline is stale; using the running server's schemas.\n%!"
     | _ -> ());
    Ok json

(** Parse ABI_QUERY response lines.
    Each line: SLOT <id> <name> <impl_hash> <sig_hash> *)
type slot = {
  slot_id        : int;
  slot_name      : string;
  slot_impl_hash : string;
  slot_sig_hash  : string;
  slot_callers   : string list;  (* Phase 8: callers recorded at last ACTIVATE *)
}

let parse_abi_query conn =
  let slots = ref [] in
  let parse_slot_callers field =
    if String.length field > 8 && String.sub field 0 8 = "callers:" then
      let s = String.sub field 8 (String.length field - 8) in
      if s = "" then [] else String.split_on_char ',' s
    else []
  in
  let rec loop () =
    let line = recv_line conn in
    if line = "END" then List.rev !slots
    else begin
      (match String.split_on_char ' ' line with
       | "SLOT" :: id_s :: name :: impl_h :: sig_h :: rest ->
         let callers = match rest with
           | [cf] -> parse_slot_callers cf
           | _    -> []
         in
         (match int_of_string_opt id_s with
          | Some id ->
            slots := { slot_id = id; slot_name = name;
                       slot_impl_hash = impl_h; slot_sig_hash = sig_h;
                       slot_callers = callers } :: !slots
          | None -> ())
       | _ -> ());
      loop ()
    end
  in
  loop ()

(* ─── Borrow-mode changes (2026-10-13) ─────────────────────────────────────

   A slot's sig_hash is March_cas.Hash.hcr_sig_hash: the type signature hash
   plus one mode character per parameter ('b' borrowed, 'o' owned), the
   modes the running callers were compiled against.  A patch whose body
   turns a borrowed parameter owned releases a reference its old callers
   still hold (a use-after-free); the reverse leaks one per call
   (specs/progress/2026-10-13-hcr-borrow-mode-not-in-sig-hash.md).

   When the server's hash differs from the patch's, [running_modes] finds
   out whether only the modes differ: the manifest carries the patch's
   type-only hash (`tsig=`), so forge hashes it with every other mode
   string of the same length and compares.

   Mode changes remain conservatively refused, including when every caller
   ships in the batch. This policy predates per-frame routing: the original
   spike reproduced a running main caller reaching a newly owned callee and
   crashing. Frame pinning now retains compatible calls, but this change does
   not relax the separately tested borrow-mode gate. *)

(** The modes the running version of [fm] was built with, when the server's
    [slot_sig] is the slot ABI hash of [fm]'s type signature with modes other
    than [fm]'s.  [None] when the type signature changed too, the manifest
    predates `tsig=`/`modes=`, or the function has more than 16 parameters. *)
let running_modes ~(slot_sig : string) (fm : fn_manifest) : string option =
  let k = String.length fm.fn_modes in
  if fm.fn_type_sig = "" || fm.fn_modes = "" || k > 16 || String.length slot_sig <> 64
  then None
  else begin
    let matches modes =
      modes <> fm.fn_modes
      && March_cas.Hash.hcr_slot_sig_hash ~sig_hash:fm.fn_type_sig ~modes ~logic:fm.fn_logic = slot_sig in
    if matches "-" then Some "-"
    else if fm.fn_modes = "-" then None
    else
      let rec go m =
        if m >= 1 lsl k then None
        else
          let modes = String.init k (fun i -> if (m lsr i) land 1 = 1 then 'b' else 'o') in
          if matches modes then Some modes else go (m + 1)
      in
      go 0
  end

(** ["parameter 2 of Handler.count changed from borrowed to owned"], one per
    parameter whose mode differs. *)
let describe_mode_change ~(name : string) ~(old_modes : string) ~(new_modes : string) : string list =
  let word = function 'b' -> "borrowed" | 'o' -> "owned" | _ -> "not inferred" in
  if String.length old_modes = String.length new_modes && old_modes <> "-" && new_modes <> "-" then
    List.filter_map (fun i ->
        if old_modes.[i] = new_modes.[i] then None
        else Some (Printf.sprintf "parameter %d of %s changed from %s to %s"
                     (i + 1) name (word old_modes.[i]) (word new_modes.[i])))
      (List.init (String.length new_modes) Fun.id)
  else [ Printf.sprintf "the parameter borrow modes of %s changed (%s -> %s)" name old_modes new_modes ]

(** The functions of [to_activate] whose parameter borrow modes differ from
    the running version's (same types), each with the change in words. *)
let mode_changes ~(slot_of : string -> slot option) ~(to_activate : fn_manifest list)
  : (string * string list) list =
  List.filter_map (fun fm ->
      match slot_of fm.fn_name with
      | Some slot when slot.slot_sig_hash <> fm.fn_sig_hash ->
        Option.map (fun old_modes ->
            (fm.fn_name, describe_mode_change ~name:fm.fn_name ~old_modes ~new_modes:fm.fn_modes))
          (running_modes ~slot_sig:slot.slot_sig_hash fm)
      | _ -> None)
    to_activate

(** The refusal for [mode_changes]' non-empty answer, in words. *)
let mode_change_refusal (changes : (string * string list) list) : string =
  Printf.sprintf
    "a hot deploy cannot change a boundary function's parameter borrow mode: %s. \
     Code already running was compiled against the old mode and would use a reference the new code \
     releases (a use-after-free) or never release one it now owns (a leak per call). \
     Deploy this build with a restart, or keep the mode (a parameter becomes owned when the body \
     stores it, returns it or passes it to an owning position)"
    (String.concat "; " (List.concat_map snd changes))

(* ─── Reflected bodies (refinement reflection §7.2, I9, 2026-10-31) ───────

   A reflected function's body is part of its callers' proofs: a caller's
   precondition may have been discharged by unfolding it.  The compiler folds
   the function's D17 logic hash into its slot sig_hash
   (March_cas.Hash.hcr_slot_sig_hash) and writes it as `logic=` on the
   manifest line, so a patch that changes the body of a reflected function
   reaches this gate as a slot-hash change.  Refused outright, for the
   mode-change reason: a caller frame already running was proved against the
   old body and its next call reaches the new one.  The deploy has to be a
   restart; a function whose body should be patchable is marked `@[opaque]`
   (its body then keys no caller's proof, and it has no logic hash).

   Which functions carry a logic hash: only a reflected function whose body
   a proof of that build unfolded (Reflect_state.used_logic_hash_of_name);
   one no proof used keeps the plain slot hash and may be hot-patched.

   Which slot-hash changes are logic changes: with the running build's
   manifest ([prior]) the two `logic=` fields are compared.  Without it, a
   function whose slot hash differs for a reason other than its borrow modes
   counts as one when the patch's own build used its body.  A running slot
   hash that is not the plain [hcr_sig_hash] of the patch's type and modes
   means the running version used its body in a proof OR its type changed
   (a coordinated upgrade): the two cannot be told apart without the
   manifest, so [logic_unknowns] warns instead of refusing (refusing broke
   coordinated type changes; the patch build re-checks every caller against
   the new code). *)

(** The functions of [to_activate] whose reflected logic changed against the
    running version, each with the change in words. *)
let logic_changes ~(prior : manifest option) ~(slot_of : string -> slot option)
    ~(to_activate : fn_manifest list) : (string * string) list =
  let norm l = if l = "" then "-" else l in
  let prior_logic name =
    match prior with
    | None -> None
    | Some p ->
      Option.map (fun f -> norm f.fn_logic) (List.find_opt (fun f -> f.fn_name = name) p.functions)
  in
  List.filter_map (fun fm ->
      match slot_of fm.fn_name with
      | Some slot when slot.slot_sig_hash <> "" && fm.fn_sig_hash <> ""
                       && slot.slot_sig_hash <> fm.fn_sig_hash
                       && running_modes ~slot_sig:slot.slot_sig_hash fm = None ->
        let now = norm fm.fn_logic in
        (match prior_logic fm.fn_name with
         | Some before when before <> now ->
           Some (fm.fn_name, Printf.sprintf "the body of `%s` is part of its callers' proofs" fm.fn_name)
         | Some _ -> None
         | None when now <> "-" ->
           Some (fm.fn_name, Printf.sprintf "the body of `%s` is part of its callers' proofs" fm.fn_name)
         | None -> None)
      | _ -> None)
    to_activate

(** The functions of [to_activate] whose running version may have had a
    proof-used reflected body that the patch no longer has: no running
    manifest, a slot hash that differs for a reason other than the borrow
    modes, no logic hash in the patch, and a running hash that is not the
    plain one of the patch's type and modes.  A type change reads the same,
    so this is a warning, not a refusal (see the comment above
    [logic_changes]). *)
let logic_unknowns ~(prior : manifest option) ~(slot_of : string -> slot option)
    ~(to_activate : fn_manifest list) : string list =
  match prior with
  | Some _ -> []
  | None ->
    List.filter_map (fun fm ->
        match slot_of fm.fn_name with
        | Some slot when slot.slot_sig_hash <> "" && fm.fn_sig_hash <> ""
                         && slot.slot_sig_hash <> fm.fn_sig_hash
                         && running_modes ~slot_sig:slot.slot_sig_hash fm = None
                         && (fm.fn_logic = "" || fm.fn_logic = "-")
                         && not (fm.fn_type_sig <> ""
                                 && slot.slot_sig_hash
                                    = March_cas.Hash.hcr_sig_hash ~sig_hash:fm.fn_type_sig ~modes:fm.fn_modes) ->
          Some fm.fn_name
        | _ -> None)
      to_activate

(** The refusal for [logic_changes]' non-empty answer, in words. *)
let logic_change_refusal (changes : (string * string) list) : string =
  Printf.sprintf
    "a hot deploy cannot change a reflected function: %s; redeploy, or mark it `@[opaque]`"
    (String.concat "; " (List.map snd changes))

(** Parse VERSIONS response. Returns list of (name, baseline, current_or_none). *)
type version_entry = {
  ve_name     : string;
  ve_baseline : string;
  ve_current  : string option;  (* Some h when hot ≠ baseline *)
}

let parse_versions conn =
  let entries = ref [] in
  let rec loop () =
    let line = recv_line conn in
    if line = "END" then List.rev !entries
    else begin
      (match String.split_on_char ' ' line with
       | ["VERSION"; name; "baseline"; h] ->
         entries := { ve_name = name; ve_baseline = h; ve_current = None } :: !entries
       | ["VERSION"; name; "hot"; h] ->
         (* Update the last entry with the hot hash *)
         entries := (match !entries with
           | e :: rest when e.ve_name = name -> { e with ve_current = Some h } :: rest
           | _ -> !entries)
       | _ -> ());
      loop ()
    end
  in
  loop ()

(* ─── CAS operations ─────────────────────────────────────────────────────── *)

(* [digest] (the bytes' BLAKE3, {!artifact_digest}) makes both verbs about
   the bytes, not only the key: CAS_CHECK answers PRESENT only when the node
   holds exactly those bytes (so a stale or substituted artifact is uploaded
   again), and CAS_PUT refuses bytes that do not hash to it.  A server from
   before ACTIVATE7 answers CAS_CHECK with ERR bad_hash (an upload follows)
   and ignores the extra CAS_PUT field. *)
let so_field = function Some d -> " so_blake3:" ^ d | None -> ""

let cas_check ?digest conn hash =
  send_line conn (Printf.sprintf "CAS_CHECK %s%s" hash (so_field digest));
  let resp = recv_line conn in
  resp = "PRESENT"

let cas_put ?digest conn hash path =
  let size = (Unix.stat path).Unix.st_size in
  send_line conn (Printf.sprintf "CAS_PUT %s %d%s" hash size (so_field digest));
  let resp = recv_line conn in
  if resp <> "READY" then
    failwith (Printf.sprintf "CAS_PUT: server not ready: %s" resp);
  (* Stream the file *)
  let ic = open_in_bin path in
  let buf = Bytes.create 65536 in
  (try while true do
     let n = input ic buf 0 65536 in
     if n = 0 then raise Exit;
     send_binary conn buf 0 n
   done with Exit | End_of_file -> ());
  close_in ic;
  let final = recv_line conn in
  if not (String.length final >= 2 && String.sub final 0 2 = "OK") then
    failwith (Printf.sprintf "CAS_PUT failed: %s" final)

(* ─── Function source text (observe R10) ─────────────────────────────────

   A `--hot-reload` build keeps each boundary function's source under its
   impl_hash in <cas>/sources/<2 hex>/<62 hex> (March_cas.Cas.store_source,
   in the project's .march/cas and in $HOME/.march/cas).  A deploy puts the
   text of every version it is about to switch to, and of the version it
   switches from when this machine has it, on the node with
   [CAS_PUT <impl_hash> <size> kind:source], so the debug-tier SOURCE verb can
   answer for both.  Source is the debug tier: nothing is uploaded unless the
   operator's $MARCH_DEBUG_POLICY lists SOURCE (the file the node reads for the
   same decision), and never as part of a deploy that fails for want of it.
   A node that predates the verb stores the bytes as an unused artifact. *)

(** True iff the file $MARCH_DEBUG_POLICY names lists [verb] on a line of its
    own ('#' starts a comment): the node's own rule
    (runtime/march_sig.c [march_sig_debug_allowed]). *)
let debug_policy_allows ?(verb = "SOURCE") () : bool =
  match Sys.getenv_opt "MARCH_DEBUG_POLICY" with
  | None | Some "" -> false
  | Some path ->
    (match In_channel.with_open_bin path In_channel.input_all with
     | exception Sys_error _ -> false
     | text ->
       List.exists (fun line ->
           let line = match String.index_opt line '#' with
             | Some i -> String.sub line 0 i
             | None -> line in
           String.trim line = verb)
         (String.split_on_char '\n' text))

let is_hash64 h =
  String.length h = 64
  && String.for_all (fun c -> (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) h

(** The source text this machine kept for [impl_hash]: the project's store
    ([project_root]/.march/cas), else $HOME/.march/cas. *)
let local_source ?(project_root = Sys.getcwd ()) (impl_hash : string) : string option =
  if not (is_hash64 impl_hash) then None
  else
    let rel = "/sources/" ^ String.sub impl_hash 0 2 ^ "/" ^ String.sub impl_hash 2 62 in
    let roots =
      (project_root ^ "/.march/cas")
      :: (match Sys.getenv_opt "HOME" with Some h -> [ h ^ "/.march/cas" ] | None -> []) in
    List.find_map (fun root ->
        match In_channel.with_open_bin (root ^ rel) In_channel.input_all with
        | s -> Some s
        | exception Sys_error _ -> None) roots

let source_put conn hash text =
  let size = String.length text in
  send_line conn (Printf.sprintf "CAS_PUT %s %d kind:source" hash size);
  let resp = recv_line conn in
  if resp <> "READY" then failwith (Printf.sprintf "CAS_PUT source: server not ready: %s" resp);
  send_binary conn (Bytes.of_string text) 0 size;
  let final = recv_line conn in
  if not (String.length final >= 2 && String.sub final 0 2 = "OK") then
    failwith (Printf.sprintf "CAS_PUT source failed: %s" final)

(** Upload the source of every [hashes] this machine has.  Returns how many
    went up.  A failure to upload is a warning, never a failed deploy: the
    code is what matters, and SOURCE says no_source for what is missing. *)
let upload_sources conn (hashes : string list) : int =
  if not (debug_policy_allows ()) then 0
  else
    List.fold_left (fun n h ->
        match local_source h with
        | None -> n
        | Some text ->
          (try source_put conn h text; n + 1
           with Failure m ->
             Printf.eprintf "NOTE: source of %s not uploaded: %s\n%!" h m; n))
      0 (List.sort_uniq String.compare hashes)

(* ─── Signed TOPOLOGY push (distributed-deploys build step 10) ────────────

   A reconciler action like ACTIVATE (plan section 5, "Every reconciler
   action is signed"): pushing a topology changes what a node offers, so an
   unsigned push would be a way around every other check.  The server
   verifies the signature over ["TOPOLOGY <blake3>"] before it accepts the
   body, checks the body's digest, persists it with the patch stack (so a
   restart restores it) and calls its topology hook. *)

(** [topology_command ~sk ~body] — [(line, digest)]: the line is
    ["TOPOLOGY <blake3> <sig64> <size>"], the signature over
    ["TOPOLOGY <blake3>"] with the deploy key [sk]. *)
let topology_command ~sk ~(body : string) : string * string =
  let digest = March_cas.Blake3.hash_string body in
  let sig_b64 =
    March_ed25519.Ed25519.sig_to_base64
      (March_ed25519.Ed25519.sign_str ("TOPOLOGY " ^ digest) sk) in
  (Printf.sprintf "TOPOLOGY %s %s %d" digest sig_b64 (String.length body), digest)

(** Push [body] over an open reload-server connection.  [Ok digest], or
    [Error] with the server's answer. *)
let push_topology_conn conn ~sk ~(body : string) : (string, string) result =
  let (cmd, digest) = topology_command ~sk ~body in
  send_line conn (as_release conn ~sk cmd);
  match recv_line conn with
  | "READY" ->
    send_binary conn (Bytes.of_string body) 0 (String.length body);
    let resp = recv_line conn in
    if resp = "OK " ^ digest then Ok digest else Error resp
  | "ERR unknown_command" -> Error "server predates the TOPOLOGY verb; upgrade the server"
  | resp -> Error resp

(** [push_topology ~ssh_host ~remote_socket ~sk ~path] — push the topology
    file at [path] to one node's reload server over an SSH tunnel.  For the
    reconciler (build steps 8 and 10b); [Ok digest] on success. *)
let push_topology ~ssh_host ~remote_socket ~sk ~(path : string) : (string, string) result =
  without_sigpipe @@ fun () ->
  match In_channel.with_open_bin path In_channel.input_all with
  | exception Sys_error m -> Error m
  | body ->
    let local_socket =
      Printf.sprintf "/tmp/march_topology_%d.sock" (Unix.getpid ()) in
    let (pid, _) = open_tunnel ~ssh_host ~remote_socket ~local_socket in
    Fun.protect ~finally:(fun () -> close_tunnel pid local_socket) (fun () ->
        try
          let fd = connect_socket local_socket in
          let r = push_topology_conn (conn_of_fd fd) ~sk ~body in
          Unix.close fd;
          r
        with
        | Failure m -> Error m
        | Unix_error (e, fn, _) -> Error (Printf.sprintf "%s: %s" fn (Unix.error_message e)))

(* ─── Transient socket naming (shared by Phase 7 fan-out and Phase 10 helpers) *)

let _tunnel_counter = ref 0
let fresh_sock prefix =
  incr _tunnel_counter;
  Printf.sprintf "/tmp/%s_%d_%d.sock" prefix (Unix.getpid ()) !_tunnel_counter

(* ─── Phase 10 clustering helpers ────────────────────────────────────────── *)

(** HTTP GET [url] with a [timeout_s]-second limit; returns true iff status 200. *)
let http_health_check ~url ~timeout_s : bool =
  let cmd = Printf.sprintf "curl -sf -o /dev/null --max-time %d %s 2>/dev/null"
    timeout_s (Filename.quote url) in
  Sys.command cmd = 0

(** Open a transient tunnel, send GET_EPOCH to one server, return the epoch (0
    on failure or when server predates Phase 9). *)
let get_epoch_from_server ~ssh_host ~remote_socket : int =
  without_sigpipe @@ fun () ->
  let local = fresh_sock "march_epoch" in
  let (pid, _) = open_tunnel ~ssh_host ~remote_socket ~local_socket:local in
  let epoch =
    try
      let fd = connect_socket local in
      let conn = conn_of_fd fd in
      send_line conn "GET_EPOCH";
      let resp = recv_line conn in
      Unix.close fd;
      match String.split_on_char ' ' resp with
      | ["EPOCH"; n] -> (match int_of_string_opt n with Some v -> v | None -> 0)
      | _ -> 0
    with _ -> 0
  in
  close_tunnel pid local;
  epoch

(* ─── Main deploy flow ───────────────────────────────────────────────────── *)

(* Check if a symbol is exported from a shared library (for migrate_state presence check).
   `nm -D` reads an ELF's dynamic symbol table and prints NOTHING for a
   Mach-O image, so on macOS this was always false: every deploy that changed
   an actor's state was refused for want of the migrate_state it carried, and
   the sig_hash exemption for a migrating dispatch never applied.  So `nm -g`
   (the external symbols) is asked too, and Mach-O's leading underscore
   (`___migrate_C` for `__migrate_C`) is accepted. *)
let so_exports_symbol (so_path : string) (sym : string) : bool =
  let pat = Filename.quote (Printf.sprintf " T _?%s$" sym) in
  let cmd = Printf.sprintf
    "{ nm -D %s 2>/dev/null; nm -g %s 2>/dev/null; } | grep -Eq %s"
    (Filename.quote so_path) (Filename.quote so_path) pat in
  Sys.command cmd = 0

let deploy_connected (_conn : conn) ~signing_pubkey:_ ~sk:_ ~manifest:_
    ~so_path:_ ?(old_schemas_path="") ?(new_schemas_path="") ?(entry_path="")
    ?(old_manifest_path="") ?(provided_epoch=0) ?(grant_caps=[]) ?(no_cap_gate=false) () =
  ignore old_schemas_path; ignore new_schemas_path; ignore entry_path;
  ignore old_manifest_path; ignore provided_epoch; ignore grant_caps; ignore no_cap_gate;
  Error "deploy_connected is unavailable in this build"

(** [tunnel] (default): reach [remote_socket] on [ssh_host] through an ssh
    tunnel. [~tunnel:false]: [remote_socket] is a socket on this machine,
    connected to directly ([forge test --upgrade-from]'s local processes);
    [ssh_host] is then only a label.

    [new_slots] (default true): register the functions this build has a slot
    for and the node has none ([activation_set]); false is --no-new-slots,
    the carrier path. It is forced false when this deploy will not send
    ACTIVATE7 ([chooses_activate7]). A node that refuses to register
    ([ERR slot_limit], [ERR slot_alloc]: nothing changed) is deployed again
    on the carrier path. [env] names the environment in the remedy text. *)
let rec run ?(tunnel = true) ~ssh_host ~remote_socket ~signing_pubkey ~sk ~manifest ~so_path
    ?(old_schemas_path="") ?(new_schemas_path="") ?(entry_path="")
    ?(old_manifest_path="") ?(provided_epoch=0) ?(grant_caps=([] : string list))
    ?(no_cap_gate=false) ?(accept_unproved=([] : string list)) ?(drop=([] : string list))
    ?(new_slots = true) ?(env = "") ?(carrier_why = "") () =
  (* Set when the node refused to register (ERR slot_...); [run] then
     deploys again with [new_slots] false. *)
  let slot_refused : string option ref = ref None in
  let registering : string list ref = ref [] in
  let result =
  without_sigpipe @@ fun () ->
  let new_schemas_path = if new_schemas_path = "" then so_path ^ ".schemas.json"
    else new_schemas_path in
  (* 0. A stdlib change cannot ship as a patch (no stdlib function or actor
     has a dispatch slot): refuse before connecting, rather than find nothing
     to activate and report the server up to date. *)
  let stdlib_refusal =
    if old_manifest_path <> "" && Sys.file_exists old_manifest_path then
      match parse_manifest old_manifest_path with
      | Ok prior -> stdlib_change ~prior ~current:manifest
      | Error _ -> None
    else None
  in
  match stdlib_refusal with
  | Some why ->
    Printf.eprintf "error: %s\n" why;
    Printf.eprintf "error: deploy aborted, nothing was activated: deploy this build with a restart\n%!";
    Error "the standard library changed: a hot deploy cannot deliver it, restart instead"
  | None ->
  let local_socket =
    if tunnel then Printf.sprintf "/tmp/march_deploy_%d.sock" (Unix.getpid ()) else remote_socket in

  (* 1. SSH tunnel (none for a local socket) *)
  let tunnel_pid =
    if tunnel then begin
      Printf.printf "Connecting to %s via SSH...\n%!" ssh_host;
      fst (open_tunnel ~ssh_host ~remote_socket ~local_socket)
    end else begin
      Printf.printf "Connecting to %s (%s)...\n%!" ssh_host remote_socket;
      -1
    end
  in

  let schema_temp = ref None in
  let result =
    Fun.protect ~finally:(fun () ->
      Option.iter (fun p -> try Sys.remove p with Sys_error _ -> ()) !schema_temp;
      if tunnel then close_tunnel tunnel_pid local_socket) (fun () ->
    (try
      let fd = connect_socket local_socket in
      let conn = conn_of_fd fd in

      (* 1b. Target identity (#606): refuse a patch built for another target,
         ABI or module prefix before anything is uploaded. *)
      (match preflight_identity conn ~manifest with
       | Ok () -> ()
       | Error m -> Unix.close fd; failwith m);

      (* 2. VERSIONS — active hot-patch check.
         ve_current <> None means this function's running impl_hash differs from
         the compiled-in baseline, i.e. a prior hot deploy is active. This is the
         normal state after any successful deploy; it does NOT indicate crash-restart
         drift (a restart would reset to baseline, making ve_current = None). *)
      send_line conn "VERSIONS";
      let versions = parse_versions conn in
      let patched = List.filter (fun ve -> ve.ve_current <> None) versions in
      if patched <> [] then begin
        Printf.printf "NOTE: %d function(s) have active hot patches (differ from compiled-in baseline):\n"
          (List.length patched);
        List.iter (fun ve ->
          Printf.printf "  %s: baseline=%s, running=%s\n"
            ve.ve_name ve.ve_baseline (Option.value ~default:"?" ve.ve_current)
        ) patched
      end;

      (* 3. ABI_QUERY — current slot state *)
      send_line conn "ABI_QUERY";
      let slots = parse_abi_query conn in
      let slot_map = Hashtbl.create 16 in
      List.iter (fun s -> Hashtbl.replace slot_map s.slot_name s) slots;

      (* Phase 9: GET_EPOCH — assign a monotonic epoch for this deploy batch.
         When provided_epoch > 0 (cluster deploy), the caller already fetched a
         shared epoch from the epoch-master node; skip the round-trip so all
         nodes in the batch share the same epoch.
         Old servers respond ERR unknown_command; fall back to epoch 0 (Phase 8). *)
      let hcr_epoch =
        if provided_epoch > 0 then provided_epoch
        else begin
          send_line conn "GET_EPOCH";
          match String.split_on_char ' ' (recv_line conn) with
          | ["EPOCH"; n] -> (match int_of_string_opt n with Some v -> v | None -> 0)
          | _            -> 0
        end
      in

      (* 4. Set-diff: the functions whose slot runs another impl_hash, the
         ones this deploy registers (new since the node's last restart), and
         the running slots that carry either kind of new function
         ([activation_set]). *)
      let prior =
        if old_manifest_path <> "" && Sys.file_exists old_manifest_path then
          Result.to_option (parse_manifest old_manifest_path)
        else None
      in
      let registered = Hashtbl.mem slot_map in
      let slot_hash n =
        match Hashtbl.find_opt slot_map n with Some s -> s.slot_impl_hash | None -> "" in
      (* Only ACTIVATE7 registers (D7a): not for a legacy manifest, nor
         under --no-cap-gate. *)
      let activate7 = chooses_activate7 ~no_cap_gate manifest in
      let new_slots = new_slots && activate7 in
      let carrier_path_why =
        if carrier_why <> "" then carrier_why
        else if not activate7 && no_cap_gate then "--no-cap-gate"
        else if not activate7 then "legacy manifest"
        else "--no-new-slots" in
      let declared =
        let candidates = List.exists (fun fm ->
            not (registered fm.fn_name)
            && List.mem fm.fn_name (Option.value ~default:[] manifest.slots)) manifest.functions in
        if not (new_slots && candidates) then fun _ -> false
        else match so_declared_slots so_path with
          | Ok names ->
            let t = Hashtbl.create 64 in
            List.iter (fun n -> Hashtbl.replace t n ()) names;
            Hashtbl.mem t
          | Error m ->
            Printf.printf "NOTE: cannot read the patch's slot table (%s): new functions ship inside their callers\n%!" m;
            fun _ -> false
      in
      let act = activation_set ~new_slots ~declared ~registered ~slot_hash ~prior manifest in
      let fallback =
        if act.registered_now = [] then act
        else activation_set ~new_slots:false ~declared ~registered ~slot_hash ~prior manifest in
      (match check_batch ~fallback act with
       | Ok () -> ()
       | Error m -> Unix.close fd; failwith m);
      registering := List.map (fun fm -> fm.fn_name) act.registered_now;
      if act.registered_now <> [] then
        Printf.printf "registering %d new function(s): %s\n%!" (List.length act.registered_now)
          (String.concat ", " !registering);
      List.iter print_endline
        (not_registered_note ~new_slots ~why:carrier_path_why
           (List.map (fun fm -> fm.fn_name) act.unreachable));
      let changed_slots = act.changed in
      let registered_now = act.registered_now in
      (* Callers that carry a function the server has no slot for (see
         [unslotted_carriers]), activated though their own hash is the
         running one. *)
      let carriers = act.carriers in
      List.iter (fun (c, via) ->
          Printf.printf "NOTE: redeploying %s: it carries %s, which has no slot in the running build\n" c via)
        carriers;
      let to_activate = List.filter (fun fm ->
          List.memq fm changed_slots || List.memq fm registered_now || List.mem_assoc fm.fn_name carriers)
          manifest.functions
      in
      let born fm = List.memq fm registered_now in

      if to_activate = [] then begin
        if act.unreachable <> [] then
          Printf.printf "No hot-deployable changes detected (the new functions have no running caller to carry them; a restart delivers them).\n%!"
        else
          Printf.printf "No changes detected — server is already up to date.\n%!";
        Unix.close fd;
        Ok 0
      end else begin
        Printf.printf "Deploying %d changed function(s)...\n%!" (List.length to_activate);

        (if not (Sys.file_exists new_schemas_path)
            && List.exists (fun fm -> String.ends_with ~suffix:"_dispatch" fm.fn_name) to_activate
         then begin Unix.close fd; failwith "actor hot deploy requires the patch's .schemas.json sidecar" end);
        let baseline = match running_schemas conn ~local_path:old_schemas_path with
          | Ok json -> json
          | Error m -> Unix.close fd; failwith m in
        let old_schemas_path = Filename.temp_file "march-running-schemas-" ".json" in
        schema_temp := Some old_schemas_path;
        Yojson.Safe.to_file old_schemas_path baseline;

        (* 5. sig_hash safety gate: new sig_hash must match old sig_hash (no ABI breaks).
           Exception: actor dispatch functions whose state schema changed AND whose actor
           exports a __migrate_<Actor> symbol are allowed to have a different sig_hash —
           the state migration path handles the ABI change safely. *)
        let dispatch_suffix = "_dispatch" in
        let has_migrate_exemption (fn_name : string) : bool =
          (* fn_name pattern: "Module.ActorName_dispatch" or "ActorName_dispatch" *)
          let base = match String.rindex_opt fn_name '.' with
            | Some i -> String.sub fn_name (i+1) (String.length fn_name - i - 1)
            | None   -> fn_name
          in
          let dlen = String.length dispatch_suffix in
          if String.length base > dlen &&
             String.sub base (String.length base - dlen) dlen = dispatch_suffix
          then begin
            let actor_name = String.sub base 0 (String.length base - dlen) in
            so_exports_symbol so_path ("__migrate_" ^ actor_name)
          end else false
        in
        let abi_violations = List.filter (fun fm ->
          match Hashtbl.find_opt slot_map fm.fn_name with
          | None -> false
          | Some slot ->
            slot.slot_sig_hash <> "" && fm.fn_sig_hash <> "" &&
            slot.slot_sig_hash <> fm.fn_sig_hash &&
            not (has_migrate_exemption fm.fn_name)
        ) to_activate in
        (if abi_violations <> [] then begin
          send_line conn "FRAME_PINS";
          if recv_line conn <> "FRAME_PINS 1" then begin
            Unix.close fd;
            failwith "signature-changing hot deploy requires per-frame version pinning: restart on a current server or use expand-contract"
          end
        end);
        (* A parameter's borrow mode changed (same types): never a hot
           deploy, whatever the callers and the epoch (see [mode_changes]). *)
        let modes = mode_changes ~slot_of:(Hashtbl.find_opt slot_map) ~to_activate in
        if modes <> [] then begin
          Printf.eprintf "error: %s\n" (mode_change_refusal modes);
          Printf.eprintf "error: deploy aborted, nothing was activated\n%!";
          Unix.close fd;
          raise (Failure (mode_change_refusal modes))
        end;
        (* A reflected function's body changed (same types): never a hot
           deploy either (see [logic_changes]). *)
        let logic =
          let prior =
            if old_manifest_path <> "" && Sys.file_exists old_manifest_path then
              Result.to_option (parse_manifest old_manifest_path)
            else None in
          (match logic_unknowns ~prior ~slot_of:(Hashtbl.find_opt slot_map) ~to_activate with
           | [] -> ()
           | names ->
             Printf.eprintf
               "warning: no manifest of the running build: cannot tell whether %s changed its type or \
                dropped a body its callers' proofs used; the patch's own proofs were re-checked\n%!"
               (String.concat ", " (List.map (Printf.sprintf "`%s`") names)));
          logic_changes ~prior ~slot_of:(Hashtbl.find_opt slot_map) ~to_activate in
        if logic <> [] then begin
          Printf.eprintf "error: %s\n" (logic_change_refusal logic);
          Printf.eprintf "error: deploy aborted, nothing was activated\n%!";
          Unix.close fd;
          raise (Failure (logic_change_refusal logic))
        end;
        (* Phase 8 — coordinated upgrade gate.
           For each sig-changed function, check whether all server-recorded callers
           are also being replaced in this deploy.  If the server has no caller data
           for a slot (old server / first deploy), we allow the change conservatively. *)
        let to_activate_set =
          List.fold_left (fun h fm -> Hashtbl.replace h fm.fn_name (); h)
            (Hashtbl.create 8) to_activate
        in
        let missing_callers = List.filter_map (fun fm ->
          match Hashtbl.find_opt slot_map fm.fn_name with
          | None -> None
          | Some slot ->
            let uncovered = List.filter
                (fun c -> not (Hashtbl.mem to_activate_set c))
                slot.slot_callers
            in
            if uncovered = [] then None
            else Some (fm.fn_name, uncovered)
        ) abi_violations in
        if missing_callers <> [] && hcr_epoch = 0 then begin
          (* Phase 8 hard block: Phase 9 not active, so old callers will see the new
             sig immediately.  Require all callers to be in this batch. *)
          Printf.eprintf "error: function signature changed but not all callers are in this deploy:\n\n";
          List.iter (fun (fn_name, callers) ->
            Printf.eprintf "  %s — uncovered caller(s):\n" fn_name;
            List.iter (fun c -> Printf.eprintf "    %s\n" c) callers
          ) missing_callers;
          Printf.eprintf "\nInclude the missing modules in this deploy, or use expand-contract:\n";
          Printf.eprintf "  1. Add B.foo_v2 alongside B.foo, update callers, deploy together\n";
          Printf.eprintf "  2. In a later deploy, remove B.foo\n\n";
          Printf.eprintf "See specs/plans/2026-06-26-hcr-cross-module-versioning.md\n\n";
          Printf.eprintf "error: deploy aborted\n";
          Unix.close fd;
          Error "function signature changed — refusing to deploy"
        end else begin
          (* Phase 9 active (hcr_epoch > 0): missing callers are safe — old callers
             route to the previous ring slot via epoch-tagged dispatch until their
             next deploy.  Emit a warning naming the in-flight callers. *)
          if missing_callers <> [] then begin
            Printf.eprintf "Warning: function signature changed — old callers will continue\n";
            Printf.eprintf "  calling compatible versions while their old frames remain active:\n";
            List.iter (fun (fn_name, callers) ->
              Printf.eprintf "  %s — old caller(s): %s\n"
                fn_name (String.concat ", " callers)
            ) missing_callers
          end;
          if abi_violations <> [] && missing_callers = [] then
            Printf.printf "Coordinated upgrade: sig_hash changed, all callers covered.\n%!";

          (* Phase 5C Part B, Task 4: capability monotonicity gate.
             Absent baseline (first deploy ever) ⇒ permissive, matching the
             old_schemas_path <> "" precedent above — log a note and proceed. *)
          let prior_manifest_opt =
            if old_manifest_path <> "" && Sys.file_exists old_manifest_path then
              match parse_manifest old_manifest_path with
              | Ok m -> Some m
              | Error _ -> None
            else None
          in
          (* Granularity revision (2026-07-04): scope the monotonicity gate to
             the functions actually being activated (to_activate), not the
             whole-artifact union — the union is dominated by the linked
             stdlib and is app-invariant, so it can't discriminate a real
             widening. For each activated function, compare its new own-caps
             to that SAME function's own-caps in the prior baseline ([] if
             the function is new relative to the baseline). *)
          (match prior_manifest_opt with
          | None ->
            Printf.printf
              "NOTE: no prior capability baseline found — capability widening gate is permissive for this deploy (legacy/first deploy).\n%!"
          | Some _ ->
            let (prior_caps, new_caps) =
              compute_scoped_caps ~to_activate ~prior:prior_manifest_opt
            in
            let widening = compute_cap_widening ~prior:prior_caps ~new_caps in
            let narrowing = compute_cap_narrowing ~prior:prior_caps ~new_caps in
            if narrowing <> [] then
              Printf.printf "NOTE: this deploy narrows capability authority (allowed): %s\n%!"
                (String.concat ", " narrowing);
            if widening <> [] then begin
              (* Phase 5C Part B, Task 5: --grant-cap authorizes specific
                 widenings (subsumption-matched, not exact string match). *)
              let ungranted = filter_granted_widening ~widening ~grant_caps in
              let granted_caps = List.filter (fun c -> not (List.mem c ungranted)) widening in
              List.iter (fun cap ->
                let covering_grant =
                  match List.find_opt (fun g -> March_caps.Cap_lattice.cap_subsumes g cap) grant_caps with
                  | Some g -> g
                  | None -> cap
                in
                Printf.printf "  granted widening: %s (via --grant-cap %s)\n%!" cap covering_grant
              ) granted_caps;
              if ungranted <> [] then begin
                let attributed = attribute_widening to_activate ungranted in
                print_widening_diagnostic ~prior_caps ~attributed ();
                Unix.close fd;
                raise (Failure "capability widening — deploy aborted")
              end
            end);
          (* DD build step 10: the per-role gate.  A role's closure is
             everything its code reaches, so a patch that only calls an
             existing, more powerful helper widens it even when no changed
             function's own caps did.  The baseline file is the whole prior
             manifest (save_manifest_baseline), ROLE lines included. *)
          if role_gate ~prior:prior_manifest_opt ~current:manifest ~grant_caps then begin
            Unix.close fd;
            raise (Failure "role capability widening — deploy aborted")
          end;

          (* 6. CAS_PUT the .so if not already present *)
          (* cas_hash is the compiler's *compilation hash* (blake3 of
             impl_hash+target+identities+flags, March_cas.Cas.compilation_hash),
             the CAS key, NOT a digest of the .so bytes.  Integrity rests on
             ACTIVATE7's signed so_blake3, the blake3 of the bytes uploaded here,
             which the server checks before it maps anything (review
             2026-10-04, dd12 P1: before it, whoever could write a node's CAS
             chose what a signed line loaded). *)
          let cas_hash = manifest.cas_hash in
          (* The digest of the bytes this deploy signs (ACTIVATE7) and
             uploads: computed once, from the file uploaded. *)
          let so_digest = artifact_digest so_path in
          if not (cas_check ~digest:so_digest conn cas_hash) then begin
            Printf.printf "Uploading artifact %s...\n%!" so_path;
            cas_put ~digest:so_digest conn cas_hash so_path;
            Printf.printf "Artifact uploaded.\n%!"
          end else
            Printf.printf "Artifact already on server (cache hit).\n%!";

          (* Observe R10: the text of the versions this deploy moves between,
             before the switch, so SOURCE never names a new hash it cannot
             show.  Only when $MARCH_DEBUG_POLICY allows SOURCE. *)
          let src_hashes =
            List.concat_map (fun fm ->
                fm.fn_impl_hash
                :: (match Hashtbl.find_opt slot_map fm.fn_name with
                    | Some sl -> [ sl.slot_impl_hash ]
                    | None -> []))
              to_activate in
          let n_src = upload_sources conn src_hashes in
          if n_src > 0 then Printf.printf "Uploaded source of %d function version(s).\n%!" n_src;

          (* Phase 5: load actor state schemas for compat checking and migrate_required flag *)
          let old_schemas =
            if old_schemas_path <> "" then Schema_diff.parse_schemas_file old_schemas_path
            else []
          in
          let new_schemas =
            if new_schemas_path <> "" then Schema_diff.parse_schemas_file new_schemas_path
            else []
          in
          let actor_diffs = Schema_diff.diff_schemas old_schemas new_schemas in

          (* Abort if any actor has a compat violation and no migrate_state is present *)
          let compat_errors = List.filter_map (fun d ->
              let compat = match List.assoc_opt d.Schema_diff.actor new_schemas with
                | Some s -> s.Schema_diff.compat | None -> "full" in
              match Schema_diff.check_compat compat d.Schema_diff.changes with
              | Ok () -> None
              | Error msg ->
                let actor_mangled = String.map (fun c -> if c = '.' then '_' else c)
                    d.Schema_diff.actor in
                let migrate_sym = "__migrate_" ^ actor_mangled in
                if so_exports_symbol so_path migrate_sym then None
                else Some (d.Schema_diff.actor,
                           msg ^ Schema_diff.not_derived_note new_schemas d.Schema_diff.actor)
            ) actor_diffs
          in
          List.iter (fun d ->
              Option.iter (Printf.printf "%s\n%!")
                (Schema_diff.derived_note new_schemas d.Schema_diff.actor)) actor_diffs;
          if compat_errors <> [] then begin
            List.iter (fun (actor, msg) ->
              Printf.eprintf "forge deploy hot: actor %s — %s\n" actor msg
            ) compat_errors;
            Printf.eprintf "Provide a migrate_state function (or a migrate clause, or --drop) so the live state is converted.\n";
            Unix.close fd;
            raise (Failure "compat violation — deploy aborted")
          end;

          (* DD step 6 (plan 6.3, II.4.8): which actors' message types changed
             (a running handler removed, or its parameters changed).  Such an
             actor's deploy sends migrate bit 2 (ACTIVATE5): old-format
             messages it dequeues after advancing go through its
             <actor>_migrate_msg, whose old type must be the running
             version's handlers, else they are dropped and counted. *)
          let msgs_changed_actors =
            List.filter_map (fun (actor, (ns : Schema_diff.actor_schema)) ->
                match List.assoc_opt actor old_schemas with
                | Some { Schema_diff.handlers = Some oh; _ } ->
                  (match ns.Schema_diff.handlers with
                   | Some nh when Schema_diff.messages_changed ~old_h:oh ~new_h:nh ->
                     Some (actor, oh, ns.Schema_diff.migrate_msg_from)
                   | _ -> None)
                | _ -> None) new_schemas in
          let mm_errors = List.filter_map (fun (actor, oh, from) ->
              match from with
              | None ->
                Printf.printf
                  "  NOTE: %s's message type changed and it has no %s_migrate_msg: \
                   old-format messages will be dropped and counted (write one with \
                   `forge hot-reload migrate-msg-stub %s`)\n%!"
                  actor (String.uncapitalize_ascii actor) actor;
                None
              | Some f when Schema_diff.same_message_type f oh -> None
              | Some _ -> Some actor) msgs_changed_actors in
          if mm_errors <> [] then begin
            List.iter (fun actor ->
              Printf.eprintf
                "forge deploy hot: actor %s — %s_migrate_msg's old type does not match \
                 the running version's handlers\n" actor (String.uncapitalize_ascii actor)
            ) mm_errors;
            Unix.close fd;
            raise (Failure "migrate_msg old-type mismatch — deploy aborted")
          end;
          let msgs_changed actor =
            List.exists (fun (a, _, _) -> a = actor) msgs_changed_actors in

          (* H7: every constructor the running version and this build both
             name must carry the same actor-message tag, or a message the
             running version built is misread by the new dispatch (a
             hash-collision probe moved it).  Checked on every deploy, not
             only one with contracts: it is a property of the two builds. *)
          let tag_findings =
            List.concat_map (fun (actor, (ns : Schema_diff.actor_schema)) ->
                match List.assoc_opt actor old_schemas with
                | None -> []
                | Some os ->
                  List.map (fun f -> (actor, f)) (Schema_diff.tag_check ~old_s:os ~new_s:ns))
              new_schemas in
          (* Never silent: one line per reason, naming every actor it covers
             (a baseline from an older compiler covers the stdlib's too). *)
          let unrecorded = List.filter_map (function
              | (a, Schema_diff.Tags_unrecorded why) -> Some (why, a) | _ -> None) tag_findings in
          List.iter (fun why ->
              let actors = List.filter_map (fun (w, a) -> if w = why then Some a else None)
                  unrecorded in
              Printf.printf "  NOTE: actor-message tags not compared for %s: %s\n%!"
                (String.concat ", " actors) why)
            (List.sort_uniq compare (List.map fst unrecorded));
          let tag_moved = List.filter_map (function
              | (actor, Schema_diff.Tag_moved { ctor; old_tag; new_tag }) ->
                Some (Schema_diff.tag_moved_message ~actor ~ctor ~old_tag ~new_tag)
              | _ -> None) tag_findings in
          if tag_moved <> [] then begin
            List.iter (Printf.eprintf "forge deploy hot: %s\n") tag_moved;
            Unix.close fd;
            raise (Failure "actor-message tag moved — deploy aborted")
          end;

          (* Gap #3: migration VC — shell out to march --check-migration. *)
          let march_bin =
            Option.value (Sys.getenv_opt "MARCH_BIN")
              ~default:(Filename.concat (Sys.getcwd ()) "_build/default/bin/main.exe")
          in
          (* Any contract the running version or the new one records
             (an @invariant, a state field's refinement, a handler
             parameter's, or one that could not be written down) needs the
             check: a deploy that only strengthens one must prove the old
             contract implies the new one
             (specs/todos/2026-11-04-hcr-refinement-strengthening-unchecked.md). *)
          let has_contract (_, (s : Schema_diff.actor_schema)) =
            s.invariant <> None || s.unsupported
            || List.exists (fun (f : Schema_diff.field) -> f.refine <> None) s.state_fields
            || List.exists (fun (h : Schema_diff.ctor) -> List.exists Option.is_some h.refines)
                 (Option.value ~default:[] s.handlers)
          in
          let needs_vc_check =
            List.exists has_contract new_schemas || List.exists has_contract old_schemas
          in
          (* --drop: every named field must be one this build's derived
             migration dropped by that consent, recorded in the signed
             schemas (so the server audits it).  A --drop that drops nothing
             is a mistake (a typo, a field that was kept), not a no-op. *)
          (match Schema_diff.unused_drops new_schemas drop with
           | [] -> ()
           | missing ->
             Unix.close fd;
             raise (Failure (Printf.sprintf
                               "--drop %s: the patch's derived migration does not drop it (the \
                                field is kept, read by a migrate clause, not in that actor, or the \
                                patch was not built with this --drop) — deploy aborted"
                               (String.concat "," missing))));
          if drop <> [] then
            Printf.eprintf "warning: --drop %s: the running data in these fields is discarded; \
                            the server's audit log records it\n%!" (String.concat "," drop);
          if needs_vc_check && old_schemas_path <> "" && new_schemas_path <> ""
             && entry_path = "" then begin
            Unix.close fd;
            raise (Failure "an actor contract needs the migration check, but the build's \
                            entry file is unknown — deploy aborted")
          end;
          if needs_vc_check && old_schemas_path <> "" && new_schemas_path <> ""
             && not (Sys.file_exists march_bin) then begin
            (* Never skipped silently: the check is what makes the contracts
               the new code assumes true of the live state. *)
            Unix.close fd;
            raise (Failure (Printf.sprintf
                              "an actor contract needs the migration check, but the compiler \
                               was not found at %s (set MARCH_BIN) — deploy aborted" march_bin))
          end;
          if needs_vc_check && old_schemas_path <> "" && new_schemas_path <> "" then begin
            (* The override must be the one built into the patch, so the
               server's audit line records it: a pre-built .so whose schemas
               do not carry a named law is refused, not overridden here. *)
            (match Schema_diff.unembedded_overrides new_schemas accept_unproved with
             | [] -> ()
             | missing ->
               Unix.close fd;
               raise (Failure (Printf.sprintf
                                 "--accept-unproved %s is not built into the patch's schemas \
                                  (rebuild it with forge, or march --accept-unproved, so the \
                                  override is signed and audited) — deploy aborted"
                                 (String.concat "," missing))));
            if accept_unproved <> [] then
              Printf.eprintf "warning: --accept-unproved %s: these laws may deploy unproved; \
                              the server's audit log records it\n%!"
                (String.concat "," accept_unproved);
            let cmd = Printf.sprintf "%s --check-migration --prior-schema %s --new-schema %s %s"
                (Filename.quote march_bin)
                (Filename.quote old_schemas_path)
                (Filename.quote new_schemas_path)
                (Filename.quote entry_path)
            in
            (match Unix.system cmd with
            | Unix.WEXITED 0 -> ()
            | Unix.WEXITED _ ->
              Unix.close fd;
              raise (Failure "migration VC failed — deploy aborted")
            | _ ->
              Unix.close fd;
              raise (Failure "march --check-migration abnormal exit — deploy aborted"))
          end;

          (* 7. Sign + ACTIVATE each changed function *)
          let _ = signing_pubkey in  (* public key already embedded in server binary *)
          let activated = ref 0 in
          let failed = ref 0 in

          (* Send BEGIN_BATCH so the server stages activations atomically *)
          send_line conn "BEGIN_BATCH";
          let begin_resp = recv_line conn in
          let batch_mode = String.length begin_resp >= 2 && String.sub begin_resp 0 2 = "OK" in
          if not batch_mode then
            Printf.eprintf
              "  warning: server does not support BEGIN_BATCH — activations are non-atomic\n%!";

          List.iter (fun fm ->
            (* Phase 5: determine migrate_required for actor dispatch functions *)
            let dispatch_suffix = "_dispatch" in
            let dlen = String.length dispatch_suffix in
            let flen = String.length fm.fn_name in
            let migrate_required =
              if flen > dlen && String.sub fm.fn_name (flen - dlen) dlen = dispatch_suffix
              then
                let actor_name = String.sub fm.fn_name 0 (flen - dlen) in
                match List.find_opt (fun d -> d.Schema_diff.actor = actor_name) actor_diffs with
                | None -> 0
                | Some d ->
                  let compat = match List.assoc_opt actor_name new_schemas with
                    | Some s -> s.Schema_diff.compat | None -> "full" in
                  (match Schema_diff.check_compat compat d.Schema_diff.changes with
                  | Ok () ->
                    if Schema_diff.requires_migration d.Schema_diff.changes then 1 else 0
                  | Error _ -> 1)
              else 0
            in
            let migrate_required =
              if flen > dlen && String.sub fm.fn_name (flen - dlen) dlen = dispatch_suffix
                 && msgs_changed (String.sub fm.fn_name 0 (flen - dlen))
              then migrate_required lor 2 else migrate_required in
            (* A function registered now has no earlier state or messages to
               migrate (the node refuses a born unit with a migrate flag,
               ERR bad_migrate). *)
            let migrate_required = if born fm then 0 else migrate_required in
            (* Protocol v3/v4: migrate_required is also signed so it can't be
               forged between the signature and the server.

               Phase 5C Part C, Task C4 (revised 2026-07-04 for granularity):
               emit the cap_root-admitting verb (today ACTIVATE7, which also
               signs the artifact's bytes) when this manifest carries
               per-fn caps= fields and the operator hasn't forced the legacy
               path with --no-cap-gate. A genuinely pre-Phase-5C legacy
               manifest (no fn line anywhere carries caps=) always falls back
               to ACTIVATE3, since there is no per-fn cap data to admit
               against. Each activated function now sends its OWN cap_root,
               computed from its OWN caps — never the whole-artifact union. *)
            let callers_sorted = List.sort String.compare fm.fn_callers in
            let callers_csv = String.concat "," callers_sorted in
            let epoch_n = if hcr_epoch > 0 then hcr_epoch else 0 in
            let use_activate4 = activate7 in
            if not use_activate4 && (not (is_legacy_manifest manifest)) && no_cap_gate then
              Printf.printf
                "  NOTE: %s — --no-cap-gate forces legacy ACTIVATE3 (capability admission skipped)\n%!"
                fm.fn_name
            else if not use_activate4 then
              Printf.printf
                "  NOTE: %s — legacy manifest (no caps= fields) — emitting ACTIVATE3\n%!"
                fm.fn_name;
            if use_activate4 then begin
              let fn_caps_sorted = List.sort String.compare fm.fn_caps in
              let caps_csv = String.concat "," fn_caps_sorted in
              let this_cap_root = fn_cap_root fm.fn_caps in
              (* ACTIVATE7: the signed digest of the bytes (so_blake3), with
                 the ROLE blocks when the manifest has ROLE lines (the
                 server's per-role admission).  Always v7: a server that
                 cannot check the bytes answers ERR unknown_command, and an
                 older verb would ask it to load bytes nobody signed. *)
              let role_fields =
                if manifest.roles <> [] then Some (role_blocks manifest.roles) else None in
              let (signed, wire_head) =
                build_activate7_lines ~name:fm.fn_name ~impl:fm.fn_impl_hash ~cas:cas_hash
                  ~so:so_digest ~migrate:migrate_required ~epoch:epoch_n ~cap_root:this_cap_root
                  ?role_caps:(Option.map fst role_fields) ~callers_csv ()
              in
              let sig_bytes = March_ed25519.Ed25519.sign_str signed sk in
              let sig_b64 = March_ed25519.Ed25519.sig_to_base64 sig_bytes in
              let cmd =
                activate7_command ~wire_head ~sig_b64 ~so:so_digest ~migrate:migrate_required
                  ~epoch:epoch_n ~cap_root:this_cap_root ~caps_csv ?roles:role_fields
                  ~callers_csv () in
              let cmd = as_release conn ~sk cmd in
              let resp = send_waiting ~send_line ~recv_line conn cmd in
              if String.length resp >= 2 && String.sub resp 0 2 = "OK" then begin
                Printf.printf "  activated: %s\n%!" fm.fn_name;
                incr activated
              end else if resp = "ERR unknown_command" then begin
                Printf.eprintf
                  "  FAILED %s: server predates signed artifact digests (ACTIVATE7); upgrade the server binary\n%!"
                  fm.fn_name;
                incr failed
              end else if resp = "ERR artifact_digest" then begin
                Printf.eprintf
                  "  FAILED %s: artifact_digest — the bytes the server holds under %s are not the ones this deploy signed (replaced after the upload?); deploy rejected, re-run\n%!"
                  fm.fn_name cas_hash;
                incr failed
              end else if resp = "ERR role_cap_tamper" then begin
                Printf.eprintf
                  "  FAILED %s: role_cap_tamper — a server-recomputed role closure root did not match the signed value; deploy rejected\n%!"
                  fm.fn_name;
                incr failed
              end else if String.length resp >= 20 && String.sub resp 0 20 = "ERR role_cap_policy " then begin
                (match String.split_on_char ' ' resp with
                 | [_; _; role; cap] ->
                   Printf.eprintf
                     "  FAILED %s: role %s's capability closure reaches %s, which this node's capability policy does not allow; deploy rejected\n%!"
                     fm.fn_name role cap
                 | _ -> Printf.eprintf "  FAILED %s: %s\n%!" fm.fn_name resp);
                incr failed
              end else if resp = "ERR cap_tamper" then begin
                Printf.eprintf
                  "  FAILED %s: cap_tamper — server-recomputed cap_root did not match the signed value; deploy rejected\n%!"
                  fm.fn_name;
                incr failed
              end else if String.length resp >= 15 && String.sub resp 0 15 = "ERR cap_policy " then begin
                Printf.eprintf
                  "  FAILED %s: %s — deploy rejected by node capability policy\n%!"
                  fm.fn_name resp;
                incr failed
              end else if String.length resp >= 9 && String.sub resp 0 9 = "ERR slot_" then begin
                Printf.eprintf "  FAILED %s: %s\n%!" fm.fn_name resp;
                slot_refused := Some resp;
                incr failed
              end else begin
                Printf.eprintf "  FAILED %s: %s\n%!" fm.fn_name
                  (Option.value (describe_release_refusal resp) ~default:resp);
                incr failed
              end
            end else begin
              if migrate_required land 2 <> 0 then
                Printf.printf
                  "  NOTE: %s — ACTIVATE3 cannot say the message type changed: \
                   old-format messages will run on the new handlers\n%!" fm.fn_name;
              let migrate_required = migrate_required land 1 in
              let (signed, wire_head) =
                build_activate3_lines ~name:fm.fn_name ~impl:fm.fn_impl_hash ~cas:cas_hash
                  ~migrate:migrate_required ~epoch:epoch_n ~callers_csv
              in
              let sig_bytes = March_ed25519.Ed25519.sign_str signed sk in
              let sig_b64 = March_ed25519.Ed25519.sig_to_base64 sig_bytes in
              let cmd = Printf.sprintf "%s %s %d epoch:%d callers:%s"
                wire_head sig_b64 migrate_required epoch_n callers_csv in
              let cmd = as_release conn ~sk cmd in
              let resp = send_waiting ~send_line ~recv_line conn cmd in
              if String.length resp >= 2 && String.sub resp 0 2 = "OK" then begin
                Printf.printf "  activated: %s\n%!" fm.fn_name;
                incr activated
              end else if resp = "ERR unknown_command" then begin
                Printf.eprintf
                  "  FAILED %s: server predates protocol v3 — restart the server binary\n%!"
                  fm.fn_name;
                incr failed
              end else begin
                Printf.eprintf "  FAILED %s: %s\n%!" fm.fn_name
                  (Option.value (describe_release_refusal resp) ~default:resp);
                incr failed
              end
            end
          ) to_activate;

          (* Commit or rollback the batch *)
          if batch_mode then begin
            if !failed = 0 then begin
              let commit_resp =
                send_waiting ~send_line ~recv_line conn "COMMIT_BATCH" in
              let n_expected = List.length to_activate in
              let commit_ok =
                try
                  Scanf.sscanf commit_resp "OK %d" (fun n -> n = n_expected)
                with _ -> false
              in
              if not commit_ok then begin
                Printf.eprintf "  COMMIT_BATCH failed: %s\n%!" commit_resp;
                (match String.split_on_char ' ' commit_resp with
                 | "ERR" :: "migration_check" :: actor :: rest ->
                   Printf.eprintf
                     "  refused: %s's new migrate_state fails on its live state (%s); \
                      nothing was activated\n%!" actor (String.concat " " rest)
                 | "ERR" :: w :: _ when String.length w >= 5 && String.sub w 0 5 = "slot_" ->
                   slot_refused := Some commit_resp
                 | _ -> ());
                failed := !activated  (* mark all as failed *)
              end
            end else begin
              send_line conn "ROLLBACK_BATCH";
              ignore (recv_line conn);
              Printf.eprintf
                "  Rolled back: %d function(s) failed, server state unchanged.\n%!" !failed
            end
          end;

          Unix.close fd;

          if !failed = 0 then begin
            Printf.printf "Deploy complete: %d function(s) activated.\n%!" !activated;
            Ok !activated
          end else
            Error (Printf.sprintf "%d function(s) failed to activate" !failed)
        end
      end
    with
    | Failure m -> Error m
    | Unix_error (e, fn, _) ->
      Error (Printf.sprintf "%s: %s" fn (Unix.error_message e))))
  in
  result
  in
  match !slot_refused with
  | Some resp when new_slots ->
    let msg =
      Option.value ~default:resp
        (slot_refusal_message ~backend:`Ssh ~node:ssh_host ~env ~names:!registering resp) in
    Printf.eprintf "%s\n%!" msg;
    run ~tunnel ~ssh_host ~remote_socket ~signing_pubkey ~sk ~manifest ~so_path ~old_schemas_path
      ~new_schemas_path ~entry_path ~old_manifest_path ~provided_epoch ~grant_caps ~no_cap_gate
      ~accept_unproved ~drop ~new_slots:false ~env ~carrier_why:"the node could not register them" ()
  | _ -> result

(* ─── Status: VERSIONS_DETAIL dashboard ─────────────────────────────────── *)

type detail_slot = {
  ds_id           : int;
  ds_name         : string;
  ds_impl_hash    : string;
  ds_activated_at : int64;   (* Unix ms; 0 = never activated (baseline) *)
  ds_signer       : string;  (* 64-char hex pubkey, or "(none)" if baseline *)
  ds_epoch        : int;     (* Phase 9: deploy epoch; 0 = pre-Phase-9 or baseline *)
}

(** VERSIONS_DETAIL: the SLOT lines, plus every other line before END
    (a current server adds [RESTORED ...], plan 6.5). *)
let rec parse_versions_detail conn = fst (parse_versions_detail_full conn)

and parse_versions_detail_full conn : detail_slot list * string list =
  let slots = ref [] in
  let others = ref [] in
  let rec loop () =
    let line = recv_line conn in
    if line = "END" then (List.rev !slots, List.rev !others)
    else begin
      if not (String.length line >= 5 && String.sub line 0 5 = "SLOT ") then others := line :: !others;
      (match String.split_on_char ' ' line with
       | "SLOT" :: id_s :: name :: impl_h :: ts_s :: signer :: rest ->
         let epoch = match rest with
           | ep_s :: _ -> (match int_of_string_opt ep_s with Some v -> v | None -> 0)
           | [] -> 0
         in
         (match int_of_string_opt id_s, Int64.of_string_opt ts_s with
          | Some id, Some ts ->
            slots := { ds_id = id; ds_name = name; ds_impl_hash = impl_h;
                       ds_activated_at = ts; ds_signer = signer;
                       ds_epoch = epoch } :: !slots
          | _ -> ())
       | _ -> ());
      loop ()
    end
  in
  loop ()

let format_elapsed_ms (ts_ms : int64) : string =
  if ts_ms = 0L then "never (baseline)"
  else begin
    let now_ms = Int64.of_float (Unix.gettimeofday () *. 1000.0) in
    let diff_ms = Int64.sub now_ms ts_ms in
    let diff_s = Int64.to_int (Int64.div diff_ms 1000L) in
    if diff_s < 0 then "just now"
    else if diff_s < 60 then Printf.sprintf "%ds ago" diff_s
    else if diff_s < 3600 then Printf.sprintf "%dm ago" (diff_s / 60)
    else if diff_s < 86400 then Printf.sprintf "%dh ago" (diff_s / 3600)
    else Printf.sprintf "%dd ago" (diff_s / 86400)
  end

(** The PINS answer (plan II.4.7): [EPOCH …] and [COUNTERS …] lines up to
    [END].  An older server answers [ERR unknown_command]: no lines. *)
let read_pins conn : string list =
  let rec loop acc =
    let line = recv_line conn in
    if line = "END" then List.rev acc
    else if String.length line >= 4 && String.sub line 0 4 = "ERR " then List.rev acc
    else loop (line :: acc)
  in
  loop []

(** The COMPACT answer (distributed-deploys build step 10, plan 6.5):
    ["STACK entries:<n> functions:<m> deploys:<d> artifacts:<k> cas_bytes:<b>"].
    [None] for anything else (an older server answers [ERR unknown_command]). *)
type stack_size = {
  st_entries : int; st_functions : int; st_deploys : int;
  st_artifacts : int; st_cas_bytes : int;
}

let parse_compact (resp : string) : stack_size option =
  try
    Scanf.sscanf resp "STACK entries:%d functions:%d deploys:%d artifacts:%d cas_bytes:%d%!"
      (fun e f d a b ->
         Some { st_entries = e; st_functions = f; st_deploys = d;
                st_artifacts = a; st_cas_bytes = b })
  with _ -> None

let human_bytes (b : int) : string =
  if b < 1024 then Printf.sprintf "%d B" b
  else if b < 1024 * 1024 then Printf.sprintf "%.1f KiB" (float_of_int b /. 1024.)
  else Printf.sprintf "%.1f MiB" (float_of_int b /. 1048576.)

(** The status line for a node's patch stack: what the reconciler weighs
    when it decides to rebuild the build's base image (no rebuild here). *)
let describe_stack (st : stack_size) : string =
  if st.st_entries = 0 then "no hot patches persisted (the node runs its base build)"
  else
    Printf.sprintf "%d persisted patch%s over %d deploy%s (%d function%s), %d artifact%s, %s in the CAS"
      st.st_entries (if st.st_entries = 1 then "" else "es")
      st.st_deploys (if st.st_deploys = 1 then "" else "s")
      st.st_functions (if st.st_functions = 1 then "" else "s")
      st.st_artifacts (if st.st_artifacts = 1 then "" else "s")
      (human_bytes st.st_cas_bytes)

(** The SLOTS answer (runtime slot registration):
    ["SLOTS base:<n> added:<n> max:<n> slot_bytes:<n> images:<n>"]. [base]
    is the slots the build was linked with, [added] those registered at
    deploy time since start, [max] the most [added] can reach, [images] the
    patch images mapped. [None] for anything else (an older server answers
    [ERR unknown_command]). *)
type slot_usage = { base : int; added : int; max : int; slot_bytes : int; images : int }

let parse_slots (resp : string) : slot_usage option =
  try
    Scanf.sscanf resp "SLOTS base:%d added:%d max:%d slot_bytes:%d images:%d%!"
      (fun base added max slot_bytes images -> Some { base; added; max; slot_bytes; images })
  with _ -> None

(** One status line: ["Slots: 412 base, 37 added; 90 patch images mapped"]. *)
let render_slot_usage (u : slot_usage) : string =
  Printf.sprintf "Slots: %d base, %d added; %d patch image%s mapped"
    u.base u.added u.images (if u.images = 1 then "" else "s")

(** The table is nearly full: [added * 10 >= max * 9].  A node that reports
    no table ([max] 0) is never full. *)
let slots_nearly_full (u : slot_usage) : bool = u.max > 0 && u.added * 10 >= u.max * 9

let run_status ?(env="") () : (unit, string) result =
  match Project.load () with
  | Error m -> Error m
  | Ok proj ->
    match proj.Project.hot_reload with
    | None -> Error "no [hot-reload] section in forge.toml"
    | Some hr ->
      (* Collect the server list to query: env filter → hr_envs → single host *)
      let servers : Project.hot_reload_env list =
        if env <> "" then
          List.filter (fun e -> e.Project.hre_name = env) hr.Project.hr_envs
        else if hr.Project.hr_envs <> [] then hr.Project.hr_envs
        else if hr.Project.hr_ssh_host <> "" then
          [{ Project.hre_name = "default";
             hre_ssh_host = hr.Project.hr_ssh_host;
             hre_socket   = hr.Project.hr_socket;
             hre_public_key = hr.Project.hr_public_key }]
        else []
      in
      if servers = [] then
        Error "[hot-reload] ssh_host is required"
      else begin
        let multi_node = List.length servers > 1 in
        let pins_by_node : (string, string list) Hashtbl.t = Hashtbl.create 4 in
        let stack_by_node : (string, stack_size) Hashtbl.t = Hashtbl.create 4 in
        let slots_by_node : (string, slot_usage) Hashtbl.t = Hashtbl.create 4 in
        let query_server (srv : Project.hot_reload_env) =
          let local = fresh_sock "march_status" in
          Printf.printf "Connecting to %s...\n%!" srv.Project.hre_ssh_host;
          let (pid, _) = open_tunnel ~ssh_host:srv.Project.hre_ssh_host
                                     ~remote_socket:srv.Project.hre_socket
                                     ~local_socket:local in
          let result =
            try
              let fd = connect_socket local in
              let conn = conn_of_fd fd in
              send_line conn "VERSIONS_DETAIL";
              let slots = parse_versions_detail conn in
              send_line conn "PINS";
              let pins = read_pins conn in
              send_line conn "COMPACT";
              (match parse_compact (recv_line conn) with
               | Some st -> Hashtbl.replace stack_by_node srv.Project.hre_name st
               | None -> ());
              send_line conn "SLOTS";
              (match parse_slots (recv_line conn) with
               | Some u -> Hashtbl.replace slots_by_node srv.Project.hre_name u
               | None -> ());
              Unix.close fd;
              Hashtbl.replace pins_by_node srv.Project.hre_name pins;
              Ok (srv.Project.hre_name, slots)
            with
            | Failure m -> Error m
            | Unix_error (e, fn, _) ->
              Error (Printf.sprintf "%s: %s" fn (Unix.error_message e))
          in
          close_tunnel pid local;
          result
        in
        let node_results = List.map query_server servers in
        let errors = List.filter_map (function Error m -> Some m | Ok _ -> None) node_results in
        if errors <> [] then
          Error (String.concat "; " errors)
        else begin
          let nodes = List.filter_map (function Ok x -> Some x | Error _ -> None) node_results in
          let all_slots = List.concat_map (fun (_, slots) -> slots) nodes in
          if all_slots = [] then
            Printf.printf "(no registered functions)\n%!"
          else begin
            (* Detect cross-node drift: functions where impl_hash differs between nodes *)
            let drifted = Hashtbl.create 8 in
            if multi_node then begin
              let fn_names = List.sort_uniq compare (List.map (fun ds -> ds.ds_name) all_slots) in
              List.iter (fun fn_name ->
                let hashes = List.filter_map
                  (fun ds -> if ds.ds_name = fn_name then Some ds.ds_impl_hash else None)
                  all_slots in
                let unique = List.sort_uniq compare hashes in
                if List.length unique > 1 then Hashtbl.replace drifted fn_name ()
              ) fn_names
            end;
            let n_drifted = Hashtbl.length drifted in

            let col_node = if multi_node then 12 else 0 in
            let col_fn   = 42 in
            let col_hash = 14 in
            let col_ep   = 6 in
            let col_age  = 18 in
            let sep_w = col_fn + col_hash + col_ep + col_age + 20
                        + (if multi_node then col_node + 2 else 0) in

            if multi_node then
              Printf.printf "%-*s  %-*s  %-*s  %-*s  %-*s  %s\n"
                col_node "Node" col_fn "Function" col_hash "impl_hash"
                col_ep "epoch" col_age "activated" "signer"
            else
              Printf.printf "%-*s  %-*s  %-*s  %-*s  %s\n"
                col_fn "Function" col_hash "impl_hash" col_ep "epoch"
                col_age "activated" "signer";
            Printf.printf "%s\n" (String.make sep_w '-');

            List.iter (fun (node_name, slots) ->
              List.iter (fun ds ->
                let hash_short =
                  if String.length ds.ds_impl_hash >= 8
                  then String.sub ds.ds_impl_hash 0 8 ^ "..."
                  else ds.ds_impl_hash
                in
                let signer_short =
                  if ds.ds_signer = "(none)" then "(baseline)"
                  else if String.length ds.ds_signer >= 8
                       then String.sub ds.ds_signer 0 8 ^ "..."
                  else ds.ds_signer
                in
                let drift_marker =
                  if Hashtbl.mem drifted ds.ds_name then "  ← drift" else ""
                in
                if multi_node then
                  Printf.printf "%-*s  %-*s  %-*s  %-*d  %-*s  %s%s\n"
                    col_node node_name col_fn ds.ds_name
                    col_hash hash_short col_ep ds.ds_epoch
                    col_age (format_elapsed_ms ds.ds_activated_at)
                    signer_short drift_marker
                else
                  Printf.printf "%-*s  %-*s  %-*d  %-*s  %s\n"
                    col_fn ds.ds_name col_hash hash_short col_ep ds.ds_epoch
                    col_age (format_elapsed_ms ds.ds_activated_at) signer_short
              ) slots
            ) nodes;

            if n_drifted > 0 then begin
              Printf.printf "\n%d function(s) show cross-node drift (← marker).\n%!" n_drifted;
              Printf.printf "Run `forge deploy hot --env <name>` to bring nodes into sync.\n%!"
            end
          end;
          (* The epoch pin table and the drain counters (PINS). *)
          List.iter (fun (node_name, _) ->
            match Hashtbl.find_opt pins_by_node node_name with
            | None | Some [] -> ()
            | Some lines ->
              Printf.printf "\nEpochs%s:\n" (if multi_node then " (" ^ node_name ^ ")" else "");
              List.iter (fun l -> Printf.printf "  %s\n" l) lines
          ) nodes;
          (* The persisted patch stack (COMPACT). *)
          List.iter (fun (node_name, _) ->
            match Hashtbl.find_opt stack_by_node node_name with
            | None -> ()
            | Some st ->
              Printf.printf "\nPatch stack%s: %s\n"
                (if multi_node then " (" ^ node_name ^ ")" else "") (describe_stack st);
              (match Hashtbl.find_opt slots_by_node node_name with
               | Some u -> Printf.printf "  %s\n" (render_slot_usage u)
               | None -> ())
          ) nodes;
          Ok ()
        end
      end

(* ─── Build step ─────────────────────────────────────────────────────────── *)

(** Build [proj] as a patch for [target] ([None]: this machine), whatever
    forge.toml's [hot-reload] says; [build_so] is for that one. *)
let build_so_for ~(drop : string list) ~(accept_unproved : string list) ~(target : string option) ~proj ~output
  : (string * string, string) result =
  let so_path = output ^ ".so" in
  let manifest_path = output ^ ".so.hcr_manifest" in
  let lib_env = Cmd_build.lib_path_env proj in
  let ffi_flags = Cmd_build.ffi_flags_of ?target ~root:proj.Project.root proj in
  let target_flag = match target with
    | Some t -> " --target " ^ Filename.quote t
    | None -> ""
  in
  let hcr_flags =
    match proj.Project.hot_reload with
    | Some { Project.hr_module_prefix = Some p; hr_public_key = Some k; _ } ->
      " --hot-reload " ^ Filename.quote p ^ " --signing-pubkey " ^ Filename.quote k
    | _ -> ""
  in
  match Project.entry proj with
  | Error e -> Error e
  | Ok entry ->
  let cmd = Printf.sprintf
    "%smarch --compile --compile-so%s%s%s -o %s%s %s"
    lib_env target_flag hcr_flags
    (* Built into the image's schemas, which are signed: the server's audit
       line for the activation records the override. *)
    ((if accept_unproved = [] then ""
      else " --accept-unproved " ^ Filename.quote (String.concat "," accept_unproved))
     (* --drop: likewise built into the signed schemas, so the audit line
        records which fields a deploy dropped by consent. *)
     ^ (if drop = [] then "" else " --hcr-drop " ^ Filename.quote (String.concat "," drop)))
    (Filename.quote so_path) ffi_flags (Filename.quote entry)
  in
  let rc = Sys.command cmd in
  if rc <> 0 then Error (Printf.sprintf "build failed (exit %d)" rc)
  else if not (Sys.file_exists manifest_path) then
    Error (Printf.sprintf "no manifest at %s — rebuild with a hot-reload enabled compiler" manifest_path)
  else
    Ok (so_path, manifest_path)

(** [build_so_for] with the project's own target ([hr_target]). *)
let build_so ~drop ~accept_unproved ~proj ~output =
  let target = Option.bind proj.Project.hot_reload (fun hr -> hr.Project.hr_target) in
  build_so_for ~drop ~accept_unproved ~target ~proj ~output

(** [forge deploy hot --target T --module-prefix P]: this deploy's values for
    forge.toml's [hot-reload] [target] and [module_prefix].  The flags used to
    be parsed and dropped, so [--target linux/amd64] silently built a native
    patch, which the server then refused as built for another target. *)
let with_cli_overrides ?target ?module_prefix (proj : Project.project) : Project.project =
  match proj.Project.hot_reload with
  | None -> proj
  | Some hr ->
    let pick cli toml = match cli with Some _ -> cli | None -> toml in
    let hr = { hr with Project.hr_target = pick target hr.Project.hr_target;
                       hr_module_prefix = pick module_prefix hr.Project.hr_module_prefix } in
    { proj with Project.hot_reload = Some hr }

(* ─── Entry point ────────────────────────────────────────────────────────── *)

(** [pool_gate], when given, runs right after [Topology.gate] and before
    anything is built: [forge deploy hot]'s derived-pool-caps widening gate
    ([Pool_caps.deploy_gate], D26; passed in by the CLI because [Pool_caps]
    sits above this module). Its [Ok record] is called once the deploy has
    completed on every server, so the next deploy compares against it. *)
type pool_gate = Project.project -> env:string option -> (unit -> unit, string) result

let no_pool_gate : pool_gate = fun _ ~env:_ -> Ok (fun () -> ())

(** [deploy ~so ~output ()] deploys a hot-reload artifact.
    When [so] is non-empty, it is used as the pre-built .so (the build step is
    skipped).  This allows cross-compiled artifacts (e.g. built in Docker for
    a remote Linux host) to be deployed without a local rebuild. *)
let deploy ?(output="") ?(so="") ?(old_schemas="") ?(grant_caps=([] : string list)) ?(no_cap_gate=false)
    ?(accept_unproved=([] : string list)) ?(drop=([] : string list))
    ?(pool_gate = no_pool_gate) ?target ?module_prefix ?(new_slots = true) ()
    : (unit, string) result =
  (* Load project *)
  match Project.load () with
  | Error m -> Error m
  | Ok proj ->
    let proj = with_cli_overrides ?target ?module_prefix proj in
    match Topology.gate ~proj () with
    | Error m -> Error m
    | Ok () ->
    match pool_gate proj ~env:None with
    | Error m -> Error m
    | Ok record_pool_caps ->
    match proj.Project.hot_reload with
    | None -> Error "no [hot-reload] section in forge.toml — add ssh_host, socket, public_key"
    | Some hr ->
      if hr.Project.hr_ssh_host = "" then
        Error "[hot-reload] ssh_host is required"
      else begin
        (* Load signing secret key *)
        match Cmd_hot_reload.read_sk_raw () with
        | Error m -> Error m
        | Ok sk ->
          let (so_path, manifest_path) =
            if so <> "" then
              (* Pre-built artifact supplied: manifest is <so>.hcr_manifest *)
              (so, so ^ ".hcr_manifest")
            else begin
              let out = if output <> "" then output
                else Filename.concat (Filename.concat proj.Project.root ".march")
                       (proj.Project.name ^ "_hot") in
              (out ^ ".so", out ^ ".so.hcr_manifest")
            end
          in
          let result =
            if so <> "" then begin
              (* Skip build — use pre-built .so *)
              if not (Sys.file_exists so_path) then
                Error (Printf.sprintf "pre-built .so not found: %s" so_path)
              else if not (Sys.file_exists manifest_path) then
                Error (Printf.sprintf "manifest not found: %s" manifest_path)
              else
                Ok (so_path, manifest_path)
            end else begin
              Printf.printf "Building hot-reload .so for %s...\n%!" proj.Project.name;
              build_so ~drop ~accept_unproved ~proj ~output:(if output <> "" then output
                else Filename.concat (Filename.concat proj.Project.root ".march")
                       (proj.Project.name ^ "_hot"))
            end
          in
          match result with
          | Error m -> Error m
          | Ok (so_path2, manifest_path2) ->
            (* Parse manifest *)
            match parse_manifest manifest_path2 with
            | Error m -> Error m
            | Ok manifest ->
              let signing_pubkey = Option.value ~default:"" hr.Project.hr_public_key in
              (* Phase 5: compute schema paths for compat checking.
                 new_schemas = <so>.schemas.json; old_schemas = last deployed schemas file.
                 After a successful deploy, write new schemas as the "prev" baseline. *)
              let new_schemas_path = so_path2 ^ ".schemas.json" in
              let prev_schemas_path = Filename.concat
                  (Filename.concat proj.Project.root ".march")
                  (proj.Project.name ^ "_hot.so.schemas.json.prev") in
              (* Phase 5C Part B, Task 4: capability-monotonicity baseline —
                 parallels prev_schemas_path exactly. *)
              let prev_manifest_path = Filename.concat
                  (Filename.concat proj.Project.root ".march")
                  (proj.Project.name ^ "_hot.so.hcr_manifest.prev") in
              let entry_path =
                (* build_so above already resolved it; Ok here. *)
                Result.value (Project.entry proj) ~default:""
              in
              let result2 =
                run
                  ~ssh_host:hr.Project.hr_ssh_host
                  ~remote_socket:hr.Project.hr_socket
                  ~signing_pubkey
                  ~sk
                  ~manifest
                  ~so_path:so_path2
                  ~old_schemas_path:(if old_schemas = "" then prev_schemas_path else old_schemas)
                  ~new_schemas_path
                  ~entry_path
                  ~old_manifest_path:prev_manifest_path
                  ~grant_caps
                  ~no_cap_gate
                  ~accept_unproved ~drop ~new_slots
                  ()
              in
              (* After successful deploy, save new schemas as the baseline for next time *)
              (match result2 with
              | Ok _ when Sys.file_exists new_schemas_path ->
                (try
                  let ic = open_in new_schemas_path in
                  let content = In_channel.input_all ic in
                  close_in ic;
                  (* Ensure the .march directory exists before writing *)
                  let march_dir = Filename.dirname prev_schemas_path in
                  (if not (Sys.file_exists march_dir) then
                    try Unix.mkdir march_dir 0o755 with Unix_error _ -> ());
                  let oc = open_out prev_schemas_path in
                  output_string oc content;
                  close_out oc
                with Sys_error _ -> ())
              | _ -> ());
              (match result2 with
              | Ok _ ->
                save_manifest_baseline ~new_manifest_path:manifest_path2 ~prev_manifest_path;
                record_pool_caps ()
              | Error _ -> ());
              result2 |> Result.map ignore
      end

(* ─── Multi-env fan-out (Phase 7) ─────────────────────────────────────────── *)

(** Send PING to one server; returns true if PONG received. *)
let ping_server ~ssh_host ~remote_socket : bool =
  without_sigpipe @@ fun () ->
  let local = fresh_sock "march_ping" in
  let (pid, _) = open_tunnel ~ssh_host ~remote_socket ~local_socket:local in
  let alive =
    try
      let fd = connect_socket local in
      let conn = conn_of_fd fd in
      send_line conn "PING";
      let r = recv_line conn in
      Unix.close fd;
      r = "PONG"
    with _ -> false
  in
  close_tunnel pid local;
  alive

(** Deploy the given pre-built artifact to one server entry; print status line.
    Pass [~provided_epoch] to use a pre-fetched cluster-wide epoch (Phase 10)
    instead of calling GET_EPOCH on the server. *)
let deploy_one ?(tunnel = true) ~(host : Hosts.host) ~sk ~manifest ~so_path
    ~old_schemas_path ~new_schemas_path ?(entry_path="") ?(old_manifest_path="")
    ?(provided_epoch=0) ?(grant_caps=([] : string list)) ?(no_cap_gate=false)
    ?(accept_unproved=([] : string list)) ?(drop=([] : string list)) ?(new_slots = true) ?(env = "") ()
    : (int, string) result =
  let label = Printf.sprintf "%s [%s]" host.Hosts.ssh host.Hosts.name in
  Printf.printf "\n── %s\n%!" label;
  run ~tunnel
    ~ssh_host:host.Hosts.ssh
    ~remote_socket:host.Hosts.socket
    ~signing_pubkey:host.Hosts.pubkey
    ~sk ~manifest ~so_path ~old_schemas_path ~new_schemas_path ~entry_path
    ~old_manifest_path
    ~provided_epoch
    ~grant_caps
    ~no_cap_gate
    ~accept_unproved ~drop ~new_slots ~env
    ()

let save_schemas_baseline ~new_schemas_path ~prev_schemas_path =
  if Sys.file_exists new_schemas_path then
    (try
      let ic = open_in new_schemas_path in
      let content = In_channel.input_all ic in
      close_in ic;
      let march_dir = Filename.dirname prev_schemas_path in
      (if not (Sys.file_exists march_dir) then
         try Unix.mkdir march_dir 0o755 with Unix_error _ -> ());
      let oc = open_out prev_schemas_path in
      output_string oc content;
      close_out oc
    with Sys_error _ -> ())

(** [deploy_env ~env ~canary ~timeout_ms ~output ~so ()] deploys to one or more servers.
    - [env]: name of the [[hot-reload.env]] group (empty → use flat [hot-reload] config).
    - [canary]: if > 0, deploy to the first n servers, health-check, then roll out to rest.
    - [timeout_ms]: canary health-check window in milliseconds (default 30 000). *)
let deploy_env ?(output="") ?(so="") ?(old_schemas="") ?(env="") ?(canary=0) ?(timeout_ms=30000)
    ?(grant_caps=([] : string list)) ?(no_cap_gate=false) ?(pool_gate = no_pool_gate)
    ?(accept_unproved=([] : string list)) ?(drop=([] : string list)) ?target ?module_prefix
    ?(new_slots = true) ()
    : (unit, string) result =
  match Project.load () with
  | Error m -> Error m
  | Ok proj ->
    let proj = with_cli_overrides ?target ?module_prefix proj in
    (* The topology overlay of the same name applies when one exists. *)
    match Topology.gate ?env:(if env = "" then None else Some env) ~proj () with
    | Error m -> Error m
    | Ok () ->
    match pool_gate proj ~env:(if env = "" then None else Some env) with
    | Error m -> Error m
    | Ok record_pool_caps ->
    match proj.Project.hot_reload with
    | None -> Error "no [hot-reload] section in forge.toml — add ssh_host, socket, public_key"
    | Some hr ->
      let servers : Hosts.host list =
        if env = "" then Option.to_list (Hosts.of_flat_config hr)
        else
          List.filter_map (fun e ->
              if e.Project.hre_name = env then Some (Hosts.of_hot_reload_env e) else None)
            hr.Project.hr_envs
      in
      if servers = [] then
        Error (if env = ""
               then "[hot-reload] ssh_host is required"
               else Printf.sprintf "no servers found for env '%s'" env)
      else begin
        match Cmd_hot_reload.read_sk_raw () with
        | Error m -> Error m
        | Ok sk ->
          let out_prefix =
            if output <> "" then output
            else Filename.concat (Filename.concat proj.Project.root ".march")
                   (proj.Project.name ^ "_hot")
          in
          let (so_path, manifest_path) =
            if so <> "" then (so, so ^ ".hcr_manifest")
            else (out_prefix ^ ".so", out_prefix ^ ".so.hcr_manifest")
          in
          let build_result =
            if so <> "" then begin
              if not (Sys.file_exists so_path) then
                Error (Printf.sprintf "pre-built .so not found: %s" so_path)
              else if not (Sys.file_exists manifest_path) then
                Error (Printf.sprintf "manifest not found: %s" manifest_path)
              else Ok (so_path, manifest_path)
            end else begin
              Printf.printf "Building hot-reload .so for %s...\n%!" proj.Project.name;
              build_so ~drop ~accept_unproved ~proj ~output:out_prefix
            end
          in
          match build_result with
          | Error m -> Error m
          | Ok (so_path2, manifest_path2) ->
            match parse_manifest manifest_path2 with
            | Error m -> Error m
            | Ok manifest ->
              let new_schemas_path = so_path2 ^ ".schemas.json" in
              let prev_schemas_path = out_prefix ^ ".so.schemas.json.prev" in
              (* Phase 5C Part B, Task 4: capability-monotonicity baseline. *)
              let prev_manifest_path = out_prefix ^ ".so.hcr_manifest.prev" in

              let entry_path =
                (* build_so above already resolved it; Ok here. *)
                Result.value (Project.entry proj) ~default:""
              in
              (* Phase 10: shared epoch — call GET_EPOCH once on the first server
                 so all nodes in this batch get the same epoch N, making epoch a
                 deploy-batch identifier rather than a per-node counter.
                 Single-server deploys skip this and let `run` call GET_EPOCH
                 itself (the old behavior). *)
              let shared_epoch =
                match servers with
                | _ :: _ :: _ ->
                  let first = List.hd servers in
                  let e = get_epoch_from_server
                    ~ssh_host:first.Hosts.ssh
                    ~remote_socket:first.Hosts.socket in
                  if e > 0 then begin
                    Printf.printf "==> Shared epoch %d (epoch master: %s)\n%!"
                      e first.Hosts.ssh
                  end;
                  e
                | _ -> 0
              in

              let strategy = hr.Project.hr_strategy in
              let health_url = hr.Project.hr_health_check_url in

              let deploy_step host =
                deploy_one ~host ~sk ~manifest ~so_path:so_path2
                  ~old_schemas_path:(if old_schemas = "" then prev_schemas_path else old_schemas)
                  ~new_schemas_path ~entry_path ~old_manifest_path:prev_manifest_path
                  ~provided_epoch:shared_epoch ~grant_caps ~no_cap_gate ~accept_unproved ~drop
                  ~new_slots ~env ()
              in
              (* Every host, each reported; one after another (Hosts.run_on). *)
              let simultaneous_deploy hosts = Hosts.run_on ~strategy:`All hosts deploy_step in
              (* One host at a time, stopping at a failure; the optional HTTP
                 health check is the gate between hosts. *)
              let health : Hosts.health =
                match health_url with
                | None -> fun _ -> true
                | Some url -> fun host ->
                  Printf.printf "  health check %s ... %!" url;
                  if http_health_check ~url ~timeout_s:10 then begin
                    Printf.printf "ok\n%!"; true
                  end else begin
                    Printf.eprintf "failed!\n%!";
                    Printf.eprintf "  Health check failed after %s — stopping deploy.\n%!"
                      host.Hosts.ssh;
                    false
                  end
              in
              let rolling_deploy hosts =
                Hosts.run_on ~strategy:(`Rolling health) hosts deploy_step in

              let canary_n = if canary > 0 then min canary (List.length servers) else 0 in
              if canary_n > 0 then begin
                (* Canary flow: deploy to first n, health-check via PING, then roll out *)
                let n_total = List.length servers in
                let arr = Array.of_list servers in
                let canary_srvs = Array.to_list (Array.sub arr 0 canary_n) in
                let rest_srvs   = Array.to_list (Array.sub arr canary_n (n_total - canary_n)) in
                Printf.printf "==> Canary: deploying to %d/%d server(s)...\n%!" canary_n n_total;
                let canary_res = simultaneous_deploy canary_srvs in
                let canary_ok = List.for_all (fun (_, r) -> match r with Ok _ -> true | Error _ -> false) canary_res in
                if not canary_ok then
                  Error "canary deploy failed — remaining servers untouched"
                else begin
                  Printf.printf "\n==> Canary live. Monitoring for %.0fs (PING every 2s)...\n%!"
                    (float_of_int timeout_ms /. 1000.0);
                  let deadline = Unix.gettimeofday () +. (float_of_int timeout_ms /. 1000.0) in
                  let failed_host = ref "" in
                  while Unix.gettimeofday () < deadline && !failed_host = "" do
                    let remaining = deadline -. Unix.gettimeofday () in
                    Unix.sleepf (min 2.0 (max 0.0 remaining));
                    List.iter (fun (host : Hosts.host) ->
                      if !failed_host = "" then begin
                        let alive = ping_server ~ssh_host:host.Hosts.ssh
                                                ~remote_socket:host.Hosts.socket in
                        if not alive then
                          failed_host := host.Hosts.ssh
                      end
                    ) canary_srvs
                  done;
                  if !failed_host <> "" then
                    Error (Printf.sprintf "canary health check failed: %s stopped responding — remaining servers untouched" !failed_host)
                  else begin
                    Printf.printf "\n==> Canary healthy. Rolling out to %d remaining server(s)...\n%!" (List.length rest_srvs);
                    let rest_res = simultaneous_deploy rest_srvs in
                    let failed = List.filter_map (fun (srv, r) -> match r with
                        | Error m -> Some (srv.Hosts.ssh, m) | Ok _ -> None) rest_res in
                    if failed = [] then begin
                      save_schemas_baseline ~new_schemas_path ~prev_schemas_path;
                      save_manifest_baseline ~new_manifest_path:manifest_path2 ~prev_manifest_path;
                      record_pool_caps ();
                      Ok ()
                    end else
                      Error (Printf.sprintf "%d server(s) failed during rollout" (List.length failed))
                  end
                end
              end else if strategy = "simultaneous" then begin
                (* Simultaneous fan-out to all servers *)
                if List.length servers > 1 then
                  Printf.printf "==> Deploying to %d server(s) simultaneously (env: %s)...\n%!"
                    (List.length servers) env;
                let results = simultaneous_deploy servers in
                let failed = List.filter_map (fun (srv, r) -> match r with
                    | Error m -> Some (srv.Hosts.ssh, m) | Ok _ -> None) results in
                if failed = [] then begin
                  save_schemas_baseline ~new_schemas_path ~prev_schemas_path;
                  save_manifest_baseline ~new_manifest_path:manifest_path2 ~prev_manifest_path;
                  record_pool_caps ();
                  Ok ()
                end else begin
                  Printf.eprintf "\nFailed servers:\n";
                  List.iter (fun (host, m) -> Printf.eprintf "  %s: %s\n" host m) failed;
                  Error (Printf.sprintf "%d/%d server(s) failed" (List.length failed) (List.length servers))
                end
              end else begin
                (* Rolling deploy (default): one server at a time with health check *)
                if List.length servers > 1 then
                  Printf.printf "==> Rolling deploy to %d server(s) (env: %s)%s...\n%!"
                    (List.length servers) env
                    (match health_url with Some u -> Printf.sprintf " with health check %s" u | None -> "");
                let results = rolling_deploy servers in
                let failed = List.filter_map (fun (srv, r) -> match r with
                    | Error m -> Some (srv.Hosts.ssh, m) | Ok _ -> None) results in
                if failed = [] then begin
                  (* Only advance the schema baseline when all servers succeeded. *)
                  save_schemas_baseline ~new_schemas_path ~prev_schemas_path;
                  save_manifest_baseline ~new_manifest_path:manifest_path2 ~prev_manifest_path;
                  record_pool_caps ();
                  Ok ()
                end else begin
                  Printf.eprintf "\nFailed servers:\n";
                  List.iter (fun (host, m) -> Printf.eprintf "  %s: %s\n" host m) failed;
                  Error (Printf.sprintf "%d/%d server(s) failed" (List.length failed) (List.length servers))
                end
              end
      end

(* ─── migrate_msg stubs (DD step 6, plan 6.3 / II.4.8) ─────────────────── *)

(** The source of an `<actor>_migrate_msg` for [actor], from the RUNNING
    version's handlers [old_h] (its `.schemas.json.prev`).  The old message
    type is spelled out in a nested module (its constructors would otherwise
    collide with the actor's own), and the match is exhaustive.  With the new
    build's handlers [new_h], a handler kept with the same parameters maps to
    itself and a removed or changed one to [None] (dropped on purpose,
    counted as dropped); without them every arm maps to itself. *)
let migrate_msg_stub ~(actor : string) ~(old_h : Schema_diff.ctor list)
    ?(new_h : Schema_diff.ctor list option) () : string =
  let b = Buffer.create 512 in
  let add fmt = Printf.bprintf b fmt in
  let modname = actor ^ "MsgV" in
  let lower = String.uncapitalize_ascii actor in
  add "-- generated by `forge hot-reload migrate-msg-stub %s` from the running\n" actor;
  add "-- version's handler signatures. Put it in the module that declares %s.\n" actor;
  add "mod %s do\n  type Msg = %s\nend\n\n" modname
    (String.concat " | " (List.map (fun (c : Schema_diff.ctor) ->
         if c.params = [] then c.cname
         else Printf.sprintf "%s(%s)" c.cname (String.concat ", " c.params)) old_h));
  add "fn %s_migrate_msg(m : %s.Msg) : Option(%s.Msg) do\n  match m do\n"
    lower modname actor;
  List.iter (fun (c : Schema_diff.ctor) ->
      let args = List.mapi (fun i _ -> Printf.sprintf "a%d" (i + 1)) c.params in
      let pat = if args = [] then Printf.sprintf "%s.%s" modname c.cname
        else Printf.sprintf "%s.%s(%s)" modname c.cname (String.concat ", " args) in
      let same = match new_h with
        | None -> true
        | Some nh -> List.exists (fun (n : Schema_diff.ctor) ->
            n.cname = c.cname && n.params = c.params) nh in
      if same then
        add "    %s -> Some(%s(%s))\n" pat c.cname (String.concat ", " args)
      else
        add "    %s -> None   -- removed or changed: dropped on purpose (counted)\n"
          (if args = [] then pat
           else Printf.sprintf "%s.%s(%s)" modname c.cname
               (String.concat ", " (List.map (fun _ -> "_") args))))
    old_h;
  add "  end\nend\n";
  Buffer.contents b

(** `forge hot-reload migrate-msg-stub <Actor>`: write the stub to
    `.forge/migrate_msg_stubs/<Actor>.march`.  [old_path] defaults to the
    last deploy's `.march/<name>_hot.so.schemas.json.prev`; [new_path], when
    given, is the new build's `.schemas.json`. *)
let run_migrate_msg_stub ~actor ?old_path ?new_path () : (string, string) result =
  match Project.load () with
  | Error m -> Error m
  | Ok proj ->
    let old_path = match old_path with
      | Some p -> p
      | None -> Filename.concat (Filename.concat proj.Project.root ".march")
                  (proj.Project.name ^ "_hot.so.schemas.json.prev") in
    let old_s = Schema_diff.parse_schemas_file old_path in
    match List.assoc_opt actor old_s with
    | None -> Error (Printf.sprintf "no actor %s in %s" actor old_path)
    | Some { Schema_diff.handlers = None; _ } ->
      Error (Printf.sprintf "%s has no handler signatures (deployed by an older compiler)" old_path)
    | Some { Schema_diff.handlers = Some old_h; _ } ->
      let new_h = match new_path with
        | None -> None
        | Some p -> (match List.assoc_opt actor (Schema_diff.parse_schemas_file p) with
            | Some s -> s.Schema_diff.handlers | None -> None) in
      let dir = Filename.concat (Filename.concat proj.Project.root ".forge") "migrate_msg_stubs" in
      let mk d = if not (Sys.file_exists d) then Sys.mkdir d 0o755 in
      mk (Filename.concat proj.Project.root ".forge"); mk dir;
      let out = Filename.concat dir (actor ^ ".march") in
      let oc = open_out out in
      output_string oc (migrate_msg_stub ~actor ~old_h ?new_h ());
      close_out oc;
      Ok out

(** `forge hot-reload check`: what this build establishes for its actors and
    protocols (lemmas design §1.2, phase B), before a deploy.  Runs
    `march --check --guarantees` on the project's entry under the project's
    MARCH_LIB_PATH, against the last deploy's `.schemas.json.prev` when one
    exists (so a migration is checked against the running version, and a
    derived one is reported).  Returns march's exit code. *)
let run_check () : (int, string) result =
  match Project.load () with
  | Error m -> Error m
  | Ok proj ->
    match Project.entry proj with
    | Error e -> Error e
    | Ok entry ->
      let prev = Filename.concat (Filename.concat proj.Project.root ".march")
          (proj.Project.name ^ "_hot.so.schemas.json.prev") in
      let baseline =
        if Sys.file_exists prev then " --hcr-baseline " ^ Filename.quote prev else "" in
      let cmd =
        Printf.sprintf "cd %s && %smarch --check --guarantees%s %s"
          (Filename.quote proj.Project.root) (Cmd_build.lib_path_env proj) baseline
          (Filename.quote entry)
      in
      (match Unix.system cmd with
       | Unix.WEXITED n -> Ok n
       | Unix.WSIGNALED s | Unix.WSTOPPED s -> Error (Printf.sprintf "march killed by signal %d" s))

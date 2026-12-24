(** The per-function hash tables emission reads: RPC admission and hot reload.

    These are NOT cache keys.  The artifact key is the Merkle hash
    ([Pipeline.hash_module]); the tables here hold each function's own,
    NON-transitive [Hash.hash_fn_def], because

    - a hot-reload slot's identity must not move when only a callee changed
      (a leaf-only deploy would otherwise flag the whole caller chain up to
      [main]), and
    - an RPC admission hash must be the same in two separately compiled
      binaries, where one side's copy of the function is usually removed by
      the optimizer.  So the RPC impl hash is always taken from the PRE-opt
      definition.

    Three tables:

    - [impl_hashes]: the post-opt definition's hash; for a function the
      optimizer removed, its pre-opt hash.  Hot reload's baseline and
      manifest are built from it ([hr_slot_hashes] in the driver).
    - [sig_hashes]: the signature hash of the same definitions.
      [remote_ref_hashes], the [__rpc_stub] registration and the hot-reload
      ABI read it.
    - [rpc_impl_hashes]: the pre-opt hash of every pre-opt function.
      [remote_ref_hashes] and the [__rpc_stub] registration read it.

    A build whose emitted program has no [remote_ref_hashes] call and no
    [__rpc_stub] function, and which is not a hot-reload or [--compile-so]
    build, reads none of them; it gets empty tables and hashes
    nothing here.  A build that does need them takes the post-opt hashes from
    [Pipeline.hash_module_with_base] and hashes a pre-opt definition at most
    once, and only the removed ones when nothing reads [rpc_impl_hashes]
    ([build]).  [reference] is the original three-walk construction, kept as
    the oracle for [MARCH_VERIFY_HASH_TABLES=1]. *)

open March_tir

type t = {
  impl_hashes     : (string, string) Hashtbl.t;
  sig_hashes      : (string, string) Hashtbl.t;
  rpc_impl_hashes : (string, string) Hashtbl.t;
}

let empty () : t = {
  impl_hashes     = Hashtbl.create 16;
  sig_hashes      = Hashtbl.create 16;
  rpc_impl_hashes = Hashtbl.create 16;
}

let stub_suffix = "__rpc_stub"

(* The base function a stub name registers: [Some "f"] for ["f__rpc_stub"]. *)
let rpc_stub_base (n : string) : string option =
  let nl = String.length n and sl = String.length stub_suffix in
  if nl > sl && String.sub n (nl - sl) sl = stub_suffix
  then Some (String.sub n 0 (nl - sl)) else None

(** Does emitting [m] read the RPC tables?  True when [m] has a function
    named [*__rpc_stub] (emission registers it with its base's hashes) or a
    call of the [remote_ref_hashes] builtin (emission folds it to a constant
    pair).  Those are the only two readers outside hot reload. *)
let reads_rpc_hashes (m : Tir.tir_module) : bool =
  let exception Found in
  let rec go (e : Tir.expr) =
    match e with
    | Tir.EApp (f, _) ->
      if Builtin_name.is Builtin_name.Remote_ref_hashes f.Tir.v_name then raise Found
    | Tir.ELet (_, rhs, body) -> go rhs; go body
    | Tir.ELetRec (fns, body) -> List.iter (fun fd -> go fd.Tir.fn_body) fns; go body
    | Tir.ECase (_, branches, default) ->
      List.iter (fun b -> go b.Tir.br_body) branches; Option.iter go default
    | Tir.ESeq (e1, e2) -> go e1; go e2
    | Tir.EAtom _ | Tir.ECallPtr _ | Tir.ETuple _ | Tir.ERecord _ | Tir.EField _
    | Tir.EUpdate _ | Tir.EAlloc _ | Tir.EStackAlloc _ | Tir.EReuse _ | Tir.EFree _
    | Tir.EIncRC _ | Tir.EDecRC _ | Tir.EAtomicIncRC _ | Tir.EAtomicDecRC _
    | Tir.EAllocHole _ | Tir.ESetField _ -> ()
  in
  try
    List.iter (fun (fd : Tir.fn_def) ->
        if rpc_stub_base fd.Tir.fn_name <> None then raise Found;
        go fd.Tir.fn_body)
      m.Tir.tm_fns;
    false
  with Found -> true

let fn_defs_of (h_sccs : Pipeline.hashed_scc list) : Tir.fn_def list =
  List.concat_map (fun scc ->
      let hdefs = match scc with
        | Pipeline.HSingle { hs_hdef } -> [ hs_hdef ]
        | Pipeline.HGroup { hg_hdefs; _ } -> hg_hdefs in
      List.filter_map (fun (hd : Cas.hashed_def) ->
          match hd.Cas.hd_def with
          | Cas.FnDef fd -> Some fd
          | Cas.TypeDef _ -> None)
        hdefs)
    h_sccs

(* Test-only: the RED control of [verify].  "post" corrupts a hash [build]
   reuses from [Pipeline.hash_module_with_base], "pre" one it takes from its
   own pre-opt hashing; "skip" (in [for_build]) skips every table whatever
   the program reads. *)
let perturb which (h : Hash.hashed_fn) : Hash.hashed_fn =
  if Sys.getenv_opt "MARCH_HASH_TABLES_PERTURB" = Some which
  then { h with Hash.impl_hash = "perturbed" ^ h.Hash.impl_hash }
  else h

(** The tables, with no definition hashed twice.

    [base] is [Pipeline.hash_module_with_base]'s second result for the same
    post-opt module [h_sccs] came from: the post-opt definitions are not
    hashed again.

    A pre-opt definition is hashed at most once.  With [rpc] (the emitted
    program has an RPC reader, [reads_rpc_hashes]) every one is hashed, for
    [rpc_impl_hashes], and the fallbacks below reuse those results.  Without
    it nothing reads [rpc_impl_hashes], so it stays empty and only the
    definitions the optimizer removed are hashed, by the fallbacks. *)
let build ~(rpc : bool) ~(base : (string, Hash.hashed_fn) Hashtbl.t)
    ~(pre_opt : Tir.tir_module) (h_sccs : Pipeline.hashed_scc list) : t =
  let t = empty () in
  let pre =
    List.map (fun (fn : Tir.fn_def) ->
        (fn.Tir.fn_name, lazy (perturb "pre" (Hash.hash_fn_def fn))))
      pre_opt.Tir.tm_fns in
  if rpc then
    List.iter (fun (n, h) ->
        Hashtbl.replace t.rpc_impl_hashes n (Lazy.force h).Hash.impl_hash)
      pre;
  (* Post-opt definitions: the base hash [hash_module_with_base] computed
     on its way to the Merkle hash. *)
  List.iter (fun (fd : Tir.fn_def) ->
      let n = fd.Tir.fn_name in
      let h = match Hashtbl.find_opt base n with
        | Some h -> perturb "post" h
        | None -> Hash.hash_fn_def fd in
      Hashtbl.replace t.impl_hashes n h.Hash.impl_hash;
      Hashtbl.replace t.sig_hashes n h.Hash.sig_hash)
    (fn_defs_of h_sccs);
  let add n (h : Hash.hashed_fn Lazy.t) =
    let h = Lazy.force h in
    Hashtbl.replace t.impl_hashes n h.Hash.impl_hash;
    Hashtbl.replace t.sig_hashes n h.Hash.sig_hash in
  (* A [__rpc_stub]'s base function the optimizer inlined away has no
     post-opt entry: fall back to its pre-opt hash so the stub can still be
     registered.  The last pre-opt definition of the name, as before. *)
  let pre_tbl : (string, Hash.hashed_fn Lazy.t) Hashtbl.t = Hashtbl.create 16 in
  List.iter (fun (n, h) -> Hashtbl.replace pre_tbl n h) pre;
  List.iter (fun (n, _) ->
      match rpc_stub_base n with
      | Some b when not (Hashtbl.mem t.impl_hashes b) ->
        Option.iter (add b) (Hashtbl.find_opt pre_tbl b)
      | _ -> ())
    pre;
  (* Every other pre-opt function the optimizer removed, so that
     [remote_ref_hashes] folds for it too (a pfn referenced only from the
     caller side) and hot reload keeps a manifest line for it. *)
  List.iter (fun (n, h) -> if not (Hashtbl.mem t.impl_hashes n) then add n h) pre;
  t

(** The original construction: one [Hash.hash_fn_def] over every pre-opt
    function, a second over every post-opt function, and a third over the
    pre-opt functions the optimizer removed.  Kept only as [verify]'s oracle. *)
let reference ~(pre_opt : Tir.tir_module) (h_sccs : Pipeline.hashed_scc list) : t =
  let t = empty () in
  let pre_fns = pre_opt.Tir.tm_fns in
  List.iter (fun (fn : Tir.fn_def) ->
      let h = Hash.hash_fn_def fn in
      Hashtbl.replace t.rpc_impl_hashes fn.Tir.fn_name h.Hash.impl_hash)
    pre_fns;
  List.iter (fun (fd : Tir.fn_def) ->
      let h = Hash.hash_fn_def fd in
      Hashtbl.replace t.impl_hashes fd.Tir.fn_name h.Hash.impl_hash;
      Hashtbl.replace t.sig_hashes fd.Tir.fn_name h.Hash.sig_hash)
    (fn_defs_of h_sccs);
  let pre_fn_tbl = Hashtbl.create 16 in
  List.iter (fun (fd : Tir.fn_def) -> Hashtbl.replace pre_fn_tbl fd.Tir.fn_name fd) pre_fns;
  List.iter (fun (fn : Tir.fn_def) ->
      match rpc_stub_base fn.Tir.fn_name with
      | Some b when not (Hashtbl.mem t.impl_hashes b) ->
        (match Hashtbl.find_opt pre_fn_tbl b with
         | Some base_fn ->
           let h = Hash.hash_fn_def base_fn in
           Hashtbl.replace t.impl_hashes b h.Hash.impl_hash;
           Hashtbl.replace t.sig_hashes b h.Hash.sig_hash
         | None -> ())
      | _ -> ())
    pre_fns;
  List.iter (fun (fn : Tir.fn_def) ->
      let n = fn.Tir.fn_name in
      if not (Hashtbl.mem t.impl_hashes n) then begin
        let h = Hash.hash_fn_def fn in
        Hashtbl.replace t.impl_hashes n h.Hash.impl_hash;
        Hashtbl.replace t.sig_hashes n h.Hash.sig_hash
      end)
    pre_fns;
  t

(* The first difference between two tables, as text; [None] when equal. *)
let table_diff (label : string) (a : (string, string) Hashtbl.t)
    (b : (string, string) Hashtbl.t) : string option =
  let sorted t = List.sort compare (List.of_seq (Hashtbl.to_seq t)) in
  let rec go = function
    | [], [] -> None
    | (n, h) :: _, [] -> Some (Printf.sprintf "%s: %s=%s only in the new table" label n h)
    | [], (n, h) :: _ -> Some (Printf.sprintf "%s: %s=%s only in the reference" label n h)
    | (n1, h1) :: r1, (n2, h2) :: r2 ->
      if n1 = n2 && h1 = h2 then go (r1, r2)
      else if n1 = n2 then
        Some (Printf.sprintf "%s: %s is %s, reference %s" label n1 h1 h2)
      else if n1 < n2 then Some (Printf.sprintf "%s: %s only in the new table" label n1)
      else Some (Printf.sprintf "%s: %s only in the reference" label n2)
  in
  go (sorted a, sorted b)

(** The first difference between [t] and [reference], or [None]. *)
let diff (t : t) (r : t) : string option =
  List.find_map (fun x -> x)
    [ table_diff "impl_hashes" t.impl_hashes r.impl_hashes;
      table_diff "sig_hashes" t.sig_hashes r.sig_hashes;
      table_diff "rpc_impl_hashes" t.rpc_impl_hashes r.rpc_impl_hashes ]

let verify_enabled () = Sys.getenv_opt "MARCH_VERIFY_HASH_TABLES" = Some "1"

(** The tables for one build.  [hot_reload] is true for a [--hot-reload] or
    [--compile-so] build: the baseline publish, the ABI table and the
    .hcr_manifest read [impl_hashes] and [sig_hashes].

    With [MARCH_VERIFY_HASH_TABLES=1] the original walks run beside this:
    - every table that is built must equal [reference]'s, or the compile
      fails naming the first difference;
    - a table that is skipped (all three, or [rpc_impl_hashes] alone in a
      hot-reload build with no RPC reader) is replaced by [reference]'s
      for emission.  The IR is then what a compiler without the skip emits,
      so diffing it against a plain run's IR shows whether the skip is
      observable (test/test_hash_tables.ml does both). *)
let for_build ~(hot_reload : bool) ~(base : (string, Hash.hashed_fn) Hashtbl.t)
    ~(pre_opt : Tir.tir_module) (tir : Tir.tir_module) (h_sccs : Pipeline.hashed_scc list) : t =
  let skip = Sys.getenv_opt "MARCH_HASH_TABLES_PERTURB" = Some "skip" in
  let rpc = (not skip) && reads_rpc_hashes tir in
  let need = (not skip) && (hot_reload || rpc) in
  let t = if need then build ~rpc ~base ~pre_opt h_sccs else empty () in
  if not (verify_enabled ()) then t
  else begin
    let r = reference ~pre_opt h_sccs in
    if not need then r
    else begin
      let t = if rpc then t else { t with rpc_impl_hashes = r.rpc_impl_hashes } in
      match diff t r with
      | None -> t
      | Some d ->
        Printf.eprintf "march: MARCH_VERIFY_HASH_TABLES: reused hash differs from a fresh one: %s\n" d;
        exit 2
    end
  end

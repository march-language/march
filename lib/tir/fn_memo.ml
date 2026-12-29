(** Per-function results the optimiser keeps between the rounds of one
    [Opt.run] (package C3b of
    specs/plans/2026-12-21-compiler-speed-parallel-plan.md).

    [Opt.run] runs nine passes up to five times, and after the second round
    almost every function is already in its final shape: on forgepm 133 of
    5,778 functions change in round 3 and 1 of 5,726 in round 5.  Without a
    memory each pass walks all of them again.

    An entry is keyed on the function's name and is valid only for the very
    same [Tir.fn_def] VALUE ([==]).  TIR has no mutable field, so a function
    that is physically the one an answer was computed for still has that
    answer.  A pass that rewrites a function makes a new value, and every
    entry for the old one stops matching by itself: there is no set of changed
    functions to maintain, and so none to get wrong.  What this needs from a
    pass is that it returns the function it was given, not a copy, when it
    changed nothing ([map_fns] does that).

    Only facts of the function ALONE may be kept here.  A pass whose result
    also depends on the rest of the module keeps the per-function part (which
    names the body calls, say) and redoes the module part every round.

    Nothing is kept outside [Opt.run] ([scope]): a pass called on its own (the
    pre-Perceus runs, the JIT, a test) computes everything, and no table keeps
    a finished program alive. *)

type 'a t = (string, Tir.fn_def * 'a) Hashtbl.t

let active = ref false

(** For a test that compares the optimiser with and without its memory. *)
let disabled = ref false
let resets : (unit -> unit) list ref = ref []

(** Module-level only: every table lives as long as the process. *)
let create () : 'a t =
  let t : 'a t = Hashtbl.create 16 in
  resets := (fun () -> Hashtbl.reset t) :: !resets;
  t

let reset_all () = List.iter (fun f -> f ()) !resets

(** Run [f] with the tables live; they are empty before and after it. *)
let scope (f : unit -> 'a) : 'a =
  let was = !active in
  reset_all ();
  active := not !disabled;
  Fun.protect f ~finally:(fun () -> active := was; reset_all ())

(** [compute fd], or the answer kept for this very [fd]. *)
let get (t : 'a t) (compute : Tir.fn_def -> 'a) (fd : Tir.fn_def) : 'a =
  let compute fd = Reuse_probe.scan_ "scan" compute fd in
  if not !active then compute fd
  else
    match Hashtbl.find_opt t fd.Tir.fn_name with
    | Some (g, v) when g == fd -> v
    | _ ->
      let v = compute fd in
      Hashtbl.replace t fd.Tir.fn_name (fd, v);
      v

(** Apply [f] to every function of [m].  [f] must set the flag it is given on
    every rewrite.  A function it left alone is returned as it was given, and
    is recorded in [settled]: the next call skips it while it is still that
    value.  So whether [f] changes a function must depend on that function
    alone; what it changes it INTO may depend on anything. *)
let map_fns (settled : unit t) ~(changed : bool ref)
    (f : changed:bool ref -> Tir.fn_def -> Tir.fn_def) (m : Tir.tir_module)
  : Tir.tir_module =
  let one (fd : Tir.fn_def) =
    match if !active then Hashtbl.find_opt settled fd.Tir.fn_name else None with
    | Some (g, ()) when g == fd -> fd
    | _ ->
      let c = ref false in
      let fd' = Reuse_probe.fn_ "map" ~facts:(fun () -> !Reuse_probe.map_facts fd) (f ~changed:c) fd in
      if !c then (changed := true; fd')
      else begin
        if !active then Hashtbl.replace settled fd.Tir.fn_name (fd, ());
        fd
      end
  in
  { m with Tir.tm_fns = List.map one m.Tir.tm_fns }

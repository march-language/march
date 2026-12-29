(** Optimization coordinator.
    Runs passes in a fixed-point loop, up to 5 iterations.
    Terminates when no pass makes a change.

    Pass order matters:
    - Join_points first: hoists common leading lets above ECase, exposing
      shared structure to all downstream passes in the same iteration
    - Known_call second: converts ECallPtr → EApp for statically-known closures,
      enabling Inline to see and inline the lifted apply functions
    - Inline third: exposes literal arguments at inlined call sites
    - Single_use_inline fourth: inlines functions with one remaining call site
    - CProp fifth: propagates those literals through let chains
    - Fold sixth: evaluates now-literal arithmetic
    - Simplify seventh: identity laws / strength reduction on folded results
    - Fusion.run_struct eighth: collapses chains of record-update operations
    - DCE last: removes let bindings made dead by folding/simplification

    A pass visits a function again in a later round only if some pass changed
    it since ([Fn_memo]); the rounds and their results are those of running
    every pass on every function.

    The optional [~snap] callback is invoked after each individual pass with
    a label of the form ["tir-opt-{iter}-{pass}"] and the post-pass module.
    When [~snap] is omitted (or is a no-op) behaviour is identical to before. *)

(* NOTE — [Beta_adt] is deliberately NOT in this list.  It runs once,
   PRE-Perceus (bin/main.ml, "tir-beta-adt-pre").  That placement is
   load-bearing for [Single_use_inline]'s capture guard: pre-Perceus a
   collapsed case-branch binder is still a plain copy that Cprop/Dce
   erase, whereas post-Perceus it becomes "let f = inc_rc $fN; $fN" and
   would survive — depositing a plain, user-chosen name into a scope that
   is lexically dead but still live in codegen's flat-per-function
   [var_slot].  Moving Beta_adt into this loop (or adding any other
   post-Perceus case-of-known-constructor reduction) would make a
   currently-unreachable variable-capture bug reachable.  See the guard
   comment in lib/tir/single_use_inline.ml before changing this. *)
let named_passes = [
  "join-points", Join_points.run;
  "known-call",  Known_call.run;
  "inline",      Inline.run;
  "single-use-inline", Single_use_inline.run;
  "cprop",       Cprop.run;
  "fold",        Fold.run;
  "simplify",    (fun ~changed m -> Simplify.run ~changed m);
  "fusion",      Fusion.run_struct;
  "dce",         Dce.run;
]

(** Did the most recent [run] reach its fixed point?  [true] when an
    iteration made no change (the loop stopped on its own), [false] when it
    ran out of its 5 iterations with the last one still changing something.
    Read by the A6 convergence test (test/test_snapshots.ml), which asserts
    convergence, not idempotence: the cap is the design, a module that needs
    a 6th iteration is the finding. *)
let last_converged = ref true

(** How many iterations the most recent [run] took (1-5). *)
let last_iterations = ref 0

let run ?(snap = fun _label _m -> ()) ?(hot_reload = None)
    (m : Tir.tir_module) : Tir.tir_module =
  (* Hot Code Reload: keep boundary functions out of the inliner for this run
     so their call sites survive to codegen as dispatch-table edges.
     Fun.protect ensures the global is reset even if a pass raises. *)
  Inline.boundary_config := hot_reload;
  (* Per-host instance numbers start over with each module: see
     [Inline.with_host].  Unused (and empty) without
     [Tir_names.fn_local_counters]. *)
  Inline.reset_host_counters ();
  (* What each pass learned about a function is kept for the later rounds of
     this run, and only for them. *)
  Fn_memo.scope @@ fun () ->
  Fun.protect ~finally:(fun () -> Inline.boundary_config := None) (fun () ->
    let changed = ref false in
    let apply iter p =
      changed := false;
      List.fold_left (fun acc (label, pass) ->
        if not (Pass_switch.on ("opt." ^ label)) then acc else
        let acc' = Reuse_probe.pass (Printf.sprintf "opt%d.%s" iter label) (fun () -> pass ~changed acc) in
        snap (Printf.sprintf "tir-opt-%d-%s" iter label) acc';
        acc'
      ) p named_passes
    in
    let rec loop p n =
      if n = 0 then (last_converged := false; p)
      else
        let iter = 6 - n in
        last_iterations := iter;
        let p' = apply iter p in
        if not !changed then (last_converged := true; p')
        else loop p' (n - 1)
    in
    loop m 5)

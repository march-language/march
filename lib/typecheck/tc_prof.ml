(** MARCH_TC_PROF=1: where one [Typecheck.check_module_core] spends its CPU
    time.  One line per section of the check and, for pass 2, one line per
    source file a top-level module came from, on stderr when the check ends:

    {v
    [tc-prof] section pass2 3954.9
    [tc-prof] file /path/to/dep/lib/router.march 41.2 1
    v}

    Times are milliseconds of CPU ([Sys.time]).  It only measures: with the
    variable unset every entry point is one bool test.  A dependency layer hit
    ([Typecheck_layer]) shows as a `layer` section and no `file` line for the
    dependency modules. *)
module Ast = March_ast.Ast

let on = Sys.getenv_opt "MARCH_TC_PROF" <> None
let last = ref 0.0
let sections : (string * float) list ref = ref []
let by_file : (string, float * int) Hashtbl.t = Hashtbl.create 64

let start () =
  if on then begin last := Sys.time (); sections := []; Hashtbl.reset by_file end

let stamp name =
  if on then begin
    let t = Sys.time () in
    sections := (name, t -. !last) :: !sections;
    last := t
  end

let depth = ref 0

(** Time [f], a top-level declaration of [file]; nested calls are not timed
    twice. *)
let decl file f =
  if not on || !depth > 0 then f ()
  else begin
    incr depth;
    let t0 = Sys.time () in
    Fun.protect f ~finally:(fun () ->
        decr depth;
        let (t, n) = Option.value ~default:(0.0, 0) (Hashtbl.find_opt by_file file) in
        Hashtbl.replace by_file file (t +. (Sys.time () -. t0), n + 1))
  end

let report () =
  if on then begin
    List.iter (fun (n, t) -> Printf.eprintf "[tc-prof] section %s %.1f\n" n (t *. 1000.))
      (List.rev !sections);
    List.iter (fun (f, (t, n)) -> Printf.eprintf "[tc-prof] file %s %.1f %d\n" f (t *. 1000.) n)
      (List.sort compare (Hashtbl.fold (fun f v acc -> (f, v) :: acc) by_file []))
  end

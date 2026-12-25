(* Wall-clock sub-stamps for the refinement stage, off unless
   MARCH_REFINE_PROF is set (then [report] prints one table to stderr).
   Nothing reads these numbers back: the switch cannot change a verdict.

   - [mark l]: the time since the previous mark belongs to phase [l] (the
     sequential phases of one [Refine_check.check_module_pass]);
   - [span l f]: [f]'s own wall time, added under [l] (may nest inside a
     phase: a span's time is also in its phase's);
   - [count l]: an event counter. *)

let on = Sys.getenv_opt "MARCH_REFINE_PROF" <> None

let phases : (string, float) Hashtbl.t = Hashtbl.create 32
let phase_order : string list ref = ref []
let spans : (string, float * int) Hashtbl.t = Hashtbl.create 32
let counts : (string, int) Hashtbl.t = Hashtbl.create 32
let last = ref 0.0
let prefix = ref ""

(* Start a pass: marks that follow are labelled [p ^ label]. *)
let start (p : string) : unit =
  if on then begin
    prefix := p;
    last := Unix.gettimeofday ()
  end

let mark (label : string) : unit =
  if on then begin
    let now = Unix.gettimeofday () in
    let l = !prefix ^ label in
    (match Hashtbl.find_opt phases l with
     | Some t -> Hashtbl.replace phases l (t +. now -. !last)
     | None ->
       phase_order := l :: !phase_order;
       Hashtbl.replace phases l (now -. !last));
    last := now
  end

let add_span (label : string) (dt : float) : unit =
  let t, n = Option.value ~default:(0.0, 0) (Hashtbl.find_opt spans label) in
  Hashtbl.replace spans label (t +. dt, n + 1)

let span (label : string) (f : unit -> 'a) : 'a =
  if not on then f ()
  else begin
    let t0 = Unix.gettimeofday () in
    Fun.protect ~finally:(fun () -> add_span label (Unix.gettimeofday () -. t0)) f
  end

let count ?(by = 1) (label : string) : unit =
  if on then Hashtbl.replace counts label (by + Option.value ~default:0 (Hashtbl.find_opt counts label))

let report () : unit =
  if on then begin
    let total = Hashtbl.fold (fun _ t acc -> acc +. t) phases 0.0 in
    Printf.eprintf "[refine-prof] phases (wall, s); total %.3f\n" total;
    List.iter (fun l -> Printf.eprintf "[refine-prof]   %-44s %7.3f\n" l (Hashtbl.find phases l)) (List.rev !phase_order);
    let sorted tbl = List.sort compare (Hashtbl.fold (fun k v acc -> (k, v) :: acc) tbl []) in
    Printf.eprintf "[refine-prof] spans (wall, s; calls)\n";
    List.iter (fun (l, (t, n)) -> Printf.eprintf "[refine-prof]   %-44s %7.3f %8d\n" l t n) (sorted spans);
    Printf.eprintf "[refine-prof] counts\n";
    List.iter (fun (l, n) -> Printf.eprintf "[refine-prof]   %-44s %8d\n" l n) (sorted counts);
    flush stderr;
    Hashtbl.reset phases; Hashtbl.reset spans; Hashtbl.reset counts; phase_order := []
  end

(* SCRATCH, NOT FOR MERGING.  Size of stored per-function results, and the
   time to hash, compare, write and read them.
   reuse_store.exe A.probe.tir [B.probe.tir] : dumps of REUSE_PROBE=dump. *)
open March_tir
module P = Reuse_probe
type dump = Tir.tir_module * Tir.tir_module * (string * string * Tir.fn_def list) list
let now = Unix.gettimeofday
let runs = 7
let med name f =
  let l = List.init runs (fun _ -> let t = now () in ignore (Sys.opaque_identity (f ())); (now () -. t) *. 1e3) in
  let l = List.sort compare l in
  Printf.printf "  %-58s %8.1f ms  [%.1f-%.1f]\n%!" name (List.nth l (runs / 2)) (List.hd l) (List.nth l (runs - 1))
let read f : dump = let ic = open_in_bin f in let r = Marshal.from_channel ic in close_in ic; r
let mb n = float n /. 1048576.
let tmp = Filename.concat (Filename.get_temp_dir_name ()) "reuse_store.pack"

(* One pack file of separately marshalled functions, and its index. *)
let pack (fs : (string * Tir.fn_def list) list) =
  let b = Buffer.create (1 lsl 24) in
  let idx = List.map (fun (k, v) ->
      let off = Buffer.length b in
      Buffer.add_string b (Marshal.to_string v []); (k, off)) fs in
  (Buffer.contents b, idx)
let write_file f s = let oc = open_out_bin f in output_string oc s; close_out oc
let read_file f = let ic = open_in_bin f in let s = really_input_string ic (in_channel_length ic) in close_in ic; s

let group title (fs : (string * Tir.fn_def list) list) =
  let data, idx = pack fs in
  let whole = Marshal.to_string fs [] in
  Printf.printf "%s: %d entries, pack %.1f MB, one shared value %.1f MB\n" title (List.length fs)
    (mb (String.length data)) (mb (String.length whole));
  med "hash: raw walk + MD5, each entry" (fun () ->
      List.iter (fun (_, v) -> ignore (P.digest1 ~normalise:false (List.map (fun f -> P.F f) v))) fs);
  med "hash: Cas.Hash.hash_fn_def, each entry" (fun () ->
      List.iter (fun (_, v) -> List.iter (fun f -> ignore (March_cas.Hash.hash_fn_def f)) v) fs);
  med "write: marshal each entry into a pack, and the file" (fun () -> write_file tmp (fst (pack fs)));
  med "read: pack file + unmarshal each entry" (fun () ->
      let s = read_file tmp in
      List.map (fun (k, off) -> (k, (Marshal.from_string s off : Tir.fn_def list))) idx);
  write_file (tmp ^ "1") whole;
  med "read: one shared value" (fun () ->
      (Marshal.from_string (read_file (tmp ^ "1")) 0 : (string * Tir.fn_def list) list))

let sums f =
  let s = read_file f in
  Printf.printf "chain summaries: %.1f MB\n" (mb (String.length s));
  med "read the chain summaries" (fun () ->
      (Marshal.from_string (read_file f) 0 : (string * string * string * string * string list * string list) list));
  let v = (Marshal.from_string s 0 : (string * string * string * string * string list * string list) list) in
  (* Every name once. *)
  let tbl = Hashtbl.create 16384 and names = ref [] and n = ref 0 in
  let id x = match Hashtbl.find_opt tbl x with Some i -> i | None ->
    let i = !n in incr n; Hashtbl.replace tbl x i; names := x :: !names; i in
  let v' = List.map (fun (a, b, c, d, e, g) ->
      (id a, id b, c, d, Array.of_list (List.map id e), Array.of_list (List.map id g))) v in
  let keys = List.map (fun (st, n, k, _, _, _) -> if k = "" then st ^ n else st ^ k) v in
  let find = Hashtbl.create (List.length v) in
  List.iteri (fun i k -> Hashtbl.replace find k i) keys;
  let keys = List.map (fun k -> Bytes.to_string (Bytes.of_string k)) keys in
  med (Printf.sprintf "look up all %d keys in one table" (List.length keys)) (fun () ->
      List.iter (fun k -> ignore (Sys.opaque_identity (Hashtbl.find find k))) keys);
  med "build that table" (fun () ->
      let t = Hashtbl.create (List.length keys) in List.iteri (fun i k -> Hashtbl.replace t k i) keys; t);
  let packed = Marshal.to_string (Array.of_list (List.rev !names), Array.of_list v') [] in
  Printf.printf "  with names numbered: %d entries, %.1f MB\n" (List.length v) (mb (String.length packed));
  write_file (tmp ^ "2") packed;
  med "read them, names numbered" (fun () ->
      (Marshal.from_string (read_file (tmp ^ "2")) 0
       : string array * (int * int * string * string * int array * int array) array))

let () =
  if Filename.check_suffix Sys.argv.(1) ".sum" then (sums Sys.argv.(1); exit 0);
  Printf.printf "medians of %d runs [range]\n" runs;
  let (fin, pre, outs) = read Sys.argv.(1) in
  let m (t : Tir.tir_module) = List.map (fun (f : Tir.fn_def) -> (f.Tir.fn_name, [ f ])) t.Tir.tm_fns in
  Gc.compact ();
  group "final TIR" (m fin);
  group "pre-opt TIR" (m pre);
  let by p = List.filter_map (fun (s, n, v) -> if s = p then Some (n, v) else None) outs in
  let steps = List.sort_uniq compare (List.map (fun (s, _, _) -> s) outs) in
  List.iter (fun s -> if List.mem s [ "lower/body"; "lower/uniquify"; "mono/fn"; "perceus/fbip"; "drop/rewrite" ]
              then group s (by s)) steps;
  Printf.printf "outputs of every step, bytes marshalled per entry:\n";
  let total = ref 0 in
  List.iter (fun s ->
      let n = List.fold_left (fun a (_, v) -> a + String.length (Marshal.to_string v [])) 0 (by s) in
      total := !total + n; Printf.printf "  %-34s %6.1f MB\n" s (mb n)) steps;
  Printf.printf "  %-34s %6.1f MB\n" "all" (mb !total);
  if Array.length Sys.argv > 2 then begin
    let (fin2, _, outs2) = read Sys.argv.(2) in
    let cmp name a b =
      let t = Hashtbl.create 8192 in
      List.iter (fun (k, v) -> Hashtbl.replace t k v) a;
      let same = ref 0 in
      med (Printf.sprintf "compare (=) with the other build, %s" name) (fun () ->
          same := 0;
          List.iter (fun (k, v) -> match Hashtbl.find_opt t k with
              | Some w when w = v -> incr same | _ -> ()) b);
      Printf.printf "    %d of %d equal\n" !same (List.length b) in
    let by2 p = List.filter_map (fun (s, n, v) -> if s = p then Some (n, v) else None) outs2 in
    cmp "final TIR" (m fin) (m fin2);
    cmp "lowered bodies" (by "lower/uniquify") (by2 "lower/uniquify");
    cmp "after Mono" (by "mono/fn") (by2 "mono/fn")
  end

(* Measure the March frontend called in this process.
   bench LIBFRONT.so MODE ARGS   (_build/default/selfhost/bin/march-frontend.so) *)
let read p = In_channel.with_open_bin p In_channel.input_all
let lib = Sys.argv.(1)
let answer name src = March_inproc.Inproc.call ~lib ~entry:"module" ~filename:name src

type r = Tree of March_ast.Ast.module_ | Diag of March_errors.Errors.diagnostic

let decode s =
  let i = String.index s '\n' in
  if String.sub s 0 i = "bytes" then Tree (March_wire.Ast_bytes.read_module s (i + 1)) else
  let body = String.sub s (i + 1) (String.index_from s (i + 1) '\n' - i - 1) in
  match String.sub s 0 i with
  | "ok" -> Tree (March_wire.Ast_wire.read_module body)
  | "error" -> Diag (March_wire.Diag_wire.read body)
  | o -> failwith o

let march name src = decode (answer name src)
let ocaml name src =
  match March_parser.Parse.module_ ~filename:name src with
  | Ok m -> Tree m
  | Error [ d ] -> Diag d
  | Error _ -> failwith "several diagnostics"

let rss () =
  let s = In_channel.with_open_bin "/proc/self/statm" In_channel.input_all in
  Scanf.sscanf s "%d %d" (fun _ r -> r * 4096 / 1024)

let median l = let a = List.sort compare l in List.nth a (List.length a / 2)
let time f = let t = Unix.gettimeofday () in let r = f () in ((Unix.gettimeofday () -. t) *. 1000., r)
let times n f = median (List.init n (fun _ -> fst (time f)))

let () =
  let a = Sys.argv in
  let t, () = time (fun () -> ignore (answer "" "")) in
  match a.(2) with
  | "time" ->
    Printf.printf "load %.1f ms\n" t;
    for i = 3 to Array.length a - 1 do
      let p = a.(i) in
      let s = read p in
      let n = if String.length s > 100_000 then 9 else 51 in
      let raw = answer p s in
      Printf.printf "%-34s %7d B  ocaml %7.2f ms  march %7.2f ms = call %7.2f + decode %6.2f  (wire %d B)\n%!"
        (Filename.basename p) (String.length s) (times n (fun () -> ocaml p s)) (times n (fun () -> march p s))
        (times n (fun () -> answer p s)) (times n (fun () -> decode raw)) (String.length raw)
    done
  | "same" ->
    let files = String.split_on_char '\n' (read a.(3)) |> List.filter (( <> ) "") in
    let bad = ref 0 and ok = ref 0 and rej = ref 0 in
    let t, () = time (fun () -> List.iter (fun p ->
        let s = read p in
        let o = ocaml p s and m = march p s in
        (match o with Tree _ -> incr ok | Diag _ -> incr rej);
        if o <> m then (incr bad; Printf.printf "DIFFERS %s\n%!" p)) files) in
    Printf.printf "%d trees, %d diagnostics, %d differ, %.1f s, rss %d KB\n" !ok !rej !bad (t /. 1000.) (rss ())
  | "split" ->
    for i = 3 to Array.length a - 1 do
      let p = a.(i) in
      let s = read p in
      Printf.printf "%-24s ocaml %6.2f ms  march parse %6.2f  parse+write %6.2f  empty call %5.3f\n%!" (Filename.basename p)
        (times 21 (fun () -> ocaml p s)) (times 21 (fun () -> answer "\\parse" s)) (times 21 (fun () -> answer p s))
        (times 51 (fun () -> answer "\\parse" "mod A do end"))
    done
  | "total" ->
    let files = List.filter_map (fun f -> if Filename.check_suffix f ".march" then Some (Filename.concat a.(3) f) else None) (Array.to_list (Sys.readdir a.(3))) in
    let files = List.map (fun p -> (p, read p)) files in
    let all f = times 5 (fun () -> List.iter (fun (p, s) -> ignore (f p s)) files) in
    Printf.printf "%d files, %d KB: ocaml %.0f ms, march %.0f ms\n" (List.length files) (List.fold_left (fun n (_, s) -> n + String.length s) 0 files / 1024) (all ocaml) (all march)
  | "leak" ->
    let s = read a.(3) and n = int_of_string a.(4) in
    for i = 0 to n do
      ignore (answer a.(3) s);
      if i mod (n / 10) = 0 then (Gc.compact (); Printf.printf "%6d calls: rss %d KB\n%!" i (rss ()))
    done
  | "fork" ->
    let s = read a.(3) in
    let want = answer a.(3) s in
    flush stdout;
    (match Unix.fork () with
     | 0 -> Unix._exit (if answer a.(3) s = want then 0 else 1)
     | pid -> (match Unix.waitpid [] pid with
         | _, WEXITED n -> Printf.printf "child exit %d\n" n
         | _, WSIGNALED n -> Printf.printf "child signal %d\n" n
         | _ -> ()));
    Printf.printf "parent again: %b\n" (answer a.(3) s = want)
  | "domains" ->
    let s = read a.(3) in
    let want = answer a.(3) s in
    let t, r = time (fun () ->
        List.init 4 (fun _ -> Domain.spawn (fun () -> List.init 25 (fun _ -> answer a.(3) s = want) |> List.for_all Fun.id))
        |> List.map Domain.join) in
    Printf.printf "4 domains x 25 calls: %b, %.0f ms\n" (List.for_all Fun.id r) t
  | "deep" ->
    List.iter (fun n ->
        let s = "mod M do\n  fn f() do [" ^ String.concat ", " (List.init n string_of_int) ^ "] end\nend\n" in
        let t, m = time (fun () -> march "d" s) in
        let same = (m = ocaml "d" s) in
        Printf.printf "list of %d: %.0f ms, same %b\n%!" n t same) [ 1000; 5000; 20000 ]
  | "panic" -> ignore (answer "x" (String.make 1 '\000')); print_endline "ok"
  | _ -> assert false

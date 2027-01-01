(* The March frontend called inside an OCaml process (lib/inproc), as
   MARCH_FRONTEND=...march-frontend.so makes the compiler do.

   test_inproc.exe FRONTEND.so PANICS.so LISTFILE

   The answers are held equal to the OCaml frontend's on every file of
   LISTFILE, a tree or a diagnostic, from several threads and in a forked
   child.  PANICS.so (panics.march) has the frontend's interface and panics on
   some texts: that must be an exception, and the next call must work. *)

let read p = In_channel.with_open_bin p In_channel.input_all

let decode s =
  let i = String.index s '\n' in
  match String.sub s 0 i with
  | "bytes" -> Ok (March_wire.Ast_bytes.read_module s (i + 1))
  | "error" ->
    Error [ March_wire.Diag_wire.read (String.sub s (i + 1) (String.index_from s (i + 1) '\n' - i - 1)) ]
  | v -> Alcotest.failf "the frontend answered %S" v

let march lib name src = decode (March_inproc.Inproc.call ~lib ~filename:name src)
let ocaml name src = March_parser.Parse.module_ ~filename:name src

let same lib files () =
  let differ = List.filter (fun p -> let s = read p in march lib p s <> ocaml p s) files in
  Alcotest.(check (list string)) "files the two frontends disagree on" [] differ;
  Alcotest.(check bool) "there are files" true (List.length files > 100)

let bad_input lib () =
  List.iter (fun s ->
      match march lib "t" s with
      | Ok _ -> Alcotest.failf "%S was accepted" s
      | r -> Alcotest.(check bool) s true (r = ocaml "t" s))
    [ "mod A do fn f() do 1 + end end"; "mod A do"; "fn"; "\"open" ]

let threads lib files () =
  let files = List.filteri (fun i _ -> i < 40) files |> List.map (fun p -> (p, read p)) in
  let want = List.map (fun (p, s) -> ocaml p s) files in
  let ok = List.init 4 (fun _ -> Domain.spawn (fun () -> List.map (fun (p, s) -> march lib p s) files = want))
           |> List.map Domain.join in
  Alcotest.(check (list bool)) "every domain" [ true; true; true; true ] ok

let panics lib () =
  for _ = 1 to 50 do
    (match March_inproc.Inproc.call ~lib ~filename:"n" "boom" with
     | s -> Alcotest.failf "answered %S" s
     | exception Failure m ->
       Alcotest.(check string) "the message" "the March frontend panicked: panic: bad text: boom" m);
    Alcotest.(check string) "the next call" "n: fine" (March_inproc.Inproc.call ~lib ~filename:"n" "fine")
  done

(* Two libraries cannot be open in one process, and a process with domains
   cannot fork, so each part runs in a process of its own. *)
let () =
  let lib = Sys.argv.(2) in
  let args = [| Sys.argv.(0) |] in
  match Sys.argv.(1) with
  | "panics" -> Alcotest.run ~argv:args "inproc-panics" [ ("panics", [ Alcotest.test_case "are exceptions" `Quick (panics lib) ]) ]
  | "fork" ->
    (match march lib "t" "mod A do end" with Ok _ -> () | Error _ -> exit 1);
    (match Unix.fork () with
     | 0 -> Unix._exit (match march lib "t" "mod B do end" with Ok _ -> 0 | Error _ -> 1)
     | pid -> if snd (Unix.waitpid [] pid) <> Unix.WEXITED 0 then (prerr_endline "the forked child failed"; exit 1))
  | _ ->
    let files = String.split_on_char '\n' (read Sys.argv.(3)) |> List.filter (( <> ) "") in
    Alcotest.run ~argv:args "inproc" [ ("frontend", [
        Alcotest.test_case "same answers" `Quick (same lib files);
        Alcotest.test_case "rejected texts" `Quick (bad_input lib);
        Alcotest.test_case "four domains" `Quick (threads lib files) ]) ]

(* The March frontend called inside an OCaml process (lib/inproc), as
   MARCH_FRONTEND=...march-frontend.so makes the compiler do.

   test_inproc.exe FRONTEND.so PANICS.so LISTFILE

   The answers are held equal to the OCaml frontend's on every file of
   LISTFILE, a tree or a diagnostic, from several threads and in a forked
   child, and those of the other entry points (the REPL's, one expression, one
   type) on pieces cut out of those files.  PANICS.so (panics.march) has the frontend's interface and panics on
   some texts: that must be an exception, and the next call must work. *)

let read p = In_channel.with_open_bin p In_channel.input_all

module F = March_parser.Selfhost_frontend
module Parse = March_parser.Parse

let decode (e : 'a F.entry) s =
  let i = String.index s '\n' in
  match String.sub s 0 i with
  | "bytes" -> Ok (e.bytes s (i + 1))
  | "error" ->
    Error [ March_wire.Diag_wire.read (String.sub s (i + 1) (String.index_from s (i + 1) '\n' - i - 1)) ]
  | v -> Alcotest.failf "the frontend answered %S" v

let through lib (e : 'a F.entry) name src = decode e (March_inproc.Inproc.call ~lib ~entry:e.name ~filename:name src)
let march lib name src = through lib F.module_entry name src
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

(* ── The other entry points ───────────────────────────────────────────── *)

(* Where each token of a file starts, as byte offsets; `None` if the lexer or
   the token filter refuses it. *)
let token_starts src =
  let lexbuf = Lexing.from_string src in
  let next = Parse.tokens () in
  let rec go acc =
    match next lexbuf with
    | March_parser.Parser.EOF -> List.rev acc
    | _ -> go (lexbuf.lex_start_p.pos_cnum :: acc)
  in
  match go [] with l -> Some (Array.of_list (List.sort_uniq compare l)) | exception _ -> None

let offset src =
  let starts = ref [ 0 ] in
  String.iteri (fun i c -> if c = '\n' then starts := (i + 1) :: !starts) src;
  let starts = Array.of_list (List.rev !starts) in
  fun line col -> starts.(line - 1) + col

(* Every span in a value, found by walking its memory: a span is a block of a
   string and four ints, as in Format.decl_end_line. *)
let spans_of (v : 'a) : March_ast.Ast.span list =
  let seen = ref [] in
  let rec walk depth (o : Obj.t) =
    if depth < 400 && Obj.is_block o && Obj.tag o < Obj.no_scan_tag then begin
      let n = Obj.size o in
      let is_int i = Obj.is_int (Obj.field o i) in
      if n = 5 && Obj.tag o = 0 && Obj.is_block (Obj.field o 0) && Obj.tag (Obj.field o 0) = Obj.string_tag
         && is_int 1 && is_int 2 && is_int 3 && is_int 4
      then seen := (Obj.obj o : March_ast.Ast.span) :: !seen
      else for i = 0 to n - 1 do walk (depth + 1) (Obj.field o i) done
    end
  in
  walk 0 (Obj.repr v);
  !seen

(* Pieces of the files: the text under a span of the tree (an expression, a
   pattern, a declaration, a name), two of those one after the other, the text
   from one token to a later one, a type after a `:`, and each of them with a
   byte dropped or doubled. *)
let pieces files count =
  let rng = Random.State.make [| 20270101 |] in
  let pick n = Random.State.int rng n in
  let files =
    List.filter_map
      (fun p ->
        let src = read p in
        if String.length src > 60_000 then None
        else
          match Parse.module_ ~filename:p src, token_starts src with
          | Ok m, Some toks when Array.length toks > 8 ->
            let at = offset src in
            let spans =
              List.filter_map
                (fun (s : March_ast.Ast.span) ->
                  if s.start_line < 1 then None
                  else
                    match at s.start_line s.start_col, at s.end_line s.end_col with
                    | a, b when a < b && b <= String.length src && b - a < 3000 -> Some (a, b)
                    | _ -> None
                    | exception _ -> None)
                (spans_of m)
            in
            Some (src, toks, Array.of_list spans)
          | _ -> None)
      files
    |> List.filter (fun (_, _, spans) -> Array.length spans > 0)
    |> Array.of_list
  in
  let rec piece () =
    let src, toks, spans = files.(pick (Array.length files)) in
    let under () = let a, b = spans.(pick (Array.length spans)) in String.sub src a (b - a) in
    match pick 10 with
    | 0 | 1 | 2 | 3 -> under ()
    | 4 -> under () ^ "\n" ^ under ()
    | 5 -> under () ^ "\n" ^ under () ^ "\n" ^ under ()
    | 6 ->
      let i = pick (Array.length toks - 1) in
      let j = min (Array.length toks - 1) (i + 1 + pick 25) in
      String.sub src toks.(i) (toks.(j) - toks.(i))
    | 7 ->
      (* From just after a `:` to one of the tokens that follow. *)
      let colons = List.filter (fun i -> i > 0 && src.[toks.(i - 1)] = ':') (List.init (Array.length toks - 1) Fun.id) in
      if colons = [] then piece ()
      else
        let i = List.nth colons (pick (List.length colons)) in
        let j = min (Array.length toks - 1) (i + 1 + pick 8) in
        String.sub src toks.(i) (toks.(j) - toks.(i))
    | _ ->
      let s = piece () in
      if s = "" then s
      else
        let i = pick (String.length s) in
        let drop = pick 2 = 0 in
        String.sub s 0 i ^ (if drop then "" else String.make 2 s.[i]) ^ String.sub s (i + 1) (String.length s - i - 1)
  in
  List.init count (fun _ -> piece ())

(* What the corpus has little of: the rules only the REPL has, and the tokens
   that start both a declaration and an expression. *)
let by_hand =
  [ ""; "\n"; "-- a comment"; "x = 1"; "x ="; "x == 1"; "x"; "X = 1"; "1 = x"; "tag = 1"; "let x = 1"; "let x : Int = 1"; "let x"; "let x 1";
    "let? x = Ok(1)"; "let? x : Int = Ok(1)"; "let? x"; "let? (a, b) = f()"; "let* x = [1]"; "let* x : Int = [1]"; "let* = 1";
    "let? x = Ok(1)\nx"; "let x = 1\nx = 2"; "let x = 1\nlet* y = [x]\ny + x"; "linear let x = 1"; "ghost let x = 1";
    "fn x -> x"; "fn (x) -> x"; "fn (x, y) -> x + y"; "fn -> 1"; "fn () -> 1"; "fn _ -> 1"; "fn state -> state"; "fn tag -> tag";
    "fn f(x) do x end"; "fn f(x) -> x"; "fn f[a: Ord](x : a) do x end"; "fn send(x) do x end"; "fn tag(x) do x end"; "fn state(x) do x end";
    "pfn f(x) do x end"; "ghost fn f(x) do x end"; "fn f(x) do x end\nf(1)"; "fn f(0) do 1 end\nfn f(n) do n end\nf(2)";
    "tag"; "tag + 1"; "tag Foo"; "tag(1)"; "state"; "state.x"; "app"; "use"; "use A.B"; "import A"; "alias A.B, as: C"; "needs IO.Console"; "needs IO.Console\nprintln(1)";
    "type T = A | B"; "type T = A | B\nA"; "type T = A\n(1, 2)"; "type T = { x : Int }\n{ x: 1 }"; "type T"; "type T = A(Int)\n[1, 2]";
    "actor C do\n  state { n : Int }\n  init { n: 0 }\n  on Inc(k : Int) do { state with n: state.n + k } end\nend\nlet p = spawn(C)\nsend(p, Inc(1))";
    "doc \"d\" fn f() do 1 end"; "doc \"d\" 1"; "@[inline] fn f() do 1 end"; "@[no_alloc(x)] fn f() do 1 end"; "mod M do fn f() do 1 end end"; "mod M do end\nmod N do end";
    "1 2"; "1\n2"; "f\n(1)"; "f(1)(2)"; "f(1)\n(2)"; "x\n-1"; "x - 1\n-1"; "if a do 1 else 2 end"; "if a do 1 end"; "if a then 1 else 2"; "if a do 1 elif b do 2 end"; "match x do\n  A -> 1\n  _ -> 2\nend"; "match x";
    "1 +"; "("; ")"; "f("; "[1, 2"; "\"open"; "\"a ${x} b\""; "1;2"; "1;"; "$"; "99999999999999999999"; "1.0e999"; "end"; "do 1 end"; "else";
    "test \"t\" do assert true end"; "describe \"d\" do test \"t\" do 1 end end"; "module M do end"; "derive Eq for T"; "proof cap C"; "forall i in 0..3. i > 0"; "with Some(x) <- y do x end";
    "Int"; "List(Int)"; "a -> b"; "(Int, String) -> List(a)"; "{ x : Int, y : a }"; "{Int | _ > 0}"; "{x : Int | x > 0}"; "(Int needs IO.Console)"; "linear File.Handle"; "Vec(n + 1, a)"; "a ->"; "List(Int"; "{Int | }"; "Int Int"; "()" ]

(* [f] both ways on every text; how many it accepts. *)
let compare_entry (type a) lib (e : a F.entry) (ocaml : string -> (a, March_errors.Errors.diagnostic list) result) texts =
  let accepted = ref 0 in
  let bad =
    List.filter
      (fun s ->
        let want = ocaml s in
        if Result.is_ok want then incr accepted;
        through lib e "piece.march" s <> want)
      texts
  in
  Printf.printf "%-14s %d texts, %d accepted, %d differ\n%!" e.name (List.length texts) !accepted (List.length bad);
  (match List.sort (fun a b -> compare (String.length a) (String.length b)) bad with
   | [] -> ()
   | s :: _ ->
     let show = function
       | Ok _ -> "a tree"
       | Error (d :: _) ->
         Printf.sprintf "%s: %s at %d:%d-%d:%d" d.March_errors.Errors.code d.message d.span.start_line d.span.start_col d.span.end_line d.span.end_col
       | Error [] -> "no diagnostic"
     in
     Alcotest.failf "%s: %d texts get another answer. The shortest: %S\n  OCaml: %s\n  March: %s" e.name (List.length bad) s
       (show (ocaml s)) (show (through lib e "piece.march" s)));
  !accepted

let entry_points lib files () =
  let count = match Sys.getenv_opt "MARCH_TEST_PIECES" with Some n -> int_of_string n | None -> 12000 in
  let cut = pieces files count in
  let texts = by_hand @ cut in
  let filename = "piece.march" in
  let least name n got = if got < n then Alcotest.failf "only %d texts are a %s: the test compares little" got name in
  let part k = count / k in
  least "expression" (part 10) (compare_entry lib F.expr (fun s -> Parse.expr ~filename s) texts);
  least "REPL input" (part 10) (compare_entry lib F.repl_input (fun s -> Parse.repl_input ~filename s) texts);
  least "REPL sequence" (part 10) (compare_entry lib F.repl_sequence (fun s -> Parse.repl_sequence ~filename s) texts);
  least "type" (part 50) (compare_entry lib F.ty (fun s -> Parse.ty ~filename s) texts)

let threads lib files () =
  let files = List.filteri (fun i _ -> i < 40) files |> List.map (fun p -> (p, read p)) in
  let want = List.map (fun (p, s) -> ocaml p s) files in
  let ok = List.init 4 (fun _ -> Domain.spawn (fun () -> List.map (fun (p, s) -> march lib p s) files = want))
           |> List.map Domain.join in
  Alcotest.(check (list bool)) "every domain" [ true; true; true; true ] ok

let panics lib () =
  for _ = 1 to 50 do
    (match March_inproc.Inproc.call ~lib ~entry:"" ~filename:"n" "boom" with
     | s -> Alcotest.failf "answered %S" s
     | exception Failure m ->
       Alcotest.(check string) "the message" "the March frontend panicked: panic: bad text: boom" m);
    Alcotest.(check string) "the next call" "n: fine" (March_inproc.Inproc.call ~lib ~entry:"" ~filename:"n" "fine")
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
        Alcotest.test_case "the other entry points" `Quick (entry_points lib files);
        Alcotest.test_case "four domains" `Quick (threads lib files) ]) ]

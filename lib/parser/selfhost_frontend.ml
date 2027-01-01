(* The seam between the OCaml compiler and the frontend written in March
   (selfhost/).

   When the environment variable MARCH_FRONTEND names a program, [Parse.module_]
   does not run the OCaml lexer, token filter and parser.  It runs that
   program (selfhost/frontend.march, compiled), which reads the source and
   answers with the tree or with one diagnostic, in the wire format of
   lib/wire.  Everything after the parser is unchanged.

   Unset, empty or `off`: the OCaml frontend runs, as before.  That is the
   default, and the only way the compiler is shipped.

   Two functions cross here.  [Parse.module_] takes text and gives a tree or
   a diagnostic; that is the frontend's own answer.  [Parse.module_of_lexbuf]
   takes a lexbuf and raises on a syntax error; it crosses when the lexbuf
   still holds a whole unread text (see [whole_text]), and for a text the
   March frontend rejects the OCaml parser then parses it too, to raise the
   exception its callers catch.

   What does NOT cross, and so stays OCaml whatever the variable says: the
   REPL entry points ([Parse.repl_input], [repl_sequence], [expr] and their
   [*_of_lexbuf] forms) and [ty_of_lexbuf], which the March side does not
   have yet, and a lexbuf that reads from a channel or does not start at
   line 1.

   A program that cannot be run, exits with an error or answers with
   something that is not wire text is a broken toolchain, not a syntax error:
   it raises [Failure], loudly, and never falls back to the OCaml parser.  A
   silent fallback would make a run with the variable set prove nothing.

   The program is run through [Sys.command] with files for its input and
   output, so this library needs no `unix`. *)

module Errors = March_errors.Errors

let env_var = "MARCH_FRONTEND"

let program () : string option =
  match Sys.getenv_opt env_var with
  | None | Some "" | Some "off" -> None
  | Some path -> Some path

(** Set by lib/inproc (a native library this one cannot link: it is also built
    for the browser).  Calls a frontend built as a shared library. *)
let in_process : (lib:string -> filename:string -> string -> string) option ref = ref None

let read_file path = In_channel.with_open_bin path In_channel.input_all

let fail fmt = Printf.ksprintf (fun m -> failwith (Printf.sprintf "%s=%s: %s" env_var (Option.value (program ()) ~default:"") m)) fmt

(* The text before the first newline, and the text after it. *)
let split_line s =
  match String.index_opt s '\n' with
  | Some i -> (String.sub s 0 i, String.sub s (i + 1) (String.length s - i - 1))
  | None -> (s, "")

let run_program (exe : string) ~(filename : string) (src : string) : string =
  let input = Filename.temp_file "march-frontend" ".march" in
  let output = Filename.temp_file "march-frontend" ".wire" in
  let cleanup () = (try Sys.remove input with Sys_error _ -> ()); (try Sys.remove output with Sys_error _ -> ()) in
  Fun.protect ~finally:cleanup (fun () ->
      Out_channel.with_open_bin input (fun oc -> Out_channel.output_string oc src);
      let status = Sys.command (Filename.quote_command exe ~stdout:output [ filename; input ]) in
      if status <> 0 then fail "the frontend exited with status %d on %s" status (if filename = "" then "its input" else filename);
      read_file output)

(** [Parse.module_] by way of the March frontend [exe].  [stuck] replaces the
    text of the generic syntax error, as it does in [Parse.run]. *)
let module_ (exe : string) ~(filename : string) ~(stuck : string option) (src : string) :
    (March_ast.Ast.module_, Errors.diagnostic list) result =
  let answer =
    if Filename.check_suffix exe ".so" || Filename.check_suffix exe ".dylib" then
      match !in_process with
      | Some call -> call ~lib:exe ~filename src
      | None -> fail "this program cannot load a frontend library"
    else run_program exe ~filename src
  in
      let verdict, rest = split_line answer in
      let body, _ = if verdict = "bytes" then ("", "") else split_line rest in
      try
        match verdict with
        | "bytes" -> Ok (March_wire.Ast_bytes.read_module answer (String.length "bytes\n"))
        | "ok" -> Ok (March_wire.Ast_wire.read_module body)
        | "error" ->
          let d = March_wire.Diag_wire.read body in
          (* The generic message is the caller's to word; a refined one is not. *)
          let d =
            match stuck with
            | Some text when d.code = Errors.Code.syntax_error && d.message = "I got stuck here:" -> { d with message = text }
            | _ -> d
          in
          Error [ d ]
        | other -> fail "the frontend answered %S, not `ok` or `error`" (if String.length other > 40 then String.sub other 0 40 else other)
      with March_wire.Wire_io.Bad what -> fail "%s" what

(** The file name and the whole text of a lexbuf made by [Lexing.from_string]
    that nothing has read yet and that starts at line 1, column 0: the only
    kind whose text can be handed to another program.  [None] for any other. *)
let whole_text (lexbuf : Lexing.lexbuf) : (string * string) option =
  let p = lexbuf.lex_curr_p in
  if lexbuf.lex_eof_reached && lexbuf.lex_curr_pos = 0 && lexbuf.lex_abs_pos = 0 && lexbuf.lex_start_pos = 0
     && p.pos_lnum = 1 && p.pos_cnum = 0 && p.pos_bol = 0
  then Some (p.pos_fname, Bytes.sub_string lexbuf.lex_buffer 0 lexbuf.lex_buffer_len)
  else None

(** [Parse.module_of_lexbuf] by way of the March frontend [exe].  [ocaml] is
    the OCaml parser on the same lexbuf.  It runs only for a text the March
    frontend rejects, and must then raise; if it gives a tree, the two
    frontends disagree and that is reported, not hidden. *)
let module_of_lexbuf (exe : string) ~(filename : string) (src : string) ~(ocaml : unit -> March_ast.Ast.module_) :
    March_ast.Ast.module_ =
  match module_ exe ~filename ~stuck:None src with
  | Ok m -> m
  | Error ds ->
    let _ = ocaml () in
    fail "the frontends disagree on %s: the March one rejects it (%s), the OCaml one accepts it"
      (if filename = "" then "a text" else filename)
      (match ds with d :: _ -> d.message | [] -> "no diagnostic")

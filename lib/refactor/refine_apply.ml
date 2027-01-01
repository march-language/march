(** Write a proposed refinement into a source file: what `forge refine --apply`
    does with an answer of `march --refine-suggest-json`. [Refine_edit] finds the
    place; this reads the file, checks that the result still parses, and writes.

    `march refine-edit` runs it for the forge written in March
    (forge/march/cmd_refine.march), which has no parser; forge's own fallback
    calls it directly. *)

type edit =
  | Params of (string * string) list  (** (parameter, annotation) *)
  | Return of string                  (** the annotation *)

type outcome =
  | Written
  | Unreadable of string      (** the system's message *)
  | Not_found of string       (** the parameter whose annotation was not found; "" for the return type *)
  | Unparsed                  (** the result would not parse: nothing was written *)
  | Unwritable of string

let read_file path = In_channel.with_open_bin path In_channel.input_all

let parses src filename =
  let lexbuf = Lexing.from_string src in
  lexbuf.Lexing.lex_curr_p <- { lexbuf.Lexing.lex_curr_p with Lexing.pos_fname = filename };
  match March_parser.Parse.module_of_lexbuf lexbuf with _ -> true | exception _ -> false

let apply ~file ~line ~fn (e : edit) : outcome =
  match read_file file with
  | exception Sys_error m -> Unreadable m
  | src ->
    let rec params src = function
      | [] -> Ok src
      | (param, annotation) :: rest ->
        (match Refine_edit.splice ~src ~line ~fn ~param ~annotation with
         | None -> Error param
         | Some src -> params src rest)
    in
    let edited =
      match e with
      | Params ps -> params src ps
      | Return annotation -> Option.to_result ~none:"" (Refine_edit.splice_return ~src ~line ~fn ~annotation)
    in
    match edited with
    | Error param -> Not_found param
    | Ok edited when not (parses edited file) -> Unparsed
    | Ok edited ->
      match Out_channel.with_open_bin file (fun oc -> output_string oc edited) with
      | () -> Written
      | exception Sys_error m -> Unwritable m

let usage = "usage: march refine-edit FILE LINE FN (--return ANNOTATION | (--param NAME ANNOTATION)...)"

(** `march refine-edit ARGS`: its exit status. The answer is one line, a word
    and what goes with it, with a tab in between. `--probe` says that the
    command is there. *)
let main (args : string list) : int =
  let rec params acc = function
    | [] -> Some (Params (List.rev acc))
    | "--param" :: p :: a :: rest -> params ((p, a) :: acc) rest
    | _ -> None
  in
  let edit = function
    | [ "--return"; a ] -> Some (Return a)
    | "--param" :: _ as ps -> params [] ps
    | _ -> None
  in
  match args with
  | [ "--probe" ] -> print_endline "march-refine-edit 1"; 0
  | file :: line :: fn :: rest ->
    (match int_of_string_opt line, edit rest with
     | Some line, Some e ->
       print_endline
         (match apply ~file ~line ~fn e with
          | Written -> "written"
          | Unreadable m -> "unreadable\t" ^ m
          | Not_found p -> "not-found\t" ^ p
          | Unparsed -> "unparsed"
          | Unwritable m -> "unwritable\t" ^ m);
       0
     | _ -> prerr_endline usage; 2)
  | _ -> prerr_endline usage; 2

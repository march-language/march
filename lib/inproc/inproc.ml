(* The March frontend (selfhost/) called inside this process.

   With MARCH_FRONTEND naming a shared library (`....so`, built by
   selfhost/bin/dune) instead of a program, [Parse] calls the March
   parser as a function: no process, no files.  A tree comes back as bytes
   ([March_wire.Ast_bytes]); a diagnostic as the wire text the program prints.

   The calls run on one thread that is kept between them, with a large, lazily
   mapped stack, so deep input has room.  A forked child starts its own.  A
   March panic raises [Failure] here, and the next call works.

   See specs/2026-12-31-march-parser-in-process.md for what was measured. *)

external open_ : string -> unit = "inproc_open"
external answer : int -> string -> string -> string -> string = "inproc_answer"

let stack_bytes = 1 lsl 30

let opened : (string, unit) Hashtbl.t = Hashtbl.create 1

let call ~(lib : string) ~(entry : string) ~(filename : string) (src : string) : string =
  if not (Hashtbl.mem opened lib) then begin
    if Hashtbl.length opened > 0 then failwith "a second March frontend library in one process";
    open_ (if Filename.is_implicit lib then Filename.concat Filename.current_dir_name lib else lib);
    Hashtbl.add opened lib ()
  end;
  answer stack_bytes entry filename src

let register () = March_parser.Selfhost_frontend.in_process := Some call

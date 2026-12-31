(* EXPERIMENT: the March frontend (selfhost/) called inside this process.

   With MARCH_FRONTEND naming a shared library (`....so`, built by
   selfhost/inproc/build.sh) instead of a program, [Parse.module_] calls the
   March parser as a function: no process, no files.  The answer is the same
   wire text the program prints.

   Each call runs on a new thread with a large, lazily mapped stack, joined
   before the call returns.  So deep input has room, and no March thread is
   alive when the compiler forks (bin/proof_overlap.ml).  A March panic ends
   the whole process.

   See specs/2026-12-31-march-parser-in-process.md for what was measured. *)

external open_ : string -> unit = "inproc_open"
external answer : int -> string -> string -> string = "inproc_answer"

let stack_bytes = 1 lsl 30

let opened : (string, unit) Hashtbl.t = Hashtbl.create 1

let call ~(lib : string) ~(filename : string) (src : string) : string =
  if not (Hashtbl.mem opened lib) then begin
    if Hashtbl.length opened > 0 then failwith "a second March frontend library in one process";
    open_ (if Filename.is_implicit lib then Filename.concat Filename.current_dir_name lib else lib);
    Hashtbl.add opened lib ()
  end;
  answer stack_bytes filename src

let register () = March_parser.Selfhost_frontend.in_process := Some call

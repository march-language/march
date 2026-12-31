(** The proof passes beside the work that follows them.

    A build typechecks, proves (refinement and the passes after it), then
    lowers, emits and links.  Nothing after the proofs reads what they
    computed: they only accept or reject the program and print.  `march
    check` lowers for its capability check, and the same holds.  So [start]
    forks after inference.  The child runs the proofs and renders the
    front-end diagnostics; this process goes on, and [join] waits for the
    child before anything a user or a later build can see.

    {b Nothing shows before the proofs have passed.}  From [start] to the
    join, this process's stdout and stderr go to temporary files, whoever
    writes them (clang included).  When the proofs pass, both the child's text
    and the held text are printed, in the order of a build that ran one after
    the other ([show]).  When they fail, only the child's text is printed and the
    exit status is 1, whatever this process met in the meantime: a build
    that proves first never gets as far as that error.  Every way out of
    this process goes through the join, because [start] registers it with
    [at_exit].  Visible files are the caller's part: [join] before writing
    one, or [when_passed].

    {b A child that gives no answer is not a pass.}  If the fork fails, or
    the child dies, or anything in it calls [exit] or raises, this process
    runs the proofs itself.

    {b Stopping.}  SIGINT and SIGTERM kill the proof child with its z3 (it
    leads its own process group), and the processes registered with [track].

    MARCH_PROOF_OVERLAP=0 turns this off; =1 turns it on whatever the number
    of CPUs, and under --timings.  MARCH_PROOF_OVERLAP_TEST is for the tests:
    [nofork], [die] (the child is killed before it answers), [sleep:SECONDS]
    (the child waits before it proves), [trace:FILE] (the child creates FILE), [exit:N]
    (this process exits with status N while the proofs run). *)

type mode = Off | Auto | Forced

let mode () : mode =
  match Sys.getenv_opt "MARCH_PROOF_OVERLAP" with
  | Some ("0" | "off" | "no" | "false") -> Off
  | Some ("1" | "on" | "yes" | "true") -> Forced
  | _ -> Auto

(* Below this many CPUs the proofs run first, as they always did: `forge
   build` runs a check and a compile side by side, and with the proofs of
   each beside them that is four busy processes. *)
let min_cpus = 4

(** Whether a build may overlap, as far as the machine and the switch say. *)
let wanted ~(timings : bool) : bool =
  match mode () with
  | Off -> false
  | Forced -> true
  | Auto -> not timings && Domain.recommended_domain_count () >= min_cpus

type run = {
  pid : int;                       (* 0: the fork failed *)
  front_end : unit -> bool;
  replay : Buffer.t;
  before : string;                 (* [replay] at the start *)
  pending_out : string;            (* text not yet flushed at the start *)
  pending_err : string;
  dir : string;                    (* this run's temporary files *)
  real_out : Unix.file_descr;
  real_err : Unix.file_descr;
}

type state =
  | Idle              (* nothing was started: every question is answered yes *)
  | Running of run
  | Passed
  | Rejected
  | Cancelled

let state = ref Idle
let owner = ref 0
let queued : (unit -> unit) list ref = ref []    (* newest first *)
let show_front_end = ref true
let handles_signals = ref false

(** Whether proofs are still running beside this process. *)
let running () : bool = match !state with Running _ -> true | _ -> false

(** Whether SIGINT and SIGTERM are already taken care of here. *)
let signals_handled () : bool = !handles_signals

(* ── Processes to stop with this one ─────────────────────────────────── *)

let tracked : (int, unit) Hashtbl.t = Hashtbl.create 8
let track (pid : int) : unit = Hashtbl.replace tracked pid ()
let untrack (pid : int) : unit = Hashtbl.remove tracked pid

let rec waitpid_retry pid =
  match Unix.waitpid [] pid with
  | _, st -> Some st
  | exception Unix.Unix_error (Unix.EINTR, _, _) -> waitpid_retry pid
  | exception Unix.Unix_error _ -> None

let kill pid signal = try Unix.kill pid signal with Unix.Unix_error _ -> ()

let kill_child (r : run) : unit =
  if r.pid > 0 then begin
    (* The group holds z3.  The child itself too, in case it has not yet
       become a group leader. *)
    kill (- r.pid) Sys.sigkill;
    kill r.pid Sys.sigkill;
    ignore (waitpid_retry r.pid)
  end

(* ── Temporary files ─────────────────────────────────────────────────── *)

let child_out r = Filename.concat r.dir "proofs.out"
let child_err r = Filename.concat r.dir "proofs.err"
let child_replay r = Filename.concat r.dir "proofs.replay"
let held_out r = Filename.concat r.dir "held.out"
let held_err r = Filename.concat r.dir "held.err"

let remove_dir (r : run) : unit =
  List.iter (fun f -> try Sys.remove f with Sys_error _ -> ())
    [ child_out r; child_err r; child_replay r; held_out r; held_err r ];
  (try Sys.rmdir r.dir with Sys_error _ -> ())

let read_file path : string =
  try In_channel.with_open_bin path In_channel.input_all with Sys_error _ -> ""

let redirect path target =
  let fd = Unix.openfile path
      [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_APPEND; Unix.O_CLOEXEC ] 0o600 in
  Unix.dup2 fd target;
  Unix.close fd

let flush_std () =
  (try flush stdout with Sys_error _ -> ());
  (try flush stderr with Sys_error _ -> ())

(* Give this process its own stdout and stderr back. *)
let restore_std (r : run) : unit =
  flush_std ();
  Unix.dup2 r.real_out Unix.stdout;
  Unix.dup2 r.real_err Unix.stderr;
  Unix.close r.real_out;
  Unix.close r.real_err

(* Where the front end's text belongs in what this process printed.  A build
   that proves first leaves that text in the channel's buffer, so a program it
   then runs (clang) can write before it: the text comes out at the next
   flush.  [start] puts this mark in the buffer in place of the text, and the
   mark moves with the flushes as the text would have. *)
let mark = "\000march-proofs\000"

let split_at_mark (s : string) : (string * string) option =
  let n = String.length s and m = String.length mark in
  let rec go i =
    if i + m > n then None
    else if s.[i] = '\000' && String.sub s i m = mark then
      Some (String.sub s 0 i, String.sub s (i + m) (n - i - m))
    else go (i + 1) in
  go 0

(* What was held of one channel: what had been written, and what was still in
   the buffer.  Called with the channel still going to [file]. *)
let take (ch : out_channel) (file : string) : string * string =
  let written = read_file file in
  (try flush ch with Sys_error _ -> ());
  let all = read_file file in
  let n = String.length written in
  (written, String.sub all n (max 0 (String.length all - n)))

(* Print the held text with [front] in place of the mark, and leave in the
   buffer what a build that proves first would still have there. *)
let show (ch : out_channel) ((written, buffered) : string * string) (front : string) : unit =
  let put_front s = match split_at_mark s with
    | Some (a, b) -> a ^ front ^ b
    | None -> s in
  output_string ch (put_front written);
  if written <> "" then flush ch;
  output_string ch (put_front buffered)

(* ── The child ───────────────────────────────────────────────────────── *)

let accepted_status = 40
let rejected_status = 41

let test_hook () = Sys.getenv_opt "MARCH_PROOF_OVERLAP_TEST"

let run_child (r : run) : 'a =
  (try
     (* Its own process group, so that one kill reaches z3. *)
     (try ignore (Unix.setsid ()) with Unix.Unix_error _ -> ());
     List.iter (fun s -> Sys.set_signal s Sys.Signal_default) [ Sys.sigint; Sys.sigterm ];
     ignore (Unix.sigprocmask Unix.SIG_UNBLOCK [ Sys.sigint; Sys.sigterm ]);
     (* [exit] in here must neither run the driver's own [at_exit] work nor
        read as an answer. *)
     at_exit (fun () -> Unix._exit 3);
     (* The collector stays as it is.  The emit workers make collections rare,
        because one copies the heap they share with their parent; the proofs
        allocate much more, and on forgepm rare collections cost memory (2.2 GB
        for a whole build against 2.1) and saved no time. *)
     redirect (child_out r) Unix.stdout;
     redirect (child_err r) Unix.stderr;
     (match test_hook () with
      | Some "die" -> Unix.kill (Unix.getpid ()) Sys.sigkill
      | Some s when String.starts_with ~prefix:"sleep:" s ->
        Unix.sleepf (float_of_string (String.sub s 6 (String.length s - 6)))
      | Some s when String.starts_with ~prefix:"trace:" s ->
        close_out (open_out (String.sub s 6 (String.length s - 6)))
      | _ -> ());
     Buffer.clear r.replay;
     let accepted = r.front_end () in
     (* Not [flush_std]: text that did not reach the file is no answer. *)
     flush stdout;
     flush stderr;
     Out_channel.with_open_bin (child_replay r) (fun oc ->
         Out_channel.output_string oc (Buffer.contents r.replay));
     Unix._exit (if accepted then accepted_status else rejected_status)
   with _ -> ());
  Unix._exit 3

(* ── The join ────────────────────────────────────────────────────────── *)

(* The proofs in this process, after a child that gave no answer.  An
   exception here is one a build that proves first dies of, outside the
   back end's handler; end as it would. *)
let run_here (r : run) : bool =
  Buffer.clear r.replay;
  Buffer.add_string r.replay r.before;
  print_string r.pending_out;
  prerr_string r.pending_err;
  match r.front_end () with
  | accepted -> accepted
  | exception e ->
    let bt = Printexc.get_raw_backtrace () in
    flush_std ();
    Printexc.default_uncaught_exception_handler e bt;
    exit 2

(** Wait for the proofs, if any are running, and print what is due.  Whether
    the program was accepted; [true] when nothing was started. *)
let settle () : bool =
  match !state with
  | Idle | Passed -> true
  | Rejected | Cancelled -> false
  | Running _ when Unix.getpid () <> !owner -> false
  | Running r ->
    let answer = if r.pid = 0 then None else waitpid_retry r.pid in
    let after = Buffer.contents r.replay in
    let out = take stdout (held_out r) and err = take stderr (held_err r) in
    restore_std r;
    (* From here on nothing may be asked of the child, and until the answer
       is known every question is answered no. *)
    state := Rejected;
    let accepted, front_out, front_err =
      match answer with
      | Some (Unix.WEXITED n) when n = accepted_status || n = rejected_status ->
        let accepted = n = accepted_status in
        let text pending file =
          pending ^ (if accepted && not !show_front_end then "" else read_file file) in
        let front_out = text r.pending_out (child_out r)
        and front_err = text r.pending_err (child_err r) in
        if not accepted then begin
          print_string front_out;
          prerr_string front_err
        end;
        Buffer.clear r.replay;
        Buffer.add_string r.replay r.before;
        Buffer.add_string r.replay (read_file (child_replay r));
        (accepted, front_out, front_err)
      | _ -> (run_here r, "", "") in
    if accepted then begin
      state := Passed;
      Buffer.add_string r.replay after;
      show stdout out front_out;
      show stderr err front_err;
      let actions = List.rev !queued in
      queued := [];
      List.iter (fun f -> f ()) actions
    end;
    accepted

(** Wait for the proofs.  Returns only if the program was accepted; call it
    before writing anything a user or a later build can see. *)
let join () : unit = if not (settle ()) then exit 1

(** Run [f] now, or once the proofs have passed if they are still running;
    never if they fail. *)
let when_passed (f : unit -> unit) : unit =
  match !state with
  | Idle | Passed -> f ()
  | Rejected | Cancelled -> ()
  | Running _ -> queued := f :: !queued

(** The front end's diagnostics are not to be printed if the program is
    accepted: for an error that, without the overlap, ends the build before
    they are printed. *)
let omit_front_end_text () : unit = show_front_end := false

let cancel (code : int) (_ : int) : unit =
  if Unix.getpid () <> !owner then Unix._exit code;
  Hashtbl.iter (fun pid () -> kill pid Sys.sigkill) tracked;
  (match !state with
   | Running r ->
     state := Cancelled;
     kill_child r;
     restore_std r
   | Idle | Passed -> ()
   | Rejected | Cancelled -> state := Cancelled);
  exit code

(** Fork, run [front_end] in the child, and return in the parent.
    [front_end] runs the proofs and prints the front end's diagnostics, and
    says whether the program is accepted; what it adds to [replay] is put
    where it would be had it run here.  Call it at most once in a process.
    With no directory for the temporary files, [front_end] runs here, now. *)
let start ~(replay : Buffer.t) ~(front_end : unit -> bool) : unit =
  match Filename.temp_dir "march-proofs" "" with
  | exception Sys_error _ -> if not (front_end ()) then exit 1
  | dir ->
  (* A z3 started before the fork would be one process answering two. *)
  March_refine.Refine.shutdown ();
  owner := Unix.getpid ();
  (* Not interrupted between the fork and the record of it. *)
  let signals = [ Sys.sigint, 130; Sys.sigterm, 143 ] in
  let old_mask = Unix.sigprocmask Unix.SIG_BLOCK (List.map fst signals) in
  let r = { pid = 0; front_end; replay; before = Buffer.contents replay; dir;
            pending_out = ""; pending_err = "";
            real_out = Unix.dup ~cloexec:true Unix.stdout;
            real_err = Unix.dup ~cloexec:true Unix.stderr } in
  (* Hold the output from here on, and take back what is still in the buffers:
     it is printed with the front end's text. *)
  let hold ch fd file =
    redirect file fd;
    flush ch;
    let pending = read_file file in
    Unix.truncate file 0;
    pending in
  let pending_out = hold stdout Unix.stdout (held_out r) in
  let pending_err = hold stderr Unix.stderr (held_err r) in
  let r = { r with pending_out; pending_err } in
  let pid =
    if test_hook () = Some "nofork" then 0
    else match Unix.fork () with
      | 0 -> run_child r
      | pid -> pid
      | exception _ -> 0 in
  let r = { r with pid } in
  state := Running r;
  Buffer.clear replay;
  print_string mark;
  prerr_string mark;
  at_exit (fun () -> if Unix.getpid () = !owner then remove_dir r);
  at_exit (fun () ->
      if Unix.getpid () = !owner && !state <> Cancelled then join ());
  List.iter (fun (s, code) ->
      try Sys.set_signal s (Sys.Signal_handle (cancel code))
      with Invalid_argument _ | Sys_error _ -> ()) signals;
  handles_signals := true;
  ignore (Unix.sigprocmask Unix.SIG_SETMASK old_mask);
  match test_hook () with
  | Some s when String.starts_with ~prefix:"exit:" s ->
    prerr_endline "the back end failed";
    exit (int_of_string (String.sub s 5 (String.length s - 5)))
  | _ -> ()

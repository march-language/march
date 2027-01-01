(** [base_env] — the delta-rule builtin table (core-march.md §4.4).

    Extracted verbatim from eval.ml — no behavior change.  This module is a
    LEAF with respect to the evaluator: it calls no evaluator function
    directly.  Where a builtin must re-enter evaluation it goes through the
    [Eval_prim] hook refs ([eval_expr_hook], [apply_hook], [run_scheduler_hook],
    [iface_dispatch_hook]) that eval.ml installs at startup — the same
    indirection that existed before this extraction.

    Shared runtime state (actor registry, type tables, vault, logging) lives in
    [Eval_runtime]; this module and [Eval] both depend on it. *)

open March_ast.Ast
open Eval_types
open Eval_prim
open Eval_runtime
open Eval_simd
open Eval_session
open Eval_net

(* read_line / io_read_line drop a trailing '\r' as well as the '\n', the same
   as march_io_read_line, so a CRLF line reads the same in both backends. *)
let strip_trailing_cr s =
  let n = String.length s in
  if n > 0 && s.[n - 1] = '\r' then String.sub s 0 (n - 1) else s

(* string_to_float / float_from_string (#1178): exactly what C strtod accepts in
   the "C" locale with the WHOLE string consumed, which is the native runtime's
   grammar (march_float_syntax_ok in runtime/march_runtime.c states it; the JS
   runtime matches too, and test/native/string_to_float_grammar.march pins all
   three backends). Leading C whitespace is skipped, trailing is not; inf,
   infinity and nan (optionally nan(chars)) are case-insensitive; hex floats are
   accepted. OCaml's [float_of_string] is not that grammar on its own: it also
   takes `_` separators ("1_000") and hands nan(...) to the host libc. So the
   shape is checked here and [float_of_string] only computes a decimal value.
   Hex goes through [hex_float] below: OCaml's own hex reader rounds twice in
   the subnormal range (0x4e9e.85bc87c31aaep-1037 came out one ulp high). *)

(* [digits] (hex, no point) times 2^[e], correctly rounded: to nearest, ties to
   even, with gradual underflow, as strtod rounds it. The first 57+ bits are
   kept exactly in [m]; any nonzero digit past them only sets [sticky], which
   is all a rounding decision needs. *)
let hex_float (digits : string) (e : int) : float =
  let m = ref 0 and extra = ref 0 and sticky = ref false in
  String.iter (fun c ->
      let d = match c with
        | '0' .. '9' -> Char.code c - Char.code '0'
        | 'a' .. 'f' -> Char.code c - Char.code 'a' + 10
        | _ -> Char.code c - Char.code 'A' + 10 in
      if !m lsr 56 = 0 then m := (!m lsl 4) lor d
      else begin extra := !extra + 4; if d <> 0 then sticky := true end)
    digits;
  if !m = 0 then 0.0
  else begin
    let e = e + !extra in
    let rec bits n acc = if n = 0 then acc else bits (n lsr 1) (acc + 1) in
    let bl = bits !m 0 in
    let top = bl + e in                (* m * 2^e lies in [2^(top-1), 2^top) *)
    if top > 1025 then Float.infinity
    else if top < -1075 then 0.0
    else begin
      let keep = min 53 (top + 1074) in  (* bits a double keeps here *)
      let shift = bl - keep in
      if shift <= 0 then Float.ldexp (float_of_int !m) e
      else begin
        let q = !m lsr shift in
        let rem = !m land ((1 lsl shift) - 1) in
        let half = 1 lsl (shift - 1) in
        let up = rem > half || (rem = half && (!sticky || q land 1 = 1)) in
        let q = if up then q + 1 else q in
        Float.ldexp (float_of_int q) (e + shift)
      end
    end
  end

let march_float_of_string (s : string) : float option =
  let n = String.length s in
  let i = ref 0 in
  while !i < n && (s.[!i] = ' ' || (s.[!i] >= '\t' && s.[!i] <= '\r')) do incr i done;
  let neg = !i < n && s.[!i] = '-' in
  if !i < n && (s.[!i] = '+' || s.[!i] = '-') then incr i;
  let body = String.sub s !i (n - !i) in
  let len = String.length body in
  let lower = String.lowercase_ascii body in
  let is_dec c = c >= '0' && c <= '9' in
  let is_hex c = is_dec c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') in
  let numeric () : float option =
    (* [digits ("." digits?)? | "." digits] then an optional exponent *)
    let hex = len >= 2 && body.[0] = '0' && (body.[1] = 'x' || body.[1] = 'X') in
    let dig = if hex then is_hex else is_dec in
    let buf = Buffer.create len in       (* the digits, point dropped *)
    let nfrac = ref 0 in
    let p = ref (if hex then 2 else 0) in
    while !p < len && dig body.[!p] do Buffer.add_char buf body.[!p]; incr p done;
    if !p < len && body.[!p] = '.' then begin
      incr p;
      while !p < len && dig body.[!p] do
        Buffer.add_char buf body.[!p]; incr p; incr nfrac
      done
    end;
    let exp_ok, pexp =
      if !p < len
         && (if hex then body.[!p] = 'p' || body.[!p] = 'P'
             else body.[!p] = 'e' || body.[!p] = 'E') then begin
        incr p;
        let eneg = !p < len && body.[!p] = '-' in
        if !p < len && (body.[!p] = '+' || body.[!p] = '-') then incr p;
        let ne = ref 0 and v = ref 0 in
        while !p < len && is_dec body.[!p] do
          (* saturate: anything this large is already inf or 0 *)
          if !v < 100_000_000 then
            v := !v * 10 + (Char.code body.[!p] - Char.code '0');
          incr p; incr ne
        done;
        (!ne > 0, if eneg then - !v else !v)
      end else (true, 0)
    in
    if Buffer.length buf = 0 || not exp_ok || !p <> len then None
    else if hex then Some (hex_float (Buffer.contents buf) (pexp - 4 * !nfrac))
    else
      (* A validated decimal body (no sign, no `_`, no whitespace) is a
         subset of what [float_of_string] reads; it is strtod underneath. *)
      float_of_string_opt body
  in
  let nan_chars c = is_dec c || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_' in
  let is_nan () =
    lower = "nan"
    || (len >= 5 && String.sub lower 0 4 = "nan(" && body.[len - 1] = ')'
        && String.for_all nan_chars (String.sub body 4 (len - 5)))
  in
  let sign f = if neg then -. f else f in
  if len = 0 then None
  else if lower = "inf" || lower = "infinity" then Some (sign Float.infinity)
  else if is_nan () then Some (sign Float.nan)
  else Option.map sign (numeric ())

(* __try_call / __try_call_val: run the thunk (a 1-arg lambda whose argument
   is ignored) and reflect any runtime failure as Err.  The failure is handled
   here, so the frames a panic leaves on the March stack for a backtrace are
   dropped back to the mark taken on entry: kept, they surfaced in every later
   backtrace, the printed one and a Diagnostics crash report alike. *)
(* A JSON number's text, byte-for-byte what march_json_number_text (runtime)
   and march_json_number_string (JS) write: an integral value in Int range as
   an Int, NaN/infinities as null, any other value as JavaScript's
   Number.prototype.toString writes it -- the shortest decimal that reads
   back as exactly [f], laid out with an exponent below 1e-6 and from 1e21.
   The runtime gets the digits from Schubfach; here they come from the
   fewest digits p whose correctly rounded form ("%.*e") reads back as [f].
   That form is the closest p-digit decimal, so it is in [f]'s rounding
   interval whenever any p-digit decimal is -- except at a power of two,
   where the interval below [f] is half as wide as the one above, so the
   decimal one unit away on the other side is tried as well. *)
let json_shortest_digits (v : float) : int * int =
  (* v finite, > 0: returns (digits, e) with v ~ digits * 10^e, no trailing zeros *)
  let parse s =
    let epos = String.index s 'e' in
    let d = ref 0 in
    for i = 0 to epos - 1 do
      let c = s.[i] in
      if c >= '0' && c <= '9' then d := !d * 10 + (Char.code c - 48)
    done;
    let ex = String.sub s (epos + 1) (String.length s - epos - 1) in
    let ex = if ex.[0] = '+' then String.sub ex 1 (String.length ex - 1) else ex in
    (!d, int_of_string ex) in
  let rec strip d e = if d >= 10 && d mod 10 = 0 then strip (d / 10) (e + 1) else (d, e) in
  let pow2 = fst (Float.frexp v) = 0.5 in
  let rec go p =
    let s = Printf.sprintf "%.*e" (p - 1) v in
    let (d, ex) = parse s in
    let e = ex - (p - 1) in
    if float_of_string s = v then strip d e
    else begin
      let alt =
        if pow2 then
          let d2 = if float_of_string s > v then d - 1 else d + 1 in
          if d2 > 0 && float_of_string (Printf.sprintf "%de%d" d2 e) = v then Some (strip d2 e)
          else None
        else None in
      match alt with Some r -> r | None -> go (p + 1)
    end in
  go 1

let json_format_float_js (f : float) : string =
  if f = 0.0 then "0" else begin
    let b = Buffer.create 32 in
    let v = if f < 0.0 then (Buffer.add_char b '-'; -. f) else f in
    let (digits, e) = json_shortest_digits v in
    let d = string_of_int digits in
    let k = String.length d in
    let n = e + k in
    if k <= n && n <= 21 then begin
      Buffer.add_string b d; Buffer.add_string b (String.make (n - k) '0')
    end else if 0 < n && n <= 21 then begin
      Buffer.add_string b (String.sub d 0 n); Buffer.add_char b '.';
      Buffer.add_string b (String.sub d n (k - n))
    end else if -6 < n && n <= 0 then begin
      Buffer.add_string b "0."; Buffer.add_string b (String.make (- n) '0');
      Buffer.add_string b d
    end else begin
      let x = n - 1 in
      Buffer.add_char b d.[0];
      if k > 1 then (Buffer.add_char b '.'; Buffer.add_string b (String.sub d 1 (k - 1)));
      Buffer.add_char b 'e';
      Buffer.add_char b (if x < 0 then '-' else '+');
      Buffer.add_string b (string_of_int (abs x))
    end;
    Buffer.contents b
  end

let json_number_text (f : float) : string =
  (* integral |f| < 2^53: the exact digits are the shortest form *)
  if f > -9007199254740992.0 && f < 9007199254740992.0
     && Float.of_int (Float.to_int f) = f
  then string_of_int (Float.to_int f)
  else if Float.is_finite f then json_format_float_js f
  else "null"

(* string_repeat / String.repeat.  The same limits and messages as native
   march_string_repeat (runtime/march_runtime.c): "" at once for an empty
   string or n <= 0; a result over [repeat_max_bytes] (OCaml's
   Sys.max_string_length on a 64-bit host, which native also uses) is
   "string too large (repeat overflow)"; a smaller one that cannot be
   allocated is "out of memory", not an uncaught OCaml exception. *)
let repeat_max_bytes = Sys.max_string_length

let repeat_string (s : string) (n : int) : value =
  let len = String.length s in
  if len = 0 || n <= 0 then VString ""
  else if n > repeat_max_bytes / len then
    eval_error "string too large (repeat overflow)"
  else
    match Bytes.create (len * n) with
    | exception Out_of_memory -> eval_error "out of memory"
    | b ->
      for i = 0 to n - 1 do Bytes.blit_string s 0 b (i * len) len done;
      VString (Bytes.unsafe_to_string b)

let try_call_thunk (thunk : value) : value =
  let restore_stack = !Eval_prim.march_stack_mark () in
  let err s = restore_stack (); VCon ("Err", [VString s]) in
  try VCon ("Ok", [!apply_hook thunk [VBool true]])
  with
  | BlockedOnReceive    -> raise BlockedOnReceive
  | Assert_failure msg -> err msg
  | Match_failure msg  -> err ("match failure: " ^ msg)
  | Eval_error msg     -> err msg
  | Failure msg        -> err msg
  | Division_by_zero   -> err "division by zero"
  | Stack_overflow     -> err "stack overflow"
  | Invalid_argument m -> err ("invalid argument: " ^ m)
  | exn                -> err (Printexc.to_string exn)

(* The IPv4 address HTTP servers and tcp_listen bind to: any address until
   http_server_bind_host sets it (mirrors march_http_bind_addr in the C runtime). *)
let http_bind_addr = ref Unix.inet_addr_any

(* ocap phase 4: the run-time authority (runtime/march_runtime.c has the
   compiled twin, march_runtime.mjs the JS one). [cap_slot] is the current
   green thread's slot (a [List(Authority.Layer)], [Nil] when empty);
   [cap_launch] the launch layers, written once. A CapAuthRef is the list
   value itself. *)
let cap_nil = Eval_runtime.cap_nil
let cap_slot : value ref = Eval_runtime.cap_slot
let cap_launch : value option ref = ref None
let cap_is_empty = function VCon ("Nil", []) -> true | _ -> false
let cap_layers_now () =
  if not (cap_is_empty !cap_slot) then !cap_slot
  else match !cap_launch with Some l -> l | None -> cap_nil
let cap_grant_text =
  lazy (String.trim (Option.value (Sys.getenv_opt "MARCH_GRANT") ~default:""))

(* A fresh program launch (ocap phase 4): no launch layers, an empty slot. *)
let reset_cap_authority () =
  cap_launch := None;
  cap_slot := cap_nil

(* Write streams opened by file_open_write.  The interpreter's file handles
   are channels passed around as the Int [Obj.magic chan] (file_open), and a
   channel does not say which way it points, so this table remembers the
   ones that write: file_seek must use seek_out on them, file_close must
   flush them (close_out), and the read builtins must not read them.  The
   table holds the channel itself, so the handle stays reachable until it is
   closed. *)
let write_chans : (int, out_channel) Hashtbl.t = Hashtbl.create 8

(* File.Dir (ocap phase 2): lib/eval/eval_beneath_stubs.c, which compiles
   runtime/march_file_beneath.c's core, so a path beneath a directory is
   refused and resolved by the same C as in a compiled binary.  Each returns
   an fd (or 0 / names) or a negative errno. *)
external beneath_dir_open : string -> int = "march_eval_dir_open"
external beneath_open : int -> string -> int -> int = "march_eval_beneath_open"
external beneath_list : int -> string -> int * string array = "march_eval_beneath_list"
external beneath_errinfo : int -> int * string = "march_eval_beneath_errinfo"

(* The FileError for errno [e] on [rel]: march_file_beneath.c's beneath_err
   ([listing]: ENOTDIR is IsDirectory, as dir_list reports it; [dir_open]: a
   plain open of a path, where ELOOP/EXDEV are an IoError, not Escapes). *)
let beneath_error ?(dir_open = false) ~(listing : bool) (rel : string) (e : int) : value =
  let (kind, msg) = beneath_errinfo e in
  match kind with
  | 0 when not dir_open -> VCon ("Escapes", [VString rel])
  | 1 -> VCon ("NotFound", [VString rel])
  | 2 -> VCon ("Permission", [VString rel])
  | 3 -> VCon ("IsDirectory", [VString rel])
  | 4 when listing -> VCon ("IsDirectory", [VString rel])
  | _ -> VCon ("IoError", [VString (Printf.sprintf "%s: %s" rel msg)])

(* file_write / file_append / file_append_sync: mirror march_file_put in
   runtime/march_runtime.c.  Unix-level calls, not an out_channel, so a
   deferred write error surfacing at close (ENOSPC, EIO) is an [Err], not
   swallowed by [close_out_noerr]; a payload up to 64 KiB reaches the kernel
   in one write(2), so O_APPEND writers don't interleave within a line;
   [~durable] fsyncs before close.  Every failure maps through
   [file_error_of_unix], as the C runtime's mk_err_errno_file_rw does. *)
let fsync_parent_dir (path : string) : unit =
  let dfd = Unix.openfile (Filename.dirname path) [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
  Fun.protect ~finally:(fun () -> try Unix.close dfd with Unix.Unix_error _ -> ())
    (fun () ->
      (* EINVAL / ENOTSUP: the filesystem cannot sync a directory; no data lost. *)
      try Unix.fsync dfd
      with Unix.Unix_error ((Unix.EINVAL | Unix.EOPNOTSUPP), _, _) -> ())

let file_put (path : string) (data : string) (mode : Unix.open_flag list)
    ~(durable : bool) : value =
  let base = Unix.O_WRONLY :: Unix.O_CLOEXEC :: mode in
  (* A durable call that CREATES the file also syncs the parent directory
     (march_fsync_parent_dir in the C runtime): O_EXCL first to learn whether
     it creates; a file that vanished in between, or a dangling symlink, falls
     back to a plain O_CREAT open and syncs the directory anyway. *)
  let created = ref false in
  let open_ () =
    if not durable then Unix.openfile path (Unix.O_CREAT :: base) 0o666
    else
      match Unix.openfile path (Unix.O_CREAT :: Unix.O_EXCL :: base) 0o666 with
      | fd -> created := true; fd
      | exception Unix.Unix_error (Unix.EEXIST, _, _) ->
        (match Unix.openfile path base 0o666 with
         | fd -> fd
         | exception Unix.Unix_error (Unix.ENOENT, _, _) ->
           created := true;
           Unix.openfile path (Unix.O_CREAT :: base) 0o666)
  in
  match open_ () with
  | exception Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e])
  | fd ->
    let failed =
      try
        let len = String.length data in
        let off = ref 0 in
        while !off < len do
          match Unix.single_write_substring fd data !off (len - !off) with
          | 0 -> raise (Unix.Unix_error (Unix.EIO, "write", path))
          | n -> off := !off + n
          | exception Unix.Unix_error (Unix.EINTR, _, _) -> ()
        done;
        if durable then Unix.fsync fd;
        None
      with Unix.Unix_error (e, _, _) -> Some e
    in
    match failed with
    | Some e ->
      (try Unix.close fd with Unix.Unix_error _ -> ());
      VCon ("Err", [file_error_of_unix path e])
    | None ->
      (* close is checked (deferred write errors land here) but never
         retried: after EINTR the fd is already gone on Linux and macOS. *)
      (match Unix.close fd with
       | () | exception Unix.Unix_error (Unix.EINTR, _, _) ->
         (match if !created then fsync_parent_dir path with
          | () -> VCon ("Ok", [VAtom "ok"])
          | exception Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e]))
       | exception Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e]))

let vault_create ?element_type ?(register_name = true) name =
  let registry_key = (name, Option.is_some element_type) in
  let id = !vault_next_id in
  incr vault_next_id;
  let tbl = vault_make_table ?element_type id name in
  Hashtbl.replace vault_registry id tbl;
  (* Register name → id so any actor can look it up by name. *)
  if register_name then Hashtbl.replace vault_name_registry registry_key id;
  (* If called inside an actor, register a cleanup thunk so the table and
     its name entry are removed when the owning actor crashes or exits.
     At top-level (current_pid = None) both live until program exit. *)
  (match !current_pid with
   | Some pid ->
     let cleanup () =
       Hashtbl.remove vault_registry id;
       if Hashtbl.find_opt vault_name_registry registry_key = Some id then
         Hashtbl.remove vault_name_registry registry_key
     in
     register_resource_ocaml pid (Printf.sprintf "vault:%s" name) cleanup
   | None -> ());
  id

(* Mirrors march_tcp_connect: disable Nagle on a connected client socket, so a
   request written as several small writes isn't held for the peer's delayed
   ACK (~40 ms per round trip on Linux).  Best-effort. *)
let tcp_client_nodelay fd =
  try Unix.setsockopt fd Unix.TCP_NODELAY true with Unix.Unix_error _ -> ()

(* Contextual escaper: the interpreter's half of html_escape_ctx. The
   escapers themselves live in March_ctxesc.Escape so the interpreter and the
   C runtime cannot drift apart -- an interpreter that escapes differently
   from compiled code is precisely how the ~H ADT misread stayed hidden (see
   specs/progress/2026-08-05-h-sigil-adt-misread.md).  Shared by the
   html_escape_ctx and html_hole builtins below. *)
let html_escape_ctx_impl =
  let rec iolist_flatten v =
    match v with
    | VCon ("Empty", []) -> ""
    | VCon ("Str", [VString s]) -> s
    | VCon ("Segments", [lst]) ->
      let rec concat_list l =
        match l with
        | VCon ("Nil", []) -> ""
        | VCon ("Cons", [h; t]) -> iolist_flatten h ^ concat_list t
        | _ -> ""
      in
      concat_list lst
    | _ -> ""
  in
  function
  | [VInt id; v] ->
    let is_html_ctx = id = 0 in
    (match v with
     (* Already-safe HTML, and the context is HTML: insert verbatim.
        Anywhere else it is a context mismatch, so it gets flattened and
        then escaped for wherever it actually landed. *)
     (* Context-indexed trust: each Trusted* type names the one context
        its string may be inserted into verbatim. `Safe` is the legacy
        context-free form, treated as HTML trust. Mirrors the table in
        lib/tir/llvm_emit.ml -- the compiled backend resolves this
        statically, the interpreter at runtime, and they must agree. *)
     | VCon (("Safe" | "TrustedHtml"), [VString s]) when id = 0 -> VString s
     | VCon ("TrustedAttr", [VString s]) when id = 1 -> VString s
     | VCon ("TrustedUrl", [VString s]) when id = 2 || id = 3 || id = 10 -> VString s
     | VCon ("TrustedCss", [VString s]) when id = 4 || id = 7 -> VString s
     (* Both JS escapers: 5 inside a string literal, 9 at an expression
        position. They differ in POSITION within one language, like the
        url and css pairs above, and expression position is the only place
        trusted JS is worth inserting at all. *)
     | VCon ("TrustedJs", [VString s]) when id = 5 || id = 9 -> VString s
     (* Trusted, but not for THIS context -- escape it like anything else. *)
     | VCon (("Safe" | "TrustedHtml" | "TrustedAttr" | "TrustedUrl"
             | "TrustedCss" | "TrustedJs"), [VString s]) ->
       VString (March_ctxesc.Escape.apply_id id s)
     | (VCon ("Empty", []) | VCon ("Str", _) | VCon ("Segments", _))
       when is_html_ctx -> VString (iolist_flatten v)
     | VCon ("Empty", []) | VCon ("Str", _) | VCon ("Segments", _) ->
       VString (March_ctxesc.Escape.apply_id id (iolist_flatten v))
     | VString s -> VString (March_ctxesc.Escape.apply_id id s)
     | v -> VString (March_ctxesc.Escape.apply_id id (value_display v)))
  | _ -> eval_error "html_escape_ctx: expected (Int, value)"

(* The polymorphic `hash`, bit-for-bit the compiled one (lib/tir/lower.ml
   `hash_specs` and Hash$Unit/Hash$Atom; the prelude's container impls).
   [hash_mix] is the prelude's combine, `(acc & m) * 31 + (h & m)` with
   m = 2^48 - 1, kept in Int64 so it is the same where an OCaml int is
   narrower.  -0.0 hashes as 0.0 since the two are `==`.  A list's spine is
   walked in a loop, so a long list does not grow the OCaml stack. *)
let hash_mask48 = 0xFFFFFFFFFFFFL

let hash_mix (acc : int64) (h : int64) : int64 =
  Int64.(add (mul (logand acc hash_mask48) 31L) (logand h hash_mask48))

(* A payload atom's rendering without the '-' of a float zero ("-0." with no
   digit after it): 0.0 == -0.0, so `:x(0.0)` and `:x(-0.0)` are equal atoms
   and must hash alike.  march_hash_atom (runtime/march_ctor_desc.h) skips the
   same bytes; JS renders both zeros as "0". *)
let drop_zero_signs (s : string) : string =
  let n = String.length s in
  let at i c = i < n && s.[i] = c in
  let digit i = i < n && s.[i] >= '0' && s.[i] <= '9' in
  let b = Buffer.create n in
  String.iteri (fun i c ->
      if not (c = '-' && at (i + 1) '0' && at (i + 2) '.' && not (digit (i + 3)))
      then Buffer.add_char b c) s;
  Buffer.contents b

let rec hash_value (v : value) : int64 =
  match v with
  | VInt n    -> march_hash_int64 (Int64.of_int n)
  | VFloat f  ->
    let f = if f = 0.0 then 0.0 else f in
    march_hash_int64 (Int64.bits_of_float f)
  | VString s -> march_hash_string64 s
  | VBool b   -> if b then 1L else 0L
  | VUnit     -> 0L
  | VAtom a   ->
    (* The compiled atom value (Llvm_ctx.atom_hash): FNV-1a 64 of the name,
       bit 0 forced on, bit 63 := bit 62; then mixed like an Int, as
       march_hash_atom (runtime/march_ctor_desc.h) does. *)
    let open Int64 in
    let h = ref 0xcbf29ce484222325L in
    String.iter (fun c -> h := mul (logxor !h (of_int (Char.code c))) 0x100000001b3L) a;
    let h = !h in
    let bit62 = logand (shift_right_logical h 62) 1L in
    let v = logor (logor (logand h 0x7FFFFFFFFFFFFFFFL) (shift_left bit62 63)) 1L in
    march_hash_int64 v
  (* A payload atom (`:foo(1)`, a [VCon] with a lower-case tag): the string
     hash of its rendering, `foo(1)`, as march_hash_atom hashes a payload cell
     (runtime/march_ctor_desc.h) and march_hash_atom in march_runtime.mjs. *)
  | VCon (tag, _ :: _) when tag <> "" && tag.[0] >= 'a' && tag.[0] <= 'z' ->
    march_hash_string64 (drop_zero_signs (value_to_string v))
  | VTuple (x :: (_ :: _ as rest)) ->
    List.fold_left (fun acc y -> hash_mix acc (hash_value y)) (hash_value x) rest
  | _ ->
    (match type_name_of_value v with
     | Some "List" ->
       let rec go acc = function
         | VCon ("Cons", [h; t]) -> go (hash_mix acc (hash_value h)) t
         | _ -> acc
       in
       go 1L v
     | Some "Option" ->
       (match v with
        | VCon ("Some", [x]) -> hash_mix 1L (hash_value x)
        | _ -> 0L)
     | Some "Result" ->
       (match v with
        | VCon ("Ok", [x])  -> hash_mix 0L (hash_value x)
        | VCon ("Err", [e]) -> hash_mix 1L (hash_value e)
        | _ -> 0L)
     | Some tname ->
       (match find_impl_for "Hash" v tname with
        | Some hash_fn ->
          (match !apply_hook hash_fn [v] with
           | VInt n -> Int64.of_int n
           | _ -> eval_error "hash: a Hash impl returned a non-Int")
        | None -> Int64.of_int (Hashtbl.hash v))
     | None -> Int64.of_int (Hashtbl.hash v))

(* random_int's generator, self-seeded from the OS on first use. *)
let random_int_state : Random.State.t Lazy.t =
  lazy (Random.State.make_self_init ())

(* Actor.call / Actor.call_untyped: enqueue the call for the target's handler
   and run the scheduler until it is answered, failed or out of time. The
   typed form ([typed]) takes a call constructor, whose name selects the
   handler and whose arguments are the payload; the untyped form takes a
   sentinel whose name, or tag index, selects it. *)
let actor_call_impl ~typed name =
  (* A typed call fails with a CallFailure value, the untyped form with its
     text (stdlib/actor.march, CallFailure.to_string). *)
  let fail why =
    VCon ("Err", [if typed then call_error_value why else VString (call_error_text why)]) in
  function
        | [VPid pid; msg; VInt timeout_ms] ->
          let call_started_ms = Unix.gettimeofday () *. 1000. in
          let deadline_ms = call_started_ms +. float_of_int timeout_ms in
          let ref_id = !next_call_ref in
          next_call_ref := ref_id + 1;
          let sentinel_tag, payload = match msg with
            | VCon (tag, args) -> tag, args
            | VAtom tag     -> tag, []
            | _ -> eval_error "%s: message must be a constructor, got %s"
                     name (value_to_string msg)
          in
          (match Hashtbl.find_opt actor_registry pid with
           | None -> fail Call_not_found
           | Some inst when not inst.ai_alive -> fail Call_not_alive
           | Some inst ->
             let handlers = inst.ai_def.actor_handlers in
             let handler_name =
               if typed then
                 (* A call constructor names its handler: `Bump`, or
                    `Counter_Msg.Bump` where the name is shared. A prefix
                    naming another actor's messages finds nothing here. *)
                 let bare, owner = match String.rindex_opt sentinel_tag '.' with
                   | Some i -> String.sub sentinel_tag (i + 1) (String.length sentinel_tag - i - 1),
                               Some (String.sub sentinel_tag 0 i)
                   | None -> sentinel_tag, None in
                 let own_type = inst.ai_name ^ "_Msg" in
                 let owner_ok = match owner with
                   | None -> true
                   | Some o ->
                     let lo = String.length o and ls = String.length own_type in
                     o = own_type || (lo > ls && String.sub o (lo - ls - 1) (ls + 1) = "." ^ own_type) in
                 if owner_ok && List.exists (fun h -> h.ah_msg.txt = bare) handlers
                 then Some bare else None
               else if List.exists (fun h -> h.ah_msg.txt = sentinel_tag) handlers
               then Some sentinel_tag
               else
                 (* Tag-index routing: the sentinel's ctor index within its own
                    declared type picks the handler at that index. *)
                 (match Hashtbl.find_opt ctor_type_tbl sentinel_tag with
                  | Some tyname ->
                    (match Hashtbl.find_opt ffi_type_decl_tbl tyname with
                     | Some (March_ast.Ast.TDVariant variants) ->
                       let rec idx i = function
                         | [] -> None
                         | (v : March_ast.Ast.variant) :: rest ->
                           if v.var_name.txt = sentinel_tag then Some i
                           else idx (i + 1) rest
                       in
                       (match idx 0 variants with
                        | Some i ->
                          (match List.nth_opt handlers i with
                           | Some h -> Some h.ah_msg.txt
                           | None -> None)
                        | None -> None)
                     | _ -> None)
                  | None -> None)
             in
             (match handler_name with
              | None -> fail Call_timeout
              | Some hname ->
                Hashtbl.replace open_calls ref_id (pid, true);
                (* The reply id is the handler's first argument; a typed call's
                   payload follows it. *)
                mailbox_enqueue inst
                  (VCon (runtime_call_prefix ^ hname,
                         VInt ref_id :: (if typed then payload else [])));
                !run_scheduler_hook ();
                (* The call is over whatever happened: close it. *)
                Hashtbl.remove open_calls ref_id;
                let failure = Hashtbl.find_opt call_failures ref_id in
                Hashtbl.remove call_failures ref_id;
                match failure with
                | Some reason ->
                  Hashtbl.remove pending_replies ref_id;
                  Hashtbl.remove pending_reply_times ref_id;
                  fail reason
                | None ->
                (* timeout_ms is a REAL wall-clock deadline, not decoration.
                   The interpreter's scheduler runs a handler to completion
                   inside the pass above, so "a reply is present" says nothing
                   about when it arrived: a handler that burned ten seconds
                   before replying used to be reported as answering in time
                   even against a 1ms timeout, and that is precisely the case
                   test/native/actor_call_late_reply.march is built on.
                   actor_reply timestamps each reply; compare it here.

                   A late reply is DISCARDED, not left behind: the interpreter
                   correlates by a private ref_id so it could never be
                   misdelivered to a later call, but leaving it in the table
                   would leak one entry per timed-out call. *)
                let answered_at = Hashtbl.find_opt pending_reply_times ref_id in
                (match Hashtbl.find_opt pending_replies ref_id with
                 | Some result ->
                   Hashtbl.remove pending_replies ref_id;
                   Hashtbl.remove pending_reply_times ref_id;
                   let in_time = match answered_at with
                     | Some t -> t <= deadline_ms
                     | None   -> true   (* no timestamp: treat as in time *)
                   in
                   if in_time then VCon ("Ok", [result])
                   else fail Call_timeout
                 | None ->
                   Hashtbl.remove pending_reply_times ref_id;
                   fail Call_timeout)))
        | _ -> eval_error "%s: expected (Pid, message, Int)" name

let base_env : env =
  (* δ-rules — core-march.md §4.4. These bindings ARE the primitive operators;
     surface `a + b` etc. is ordinary application (EApp) of the VBuiltin bound
     here, dispatched via E-App-Prim (§4.2) — there is no separate arithmetic
     evaluation path. *)
  [ (* Integer arithmetic *)
    ("+",  arith_num int_add ( +. ) "+")   (* δ-Add-I / δ-Add-F — §4.4 *)
  ; ("-",  arith_num int_sub ( -. ) "-")   (* δ-Sub-I / δ-Sub-F — §4.4 *)
  ; ("*",  arith_num int_mul ( *. ) "*")   (* δ-Mul-I / δ-Mul-F — §4.4 *)
  ; ("/",  VBuiltin ("/", function       (* δ-Div-I / δ-Div-F / δ-Div-0 / δ-Div-0F — §4.4 *)
        | [VInt a;   VInt b]   when b <> 0   -> VInt (a / b)
        | [VFloat a; VFloat b] when b <> 0.0 -> VFloat (a /. b)
        | [VInt _;   VInt 0]                 -> eval_error "division by zero"
        (* Float division by zero: unlike integer sdiv, OCaml/IEEE 754 silently
           returns infinity rather than raising an exception, so we must catch it
           explicitly.  Same guard applies to the /. operator below. *)
        | [VFloat _; VFloat 0.0]             -> eval_error "division by zero"
        | _ -> eval_error "builtin /: expected two numbers"))
  ; ("%",  VBuiltin ("%", function       (* δ-Mod-I / δ-Mod-0 — §4.4 *)
        | [VInt a; VInt b] when b <> 0 -> VInt (a mod b)
        | [VInt _; VInt 0]             -> eval_error "modulo by zero"
        | _ -> eval_error "builtin %%: expected two integers"))
    (* Float arithmetic *)
  ; ("+.", VBuiltin ("+.", fun args -> match args with
        | [VFloat a; VFloat b] -> VFloat (a +. b)
        | [VInt _; _] | [_; VInt _] ->
          eval_error "+.: arguments must be Float, not Int — use `+` for Int or `int_to_float` to convert"
        | _ -> eval_error "+.: expected two Floats, got %s"
            (String.concat " and " (List.map value_to_string args))))
  ; ("-.", VBuiltin ("-.", fun args -> match args with
        | [VFloat a; VFloat b] -> VFloat (a -. b)
        | [VInt _; _] | [_; VInt _] ->
          eval_error "-.: arguments must be Float, not Int — use `-` for Int or `int_to_float` to convert"
        | _ -> eval_error "-.: expected two Floats, got %s"
            (String.concat " and " (List.map value_to_string args))))
  ; ("*.", VBuiltin ("*.", fun args -> match args with
        | [VFloat a; VFloat b] -> VFloat (a *. b)
        | [VInt _; _] | [_; VInt _] ->
          eval_error "*.: arguments must be Float, not Int — use `*` for Int or `int_to_float` to convert"
        | _ -> eval_error "*.: expected two Floats, got %s"
            (String.concat " and " (List.map value_to_string args))))
  ; ("/.", VBuiltin ("/.", fun args -> match args with
        | [VFloat a; VFloat b] when b <> 0.0 -> VFloat (a /. b)
        | [VFloat _; VFloat 0.0]             -> eval_error "division by zero"
        | [VInt _; _] | [_; VInt _] ->
          eval_error "/.: arguments must be Float, not Int — use `/` for Int or `int_to_float` to convert"
        | _ -> eval_error "/.: expected two Floats, got %s"
            (String.concat " and " (List.map value_to_string args))))
    (* Comparisons — δ-Eq-* / δ-Neq-* / δ-Lt-* / δ-Le-* / δ-Gt-* / δ-Ge-* — §4.4 *)
  ; ("==", cmp_op ( = )  ( = )  ( = )  ( = )  "==")
  ; ("!=", cmp_op ( <> ) ( <> ) ( <> ) ( <> ) "!=")
  ; ("<",  cmp_op ( < )  ( < )  ( < )  ( < )  "<")
  ; ("<=", cmp_op ( <= ) ( <= ) ( <= ) ( <= ) "<=")
  ; (">",  cmp_op ( > )  ( > )  ( > )  ( > )  ">")
  ; (">=", cmp_op ( >= ) ( >= ) ( >= ) ( >= ) ">=")
    (* Boolean — δ-rules — §4.4 *)
  ; ("&&", VBuiltin ("&&", function
        | [VBool a; VBool b] -> VBool (a && b)
        | _ -> eval_error "builtin &&: expected two bools"))
  ; ("||", VBuiltin ("||", function
        | [VBool a; VBool b] -> VBool (a || b)
        | _ -> eval_error "builtin ||: expected two bools"))
  ; ("not", VBuiltin ("not", function
        | [VBool b] -> VBool (not b)
        | _ -> eval_error "builtin not: expected bool"))
    (* String concatenation *)
  ; ("++", VBuiltin ("++", function
        | [VString a; VString b] -> VString (a ^ b)
        | _ -> eval_error "builtin ++: expected two strings"))
    (* I/O *)
  ; ("print", VBuiltin ("print", function
        | [v] -> capture_write (value_display v); VUnit
        | vs  -> List.iter (fun v -> capture_write (value_display v)) vs; VUnit))
  ; ("println", VBuiltin ("println", function
        | [v] -> capture_writeln (show_dispatch v); VUnit
        | vs  -> List.iter (fun v -> capture_write (show_dispatch v)) vs;
                 capture_write "\n"; VUnit))
    (* print_line: see typecheck.ml.  Interpreted output is one OCaml channel
       with no vectored-write split, so this is just `print` plus a newline —
       what matters is that the NAME exists on both backends. *)
  ; ("print_line", VBuiltin ("print_line", function
        | [v] -> capture_writeln (value_display v); VUnit
        | _ -> eval_error "print_line: expected one string"))
  ; ("print_int", VBuiltin ("print_int", function
        | [VInt n] -> capture_write (string_of_int n); VUnit
        | _ -> eval_error "print_int: expected int"))
  ; ("print_float", VBuiltin ("print_float", function
        | [VFloat f] -> capture_write (string_of_float f); VUnit
        | _ -> eval_error "print_float: expected float"))
    (* Tap bus — Clojure tap> model for non-intrusive value inspection *)
  ; ("tap", VBuiltin ("tap", function
        | [v] -> tap_push v; v
        | _ -> eval_error "tap: expected exactly one argument"))
    (* Property-testing primitive: run a zero-arg thunk, catch any runtime
       failure (assert, panic, match failure, division by zero, out-of-bounds,
       etc.) and reflect it as Result(a, String).  Used by stdlib/check.march
       to drive property tests without needing user-level try/catch. *)
  ; ("__try_call", VBuiltin ("__try_call", function
        | [thunk] ->
          (* The thunk is a 1-arg lambda whose argument is ignored — this
             is a workaround for a typechecker issue with `() -> a` types
             in argument position. We pass VBool true, which the March-side
             lambda `fn _ -> body` discards. *)
          try_call_thunk thunk
        | _ -> eval_error "__try_call: expected one thunk argument"))
    (* Value-carrying try — same semantics as __try_call but the Ok payload is
       the thunk's actual (possibly heap) result rather than a Bool.  The
       interpreter already wraps an arbitrary value, so the body is identical;
       the two differ only in the native runtime + typechecker signature. *)
  ; ("__try_call_val", VBuiltin ("__try_call_val", function
        | [thunk] ->
          try_call_thunk thunk
        | _ -> eval_error "__try_call_val: expected one thunk argument"))
    (* Conversions *)
  ; ("bool_to_string", VBuiltin ("bool_to_string", function
        | [VBool b] -> VString (string_of_bool b)
        | _ -> eval_error "bool_to_string: expected bool"))
  ; ("int_to_string",  VBuiltin ("int_to_string", function
        | [VInt n] -> VString (string_of_int n)
        | _ -> eval_error "int_to_string: expected int"))
  ; ("float_to_string", VBuiltin ("float_to_string", function
        | [VFloat f] -> VString (string_of_float f)
        | _ -> eval_error "float_to_string: expected float"))
  ; ("string_to_int", VBuiltin ("string_to_int", function
        | [VString s] ->
          (* One grammar on every backend: the whole string is
             `[+-]?[0-9]+`.  Checked here because `int_of_string` also takes
             `0x`/`0o`/`0b`/`0u` prefixes and `_` separators; once the text is
             plain decimal it only adds the range check. *)
          let n = String.length s in
          let start = if n > 0 && (s.[0] = '+' || s.[0] = '-') then 1 else 0 in
          let rec digits i = i >= n || (s.[i] >= '0' && s.[i] <= '9' && digits (i + 1)) in
          if start >= n || not (digits start) then VCon ("None", [])
          else
          (try VCon ("Some", [VInt (int_of_string s)])
           with Failure _ ->
             (* A narrow host (the browser REPL) rejects a decimal native
                March would accept: report the width, not "not a number". *)
             if narrow_int && Int64.of_string_opt s <> None
             then int_overflow "string_to_int"
             else VCon ("None", []))
        | _ -> eval_error "string_to_int: expected string"))
  ; ("string_length", VBuiltin ("string_length", function
        | [VString s] -> VInt (String.length s)
        | _ -> eval_error "string_length: expected string"))
  ; ("string_concat", VBuiltin ("string_concat", function
        | [VString a; VString b] -> VString (a ^ b)
        | _ -> eval_error "string_concat: expected two strings"))
  ; ("read_line", VBuiltin ("read_line", function
        | [VUnit] | [] ->
          (try VString (strip_trailing_cr (input_line stdin))
           with End_of_file -> VString "")
        | _ -> eval_error "read_line: expected unit"))
    (* io_read_line: alias for read_line, avoids name conflict inside IO module *)
  ; ("io_read_line", VBuiltin ("io_read_line", function
        | [VUnit] | [] ->
          (try VString (strip_trailing_cr (input_line stdin))
           with End_of_file -> VString "")
        | _ -> eval_error "io_read_line: expected unit"))
    (* io_read_line_opt: None at end of input, Some("") for a blank line. *)
  ; ("io_read_line_opt", VBuiltin ("io_read_line_opt", function
        | [VUnit] | [] ->
          (try VCon ("Some", [VString (strip_trailing_cr (input_line stdin))])
           with End_of_file -> VCon ("None", []))
        | _ -> eval_error "io_read_line_opt: expected unit"))
  ; ("read_byte", VBuiltin ("read_byte", function
        | [VUnit] | [] ->
          (try VInt (Char.code (input_char stdin))
           with End_of_file -> VInt (-1))
        | _ -> eval_error "read_byte: expected unit"))
    (* io_read_byte: alias for read_byte, avoids name conflict inside IO module *)
  ; ("io_read_byte", VBuiltin ("io_read_byte", function
        | [VUnit] | [] ->
          (try VInt (Char.code (input_char stdin))
           with End_of_file -> VInt (-1))
        | _ -> eval_error "io_read_byte: expected unit"))
    (* print_stderr: write string to stderr without newline *)
  ; ("print_stderr", VBuiltin ("print_stderr", function
        | [VString s] -> Printf.eprintf "%s%!" s; VUnit
        | [v] -> Printf.eprintf "%s%!" (value_display v); VUnit
        | _ -> eval_error "print_stderr: expected String"))
    (* List helpers (using VCon "Cons"/"Nil") *)
  ; ("head", VBuiltin ("head", function
        | [VCon ("Cons", [h; _])] -> h
        | _ -> eval_error "head: expected non-empty list"))
  ; ("tail", VBuiltin ("tail", function
        | [VCon ("Cons", [_; t])] -> t
        | _ -> eval_error "tail: expected non-empty list"))
  ; ("is_nil", VBuiltin ("is_nil", function
        | [VCon ("Nil", [])] -> VBool true
        | [VCon ("Cons", _)] -> VBool false
        | _ -> eval_error "is_nil: expected list"))
    (* Negation *)
  ; ("negate", VBuiltin ("negate", function
        | [VInt n]   -> VInt (int_neg n)
        | [VFloat f] -> VFloat (~-. f)
        | _ -> eval_error "negate: expected number"))
    (* Actor builtins — operate on the global actor_registry *)
  ; ("kill", VBuiltin ("kill", function
        | [VPid pid] -> crash_actor_with_reason pid "killed" Killed; VUnit
        | _ -> eval_error "kill: expected Pid"))
  ; ("actor_stop", VBuiltin ("actor_stop", function
        | [VPid pid; VInt timeout_ms] -> VBool (stop_actor pid timeout_ms)
        | _ -> eval_error "actor_stop: expected (Pid, timeout_ms)"))
  ; ("actor_pid_indices", VBuiltin ("actor_pid_indices", function
        | [] | [VUnit] ->
          (* Every live actor's pid, ascending — the same order and the same
             shape the compiled runtime's march_actor_pid_indices returns, so
             a monitoring loop reads identically on both backends. *)
          let pids =
            Hashtbl.fold (fun pid inst acc ->
                if inst.ai_alive then pid :: acc else acc)
              actor_registry []
          in
          List.fold_left (fun acc p -> VCon ("Cons", [VInt p; acc]))
            (VCon ("Nil", []))
            (List.sort (fun a b -> compare b a) pids)
        | _ -> eval_error "actor_pid_indices: expected no arguments"))
  ; ("actor_is_draining", VBuiltin ("actor_is_draining", function
        | [VPid pid] ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst -> VBool inst.ai_draining
           | None      -> VBool false)
        | _ -> eval_error "actor_is_draining: expected Pid"))
  ; ("is_alive", VBuiltin ("is_alive", function
        | [VPid pid] ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst -> VBool inst.ai_alive
           | None      -> VBool false)
        | _ -> eval_error "is_alive: expected Pid"))
  ; ("monitor", VBuiltin ("monitor", function
        | [VPid watcher_pid; VPid target_pid] ->
          VInt (monitor_actor ~watcher_pid ~target_pid)
        | _ -> eval_error "monitor: expected (watcher_pid, target_pid)"))
  ; ("demonitor", VBuiltin ("demonitor", function
        | [VInt mon_ref] -> demonitor_actor mon_ref; VUnit
        | _ -> eval_error "demonitor: expected monitor ref"))
    (* Named registry (Task 4) — interpreter parity with
       march_actor_register/unregister/whereis/registered. [named_registry]
       maps name -> pid, mirroring the runtime's forward Vault table. *)
  ; ("actor_register", VBuiltin ("actor_register", function
        | [VPid pid; VString name] ->
          let live pid' = match Hashtbl.find_opt actor_registry pid' with
            | Some inst -> inst.ai_alive
            | None      -> false
          in
          if not (live pid) then VBool false
          else
            (match Hashtbl.find_opt named_registry name with
             | Some existing when live existing -> VBool false  (* held by a live actor *)
             | _ -> Hashtbl.replace named_registry name pid; VBool true)
        | _ -> eval_error "actor_register: expected (Pid, String)"))
  ; ("actor_unregister", VBuiltin ("actor_unregister", function
        | [VString name] ->
          if Hashtbl.mem named_registry name then begin
            Hashtbl.remove named_registry name; VBool true
          end else VBool false
        | _ -> eval_error "actor_unregister: expected String"))
  ; ("actor_whereis", VBuiltin ("actor_whereis", function
        | [VString name] ->
          (match Hashtbl.find_opt named_registry name with
           | Some pid ->
             (match Hashtbl.find_opt actor_registry pid with
              | Some inst when inst.ai_alive -> VCon ("Some", [VPid pid])
              | _ -> VCon ("None", []))
           | None -> VCon ("None", []))
        | _ -> eval_error "actor_whereis: expected String"))
  (* Epoch holds (DD step 6): the interpreter has no hot reload, so no
     epochs to hold. *)
  ; ("epoch_hold", VBuiltin ("epoch_hold", function
        | [] | [VUnit] -> VUnit
        | _ -> eval_error "epoch_hold: expected unit"))
  ; ("epoch_release", VBuiltin ("epoch_release", function
        | [] | [VUnit] -> VUnit
        | _ -> eval_error "epoch_release: expected unit"))
  (* D27: no epochs, so nothing is ever draining. *)
  ; ("epoch_draining", VBuiltin ("epoch_draining", function
        | [] | [VUnit] -> VBool false
        | _ -> eval_error "epoch_draining: expected unit"))
  (* DD step 12a: the interpreter has no reload server; a topology app run
     interpreted gets the same answer a compiled program without one does. *)
  ; ("reload_request", VBuiltin ("reload_request", function
        | [ VString _ ] -> VString "ERR no_reload_server\n"
        | _ -> eval_error "reload_request: expected a string"))
  ; ("epoch_holds", VBuiltin ("epoch_holds", function
        | [] | [VUnit] -> VInt 0
        | _ -> eval_error "epoch_holds: expected unit"))
  ; ("epoch_hold_next_spawn", VBuiltin ("epoch_hold_next_spawn", function
        | [] | [VUnit] -> VUnit
        | _ -> eval_error "epoch_hold_next_spawn: expected unit"))
  ; ("epoch_drain", VBuiltin ("epoch_drain", function
        | [ VInt _; VInt _ ] -> VUnit
        | _ -> eval_error "epoch_drain: expected (Int, Int)"))
  (* Follow-up 1: the interpreter's actor loop applies no epoch rules, so it
     never drops a delivery and the origin has no reader. *)
  ; ("delivery_origin_set", VBuiltin ("delivery_origin_set", function
        | [ VInt _; VInt _ ] -> VUnit
        | _ -> eval_error "delivery_origin_set: expected (Int, Int)"))
  ; ("delivery_origin_clear", VBuiltin ("delivery_origin_clear", function
        | [] | [VUnit] -> VUnit
        | _ -> eval_error "delivery_origin_clear: expected unit"))
  ; ("delivery_failed_watch", VBuiltin ("delivery_failed_watch", function
        | [ _ ] -> VUnit
        | _ -> eval_error "delivery_failed_watch: expected a function"))
  ; ("actor_registered", VBuiltin ("actor_registered", function
        | [] ->
          Hashtbl.fold (fun name _pid acc -> VString name :: acc) named_registry []
          |> List.fold_left (fun acc v -> VCon ("Cons", [v; acc])) (VCon ("Nil", []))
        | _ -> eval_error "actor_registered: expected unit"))
  ; ("mailbox_size", VBuiltin ("mailbox_size", function
        | [VPid pid] ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst -> VInt (Queue.length inst.ai_mailbox)
           | None      -> VInt 0)
        | _ -> eval_error "mailbox_size: expected pid"))
  (* The interpreter's Actor.call holds nothing off the mailbox, so the
     backlog is the queue length. *)
  ; ("mailbox_backlog", VBuiltin ("mailbox_backlog", function
        | [VPid pid] ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst -> VInt (Queue.length inst.ai_mailbox)
           | None      -> VInt 0)
        | _ -> eval_error "mailbox_backlog: expected pid"))
  (* The observe socket's reply to one request line, built from the
     interpreter's actor table (lib/eval/eval_observe.ml). Stdlib-only: Recon. *)
  ; ("observe_count_send", VBuiltin ("observe_count_send", function
        | [] | [VUnit] -> Eval_runtime.count_send (); VUnit
        | _ -> eval_error "observe_count_send: expected unit"))
  ; ("observe_query", VBuiltin ("observe_query", function
        | [VString line] -> VString (Eval_observe.query line)
        | _ -> eval_error "observe_query: expected String"))
  ; ("sched_stat", VBuiltin ("sched_stat", function
        (* No C scheduler in the interpreter; report what's meaningful:
           0 = live actors, 1 = total actors ever spawned, 4 = messages
           dropped by bounded-mailbox overflow policies (Task 9). Everything
           else (runq depth, recycled stacks, timer heap) has no interpreted
           analogue, so it reads 0 like an unknown index. *)
        | [VInt 0] -> VInt (Hashtbl.length actor_registry)
        | [VInt 1] -> VInt !next_pid
        | [VInt 4] -> VInt !dropped_messages_count
        | [VInt 12] -> VInt (Hashtbl.length open_calls)
        | [VInt _] -> VInt 0
        | _ -> eval_error "sched_stat: expected Int"))
  ; ("actor_set_mailbox_limit", VBuiltin ("actor_set_mailbox_limit", function
        (* Task 9: bind a mailbox capacity + overflow policy to an actor.
           policy: 0 unbounded, 1 drop_new, 2 drop_old, 3 block_sender.
           The interpreter's eager single-threaded scheduler cannot park a
           sender, and until 2026-09-14 it silently treated 3 as 0 -- a
           program relying on backpressure got none under `march run` and
           then behaved differently compiled, the worst kind of parity gap.
           It is refused here, at the call, so the difference is loud. *)
        | [VPid _; VInt _; VInt 3] ->
          eval_error
            "Actor.set_queue_limit: policy 3 (block_sender) needs the native \
             scheduler, which parks the sender; the interpreter cannot. Compile \
             this program, or use 1 (drop_new) / 2 (drop_old) under `march run`."
        | [VPid pid; VInt limit; VInt policy] ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst ->
             inst.ai_mbox_limit <- limit;
             inst.ai_mbox_policy <- policy
           | None -> ());
          VUnit
        | _ -> eval_error "actor_set_mailbox_limit: expected (Pid, Int, Int)"))
  ; ("actor_get_int", VBuiltin ("actor_get_int", function
        (* Access actor state by field index and return the Int value.
           Mirrors the compiled-mode march_actor_get_int(actor_ptr, index).
           In the compiled runtime, worker threads process messages concurrently,
           so actor_get_int sees the latest state after any recent send().
           In interpreter mode we drain the scheduler first to match that
           behaviour: pending messages are processed before the read. *)
        | [VPid pid; VInt index] ->
          !run_scheduler_hook ();
          (match Hashtbl.find_opt actor_registry pid with
           | None -> VInt 0
           | Some inst ->
             let nth_int_of_value v i =
               match v with
               | VRecord fields ->
                 (match List.nth_opt fields i with
                  | Some (_, VInt n) -> VInt n
                  | Some (_, VFloat f) -> VInt (int_of_float f)
                  | _ -> VInt 0)
               | VCon (_, args) ->
                 (match List.nth_opt args i with
                  | Some (VInt n) -> VInt n
                  | Some (VFloat f) -> VInt (int_of_float f)
                  | _ -> VInt 0)
               | VInt n when i = 0 -> VInt n
               | _ -> VInt 0
             in
             nth_int_of_value inst.ai_state index)
        | _ -> eval_error "actor_get_int: expected (Pid, Int)"))
  ; ("get_actor_field", VBuiltin ("get_actor_field", function
        (* Read a named field from an actor's current state record.
           Returns Some(value) if the actor exists and has the field,
           None otherwise. Useful for inspecting actor state from main(). *)
        | [VPid pid; VString field] ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst ->
             (match inst.ai_state with
              | VRecord fields ->
                (* Int-only, like march_get_actor_field: an immediate
                   field reads as its integer; any other field is None. *)
                (match List.assoc_opt field fields with
                 | Some (VInt _ as v) -> VCon ("Some", [v])
                 | Some (VBool b) -> VCon ("Some", [VInt (if b then 1 else 0)])
                 | Some VUnit -> VCon ("Some", [VInt 0])
                 | Some _ | None -> VCon ("None", []))
              | _ -> VCon ("None", []))
           | None -> VCon ("None", []))
        | _ -> eval_error "get_actor_field: expected (Pid, String)"))
  ; ("register_resource", VBuiltin ("register_resource", function
        (* Register a cleanup thunk with an actor.
           Calling convention: cleanup_thunk is (Unit -> Unit).
           In March: register_resource(pid, "name", fn _ -> cleanup_expr)
           The thunk is called at crash time in reverse acquisition order. *)
        | [VPid pid; VString name; cleanup_thunk] ->
          let cleanup () =
            let _ = !apply_hook cleanup_thunk [VUnit] in ()
          in
          register_resource_ocaml pid name cleanup;
          VUnit
        | _ -> eval_error "register_resource: expected (Pid, String, fn _ -> ...)"))
  ; ("own", VBuiltin ("own", function
        (* Register a linear value with an actor, associating its Drop impl.
           Calling convention: own(pid, value)
           Resolves Drop impl from impl_tbl using the value's type tag.
           In March: own(pid, my_handle)
           The drop fn is called at crash time in reverse acquisition order. *)
        | [VPid pid; v] ->
          (match type_tag_of v with
           | None ->
             eval_error "own: value has no Drop-resolvable type (got %s)" (value_display v)
           | Some tag ->
             (match Hashtbl.find_opt impl_tbl ("Drop", tag) with
              | None ->
                eval_error "own: no impl Drop for type '%s' — declare impl Drop(%s)" tag tag
              | Some drop_fn ->
                (match Hashtbl.find_opt actor_registry pid with
                 | None ->
                   eval_error "own: unknown actor pid %d" pid
                 | Some inst ->
                   inst.ai_linear_values <- inst.ai_linear_values @ [(v, drop_fn)];
                   VUnit)))
        | _ -> eval_error "own: expected (Pid, value)"))
  ; ("run_until_idle", VBuiltin ("run_until_idle", function
        | [] -> !run_scheduler_hook (); VUnit
        | _ -> eval_error "run_until_idle: expected 0 arguments"))
  ; ("self", VBuiltin ("self", function
        | [] ->
          (match !current_pid with
           | Some pid -> VPid pid
           | None -> eval_error "self: called outside an actor handler")
        | _ -> eval_error "self: expected 0 arguments"))
  ; ("receive", VBuiltin ("receive", function
        (* Cooperative blocking receive: pop the NEXT message from this actor's
           mailbox.  If the mailbox is empty, raise [BlockedOnReceive] so the
           scheduler can re-queue the triggering message and retry on the next
           pass once a sub-message has been delivered. *)
        | [] ->
          (match !current_pid with
           | Some pid ->
             (match Hashtbl.find_opt actor_registry pid with
              | Some inst when not (Queue.is_empty inst.ai_mailbox) ->
                (* An inspect request reaching a receive INSIDE a handler is
                   answered "busy" (the compiled march_actor_recv's rule): the
                   handler is mid-way, and user code never sees the request. *)
                let rec next () =
                  if Queue.is_empty inst.ai_mailbox then raise BlockedOnReceive
                  else match Queue.pop inst.ai_mailbox with
                    | VCon ("$sys_inspect", [VInt ref_id]) ->
                      Hashtbl.replace pending_replies ref_id (VCon ("Err", [VString "busy"]));
                      Hashtbl.replace pending_reply_times ref_id (Unix.gettimeofday () *. 1000.);
                      next ()
                    | m -> m
                in
                next ()
              | Some _ ->
                raise BlockedOnReceive
              | None -> eval_error "receive: actor %d not found" pid)
           | None -> eval_error "receive: called outside an actor handler")
        | _ -> eval_error "receive: expected 0 arguments"))
    (* Utility: convert Int to Pid (needed for supervisor state field access) *)
  ; ("pid_of_int", VBuiltin ("pid_of_int", function
        | [VInt n] -> VPid n
        | _ -> eval_error "pid_of_int: expected int"))
  ; ("dist_monitor_register", VBuiltin ("dist_monitor_register", function
        (* The cross-node monitor registry lives in the C runtime
           (march_monitor_registry.c) and fires from the compiled actor-death
           path; the interpreter has no equivalent. Refused loudly, like
           block_sender, rather than silently recording nothing. *)
        | [VInt _; VString _; VInt _; VInt _] ->
          eval_error "dist_monitor_register: cross-node monitors need the native runtime, which fires MONITOR_FIRE from the actor-death path; the interpreter cannot. Compile this program."
        | _ -> eval_error "dist_monitor_register: expected (target_pid, watcher_node, watcher_pid, fd)"))
  ; ("dist_monitor_pending", VBuiltin ("dist_monitor_pending", function
        | _ -> eval_error "dist_monitor_pending: cross-node monitors need the native runtime; the interpreter cannot. Compile this program."))
  ; ("dist_monitor_forget_node", VBuiltin ("dist_monitor_forget_node", function
        | _ -> eval_error "dist_monitor_forget_node: cross-node monitors need the native runtime; the interpreter cannot. Compile this program."))
  ; ("dist_monitor_ack", VBuiltin ("dist_monitor_ack", function
        | _ -> eval_error "dist_monitor_ack: cross-node monitors need the native runtime; the interpreter cannot. Compile this program."))
  ; ("actor_terminal_reason", VBuiltin ("actor_terminal_reason", function
        | [VInt pid] ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst when not inst.ai_alive ->
             let tag, msg = (match inst.ai_terminal_reason with
                 | Normal -> 0, "" | Killed -> 1, "" | Crash m -> 2, m) in
             VCon ("Some", [VTuple [VInt tag; VString msg]])
           | _ -> VCon ("None", []))
        | _ -> eval_error "actor_terminal_reason: expected Int (pid index)"))
  ; ("pid_to_int", VBuiltin ("pid_to_int", function
        | [VPid n] -> VInt n
        | _ -> eval_error "pid_to_int: expected Pid"))
    (* Supervision: restart a supervised child actor.
       Accepts a Pid pointing to the child actor. Finds the supervisor,
       kills the child (if still alive), spawns a fresh instance, and
       returns the new Pid. Must be called from within a supervisor context
       (i.e. the child must have a supervisor registered). *)
  ; ("restart", VBuiltin ("restart", function
        | [VPid child_pid] ->
          (match Hashtbl.find_opt actor_registry child_pid with
           | None -> eval_error "restart: actor %d not found" child_pid
           | Some child_inst ->
             (match child_inst.ai_supervisor with
              | None -> eval_error "restart: actor %d has no supervisor" child_pid
              | Some sup_pid ->
                let child_actor_name = child_inst.ai_name in
                (* Kill the old child if still alive *)
                if child_inst.ai_alive then begin
                  child_inst.ai_supervisor <- None;  (* detach to prevent re-entry *)
                  crash_actor child_pid "restart called"
                end;
                (* Spawn fresh child, inheriting epoch *)
                let new_pid = spawn_child_actor ~crashed_pid:(Some child_pid) child_actor_name sup_pid in
                (* Update the supervisor's state to point to new pid *)
                (match Hashtbl.find_opt actor_registry sup_pid with
                 | Some sup_inst ->
                   (match sup_inst.ai_state with
                    | VRecord fields ->
                      sup_inst.ai_state <- VRecord (List.map (fun (k, v) ->
                        if v = VInt child_pid then (k, VInt new_pid) else (k, v)) fields)
                    | _ -> ())
                 | None -> ());
                VPid new_pid))
        | _ -> eval_error "restart: expected Pid"))
    (* Phase 3: epoch-based capability builtins *)
  ; ("get_cap", VBuiltin ("get_cap", function
        | [VPid pid] ->
          (match Hashtbl.find_opt actor_registry pid with
           | Some inst when inst.ai_alive ->
             (* Wrap in Some so callers can pattern-match: Some(cap) / None *)
             VCon ("Some", [VCap (pid, inst.ai_epoch)])
           | _ -> VCon ("None", []))
        | _ -> eval_error "get_cap: expected Pid"))
  ; ("send_checked", VBuiltin ("send_checked", fun args ->
        (* Validate epoch, then enqueue (Phase 4: async dispatch).
           Returns :ok if the cap is valid, :error otherwise.
           The message is delivered asynchronously — call run_until_idle()
           to process it. *)
        match args with
        | [VCap (pid, cap_epoch); msg] ->
          (match Hashtbl.find_opt actor_registry pid with
           | None -> VAtom "error"                              (* unknown actor *)
           | Some inst when not inst.ai_alive -> VAtom "error" (* actor dead *)
           | Some inst when inst.ai_epoch <> cap_epoch ->
             VAtom "error"                                      (* stale epoch *)
           | _ when Hashtbl.mem revocation_table (pid, cap_epoch) ->
             VAtom "error"                                      (* explicitly revoked *)
           | Some inst ->
             (* Valid cap: enqueue and return :ok immediately *)
             (match msg with
              | VCon _ | VAtom _ ->
                mailbox_enqueue inst msg;
                VAtom "ok"
              | _ ->
                eval_error "send_checked: message must be a constructor value, got %s"
                  (value_to_string msg)))
        | [VPid _pid; _msg] ->
          (* Legacy: bare VPid without epoch — not supported in Phase 3+ *)
          VAtom "error"
        | _ -> eval_error "send_checked: expected (Cap, msg)"))
  ; ("revoke_cap", VBuiltin ("revoke_cap", function
        (* Explicitly revoke a capability so it can no longer be used to send
           messages, even if the actor is still alive at the same epoch.
           Returns :ok always (idempotent). *)
        | [VCap (pid, epoch)] ->
          Hashtbl.replace revocation_table (pid, epoch) ();
          VAtom "ok"
        | _ -> eval_error "revoke_cap: expected Cap"))
  ; ("is_cap_valid", VBuiltin ("is_cap_valid", function
        (* Check whether a capability is currently valid (not revoked, actor alive,
           epoch matches). Returns true/false. *)
        | [VCap (pid, cap_epoch)] ->
          (match Hashtbl.find_opt actor_registry pid with
           | None -> VBool false
           | Some inst when not inst.ai_alive -> VBool false
           | Some inst when inst.ai_epoch <> cap_epoch -> VBool false
           | _ when Hashtbl.mem revocation_table (pid, cap_epoch) -> VBool false
           | _ -> VBool true)
        | _ -> eval_error "is_cap_valid: expected Cap"))
  ; ("to_string", VBuiltin ("to_string", function
        | [v] -> VString (show_dispatch v)
        | _ -> eval_error "to_string: expected one argument"))
    (* A container element's printed form: a String is quoted and escaped
       (the repr form records and constructors already use), every other
       value keeps its own `show`.  See typecheck_builtins.ml. *)
  ; ("__show_elem", VBuiltin ("__show_elem", function
        | [VString _; (VString _ as shown)] -> VString (value_to_string shown)
        | [_; (VString _ as shown)] -> shown
        | _ -> eval_error "__show_elem: expected a value and its shown String"))

    (* ---- Record introspection builtins ---- *)

    (* record_keys: returns a list of field name strings from a record value.
       %{a: 1, b: 2} => ["a", "b"]  (sorted by field name — matches the
       native record layout, which stores fields sorted by name) *)
  ; ("record_keys", VBuiltin ("record_keys", function
        | [VRecord fields] ->
          let sorted = List.sort (fun (a, _) (b, _) -> compare a b) fields in
          List.fold_right (fun (k, _) acc ->
            VCon ("Cons", [VString k; acc])
          ) sorted (VCon ("Nil", []))
        | [_] -> eval_error "record_keys: expected a record"
        | _ -> eval_error "record_keys: expected one argument"))

    (* record_values: returns a list of values from a record.
       %{a: 1, b: 2} => [1, 2]  (sorted by field name — see record_keys) *)
  ; ("record_values", VBuiltin ("record_values", function
        | [VRecord fields] ->
          let sorted = List.sort (fun (a, _) (b, _) -> compare a b) fields in
          List.fold_right (fun (_, v) acc ->
            VCon ("Cons", [v; acc])
          ) sorted (VCon ("Nil", []))
        | [_] -> eval_error "record_values: expected a record"
        | _ -> eval_error "record_values: expected one argument"))

    (* record_entries: returns a list of (key, value) pairs from a record.
       %{a: 1, b: 2} => [("a", 1), ("b", 2)]  (sorted by field name — see
       record_keys) *)
  ; ("record_entries", VBuiltin ("record_entries", function
        | [VRecord fields] ->
          let sorted = List.sort (fun (a, _) (b, _) -> compare a b) fields in
          List.fold_right (fun (k, v) acc ->
            VCon ("Cons", [VTuple [VString k; v]; acc])
          ) sorted (VCon ("Nil", []))
        | [_] -> eval_error "record_entries: expected a record"
        | _ -> eval_error "record_entries: expected one argument"))

    (* record_get: returns Some(value) if field exists, None otherwise.
       record_get(%{a: 1, b: 2}, "a") => Some(1)
       record_get(%{a: 1}, "z") => None *)
  ; ("record_get", VBuiltin ("record_get", function
        | [VRecord fields; VString key] ->
          (match List.assoc_opt key fields with
           | Some v -> VCon ("Some", [v])
           | None   -> VCon ("None", []))
        | [_; _] -> eval_error "record_get: expected (record, string)"
        | _ -> eval_error "record_get: expected two arguments"))

    (* record_put: returns a new record with the field set (or added).
       record_put(%{a: 1}, "b", 2) => %{a: 1, b: 2}
       record_put(%{a: 1}, "a", 9) => %{a: 9} *)
  ; ("record_put", VBuiltin ("record_put", function
        | [VRecord fields; VString key; value] ->
          let rec update = function
            | [] -> [(key, value)]
            | (k, _) :: rest when k = key -> (key, value) :: rest
            | pair :: rest -> pair :: update rest
          in
          VRecord (update fields)
        | [_; _; _] -> eval_error "record_put: expected (record, string, value)"
        | _ -> eval_error "record_put: expected three arguments"))

    (* record_has_key: returns true if the record has the given field.
       record_has_key(%{a: 1}, "a") => true
       record_has_key(%{a: 1}, "z") => false *)
  ; ("record_has_key", VBuiltin ("record_has_key", function
        | [VRecord fields; VString key] ->
          VBool (List.exists (fun (k, _) -> k = key) fields)
        | [_; _] -> eval_error "record_has_key: expected (record, string)"
        | _ -> eval_error "record_has_key: expected two arguments"))

    (* record_from_list: builds a record from a list of (string, value) pairs.
       record_from_list([("a", 1), ("b", 2)]) => %{a: 1, b: 2} *)
  ; ("record_from_list", VBuiltin ("record_from_list", function
        | [lst] ->
          let rec to_pairs = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VTuple [VString k; v]; rest]) ->
              (k, v) :: to_pairs rest
            | _ -> eval_error "record_from_list: expected list of (string, value) pairs"
          in
          VRecord (to_pairs lst)
        | _ -> eval_error "record_from_list: expected one argument"))

    (* ---- HTML template builtins ---- *)

    (* html_escape_str: OCaml-level HTML entity escaping for the auto-escape builtin. *)
  (* Contextual escaper: see html_escape_ctx_impl above. *)
  ; ("html_escape_ctx", VBuiltin ("html_escape_ctx", html_escape_ctx_impl))
  (* The IOList form of a `~H` hole, which the desugar emits.  A nested
     IOList partial in HTML context IS the hole's output, so it is linked
     into the template as is rather than flattened (the compiled backend
     shares the cell: Llvm_emit_html.emit_html_hole_static).  Every other
     value is escaped exactly as html_escape_ctx escapes it, then wrapped as
     one IOList leaf. *)
  ; ("html_hole", VBuiltin ("html_hole", function
      | [VInt 0; (VCon (("Empty" | "Str" | "Segments"), _) as v)] -> v
      | [VInt _; _] as args ->
        (match html_escape_ctx_impl args with
         | VString _ as s -> VCon ("Str", [s])
         | r -> r)
      | _ -> eval_error "html_hole: expected (Int, value)"))
  ; ("html_auto_escape", VBuiltin ("html_auto_escape",
      let html_escape_str s =
        (* Replace & first to avoid double-escaping *)
        let replace_all ~sub ~by s =
          let buf = Buffer.create (String.length s) in
          let lsub = String.length sub in
          let ls = String.length s in
          let i = ref 0 in
          while !i <= ls - lsub do
            if String.sub s !i lsub = sub then begin
              Buffer.add_string buf by;
              i := !i + lsub
            end else begin
              Buffer.add_char buf s.[!i];
              i := !i + 1
            end
          done;
          while !i < ls do
            Buffer.add_char buf s.[!i];
            i := !i + 1
          done;
          Buffer.contents buf
        in
        let s = replace_all ~sub:"&" ~by:"&amp;" s in
        let s = replace_all ~sub:"<" ~by:"&lt;" s in
        let s = replace_all ~sub:">" ~by:"&gt;" s in
        let s = replace_all ~sub:"\"" ~by:"&quot;" s in
        let s = replace_all ~sub:"'" ~by:"&#39;" s in
        s
      in
      (* Flatten an IOList value to a string without HTML escaping.
         Used for IOList fragments that are already safe HTML. *)
      let rec iolist_flatten v =
        match v with
        | VCon ("Empty", []) -> ""
        | VCon ("Str", [VString s]) -> s
        | VCon ("Segments", [lst]) ->
          let rec concat_list l =
            match l with
            | VCon ("Nil", []) -> ""
            | VCon ("Cons", [h; t]) -> iolist_flatten h ^ concat_list t
            | _ -> ""
          in
          concat_list lst
        | _ -> ""
      in
      function
      (* Html.Safe(s) — already safe, return as-is *)
      | [VCon ("Safe", [VString s])] -> VString s
      (* IOList variants — already rendered HTML, flatten without escaping *)
      | [VCon ("Empty", []) as v] -> VString (iolist_flatten v)
      | [VCon ("Str", _) as v]    -> VString (iolist_flatten v)
      | [VCon ("Segments", _) as v] -> VString (iolist_flatten v)
      (* Plain string — escape HTML entities *)
      | [VString s] -> VString (html_escape_str s)
      (* Anything else — convert to string and escape *)
      | [v] -> VString (html_escape_str (value_display v))
      | _ -> eval_error "html_auto_escape: expected one argument"))

    (* ---- Standard interface builtins: Eq, Ord, Show, Hash ---- *)
    (* These dispatch through impl_tbl for user-defined types; fall back
       to structural/primitive operations for built-in types. *)
  ; ("eq", VBuiltin ("eq", function
        | [VInt a;    VInt b]    -> VBool (a = b)
        | [VFloat a;  VFloat b]  -> VBool (a = b)
        | [VString a; VString b] -> VBool (a = b)
        | [VBool a;   VBool b]   -> VBool (a = b)
        (* Componentwise, each by its own Eq impl, as `==` does. *)
        | [(VTuple _ as a); (VTuple _ as b)] -> VBool (eq_value a b)
        | [a; b] ->
          (match type_name_of_value a with
           | Some tname ->
             (match find_impl_for "Eq" a tname with
              | Some eq_fn -> !apply_hook eq_fn [a; b]
              | None       -> VBool (a = b))
           | None -> VBool (a = b))
        | _ -> eval_error "eq: expected two arguments"))
  ; ("compare", VBuiltin ("compare", function
        | [VInt a;    VInt b]    -> VInt (Int.compare a b)
        | [VFloat a;  VFloat b]  -> VInt (Float.compare a b)
        | [VString a; VString b] -> VInt (String.compare a b)
        | [VBool a;   VBool b]   -> VInt (Bool.compare a b)
        | [VTuple xs; VTuple ys] as args ->
          (* Lexicographic, each component by its own order; OCaml's
             structural [compare] ordered an ADT component by constructor
             NAME and never consulted its Ord impl. *)
          (match tuple_compare xs ys with
           | Some n -> VInt n
           | None -> (match args with [a; b] -> VInt (compare a b) | _ -> VInt 0))
        | [a; b] ->
          (match type_name_of_value a with
           | Some tname ->
             (match find_impl_for "Ord" a tname with
              | Some cmp_fn -> !apply_hook cmp_fn [a; b]
              | None        -> VInt (compare a b))
           | None -> VInt (compare a b))
        | _ -> eval_error "compare: expected two arguments"))
  ; ("show", VBuiltin ("show", function
        | [v] -> VString (show_dispatch v)
        | _ -> eval_error "show: expected one argument"))
  ; ("hash", VBuiltin ("hash", function
        (* Cross-backend hash() equality: reimplement the compiled runtime's
           algorithms (march_hash_int/float/string, runtime/march_runtime.c)
           bit-for-bit in Int64, with the same 62-bit mask so the result is
           representable in the interpreter's 63-bit native-int Value. Was
           OCaml's Hashtbl.hash, which shared zero bits with the compiled
           hash by design.  Containers, Unit and Atom: [hash_value]. *)
        | [v] -> VInt (Int64.to_int (hash_value v))
        | _ -> eval_error "hash: expected one argument"))

    (* ---- Json derive dispatch builtins ---- *)
    (* These dispatch to_json/from_json through impl_tbl for user-defined
       variant types.  For record types, the DImpl eval binds to_json/from_json
       directly in the env, so the env-bound version is used as fallback. *)
  ; ("to_json", VBuiltin ("to_json", function
        | [v] ->
          (* A value whose type's short name collides (two modules each
             declare and derive Json for a `Note`) resolves to its declaring
             module's qualified name first, which the DImpl registered beside
             the bare key; the bare key alone belongs to whichever of them was
             evaluated last. *)
          let qualified =
            match dispatch_type_name_of_value v with
            | Some q when q <> "" -> Hashtbl.find_opt impl_tbl ("JsonTo", q)
            | _ -> None
          in
          (match qualified with
           | Some to_fn -> !apply_hook to_fn [v]
           | None ->
          (match type_name_of_value v with
           | Some tname ->
             (match Hashtbl.find_opt impl_tbl ("JsonTo", tname) with
              | Some to_fn -> !apply_hook to_fn [v]
              | None       -> eval_error "to_json: no Json derive for type %s" tname)
           | None -> eval_error "to_json: cannot determine type of value"))
        | _ -> eval_error "to_json: expected one argument"))
  ; ("from_json", VBuiltin ("from_json", function
        | [v] ->
          (* Dispatch from_json by inspecting the JsonValue structure.
             For variant-encoded JSON: look at the "tag" field to find the
             constructor, then look up the type via ctor_type_tbl.
             For record-encoded JSON: look at the field names and match
             via record_type_tbl. *)
          let try_variant_dispatch () =
            (* JSON objects with a "tag" field: look up the tag string
               in ctor_type_tbl to find the type, then dispatch *)
            match v with
            | VCon ("Object", [pairs_list]) ->
              (* Walk the association list to find ("tag", Str(ctor_name)) *)
              let rec find_tag = function
                | VCon ("Nil", []) -> None
                | VCon ("Cons", [VTuple [VString "tag"; VCon ("Str", [VString tag])]; _rest]) ->
                  Some tag
                | VCon ("Cons", [_; rest_list]) -> find_tag rest_list
                | _ -> None
              in
              (match find_tag pairs_list with
               | Some tag ->
                 (match Hashtbl.find_opt ctor_type_tbl tag with
                  | Some tname ->
                    (match Hashtbl.find_opt impl_tbl ("JsonFrom", tname) with
                     | Some from_fn -> Some (!apply_hook from_fn [v])
                     | None -> None)
                  | None -> None)
               | None -> None)
            | _ -> None
          in
          let try_record_dispatch () =
            (* JSON objects without a "tag" but with known field set *)
            match v with
            | VCon ("Object", [pairs_list]) ->
              let rec collect_keys acc = function
                | VCon ("Nil", []) -> Some acc
                | VCon ("Cons", [VTuple [VString k; _]; rest]) ->
                  collect_keys (k :: acc) rest
                | _ -> None
              in
              (match collect_keys [] pairs_list with
               | Some keys ->
                 let sorted = List.sort String.compare keys in
                 let key = String.concat "," sorted in
                 (match Hashtbl.find_opt record_type_tbl key with
                  | Some tname ->
                    (match Hashtbl.find_opt impl_tbl ("JsonFrom", tname) with
                     | Some from_fn -> Some (!apply_hook from_fn [v])
                     | None -> None)
                  | None -> None)
               | None -> None)
            | _ -> None
          in
          (match try_variant_dispatch () with
           | Some result -> result
           | None ->
             (match try_record_dispatch () with
              | Some result -> result
              | None ->
                eval_error "from_json: cannot determine target type from JSON value"))
        | _ -> eval_error "from_json: expected one argument"))

    (* ---- Int primitives ---- *)
  ; ("int_abs", VBuiltin ("int_abs", function
        (* abs(-2^62) is -2^62, as compiled: int_abs wraps, `-` does not. *)
        | [VInt n] -> VInt (if n < 0 then int_wrapping_sub 0 n else n)
        | _ -> eval_error "int_abs: expected int"))
  ; ("int_wrapping_add", VBuiltin ("int_wrapping_add", function
        | [VInt a; VInt b] -> VInt (int_wrapping_add a b)
        | _ -> eval_error "int_wrapping_add: expected two ints"))
  ; ("int_wrapping_sub", VBuiltin ("int_wrapping_sub", function
        | [VInt a; VInt b] -> VInt (int_wrapping_sub a b)
        | _ -> eval_error "int_wrapping_sub: expected two ints"))
  ; ("int_wrapping_mul", VBuiltin ("int_wrapping_mul", function
        | [VInt a; VInt b] -> VInt (int_wrapping_mul a b)
        | _ -> eval_error "int_wrapping_mul: expected two ints"))
  ; ("int_pow", VBuiltin ("int_pow", function
        | [VInt base; VInt exp] ->
          if exp < 0 then eval_error "int_pow: negative exponent"
          else
            (* Square and multiply, wrapping like the native march_int_pow:
               logarithmic in [exp], and the same results as multiplying
               [exp] times. *)
            let rec go acc b e =
              if e = 0 then acc
              else
                let acc = if e land 1 = 1 then int_wrapping_mul acc b else acc in
                go acc (int_wrapping_mul b b) (e lsr 1)
            in VInt (go 1 base exp)
        | _ -> eval_error "int_pow: expected two ints"))
  ; ("int_div", VBuiltin ("int_div", function
        | [VInt a; VInt b] ->
          if b = 0 then eval_error "int_div: division by zero"
          else VInt (a / b)
        | _ -> eval_error "int_div: expected two ints"))
  ; ("int_mod", VBuiltin ("int_mod", function
        | [VInt a; VInt b] ->
          if b = 0 then eval_error "int_mod: division by zero"
          else VInt (a mod b)
        | _ -> eval_error "int_mod: expected two ints"))
  ; ("int_div_euclid", VBuiltin ("int_div_euclid", function
        | [VInt a; VInt b] ->
          if b = 0 then eval_error "int_div_euclid: division by zero"
          else
            let q = a / b in
            let r = a - q * b in
            VInt (if r < 0 then (if b > 0 then q - 1 else q + 1) else q)
        | _ -> eval_error "int_div_euclid: expected two ints"))
  ; ("int_mod_euclid", VBuiltin ("int_mod_euclid", function
        | [VInt a; VInt b] ->
          if b = 0 then eval_error "int_mod_euclid: division by zero"
          else
            let r = a mod b in
            VInt (if r < 0 then r + abs b else r)
        | _ -> eval_error "int_mod_euclid: expected two ints"))
  ; ("int_div_floor", VBuiltin ("int_div_floor", function
        | [VInt a; VInt b] ->
          if b = 0 then eval_error "int_div_floor: division by zero"
          else
            let q = a / b in
            let r = a - q * b in
            VInt (if r <> 0 && ((r < 0) <> (b < 0)) then q - 1 else q)
        | _ -> eval_error "int_div_floor: expected two ints"))
  ; ("int_mod_floor", VBuiltin ("int_mod_floor", function
        | [VInt a; VInt b] ->
          if b = 0 then eval_error "int_mod_floor: division by zero"
          else
            let r = a mod b in
            VInt (if r <> 0 && ((r < 0) <> (b < 0)) then r + b else r)
        | _ -> eval_error "int_mod_floor: expected two ints"))
  ; ("int_to_float", VBuiltin ("int_to_float", function
        | [VInt n] -> VFloat (float_of_int n)
        | _ -> eval_error "int_to_float: expected int"))
  ; ("int_max_value", VBuiltin ("int_max_value", function
        | [] | [VUnit] -> VInt max_int
        | _ -> eval_error "int_max_value: no arguments"))
  ; ("int_min_value", VBuiltin ("int_min_value", function
        | [] | [VUnit] -> VInt min_int
        | _ -> eval_error "int_min_value: no arguments"))
    (* ---- Int bitwise primitives ---- *)
  ; ("int_and", VBuiltin ("int_and", function
        | [VInt a; VInt b] -> VInt (a land b)
        | _ -> eval_error "int_and: expected two ints"))
  ; ("int_or", VBuiltin ("int_or", function
        | [VInt a; VInt b] -> VInt (a lor b)
        | _ -> eval_error "int_or: expected two ints"))
  ; ("int_xor", VBuiltin ("int_xor", function
        | [VInt a; VInt b] -> VInt (a lxor b)
        | _ -> eval_error "int_xor: expected two ints"))
  ; ("int_not", VBuiltin ("int_not", function
        | [VInt a] -> VInt (lnot a)
        | _ -> eval_error "int_not: expected int"))
  ; ("int_shl", VBuiltin ("int_shl", function
        | [VInt a; VInt n] ->
          if n < 0 || n >= 63 then eval_error "int_shl: shift out of range"
          else if narrow_int && (n >= Sys.int_size - 1 || (a asr (Sys.int_size - 1 - n)) <> (if a < 0 then -1 else 0))
          then (if a = 0 then VInt 0 else int_overflow "int_shl")
          else VInt (a lsl n)
        | _ -> eval_error "int_shl: expected two ints"))
  ; ("int_shr", VBuiltin ("int_shr", function
        | [VInt a; VInt n] ->
          (* Arithmetic (sign-propagating) shift, matching compiled ashr; a
             logical shift's answer for a negative Int depends on the
             63-bit word width, so it would never agree across backends. *)
          if n < 0 || n >= 63 then eval_error "int_shr: shift out of range"
          else VInt (a asr n)
        | _ -> eval_error "int_shr: expected two ints"))
  ; ("int_popcount", VBuiltin ("int_popcount", function
        | [VInt n] ->
          (* Count set bits in 63-bit OCaml int *)
          let x = ref (if n < 0 then n lxor min_int else n) in
          let c = ref 0 in
          while !x <> 0 do
            x := !x land (!x - 1);
            incr c
          done;
          if n < 0 then VInt (!c + 1)
          else VInt !c
        | _ -> eval_error "int_popcount: expected int"))

    (* ---- Float primitives ---- *)
  ; ("float_abs", VBuiltin ("float_abs", function
        | [VFloat f] -> VFloat (abs_float f)
        | _ -> eval_error "float_abs: expected float"))
  ; ("float_floor", VBuiltin ("float_floor", function
        | [VFloat f] -> VInt (int_of_float_checked "float_floor" (floor f))
        | _ -> eval_error "float_floor: expected float"))
  ; ("float_ceil", VBuiltin ("float_ceil", function
        | [VFloat f] -> VInt (int_of_float_checked "float_ceil" (ceil f))
        | _ -> eval_error "float_ceil: expected float"))
  ; ("float_round", VBuiltin ("float_round", function
        | [VFloat f] -> VInt (int_of_float_checked "float_round" (Float.round f))
        | _ -> eval_error "float_round: expected float"))
  ; ("float_truncate", VBuiltin ("float_truncate", function
        | [VFloat f] -> VInt (int_of_float_checked "float_truncate" f)
        | _ -> eval_error "float_truncate: expected float"))
  ; ("float_to_int", VBuiltin ("float_to_int", function
        | [VFloat f] -> VInt (int_of_float_checked "float_to_int" f)
        | _ -> eval_error "float_to_int: expected float"))
  ; ("float_is_nan", VBuiltin ("float_is_nan", function
        | [VFloat f] -> VBool (Float.is_nan f)
        | _ -> eval_error "float_is_nan: expected float"))
  ; ("float_is_infinite", VBuiltin ("float_is_infinite", function
        | [VFloat f] -> VBool (Float.is_infinite f)
        | _ -> eval_error "float_is_infinite: expected float"))
  ; ("float_infinity",     VBuiltin ("float_infinity", function
        | [] | [VUnit] -> VFloat Float.infinity
        | _ -> eval_error "float_infinity: no arguments"))
  ; ("float_neg_infinity", VBuiltin ("float_neg_infinity", function
        | [] | [VUnit] -> VFloat Float.neg_infinity
        | _ -> eval_error "float_neg_infinity: no arguments"))
  ; ("float_nan", VBuiltin ("float_nan", function
        | [] | [VUnit] -> VFloat Float.nan
        | _ -> eval_error "float_nan: no arguments"))
  ; ("float_epsilon", VBuiltin ("float_epsilon", function
        | [] | [VUnit] -> VFloat epsilon_float
        | _ -> eval_error "float_epsilon: no arguments"))
  ; ("float_from_string", VBuiltin ("float_from_string", function
        | [VString s] ->
          (match march_float_of_string s with
           | Some f -> VCon ("Some", [VFloat f])
           | None -> VCon ("None", []))
        | _ -> eval_error "float_from_string: expected string"))
  ; ("string_to_float", VBuiltin ("string_to_float", function
        | [VString s] ->
          (match march_float_of_string s with
           | Some f -> VCon ("Some", [VFloat f])
           | None -> VCon ("None", []))
        | _ -> eval_error "string_to_float: expected string"))
  ; ("float_to_string", VBuiltin ("float_to_string", function
        | [VFloat f] -> VString (string_of_float f)
        | _ -> eval_error "float_to_string: expected float"))

    (* ---- Math / transcendentals ---- *)
  ; ("math_sqrt",  VBuiltin ("math_sqrt",  function
        | [VFloat f] -> VFloat (sqrt f) | _ -> eval_error "math_sqrt: expected float"))
  ; ("math_cbrt",  VBuiltin ("math_cbrt",  function
        | [VFloat f] -> VFloat (Float.cbrt f) | _ -> eval_error "math_cbrt: expected float"))
  ; ("math_pow",   VBuiltin ("math_pow",   function
        | [VFloat b; VFloat e] -> VFloat (b ** e) | _ -> eval_error "math_pow: expected two floats"))
  ; ("math_exp",   VBuiltin ("math_exp",   function
        | [VFloat f] -> VFloat (exp f) | _ -> eval_error "math_exp: expected float"))
  ; ("math_exp2",  VBuiltin ("math_exp2",  function
        | [VFloat f] -> VFloat (2.0 ** f) | _ -> eval_error "math_exp2: expected float"))
  ; ("math_log",   VBuiltin ("math_log",   function
        | [VFloat f] -> VFloat (log f) | _ -> eval_error "math_log: expected float"))
  ; ("math_log2",  VBuiltin ("math_log2",  function
        | [VFloat f] -> VFloat (log f /. log 2.0) | _ -> eval_error "math_log2: expected float"))
  ; ("math_log10", VBuiltin ("math_log10", function
        | [VFloat f] -> VFloat (log10 f) | _ -> eval_error "math_log10: expected float"))
  ; ("math_sin",   VBuiltin ("math_sin",   function
        | [VFloat f] -> VFloat (sin f) | _ -> eval_error "math_sin: expected float"))
  ; ("math_cos",   VBuiltin ("math_cos",   function
        | [VFloat f] -> VFloat (cos f) | _ -> eval_error "math_cos: expected float"))
  ; ("math_tan",   VBuiltin ("math_tan",   function
        | [VFloat f] -> VFloat (tan f) | _ -> eval_error "math_tan: expected float"))
  ; ("math_asin",  VBuiltin ("math_asin",  function
        | [VFloat f] -> VFloat (asin f) | _ -> eval_error "math_asin: expected float"))
  ; ("math_acos",  VBuiltin ("math_acos",  function
        | [VFloat f] -> VFloat (acos f) | _ -> eval_error "math_acos: expected float"))
  ; ("math_atan",  VBuiltin ("math_atan",  function
        | [VFloat f] -> VFloat (atan f) | _ -> eval_error "math_atan: expected float"))
  ; ("math_atan2", VBuiltin ("math_atan2", function
        | [VFloat y; VFloat x] -> VFloat (atan2 y x)
        | _ -> eval_error "math_atan2: expected two floats"))
  ; ("math_sinh",  VBuiltin ("math_sinh",  function
        | [VFloat f] -> VFloat (sinh f) | _ -> eval_error "math_sinh: expected float"))
  ; ("math_cosh",  VBuiltin ("math_cosh",  function
        | [VFloat f] -> VFloat (cosh f) | _ -> eval_error "math_cosh: expected float"))
  ; ("math_tanh",  VBuiltin ("math_tanh",  function
        | [VFloat f] -> VFloat (tanh f) | _ -> eval_error "math_tanh: expected float"))

    (* ---- String primitives ---- *)
  ; ("string_is_empty", VBuiltin ("string_is_empty", function
        | [VString s] -> VBool (s = "")
        | _ -> eval_error "string_is_empty: expected string"))
  ; ("string_slice", VBuiltin ("string_slice", function
        | [VString s; VInt start; VInt len] ->
          let slen = String.length s in
          let start' = max 0 (min start slen) in
          let len' = max 0 (min len (slen - start')) in
          VString (String.sub s start' len')
        | _ -> eval_error "string_slice: expected string, int, int"))
  ; ("string_contains", VBuiltin ("string_contains", function
        | [VString s; VString sub] ->
          let ls = String.length s and lsub = String.length sub in
          if lsub = 0 then VBool true
          else if ls < lsub then VBool false
          else
            let found = ref false in
            for i = 0 to ls - lsub do
              if String.sub s i lsub = sub then found := true
            done;
            VBool !found
        | _ -> eval_error "string_contains: expected two strings"))
  ; ("string_starts_with", VBuiltin ("string_starts_with", function
        | [VString s; VString prefix] ->
          let lp = String.length prefix in
          VBool (String.length s >= lp && String.sub s 0 lp = prefix)
        | _ -> eval_error "string_starts_with: expected two strings"))
  ; ("string_ends_with", VBuiltin ("string_ends_with", function
        | [VString s; VString suffix] ->
          let ls = String.length s and lsuf = String.length suffix in
          VBool (ls >= lsuf && String.sub s (ls - lsuf) lsuf = suffix)
        | _ -> eval_error "string_ends_with: expected two strings"))
  ; ("string_index_of", VBuiltin ("string_index_of", function
        | [VString s; VString sub] ->
          let ls = String.length s and lsub = String.length sub in
          if lsub = 0 then VCon ("Some", [VInt 0])
          else begin
            let result = ref None in
            (try
               for i = 0 to ls - lsub do
                 if String.sub s i lsub = sub then
                   (result := Some i; raise Exit)
               done
             with Exit -> ());
            match !result with
            | Some i -> VCon ("Some", [VInt i])
            | None   -> VCon ("None", [])
          end
        | _ -> eval_error "string_index_of: expected two strings"))
  (* Offset-aware search.  Clamping must mirror march_string_index_of_from in
     runtime/march_runtime.c exactly — negative start to 0, start past the end
     to None, empty needle matching AT the clamped start — or interpreted and
     compiled runs disagree and the divergence surfaces far from here. *)
  ; ("string_index_of_from", VBuiltin ("string_index_of_from", function
        | [VString s; VString sub; VInt start] ->
          let ls = String.length s and lsub = String.length sub in
          let start = if start < 0 then 0 else start in
          if start > ls then VCon ("None", [])
          else if lsub = 0 then VCon ("Some", [VInt start])
          else if lsub > ls - start then VCon ("None", [])
          else begin
            let result = ref None in
            (try
               for i = start to ls - lsub do
                 if String.sub s i lsub = sub then
                   (result := Some i; raise Exit)
               done
             with Exit -> ());
            match !result with
            | Some i -> VCon ("Some", [VInt i])
            | None   -> VCon ("None", [])
          end
        | _ -> eval_error "string_index_of_from: expected (String, String, Int)"))
  ; ("string_replace", VBuiltin ("string_replace", function
        | [VString s; VString old_; VString new_] ->
          let lold = String.length old_ in
          if lold = 0 then VString s
          else begin
            let ls = String.length s in
            let idx = ref (-1) in
            (try
               for i = 0 to ls - lold do
                 if String.sub s i lold = old_ then
                   (idx := i; raise Exit)
               done
             with Exit -> ());
            if !idx = -1 then VString s
            else VString (String.sub s 0 !idx ^ new_ ^
                          String.sub s (!idx + lold) (ls - !idx - lold))
          end
        | _ -> eval_error "string_replace: expected three strings"))
  ; ("string_replace_all", VBuiltin ("string_replace_all", function
        | [VString s; VString old_; VString new_] ->
          if old_ = "" then VString s
          else begin
            let buf = Buffer.create (String.length s) in
            let lold = String.length old_ in
            let ls = String.length s in
            let i = ref 0 in
            while !i <= ls - lold do
              if String.sub s !i lold = old_ then begin
                Buffer.add_string buf new_;
                i := !i + lold
              end else begin
                Buffer.add_char buf s.[!i];
                incr i
              end
            done;
            while !i < ls do
              Buffer.add_char buf s.[!i];
              incr i
            done;
            VString (Buffer.contents buf)
          end
        | _ -> eval_error "string_replace_all: expected three strings"))
  ; ("string_split", VBuiltin ("string_split", function
        | [VString s; VString sep] ->
          let parts =
            if sep = "" then begin
              (* One string per UTF-8 code point; an invalid byte is its own
                 piece.  The same rule as march_utf8_piece_len
                 (runtime/march_runtime.c). *)
              let n = String.length s in
              let piece_len i =
                let b = Char.code s.[i] in
                let want =
                  if b < 0x80 then 1
                  else if b >= 0xC2 && b <= 0xDF then 2
                  else if b >= 0xE0 && b <= 0xEF then 3
                  else if b >= 0xF0 && b <= 0xF4 then 4 else 1 in
                if i + want > n then 1
                else
                  let rec cont k =
                    k >= want || (Char.code s.[i + k] land 0xC0 = 0x80 && cont (k + 1)) in
                  if cont 1 then want else 1
              in
              let rec go i acc =
                if i >= n then List.rev acc
                else let k = piece_len i in go (i + k) (String.sub s i k :: acc)
              in
              go 0 []
            end
            else begin
              let ls = String.length s and lsep = String.length sep in
              let result = ref [] and start = ref 0 in
              (try
                 for i = 0 to ls - lsep do
                   (* Only at or after the end of the previous match: an
                      overlapping one (",," at 1 in ",,,,") gave a negative
                      length, and the exception it raised ended the loop, so
                      the interpreter returned ["", ",,"] where compiled code
                      returns ["", "", ""]. *)
                   if i >= !start && String.sub s i lsep = sep then begin
                     result := String.sub s !start (i - !start) :: !result;
                     start := i + lsep
                   end
                 done
               with _ -> ());
              result := String.sub s !start (ls - !start) :: !result;
              List.rev !result
            end
          in
          List.fold_right (fun p acc -> VCon ("Cons", [VString p; acc]))
            parts (VCon ("Nil", []))
        | _ -> eval_error "string_split: expected two strings"))
  ; ("string_concat3", VBuiltin ("string_concat3", function
        | [VString a; VString b; VString c] -> VString (a ^ b ^ c)
        | _ -> eval_error "string_concat3: expected three strings"))
  ; (* Variadic: desugar emits this for a 4+ operand interpolation, so the
       argument list is whatever that chain had.  See
       [Typecheck_builtins.variadic_builtins]. *)
    ("string_concat_n", VBuiltin ("string_concat_n", fun args ->
        let parts = List.map (function
          | VString s -> s
          | _ -> eval_error "string_concat_n: expected strings") args in
        VString (String.concat "" parts)))
  ; ("string_join", VBuiltin ("string_join", function
        | [lst; VString sep] ->
          let rec to_strings = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VString s; rest]) -> s :: to_strings rest
            | _ -> eval_error "string_join: list must contain strings"
          in
          VString (String.concat sep (to_strings lst))
        | _ -> eval_error "string_join: expected list and string separator"))
  ; ("string_trim", VBuiltin ("string_trim", function
        | [VString s] ->
          (* Space, tab, LF and CR only, as documented and as compiled code
             does. OCaml's String.trim also strips form feed. *)
          let is_ws c = c = ' ' || c = '\t' || c = '\n' || c = '\r' in
          let n = String.length s in
          let i = ref 0 and j = ref n in
          while !i < !j && is_ws s.[!i] do incr i done;
          while !j > !i && is_ws s.[!j - 1] do decr j done;
          VString (String.sub s !i (!j - !i))
        | _ -> eval_error "string_trim: expected string"))
  ; ("string_trim_start", VBuiltin ("string_trim_start", function
        | [VString s] ->
          let i = ref 0 in
          while !i < String.length s &&
                (s.[!i] = ' ' || s.[!i] = '\t' || s.[!i] = '\n' || s.[!i] = '\r') do
            incr i
          done;
          VString (String.sub s !i (String.length s - !i))
        | _ -> eval_error "string_trim_start: expected string"))
  ; ("string_trim_end", VBuiltin ("string_trim_end", function
        | [VString s] ->
          let i = ref (String.length s - 1) in
          while !i >= 0 &&
                (s.[!i] = ' ' || s.[!i] = '\t' || s.[!i] = '\n' || s.[!i] = '\r') do
            decr i
          done;
          VString (String.sub s 0 (!i + 1))
        | _ -> eval_error "string_trim_end: expected string"))
  ; ("string_to_uppercase", VBuiltin ("string_to_uppercase", function
        | [VString s] -> VString (String.uppercase_ascii s)
        | _ -> eval_error "string_to_uppercase: expected string"))
  ; ("string_to_lowercase", VBuiltin ("string_to_lowercase", function
        | [VString s] -> VString (String.lowercase_ascii s)
        | _ -> eval_error "string_to_lowercase: expected string"))
  ; ("string_chars", VBuiltin ("string_chars", function
        | [VString s] ->
          let chars = List.init (String.length s) (fun i -> VString (String.make 1 s.[i])) in
          List.fold_right (fun c acc -> VCon ("Cons", [c; acc])) chars (VCon ("Nil", []))
        | _ -> eval_error "string_chars: expected string"))
  ; ("string_from_chars", VBuiltin ("string_from_chars", function
        | [lst] ->
          let buf = Buffer.create 8 in
          let rec go = function
            | VCon ("Nil", []) -> ()
            | VCon ("Cons", [VString c; rest]) -> Buffer.add_string buf c; go rest
            | _ -> eval_error "string_from_chars: list must contain single-char strings"
          in
          go lst; VString (Buffer.contents buf)
        | _ -> eval_error "string_from_chars: expected list of chars"))
  ; ("string_to_codepoints", VBuiltin ("string_to_codepoints", function
        | [VString s] ->
          (* UTF-8 per RFC 3629, the same decoder as march_string_to_codepoints
             and String.to_codepoints: a lead byte must be followed by enough
             continuation bytes, and overlong forms, surrogates and values
             above 0x10FFFF are invalid. A byte that does not start a valid
             sequence gives its own value and advances one byte. *)
          let len = String.length s in
          let cont k = k < len && Char.code s.[k] land 0xC0 = 0x80 in
          let bits k = Char.code s.[k] land 0x3F in
          let rec go i acc =
            if i >= len then List.rev acc
            else
              let b = Char.code s.[i] in
              let seq =
                if b < 0x80 then Some (b, 1)
                else if b >= 0xC2 && b <= 0xDF && cont (i + 1) then
                  Some (((b land 0x1F) lsl 6) lor bits (i + 1), 2)
                else if b >= 0xE0 && b <= 0xEF && cont (i + 1) && cont (i + 2) then
                  let cp = ((b land 0x0F) lsl 12) lor (bits (i + 1) lsl 6) lor bits (i + 2) in
                  if cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF) then None else Some (cp, 3)
                else if b >= 0xF0 && b <= 0xF4 && cont (i + 1) && cont (i + 2) && cont (i + 3) then
                  let cp = ((b land 0x07) lsl 18) lor (bits (i + 1) lsl 12)
                           lor (bits (i + 2) lsl 6) lor bits (i + 3) in
                  if cp < 0x10000 || cp > 0x10FFFF then None else Some (cp, 4)
                else None
              in
              match seq with
              | Some (cp, w) -> go (i + w) (cp :: acc)
              | None -> go (i + 1) (b :: acc)
          in
          List.fold_right (fun cp acc -> VCon ("Cons", [VInt cp; acc])) (go 0 []) (VCon ("Nil", []))
        | _ -> eval_error "string_to_codepoints: expected string"))
  ; ("string_repeat", VBuiltin ("string_repeat", function
        | [VString s; VInt n] -> repeat_string s n
        | _ -> eval_error "string_repeat: expected string and int"))
  ; ("string_reverse", VBuiltin ("string_reverse", function
        | [VString s] ->
          let n = String.length s in
          VString (String.init n (fun i -> s.[n - 1 - i]))
        | _ -> eval_error "string_reverse: expected string"))
  (* Json.parse's native fast path; the interpreter has none, so it always
     answers [] ("not taken") and stdlib Json's March parser does the work. *)
  ; ("json_parse_fast", VBuiltin ("json_parse_fast", function
        | [VString _; VInt _] -> VCon ("Nil", [])
        | _ -> eval_error "json_parse_fast: expected a string and an int"))
  (* Must write exactly what march_json_quote_string writes. *)
  ; ("json_quote_string", VBuiltin ("json_quote_string", function
        | [VString s] ->
          let b = Buffer.create (String.length s + 2) in
          Buffer.add_char b '"';
          String.iter (fun c ->
            match c with
            | '"' -> Buffer.add_string b "\\\""
            | '\\' -> Buffer.add_string b "\\\\"
            | '\n' -> Buffer.add_string b "\\n"
            | '\r' -> Buffer.add_string b "\\r"
            | '\t' -> Buffer.add_string b "\\t"
            | '\b' -> Buffer.add_string b "\\b"
            | '\012' -> Buffer.add_string b "\\f"
            | c when Char.code c < 32 ->
              Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
            | c -> Buffer.add_char b c) s;
          Buffer.add_char b '"';
          VString (Buffer.contents b)
        | _ -> eval_error "json_quote_string: expected string"))
  (* Must write exactly what march_json_encode_value (and stdlib Json's own
     encoder) writes. *)
  ; ("json_number_string", VBuiltin ("json_number_string", function
        | [VFloat f] -> VString (json_number_text f)
        | _ -> eval_error "json_number_string: expected a float"))
  ; ("json_encode_value", VBuiltin ("json_encode_value", function
        | [v] ->
          let b = Buffer.create 256 in
          let quote s =
            Buffer.add_char b '"';
            String.iter (fun c ->
              match c with
              | '"' -> Buffer.add_string b "\\\""
              | '\\' -> Buffer.add_string b "\\\\"
              | '\n' -> Buffer.add_string b "\\n"
              | '\r' -> Buffer.add_string b "\\r"
              | '\t' -> Buffer.add_string b "\\t"
              | '\b' -> Buffer.add_string b "\\b"
              | '\012' -> Buffer.add_string b "\\f"
              | c when Char.code c < 32 ->
                Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
              | c -> Buffer.add_char b c) s;
            Buffer.add_char b '"' in
          let base n = match String.rindex_opt n '.' with
            | Some i -> String.sub n (i + 1) (String.length n - i - 1)
            | None -> n in
          let number f = Buffer.add_string b (json_number_text f) in
          let rec list_iter f first = function
            | VCon (n, [h; t]) when base n = "Cons" ->
              if not first then Buffer.add_char b ',';
              f h; list_iter f false t
            | _ -> () in
          let rec go v = match v with
            | VCon (n, args) -> (match base n, args with
              | "Null", [] -> Buffer.add_string b "null"
              | "Bool", [VBool x] -> Buffer.add_string b (if x then "true" else "false")
              | "Number", [VFloat f] -> number f
              | "Str", [VString s] -> quote s
              | "Array", [xs] ->
                Buffer.add_char b '['; list_iter go true xs; Buffer.add_char b ']'
              | "Object", [kvs] ->
                Buffer.add_char b '{';
                list_iter (function
                  | VTuple [VString k; v] -> quote k; Buffer.add_char b ':'; go v
                  | _ -> eval_error "json_encode_value: bad object field") true kvs;
                Buffer.add_char b '}'
              | _ -> eval_error "json_encode_value: expected a JsonValue")
            | _ -> eval_error "json_encode_value: expected a JsonValue" in
          go v;
          VString (Buffer.contents b)
        | _ -> eval_error "json_encode_value: expected one argument"))
  ; ("string_pad_left", VBuiltin ("string_pad_left", function
        | [VString s; VInt width; VString fill] when String.length fill = 1 ->
          let ls = String.length s in
          if ls >= width then VString s
          else VString (String.make (width - ls) fill.[0] ^ s)
        | _ -> eval_error "string_pad_left: expected string, int, char-string"))
  ; ("string_pad_right", VBuiltin ("string_pad_right", function
        | [VString s; VInt width; VString fill] when String.length fill = 1 ->
          let ls = String.length s in
          if ls >= width then VString s
          else VString (s ^ String.make (width - ls) fill.[0])
        | _ -> eval_error "string_pad_right: expected string, int, char-string"))
  (* Byte-indexed random access.  Clamping must mirror march_string_byte_at in
     runtime/march_runtime.c exactly — out of range (negative or >= len) is -1,
     never a trap — or interpreted and compiled runs disagree. *)
  ; ("string_byte_at", VBuiltin ("string_byte_at", function
        | [VString s; VInt i] ->
          if i < 0 || i >= String.length s then VInt (-1)
          else VInt (Char.code s.[i])
        | _ -> eval_error "string_byte_at: expected (String, Int)"))
  ; ("string_byte_length", VBuiltin ("string_byte_length", function
        | [VString s] -> VInt (String.length s)
        | _ -> eval_error "string_byte_length: expected string"))
  ; ("string_split_first", VBuiltin ("string_split_first", function
        (* Split on the first occurrence of [sep].
           Returns Some(head, tail) if found, None otherwise.
           Cost: O(n) scan for separator. *)
        | [VString s; VString sep] ->
          let ls = String.length s and lsep = String.length sep in
          if lsep = 0 then VCon ("None", [])
          else begin
            let rec find i =
              if i + lsep > ls then VCon ("None", [])
              else if String.sub s i lsep = sep then
                VCon ("Some", [VTuple [VString (String.sub s 0 i);
                                       VString (String.sub s (i + lsep) (ls - i - lsep))]])
              else find (i + 1)
            in find 0
          end
        | _ -> eval_error "string_split_first: expected two strings"))
  ; ("string_grapheme_count", VBuiltin ("string_grapheme_count", function
        (* Count Unicode codepoints (not grapheme clusters) in a UTF-8 string.
           For ASCII strings this equals the character count.
           Full grapheme-cluster segmentation is not available in the tree-walking
           interpreter without an external library; we count codepoints as a
           practical approximation.  Cost: O(n). *)
        | [VString s] ->
          let n = String.length s in
          let count = ref 0 in
          let i = ref 0 in
          while !i < n do
            let b = Char.code s.[!i] in
            (* UTF-8 continuation bytes are 0x80..0xBF; skip them *)
            if b land 0xC0 <> 0x80 then incr count;
            incr i
          done;
          VInt !count
        | _ -> eval_error "string_grapheme_count: expected string"))

    (* ---- IOList.hash — FNV-1a hash for ETag generation ---- *)
    (* Walks the IOList tree hashing each Str segment's bytes without
       first flattening to a single string.  Returns a lowercase hex string.
       FNV-1a 64-bit: offset_basis = 14695981039346656037, prime = 1099511628211. *)
  ; ("iolist_hash_fnv1a", VBuiltin ("iolist_hash_fnv1a",
      let fnv_prime    = Int64.of_string "1099511628211" in
      let fnv_offset   = Int64.of_string "-3750763034362895579" (* 14695981039346656037 as int64 *) in
      let hash_bytes h s =
        let len = String.length s in
        let h = ref h in
        for i = 0 to len - 1 do
          let b = Int64.of_int (Char.code s.[i]) in
          h := Int64.mul (Int64.logxor !h b) fnv_prime
        done;
        !h
      in
      let rec hash_iolist h v =
        match v with
        | VCon ("Empty", [])         -> h
        | VCon ("Str", [VString s])  -> hash_bytes h s
        | VCon ("Segments", [lst])   ->
          let rec hash_list h l =
            match l with
            | VCon ("Nil", [])       -> h
            | VCon ("Cons", [hd; tl]) -> hash_list (hash_iolist h hd) tl
            | _                      -> h
          in
          hash_list h lst
        | _                          -> h
      in
      let to_hex h =
        (* 16 hex chars for 64-bit hash *)
        Printf.sprintf "%016Lx" h
      in
      function
      | [v] ->
        let h = hash_iolist fnv_offset v in
        VString (to_hex h)
      | _ -> eval_error "iolist_hash_fnv1a: expected one argument"))

    (* ---- Char primitives (chars represented as single-char strings) ----
       First-byte semantics, as the C runtime's march_char_* and the JS
       runtime's: each reads the first byte of its argument, whatever the
       string's length, and the classes are ASCII.  The empty string answers
       false / 0 / "".  Whitespace is space, \t, \n, \r, \f and \v.  These
       used to stop on any argument that was not exactly one byte (an "é", a
       "12", a "") where compiled code answered
       (specs/progress/2026-11-11-char-builtins-multibyte-backend-divergence.md). *)
  ; ("char_is_alpha", VBuiltin ("char_is_alpha", function
        | [VString c] -> VBool (c <> "" && (let ch = c.[0] in (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')))
        | _ -> eval_error "char_is_alpha: expected a string"))
  ; ("char_is_digit", VBuiltin ("char_is_digit", function
        | [VString c] -> VBool (c <> "" && c.[0] >= '0' && c.[0] <= '9')
        | _ -> eval_error "char_is_digit: expected a string"))
  ; ("char_is_alphanumeric", VBuiltin ("char_is_alphanumeric", function
        | [VString c] ->
          VBool (c <> "" && (let ch = c.[0] in
                             (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')))
        | _ -> eval_error "char_is_alphanumeric: expected a string"))
  ; ("char_is_whitespace", VBuiltin ("char_is_whitespace", function
        | [VString c] ->
          VBool (c <> "" && (match c.[0] with
              | ' ' | '\t' | '\n' | '\r' | '\012' | '\011' -> true
              | _ -> false))
        | _ -> eval_error "char_is_whitespace: expected a string"))
  ; ("char_is_uppercase", VBuiltin ("char_is_uppercase", function
        | [VString c] -> VBool (c <> "" && c.[0] >= 'A' && c.[0] <= 'Z')
        | _ -> eval_error "char_is_uppercase: expected a string"))
  ; ("char_is_lowercase", VBuiltin ("char_is_lowercase", function
        | [VString c] -> VBool (c <> "" && c.[0] >= 'a' && c.[0] <= 'z')
        | _ -> eval_error "char_is_lowercase: expected a string"))
  ; ("char_to_uppercase", VBuiltin ("char_to_uppercase", function
        | [VString c] ->
          VString (if c = "" then "" else String.make 1 (Char.uppercase_ascii c.[0]))
        | _ -> eval_error "char_to_uppercase: expected a string"))
  ; ("char_to_lowercase", VBuiltin ("char_to_lowercase", function
        | [VString c] ->
          VString (if c = "" then "" else String.make 1 (Char.lowercase_ascii c.[0]))
        | _ -> eval_error "char_to_lowercase: expected a string"))
  ; ("char_to_int", VBuiltin ("char_to_int", function
        | [VString c] -> VInt (if c = "" then 0 else Char.code c.[0])
        | _ -> eval_error "char_to_int: expected a string"))
  (* Byte constructor, NOT a code-point constructor: the result is the single
     byte [n land 0xFF], which is exactly what march_char_from_int does in the
     C runtime ((char)(n & 0xFF)).  This used to clamp to ASCII and return the
     EMPTY string above 127, so every caller handing it a real byte -- URI
     percent-decode, the msgpack byte walk, Http header decoding -- was correct
     compiled and silently corrupt interpreted, with no error to notice.  The
     masking (rather than a range check) is deliberate and load-bearing for
     parity: the runtime wraps, so 256 must yield byte 0 here too, not raise. *)
  ; ("char_from_int", VBuiltin ("char_from_int", function
        | [VInt n] -> VString (String.make 1 (Char.chr (n land 0xFF)))
        | _ -> eval_error "char_from_int: expected int"))

    (* ---- Comparison helpers ----
       -1 / 0 / 1, as the typechecker declares them ((T, T) -> Int) and as the
       compiled backend's march_compare_* return.  These used to return a
       Less/Equal/Greater constructor, so any use as an Int failed at run time
       ("int_to_string: expected int") while the compiled program did not even
       link. *)
  ; ("compare_int", VBuiltin ("compare_int", function
        | [VInt a; VInt b] -> VInt (compare a b)
        | _ -> eval_error "compare_int: expected two ints"))
  ; ("compare_float", VBuiltin ("compare_float", function
        (* Same order as `compare` on Float (Float.compare: NaN equals NaN
           and is below every other value) and as the compiled
           march_compare_float. The IEEE `a < b` form returned 0 for a NaN. *)
        | [VFloat a; VFloat b] -> VInt (Float.compare a b)
        | _ -> eval_error "compare_float: expected two floats"))
  ; ("compare_string", VBuiltin ("compare_string", function
        | [VString a; VString b] ->
          let c = String.compare a b in
          VInt (if c < 0 then -1 else if c > 0 then 1 else 0)
        | _ -> eval_error "compare_string: expected two strings"))

    (* ---- Panic / diverging functions ---- *)
  ; ("panic", VBuiltin ("panic", function
        | [VString msg] -> eval_error "panic: %s" msg
        | [v] -> eval_error "panic: %s" (value_display v)
        | _ -> eval_error "panic"))
  ; ("panic_", VBuiltin ("panic_", function
        | [VString msg] -> eval_error "panic: %s" msg
        | [v] -> eval_error "panic: %s" (value_display v)
        | _ -> eval_error "panic"))
  ; ("todo_", VBuiltin ("todo_", function
        | [VString msg] -> eval_error "todo: %s" msg
        | _ -> eval_error "todo: not yet implemented"))
  ; ("unreachable_", VBuiltin ("unreachable_", function
        | _ -> eval_error "unreachable: reached unreachable code"))
    (* ── File I/O ──────────────────────────────────────────────────── *)
  ; ("file_exists", VBuiltin ("file_exists", function
      | [VString path] -> VBool (Sys.file_exists path)
      | _ -> eval_error "file_exists(path)"))

  ; ("file_read", VBuiltin ("file_read", function
      | [VString path] ->
        (try
           let ic = open_in path in
           Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
             let n = in_channel_length ic in
             let s = Bytes.create n in
             really_input ic s 0 n;
             VCon ("Ok", [VString (Bytes.to_string s)]))
         with
         | Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e])
         | Sys_error msg            -> VCon ("Err", [file_error_of_sys path msg]))
      | _ -> eval_error "file_read(path)"))

  ; ("file_write", VBuiltin ("file_write", function
      | [VString path; VString data] -> file_put path data [Unix.O_TRUNC] ~durable:false
      | _ -> eval_error "file_write(path, data)"))

  ; ("file_append", VBuiltin ("file_append", function
      | [VString path; VString data] -> file_put path data [Unix.O_APPEND] ~durable:false
      | _ -> eval_error "file_append(path, data)"))

  ; ("file_append_sync", VBuiltin ("file_append_sync", function
      | [VString path; VString data] -> file_put path data [Unix.O_APPEND] ~durable:true
      | _ -> eval_error "file_append_sync(path, data)"))

  ; ("file_delete", VBuiltin ("file_delete", function
      | [VString path] ->
        (try Sys.remove path; VCon ("Ok", [VAtom "ok"])
         with
         | Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e])
         | Sys_error msg            -> VCon ("Err", [file_error_of_sys path msg]))
      | _ -> eval_error "file_delete(path)"))

  ; ("file_symlink", VBuiltin ("file_symlink", function
      | [VString target; VString path] ->
        (try Unix.symlink target path; VCon ("Ok", [VAtom "ok"])
         with Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e]))
      | _ -> eval_error "file_symlink(target, path)"))

  ; ("file_read_link", VBuiltin ("file_read_link", function
      | [VString path] ->
        (try VCon ("Ok", [VString (Unix.readlink path)])
         with Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e]))
      | _ -> eval_error "file_read_link(path)"))

  ; ("file_real_path", VBuiltin ("file_real_path", function
      | [VString path] ->
        (try VCon ("Ok", [VString (Unix.realpath path)])
         with Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e]))
      | _ -> eval_error "file_real_path(path)"))

  ; ("file_copy", VBuiltin ("file_copy", function
      | [VString src; VString dst] ->
        (try
           let ic = open_in_bin src in
           (try
              let oc = open_out_bin dst in
              (try
                 let buf = Bytes.create 65536 in
                 let rec loop () =
                   let n = input ic buf 0 65536 in
                   if n > 0 then (output oc buf 0 n; loop ())
                 in
                 loop ();
                 close_in ic; close_out oc;
                 VCon ("Ok", [VAtom "ok"])
               with e -> close_in ic; close_out oc; raise e)
            with e -> close_in ic; raise e)
         with Sys_error msg -> VCon ("Err", [VCon ("IoError", [VString msg])]))
      | _ -> eval_error "file_copy(src, dst)"))

  ; ("file_rename", VBuiltin ("file_rename", function
      | [VString src; VString dst] ->
        (try Sys.rename src dst; VCon ("Ok", [VAtom "ok"])
         with Sys_error msg ->
           (* [Sys.rename] raises a BARE strerror message ("No such file or
              directory"), unlike [open_in_bin] (file_copy's failure path),
              whose OCaml-formatted message already carries the path. The
              compiled runtime formats "<path>: <strerror>" for both
              (mk_err_errno_io_path), so prefix the source path here when the
              message lacks it, or the two backends disagree on the payload
              text. Found 2026-09-11 once compiled `to_string` began printing
              the constructor instead of "#<tag:4>", which is what had been
              hiding the difference. *)
           let msg =
             let pfx = src ^ ": " in
             let has_prefix =
               String.length msg >= String.length pfx
               && String.sub msg 0 (String.length pfx) = pfx
             in
             if has_prefix then msg else pfx ^ msg
           in
           VCon ("Err", [VCon ("IoError", [VString msg])]))
      | _ -> eval_error "file_rename(src, dst)"))

  ; ("file_stat", VBuiltin ("file_stat", function
      | [VString path] ->
        (try
           let st = Unix.stat path in
           let kind = match st.Unix.st_kind with
             | Unix.S_REG  -> VCon ("RegularFile", [])
             | Unix.S_DIR  -> VCon ("Directory", [])
             | Unix.S_LNK  -> VCon ("Symlink", [])
             | _           -> VCon ("OtherKind", [])
           in
           (* FileStat is a positional constructor: FileStat(size, kind, modified, accessed) *)
           VCon ("Ok", [VCon ("FileStat", [
             VInt st.Unix.st_size;
             kind;
             VInt (int_of_float st.Unix.st_mtime);
             VInt (int_of_float st.Unix.st_atime);
           ])])
         with
         | Unix.Unix_error (Unix.ENOENT, _, _) ->
           VCon ("Err", [VCon ("NotFound", [VString path])])
         | Unix.Unix_error (err, _, _) ->
           VCon ("Err", [VCon ("IoError", [VString (Unix.error_message err)])]))
      | _ -> eval_error "file_stat(path)"))

  ; ("file_open", VBuiltin ("file_open", function
      | [VString path] ->
        (try
           let fd = Unix.openfile path [Unix.O_RDONLY] 0 in
           let ic = Unix.in_channel_of_descr fd in
           VCon ("Ok", [VInt (Obj.magic ic : int)])
         with
         | Unix.Unix_error (Unix.ENOENT, _, _) ->
           VCon ("Err", [VCon ("NotFound", [VString path])])
         | Unix.Unix_error (Unix.EACCES, _, _) ->
           VCon ("Err", [VCon ("Permission", [VString path])])
         | Unix.Unix_error (err, _, _) ->
           VCon ("Err", [VCon ("IoError", [VString (Unix.error_message err)])]))
      | _ -> eval_error "file_open(path)"))

  ; ("file_open_write", VBuiltin ("file_open_write", function
      | [VString path; VInt mode] ->
        (try
           let flags = Unix.[O_WRONLY; O_CREAT; if mode = 1 then O_APPEND else O_TRUNC] in
           let fd = Unix.openfile path flags 0o644 in
           let oc = Unix.out_channel_of_descr fd in
           let h = (Obj.magic oc : int) in
           Hashtbl.replace write_chans h oc;
           VCon ("Ok", [VInt h])
         with Unix.Unix_error (e, _, _) -> VCon ("Err", [file_error_of_unix path e]))
      | _ -> eval_error "file_open_write(path, mode)"))

  ; ("file_write_handle", VBuiltin ("file_write_handle", function
      | [VInt h; VString data] ->
        (match Hashtbl.find_opt write_chans h with
         | None -> VCon ("Err", [VCon ("IoError", [VString "write to a closed or read-only file"])])
         | Some oc ->
           (try output_string oc data; VCon ("Ok", [VUnit])
            with Sys_error msg -> VCon ("Err", [VCon ("IoError", [VString msg])])))
      | _ -> eval_error "file_write_handle(fd, data)"))

  ; ("file_seek", VBuiltin ("file_seek", function
      | [VInt h; VInt off] ->
        (try
           match Hashtbl.find_opt write_chans h with
           | Some oc -> seek_out oc off; VCon ("Ok", [VInt (pos_out oc)])
           | None ->
             let ic : in_channel = Obj.magic h in
             seek_in ic off; VCon ("Ok", [VInt (pos_in ic)])
         with Sys_error msg -> VCon ("Err", [VCon ("IoError", [VString msg])]))
      | _ -> eval_error "file_seek(fd, offset)"))

  ; ("file_flush", VBuiltin ("file_flush", function
      | [VInt h] ->
        (match Hashtbl.find_opt write_chans h with
         | None -> VCon ("Ok", [VUnit])
         | Some oc ->
           (try flush oc; VCon ("Ok", [VUnit])
            with Sys_error msg -> VCon ("Err", [VCon ("IoError", [VString msg])])))
      | _ -> eval_error "file_flush(fd)"))

  (* dir_open / dir_open_write: the same open (O_DIRECTORY); the two exist so
     each is charged its own capability.  The Int is the raw fd, which the
     File.Dir box (kind DIR) closes with tcp_close's bare close. *)
  ; ("dir_open", VBuiltin ("dir_open", function
      | [VString path] ->
        let fd = beneath_dir_open path in
        if fd < 0 then VCon ("Err", [beneath_error ~dir_open:true ~listing:true path (-fd)])
        else VCon ("Ok", [VInt fd])
      | _ -> eval_error "dir_open(path)"))

  ; ("dir_open_write", VBuiltin ("dir_open_write", function
      | [VString path] ->
        let fd = beneath_dir_open path in
        if fd < 0 then VCon ("Err", [beneath_error ~dir_open:true ~listing:true path (-fd)])
        else VCon ("Ok", [VInt fd])
      | _ -> eval_error "dir_open_write(path)"))

  (* file_open_at(dirfd, rel, flags): flags 0 read, 1 truncate, 2 append.
     The stream is a channel, as file_open's / file_open_write's are. *)
  ; ("file_open_at", VBuiltin ("file_open_at", function
      | [VInt dirfd; VString rel; VInt flags] when flags >= 0 && flags <= 2 ->
        let fd = beneath_open dirfd rel flags in
        if fd < 0 then VCon ("Err", [beneath_error ~listing:false rel (-fd)])
        else begin
          let ufd : Unix.file_descr = Obj.magic fd in
          if flags = 0 then
            VCon ("Ok", [VInt (Obj.magic (Unix.in_channel_of_descr ufd) : int)])
          else begin
            let oc = Unix.out_channel_of_descr ufd in
            let h = (Obj.magic oc : int) in
            Hashtbl.replace write_chans h oc;
            VCon ("Ok", [VInt h])
          end
        end
      | [VInt _; VString _; VInt _] ->
        VCon ("Err", [VCon ("IoError", [VString "file_open_at: bad flags"])])
      | _ -> eval_error "file_open_at(dirfd, rel, flags)"))

  ; ("dir_list_at", VBuiltin ("dir_list_at", function
      | [VInt dirfd; VString rel] ->
        let (err, names) = beneath_list dirfd rel in
        if err <> 0 then VCon ("Err", [beneath_error ~listing:true rel err])
        else
          VCon ("Ok", [Array.fold_right
                         (fun e acc -> VCon ("Cons", [VString e; acc]))
                         names (VCon ("Nil", []))])
      | _ -> eval_error "dir_list_at(dirfd, rel)"))

  ; ("file_read_line", VBuiltin ("file_read_line", function
      | [VInt ic_int] when Hashtbl.mem write_chans ic_int -> VCon ("None", [])
      | [VInt ic_int] ->
        let ic : in_channel = Obj.magic ic_int in
        (* Strip the "\r" of a CRLF terminator, as the compiled runtime
           (march_file_read_line) does: input_line removes only the "\n". *)
        (try
           let l = input_line ic in
           let n = String.length l in
           let l = if n > 0 && l.[n - 1] = '\r' then String.sub l 0 (n - 1) else l in
           VCon ("Some", [VString l])
         with End_of_file -> VCon ("None", []))
      | _ -> eval_error "file_read_line(fd)"))

  ; ("file_read_chunk", VBuiltin ("file_read_chunk", function
      | [VInt ic_int; VInt _] when Hashtbl.mem write_chans ic_int -> VCon ("None", [])
      | [VInt ic_int; VInt size] ->
        let ic : in_channel = Obj.magic ic_int in
        let buf = Bytes.create size in
        (try
           let n = input ic buf 0 size in
           if n = 0 then VCon ("None", [])
           else VCon ("Some", [VString (Bytes.sub_string buf 0 n)])
         with End_of_file -> VCon ("None", []))
      | _ -> eval_error "file_read_chunk(fd, size)"))

  ; ("file_close", VBuiltin ("file_close", function
      | [VInt h] when Hashtbl.mem write_chans h ->
        let oc = Hashtbl.find write_chans h in
        Hashtbl.remove write_chans h;
        (try close_out oc with _ -> ());
        VAtom "ok"
      | [VInt ic_int] ->
        let ic : in_channel = Obj.magic ic_int in
        (try close_in ic with _ -> ());
        VAtom "ok"
      | _ -> eval_error "file_close(fd)"))

    (* ── Structured cleanup ──────────────────────────────────────────
       try_finally(action, cleanup) runs action() and then cleanup(),
       re-raising any exception thrown by action *after* cleanup has
       run.  March code does not have its own try/finally construct,
       so this primitive is how stdlib wrappers (e.g., File.with_lines)
       guarantee resource release even when a callback panics. *)
  ; ("try_finally", VBuiltin ("try_finally", function
      | [action_fn; cleanup_fn] ->
        (* A callback is called with one placeholder argument, as the
           compiled runtime does (march_try_finally).  Function types carry
           no arity yet, so a zero-parameter lambda (`fn -> ...`) typechecks
           here too and compiled code runs it, ignoring the extra word; give
           it no argument instead of stopping with an arity mismatch. *)
        let call f = match f with
          | VClosure (_, [], _, _, _) -> !apply_hook f []
          | _ -> !apply_hook f [VUnit]
        in
        let run_cleanup () =
          try ignore (call cleanup_fn) with _ -> ()
        in
        (match call action_fn with
         | exception e -> run_cleanup (); raise e
         | result -> run_cleanup (); result)
      | _ -> eval_error "try_finally(action: (_) -> a, cleanup: (_) -> _): a"))

  (* ── Dir I/O ───────────────────────────────────────────────────── *)
  ; ("dir_exists", VBuiltin ("dir_exists", function
      | [VString path] ->
        VBool (Sys.file_exists path && Sys.is_directory path)
      | _ -> eval_error "dir_exists(path)"))

  ; ("dir_list", VBuiltin ("dir_list", function
      | [VString path] ->
        (try
           let d = Unix.opendir path in
           let entries = ref [] in
           (try
              while true do
                let e = Unix.readdir d in
                if e <> "." && e <> ".." then
                  entries := e :: !entries
              done
            with End_of_file -> ());
           Unix.closedir d;
           let sorted = List.sort String.compare !entries in
           let lst = List.fold_right
             (fun e acc -> VCon ("Cons", [VString e; acc]))
             sorted (VCon ("Nil", [])) in
           VCon ("Ok", [lst])
         with
         | Unix.Unix_error (Unix.ENOENT, _, _) ->
           VCon ("Err", [VCon ("NotFound", [VString path])])
         | Unix.Unix_error (Unix.EACCES, _, _) ->
           VCon ("Err", [VCon ("Permission", [VString path])])
         | Unix.Unix_error (Unix.ENOTDIR, _, _) ->
           VCon ("Err", [VCon ("IsDirectory", [VString path])])
         | Unix.Unix_error (err, _, _) ->
           VCon ("Err", [VCon ("IoError", [VString (Unix.error_message err)])]))
      | _ -> eval_error "dir_list(path)"))

  ; ("dir_mkdir", VBuiltin ("dir_mkdir", function
      | [VString path] ->
        (try Unix.mkdir path 0o755; VCon ("Ok", [VAtom "ok"])
         with
         | Unix.Unix_error (Unix.EEXIST, _, _) ->
           VCon ("Err", [VCon ("IoError", [VString (path ^ ": already exists")])])
         | Unix.Unix_error (err, _, _) ->
           VCon ("Err", [VCon ("IoError", [VString (Unix.error_message err)])]))
      | _ -> eval_error "dir_mkdir(path)"))

  ; ("dir_mkdir_p", VBuiltin ("dir_mkdir_p", function
      | [VString path] ->
        let parts = String.split_on_char '/' path
          |> List.filter (fun s -> s <> "") in
        let prefix = if String.length path > 0 && path.[0] = '/' then "/" else "" in
        (try
           List.fold_left (fun acc part ->
             let p = if acc = "" || acc = "/" then acc ^ part else acc ^ "/" ^ part in
             (* Ignore EEXIST: another process may have created the dir between check and mkdir *)
             (try
                if not (Sys.file_exists p) then Unix.mkdir p 0o755
              with Unix.Unix_error (Unix.EEXIST, _, _) -> ());
             p
           ) prefix parts |> ignore;
           VCon ("Ok", [VAtom "ok"])
         with
         | Unix.Unix_error (err, _, _) ->
           VCon ("Err", [VCon ("IoError", [VString (Unix.error_message err)])]))
      | _ -> eval_error "dir_mkdir_p(path)"))

  ; ("dir_rmdir", VBuiltin ("dir_rmdir", function
      | [VString path] ->
        (try Unix.rmdir path; VCon ("Ok", [VAtom "ok"])
         with
         | Unix.Unix_error (Unix.ENOTEMPTY, _, _) ->
           VCon ("Err", [VCon ("NotEmpty", [VString path])])
         | Unix.Unix_error (Unix.ENOENT, _, _) ->
           VCon ("Err", [VCon ("NotFound", [VString path])])
         | Unix.Unix_error (err, _, _) ->
           VCon ("Err", [VCon ("IoError", [VString (Unix.error_message err)])]))
      | _ -> eval_error "dir_rmdir(path)"))

  ; ("dir_rm_rf", VBuiltin ("dir_rm_rf", function
      | [VString path] ->
        if path = "" || path = "/" then
          VCon ("Err", [VCon ("IoError", [VString "refusing to delete root"])])
        else
          let rec rm_rf p =
            match Unix.lstat p with
            | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()
            | st ->
              if st.Unix.st_kind = Unix.S_DIR then begin
                let entries = Sys.readdir p in
                Array.iter (fun e -> rm_rf (p ^ "/" ^ e)) entries;
                Unix.rmdir p
              end else
                Sys.remove p
          in
          (try rm_rf path; VCon ("Ok", [VAtom "ok"])
           with
           | Unix.Unix_error (err, _, _) ->
             VCon ("Err", [VCon ("IoError", [VString (Unix.error_message err)])]))
      | _ -> eval_error "dir_rm_rf(path)"))

  (* ── String extras ─────────────────────────────────────────────── *)
  ; ("string_last_index_of", VBuiltin ("string_last_index_of", function
      | [VString s; VString sub] ->
        let slen = String.length s and sublen = String.length sub in
        if sublen = 0 then VCon ("Some", [VInt slen])
        else if sublen > slen then VCon ("None", [])
        else
          let result = ref None in
          for i = 0 to slen - sublen do
            if String.sub s i sublen = sub then result := Some i
          done;
          (match !result with
           | None -> VCon ("None", [])
           | Some i -> VCon ("Some", [VInt i]))
      | _ -> eval_error "string_last_index_of(s, sub)"))

    (* ---- Time builtins ---- *)
  ; ("unix_time", VBuiltin ("unix_time", function
        | [] -> VFloat (Unix.gettimeofday ())
        | [VUnit] -> VFloat (Unix.gettimeofday ())
        | _ -> eval_error "unix_time: takes no arguments"))

    (* ---- peak_rss_bytes(): process self-inspection ----
       OCaml has no getrusage binding, so the interpreter approximates with
       Gc.quick_stat()'s top_heap_words converted to bytes. This measures the
       OCaml *interpreter's* heap, not the compiled process's resident set —
       the two are not comparable in magnitude or units. Only ORDERING
       (a later call >= an earlier one, modulo GC compaction) is guaranteed
       to agree with the compiled `march_peak_rss_bytes` path; do not expect
       or assert equal raw numbers between interpreted and compiled runs. *)
  ; ("peak_rss_bytes", VBuiltin ("peak_rss_bytes", function
        | [] | [VUnit] ->
          let stat = Gc.quick_stat () in
          VInt (stat.Gc.top_heap_words * (Sys.word_size / 8))
        | _ -> eval_error "peak_rss_bytes: takes no arguments"))

    (* ---- live_allocs(): net count of live March heap objects ----
       In a COMPILED program this reads march_live_allocs() — the runtime's
       always-on alloc/free-on-rc-zero counter — and is exact.  The tree-walker
       has no such objects at all: interpreted values are OCaml values managed
       by the OCaml GC, and no march_alloc ever runs.  There is no meaningful
       approximation, so this returns a constant 0 rather than inventing a
       number that could be mistaken for a real measurement.
       CONSEQUENCE, and it is deliberate: a leak guard built on live_allocs is
       only falsifiable in the COMPILED path.  test/native's leak probes print
       it to STDERR and let the dune threshold rule read it from the compiled
       binary's captured stderr, keeping STDOUT (which IS diffed against an
       interpreter-produced .expected) free of it.  Do not assert on this
       value from an interpreted test. *)
  ; ("live_allocs", VBuiltin ("live_allocs", function
        | [] | [VUnit] -> VInt 0
        | _ -> eval_error "live_allocs: takes no arguments"))

    (* ---- TCP socket builtins ---- *)
  ; ("tcp_connect", VBuiltin ("tcp_connect", function
        | [VString host; VInt port] ->
          (try
             let open Unix in
             let addrs = getaddrinfo host (string_of_int port)
               [AI_FAMILY PF_INET; AI_SOCKTYPE SOCK_STREAM] in
             (match addrs with
              | [] -> VCon ("Err", [VString ("cannot resolve " ^ host)])
              | ai :: _ ->
                let fd = socket ai.ai_family ai.ai_socktype ai.ai_protocol in
                (try
                   connect fd ai.ai_addr;
                   tcp_client_nodelay fd;
                   VCon ("Ok", [VInt (Obj.magic fd : int)])
                 with Unix_error (err, _, _) ->
                   close fd;
                   VCon ("Err", [VString (error_message err)])))
           with
           | Unix.Unix_error (err, _, _) ->
             VCon ("Err", [VString (Unix.error_message err)])
           | exn ->
             VCon ("Err", [VString (Printexc.to_string exn)]))
        | _ -> eval_error "tcp_connect(host, port)"))
  ; ("tcp_connect_timeout", VBuiltin ("tcp_connect_timeout", function
        | [VString host; VInt port; VInt timeout_ms] ->
          (* Mirrors march_tcp_connect_timeout: a non-blocking connect whose
             completion is awaited for at most timeout_ms (<= 0: no bound). *)
          (try
             let open Unix in
             let addrs = getaddrinfo host (string_of_int port)
               [AI_FAMILY PF_INET; AI_SOCKTYPE SOCK_STREAM] in
             (match addrs with
              | [] -> VCon ("Err", [VString ("cannot resolve " ^ host)])
              | ai :: _ ->
                let fd = socket ai.ai_family ai.ai_socktype ai.ai_protocol in
                (try
                   set_nonblock fd;
                   (try connect fd ai.ai_addr
                    with Unix_error ((EINPROGRESS | EINTR | EAGAIN), _, _) ->
                      let t = if timeout_ms <= 0 then (-1.0)
                              else float_of_int timeout_ms /. 1000.0 in
                      (match select [] [fd] [] t with
                       | (_, [], _) -> raise (Unix_error (ETIMEDOUT, "connect", ""))
                       | _ ->
                         (match getsockopt_error fd with
                          | None -> ()
                          | Some e -> raise (Unix_error (e, "connect", "")))));
                   clear_nonblock fd;
                   tcp_client_nodelay fd;
                   VCon ("Ok", [VInt (Obj.magic fd : int)])
                 with Unix_error (err, _, _) ->
                   close fd;
                   VCon ("Err", [VString ("tcp_connect: " ^ error_message err)])))
           with
           | Unix.Unix_error (err, _, _) ->
             VCon ("Err", [VString (Unix.error_message err)])
           | exn ->
             VCon ("Err", [VString (Printexc.to_string exn)]))
        | _ -> eval_error "tcp_connect_timeout(host, port, timeout_ms)"))
  ; ("unix_connect", VBuiltin ("unix_connect", function
        | [VString path] ->
          (* Mirrors march_unix_connect, its messages too. *)
          let err why = VCon ("Err", [VString ("unix_connect: " ^ why)]) in
          if path = "" then err "empty path"
          else if String.contains path '\000' then err "the path has a NUL byte"
          else
            (try
               let fd = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
               (try Unix.connect fd (Unix.ADDR_UNIX path); VCon ("Ok", [VInt (Obj.magic fd : int)])
                with e -> Unix.close fd; raise e)
             with
             | Unix.Unix_error (Unix.ENAMETOOLONG, _, _) -> err "the path is too long for a socket"
             | Unix.Unix_error (e, _, _) -> err (Unix.error_message e))
        | _ -> eval_error "unix_connect(path)"))
  ; ("tcp_send_all", VBuiltin ("tcp_send_all", function
        | [VInt fd; VString data] ->
          let sock = (Obj.magic fd : Unix.file_descr) in
          let buf = Bytes.of_string data in
          let total = Bytes.length buf in
          let rec loop off =
            if off >= total then VCon ("Ok", [VUnit])
            else
              try
                let n = Unix.send sock buf off (total - off) [] in
                loop (off + n)
              with Unix.Unix_error (err, _, _) ->
                VCon ("Err", [VString (Unix.error_message err)])
          in
          loop 0
        | _ -> eval_error "tcp_send_all(fd, data)"))
  ; ("tcp_recv_all", VBuiltin ("tcp_recv_all", function
        | [VInt fd; VInt max_bytes; VInt timeout_ms] ->
          let sock = (Obj.magic fd : Unix.file_descr) in
          let buf = Buffer.create 4096 in
          let chunk = Bytes.create 4096 in
          (* A TOTAL deadline for the whole read, matching march_tcp_recv_all:
             a peer dribbling one byte per interval must not be able to hold
             the caller forever by resetting a per-call timer. *)
          let deadline =
            if timeout_ms > 0 then Some (Unix.gettimeofday () +. float_of_int timeout_ms /. 1000.)
            else None
          in
          let rec loop total =
            if total >= max_bytes then
              VCon ("Ok", [VString (Buffer.contents buf)])
            else
              match tcp_wait_readable sock deadline with
              | `Timeout -> VCon ("Err", [VString recv_timeout_msg])
              | `Error e -> VCon ("Err", [VString e])
              | `Ready ->
              try
                let to_read = min 4096 (max_bytes - total) in
                let n = Unix.recv sock chunk 0 to_read [] in
                if n = 0 then VCon ("Ok", [VString (Buffer.contents buf)])
                else begin
                  Buffer.add_subbytes buf chunk 0 n;
                  loop (total + n)
                end
              with Unix.Unix_error (err, _, _) ->
                VCon ("Err", [VString (Unix.error_message err)])
          in
          loop 0
        | _ -> eval_error "tcp_recv_all(fd, max_bytes, timeout_ms)"))
  ; ("tcp_close", VBuiltin ("tcp_close", function
        | [VInt fd] ->
          (try Unix.close (Obj.magic fd : Unix.file_descr) with _ -> ());
          VUnit
        | _ -> eval_error "tcp_close(fd)"))
  ; ("tcp_shutdown", VBuiltin ("tcp_shutdown", function
        | [VInt fd] ->
          (try Unix.shutdown (Obj.magic fd : Unix.file_descr) Unix.SHUTDOWN_ALL with _ -> ());
          VUnit
        | _ -> eval_error "tcp_shutdown(fd)"))
  ; ("sleep_ms", VBuiltin ("sleep_ms", function
        | [VInt ms] ->
          if ms > 0 then Unix.sleepf (float_of_int ms /. 1000.0);
          VUnit
        | _ -> eval_error "sleep_ms(ms)"))
  ; ("tcp_listen", VBuiltin ("tcp_listen", function
        | [VInt port] ->
          (try
             let open Unix in
             let sock = socket PF_INET SOCK_STREAM 0 in
             setsockopt sock SO_REUSEADDR true;
             bind sock (ADDR_INET (!http_bind_addr, port));
             listen sock 1024;
             VCon ("Ok", [VInt (Obj.magic sock : int)])
           with Unix.Unix_error (err, _, _) ->
             VCon ("Err", [VString (Unix.error_message err)]))
        | _ -> eval_error "tcp_listen(port)"))
  ; ("tcp_accept", VBuiltin ("tcp_accept", function
        | [VInt listen_fd] ->
          (try
             let open Unix in
             let sock = (Obj.magic listen_fd : file_descr) in
             let (client_fd, _addr) = accept sock in
             VCon ("Ok", [VInt (Obj.magic client_fd : int)])
           with Unix.Unix_error (err, _, _) ->
             VCon ("Err", [VString (Unix.error_message err)]))
        | _ -> eval_error "tcp_accept(listen_fd)"))
  ; ("tcp_accept_timeout", VBuiltin ("tcp_accept_timeout", function
        | [VInt listen_fd; VInt timeout_ms] ->
          (* tcp_accept, giving up once timeout_ms passes with nothing pending
             (<= 0 waits for ever); the same readiness wait as tcp_recv_timeout. *)
          let sock = (Obj.magic listen_fd : Unix.file_descr) in
          let deadline =
            if timeout_ms > 0 then Some (Unix.gettimeofday () +. float_of_int timeout_ms /. 1000.)
            else None
          in
          (match tcp_wait_readable sock deadline with
           | `Timeout -> VCon ("Err", [VString "tcp_accept: timed out"])
           | `Error e -> VCon ("Err", [VString e])
           | `Ready ->
             (try
                let (client_fd, _addr) = Unix.accept sock in
                VCon ("Ok", [VInt (Obj.magic client_fd : int)])
              with Unix.Unix_error (err, _, _) ->
                VCon ("Err", [VString (Unix.error_message err)])))
        | _ -> eval_error "tcp_accept_timeout(listen_fd, timeout_ms)"))
  ; ("tcp_local_port", VBuiltin ("tcp_local_port", function
        | [VInt fd] ->
          (try
             let open Unix in
             let sock = (Obj.magic fd : file_descr) in
             (match getsockname sock with
              | ADDR_INET (_, port) -> VCon ("Ok", [VInt port])
              | ADDR_UNIX _ ->
                VCon ("Err", [VString "tcp_local_port: not an INET socket"]))
           with Unix.Unix_error (err, _, _) ->
             VCon ("Err", [VString (Unix.error_message err)]))
        | _ -> eval_error "tcp_local_port(fd)"))
  (* tcp_peer_addr(fd) → String: numeric IP of the connected peer.
     Returns "" when the fd is not a connected INET socket.  IPv4-mapped
     IPv6 addresses (::ffff:1.2.3.4) are normalized to plain IPv4. *)
  ; ("tcp_peer_addr", VBuiltin ("tcp_peer_addr", function
        | [VInt fd] ->
          VString (peer_ip (Obj.magic fd : Unix.file_descr))
        | _ -> eval_error "tcp_peer_addr(fd)"))
  ; ("dns_resolve", VBuiltin ("dns_resolve", function
        | [VString host] ->
          (try
             let open Unix in
             (* Same contract as march_dns_resolve (runtime/march_runtime.c):
                IPv4 only, one entry per address in resolver order.  Without
                the SOCK_STREAM hint getaddrinfo answers once per socket type,
                so "127.0.0.1" came back two or three times. *)
             let addrs =
               getaddrinfo host "" [AI_FAMILY PF_INET; AI_SOCKTYPE SOCK_STREAM] in
             let ip_strings = List.fold_left (fun acc ai ->
               match ai.ai_addr with
               | ADDR_INET (addr, _) ->
                 let s = string_of_inet_addr addr in
                 if List.mem s acc then acc else s :: acc
               | _ -> acc) [] addrs |> List.rev in
             if ip_strings = [] then
               VCon ("Err", [VString ("cannot resolve " ^ host)])
             else
               let ip_list = List.fold_right (fun s acc ->
                 VCon ("Cons", [VString s; acc])) ip_strings (VCon ("Nil", [])) in
               VCon ("Ok", [ip_list])
           with
           | Unix.Unix_error (err, _, _) ->
             VCon ("Err", [VString (Unix.error_message err)])
           | exn ->
             VCon ("Err", [VString (Printexc.to_string exn)]))
        | _ -> eval_error "dns_resolve(host: String): Result(List(String), String)"))
    (* ---- Low-level binary TCP receive ---- *)
  ; ("tcp_recv_exact", VBuiltin ("tcp_recv_exact", function
        | [VInt fd; VInt n] ->
          let sock = (Obj.magic fd : Unix.file_descr) in
          let buf = Bytes.create n in
          let rec loop off =
            if off >= n then
              (* Bytes is Bytes(String): the received buffer IS the payload. *)
              VCon ("Ok", [VCon ("Bytes", [VString (Bytes.to_string buf)])])
            else
              (try
                 let got = Unix.recv sock buf off (n - off) [] in
                 if got = 0 then VCon ("Err", [VString "connection closed"])
                 else loop (off + got)
               with
               (* A receive timeout (tcp_set_recv_timeout) expiring: the
                  kernel enforces it here, and the compiled backend reports it
                  in the same words. *)
               | Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
                 VCon ("Err", [VString "tcp_recv_exact: timed out"])
               | Unix.Unix_error (err, _, _) ->
                 VCon ("Err", [VString (Unix.error_message err)]))
          in
          loop 0
        | _ -> eval_error "tcp_recv_exact(fd, n)"))
    (* ---- MD5 hash (hex string output) ---- *)
  ; ("md5", VBuiltin ("md5", function
        | [VString s] ->
          VString (Digestif.MD5.(to_hex (digest_string s)))
        | _ -> eval_error "md5(s: String): String"))
    (* ---- SHA-256 hash (hex string output) ---- *)
  ; ("sha256", VBuiltin ("sha256", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> VString (Digestif.SHA256.(to_hex (digest_string s)))
           | Error e -> eval_error "sha256: %s" e)
        | _ -> eval_error "sha256(s: String | Bytes): String"))
    (* ---- SHA-512 hash (hex string output) ---- *)
  ; ("sha512", VBuiltin ("sha512", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> VString (Digestif.SHA512.(to_hex (digest_string s)))
           | Error e -> eval_error "sha512: %s" e)
        | _ -> eval_error "sha512(s: String | Bytes): String"))
    (* ---- SHA-1 hash (hex string output, used for UUID v5) ---- *)
  ; ("sha1", VBuiltin ("sha1", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> VString (Digestif.SHA1.(to_hex (digest_string s)))
           | Error e -> eval_error "sha1: %s" e)
        | _ -> eval_error "sha1(s: String | Bytes): String"))
    (* ---- SHA-1 raw bytes (used for UUID v5 byte manipulation) ---- *)
  ; ("sha1_bytes", VBuiltin ("sha1_bytes", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> march_bytes_of_string (Digestif.SHA1.(to_raw_string (digest_string s)))
           | Error e -> eval_error "sha1_bytes: %s" e)
        | _ -> eval_error "sha1_bytes(s: String | Bytes): Bytes"))
    (* ---- HMAC-SHA-256: returns Ok(Bytes) ---- *)
  ; ("hmac_sha256", VBuiltin ("hmac_sha256", function
        | [key_v; msg_v] ->
          (match march_val_to_raw key_v, march_val_to_raw msg_v with
           | Ok key, Ok msg ->
             let raw = Digestif.SHA256.(to_raw_string (hmac_string ~key msg)) in
             VCon ("Ok", [march_bytes_of_string raw])
           | Error e, _ | _, Error e -> eval_error "hmac_sha256: %s" e)
        | _ -> eval_error "hmac_sha256(key: String | Bytes, msg: String | Bytes): Ok(Bytes)"))
    (* ---- stdlib_hmac_sha256: alias for hmac_sha256, avoids name shadowing
       when a module defines its own fn hmac_sha256 wrapper ---- *)
  ; ("stdlib_hmac_sha256", VBuiltin ("stdlib_hmac_sha256", function
        | [key_v; msg_v] ->
          (match march_val_to_raw key_v, march_val_to_raw msg_v with
           | Ok key, Ok msg ->
             let raw = Digestif.SHA256.(to_raw_string (hmac_string ~key msg)) in
             VCon ("Ok", [march_bytes_of_string raw])
           | Error e, _ | _, Error e -> eval_error "stdlib_hmac_sha256: %s" e)
        | _ -> eval_error "stdlib_hmac_sha256(key: String | Bytes, msg: String | Bytes): Ok(Bytes)"))
    (* ---- HMAC-SHA-256 over Bytes: returns bare Bytes (no Result wrapper).
       Needed by HKDF-style constructions that chain MACs: the pseudorandom
       key must round-trip as raw bytes, never through a UTF-8 String. ---- *)
  ; ("hmac_sha256_bytes", VBuiltin ("hmac_sha256_bytes", function
        | [key_v; msg_v] ->
          (match march_val_to_raw key_v, march_val_to_raw msg_v with
           | Ok key, Ok msg ->
             march_bytes_of_string (Digestif.SHA256.(to_raw_string (hmac_string ~key msg)))
           | Error e, _ | _, Error e -> eval_error "hmac_sha256_bytes: %s" e)
        | _ -> eval_error "hmac_sha256_bytes(key: Bytes, msg: Bytes): Bytes"))
    (* ---- ed25519 / X25519 (lib/ed25519, the same TweetNaCl the native
       runtime links via runtime/march_nacl.c). Parity with the runtime: a
       wrong-length argument gives EMPTY Bytes (verify: false), never an
       error, and x25519 of a low-order point (all-zero result) is empty. ---- *)
  ; ("ed25519_seed_keypair", VBuiltin ("ed25519_seed_keypair", function
        | [seed_v] ->
          (match march_val_to_raw seed_v with
           | Ok seed when String.length seed = 32 ->
             march_bytes_of_string (Bytes.to_string
               (March_ed25519.Ed25519.seed_keypair (Bytes.of_string seed)))
           | Ok _ -> march_bytes_of_string ""
           | Error e -> eval_error "ed25519_seed_keypair: %s" e)
        | _ -> eval_error "ed25519_seed_keypair(seed: Bytes): Bytes"))
  ; ("ed25519_sign", VBuiltin ("ed25519_sign", function
        | [sk_v; msg_v] ->
          (match march_val_to_raw sk_v, march_val_to_raw msg_v with
           | Ok sk, Ok msg when String.length sk = 64 ->
             march_bytes_of_string (Bytes.to_string
               (March_ed25519.Ed25519.sign (Bytes.of_string msg) (Bytes.of_string sk)))
           | Ok _, Ok _ -> march_bytes_of_string ""
           | Error e, _ | _, Error e -> eval_error "ed25519_sign: %s" e)
        | _ -> eval_error "ed25519_sign(sk: Bytes, msg: Bytes): Bytes"))
  ; ("ed25519_verify", VBuiltin ("ed25519_verify", function
        | [pk_v; msg_v; sig_v] ->
          (match march_val_to_raw pk_v, march_val_to_raw msg_v, march_val_to_raw sig_v with
           | Ok pk, Ok msg, Ok sg ->
             VBool (String.length pk = 32 && String.length sg = 64 &&
                    March_ed25519.Ed25519.verify (Bytes.of_string msg)
                      (Bytes.of_string sg) (Bytes.of_string pk))
           | Error e, _, _ | _, Error e, _ | _, _, Error e -> eval_error "ed25519_verify: %s" e)
        | _ -> eval_error "ed25519_verify(pk: Bytes, msg: Bytes, sig: Bytes): Bool"))
  ; ("x25519", VBuiltin ("x25519", function
        | [k_v; u_v] ->
          (match march_val_to_raw k_v, march_val_to_raw u_v with
           | Ok k, Ok u when String.length k = 32 && String.length u = 32 ->
             let q = Bytes.to_string
                 (March_ed25519.Ed25519.x25519 (Bytes.of_string k) (Bytes.of_string u)) in
             if String.for_all (fun c -> c = '\000') q then march_bytes_of_string ""
             else march_bytes_of_string q
           | Ok _, Ok _ -> march_bytes_of_string ""
           | Error e, _ | _, Error e -> eval_error "x25519: %s" e)
        | _ -> eval_error "x25519(scalar: Bytes, point: Bytes): Bytes"))
    (* ---- ML-KEM-768 / ML-DSA-65 (lib/pqc, the same vendored C the native
       runtime links via runtime/march_pqc.c). Parity with the runtime: a
       wrong-length argument or a rejected key gives EMPTY Bytes (verify:
       false), never an error. ---- *)
  ; ("mlkem768_keypair", VBuiltin ("mlkem768_keypair", function
        | [seed_v] ->
          (match march_val_to_raw seed_v with
           | Ok seed ->
             march_bytes_of_string
               (Option.value ~default:"" (March_pqc.Pqc.mlkem768_keypair seed))
           | Error e -> eval_error "mlkem768_keypair: %s" e)
        | _ -> eval_error "mlkem768_keypair(seed: Bytes): Bytes"))
  ; ("mlkem768_encaps", VBuiltin ("mlkem768_encaps", function
        | [pk_v; coins_v] ->
          (match march_val_to_raw pk_v, march_val_to_raw coins_v with
           | Ok pk, Ok coins ->
             march_bytes_of_string
               (Option.value ~default:"" (March_pqc.Pqc.mlkem768_encaps pk coins))
           | Error e, _ | _, Error e -> eval_error "mlkem768_encaps: %s" e)
        | _ -> eval_error "mlkem768_encaps(pk: Bytes, coins: Bytes): Bytes"))
  ; ("mlkem768_decaps", VBuiltin ("mlkem768_decaps", function
        | [sk_v; ct_v] ->
          (match march_val_to_raw sk_v, march_val_to_raw ct_v with
           | Ok sk, Ok ct ->
             march_bytes_of_string
               (Option.value ~default:"" (March_pqc.Pqc.mlkem768_decaps sk ct))
           | Error e, _ | _, Error e -> eval_error "mlkem768_decaps: %s" e)
        | _ -> eval_error "mlkem768_decaps(sk: Bytes, ct: Bytes): Bytes"))
  ; ("mldsa65_keypair", VBuiltin ("mldsa65_keypair", function
        | [seed_v] ->
          (match march_val_to_raw seed_v with
           | Ok seed ->
             march_bytes_of_string
               (Option.value ~default:"" (March_pqc.Pqc.mldsa65_keypair seed))
           | Error e -> eval_error "mldsa65_keypair: %s" e)
        | _ -> eval_error "mldsa65_keypair(seed: Bytes): Bytes"))
  ; ("mldsa65_sign", VBuiltin ("mldsa65_sign", function
        | [sk_v; msg_v; rnd_v] ->
          (match march_val_to_raw sk_v, march_val_to_raw msg_v, march_val_to_raw rnd_v with
           | Ok sk, Ok msg, Ok rnd ->
             march_bytes_of_string
               (Option.value ~default:"" (March_pqc.Pqc.mldsa65_sign sk msg rnd))
           | Error e, _, _ | _, Error e, _ | _, _, Error e -> eval_error "mldsa65_sign: %s" e)
        | _ -> eval_error "mldsa65_sign(sk: Bytes, msg: Bytes, rnd: Bytes): Bytes"))
  ; ("mldsa65_verify", VBuiltin ("mldsa65_verify", function
        | [pk_v; msg_v; sig_v] ->
          (match march_val_to_raw pk_v, march_val_to_raw msg_v, march_val_to_raw sig_v with
           | Ok pk, Ok msg, Ok sg -> VBool (March_pqc.Pqc.mldsa65_verify pk msg sg)
           | Error e, _, _ | _, Error e, _ | _, _, Error e -> eval_error "mldsa65_verify: %s" e)
        | _ -> eval_error "mldsa65_verify(pk: Bytes, msg: Bytes, sig: Bytes): Bool"))
    (* ---- PBKDF2-HMAC-SHA256: returns Ok(Bytes) | Err(String) ---- *)
  ; ("pbkdf2_sha256", VBuiltin ("pbkdf2_sha256", function
        | [_; _; VInt iters; VInt dklen]
          when dklen <= 0 || dklen > 1024 || iters <= 0 ->
          (* Same bounds and message as march_pbkdf2_sha256 in
             runtime/march_extras.c, so both backends return the same Err. *)
          VCon ("Err", [VString "pbkdf2_sha256: invalid parameters"])
        | [pwd_v; salt_v; VInt iters; VInt dklen] ->
          (match march_val_to_raw pwd_v, march_val_to_raw salt_v with
           | Ok password, Ok salt ->
             let raw = pbkdf2_hmac_sha256 ~password ~salt ~iterations:iters ~dklen in
             VCon ("Ok", [march_bytes_of_string raw])
           | Error e, _ | _, Error e -> eval_error "pbkdf2_sha256: %s" e)
        | _ -> eval_error "pbkdf2_sha256(password: String, salt: String | Bytes, iterations: Int, dklen: Int): Ok(Bytes)"))
    (* ---- Base64 encode: Bytes -> String ---- *)
  ; ("base64_encode", VBuiltin ("base64_encode", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> VString (base64_encode s)
           | Error e -> eval_error "base64_encode: %s" e)
        | _ -> eval_error "base64_encode(s: Bytes): String"))
    (* ---- Base64 decode: String -> Ok(Bytes) | Err(String) ---- *)
  ; ("base64_decode", VBuiltin ("base64_decode", function
        | [VString s] ->
          (match base64_decode s with
           | Ok raw -> VCon ("Ok", [march_bytes_of_string raw])
           | Error e -> VCon ("Err", [VString e]))
        | _ -> eval_error "base64_decode(s: String): Ok(Bytes) | Err(String)"))
    (* ---- random_bytes(n): generate n cryptographically random bytes
       by reading from the OS CSPRNG (/dev/urandom on Unix).  This is
       the source the Crypto module documents as suitable for keys,
       nonces, salts, and tokens — it MUST NOT be the Random.int PRNG
       (which is fast but predictable). *)
  ; ("random_bytes", VBuiltin ("random_bytes", function
        | [VInt n] ->
          if n < 0 then eval_error "random_bytes: negative length %d" n
          else
            let buf = Bytes.create n in
            (if n > 0 then
              try
                let ic = open_in_bin "/dev/urandom" in
                Fun.protect ~finally:(fun () -> close_in_noerr ic)
                  (fun () -> really_input ic buf 0 n)
              with Sys_error msg ->
                eval_error "random_bytes: cannot read /dev/urandom: %s" msg);
            march_bytes_of_string (Bytes.to_string buf)
        | _ -> eval_error "random_bytes(n: Int): Bytes"))
    (* ---- random_int(lo, hi): uniform in [lo, hi], self-seeded once.
       Backs Random.int (not for secrets: use random_bytes).  hi < lo
       returns lo, as the native march_random_int does. *)
  ; ("random_int", VBuiltin ("random_int", function
        | [VInt lo; VInt hi] ->
          let st = Lazy.force random_int_state in
          if hi <= lo then VInt lo
          else
            let span = hi - lo in
            if span > 0 && span < max_int then
              VInt (lo + Random.State.full_int st (span + 1))
            else
              (* The span overflowed: draw whole Ints until one lands. *)
              let rec draw () =
                let x = Int64.to_int (Random.State.bits64 st) in
                if x >= lo && x <= hi then x else draw () in
              VInt (draw ())
        | _ -> eval_error "random_int(lo: Int, hi: Int): Int"))
    (* ---- Bytes <-> NativeU8Arr bridge: an O(n) copy each way (the two
       layouts cannot be aliased — see runtime/march_extras.c). High bytes
       (0x80-0xFF) must land as 128-255, i.e. zero-extended, never negative. *)
  ; ("bytes_to_u8_arr", VBuiltin ("bytes_to_u8_arr", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> VNativeU8Arr (Array.init (String.length s)
                       (fun i -> Char.code s.[i]))
           | Error e -> eval_error "bytes_to_u8_arr: %s" e)
        | _ -> eval_error "bytes_to_u8_arr(b: Bytes): NativeU8Arr"))
  ; ("bytes_from_list", VBuiltin ("bytes_from_list", function
        (* Bytes.from_list: one pass, a panic naming Bytes.from_list on a value
           outside 0..255, the same message as march_bytes_from_list. *)
        | [lst] ->
          let buf = Buffer.create 64 in
          let rec go = function
            | VCon ("Nil", []) -> ()
            | VCon ("Cons", [VInt v; t]) ->
              if v < 0 || v > 255 then
                eval_error "panic: Bytes.from_list: %d is not a byte (0..255)" v;
              Buffer.add_char buf (Char.chr v); go t
            | v -> eval_error "bytes_from_list: expected List(Int), got %s" (value_to_string v)
          in
          go lst;
          march_bytes_of_string (Buffer.contents buf)
        | _ -> eval_error "bytes_from_list(xs: List(Int)): Bytes"))
  ; ("u8_arr_to_bytes", VBuiltin ("u8_arr_to_bytes", function
        | [VNativeU8Arr a] ->
          let buf = Bytes.create (Array.length a) in
          Array.iteri (fun i v -> Bytes.set buf i (Char.chr (v land 0xff))) a;
          march_bytes_of_string (Bytes.to_string buf)
        | _ -> eval_error "u8_arr_to_bytes(a: NativeU8Arr): Bytes"))
    (* ---- stdlib_* aliases: allow Crypto module to call builtins without shadowing ---- *)
  ; ("stdlib_sha256", VBuiltin ("stdlib_sha256", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> VString (Digestif.SHA256.(to_hex (digest_string s)))
           | Error e -> eval_error "stdlib_sha256: %s" e)
        | _ -> eval_error "stdlib_sha256(s: String | Bytes): String"))
  ; ("stdlib_sha512", VBuiltin ("stdlib_sha512", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> VString (Digestif.SHA512.(to_hex (digest_string s)))
           | Error e -> eval_error "stdlib_sha512: %s" e)
        | _ -> eval_error "stdlib_sha512(s: String | Bytes): String"))
  ; ("stdlib_random_bytes", VBuiltin ("stdlib_random_bytes", function
        | [VInt n] ->
          if n < 0 then eval_error "stdlib_random_bytes: negative length %d" n
          else
            let buf = Bytes.create n in
            (if n > 0 then
              try
                let ic = open_in_bin "/dev/urandom" in
                Fun.protect ~finally:(fun () -> close_in_noerr ic)
                  (fun () -> really_input ic buf 0 n)
              with Sys_error msg ->
                eval_error "stdlib_random_bytes: cannot read /dev/urandom: %s" msg);
            march_bytes_of_string (Bytes.to_string buf)
        | _ -> eval_error "stdlib_random_bytes(n: Int): Bytes"))
  ; ("stdlib_base64_encode", VBuiltin ("stdlib_base64_encode", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s -> VString (base64_encode s)
           | Error e -> eval_error "stdlib_base64_encode: %s" e)
        | _ -> eval_error "stdlib_base64_encode(s: Bytes): String"))
  ; ("stdlib_base64_decode", VBuiltin ("stdlib_base64_decode", function
        | [VString s] ->
          (match base64_decode s with
           | Ok raw -> VCon ("Ok", [march_bytes_of_string raw])
           | Error e -> VCon ("Err", [VString e]))
        | _ -> eval_error "stdlib_base64_decode(s: String): Ok(Bytes) | Err(String)"))
    (* ── Compression builtins ─────────────────────────────────────────────── *
     * Each C stub raises Failure(msg) on error, returns string on success.
     * We catch Failure and convert to Ok(Bytes) | Err(String) for March.
     * ──────────────────────────────────────────────────────────────────── *)
  ; ("stdlib_gzip_encode", VBuiltin ("stdlib_gzip_encode", function
        | [v; VInt lvl] ->
          (match march_val_to_raw v with
           | Ok s ->
             (try VCon ("Ok", [march_bytes_of_string (caml_march_gzip_encode s lvl)])
              with Failure msg -> VCon ("Err", [VString msg]))
           | Error e -> eval_error "stdlib_gzip_encode: %s" e)
        | _ -> eval_error "stdlib_gzip_encode(data: Bytes, level: Int): Ok(Bytes) | Err(String)"))
  ; ("stdlib_gzip_decode", VBuiltin ("stdlib_gzip_decode", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s ->
             (try VCon ("Ok", [march_bytes_of_string (caml_march_gzip_decode s)])
              with Failure msg -> VCon ("Err", [VString msg]))
           | Error e -> eval_error "stdlib_gzip_decode: %s" e)
        | _ -> eval_error "stdlib_gzip_decode(data: Bytes): Ok(Bytes) | Err(String)"))
  ; ("stdlib_deflate_encode", VBuiltin ("stdlib_deflate_encode", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s ->
             (try VCon ("Ok", [march_bytes_of_string (caml_march_deflate_encode s)])
              with Failure msg -> VCon ("Err", [VString msg]))
           | Error e -> eval_error "stdlib_deflate_encode: %s" e)
        | _ -> eval_error "stdlib_deflate_encode(data: Bytes): Ok(Bytes) | Err(String)"))
  ; ("stdlib_deflate_decode", VBuiltin ("stdlib_deflate_decode", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s ->
             (try VCon ("Ok", [march_bytes_of_string (caml_march_deflate_decode s)])
              with Failure msg -> VCon ("Err", [VString msg]))
           | Error e -> eval_error "stdlib_deflate_decode: %s" e)
        | _ -> eval_error "stdlib_deflate_decode(data: Bytes): Ok(Bytes) | Err(String)"))
  ; ("stdlib_zstd_encode", VBuiltin ("stdlib_zstd_encode", function
        | [v; VInt lvl] ->
          (match march_val_to_raw v with
           | Ok s ->
             (try VCon ("Ok", [march_bytes_of_string (caml_march_zstd_encode s lvl)])
              with Failure msg -> VCon ("Err", [VString msg]))
           | Error e -> eval_error "stdlib_zstd_encode: %s" e)
        | _ -> eval_error "stdlib_zstd_encode(data: Bytes, level: Int): Ok(Bytes) | Err(String)"))
  ; ("stdlib_zstd_decode", VBuiltin ("stdlib_zstd_decode", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s ->
             (try VCon ("Ok", [march_bytes_of_string (caml_march_zstd_decode s)])
              with Failure msg -> VCon ("Err", [VString msg]))
           | Error e -> eval_error "stdlib_zstd_decode: %s" e)
        | _ -> eval_error "stdlib_zstd_decode(data: Bytes): Ok(Bytes) | Err(String)"))
  ; ("stdlib_brotli_encode", VBuiltin ("stdlib_brotli_encode", function
        | [v; VInt mode; VInt quality] ->
          (match march_val_to_raw v with
           | Ok s ->
             (try VCon ("Ok", [march_bytes_of_string (caml_march_brotli_encode s mode quality)])
              with Failure msg -> VCon ("Err", [VString msg]))
           | Error e -> eval_error "stdlib_brotli_encode: %s" e)
        | _ -> eval_error "stdlib_brotli_encode(data: Bytes, mode: Int, quality: Int): Ok(Bytes) | Err(String)"))
  ; ("stdlib_brotli_decode", VBuiltin ("stdlib_brotli_decode", function
        | [v] ->
          (match march_val_to_raw v with
           | Ok s ->
             (try VCon ("Ok", [march_bytes_of_string (caml_march_brotli_decode s)])
              with Failure msg -> VCon ("Err", [VString msg]))
           | Error e -> eval_error "stdlib_brotli_decode: %s" e)
        | _ -> eval_error "stdlib_brotli_decode(data: Bytes): Ok(Bytes) | Err(String)"))
    (* ---- uuid_v4(): generate a random UUID v4 string ---- *)
  ; ("uuid_v4", VBuiltin ("uuid_v4", function
        | [] ->
          let buf = Bytes.create 16 in
          (try
            let ic = open_in_bin "/dev/urandom" in
            Fun.protect ~finally:(fun () -> close_in_noerr ic)
              (fun () -> really_input ic buf 0 16)
          with Sys_error msg ->
            eval_error "uuid_v4: cannot read /dev/urandom: %s" msg);
          (* Set version 4: high nibble of byte 6 = 0x4 *)
          Bytes.set buf 6 (Char.chr ((Char.code (Bytes.get buf 6) land 0x0f) lor 0x40));
          (* Set variant bits: top 2 bits of byte 8 = 0b10 *)
          Bytes.set buf 8 (Char.chr ((Char.code (Bytes.get buf 8) land 0x3f) lor 0x80));
          let hex b = Printf.sprintf "%02x" (Char.code b) in
          let s = String.concat "" (List.init 16 (fun i -> hex (Bytes.get buf i))) in
          (* xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx *)
          VString (String.sub s 0 8 ^ "-" ^ String.sub s 8 4 ^ "-"
                   ^ String.sub s 12 4 ^ "-" ^ String.sub s 16 4 ^ "-"
                   ^ String.sub s 20 12)
        | _ -> eval_error "uuid_v4: no arguments expected"))

    (* ---- uuid_v7(): generate a time-ordered UUID v7 string (RFC 9562) ----
       Layout (128 bits total):
         bits   0–47  : unix_ts_ms          (48 bits, big-endian)
         bits  48–51  : version = 0b0111     (4 bits)
         bits  52–63  : rand_a              (12 bits)
         bits  64–65  : variant = 0b10      (2 bits)
         bits  66–127 : rand_b              (62 bits)
       Random bytes come from /dev/urandom (matches random_bytes/v4 policy
       pending a future switch of uuid_v4 to CSPRNG).  Uses the current
       system time in milliseconds via Unix.gettimeofday (). *)
  ; ("uuid_v7", VBuiltin ("uuid_v7", function
        | args when args = [] || args = [VUnit] ->
          let ms =
            (* 48 bits is plenty: 2^48 ms ≈ 8925 years past epoch *)
            Int64.of_float (Unix.gettimeofday () *. 1000.0)
          in
          let ts_byte i =
            (* Big-endian: byte 0 is the most significant byte of ms *)
            let shift = (5 - i) * 8 in
            Int64.to_int
              (Int64.logand (Int64.shift_right_logical ms shift) 0xFFL)
          in
          let buf = Bytes.create 16 in
          (* Timestamp bytes 0..5 *)
          for i = 0 to 5 do Bytes.set buf i (Char.chr (ts_byte i)) done;
          (* Fill bytes 6..15 with CSPRNG *)
          (try
            let ic = open_in_bin "/dev/urandom" in
            Fun.protect ~finally:(fun () -> close_in_noerr ic)
              (fun () -> really_input ic buf 6 10)
          with Sys_error msg ->
            eval_error "uuid_v7: cannot read /dev/urandom: %s" msg);
          (* Set version 7: high nibble of byte 6 = 0x7 *)
          Bytes.set buf 6
            (Char.chr ((Char.code (Bytes.get buf 6) land 0x0f) lor 0x70));
          (* Set variant bits: top 2 bits of byte 8 = 0b10 *)
          Bytes.set buf 8
            (Char.chr ((Char.code (Bytes.get buf 8) land 0x3f) lor 0x80));
          let hex b = Printf.sprintf "%02x" (Char.code b) in
          let s = String.concat "" (List.init 16 (fun i -> hex (Bytes.get buf i))) in
          VString (String.sub s 0 8 ^ "-" ^ String.sub s 8 4 ^ "-"
                   ^ String.sub s 12 4 ^ "-" ^ String.sub s 16 4 ^ "-"
                   ^ String.sub s 20 12)
        | _ -> eval_error "uuid_v7: no arguments expected"))

    (* ---- uuid_v7_at(unix_ms: Int): UUID v7 at a specific timestamp ----
       Useful for backfilling old records with time-sorted UUIDs, and for
       deterministic tests that want to pin the timestamp portion. *)
  ; ("uuid_v7_at", VBuiltin ("uuid_v7_at", function
        | [VInt unix_ms] ->
          if unix_ms < 0 then
            eval_error "uuid_v7_at: negative timestamp %d" unix_ms
          else begin
            let ms = Int64.of_int unix_ms in
            let ts_byte i =
              let shift = (5 - i) * 8 in
              Int64.to_int
                (Int64.logand (Int64.shift_right_logical ms shift) 0xFFL)
            in
            let buf = Bytes.create 16 in
            for i = 0 to 5 do Bytes.set buf i (Char.chr (ts_byte i)) done;
            (try
              let ic = open_in_bin "/dev/urandom" in
              Fun.protect ~finally:(fun () -> close_in_noerr ic)
                (fun () -> really_input ic buf 6 10)
            with Sys_error msg ->
              eval_error "uuid_v7_at: cannot read /dev/urandom: %s" msg);
            Bytes.set buf 6
              (Char.chr ((Char.code (Bytes.get buf 6) land 0x0f) lor 0x70));
            Bytes.set buf 8
              (Char.chr ((Char.code (Bytes.get buf 8) land 0x3f) lor 0x80));
            let hex b = Printf.sprintf "%02x" (Char.code b) in
            let s = String.concat "" (List.init 16 (fun i -> hex (Bytes.get buf i))) in
            VString (String.sub s 0 8 ^ "-" ^ String.sub s 8 4 ^ "-"
                     ^ String.sub s 12 4 ^ "-" ^ String.sub s 16 4 ^ "-"
                     ^ String.sub s 20 12)
          end
        | _ -> eval_error "uuid_v7_at(unix_ms: Int): UUID v7 at a fixed ms timestamp"))

    (* ---- unix_time_ms(): Int milliseconds since Unix epoch ---- *)
  ; ("unix_time_ms", VBuiltin ("unix_time_ms", function
        | args when args = [] || args = [VUnit] ->
          VInt (int_of_float (Unix.gettimeofday () *. 1000.0))
        | _ -> eval_error "unix_time_ms: takes no arguments"))
    (* ---- ocap phase 1 capability check point (runtime/march_extras.c has the
       compiled twin; the rule must match it exactly) ---- *)
  ; ("cap_check_raw", VBuiltin ("cap_check_raw", function
        | [VString _kind; VString _target] ->
          (match !Eval_prim.capture_oracle with
           | Some o ->
             let rec texts = function
               | VCon ("Cons", [ VCon (_, [ _; VString text; _ ]); rest ]) -> text :: texts rest
               | _ -> []
             in
             o.co_op _kind _target (texts (cap_layers_now ()))
           | None -> ());
          (* 0: nothing is in force (empty launch, empty slot);
             1: Authority.check walks the layers. *)
          VInt (if cap_is_empty (cap_layers_now ()) then 0 else 1)
        | _ -> eval_error "cap_check_raw: expected (String, String)"))
  ; ("gpu_dispatch_check_raw", VBuiltin ("gpu_dispatch_check_raw", function
        | [] | [VUnit] -> VInt (if cap_is_empty (cap_layers_now ()) then 0 else 1)
        | _ -> eval_error "gpu_dispatch_check_raw: takes no arguments"))
  ; ("gpu_readback_check_raw", VBuiltin ("gpu_readback_check_raw", function
        | [] | [VUnit] -> VInt (if cap_is_empty (cap_layers_now ()) then 0 else 1)
        | _ -> eval_error "gpu_readback_check_raw: takes no arguments"))
  ; ("cap_layers", VBuiltin ("cap_layers", function
        | args when args = [] || args = [VUnit] -> cap_layers_now ()
        | _ -> eval_error "cap_layers: takes no arguments"))
  ; ("cap_set_launch", VBuiltin ("cap_set_launch", function
        | [l] ->
          (match !cap_launch with
           | Some _ -> eval_error "panic: cap_set_launch: the launch authority is already set"
           | None -> cap_launch := Some l; VUnit)
        | _ -> eval_error "cap_set_launch: expected one List(Authority.Layer)"))
  ; ("cap_save", VBuiltin ("cap_save", function
        | args when args = [] || args = [VUnit] -> !cap_slot
        | _ -> eval_error "cap_save: takes no arguments"))
  ; ("cap_restore", VBuiltin ("cap_restore", function
        | [r] -> cap_slot := r; VUnit
        | _ -> eval_error "cap_restore: expected one CapAuthRef"))
  ; ("cap_push", VBuiltin ("cap_push", function
        | [l] ->
          let old = !cap_slot in
          cap_slot := VCon ("Cons", [l; cap_layers_now ()]);
          old
        | _ -> eval_error "cap_push: expected one Authority.Layer"))
  ; ("cap_enter", VBuiltin ("cap_enter", function
        | [r] -> let old = !cap_slot in cap_slot := r; old
        | _ -> eval_error "cap_enter: expected one CapAuthRef"))
  ; ("cap_grant_text", VBuiltin ("cap_grant_text", function
        | args when args = [] || args = [VUnit] -> VString (Lazy.force cap_grant_text)
        | _ -> eval_error "cap_grant_text: takes no arguments"))
  (* ocap phase 7: the mock registry (runtime/march_runtime.c's twin). *)
  ; ("mock_register", VBuiltin ("mock_register", function
        | [h] -> VInt (mock_register h)
        | _ -> eval_error "mock_register: expected one argument"))
  ; ("mock_lookup", VBuiltin ("mock_lookup", function
        | [VInt id] -> mock_lookup id
        | _ -> eval_error "mock_lookup: expected an Int"))
  ; ("cap_cwd", VBuiltin ("cap_cwd", function
        (* "" when the directory cannot be read (every backend agrees):
           Authority then refuses a relative path target. *)
        | args when args = [] || args = [VUnit] ->
          VString (try Sys.getcwd () with Sys_error _ -> "")
        | _ -> eval_error "cap_cwd: takes no arguments"))
  ; ("cap_realpath", VBuiltin ("cap_realpath", function
        (* Authority's path canonicalisation (the walk of canon in
           runtime/march_authority.c, which every backend repeats): `.`
           dropped, `..` drops the last resolved component, a symbolic link
           replaced by its target, and from the first component that does
           not exist the rest folded lexically; "" after 40 links.  With no
           filesystem (the browser REPL's js_of_ocaml, whose Unix.lstat
           raises Failure) the walk is lexical, like the JS runtime's. *)
        | [VString p] ->
          let rec walk q res links missing =
            match q with
            | [] -> Some res
            | ("" | ".") :: rest -> walk rest res links missing
            | ".." :: rest -> walk rest (match res with [] -> [] | _ :: up -> up) links missing
            | c :: rest ->
              let res' = c :: res in
              if missing then walk rest res' links true
              else
                let path = "/" ^ String.concat "/" (List.rev res') in
                match Unix.lstat path with
                | exception (Unix.Unix_error _ | Failure _) -> walk rest res' links true
                | { Unix.st_kind = Unix.S_LNK; _ } ->
                  if links >= 40 then None
                  else (match Unix.readlink path with
                      | exception (Unix.Unix_error _ | Failure _) -> walk rest res' links true
                      | "" -> walk rest res' links true
                      | t ->
                        let base = if t.[0] = '/' then [] else res in
                        walk (String.split_on_char '/' t @ rest) base (links + 1) false)
                | _ -> walk rest res' links false
          in
          VString (match walk (String.split_on_char '/' p) [] 0 false with
              | None -> ""
              | Some res -> "/" ^ String.concat "/" (List.rev res))
        | _ -> eval_error "cap_realpath: expected a String"))
  ; ("cap_launch_fail", VBuiltin ("cap_launch_fail", function
        (* Authority.launch_init's launch error: the text on fd 2, then exit
           status 2.  A grant given as `--grant` (MARCH_GRANT_FROM_FLAG, set
           by the CLI) is named as the flag, as march_cap_launch_fail does. *)
        | [VString text] ->
          flush stdout;
          let var = "march: MARCH_GRANT " in
          let text =
            if Sys.getenv_opt "MARCH_GRANT_FROM_FLAG" <> None
               && String.starts_with ~prefix:var text then
              "march: --grant "
              ^ String.sub text (String.length var) (String.length text - String.length var)
            else text in
          prerr_string text; flush stderr;
          exit 2
        | _ -> eval_error "cap_launch_fail: expected String"))
  ; ("tcp_recv_http", VBuiltin ("tcp_recv_http", function
        | [VInt fd; VInt max_bytes] ->
          (* Read an HTTP response on a keep-alive connection:
             1. Read headers byte-by-byte until \r\n\r\n
             2. Parse Content-Length (or read until close if absent)
             3. Read exactly Content-Length bytes of body *)
          let sock = (Obj.magic fd : Unix.file_descr) in
          let hdr_buf = Buffer.create 1024 in
          let one = Bytes.create 1 in
          let found_end = ref false in
          (try
            while not !found_end do
              let n = Unix.recv sock one 0 1 [] in
              if n = 0 then (found_end := true)  (* connection closed *)
              else begin
                Buffer.add_subbytes hdr_buf one 0 1;
                let len = Buffer.length hdr_buf in
                if len >= 4 then begin
                  let s = Buffer.contents hdr_buf in
                  if s.[len-4] = '\r' && s.[len-3] = '\n'
                     && s.[len-2] = '\r' && s.[len-1] = '\n' then
                    found_end := true
                end
              end
            done
          with Unix.Unix_error (err, _, _) ->
            ignore err  (* treat as end-of-headers *));
          let headers_str = Buffer.contents hdr_buf in
          (* Parse Content-Length from headers *)
          let content_length = ref (-1) in
          let chunked = ref false in
          let lines = String.split_on_char '\n' headers_str in
          List.iter (fun line ->
            let t = String.trim (String.lowercase_ascii line) in
            if String.length t > 16
               && String.sub t 0 16 = "content-length: " then
              (try content_length :=
                 int_of_string (String.trim (String.sub t 16
                   (String.length t - 16)))
               with _ -> ())
            else if String.length t > 19
               && String.sub t 0 19 = "transfer-encoding: " then
              let v = String.trim (String.sub t 19 (String.length t - 19)) in
              if v = "chunked" then chunked := true
          ) lines;
          let body_buf = Buffer.create 4096 in
          if !chunked then begin
            (* Chunked transfer: read chunk-size\r\n, chunk-data\r\n, repeat until 0 *)
            let line_buf = Buffer.create 32 in
            let read_line () =
              Buffer.clear line_buf;
              let stop = ref false in
              (try while not !stop do
                let n = Unix.recv sock one 0 1 [] in
                if n = 0 then stop := true
                else begin
                  let c = Bytes.get one 0 in
                  Buffer.add_char line_buf c;
                  let lb = Buffer.length line_buf in
                  if lb >= 2 then begin
                    let s = Buffer.contents line_buf in
                    if s.[lb-2] = '\r' && s.[lb-1] = '\n' then
                      stop := true
                  end
                end
              done with _ -> ());
              let s = Buffer.contents line_buf in
              if String.length s >= 2
              then String.sub s 0 (String.length s - 2)
              else s
            in
            let done_ = ref false in
            while not !done_ do
              let size_line = read_line () in
              let chunk_size =
                try int_of_string ("0x" ^ String.trim size_line)
                with _ -> 0 in
              if chunk_size = 0 then
                done_ := true
              else begin
                let remaining = ref chunk_size in
                let chunk = Bytes.create (min chunk_size 8192) in
                while !remaining > 0 do
                  let to_read = min (Bytes.length chunk) !remaining in
                  let n = Unix.recv sock chunk 0 to_read [] in
                  if n = 0 then remaining := 0
                  else begin
                    Buffer.add_subbytes body_buf chunk 0 n;
                    remaining := !remaining - n
                  end
                done;
                ignore (read_line ())  (* consume trailing \r\n *)
              end
            done
          end else if !content_length >= 0 then begin
            let remaining = ref (min !content_length max_bytes) in
            let chunk = Bytes.create 4096 in
            while !remaining > 0 do
              let to_read = min 4096 !remaining in
              let n = Unix.recv sock chunk 0 to_read [] in
              if n = 0 then remaining := 0
              else begin
                Buffer.add_subbytes body_buf chunk 0 n;
                remaining := !remaining - n
              end
            done
          end else begin
            (* No Content-Length, not chunked: read until close *)
            let chunk = Bytes.create 4096 in
            let total = ref 0 in
            let stop = ref false in
            while not !stop && !total < max_bytes do
              (try
                let to_read = min 4096 (max_bytes - !total) in
                let n = Unix.recv sock chunk 0 to_read [] in
                if n = 0 then stop := true
                else begin
                  Buffer.add_subbytes body_buf chunk 0 n;
                  total := !total + n
                end
              with _ -> stop := true)
            done
          end;
          (* Return headers ++ body as a single raw string *)
          VCon ("Ok", [VString (headers_str ^ Buffer.contents body_buf)])
        | _ -> eval_error "tcp_recv_http(fd, max_bytes)"))
  ; ("tcp_recv_http_headers", VBuiltin ("tcp_recv_http_headers", function
        | [VInt fd] ->
          (match Http_response_read.headers ~timeout_msg:recv_timeout_msg
                   (Obj.magic fd : Unix.file_descr) with
           | Ok (head, length, chunked) ->
             VCon ("Ok", [VTuple [VString head; VInt length; VBool chunked]])
           | Error m -> VCon ("Err", [VString m]))
        | _ -> eval_error "tcp_recv_http_headers(fd)"))
  ; ("tcp_recv_chunk", VBuiltin ("tcp_recv_chunk", function
        | [VInt fd; VInt max_bytes] ->
          (* Read up to max_bytes from fd. Returns Ok(string) or Ok("")
             on EOF. This is a single non-blocking-style read. *)
          let sock = (Obj.magic fd : Unix.file_descr) in
          let buf = Bytes.create (min max_bytes 8192) in
          (try
            let n = Unix.recv sock buf 0 (Bytes.length buf) [] in
            VCon ("Ok", [VString (Bytes.sub_string buf 0 n)])
          with
          | Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
            (* An SO_RCVTIMEO deadline expired: the same fact
               tcp_recv_chunk_timeout reports, so it gets the same sentinel. *)
            VCon ("Err", [VString recv_timeout_msg])
          | Unix.Unix_error (err, _, _) ->
            VCon ("Err", [VString (Unix.error_message err)]))
        | _ -> eval_error "tcp_recv_chunk(fd, max_bytes)"))
  ; ("tcp_recv_chunk_timeout", VBuiltin ("tcp_recv_chunk_timeout", function
        | [VInt fd; VInt max_bytes; VInt timeout_ms] ->
          (* Read up to max_bytes, waiting at most timeout_ms for the peer to
             send anything.  Mirrors march_tcp_recv_chunk_timeout, INCLUDING the
             recv_timeout_msg spelling — stdlib/socket.march matches that string
             to build RecvTimeout, and it must mean the same thing compiled and
             interpreted. *)
          let sock = (Obj.magic fd : Unix.file_descr) in
          let deadline =
            if timeout_ms > 0 then Some (Unix.gettimeofday () +. float_of_int timeout_ms /. 1000.)
            else None
          in
          (match tcp_wait_readable sock deadline with
           | `Timeout -> VCon ("Err", [VString recv_timeout_msg])
           | `Error e -> VCon ("Err", [VString e])
           | `Ready ->
             let buf = Bytes.create (min max_bytes 8192) in
             (try
               let n = Unix.recv sock buf 0 (Bytes.length buf) [] in
               VCon ("Ok", [VString (Bytes.sub_string buf 0 n)])
             with Unix.Unix_error (err, _, _) ->
               VCon ("Err", [VString (Unix.error_message err)])))
        | _ -> eval_error "tcp_recv_chunk_timeout(fd, max_bytes, timeout_ms)"))
  ; ("tcp_set_recv_timeout", VBuiltin ("tcp_set_recv_timeout", function
        | [VInt fd; VInt timeout_ms] ->
          (* SO_RCVTIMEO: a persistent property of the fd, so later reads fail
             instead of hanging.  timeout_ms <= 0 clears it (POSIX: a zero
             timeval blocks forever). *)
          let sock = (Obj.magic fd : Unix.file_descr) in
          let secs = if timeout_ms > 0 then float_of_int timeout_ms /. 1000. else 0. in
          (try
            Unix.setsockopt_float sock Unix.SO_RCVTIMEO secs;
            VCon ("Ok", [VUnit])
          with Unix.Unix_error (err, _, _) ->
            VCon ("Err", [VString ("setsockopt(SO_RCVTIMEO): " ^ Unix.error_message err)]))
        | _ -> eval_error "tcp_set_recv_timeout(fd, timeout_ms)"))
  ; ("tcp_recv_timeout", VBuiltin ("tcp_recv_timeout", function
        | [VInt fd; VInt max_bytes; VInt timeout_ms] ->
          (* As tcp_recv_chunk_timeout, but an expired deadline is Ok(None)
             rather than an Err carrying a sentinel string.  Shares
             tcp_wait_readable so both spellings agree on what "expired" means,
             interpreted and compiled. *)
          let sock = (Obj.magic fd : Unix.file_descr) in
          let deadline =
            if timeout_ms > 0 then Some (Unix.gettimeofday () +. float_of_int timeout_ms /. 1000.)
            else None
          in
          (match tcp_wait_readable sock deadline with
           | `Timeout -> VCon ("Ok", [VCon ("None", [])])
           | `Error e -> VCon ("Err", [VString e])
           | `Ready ->
             let buf = Bytes.create (min max_bytes 8192) in
             (try
               let n = Unix.recv sock buf 0 (Bytes.length buf) [] in
               VCon ("Ok", [VCon ("Some", [VString (Bytes.sub_string buf 0 n)])])
             with Unix.Unix_error (err, _, _) ->
               VCon ("Err", [VString (Unix.error_message err)])))
        | _ -> eval_error "tcp_recv_timeout(fd, max_bytes, timeout_ms)"))
  ; ("tcp_recv_chunked_frame", VBuiltin ("tcp_recv_chunked_frame", function
        | [VInt fd] ->
          (match Http_response_read.chunked_frame ~timeout_msg:recv_timeout_msg
                   (Obj.magic fd : Unix.file_descr) with
           | Ok data -> VCon ("Ok", [VString data])
           | Error m -> VCon ("Err", [VString m]))
        | _ -> eval_error "tcp_recv_chunked_frame(fd)"))
    (* ---- HTTP serialization builtins ---- *)
  ; ("http_serialize_request", VBuiltin ("http_serialize_request", function
        | [VString meth; VString host; VString path; query_opt; header_list; VString body] ->
          (* Every field is checked before anything is written: a CR, LF,
             space or other control byte in the method, host, path, query or a
             header would otherwise smuggle a second, pipelined request.  The
             C twin is march_http_serialize_request (runtime/march_http.c);
             the two must accept the same inputs and word the error the same
             (test_http_serialize_injection_parity). *)
          let query = match query_opt with
            | VCon ("Some", [VString q]) -> Some q
            | _ -> None
          in
          let rec headers acc = function
            | VCon ("Cons", [VCon ("Header", [VString n; VString v]); rest]) ->
              headers ((n, v) :: acc) rest
            | _ -> List.rev acc
          in
          let headers = headers [] header_list in
          let check =
            let ( >>= ) r f = match r with Ok () -> f () | Error _ as e -> e in
            Http_request_check.check_method meth >>= fun () ->
            Http_request_check.check_host host >>= fun () ->
            Http_request_check.check_target "path" path >>= fun () ->
            (match query with
             | Some q -> Http_request_check.check_target "query" q
             | None -> Ok ()) >>= fun () ->
            List.fold_left (fun acc (n, v) ->
                acc >>= fun () ->
                Http_request_check.check_header_name n >>= fun () ->
                Http_request_check.check_header_value v)
              (Ok ()) headers
          in
          (match check with
           | Error msg -> VCon ("Err", [VString msg])
           | Ok () ->
             let buf = Buffer.create 256 in
             Buffer.add_string buf meth;
             Buffer.add_char buf ' ';
             Buffer.add_string buf path;
             (match query with
              | Some q -> Buffer.add_char buf '?'; Buffer.add_string buf q
              | None -> ());
             Buffer.add_string buf " HTTP/1.1\r\n";
             (* The caller's own Host (its first) replaces [host]; two Host
                lines are an invalid request (RFC 9112 section 3.2). *)
             let is_host (n, _) = String.lowercase_ascii n = "host" in
             Buffer.add_string buf "Host: ";
             Buffer.add_string buf
               (match List.find_opt is_host headers with Some (_, v) -> v | None -> host);
             Buffer.add_string buf "\r\n";
             List.iter (fun (n, v) ->
                 Buffer.add_string buf n;
                 Buffer.add_string buf ": ";
                 Buffer.add_string buf v;
                 Buffer.add_string buf "\r\n")
               (List.filter (fun h -> not (is_host h)) headers);
             if body <> "" then begin
               Buffer.add_string buf "Content-Length: ";
               Buffer.add_string buf (string_of_int (String.length body));
               Buffer.add_string buf "\r\n"
             end;
             Buffer.add_string buf "\r\n";
             Buffer.add_string buf body;
             VCon ("Ok", [VString (Buffer.contents buf)]))
        | _ -> eval_error "http_serialize_request(method, host, path, query_opt, headers, body)"))
  ; ("http_parse_response", VBuiltin ("http_parse_response", function
        | [VString raw] ->
          let header_end =
            let rec find i =
              if i + 3 >= String.length raw then String.length raw
              else if raw.[i] = '\r' && raw.[i+1] = '\n' && raw.[i+2] = '\r' && raw.[i+3] = '\n' then i
              else find (i + 1)
            in find 0
          in
          let header_section = String.sub raw 0 header_end in
          let body =
            if header_end + 4 <= String.length raw then
              String.sub raw (header_end + 4) (String.length raw - header_end - 4)
            else ""
          in
          let lines = String.split_on_char '\n' header_section in
          (match lines with
           | [] -> VCon ("Err", [VString "empty response"])
           | status_line :: rest ->
             let trimmed_status = String.trim status_line in
             let parts = String.split_on_char ' ' trimmed_status in
             (match parts with
              | _ :: code_str :: _ ->
                (try
                   let code = int_of_string code_str in
                   let hdrs = List.filter_map (fun line ->
                     let t = String.trim line in
                     if t = "" then None
                     else match String.index_opt t ':' with
                       | Some i ->
                         let name = String.trim (String.sub t 0 i) in
                         let value = String.trim (String.sub t (i+1) (String.length t - i - 1)) in
                         Some (name, value)
                       | None -> None
                   ) rest in
                   let header_list = List.fold_right (fun (n, v) acc ->
                     VCon ("Cons", [VCon ("Header", [VString n; VString v]); acc])
                   ) hdrs (VCon ("Nil", [])) in
                   VCon ("Ok", [VTuple [VInt code; header_list; VString body]])
                 with _ ->
                   VCon ("Err", [VString ("bad status code: " ^ code_str)]))
              | _ ->
                VCon ("Err", [VString ("bad status line: " ^ (List.hd lines))])))
        | _ -> eval_error "http_parse_response(raw_string)"))

  ; ("http_fetch", VBuiltin ("http_fetch", function
        | [VString meth; VString url; VString header_block; VString body] ->
          (match !http_fetch_hook with
           | None ->
             eval_error "http_fetch unavailable: native builds use the socket transport"
           | Some f ->
             (match f meth url header_block body with
              | Ok raw    -> VCon ("Ok", [VString raw])
              | Error msg -> VCon ("Err", [VString msg])))
        | _ -> eval_error "http_fetch(method, url, header_block, body)"))
  ; ("http_fetch_available", VBuiltin ("http_fetch_available", function
        | [] | [VUnit] ->
          VBool (match !http_fetch_hook with Some _ -> true | None -> false)
        | _ -> eval_error "http_fetch_available()"))

  (* ── HTTP server (interpreter mode: pure-OCaml implementation) ──── *)
  (* Single-threaded, non-blocking, multiplexed event loop — see
     [run_http_event_loop] above.  select()s across the listen socket AND
     every open client connection each iteration (1s timeout so the loop
     can check [shutdown_requested] between iterations, letting Ctrl+C /
     SIGTERM exit cleanly).  No connection's recv/send can ever block
     progress on any other connection: a slow/idle client (e.g. a
     WebSocket client that connects but delays sending its upgrade
     request) simply sits in HCReadingRequest without being served, while
     every other connection continues to make progress.  Mirrors the C
     runtime's g_http_shutdown pattern for shutdown handling. *)
  ; ("http_server_listen", VBuiltin ("http_server_listen", function
      | [VInt port; VInt _max_conns; VInt _idle_timeout; pipeline_fn; _release_fn] ->
        (* _release_fn: the compiled runtime's per-result drop; the interpreter
           is garbage-collected, so it has nothing to release. *)
        let open Unix in
        let server_sock = socket PF_INET SOCK_STREAM 0 in
        setsockopt server_sock SO_REUSEADDR true;
        bind server_sock (ADDR_INET (!http_bind_addr, port));
        listen server_sock 128;
        Printf.eprintf "march: HTTP server listening on port %d\n%!" port;
        (try Eval_prim.with_shutdown_consumer (fun () -> run_http_event_loop server_sock pipeline_fn)
         with
         (* EINTR from accept/select that slipped past inner handlers —
            treat as a clean shutdown rather than re-raising as a fatal error *)
         | Unix_error (EINTR, _, _) ->
           Printf.eprintf "march: Shutting down...\n%!";
           (try close server_sock with _ -> ());
           exit 0
         | exn ->
           (try close server_sock with _ -> ());
           raise exn);
        (try close server_sock with _ -> ());
        VUnit
      | _ -> eval_error "http_server_listen(port, max_conns, idle_timeout, pipeline, release)"))

  (* ── HTTP server: fork-based N-request variant ───────────────────── *)
  (* http_server_spawn_n(port, n, max_conns, idle_timeout, pipeline_fn, release_fn)
     release_fn is ignored here: the interpreter has no RC to drop.
     Forks a child process that handles exactly [n] requests then exits.
     Uses a pipe to signal readiness so the parent doesn't race the client.
     Returns VInt child_pid. *)
  ; ("http_server_spawn_n", VBuiltin ("http_server_spawn_n", function
      | [VInt port; VInt n; VInt _max_conns; VInt _idle_timeout; pipeline_fn; _release] ->
        let open Unix in
        let server_sock = socket PF_INET SOCK_STREAM 0 in
        setsockopt server_sock SO_REUSEADDR true;
        (* A port in use is -1, as in the compiled runtime, not an
           uncaught Unix_error. *)
        let bound =
          (try bind server_sock (ADDR_INET (!http_bind_addr, port));
               listen server_sock 128; true
           with Unix_error _ -> (try close server_sock with _ -> ()); false) in
        if not bound then VInt (-1) else begin
        let (read_fd, write_fd) = pipe () in
        (match fork () with
         | 0 ->
           (* child: signal ready, handle n requests, exit *)
           (try close read_fd with _ -> ());
           (try ignore (write write_fd (Bytes.of_string "\x00") 0 1) with _ -> ());
           (try close write_fd with _ -> ());
           let handled = ref 0 in
           (try
              while !handled < n do
                let (client_sock, _addr) = accept server_sock in
                (try handle_http_connection client_sock pipeline_fn
                 with _ -> ());
                (try close client_sock with _ -> ());
                incr handled
              done
            with _ -> ());
           (try close server_sock with _ -> ());
           _exit 0
         | child_pid ->
           (* parent: wait for ready signal, close server socket, return pid *)
           (try close write_fd with _ -> ());
           (try close server_sock with _ -> ());
           let buf = Bytes.create 1 in
           (try ignore (read read_fd buf 0 1) with _ -> ());
           (try close read_fd with _ -> ());
           VInt child_pid)
        end
      | _ -> eval_error "http_server_spawn_n(port, n, max_conns, idle_timeout, pipeline, release)"))

  (* http_server_wait(pid) — waitpid for the spawned server child *)
  (* http_server_bind_host(host) — later listens bind to this IPv4 address *)
  ; ("http_server_bind_host", VBuiltin ("http_server_bind_host", function
      | [VString host] ->
        let bad () = eval_error "bind_host: not an IPv4 address: %s" host in
        let a = (try Unix.inet_addr_of_string host with Failure _ -> bad ()) in
        if Unix.domain_of_sockaddr (Unix.ADDR_INET (a, 0)) <> Unix.PF_INET then bad ();
        http_bind_addr := a;
        VUnit
      | _ -> eval_error "http_server_bind_host(host)"))
  (* HTTPS is compiled-only: the interpreter's HTTP server (eval_net.ml) has
     no TLS, and a TLS configuration must never quietly serve plain HTTP.
     The plain listener is not implemented here either, so it fails the same
     loud way; the timeouts stay advisory under the interpreter. *)
  ; ("http_server_tls_configure", VBuiltin ("http_server_tls_configure", function
      | [VInt _; VString _; VString _; VInt _; VInt _] ->
        eval_error "HttpServer: HTTPS and plain_listener need a compiled build (march --compile / forge build)"
      | _ -> eval_error "http_server_tls_configure(kind, a, b, poll_secs, wait_for_cert)"))
  ; ("http_server_plain_listener", VBuiltin ("http_server_plain_listener", function
      | [VInt _; _] ->
        eval_error "HttpServer: HTTPS and plain_listener need a compiled build (march --compile / forge build)"
      | _ -> eval_error "http_server_plain_listener(port, pipeline)"))
  ; ("http_server_add_listener", VBuiltin ("http_server_add_listener", function
      | [VInt _; VInt _; VInt _; _] ->
        eval_error "HttpServer: extra listeners need a compiled build (march --compile / forge build)"
      | _ -> eval_error "http_server_add_listener(port, tls, protos, pipeline)"))
  ; ("http_server_set_timeouts", VBuiltin ("http_server_set_timeouts", function
      | [VInt _; VInt _; VInt _] -> VUnit
      | _ -> eval_error "http_server_set_timeouts(handshake_secs, header_secs, progress_secs)"))
  (* The interpreter's dev server keeps no per-request cap (like max_connections). *)
  ; ("http_server_set_max_request", VBuiltin ("http_server_set_max_request", function
      | [VInt _] -> VUnit
      | _ -> eval_error "http_server_set_max_request(bytes)"))
  (* The interpreter's dev server speaks HTTP/1.1 only: an HTTP/2 list is
     refused, as for an Http2 listener.  Packing: 1 = Http1, 2 = Http2,
     4 bits each (stdlib/http_server.march, pack_protocols). *)
  ; ("http_server_set_main_protocols", VBuiltin ("http_server_set_main_protocols", function
      | [VInt n] ->
        let rec has_h2 n = n <> 0 && (n land 0xf = 2 || has_h2 (n lsr 4)) in
        if has_h2 n then
          eval_error "HttpServer: HTTP/2 needs a compiled build (march --compile / forge build)"
        else VUnit
      | _ -> eval_error "http_server_set_main_protocols(protocols)"))
  ; ("http_server_set_http3", VBuiltin ("http_server_set_http3", function
      | [VInt _] ->
        eval_error "HttpServer: HTTP/3 needs a compiled build (march --compile / forge build)"
      | _ -> eval_error "http_server_set_http3(on)"))
  ; ("http_server_reload_tls", VBuiltin ("http_server_reload_tls", function
      | [VInt _; VString _; VString _] ->
        VCon ("Err", [VString "reload_tls: no TLS server is configured"])
      | _ -> eval_error "http_server_reload_tls(kind, a, b)"))
  ; ("http_conn_peer", VBuiltin ("http_conn_peer", function
      | [VHandle c] -> VString c.h_peer
      | _ -> eval_error "http_conn_peer(socket)"))
  (* the interpreter's server speaks HTTP/1.1 in the clear only *)
  ; ("http_conn_is_tls", VBuiltin ("http_conn_is_tls", function
      | [VHandle _] -> VBool false
      | _ -> eval_error "http_conn_is_tls(socket)"))
  ; ("http_conn_version", VBuiltin ("http_conn_version", function
      | [VHandle _] -> VInt 1
      | _ -> eval_error "http_conn_version(socket)"))
  ; ("http_send_early_hints", VBuiltin ("http_send_early_hints", function
      | [sock; headers] -> http_send_early_hints sock headers; VUnit
      | _ -> eval_error "http_send_early_hints(socket, headers)"))
  ; ("http_server_wait", VBuiltin ("http_server_wait", function
      | [VInt pid] ->
        (try ignore (Unix.waitpid [] pid) with _ -> ());
        VUnit
      | _ -> eval_error "http_server_wait(pid)"))

  (* ── CSV parser ─────────────────────────────────────────────────── *)
  ; ("csv_open",     VBuiltin ("csv_open",     csv_open_impl))
  ; ("csv_next_row", VBuiltin ("csv_next_row", csv_next_row_impl))
  ; ("csv_close",    VBuiltin ("csv_close",    csv_close_impl))

  (* ── WebSocket builtins (interpreter mode) ───────────────────────── *)
  (* ws_recv(fd) → WsFrame *)
  ; ("ws_recv", VBuiltin ("ws_recv", function
      | [VInt fd] ->
        let sock = (Obj.magic fd : Unix.file_descr) in
        ws_recv_frame sock
      | _ -> eval_error "ws_recv(fd)"))

  (* ws_send(box, fd, frame) → Unit.  [box] owns the compiled runtime's
     per-socket send queue; the interpreter writes the frame directly. *)
  ; ("ws_send", VBuiltin ("ws_send", function
      | [_box; VInt fd; frame] ->
        let sock = (Obj.magic fd : Unix.file_descr) in
        ws_send_frame sock frame;
        VUnit
      | _ -> eval_error "ws_send(box, fd, frame)"))

  (* ws_send_queued(box, fd, frame) → Bool.  The compiled runtime queues the
     frame and never parks (runtime/march_http.c ws_sendq_t); the
     interpreter's single-threaded server has no queue, so it writes the
     frame now and reports it accepted. *)
  ; ("ws_send_queued", VBuiltin ("ws_send_queued", function
      | [_box; VInt fd; frame] ->
        let sock = (Obj.magic fd : Unix.file_descr) in
        ws_send_frame sock frame;
        VBool true
      | _ -> eval_error "ws_send_queued(box, fd, frame)"))

  (* ws_abort(box, code, reason) → Bool, as runtime/march_http.c
     march_ws_abort: false when the box is closed already; otherwise the box
     is closed (later recv/select/send_* see a closed socket), one
     non-blocking write of Close(code, reason) is tried (the interpreter has
     no send queue to drop), and the socket is shut down so a parked recv
     wakes.  The descriptor itself stays open: the server owns and closes it
     (TCP_BORROWED). *)
  ; ("ws_abort", VBuiltin ("ws_abort", function
      | [VHandle c; VInt code; VString reason] ->
        if c.h_closed then VBool false
        else begin
          c.h_closed <- true;
          (match c.h_raw with
           | VInt fd ->
             let sock = (Obj.magic fd : Unix.file_descr) in
             let code =
               if (code >= 1000 && code <= 1003) || (code >= 1007 && code <= 1014)
                  || (code >= 3000 && code <= 4999) then code else 1011 in
             let reason =
               if String.length reason > 123 then String.sub reason 0 123 else reason in
             (try
                Unix.set_nonblock sock;
                ws_send_frame sock (VCon ("Close", [VInt code; VString reason]))
              with _ -> ());
             (try Unix.shutdown sock Unix.SHUTDOWN_ALL with _ -> ())
           | _ -> ());
          VBool true
        end
      | [_; VInt _; VString _] -> eval_error "march: ws_abort: not a handle box"
      | _ -> eval_error "ws_abort(box, code, reason)"))

  (* ws_select(fd, _actor_fd, timeout_ms) → SelectResult *)
  (* Simplified: just does a recv with a timeout then returns WsData or Timeout *)
  ; ("ws_select", VBuiltin ("ws_select", function
      | [VInt fd; _actor_fd; VInt timeout_ms] ->
        let sock = (Obj.magic fd : Unix.file_descr) in
        if timeout_ms > 0 then begin
          let timeout_f = float_of_int timeout_ms /. 1000.0 in
          let (r, _, _) = Unix.select [sock] [] [] timeout_f in
          if r = [] then VCon ("Timeout", [])
          else VCon ("WsData", [ws_recv_frame sock])
        end else
          VCon ("WsData", [ws_recv_frame sock])
      | _ -> eval_error "ws_select(fd, actor_fd, timeout_ms)"))

  (* ---- TLS builtins ----
   *
   * In the interpreter these are stubs that return dummy handles so that
   * unit tests for the March Tls module can exercise the wrapping logic
   * without requiring an OpenSSL-linked OCaml runtime.
   * Real TLS runs via march_tls.c in the compiled native binary.
   *)

  (* tls_client_ctx(ca_file, alpn_list, min_ver, verify_peer) → Ok(Int)|Err(String) *)
  ; ("tls_client_ctx", VBuiltin ("tls_client_ctx", function
        | [_ca; _alpn; _ver; _vp] ->
          (* Return a stub handle of 1; tests verify wrapping, not real TLS *)
          VCon ("Ok", [VInt 1])
        | _ -> eval_error "tls_client_ctx(ca_file, alpn_list, min_ver, verify_peer)"))

  (* tls_server_ctx(cert, key, ca, alpn, min_ver) → Ok(Int)|Err(String) *)
  ; ("tls_server_ctx", VBuiltin ("tls_server_ctx", function
        | [VString cert; _key; _ca; _alpn; _ver] ->
          if cert = "" then
            VCon ("Err", [VString "server_ctx: cert_file is required"])
          else
            VCon ("Ok", [VInt 2])
        | _ -> eval_error "tls_server_ctx(cert, key, ca, alpn, min_ver)"))

  (* tls_connect(fd, ctx_handle, hostname) → Ok(Int)|Err(String) *)
  ; ("tls_connect", VBuiltin ("tls_connect", function
        | [VInt _fd; VInt _ctx; VString _host] ->
          VCon ("Ok", [VInt 3])
        | _ -> eval_error "tls_connect(fd, ctx_handle, hostname)"))

  (* tls_accept(fd, ctx_handle) → Ok(Int)|Err(String) *)
  ; ("tls_accept", VBuiltin ("tls_accept", function
        | [VInt _fd; VInt _ctx] ->
          VCon ("Ok", [VInt 4])
        | _ -> eval_error "tls_accept(fd, ctx_handle)"))

  (* tls_read(ssl_handle, max_bytes) → Ok(String)|Err(String) *)
  ; ("tls_read", VBuiltin ("tls_read", function
        | [VInt _ssl; VInt _max] ->
          VCon ("Ok", [VString ""])
        | _ -> eval_error "tls_read(ssl_handle, max_bytes)"))

  (* tls_read_timeout(ssl_handle, max_bytes, timeout_ms)
       → Ok(Option(String))|Err(String).  There is no real TLS in the
       interpreter, so this mirrors the tls_read stub above. *)
  ; ("tls_read_timeout", VBuiltin ("tls_read_timeout", function
        | [VInt _ssl; VInt _max; VInt _timeout] ->
          VCon ("Ok", [VCon ("Some", [VString ""])])
        | _ -> eval_error "tls_read_timeout(ssl_handle, max_bytes, timeout_ms)"))

  (* tls_write(ssl_handle, data) → Ok(Int)|Err(String) *)
  ; ("tls_write", VBuiltin ("tls_write", function
        | [VInt _ssl; VString data] ->
          VCon ("Ok", [VInt (String.length data)])
        | _ -> eval_error "tls_write(ssl_handle, data)"))

  (* tls_close(ssl_handle) → Unit *)
  ; ("tls_close", VBuiltin ("tls_close", function
        | [VInt _ssl] -> VUnit
        | _ -> eval_error "tls_close(ssl_handle)"))

  (* tls_ctx_free(ctx_handle) → Unit *)
  ; ("tls_ctx_free", VBuiltin ("tls_ctx_free", function
        | [VInt _ctx] -> VUnit
        | _ -> eval_error "tls_ctx_free(ctx_handle)"))

  (* tls_negotiated_alpn(ssl_handle) → Option(String) *)
  ; ("tls_negotiated_alpn", VBuiltin ("tls_negotiated_alpn", function
        | [VInt _ssl] -> VCon ("None", [])
        | _ -> eval_error "tls_negotiated_alpn(ssl_handle)"))

  (* tls_peer_cn(ssl_handle) → Option(String) *)
  ; ("tls_peer_cn", VBuiltin ("tls_peer_cn", function
        | [VInt _ssl] -> VCon ("None", [])
        | _ -> eval_error "tls_peer_cn(ssl_handle)"))

  (* tls_ctx_set_groups(ctx_handle, groups) → Ok(Int)|Err(String);
     tls_negotiated_group(ssl_handle) → Option(String);
     tls_pq_available() → Bool.  No real TLS in the interpreter: the
     context stub accepts any list, no handshake ever agreed a group, and
     there is no OpenSSL to offer the post-quantum group. *)
  ; ("tls_ctx_set_groups", VBuiltin ("tls_ctx_set_groups", function
        | [VInt _ctx; VString g] ->
          if g = "" then VCon ("Err", [VString "set_groups: empty group list"])
          else VCon ("Ok", [VInt 0])
        | _ -> eval_error "tls_ctx_set_groups(ctx_handle, groups)"))
  ; ("tls_negotiated_group", VBuiltin ("tls_negotiated_group", function
        | [VInt _ssl] -> VCon ("None", [])
        | _ -> eval_error "tls_negotiated_group(ssl_handle)"))
  ; ("tls_pq_available", VBuiltin ("tls_pq_available", function
        | args when args = [] || args = [VUnit] -> VBool false
        | _ -> eval_error "tls_pq_available: takes no arguments"))

  (* ---- Option combinators ---- *)
  ; ("Option.map", VBuiltin ("Option.map", function
        | [VCon ("Some", [v]); f] -> VCon ("Some", [!apply_hook f [v]])
        | [VCon ("None", []); _]  -> VCon ("None", [])
        | _ -> eval_error "Option.map: expected (Option, fn)"))
  ; ("Option.flat_map", VBuiltin ("Option.flat_map", function
        | [VCon ("Some", [v]); f] -> !apply_hook f [v]
        | [VCon ("None", []); _]  -> VCon ("None", [])
        | _ -> eval_error "Option.flat_map: expected (Option, fn)"))
  ; ("Option.unwrap", VBuiltin ("Option.unwrap", function
        | [VCon ("Some", [v])] -> v
        | [VCon ("None", [])]  -> eval_error "Option.unwrap: called on None"
        | _ -> eval_error "Option.unwrap: expected Option"))
  ; ("Option.unwrap_or", VBuiltin ("Option.unwrap_or", function
        | [VCon ("Some", [v]); _]       -> v
        | [VCon ("None", []); default]  -> default
        | _ -> eval_error "Option.unwrap_or: expected (Option, default)"))
  ; ("Option.is_some", VBuiltin ("Option.is_some", function
        | [VCon ("Some", [_])] -> VBool true
        | [VCon ("None", [])]  -> VBool false
        | _ -> eval_error "Option.is_some: expected Option"))
  ; ("Option.is_none", VBuiltin ("Option.is_none", function
        | [VCon ("None", [])]  -> VBool true
        | [VCon ("Some", [_])] -> VBool false
        | _ -> eval_error "Option.is_none: expected Option"))

  (* ---- Result combinators ---- *)
  ; ("Result.map", VBuiltin ("Result.map", function
        | [VCon ("Ok", [v]); f]  -> VCon ("Ok", [!apply_hook f [v]])
        | [VCon ("Err", [e]); _] -> VCon ("Err", [e])
        | _ -> eval_error "Result.map: expected (Result, fn)"))
  ; ("Result.flat_map", VBuiltin ("Result.flat_map", function
        | [VCon ("Ok", [v]); f]  -> !apply_hook f [v]
        | [VCon ("Err", [e]); _] -> VCon ("Err", [e])
        | _ -> eval_error "Result.flat_map: expected (Result, fn)"))
  ; ("Result.unwrap", VBuiltin ("Result.unwrap", function
        | [VCon ("Ok", [v])]  -> v
        | [VCon ("Err", [e])] ->
          eval_error "Result.unwrap: called on Err(%s)" (value_to_string e)
        | _ -> eval_error "Result.unwrap: expected Result"))
  ; ("Result.unwrap_or", VBuiltin ("Result.unwrap_or", function
        | [VCon ("Ok", [v]); _]        -> v
        | [VCon ("Err", []); default]  -> default
        | [VCon ("Err", [_]); default] -> default
        | _ -> eval_error "Result.unwrap_or: expected (Result, default)"))
  ; ("Result.is_ok", VBuiltin ("Result.is_ok", function
        | [VCon ("Ok", [_])]  -> VBool true
        | [VCon ("Err", [_])] -> VBool false
        | _ -> eval_error "Result.is_ok: expected Result"))
  ; ("Result.is_err", VBuiltin ("Result.is_err", function
        | [VCon ("Err", [_])] -> VBool true
        | [VCon ("Ok", [_])]  -> VBool false
        | _ -> eval_error "Result.is_err: expected Result"))
  ; ("Result.map_err", VBuiltin ("Result.map_err", function
        | [VCon ("Ok", [v]); _]  -> VCon ("Ok", [v])
        | [VCon ("Err", [e]); f] -> VCon ("Err", [!apply_hook f [e]])
        | _ -> eval_error "Result.map_err: expected (Result, fn)"))

  (* ---- List.sort / List.sort_by ---- *)
  ; ("List.sort", VBuiltin ("List.sort", function
        (* Sort an Int list using merge sort via OCaml's List.sort. *)
        | [lst] ->
          let rec to_ints = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VInt n; rest]) -> n :: to_ints rest
            | VCon ("Cons", [v; _]) ->
              eval_error "List.sort: expected Int list, got %s" (value_to_string v)
            | v -> eval_error "List.sort: not a list: %s" (value_to_string v)
          in
          let ints = to_ints lst in
          let sorted = List.sort Int.compare ints in
          List.fold_right (fun n acc -> VCon ("Cons", [VInt n; acc]))
            sorted (VCon ("Nil", []))
        | _ -> eval_error "List.sort: expected one list argument"))
  ; ("List.sort_by", VBuiltin ("List.sort_by", function
        (* Sort a list using a curried March comparison function cmp : a -> a -> Bool.
           cmp(x)(y) should return true if x should come before y.
           The function is curried so we apply in two steps. *)
        | [lst; cmp] ->
          let rec to_vals = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [h; rest]) -> h :: to_vals rest
            | v -> eval_error "List.sort_by: not a list: %s" (value_to_string v)
          in
          let vals = to_vals lst in
          (* Apply curried cmp: cmp(x)(y) — two single-arg applications *)
          let call2 f a b =
            let f1 = !apply_hook f [a] in
            !apply_hook f1 [b]
          in
          let sorted = List.stable_sort (fun x y ->
            match call2 cmp x y with
            | VBool true  -> -1   (* x before y *)
            | VBool false ->
              (match call2 cmp y x with
               | VBool true  -> 1    (* y before x *)
               | _           -> 0)   (* equal *)
            | v -> eval_error "List.sort_by: cmp must return Bool, got %s"
                     (value_to_string v)
          ) vals in
          List.fold_right (fun v acc -> VCon ("Cons", [v; acc]))
            sorted (VCon ("Nil", []))
        | _ -> eval_error "List.sort_by: expected (list, cmp_fn)"))

    (* ── String module — direct builtins accessible as String.X ────── *)
  ; ("String.chars", VBuiltin ("String.chars", function
        | [VString s] ->
          let chars = List.init (String.length s) (fun i -> VString (String.make 1 s.[i])) in
          List.fold_right (fun c acc -> VCon ("Cons", [c; acc])) chars (VCon ("Nil", []))
        | _ -> eval_error "String.chars: expected string"))
  ; ("String.pad_left", VBuiltin ("String.pad_left", function
        | [VString s; VInt width; VString fill] when String.length fill = 1 ->
          let ls = String.length s in
          if ls >= width then VString s
          else VString (String.make (width - ls) fill.[0] ^ s)
        | _ -> eval_error "String.pad_left: expected string, int, char-string"))
  ; ("String.pad_right", VBuiltin ("String.pad_right", function
        | [VString s; VInt width; VString fill] when String.length fill = 1 ->
          let ls = String.length s in
          if ls >= width then VString s
          else VString (s ^ String.make (width - ls) fill.[0])
        | _ -> eval_error "String.pad_right: expected string, int, char-string"))
  ; ("String.repeat", VBuiltin ("String.repeat", function
        | [VString s; VInt n] -> repeat_string s n
        | _ -> eval_error "String.repeat: expected string and int"))
  ; ("String.reverse", VBuiltin ("String.reverse", function
        | [VString s] ->
          let n = String.length s in
          VString (String.init n (fun i -> s.[n - 1 - i]))
        | _ -> eval_error "String.reverse: expected string"))
  ; ("String.split", VBuiltin ("String.split", function
        | [VString s; VString sep] ->
          let parts =
            if sep = "" then begin
              (* One string per UTF-8 code point; an invalid byte is its own
                 piece.  The same rule as march_utf8_piece_len
                 (runtime/march_runtime.c). *)
              let n = String.length s in
              let piece_len i =
                let b = Char.code s.[i] in
                let want =
                  if b < 0x80 then 1
                  else if b >= 0xC2 && b <= 0xDF then 2
                  else if b >= 0xE0 && b <= 0xEF then 3
                  else if b >= 0xF0 && b <= 0xF4 then 4 else 1 in
                if i + want > n then 1
                else
                  let rec cont k =
                    k >= want || (Char.code s.[i + k] land 0xC0 = 0x80 && cont (k + 1)) in
                  if cont 1 then want else 1
              in
              let rec go i acc =
                if i >= n then List.rev acc
                else let k = piece_len i in go (i + k) (String.sub s i k :: acc)
              in
              go 0 []
            end
            else begin
              let ls = String.length s and lsep = String.length sep in
              let result = ref [] and start = ref 0 in
              (try
                 for i = 0 to ls - lsep do
                   if String.sub s i lsep = sep then begin
                     result := String.sub s !start (i - !start) :: !result;
                     start := i + lsep
                   end
                 done
               with _ -> ());
              result := String.sub s !start (ls - !start) :: !result;
              List.rev !result
            end
          in
          List.fold_right (fun p acc -> VCon ("Cons", [VString p; acc]))
            parts (VCon ("Nil", []))
        | _ -> eval_error "String.split: expected two strings"))
  ; ("String.contains", VBuiltin ("String.contains", function
        | [VString s; VString sub] ->
          let ls = String.length s and lsub = String.length sub in
          if lsub = 0 then VBool true
          else if ls < lsub then VBool false
          else
            let found = ref false in
            for i = 0 to ls - lsub do
              if String.sub s i lsub = sub then found := true
            done;
            VBool !found
        | _ -> eval_error "String.contains: expected two strings"))
  ; ("String.starts_with", VBuiltin ("String.starts_with", function
        | [VString s; VString prefix] ->
          let lp = String.length prefix in
          VBool (String.length s >= lp && String.sub s 0 lp = prefix)
        | _ -> eval_error "String.starts_with: expected two strings"))
  ; ("String.ends_with", VBuiltin ("String.ends_with", function
        | [VString s; VString suffix] ->
          let ls = String.length s and lsuf = String.length suffix in
          VBool (ls >= lsuf && String.sub s (ls - lsuf) lsuf = suffix)
        | _ -> eval_error "String.ends_with: expected two strings"))
  ; ("String.trim", VBuiltin ("String.trim", function
        | [VString s] -> VString (String.trim s)
        | _ -> eval_error "String.trim: expected string"))
  ; ("String.to_upper", VBuiltin ("String.to_upper", function
        | [VString s] -> VString (String.uppercase_ascii s)
        | _ -> eval_error "String.to_upper: expected string"))
  ; ("String.to_lower", VBuiltin ("String.to_lower", function
        | [VString s] -> VString (String.lowercase_ascii s)
        | _ -> eval_error "String.to_lower: expected string"))
  ; ("String.replace", VBuiltin ("String.replace", function
        | [VString s; VString old_; VString new_] ->
          let lold = String.length old_ in
          if lold = 0 then VString s
          else begin
            let ls = String.length s in
            let idx = ref (-1) in
            (try
               for i = 0 to ls - lold do
                 if String.sub s i lold = old_ then
                   (idx := i; raise Exit)
               done
             with Exit -> ());
            if !idx = -1 then VString s
            else VString (String.sub s 0 !idx ^ new_ ^
                          String.sub s (!idx + lold) (ls - !idx - lold))
          end
        | _ -> eval_error "String.replace: expected three strings"))
  ; ("string_from_codepoint", VBuiltin ("string_from_codepoint", function
        | [VInt cp] ->
          (* Validate codepoint: 0x0 to 0x10FFFF, reject surrogates (0xD800-0xDFFF) *)
          if cp < 0 || cp > 0x10FFFF then
            VCon ("None", [])
          else if cp >= 0xD800 && cp <= 0xDFFF then
            VCon ("None", [])  (* Reject surrogate pairs *)
          else
            (* Encode as UTF-8 *)
            let buf = Buffer.create 4 in
            if cp <= 0x7F then
              (* 1-byte: 0xxxxxxx *)
              Buffer.add_char buf (Char.chr cp)
            else if cp <= 0x7FF then begin
              (* 2-byte: 110xxxxx 10xxxxxx *)
              let b1 = 0xC0 lor (cp lsr 6) in
              let b2 = 0x80 lor (cp land 0x3F) in
              Buffer.add_char buf (Char.chr b1);
              Buffer.add_char buf (Char.chr b2)
            end else if cp <= 0xFFFF then begin
              (* 3-byte: 1110xxxx 10xxxxxx 10xxxxxx *)
              let b1 = 0xE0 lor (cp lsr 12) in
              let b2 = 0x80 lor ((cp lsr 6) land 0x3F) in
              let b3 = 0x80 lor (cp land 0x3F) in
              Buffer.add_char buf (Char.chr b1);
              Buffer.add_char buf (Char.chr b2);
              Buffer.add_char buf (Char.chr b3)
            end else begin
              (* 4-byte: 11110xxx 10xxxxxx 10xxxxxx 10xxxxxx *)
              let b1 = 0xF0 lor (cp lsr 18) in
              let b2 = 0x80 lor ((cp lsr 12) land 0x3F) in
              let b3 = 0x80 lor ((cp lsr 6) land 0x3F) in
              let b4 = 0x80 lor (cp land 0x3F) in
              Buffer.add_char buf (Char.chr b1);
              Buffer.add_char buf (Char.chr b2);
              Buffer.add_char buf (Char.chr b3);
              Buffer.add_char buf (Char.chr b4)
            end;
            VCon ("Some", [VString (Buffer.contents buf)])
        | _ -> eval_error "string_from_codepoint: expected int"))

  (* ── Session-typed channels ─────────────────────────────────────── *)
  (* Chan.new(proto_name) or Chan.new(proto_name, role_a, role_b)
     Returns a pair (endpoint_a, endpoint_b).
     With one arg: roles are named "A" and "B" — the typechecker already verified
     the protocol exists; we only need a connected pair at runtime. *)
  ; ("Chan.new", VBuiltin ("Chan.new", function
        | [VString proto] | [VAtom proto] | [VCon (proto, [])] ->
          let (ep_a, ep_b) = chan_new proto "A" "B" in
          VTuple [VChan ep_a; VChan ep_b]
        | [VString proto; VString role_a; VString role_b]
        | [VAtom proto; VAtom role_a; VAtom role_b] ->
          let (ep_a, ep_b) = chan_new proto role_a role_b in
          VTuple [VChan ep_a; VChan ep_b]
        | _ -> eval_error "Chan.new: expected a protocol name"))

  (* Chan.send(channel_endpoint, value) → new_channel_endpoint
     The endpoint is consumed (linear); the returned one is the continuation. *)
  ; ("Chan.send", VBuiltin ("Chan.send", function
        | [VChan ce; v] -> chan_send ce v
        | _ -> eval_error "Chan.send: expected (Chan, value)"))

  (* Chan.recv(channel_endpoint) → (value, new_channel_endpoint)
     Pops one value from the receive queue. *)
  ; ("Chan.recv", VBuiltin ("Chan.recv", function
        | [VChan ce] -> chan_recv ce
        | _ -> eval_error "Chan.recv: expected Chan"))

  (* Chan.close(channel_endpoint) → ()
     Marks the endpoint closed. Must be done when session state is End. *)
  ; ("Chan.close", VBuiltin ("Chan.close", function
        | [VChan ce] -> chan_close ce
        | _ -> eval_error "Chan.close: expected Chan"))

  (* Chan.choose(channel_endpoint, :label) → new_channel_endpoint
     Sends the chosen branch label to the other side (via chan_send), returns the channel. *)
  ; ("Chan.choose", VBuiltin ("Chan.choose", function
        | [VChan ce; (VAtom _ as v)]
        | [VChan ce; (VString _ as v)] -> chan_send ce v
        | _ -> eval_error "Chan.choose: expected (Chan, :label)"))

  (* Chan.offer(channel_endpoint) → (:label, new_channel_endpoint)
     Receives the branch label chosen by the other side (via chan_recv). *)
  ; ("Chan.offer", VBuiltin ("Chan.offer", function
        | [VChan ce] -> chan_recv ce
        | _ -> eval_error "Chan.offer: expected Chan"))

  (* ── Multi-party session (MPST) operations ──────────────────────── *)
  (* MPST.new(proto_name) → (ep_role1, ep_role2, ..., ep_roleN) sorted by role.
     The roles are inferred from the protocol name at typecheck time; at runtime
     we need the role list, which is passed as additional args by the typechecker
     desugaring via an atom list. We accept:
       MPST.new(:ThreePartyAuth, ["Client","Server","AuthDB"])
     but also a convenience form where roles are passed as additional atom args.
     Since the typechecker rewrites MPST.new(Proto) calls, we accept either form. *)
  ; ("MPST.new", VBuiltin ("MPST.new", function
        | [VString proto] | [VAtom proto] | [VCon (proto, [])] ->
          (* Look up the registered roles from [protocol_roles_tbl]. *)
          (match Hashtbl.find_opt protocol_roles_tbl proto with
           | None ->
             eval_error "MPST.new: protocol `%s` is not registered \
                         (was it declared with `protocol ... do ... end`?)" proto
           | Some roles ->
             let n = List.length roles in
             if n < 3 then
               eval_error "MPST.new: protocol `%s` has %d role(s); \
                           MPST.new requires at least 3. Use Chan.new for binary protocols."
                 proto n;
             VTuple (mpst_new proto roles))
        | _ -> eval_error "MPST.new: expected a single protocol name argument"))

  (* MPST.send(endpoint, Role, value) → new_endpoint
     Role can be a bare uppercase name (VCon "Server" []) or atom/string. *)
  ; ("MPST.send", VBuiltin ("MPST.send", function
        | [VMChan me; VAtom target; v]
        | [VMChan me; VString target; v] -> mpst_send me target v
        | [VMChan me; VCon (target, []); v] -> mpst_send me target v
        | _ -> eval_error "MPST.send: expected (MChan, Role, value)"))

  (* MPST.recv(endpoint, Source) → (value, new_endpoint) *)
  ; ("MPST.recv", VBuiltin ("MPST.recv", function
        | [VMChan me; VAtom source]
        | [VMChan me; VString source] -> mpst_recv me source
        | [VMChan me; VCon (source, [])] -> mpst_recv me source
        | _ -> eval_error "MPST.recv: expected (MChan, Role)"))

  (* MPST.close(endpoint) → () *)
  ; ("MPST.close", VBuiltin ("MPST.close", function
        | [VMChan me] -> mpst_close me
        | _ -> eval_error "MPST.close: expected MChan"))

  (* ---- Bytes builtins ---- *)
  (* Convert a raw byte value (0–255) to a single-byte String.  Same payload
     as char_from_int (they share march_char_from_int once compiled); the
     difference is the out-of-range contract, which is deliberate.  This one
     names a byte, so a value outside 0–255 is a caller bug and is reported;
     char_from_int wraps, because the C runtime wraps. *)
  ; ("byte_to_char", VBuiltin ("byte_to_char", function
        | [VInt n] when n >= 0 && n <= 255 -> VString (String.make 1 (Char.chr n))
        | [VInt n] -> eval_error "byte_to_char: %d out of range 0–255" n
        | _ -> eval_error "byte_to_char: expected Int"))

  (* ---- Process builtins ---- *)
  ; ("process_env", VBuiltin ("process_env", function
        | [VString name] ->
          (match Sys.getenv_opt name with
           | Some v -> VCon ("Some", [VString v])
           | None   -> VCon ("None", []))
        | _ -> eval_error "process_env: expected String"))
  ; ("process_set_env", VBuiltin ("process_set_env", function
        | [VString name; VString value] -> Unix.putenv name value; VUnit
        | _ -> eval_error "process_set_env: expected (String, String)"))
  ; ("process_cwd", VBuiltin ("process_cwd", function
        | [] -> VString (Sys.getcwd ())
        | _ -> eval_error "process_cwd: no arguments expected"))
  ; ("process_exit", VBuiltin ("process_exit", function
        | [VInt code] -> exit code
        | _ -> eval_error "process_exit: expected Int"))
  ; ("process_argv", VBuiltin ("process_argv", function
        | [] ->
          let args = match !program_argv with
            | Some argv -> argv
            | None -> Array.to_list Sys.argv
          in
          List.fold_right (fun s acc -> VCon ("Cons", [VString s; acc]))
            args (VCon ("Nil", []))
        | _ -> eval_error "process_argv: no arguments expected"))
  ; ("process_pid", VBuiltin ("process_pid", function
        | [] -> VInt (Unix.getpid ())
        | _ -> eval_error "process_pid: no arguments expected"))
  (* ── System / runtime introspection builtins ────────────────────────── *)
  ; ("sys_uptime_ms", VBuiltin ("sys_uptime_ms", function
        | [] | [VUnit] ->
          let ms = int_of_float ((Unix.gettimeofday () -. process_start_time) *. 1000.0) in
          VInt ms
        | _ -> eval_error "sys_uptime_ms: no arguments expected"))
  ; ("sys_uptime_ns", VBuiltin ("sys_uptime_ns", function
        | [] | [VUnit] -> VInt (uptime_ns ())
        | _ -> eval_error "sys_uptime_ns: no arguments expected"))
  ; ("sys_heap_bytes", VBuiltin ("sys_heap_bytes", function
        | [] | [VUnit] ->
          let s = Gc.stat () in
          VInt (s.Gc.live_words * (Sys.word_size / 8))
        | _ -> eval_error "sys_heap_bytes: no arguments expected"))
  ; ("sys_word_size", VBuiltin ("sys_word_size", function
        | [] | [VUnit] -> VInt Sys.word_size
        | _ -> eval_error "sys_word_size: no arguments expected"))
  ; ("sys_minor_gcs", VBuiltin ("sys_minor_gcs", function
        | [] | [VUnit] ->
          let s = Gc.stat () in VInt s.Gc.minor_collections
        | _ -> eval_error "sys_minor_gcs: no arguments expected"))
  ; ("sys_major_gcs", VBuiltin ("sys_major_gcs", function
        | [] | [VUnit] ->
          let s = Gc.stat () in VInt s.Gc.major_collections
        | _ -> eval_error "sys_major_gcs: no arguments expected"))
  ; ("sys_actor_count", VBuiltin ("sys_actor_count", function
        | [] | [VUnit] -> VInt (Hashtbl.length actor_registry)
        | _ -> eval_error "sys_actor_count: no arguments expected"))
  ; ("sys_cpu_count", VBuiltin ("sys_cpu_count", function
        | [] | [VUnit] -> VInt (Domain.recommended_domain_count ())
        | _ -> eval_error "sys_cpu_count: no arguments expected"))
    (* Interpreter best-effort: read /proc on Linux, 0 elsewhere (native
       compiled mode uses the real cross-platform C in march_extras.c). *)
  ; ("sys_cpu_load_milli", VBuiltin ("sys_cpu_load_milli", function
        | [] | [VUnit] ->
          let v = try
            let ic = open_in "/proc/loadavg" in
            let line = input_line ic in close_in ic;
            (match String.split_on_char ' ' line with
             | first :: _ -> int_of_float (float_of_string first *. 1000.0)
             | [] -> 0)
          with _ -> 0 in
          VInt v
        | _ -> eval_error "sys_cpu_load_milli: no arguments expected"))
  ; ("sys_mem_total_bytes", VBuiltin ("sys_mem_total_bytes", function
        | [] | [VUnit] ->
          let read_meminfo_kb field =
            try
              let prefix = field ^ ":" in
              let plen = String.length prefix in
              let ic = open_in "/proc/meminfo" in
              let rec scan () =
                match input_line ic with
                | line ->
                  if String.length line >= plen && String.sub line 0 plen = prefix then begin
                    close_in ic;
                    let rest = String.sub line plen (String.length line - plen) in
                    (try Scanf.sscanf rest " %d" (fun kb -> kb) with _ -> 0)
                  end else scan ()
                | exception End_of_file -> close_in ic; 0
              in scan ()
            with _ -> 0
          in
          VInt (read_meminfo_kb "MemTotal" * 1024)
        | _ -> eval_error "sys_mem_total_bytes: no arguments expected"))
  ; ("sys_mem_available_bytes", VBuiltin ("sys_mem_available_bytes", function
        | [] | [VUnit] ->
          let read_meminfo_kb field =
            try
              let prefix = field ^ ":" in
              let plen = String.length prefix in
              let ic = open_in "/proc/meminfo" in
              let rec scan () =
                match input_line ic with
                | line ->
                  if String.length line >= plen && String.sub line 0 plen = prefix then begin
                    close_in ic;
                    let rest = String.sub line plen (String.length line - plen) in
                    (try Scanf.sscanf rest " %d" (fun kb -> kb) with _ -> 0)
                  end else scan ()
                | exception End_of_file -> close_in ic; 0
              in scan ()
            with _ -> 0
          in
          VInt (read_meminfo_kb "MemAvailable" * 1024)
        | _ -> eval_error "sys_mem_available_bytes: no arguments expected"))
  ; ("sys_os", VBuiltin ("sys_os", function
        | [] | [VUnit] ->
          (* A String, matching march_sys_os (runtime/march_extras.c).  This
             used to return a nullary VCon, which was neither the String the
             codegen row declared nor a VAtom, so `System.os() == :macos` was
             false in the interpreter too. *)
          let os = match Sys.os_type with
            | "Win32" | "Cygwin" -> "windows"
            | _ ->
              (match Lazy.force uname_info with
               | Some ("darwin", _) -> "macos"
               | Some ("linux",  _) -> "linux"
               | Some (os, _)       -> os
               | None               -> "unknown")
          in
          VString os
        | _ -> eval_error "sys_os: no arguments expected"))
  ; ("sys_arch", VBuiltin ("sys_arch", function
        | [] | [VUnit] ->
          let arch = match Lazy.force uname_info with
            | Some (_, "x86_64")                     -> "x86_64"
            | Some (_, "aarch64") | Some (_, "arm64") -> "aarch64"
            | Some (_, "i386")   | Some (_, "i686")   -> "x86"
            | Some (_, arch) when arch <> ""          -> arch
            | _                                       -> "unknown"
          in
          VString arch
        | _ -> eval_error "sys_arch: no arguments expected"))
  ; ("march_version", VBuiltin ("march_version", function
        | [] | [VUnit] -> VString March_ast.March_version.version
        | _ -> eval_error "march_version: no arguments expected"))
  (* Run a command synchronously; returns Ok(ProcessResult(code, stdout, stderr))
     or Err(msg) on OS error.  Stderr is captured separately. *)
  ; ("process_spawn_sync", VBuiltin ("process_spawn_sync", function
        | [VString cmd; lst] ->
          live_proc_reap_sweep ();
          let rec args_of_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VString s; rest]) -> s :: args_of_list rest
            | VCon ("Cons", [v; _]) ->
              eval_error "process_spawn_sync: arg must be String, got %s"
                (value_to_string v)
            | v -> eval_error "process_spawn_sync: expected list, got %s"
                     (value_to_string v)
          in
          let args_strs = args_of_list lst in
          let args_arr = Array.of_list (cmd :: args_strs) in
          (try
             let (ic, oc, ec) =
               Unix.open_process_args_full cmd args_arr (Unix.environment ()) in
             close_out_noerr oc;
             (* Both pipes, whichever has something: a child that has filled
                one waits until it is read (as in runtime/march_runtime.c). *)
             let out = Buffer.create 256 and err = Buffer.create 256 in
             let chunk = Bytes.create 65536 in
             let rec read_both = function
               | [] -> ()
               | open_fds ->
                 match Unix.select (List.map fst open_fds) [] [] (-1.0) with
                 | exception Unix.Unix_error (Unix.EINTR, _, _) -> read_both open_fds
                 | ready, _, _ ->
                   read_both (List.filter (fun (fd, buf) ->
                       not (List.mem fd ready)
                       || (match Unix.read fd chunk 0 (Bytes.length chunk) with
                           | 0 -> false
                           | n -> Buffer.add_subbytes buf chunk 0 n; true
                           | exception Unix.Unix_error (Unix.EINTR, _, _) -> true)) open_fds)
             in
             read_both [ (Unix.descr_of_in_channel ic, out); (Unix.descr_of_in_channel ec, err) ];
             let status = Unix.close_process_full (ic, oc, ec) in
             let code = match status with
               | Unix.WEXITED n  -> n
               | Unix.WSIGNALED n -> -n
               | Unix.WSTOPPED  n -> -n
             in
             VCon ("Ok", [VCon ("ProcessResult",
               [VInt code; VString (Buffer.contents out); VString (Buffer.contents err)])])
           with Unix.Unix_error (err, fn, _) ->
             VCon ("Err", [VString (process_spawn_error cmd fn err)]))
        | _ -> eval_error "process_spawn_sync: expected (String, List(String))"))
  (* Run a command whose stdin, stdout and stderr are this process's own.
     Ok(ProcessResult(code, "", "")): the exit code, or 128 + n for a child
     that signal n ended, as a shell reports it.  What this process has
     printed so far is written out first, so the child's output follows it. *)
  ; ("process_spawn_inherit", VBuiltin ("process_spawn_inherit", function
        | [VString cmd; lst] ->
          let rec args_of_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VString s; rest]) -> s :: args_of_list rest
            | v -> eval_error "process_spawn_inherit: expected a list of String, got %s"
                     (value_to_string v)
          in
          let argv = Array.of_list (cmd :: args_of_list lst) in
          flush stdout;
          flush stderr;
          (* Ctrl-C and Ctrl-\ are for the child while it runs, as in the
             runtime.  A handler that does nothing, not [Signal_ignore]: an
             ignored signal stays ignored across exec, a handled one goes
             back to the default action in the child. *)
          let quiet s = Sys.signal s (Sys.Signal_handle (fun _ -> ())) in
          let old_int = quiet Sys.sigint in
          let old_quit = quiet Sys.sigquit in
          Fun.protect ~finally:(fun () ->
              Sys.set_signal Sys.sigint old_int;
              Sys.set_signal Sys.sigquit old_quit) @@ fun () ->
          (try
             let pid = Unix.create_process cmd argv Unix.stdin Unix.stdout Unix.stderr in
             let rec wait () =
               try snd (Unix.waitpid [] pid)
               with Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
             in
             (* OCaml names the signals it knows with negative numbers of
                its own.  These have one number on Linux and on macOS; any
                other signal OCaml knows is reported as 128. *)
             let posix_signal n =
               if n > 0 then n
               else if n = Sys.sighup then 1 else if n = Sys.sigint then 2
               else if n = Sys.sigquit then 3 else if n = Sys.sigill then 4
               else if n = Sys.sigtrap then 5 else if n = Sys.sigabrt then 6
               else if n = Sys.sigfpe then 8 else if n = Sys.sigkill then 9
               else if n = Sys.sigsegv then 11 else if n = Sys.sigpipe then 13
               else if n = Sys.sigalrm then 14 else if n = Sys.sigterm then 15
               else 0
             in
             let code = match wait () with
               | Unix.WEXITED n -> n
               | Unix.WSIGNALED n | Unix.WSTOPPED n -> 128 + posix_signal n
             in
             VCon ("Ok", [VCon ("ProcessResult", [VInt code; VString ""; VString ""])])
           with Unix.Unix_error (err, fn, _) ->
             VCon ("Err", [VString (process_spawn_error cmd fn err)]))
        | _ -> eval_error "process_spawn_inherit: expected (String, List(String))"))
  (* Run a command and return its whole stdout as one String.
     Returns Ok(stdout) on success or Err(msg) on OS error.  Both backends
     agree on this raw shape (the compiled runtime returns the same String);
     [Process.run_stream] splits it into a Seq(String) in March, so the Seq
     type lives in the stdlib and not in a builtin's payload. *)
  ; ("process_spawn_lines", VBuiltin ("process_spawn_lines", function
        | [VString cmd; lst] ->
          live_proc_reap_sweep ();
          let rec args_of_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VString s; rest]) -> s :: args_of_list rest
            | v -> eval_error "process_spawn_lines: expected String list, got %s"
                     (value_to_string v)
          in
          let args_strs = args_of_list lst in
          let args_arr = Array.of_list (cmd :: args_strs) in
          (try
             let (ic, oc) = Unix.open_process_args cmd args_arr in
             close_out_noerr oc;
             let out = In_channel.input_all ic in
             let _ = Unix.close_process (ic, oc) in
             VCon ("Ok", [VString out])
           with Unix.Unix_error (err, fn, _) ->
             VCon ("Err", [VString (process_spawn_error cmd fn err)]))
        | _ -> eval_error "process_spawn_lines: expected (String, List(String))"))

  (* Spawn a process asynchronously (non-blocking).
     Returns Ok(LiveProcess(pid, stream_id)) or Err(String). *)
  ; ("process_spawn_async", VBuiltin ("process_spawn_async", function
        | [VString cmd; lst] ->
          live_proc_reap_sweep ();
          let rec args_of_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VString s; rest]) -> s :: args_of_list rest
            | v -> eval_error "process_spawn_async: expected String list, got %s"
                     (value_to_string v)
          in
          let args_strs = args_of_list lst in
          let args_arr  = Array.of_list (cmd :: args_strs) in
          (try
            (* close-on-exec: without it every child inherits every
               other live child's pipe ends (its own stdin write end
               included), so a child reading stdin never sees EOF and
               wait_proc hangs. create_process dups the child's own three
               onto 0/1/2, which clears the flag on those. *)
            let (stdin_r,  stdin_w)  = Unix.pipe ~cloexec:true () in
            let (stdout_r, stdout_w) = Unix.pipe ~cloexec:true () in
            let (stderr_r, stderr_w) = Unix.pipe ~cloexec:true () in
            let pid = Unix.create_process cmd args_arr stdin_r stdout_w stderr_w in
            Unix.close stdin_r;
            Unix.close stdout_w;
            Unix.close stderr_w;
            Unix.close stderr_r;
            let ic = Unix.in_channel_of_descr stdout_r in
            let oc = Unix.out_channel_of_descr stdin_w in
            let id = !live_proc_next_id in
            incr live_proc_next_id;
            Hashtbl.add live_proc_tbl id (ic, oc, pid);
            VCon ("Ok", [VCon ("LiveProcess", [VInt pid; VInt id])])
          with Unix.Unix_error (err, fn, _) ->
            VCon ("Err", [VString (process_spawn_error cmd fn err)]))
        | _ -> eval_error "process_spawn_async: expected (String, List(String))"))

  (* Read one line from a LiveProcess's stdout.
     Returns Some(line) or None on EOF. *)
  ; ("process_read_line", VBuiltin ("process_read_line", function
        | [VCon ("LiveProcess", [VInt _pid; VInt id])] ->
          (match Hashtbl.find_opt live_proc_tbl id with
           | None -> VCon ("None", [])
           | Some (ic, _, _) ->
             (try VCon ("Some", [VString (input_line ic)])
              with End_of_file -> VCon ("None", [])))
        | _ -> eval_error "process_read_line: expected LiveProcess"))

  (* Write raw bytes to the process's stdin. *)
  ; ("process_write", VBuiltin ("process_write", function
        | [VCon ("LiveProcess", [VInt _pid; VInt id]); VString data] ->
          (match Hashtbl.find_opt live_proc_tbl id with
           | None -> VUnit
           | Some (_, oc, _) ->
             output_string oc data;
             flush oc;
             VUnit)
        | _ -> eval_error "process_write: expected (LiveProcess, String)"))

  (* Send SIGTERM to the process. *)
  ; ("process_kill_proc", VBuiltin ("process_kill_proc", function
        | [VCon ("LiveProcess", [VInt pid; VInt _id])] ->
          (try Unix.kill pid Sys.sigterm with Unix.Unix_error _ -> ());
          VUnit
        | _ -> eval_error "process_kill_proc: expected LiveProcess"))

  (* Wait for the process to finish; close the channel. Returns exit code. *)
  ; ("process_wait_proc", VBuiltin ("process_wait_proc", function
        | [VCon ("LiveProcess", [VInt pid; VInt id])] ->
          ignore (live_proc_close id);
          let rec wait () =
            match Unix.waitpid [] pid with
            | (_, Unix.WEXITED n) -> VInt n
            | (_, Unix.WSIGNALED n) -> VInt (- n)
            | (_, Unix.WSTOPPED n) -> VInt (- n)
            | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
            (* Already reaped (a racing wait_proc): march_process_wait_proc's
               MARCH_PROCESS_NO_CHILD. *)
            | exception Unix.Unix_error _ -> VInt process_no_child
          in
          wait ()
        | _ -> eval_error "process_wait_proc: expected LiveProcess"))

  (* ---- Logger builtins ----
     v1 (legacy): logger_add_context, logger_clear_context,
     logger_get_context — operate on the same field stack but coerce
     values to/from String for backward compat.
     v2: logger_add_field, logger_get_fields, logger_pop_to_depth,
     logger_field_count work in terms of the LogValue ADT. *)
  ; ("logger_set_level", VBuiltin ("logger_set_level", function
        | [VInt n] -> logger_level := n; VUnit
        | _ -> eval_error "logger_set_level: expected Int"))
  ; ("logger_get_level", VBuiltin ("logger_get_level", function
        | [] -> VInt !logger_level
        | _ -> eval_error "logger_get_level: no arguments"))

  (* v1 shim: pushes a LogStr field. *)
  ; ("logger_add_context", VBuiltin ("logger_add_context", function
        | [VString k; VString v] ->
          logger_fields := (k, LogStr v) :: !logger_fields; VUnit
        | _ -> eval_error "logger_add_context: expected (String, String)"))
  ; ("logger_clear_context", VBuiltin ("logger_clear_context", function
        | [] -> logger_fields := []; VUnit
        | _ -> eval_error "logger_clear_context: no arguments"))
  (* v1 shim: returns String values; non-String LogValues are stringified. *)
  ; ("logger_get_context", VBuiltin ("logger_get_context", function
        | [] ->
          List.fold_right (fun (k, v) acc ->
            VCon ("Cons", [VTuple [VString k; VString (log_value_to_string v)]; acc])
          ) !logger_fields (VCon ("Nil", []))
        | _ -> eval_error "logger_get_context: no arguments"))

  (* v2: structured field stack manipulation.
     Field values are encoded as the March `LogValue` ADT. *)
  ; ("logger_add_field", VBuiltin ("logger_add_field", function
        | [VString k; v] ->
          let lv = match v with
            | VCon ("LStr",   [VString s]) -> LogStr s
            | VCon ("LInt",   [VInt n])    -> LogInt n
            | VCon ("LFloat", [VFloat f])  -> LogFloat f
            | VCon ("LBool",  [VBool b])   -> LogBool b
            | VCon ("LAtom",  [VAtom a])   -> LogAtom a
            | VCon ("LNull",  [])          -> LogNull
            (* Defensive: if a v1 caller hands us a bare String, wrap it. *)
            | VString s                    -> LogStr s
            | VInt n                       -> LogInt n
            | VFloat f                     -> LogFloat f
            | VBool b                      -> LogBool b
            | _ -> LogStr (value_to_string v)
          in
          logger_fields := (k, lv) :: !logger_fields; VUnit
        | _ -> eval_error "logger_add_field(key: String, value: LogValue)"))
  ; ("logger_field_count", VBuiltin ("logger_field_count", function
        | [] -> VInt (List.length !logger_fields)
        | _ -> eval_error "logger_field_count: no arguments"))
  (* Truncate field stack so its length is exactly `depth`.  Used by
     `with_scope` to roll back on exit / panic. *)
  ; ("logger_pop_to_depth", VBuiltin ("logger_pop_to_depth", function
        | [VInt depth] ->
          let cur = !logger_fields in
          let cur_len = List.length cur in
          if depth >= cur_len then VUnit
          else begin
            let rec drop n lst =
              if n <= 0 then lst
              else match lst with
                | [] -> []
                | _ :: t -> drop (n - 1) t
            in
            logger_fields := drop (cur_len - depth) cur; VUnit
          end
        | _ -> eval_error "logger_pop_to_depth: expected Int"))
  (* Returns the field stack as a List(LogField).  Each LogField wraps
     (key, LogValue).  Encoded so March pattern-matches on the same
     constructors users write. *)
  ; ("logger_get_fields", VBuiltin ("logger_get_fields", function
        | [] ->
          let log_value_to_march = function
            | LogStr s   -> VCon ("LStr",   [VString s])
            | LogInt n   -> VCon ("LInt",   [VInt n])
            | LogFloat f -> VCon ("LFloat", [VFloat f])
            | LogBool b  -> VCon ("LBool",  [VBool b])
            | LogAtom a  -> VCon ("LAtom",  [VAtom a])
            | LogNull    -> VCon ("LNull",  [])
          in
          List.fold_right (fun (k, v) acc ->
            VCon ("Cons",
                  [VCon ("LogField", [VString k; log_value_to_march v]); acc])
          ) !logger_fields (VCon ("Nil", []))
        | _ -> eval_error "logger_get_fields: no arguments"))

  (* logger_write(level_str, msg, context_list, extra_list)
     v1 entry point.  Both list args are List((String,String)) tuples.
     For v2, prefer the appender pipeline (logger_dispatch — see below). *)
  ; ("logger_write", VBuiltin ("logger_write", function
        | [VString level; VString msg; ctx_list; extra_list] ->
          let rec pairs_of = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VTuple [VString k; VString v]; rest]) ->
              (k, v) :: pairs_of rest
            | VCon ("Cons", [_; rest]) -> pairs_of rest
            | _ -> []
          in
          let all_meta = pairs_of ctx_list @ pairs_of extra_list in
          let meta_str =
            if all_meta = [] then ""
            else " {" ^ String.concat ", "
                (List.map (fun (k, v) -> k ^ "=" ^ v) all_meta) ^ "}"
          in
          capture_ewriteln (Printf.sprintf "[%s] %s%s" level msg meta_str);
          VUnit
        | _ -> eval_error "logger_write: expected (String, String, List, List)"))

  (* ── Logger v2 appender registry + dispatch ─────────────────────────
     Appenders are March callbacks of type `LogEntry -> Unit`.  We
     store them as opaque `value`s and invoke them via apply_hook.
     Multiple appenders fire newest registration first. *)
  ; ("logger_register_appender", VBuiltin ("logger_register_appender", function
        | [VString name; cb] ->
          (* Replace any existing entry with the same name (idempotent). *)
          logger_appenders :=
            (name, cb) ::
            (List.filter (fun (n, _) -> n <> name) !logger_appenders);
          VUnit
        | _ -> eval_error "logger_register_appender(name: String, cb: LogEntry -> Unit)"))
  ; ("logger_remove_appender", VBuiltin ("logger_remove_appender", function
        | [VString name] ->
          logger_appenders :=
            List.filter (fun (n, _) -> n <> name) !logger_appenders;
          VUnit
        | _ -> eval_error "logger_remove_appender(name: String)"))
  (* ── Diagnostics crash observers (stdlib/diagnostics.march).  The
     registry and context live in Eval_prim; Eval.diag_report_crash
     dispatches at the crash boundaries. ── *)
  ; ("diag_observe", VBuiltin ("diag_observe", function
        | [cb] ->
          let id = !Eval_prim.diag_next_id in
          incr Eval_prim.diag_next_id;
          Eval_prim.diag_observers := !Eval_prim.diag_observers @ [(id, cb)];
          VInt id
        | _ -> eval_error "diag_observe(observer: DiagCrash -> Unit)"))
  ; ("diag_unobserve", VBuiltin ("diag_unobserve", function
        | [VInt id] ->
          Eval_prim.diag_observers :=
            List.filter (fun (i, _) -> i <> id) !Eval_prim.diag_observers;
          VUnit
        | _ -> eval_error "diag_unobserve(id: Int)"))
  ; ("diag_context_get", VBuiltin ("diag_context_get", function
        | [] -> !Eval_prim.diag_ctx
        | _ -> eval_error "diag_context_get: no arguments"))
  ; ("diag_context_set", VBuiltin ("diag_context_set", function
        | [ctx] -> Eval_prim.diag_ctx := ctx; VUnit
        | _ -> eval_error "diag_context_set(ctx)"))
  ; ("logger_clear_appenders", VBuiltin ("logger_clear_appenders", function
        | [] -> logger_appenders := []; VUnit
        | _ -> eval_error "logger_clear_appenders: no arguments"))
  ; ("logger_appender_names", VBuiltin ("logger_appender_names", function
        | [] ->
          List.fold_right (fun (n, _) acc ->
            VCon ("Cons", [VString n; acc])
          ) !logger_appenders (VCon ("Nil", []))
        | _ -> eval_error "logger_appender_names: no arguments"))
  (* logger_dispatch(level_str, msg, source, fields)
     Builds a `LogEntry` value and fans it out to every registered
     appender in turn.  When no appenders are registered (empty
     registry), falls back to the v1 stderr text format so the logger
     remains useful out of the box. *)
  ; ("logger_dispatch", VBuiltin ("logger_dispatch", function
        | [VString level_s; VString msg; VString source; fields_list] ->
          (* What an appender callback receives: Logger.AppenderCall, the
             entry with its level still the all-caps string.
             stdlib/logger.march's add_appender wraps the user's callback in
             `deliver`, which builds the LogEntry (the compiled runtime
             passes the same value; it cannot build a Level itself). *)
          let now_ms = int_of_float (Unix.gettimeofday () *. 1000.0) in
          let entry =
            VCon ("AppenderCall",
                  [VString level_s; VString msg; VInt now_ms;
                   VString source; fields_list])
          in
          if !logger_appenders = [] then begin
            (* v1 fallback: render fields as "k=v" pairs. *)
            let rec field_strs = function
              | VCon ("Nil", []) -> []
              | VCon ("Cons",
                      [VCon ("LogField",
                             [VString k; v]); rest]) ->
                let vstr = match v with
                  | VCon ("LStr",   [VString s]) -> s
                  | VCon ("LInt",   [VInt n])    -> string_of_int n
                  | VCon ("LFloat", [VFloat f])  -> string_of_float f
                  | VCon ("LBool",  [VBool b])   -> if b then "true" else "false"
                  | VCon ("LAtom",  [VAtom a])   -> ":" ^ a
                  | VCon ("LNull",  [])          -> "null"
                  | _                             -> value_to_string v
                in
                (k ^ "=" ^ vstr) :: field_strs rest
              | VCon ("Cons", [_; rest]) -> field_strs rest
              | _ -> []
            in
            let parts = field_strs fields_list in
            let suffix =
              if parts = [] then ""
              else " {" ^ String.concat ", " parts ^ "}"
            in
            capture_ewriteln (Printf.sprintf "[%s] %s%s" level_s msg suffix);
            VUnit
          end else begin
            List.iter (fun (n, cb) ->
              try ignore (!apply_hook cb [entry])
              with exn ->
                Printf.eprintf "[logger] appender %S failed: %s\n%!"
                  n (Printexc.to_string exn)
            ) !logger_appenders;
            VUnit
          end
        | _ -> eval_error "logger_dispatch(level: String, msg: String, source: String, fields: List(LogField))"))

  (* Per-module level overrides. *)
  ; ("logger_set_module_level", VBuiltin ("logger_set_module_level", function
        | [VString m; VInt n] ->
          Hashtbl.replace logger_module_levels m n; VUnit
        | _ -> eval_error "logger_set_module_level(module: String, level: Int)"))
  ; ("logger_clear_module_level", VBuiltin ("logger_clear_module_level", function
        | [VString m] ->
          Hashtbl.remove logger_module_levels m; VUnit
        | _ -> eval_error "logger_clear_module_level(module: String)"))
  ; ("logger_module_level", VBuiltin ("logger_module_level", function
        | [VString m] ->
          (match Hashtbl.find_opt logger_module_levels m with
           | Some n -> VInt n
           | None   -> VInt !logger_level)
        | _ -> eval_error "logger_module_level(module: String): Int"))

  (* ── Vault builtins ──────────────────────────────────────────────────────
     Vault is an ETS-like per-node in-memory KV store backed by a sharded
     concurrent hash map.  Each vault_table has vault_num_stripes = 16
     independent (Hashtbl + Mutex) shards.  Key → shard mapping is by hash,
     so writes to different keys in different shards run in parallel.

     vault_update applies [f] outside the shard lock to prevent deadlocks
     when [f] itself calls vault operations.  This makes update "optimistic":
     truly atomic compound operations require external serialisation in a
     multi-threaded compiled runtime. *)

  ; ("vault_new", VBuiltin ("vault_new", function
      | [VString name] when
          (match Hashtbl.find_opt vault_name_registry (name, false) with
           | Some id -> Hashtbl.mem vault_registry id
           | None -> false) ->
        (* ETS-style semantics, matching the compiled runtime's
           march_vault_new: a name that is already registered names the SAME
           table, not a fresh one. Before 2026-09-10 the interpreter minted a
           fresh table here and silently orphaned the old one's data — see
           specs/progress/2026-09-10-vault-new-same-name-backend-parity.md. *)
        VVaultHandle (Hashtbl.find vault_name_registry (name, false))
      | [VString name] ->
        VVaultHandle (vault_create name)
      | _ -> eval_error "vault_new: expected String (table name)"))

  ; ("vault_whereis", VBuiltin ("vault_whereis", function
      | [VString name] ->
        (match Hashtbl.find_opt vault_name_registry (name, false) with
         | None    -> VCon ("None", [])
         | Some id -> VCon ("Some", [VVaultHandle id]))
      | _ -> eval_error "vault_whereis: expected String (table name)"))

  ; ("vault_acquire_typed", VBuiltin ("vault_acquire_typed", function
      | [VString name; VString element_type; VInt mode] ->
        let ok v = VCon ("Ok", [v]) in
        let handle id = ok (VCon ("Some", [VVaultHandle id])) in
        if mode = 2 then handle (vault_create ~register_name:false name)
        else (match Hashtbl.find_opt vault_name_registry (name, true) with
         | Some id when (vault_lookup id).vt_element_type = Some element_type ->
           handle id
         | Some _ ->
           VCon ("Err", [VString "the named Vault has a different element type"])
         | None when mode = 1 ->
           handle (vault_create ~element_type name)
         | None -> ok (VCon ("None", [])))
      | _ -> eval_error "vault_acquire_typed: expected name, element type, and mode"))

  ; ("vault_set", VBuiltin ("vault_set", function
      | [VVaultHandle id; key; v] ->
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        Mutex.lock shard.vs_mutex;
        Hashtbl.replace shard.vs_data k { vr_value = v; vr_expiry = None };
        Mutex.unlock shard.vs_mutex;
        VUnit
      | _ -> eval_error "vault_set: expected (VaultTable, key, value)"))

  ; ("vault_set_ttl", VBuiltin ("vault_set_ttl", function
      | [VVaultHandle id; key; v; VInt ttl_secs] ->
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        let expiry = Unix.gettimeofday () +. float_of_int ttl_secs in
        Mutex.lock shard.vs_mutex;
        Hashtbl.replace shard.vs_data k { vr_value = v; vr_expiry = Some expiry };
        Mutex.unlock shard.vs_mutex;
        VUnit
      | _ -> eval_error "vault_set_ttl: expected (VaultTable, key, value, Int)"))

  (* Atomic insert-if-absent: the read, the absence check, and the write all
     happen under one shard lock, so concurrent callers racing on the same key
     cannot both succeed — exactly one gets [true]. ttl_secs <= 0 means no
     expiry. Use as a lock / idempotency claim. *)
  ; ("vault_put_new", VBuiltin ("vault_put_new", function
      | [VVaultHandle id; key; v; VInt ttl_secs] ->
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        let expiry =
          if ttl_secs <= 0 then None
          else Some (Unix.gettimeofday () +. float_of_int ttl_secs) in
        Mutex.lock shard.vs_mutex;
        let inserted =
          match Hashtbl.find_opt shard.vs_data k with
          | Some row when vault_row_live row -> false
          | _ ->
            Hashtbl.replace shard.vs_data k { vr_value = v; vr_expiry = expiry };
            true
        in
        Mutex.unlock shard.vs_mutex;
        VBool inserted
      | _ -> eval_error "vault_put_new: expected (VaultTable, key, value, Int)"))

  (* Atomic integer increment: read-add-write under one shard lock, returning
     the new value. A missing or non-integer entry is treated as 0. Any
     existing TTL is preserved. Concurrent increments do not lose updates. *)
  ; ("vault_incr", VBuiltin ("vault_incr", function
      | [VVaultHandle id; key; VInt delta] ->
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        Mutex.lock shard.vs_mutex;
        let (cur, expiry) =
          match Hashtbl.find_opt shard.vs_data k with
          | Some row when vault_row_live row ->
            ((match row.vr_value with VInt n -> n | _ -> 0), row.vr_expiry)
          | _ -> (0, None)
        in
        let nv = cur + delta in
        Hashtbl.replace shard.vs_data k { vr_value = VInt nv; vr_expiry = expiry };
        Mutex.unlock shard.vs_mutex;
        VInt nv
      | _ -> eval_error "vault_incr: expected (VaultTable, key, Int)"))

  (* Atomic bounded list push: append [value] to the list stored at [key]
     (newest at the tail) and keep only the last [max] elements, all under one
     shard lock. A missing or non-list entry starts from the empty list; max <= 0
     keeps everything. Any existing TTL is preserved. Closes the
     get -> append -> set race for ring buffers / inboxes. *)
  ; ("vault_push_capped", VBuiltin ("vault_push_capped", function
      | [VVaultHandle id; key; value; VInt max_n] ->
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        Mutex.lock shard.vs_mutex;
        let (cur, expiry) =
          match Hashtbl.find_opt shard.vs_data k with
          | Some row when vault_row_live row -> (list_elems [] row.vr_value, row.vr_expiry)
          | _ -> ([], None)
        in
        let appended = cur @ [value] in
        let len = List.length appended in
        let capped =
          if max_n > 0 && len > max_n
          then List.filteri (fun i _ -> i >= len - max_n) appended
          else appended
        in
        let new_list =
          List.fold_right (fun x acc -> VCon ("Cons", [x; acc])) capped (VCon ("Nil", [])) in
        Hashtbl.replace shard.vs_data k { vr_value = new_list; vr_expiry = expiry };
        Mutex.unlock shard.vs_mutex;
        VUnit
      | _ -> eval_error "vault_push_capped: expected (VaultTable, key, value, Int)"))

  ; ("vault_get", VBuiltin ("vault_get", function
      | [VVaultHandle id; key] ->
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        Mutex.lock shard.vs_mutex;
        let result =
          match Hashtbl.find_opt shard.vs_data k with
          | None -> VCon ("None", [])
          | Some row when not (vault_row_live row) ->
            Hashtbl.remove shard.vs_data k;
            VCon ("None", [])
          | Some row -> VCon ("Some", [row.vr_value])
        in
        Mutex.unlock shard.vs_mutex;
        result
      | _ -> eval_error "vault_get: expected (VaultTable, key)"))

  ; ("vault_drop", VBuiltin ("vault_drop", function
      | [VVaultHandle id; key] ->
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        Mutex.lock shard.vs_mutex;
        Hashtbl.remove shard.vs_data k;
        Mutex.unlock shard.vs_mutex;
        VUnit
      | _ -> eval_error "vault_drop: expected (VaultTable, key)"))

  ; ("vault_update", VBuiltin ("vault_update", function
      | [VVaultHandle id; key; f] ->
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        (* Phase 1: read current value under lock *)
        Mutex.lock shard.vs_mutex;
        let row_opt =
          match Hashtbl.find_opt shard.vs_data k with
          | None -> None
          | Some row when not (vault_row_live row) ->
            Hashtbl.remove shard.vs_data k; None
          | Some row -> Some row
        in
        Mutex.unlock shard.vs_mutex;
        (* Phase 2: apply f OUTSIDE the lock — safe even if f calls vault ops *)
        (match row_opt with
         | None -> VUnit
         | Some row ->
           let new_val = !apply_hook f [row.vr_value] in
           (* Phase 3: commit result under lock *)
           Mutex.lock shard.vs_mutex;
           (match Hashtbl.find_opt shard.vs_data k with
            | Some r when vault_row_live r ->
              Hashtbl.replace shard.vs_data k { r with vr_value = new_val }
            | _ -> ());  (* key deleted/expired during computation — skip *)
           Mutex.unlock shard.vs_mutex;
           VUnit)
      | _ -> eval_error "vault_update: expected (VaultTable, key, fn)"))

  ; ("vault_size", VBuiltin ("vault_size", function
      | [VVaultHandle id] ->
        let tbl = vault_lookup id in
        (* Lock each shard in turn — prune expired entries while counting *)
        let count = Array.fold_left (fun acc shard ->
          Mutex.lock shard.vs_mutex;
          let n = Hashtbl.fold (fun k row c ->
            if vault_row_live row then c + 1
            else (Hashtbl.remove shard.vs_data k; c)
          ) shard.vs_data 0 in
          Mutex.unlock shard.vs_mutex;
          acc + n
        ) 0 tbl.vt_shards in
        VInt count
      | _ -> eval_error "vault_size: expected VaultTable"))

  (* vault_keys: return all live keys as a March List(String). *)
  ; ("vault_keys", VBuiltin ("vault_keys", function
      | [VVaultHandle id] ->
        let tbl = vault_lookup id in
        let keys = Array.fold_left (fun acc shard ->
          Mutex.lock shard.vs_mutex;
          let ks = Hashtbl.fold (fun k row acc ->
            if vault_row_live row then k :: acc
            else (Hashtbl.remove shard.vs_data k; acc)
          ) shard.vs_data [] in
          Mutex.unlock shard.vs_mutex;
          ks @ acc
        ) [] tbl.vt_shards in
        (* Build March linked list: Cons(k, Cons(k2, ... Nil)) *)
        List.fold_right (fun k acc ->
          VCon ("Cons", [vault_decode_key k; acc])
        ) keys (VCon ("Nil", []))
      | _ -> eval_error "vault_keys: expected VaultTable"))

  (* vault_reap / vault_close: the compiled runtime hands values a write
     displaced back to the typed caller to drop (it cannot release them
     deeply itself). Here the OCaml GC owns every value, so there is never
     anything to hand back. vault_close still retires the table: its name
     is unregistered and its data dropped. *)
  ; ("vault_reap", VBuiltin ("vault_reap", function
      | [VVaultHandle _; _key] -> VCon ("Nil", [])
      | _ -> eval_error "vault_reap: expected (VaultTable, key)"))

  ; ("vault_close", VBuiltin ("vault_close", function
      | [VVaultHandle id] ->
        (match Hashtbl.find_opt vault_registry id with
         | Some tbl ->
           (match Hashtbl.find_opt vault_name_registry (tbl.vt_name, Option.is_some tbl.vt_element_type) with
            | Some id' when id' = id -> Hashtbl.remove vault_name_registry (tbl.vt_name, Option.is_some tbl.vt_element_type)
            | _ -> ());
           Hashtbl.remove vault_registry id;
           Hashtbl.replace vault_closed id ()
         | None -> ());
        VCon ("Nil", [])
      | _ -> eval_error "vault_close: expected VaultTable"))

  ; ("vault_live_tables", VBuiltin ("vault_live_tables", function
      | [] | [VUnit] -> VInt (Hashtbl.length vault_registry)
      | _ -> eval_error "vault_live_tables: takes no arguments"))

  (* String-namespace vault helpers: accept a String namespace name and
     auto-create/find the vault by that name.  Useful for the pattern:
       ptype MyStore = { ns : String }
       Vault.ns_set(self.ns, key, value) *)
  ; ("vault_ns_set", VBuiltin ("vault_ns_set", function
      | [VString name; key; v] ->
        let id = match Hashtbl.find_opt vault_name_registry (name, false) with
          | Some id -> id
          | None ->
            let id = !vault_next_id in
            incr vault_next_id;
            let tbl = vault_make_table id name in
            Hashtbl.replace vault_registry id tbl;
            Hashtbl.replace vault_name_registry (name, false) id;
            id
        in
        let tbl = vault_lookup id in
        let k = vault_key_of_value key in
        let shard = vault_shard_for k tbl.vt_shards in
        Mutex.lock shard.vs_mutex;
        Hashtbl.replace shard.vs_data k { vr_value = v; vr_expiry = None };
        Mutex.unlock shard.vs_mutex;
        VUnit
      | _ -> eval_error "vault_ns_set: expected (String, key, value)"))

  ; ("vault_ns_get", VBuiltin ("vault_ns_get", function
      | [VString name; key] ->
        (match Hashtbl.find_opt vault_name_registry (name, false) with
         | None -> VCon ("None", [])
         | Some id ->
           let tbl = vault_lookup id in
           let k = vault_key_of_value key in
           let shard = vault_shard_for k tbl.vt_shards in
           Mutex.lock shard.vs_mutex;
           let result =
             match Hashtbl.find_opt shard.vs_data k with
             | None -> VCon ("None", [])
             | Some row when not (vault_row_live row) ->
               Hashtbl.remove shard.vs_data k;
               VCon ("None", [])
             | Some row -> VCon ("Some", [row.vr_value])
           in
           Mutex.unlock shard.vs_mutex;
           result)
      | _ -> eval_error "vault_ns_get: expected (String, key)"))

  ; ("vault_ns_drop", VBuiltin ("vault_ns_drop", function
      | [VString name; key] ->
        (match Hashtbl.find_opt vault_name_registry (name, true) with
         | None -> VUnit
         | Some id ->
           let tbl = vault_lookup id in
           let k = vault_key_of_value key in
           let shard = vault_shard_for k tbl.vt_shards in
           Mutex.lock shard.vs_mutex;
           Hashtbl.remove shard.vs_data k;
           Mutex.unlock shard.vs_mutex;
           VUnit)
      | _ -> eval_error "vault_ns_drop: expected (String, key)"))

  (* ---- Actor.call / Actor.cast ---- *)
  (* actor_cast: fire-and-forget async message to an actor. *)
  ; ("actor_cast", VBuiltin ("actor_cast", function
        | [VPid pid; msg] ->
          (match Hashtbl.find_opt actor_registry pid with
           | None -> VUnit
           | Some inst when not (mailbox_accepts inst) -> VUnit
           | Some inst ->
             (match msg with
              | VCon _ | VAtom _ -> mailbox_enqueue inst msg; VUnit
              | _ -> eval_error "actor_cast: message must be a constructor, got %s"
                       (value_to_string msg)))
        | _ -> eval_error "actor_cast: expected (Pid, message)"))
  (* actor_call: synchronous call, CANONICAL (compiled) protocol — the message
     is a zero-arg sentinel constructor whose TAG selects the receiving
     handler, and the runtime injects the caller (here: the reply ref) as
     that handler's single argument.  The handler answers with
     actor_reply(reply_to, result) / Actor.reply.  Mirrors the compiled
     runtime's march_actor_call exactly (specs/lang/actors.md "Synchronous
     Request-Reply"; the maintainer decision documents the compiled form as
     canonical — the interpreter previously wrapped the call as a 2-arg
     Call(ref, msg) needing an `on Call(ref, msg)` handler, so NO single
     example worked in both backends).  Routing:
       1. A handler NAMED like the sentinel wins (same-name sentinel types).
       2. Otherwise the sentinel's constructor INDEX within its own declared
          type selects the actor's handler at that index — the compiled
          tag-routing.  With the documented `type GetReq = GetReq` single-ctor
          sentinel this is index 0 = the actor's FIRST handler.
     Returns Ok(result) or Err(reason). *)
  (* Observe plan R4: Actor.inspect_state. A "$sys_inspect" request queued
     like any message (but past the mailbox limit), answered by the
     scheduler when it reaches it (eval.ml), so the order relative to the
     backlog is the compiled backend's. *)
  ; ("actor_inspect", VBuiltin ("actor_inspect", function
        | [VPid pid; VInt _timeout_ms] ->
          if !current_pid = Some pid then VCon ("Err", [VString "self"])
          else
            (match Hashtbl.find_opt actor_registry pid with
             | Some inst when inst.ai_alive ->
               let ref_id = !next_call_ref in
               next_call_ref := ref_id + 1;
               Queue.push (VCon ("$sys_inspect", [VInt ref_id])) inst.ai_mailbox;
               !run_scheduler_hook ();
               (match Hashtbl.find_opt pending_replies ref_id with
                | Some result ->
                  Hashtbl.remove pending_replies ref_id;
                  Hashtbl.remove pending_reply_times ref_id;
                  result
                | None -> VCon ("Err", [VString "timeout"]))
             | _ -> VCon ("Err", [VString "dead"]))
        | _ -> eval_error "actor_inspect: expected (Pid, Int)"))
  ; ("actor_call", VBuiltin ("actor_call", actor_call_impl ~typed:true "actor_call"))
  ; ("actor_call_untyped", VBuiltin ("actor_call_untyped",
                                     actor_call_impl ~typed:false "actor_call_untyped"))
  (* actor_reply: store a reply for a pending call.  Called from actor handlers. *)
  (* actor_reply_retain: the interpreter's reply refs are plain ints in a
     table, safe to hold; the compiled runtime needs a second reference. *)
  ; ("actor_reply_retain", VBuiltin ("actor_reply_retain", function
        | [VInt ref_id as v] ->
          (match Hashtbl.find_opt open_calls ref_id with
           | Some (holder, _) -> Hashtbl.replace open_calls ref_id (holder, false)
           | None -> ());
          v
        | [v] -> v
        | _ -> eval_error "actor_reply_retain: expected one argument"))
  (* A reply to a call that is no longer open (answered, abandoned, failed,
     or its caller gave up) is dropped, as in the compiled runtime. *)
  ; ("actor_reply", VBuiltin ("actor_reply", function
        | [VInt ref_id; result] ->
          if Hashtbl.mem open_calls ref_id then begin
            Hashtbl.remove open_calls ref_id;
            Hashtbl.replace pending_replies ref_id result;
            Hashtbl.replace pending_reply_times ref_id (Unix.gettimeofday () *. 1000.)
          end;
          VUnit
        | _ -> eval_error "actor_reply: expected (Int, value)"))
  ; ("actor_abandon", VBuiltin ("actor_abandon", function
        | [VInt ref_id; VString reason] ->
          open_call_fail ref_id (Call_abandoned (Some reason));
          VUnit
        | _ -> eval_error "actor_abandon: expected (reply channel, String)"))
  (* actor_send_after/actor_cancel_timer (specs/progress/2026-08-12-language-
     level-timers.md). Real wall-clock scheduling: the entry sits in
     [pending_timers] until [timer_service_tick] (called once per
     [run_scheduler] pass, i.e. from run_until_idle) observes
     [Unix.gettimeofday] has reached [tt_fire_at]. No pid-liveness check at
     schedule time — mirrors actor_cast/march_send: a dead or never-spawned
     target simply drops the message when the timer fires (checked in
     timer_service_tick, not here). Named with the "actor_" prefix (not
     bare) so the Actor.send_after/Actor.cancel_timer wrappers in
     stdlib/actor.march can reuse the friendly names without recursing into
     themselves — see typecheck.ml's identical naming-rationale comment. *)
  ; ("actor_send_after", VBuiltin ("actor_send_after", function
        | [VPid pid; msg; VInt delay_ms] ->
          let fire_at = Unix.gettimeofday () *. 1000. +. float_of_int (max 0 delay_ms) in
          let entry = { tt_fire_at = fire_at; tt_target = pid; tt_msg = msg;
                        tt_cancelled = false } in
          pending_timers := entry :: !pending_timers;
          VTimerRef entry
        | _ -> eval_error "actor_send_after: expected (Pid, message, Int)"))
  ; ("actor_cancel_timer", VBuiltin ("actor_cancel_timer", function
        | [VTimerRef entry] -> entry.tt_cancelled <- true; VUnit
        | _ -> eval_error "actor_cancel_timer: expected a TimerRef"))

  (* ── NativeArray builtins ────────────────────────────────────────────────
     Flat OCaml int/float arrays with tight-loop implementations of common
     numeric operations (sum, map, fold).  These are the fast interpreter
     path for P10 — while the March Array module uses a 32-way trie that
     cannot be vectorized, NativeArray maps directly to OCaml's native
     array type which compiles to cache-friendly sequential memory access.

     Int variants *)
  ; ("native_int_arr_make", VBuiltin ("native_int_arr_make", function
        | [VInt n; VInt init] ->
          if n < 0 then eval_error "native_int_arr_make: negative size %d" n;
          VNativeIntArr (Array.make n init)
        | _ -> eval_error "native_int_arr_make: expected (Int, Int)"))
  ; ("native_int_arr_length", VBuiltin ("native_int_arr_length", function
        | [VNativeIntArr a] -> VInt (Array.length a)
        | _ -> eval_error "native_int_arr_length: expected NativeIntArr"))
  ; ("native_int_arr_get", VBuiltin ("native_int_arr_get", function
        | [VNativeIntArr a; VInt i] ->
          if i < 0 || i >= Array.length a then
            eval_error "native_int_arr_get: index %d out of bounds (len=%d)" i (Array.length a);
          VInt a.(i)
        | _ -> eval_error "native_int_arr_get: expected (NativeIntArr, Int)"))
  ; ("native_int_arr_set", VBuiltin ("native_int_arr_set", function
        | [VNativeIntArr a; VInt i; VInt v] ->
          let n = Array.length a in
          if i < 0 || i >= n then
            eval_error "native_int_arr_set: index %d out of bounds (len=%d)" i n;
          let a' = Array.copy a in
          a'.(i) <- v;
          VNativeIntArr a'
        | _ -> eval_error "native_int_arr_set: expected (NativeIntArr, Int, Int)"))
  ; ("native_int_arr_sort", VBuiltin ("native_int_arr_sort", function
        | [VNativeIntArr a] ->
          (* Value semantics, like native_int_arr_set's arm: copy, then sort.
             The compiled backend mutates in place only when the array is
             uniquely owned, which is unobservable. Compare.compare on int is
             the same total order the C sort implements. *)
          let a' = Array.copy a in
          Array.sort compare a';
          VNativeIntArr a'
        | _ -> eval_error "native_int_arr_sort: expected NativeIntArr"))
  ; ("native_int_arr_sum", VBuiltin ("native_int_arr_sum", function
        | [VNativeIntArr a] ->
          let s = ref 0 in
          for i = 0 to Array.length a - 1 do s := !s + a.(i) done;
          VInt !s
        | _ -> eval_error "native_int_arr_sum: expected NativeIntArr"))
  ; ("native_int_arr_min", VBuiltin ("native_int_arr_min", function
        | [VNativeIntArr a] ->
          let m = ref a.(0) in
          for i = 1 to Array.length a - 1 do if a.(i) < !m then m := a.(i) done;
          VInt !m
        | _ -> eval_error "native_int_arr_min: expected NativeIntArr"))
  ; ("native_int_arr_max", VBuiltin ("native_int_arr_max", function
        | [VNativeIntArr a] ->
          let m = ref a.(0) in
          for i = 1 to Array.length a - 1 do if a.(i) > !m then m := a.(i) done;
          VInt !m
        | _ -> eval_error "native_int_arr_max: expected NativeIntArr"))
  ; ("native_int_arr_sumsq_dev", VBuiltin ("native_int_arr_sumsq_dev", function
        | [VNativeIntArr a; VFloat mean] ->
          let s = ref 0.0 in
          for i = 0 to Array.length a - 1 do
            let d = float_of_int a.(i) -. mean in
            s := !s +. d *. d
          done;
          VFloat !s
        | _ -> eval_error "native_int_arr_sumsq_dev: expected (NativeIntArr, Float)"))
  (* Stable sorts behind Array.sort_by / RRB.Vec.sort_by / sort_by_key. The
     compiled builtins (runtime/march_runtime.c march_list_stable_sort_by /
     march_list_sort_by_int_key) use a different stable algorithm; for a `<=`-style
     comparator every stable sort gives the same result, which is the parity
     the fixture test/native/array_sort_by.march checks. OCaml's stable_sort
     takes the left element when the comparison is <= 0, so `le a b` maps to
     -1 and its negation to 1: the same "take left iff le(left, right)" rule
     as the C merge. *)
  ; ("list_stable_sort_by", VBuiltin ("list_stable_sort_by", function
        | [lst; le] ->
          let rec to_ocaml = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [h; t]) -> h :: to_ocaml t
            | v -> eval_error "list_stable_sort_by: expected a list, got %s" (value_to_string v)
          in
          let cmp a b =
            match !apply_hook le [a; b] with
            | VBool true -> -1
            | VBool false -> 1
            | v -> eval_error "list_stable_sort_by: comparator returned non-Bool: %s"
                     (value_to_string v)
          in
          List.fold_right (fun x acc -> VCon ("Cons", [x; acc]))
            (List.stable_sort cmp (to_ocaml lst)) (VCon ("Nil", []))
        | _ -> eval_error "list_stable_sort_by: expected (List, fn)"))
  ; ("list_sort_by_int_key", VBuiltin ("list_sort_by_int_key", function
        | [lst; key] ->
          let rec to_ocaml = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [h; t]) -> h :: to_ocaml t
            | v -> eval_error "list_sort_by_int_key: expected a list, got %s" (value_to_string v)
          in
          let keyed = List.map (fun x ->
              match !apply_hook key [x] with
              | VInt k -> (k, x)
              | v -> eval_error "list_sort_by_int_key: key returned non-Int: %s"
                       (value_to_string v)) (to_ocaml lst) in
          List.fold_right (fun (_, x) acc -> VCon ("Cons", [x; acc]))
            (List.stable_sort (fun (a, _) (b, _) -> compare a b) keyed)
            (VCon ("Nil", []))
        | _ -> eval_error "list_sort_by_int_key: expected (List, fn)"))
  ; ("native_int_arr_map", VBuiltin ("native_int_arr_map", function
        | [VNativeIntArr a; f] ->
          let n = Array.length a in
          let b = Array.make n 0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VInt a.(i)] with
             | VInt v -> b.(i) <- v
             | v -> eval_error "native_int_arr_map: function returned non-Int: %s"
                      (value_to_string v))
          done;
          VNativeIntArr b
        | _ -> eval_error "native_int_arr_map: expected (NativeIntArr, fn)"))
  ; ("native_int_arr_map2", VBuiltin ("native_int_arr_map2", function
        | [VNativeIntArr a; VNativeIntArr b; f] ->
          let n = Array.length a in
          if Array.length b <> n then
            eval_error "native_int_arr_map2: array length mismatch (%d vs %d)" n (Array.length b);
          let out = Array.make n 0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VInt a.(i); VInt b.(i)] with
             | VInt v -> out.(i) <- v
             | v -> eval_error "native_int_arr_map2: function returned non-Int: %s"
                      (value_to_string v))
          done;
          VNativeIntArr out
        | _ -> eval_error "native_int_arr_map2: expected (NativeIntArr, NativeIntArr, fn)"))
  ; ("native_int_arr_to_float_arr", VBuiltin ("native_int_arr_to_float_arr", function
        | [VNativeIntArr a] -> VNativeFloatArr (Array.map float_of_int a)
        | _ -> eval_error "native_int_arr_to_float_arr: expected NativeIntArr"))
  ; ("native_int_arr_fold", VBuiltin ("native_int_arr_fold", function
        | [acc0; VNativeIntArr a; f] ->
          let acc = ref acc0 in
          for i = 0 to Array.length a - 1 do
            acc := !apply_hook f [!acc; VInt a.(i)]
          done;
          !acc
        | _ -> eval_error "native_int_arr_fold: expected (init, NativeIntArr, fn)"))
  ; ("native_int_arr_from_list", VBuiltin ("native_int_arr_from_list", function
        | [lst] ->
          let rec to_ocaml_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VInt h; t]) -> h :: to_ocaml_list t
            | v -> eval_error "native_int_arr_from_list: expected List(Int), got %s"
                     (value_to_string v)
          in
          VNativeIntArr (Array.of_list (to_ocaml_list lst))
        | _ -> eval_error "native_int_arr_from_list: expected List(Int)"))
  ; ("native_int_arr_to_list", VBuiltin ("native_int_arr_to_list", function
        | [VNativeIntArr a] ->
          Array.fold_right (fun x acc -> VCon ("Cons", [VInt x; acc]))
            a (VCon ("Nil", []))
        | _ -> eval_error "native_int_arr_to_list: expected NativeIntArr"))

  (* Float variants *)
  ; ("native_float_arr_make", VBuiltin ("native_float_arr_make", function
        | [VInt n; VFloat init] ->
          if n < 0 then eval_error "native_float_arr_make: negative size %d" n;
          VNativeFloatArr (Array.make n init)
        | _ -> eval_error "native_float_arr_make: expected (Int, Float)"))
  ; ("native_float_arr_length", VBuiltin ("native_float_arr_length", function
        | [VNativeFloatArr a] -> VInt (Array.length a)
        | _ -> eval_error "native_float_arr_length: expected NativeFloatArr"))
  ; ("native_float_arr_get", VBuiltin ("native_float_arr_get", function
        | [VNativeFloatArr a; VInt i] ->
          if i < 0 || i >= Array.length a then
            eval_error "native_float_arr_get: index %d out of bounds (len=%d)" i (Array.length a);
          VFloat a.(i)
        | _ -> eval_error "native_float_arr_get: expected (NativeFloatArr, Int)"))
  ; ("native_float_arr_set", VBuiltin ("native_float_arr_set", function
        | [VNativeFloatArr a; VInt i; VFloat v] ->
          let n = Array.length a in
          if i < 0 || i >= n then
            eval_error "native_float_arr_set: index %d out of bounds (len=%d)" i n;
          let a' = Array.copy a in
          a'.(i) <- v;
          VNativeFloatArr a'
        | _ -> eval_error "native_float_arr_set: expected (NativeFloatArr, Int, Float)"))
  ; ("native_float_arr_sum", VBuiltin ("native_float_arr_sum", function
        | [VNativeFloatArr a] ->
          let s = ref 0.0 in
          for i = 0 to Array.length a - 1 do s := !s +. a.(i) done;
          VFloat !s
        | _ -> eval_error "native_float_arr_sum: expected NativeFloatArr"))
  ; ("native_float_arr_sort", VBuiltin ("native_float_arr_sort", function
        | [VNativeFloatArr a] ->
          (* IEEE 754 totalOrder, the same key the C sort (nsort_f64 in
             runtime/march_runtime.c) sorts on:
               key(bits) = bits lxor ((bits asr 63) lsr 1)
             compared as a signed int64, giving
             -NaN < -Inf < ... < -0.0 < +0.0 < ... < +Inf < +NaN.
             NOT OCaml's [compare]: it puts every NaN first whatever its
             sign and ties -0.0 with 0.0, so the backends would disagree
             (test/native/native_arr_sort.march's f64 specials lines go red).
             key is an involution, so mapping it back restores the bits. *)
          let key b =
            Int64.logxor b (Int64.shift_right_logical (Int64.shift_right b 63) 1) in
          let ks = Array.map (fun f -> key (Int64.bits_of_float f)) a in
          Array.sort Int64.compare ks;
          VNativeFloatArr (Array.map (fun k -> Int64.float_of_bits (key k)) ks)
        | _ -> eval_error "native_float_arr_sort: expected NativeFloatArr"))
  ; ("native_float_arr_min", VBuiltin ("native_float_arr_min", function
        | [VNativeFloatArr a] ->
          let m = ref a.(0) in
          for i = 1 to Array.length a - 1 do if a.(i) < !m then m := a.(i) done;
          VFloat !m
        | _ -> eval_error "native_float_arr_min: expected NativeFloatArr"))
  ; ("native_float_arr_max", VBuiltin ("native_float_arr_max", function
        | [VNativeFloatArr a] ->
          let m = ref a.(0) in
          for i = 1 to Array.length a - 1 do if a.(i) > !m then m := a.(i) done;
          VFloat !m
        | _ -> eval_error "native_float_arr_max: expected NativeFloatArr"))
  ; ("native_float_arr_sumsq_dev", VBuiltin ("native_float_arr_sumsq_dev", function
        | [VNativeFloatArr a; VFloat mean] ->
          let s = ref 0.0 in
          for i = 0 to Array.length a - 1 do
            let d = a.(i) -. mean in
            s := !s +. d *. d
          done;
          VFloat !s
        | _ -> eval_error "native_float_arr_sumsq_dev: expected (NativeFloatArr, Float)"))
  ; ("native_float_arr_map", VBuiltin ("native_float_arr_map", function
        | [VNativeFloatArr a; f] ->
          let n = Array.length a in
          let b = Array.make n 0.0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VFloat a.(i)] with
             | VFloat v -> b.(i) <- v
             | v -> eval_error "native_float_arr_map: function returned non-Float: %s"
                      (value_to_string v))
          done;
          VNativeFloatArr b
        | _ -> eval_error "native_float_arr_map: expected (NativeFloatArr, fn)"))
  ; ("native_float_arr_map2", VBuiltin ("native_float_arr_map2", function
        | [VNativeFloatArr a; VNativeFloatArr b; f] ->
          let n = Array.length a in
          if Array.length b <> n then
            eval_error "native_float_arr_map2: array length mismatch (%d vs %d)" n (Array.length b);
          let out = Array.make n 0.0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VFloat a.(i); VFloat b.(i)] with
             | VFloat v -> out.(i) <- v
             | v -> eval_error "native_float_arr_map2: function returned non-Float: %s"
                      (value_to_string v))
          done;
          VNativeFloatArr out
        | _ -> eval_error "native_float_arr_map2: expected (NativeFloatArr, NativeFloatArr, fn)"))
  ; ("native_float_arr_fold", VBuiltin ("native_float_arr_fold", function
        | [acc0; VNativeFloatArr a; f] ->
          let acc = ref acc0 in
          for i = 0 to Array.length a - 1 do
            acc := !apply_hook f [!acc; VFloat a.(i)]
          done;
          !acc
        | _ -> eval_error "native_float_arr_fold: expected (init, NativeFloatArr, fn)"))
  (* native_int_arr_filter_mask(arr, bool_typed_arr) → keep elements where mask is true *)
  ; ("native_int_arr_filter_mask", VBuiltin ("native_int_arr_filter_mask", function
        | [VNativeIntArr arr; VTypedArray mask] ->
          let n = Array.length arr in
          if n <> Array.length mask then
            eval_error "native_int_arr_filter_mask: array length %d != mask length %d" n (Array.length mask);
          let kept = ref [] in
          for i = n - 1 downto 0 do
            if mask.(i) = VBool true then kept := arr.(i) :: !kept
          done;
          VNativeIntArr (Array.of_list !kept)
        | _ -> eval_error "native_int_arr_filter_mask: expected (NativeIntArr, TypedArray(Bool))"))
  (* native_float_arr_filter_mask(arr, bool_typed_arr) → keep elements where mask is true *)
  ; ("native_float_arr_filter_mask", VBuiltin ("native_float_arr_filter_mask", function
        | [VNativeFloatArr arr; VTypedArray mask] ->
          let n = Array.length arr in
          if n <> Array.length mask then
            eval_error "native_float_arr_filter_mask: array length %d != mask length %d" n (Array.length mask);
          let kept = ref [] in
          for i = n - 1 downto 0 do
            if mask.(i) = VBool true then kept := arr.(i) :: !kept
          done;
          VNativeFloatArr (Array.of_list !kept)
        | _ -> eval_error "native_float_arr_filter_mask: expected (NativeFloatArr, TypedArray(Bool))"))
  ; ("native_float_arr_from_list", VBuiltin ("native_float_arr_from_list", function
        | [lst] ->
          let rec to_ocaml_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VFloat h; t]) -> h :: to_ocaml_list t
            | v -> eval_error "native_float_arr_from_list: expected List(Float), got %s"
                     (value_to_string v)
          in
          VNativeFloatArr (Array.of_list (to_ocaml_list lst))
        | _ -> eval_error "native_float_arr_from_list: expected List(Float)"))
  ; ("native_float_arr_to_list", VBuiltin ("native_float_arr_to_list", function
        | [VNativeFloatArr a] ->
          Array.fold_right (fun x acc -> VCon ("Cons", [VFloat x; acc]))
            a (VCon ("Nil", []))
        | _ -> eval_error "native_float_arr_to_list: expected NativeFloatArr"))

  (* ── Narrow-width NativeArray families — f32 / i32 / u8 (P10 narrow types).
     Boundary rule: integer stores wrap mod 2^w two's-complement; float
     stores round to nearest-even binary32; loads widen exactly (element
     representation is already the widened form, so get/to_list/sum read
     back plain — no widening work needed).  Never trap. *)
  (* f32 *)
  ; ("native_f32_arr_make", VBuiltin ("native_f32_arr_make", function
        | [VInt n; VFloat init] ->
          if n < 0 then eval_error "native_f32_arr_make: negative size %d" n;
          VNativeF32Arr (Array.make n (f32_round init))
        | _ -> eval_error "native_f32_arr_make: expected (Int, Float)"))
  ; ("native_f32_arr_length", VBuiltin ("native_f32_arr_length", function
        | [VNativeF32Arr a] -> VInt (Array.length a)
        | _ -> eval_error "native_f32_arr_length: expected NativeF32Arr"))
  ; ("native_f32_arr_get", VBuiltin ("native_f32_arr_get", function
        | [VNativeF32Arr a; VInt i] ->
          if i < 0 || i >= Array.length a then
            eval_error "native_f32_arr_get: index %d out of bounds (len=%d)" i (Array.length a);
          VFloat a.(i)
        | _ -> eval_error "native_f32_arr_get: expected (NativeF32Arr, Int)"))
  ; ("native_f32_arr_set", VBuiltin ("native_f32_arr_set", function
        | [VNativeF32Arr a; VInt i; VFloat v] ->
          let n = Array.length a in
          if i < 0 || i >= n then
            eval_error "native_f32_arr_set: index %d out of bounds (len=%d)" i n;
          let a' = Array.copy a in
          a'.(i) <- f32_round v;
          VNativeF32Arr a'
        | _ -> eval_error "native_f32_arr_set: expected (NativeF32Arr, Int, Float)"))
  ; ("native_f32_arr_sum", VBuiltin ("native_f32_arr_sum", function
        | [VNativeF32Arr a] -> VFloat (Array.fold_left (+.) 0.0 a)
        | _ -> eval_error "native_f32_arr_sum: expected NativeF32Arr"))
  ; ("native_f32_arr_sort", VBuiltin ("native_f32_arr_sort", function
        | [VNativeF32Arr a] ->
          (* binary32 totalOrder, the same key the C sort (nsort_f32 in
             runtime/march_runtime.c) sorts on:
               key(bits) = bits lxor ((bits asr 31) lsr 1)   (on 32 bits)
             compared as a signed int32, giving
             -NaN < -Inf < ... < -0.0 < +0.0 < ... < +Inf < +NaN.
             NOT OCaml's [compare] (every NaN first, -0.0 tied with 0.0).
             Elements are already binary32 values held as doubles, so
             Int32.bits_of_float is exact, NaN sign included, and key is an
             involution, so mapping it back restores the bits. *)
          let key b =
            Int32.logxor b (Int32.shift_right_logical (Int32.shift_right b 31) 1) in
          let ks = Array.map (fun f -> key (Int32.bits_of_float f)) a in
          Array.sort Int32.compare ks;
          VNativeF32Arr (Array.map (fun k -> Int32.float_of_bits (key k)) ks)
        | _ -> eval_error "native_f32_arr_sort: expected NativeF32Arr"))
  ; ("native_f32_arr_map", VBuiltin ("native_f32_arr_map", function
        | [VNativeF32Arr a; f] ->
          let n = Array.length a in
          let b = Array.make n 0.0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VFloat a.(i)] with
             | VFloat v -> b.(i) <- f32_round v
             | v -> eval_error "native_f32_arr_map: function returned non-Float: %s"
                      (value_to_string v))
          done;
          VNativeF32Arr b
        | _ -> eval_error "native_f32_arr_map: expected (NativeF32Arr, fn)"))
  ; ("native_f32_arr_map2", VBuiltin ("native_f32_arr_map2", function
        | [VNativeF32Arr a; VNativeF32Arr b; f] ->
          let n = Array.length a in
          if Array.length b <> n then
            eval_error "native_f32_arr_map2: array length mismatch (%d vs %d)" n (Array.length b);
          let out = Array.make n 0.0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VFloat a.(i); VFloat b.(i)] with
             | VFloat v -> out.(i) <- f32_round v
             | v -> eval_error "native_f32_arr_map2: function returned non-Float: %s"
                      (value_to_string v))
          done;
          VNativeF32Arr out
        | _ -> eval_error "native_f32_arr_map2: expected (NativeF32Arr, NativeF32Arr, fn)"))
  ; ("native_f32_arr_fold", VBuiltin ("native_f32_arr_fold", function
        | [acc0; VNativeF32Arr a; f] ->
          let acc = ref acc0 in
          for i = 0 to Array.length a - 1 do
            acc := !apply_hook f [!acc; VFloat a.(i)]
          done;
          !acc
        | _ -> eval_error "native_f32_arr_fold: expected (init, NativeF32Arr, fn)"))
  ; ("native_f32_arr_from_list", VBuiltin ("native_f32_arr_from_list", function
        | [lst] ->
          let rec to_ocaml_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VFloat h; t]) -> h :: to_ocaml_list t
            | v -> eval_error "native_f32_arr_from_list: expected List(Float), got %s"
                     (value_to_string v)
          in
          VNativeF32Arr (Array.of_list (List.map f32_round (to_ocaml_list lst)))
        | _ -> eval_error "native_f32_arr_from_list: expected List(Float)"))
  ; ("native_f32_arr_to_list", VBuiltin ("native_f32_arr_to_list", function
        | [VNativeF32Arr a] ->
          Array.fold_right (fun x acc -> VCon ("Cons", [VFloat x; acc]))
            a (VCon ("Nil", []))
        | _ -> eval_error "native_f32_arr_to_list: expected NativeF32Arr"))

  (* i32 *)
  ; ("native_i32_arr_make", VBuiltin ("native_i32_arr_make", function
        | [VInt n; VInt init] ->
          if n < 0 then eval_error "native_i32_arr_make: negative size %d" n;
          VNativeI32Arr (Array.make n (i32_wrap init))
        | _ -> eval_error "native_i32_arr_make: expected (Int, Int)"))
  ; ("native_i32_arr_length", VBuiltin ("native_i32_arr_length", function
        | [VNativeI32Arr a] -> VInt (Array.length a)
        | _ -> eval_error "native_i32_arr_length: expected NativeI32Arr"))
  ; ("native_i32_arr_get", VBuiltin ("native_i32_arr_get", function
        | [VNativeI32Arr a; VInt i] ->
          if i < 0 || i >= Array.length a then
            eval_error "native_i32_arr_get: index %d out of bounds (len=%d)" i (Array.length a);
          VInt a.(i)
        | _ -> eval_error "native_i32_arr_get: expected (NativeI32Arr, Int)"))
  ; ("native_i32_arr_set", VBuiltin ("native_i32_arr_set", function
        | [VNativeI32Arr a; VInt i; VInt v] ->
          let n = Array.length a in
          if i < 0 || i >= n then
            eval_error "native_i32_arr_set: index %d out of bounds (len=%d)" i n;
          let a' = Array.copy a in
          a'.(i) <- i32_wrap v;
          VNativeI32Arr a'
        | _ -> eval_error "native_i32_arr_set: expected (NativeI32Arr, Int, Int)"))
  ; ("native_i32_arr_sum", VBuiltin ("native_i32_arr_sum", function
        | [VNativeI32Arr a] -> VInt (Array.fold_left (+) 0 a)
        | _ -> eval_error "native_i32_arr_sum: expected NativeI32Arr"))
  ; ("native_i32_arr_sort", VBuiltin ("native_i32_arr_sort", function
        | [VNativeI32Arr a] ->
          (* Value semantics, like native_int_arr_sort's arm. Elements are
             already wrapped to the i32 range, so Int.compare is the same
             order as the C sort's signed int32_t compare. *)
          let a' = Array.copy a in
          Array.sort Int.compare a';
          VNativeI32Arr a'
        | _ -> eval_error "native_i32_arr_sort: expected NativeI32Arr"))
  ; ("native_i32_arr_map", VBuiltin ("native_i32_arr_map", function
        | [VNativeI32Arr a; f] ->
          let n = Array.length a in
          let b = Array.make n 0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VInt a.(i)] with
             | VInt v -> b.(i) <- i32_wrap v
             | v -> eval_error "native_i32_arr_map: function returned non-Int: %s"
                      (value_to_string v))
          done;
          VNativeI32Arr b
        | _ -> eval_error "native_i32_arr_map: expected (NativeI32Arr, fn)"))
  ; ("native_i32_arr_map2", VBuiltin ("native_i32_arr_map2", function
        | [VNativeI32Arr a; VNativeI32Arr b; f] ->
          let n = Array.length a in
          if Array.length b <> n then
            eval_error "native_i32_arr_map2: array length mismatch (%d vs %d)" n (Array.length b);
          let out = Array.make n 0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VInt a.(i); VInt b.(i)] with
             | VInt v -> out.(i) <- i32_wrap v
             | v -> eval_error "native_i32_arr_map2: function returned non-Int: %s"
                      (value_to_string v))
          done;
          VNativeI32Arr out
        | _ -> eval_error "native_i32_arr_map2: expected (NativeI32Arr, NativeI32Arr, fn)"))
  ; ("native_i32_arr_fold", VBuiltin ("native_i32_arr_fold", function
        | [acc0; VNativeI32Arr a; f] ->
          let acc = ref acc0 in
          for i = 0 to Array.length a - 1 do
            acc := !apply_hook f [!acc; VInt a.(i)]
          done;
          !acc
        | _ -> eval_error "native_i32_arr_fold: expected (init, NativeI32Arr, fn)"))
  ; ("native_i32_arr_from_list", VBuiltin ("native_i32_arr_from_list", function
        | [lst] ->
          let rec to_ocaml_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VInt h; t]) -> h :: to_ocaml_list t
            | v -> eval_error "native_i32_arr_from_list: expected List(Int), got %s"
                     (value_to_string v)
          in
          VNativeI32Arr (Array.of_list (List.map i32_wrap (to_ocaml_list lst)))
        | _ -> eval_error "native_i32_arr_from_list: expected List(Int)"))
  ; ("native_i32_arr_to_list", VBuiltin ("native_i32_arr_to_list", function
        | [VNativeI32Arr a] ->
          Array.fold_right (fun x acc -> VCon ("Cons", [VInt x; acc]))
            a (VCon ("Nil", []))
        | _ -> eval_error "native_i32_arr_to_list: expected NativeI32Arr"))

  (* u8 *)
  ; ("native_u8_arr_make", VBuiltin ("native_u8_arr_make", function
        | [VInt n; VInt init] ->
          if n < 0 then eval_error "native_u8_arr_make: negative size %d" n;
          VNativeU8Arr (Array.make n (u8_wrap init))
        | _ -> eval_error "native_u8_arr_make: expected (Int, Int)"))
  ; ("native_u8_arr_length", VBuiltin ("native_u8_arr_length", function
        | [VNativeU8Arr a] -> VInt (Array.length a)
        | _ -> eval_error "native_u8_arr_length: expected NativeU8Arr"))
  ; ("native_u8_arr_get", VBuiltin ("native_u8_arr_get", function
        | [VNativeU8Arr a; VInt i] ->
          if i < 0 || i >= Array.length a then
            eval_error "native_u8_arr_get: index %d out of bounds (len=%d)" i (Array.length a);
          VInt a.(i)
        | _ -> eval_error "native_u8_arr_get: expected (NativeU8Arr, Int)"))
  ; ("native_u8_arr_set", VBuiltin ("native_u8_arr_set", function
        | [VNativeU8Arr a; VInt i; VInt v] ->
          let n = Array.length a in
          if i < 0 || i >= n then
            eval_error "native_u8_arr_set: index %d out of bounds (len=%d)" i n;
          let a' = Array.copy a in
          a'.(i) <- u8_wrap v;
          VNativeU8Arr a'
        | _ -> eval_error "native_u8_arr_set: expected (NativeU8Arr, Int, Int)"))
  ; ("native_u8_arr_sum", VBuiltin ("native_u8_arr_sum", function
        | [VNativeU8Arr a] -> VInt (Array.fold_left (+) 0 a)
        | _ -> eval_error "native_u8_arr_sum: expected NativeU8Arr"))
  ; ("native_u8_arr_sort", VBuiltin ("native_u8_arr_sort", function
        | [VNativeU8Arr a] ->
          (* The C side is a counting sort; any correct sort agrees with it
             on integers in 0..255. *)
          let a' = Array.copy a in
          Array.sort Int.compare a';
          VNativeU8Arr a'
        | _ -> eval_error "native_u8_arr_sort: expected NativeU8Arr"))
  ; ("native_u8_arr_map", VBuiltin ("native_u8_arr_map", function
        | [VNativeU8Arr a; f] ->
          let n = Array.length a in
          let b = Array.make n 0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VInt a.(i)] with
             | VInt v -> b.(i) <- u8_wrap v
             | v -> eval_error "native_u8_arr_map: function returned non-Int: %s"
                      (value_to_string v))
          done;
          VNativeU8Arr b
        | _ -> eval_error "native_u8_arr_map: expected (NativeU8Arr, fn)"))
  ; ("native_u8_arr_map2", VBuiltin ("native_u8_arr_map2", function
        | [VNativeU8Arr a; VNativeU8Arr b; f] ->
          let n = Array.length a in
          if Array.length b <> n then
            eval_error "native_u8_arr_map2: array length mismatch (%d vs %d)" n (Array.length b);
          let out = Array.make n 0 in
          for i = 0 to n - 1 do
            (match !apply_hook f [VInt a.(i); VInt b.(i)] with
             | VInt v -> out.(i) <- u8_wrap v
             | v -> eval_error "native_u8_arr_map2: function returned non-Int: %s"
                      (value_to_string v))
          done;
          VNativeU8Arr out
        | _ -> eval_error "native_u8_arr_map2: expected (NativeU8Arr, NativeU8Arr, fn)"))
  ; ("native_u8_arr_fold", VBuiltin ("native_u8_arr_fold", function
        | [acc0; VNativeU8Arr a; f] ->
          let acc = ref acc0 in
          for i = 0 to Array.length a - 1 do
            acc := !apply_hook f [!acc; VInt a.(i)]
          done;
          !acc
        | _ -> eval_error "native_u8_arr_fold: expected (init, NativeU8Arr, fn)"))
  ; ("native_u8_arr_from_list", VBuiltin ("native_u8_arr_from_list", function
        | [lst] ->
          let rec to_ocaml_list = function
            | VCon ("Nil", []) -> []
            | VCon ("Cons", [VInt h; t]) -> h :: to_ocaml_list t
            | v -> eval_error "native_u8_arr_from_list: expected List(Int), got %s"
                     (value_to_string v)
          in
          VNativeU8Arr (Array.of_list (List.map u8_wrap (to_ocaml_list lst)))
        | _ -> eval_error "native_u8_arr_from_list: expected List(Int)"))
  ; ("native_u8_arr_to_list", VBuiltin ("native_u8_arr_to_list", function
        | [VNativeU8Arr a] ->
          Array.fold_right (fun x acc -> VCon ("Cons", [VInt x; acc]))
            a (VCon ("Nil", []))
        | _ -> eval_error "native_u8_arr_to_list: expected NativeU8Arr"))

  (* Conversions — Array.map one-liners; destination narrowing applied,
     widening directions copy verbatim. *)
  ; ("native_float_to_f32_arr", VBuiltin ("native_float_to_f32_arr", function
        | [VNativeFloatArr a] -> VNativeF32Arr (Array.map f32_round a)
        | _ -> eval_error "native_float_to_f32_arr: expected NativeFloatArr"))
  ; ("native_f32_to_float_arr", VBuiltin ("native_f32_to_float_arr", function
        | [VNativeF32Arr a] -> VNativeFloatArr (Array.copy a)
        | _ -> eval_error "native_f32_to_float_arr: expected NativeF32Arr"))
  ; ("native_int_to_i32_arr", VBuiltin ("native_int_to_i32_arr", function
        | [VNativeIntArr a] -> VNativeI32Arr (Array.map i32_wrap a)
        | _ -> eval_error "native_int_to_i32_arr: expected NativeIntArr"))
  ; ("native_i32_to_int_arr", VBuiltin ("native_i32_to_int_arr", function
        | [VNativeI32Arr a] -> VNativeIntArr (Array.copy a)
        | _ -> eval_error "native_i32_to_int_arr: expected NativeI32Arr"))
  ; ("native_int_to_u8_arr", VBuiltin ("native_int_to_u8_arr", function
        | [VNativeIntArr a] -> VNativeU8Arr (Array.map u8_wrap a)
        | _ -> eval_error "native_int_to_u8_arr: expected NativeIntArr"))
  ; ("native_u8_to_int_arr", VBuiltin ("native_u8_to_int_arr", function
        | [VNativeU8Arr a] -> VNativeIntArr (Array.copy a)
        | _ -> eval_error "native_u8_to_int_arr: expected NativeU8Arr"))
  ; ("native_i32_to_f32_arr", VBuiltin ("native_i32_to_f32_arr", function
        | [VNativeI32Arr a] -> VNativeF32Arr (Array.map (fun v -> f32_round (float_of_int v)) a)
        | _ -> eval_error "native_i32_to_f32_arr: expected NativeI32Arr"))
  ; ("native_u8_to_f32_arr", VBuiltin ("native_u8_to_f32_arr", function
        | [VNativeU8Arr a] -> VNativeF32Arr (Array.map (fun v -> f32_round (float_of_int v)) a)
        | _ -> eval_error "native_u8_to_f32_arr: expected NativeU8Arr"))

  (* ── Simd — explicit 128-bit SIMD vector types (F32x4/F64x2/I32x4/I64x2/U8x16).
     127 builtins per the op grid in
     docs/superpowers/plans/2026-08-10-simd-vector-types.md (Global
     Constraints). Interpreter-path only here; compiled (LLVM) support is a
     later task. ── *)

  (* ── F32x4 ── *)
  ; ("simd_f32x4_splat", VBuiltin ("simd_f32x4_splat", function
        | [VFloat v] -> VF32x4 (Array.make 4 (f32_round v))
        | _ -> eval_error "simd_f32x4_splat: bad arguments"))
  ; ("simd_f32x4_make", VBuiltin ("simd_f32x4_make", function
        | [VFloat v0; VFloat v1; VFloat v2; VFloat v3] -> VF32x4 [| f32_round v0; f32_round v1; f32_round v2; f32_round v3 |]
        | _ -> eval_error "simd_f32x4_make: bad arguments"))
  ; ("simd_f32x4_extract", VBuiltin ("simd_f32x4_extract", function
        | [VF32x4 a; VInt i] ->
          if i < 0 || i >= 4 then
            eval_error "simd_f32x4_extract: lane %d out of range (0..3)" i;
          VFloat a.(i)
        | _ -> eval_error "simd_f32x4_extract: bad arguments"))
  ; ("simd_f32x4_replace", VBuiltin ("simd_f32x4_replace", function
        | [VF32x4 a; VInt i; VFloat x] ->
          if i < 0 || i >= 4 then
            eval_error "simd_f32x4_replace: lane %d out of range (0..3)" i;
          let a' = Array.copy a in
          a'.(i) <- f32_round x;
          VF32x4 a'
        | _ -> eval_error "simd_f32x4_replace: bad arguments"))
  ; ("simd_f32x4_load", VBuiltin ("simd_f32x4_load", function
        | [VNativeF32Arr arr; VInt i] ->
          simd_bounds_check "simd_f32x4_load" i 4 (Array.length arr);
          VF32x4 (Array.sub arr i 4)
        | _ -> eval_error "simd_f32x4_load: bad arguments"))
  ; ("simd_f32x4_store", VBuiltin ("simd_f32x4_store", function
        | [VNativeF32Arr arr; VInt i; VF32x4 v] ->
          simd_bounds_check "simd_f32x4_store" i 4 (Array.length arr);
          let arr' = Array.copy arr in
          Array.blit v 0 arr' i 4;
          VNativeF32Arr arr'
        | _ -> eval_error "simd_f32x4_store: bad arguments"))
  ; ("simd_f32x4_eq", VBuiltin ("simd_f32x4_eq", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> if a.(i) = b.(i) then simd_f32_allones else simd_f32_zero))
        | _ -> eval_error "simd_f32x4_eq: bad arguments"))
  ; ("simd_f32x4_lt", VBuiltin ("simd_f32x4_lt", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> if a.(i) < b.(i) then simd_f32_allones else simd_f32_zero))
        | _ -> eval_error "simd_f32x4_lt: bad arguments"))
  ; ("simd_f32x4_gt", VBuiltin ("simd_f32x4_gt", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> if a.(i) > b.(i) then simd_f32_allones else simd_f32_zero))
        | _ -> eval_error "simd_f32x4_gt: bad arguments"))
  ; ("simd_f32x4_and", VBuiltin ("simd_f32x4_and", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> simd_f32_and a.(i) b.(i)))
        | _ -> eval_error "simd_f32x4_and: bad arguments"))
  ; ("simd_f32x4_or", VBuiltin ("simd_f32x4_or", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> simd_f32_or a.(i) b.(i)))
        | _ -> eval_error "simd_f32x4_or: bad arguments"))
  ; ("simd_f32x4_xor", VBuiltin ("simd_f32x4_xor", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> simd_f32_xor a.(i) b.(i)))
        | _ -> eval_error "simd_f32x4_xor: bad arguments"))
  ; ("simd_f32x4_not", VBuiltin ("simd_f32x4_not", function
        | [VF32x4 a] -> VF32x4 (Array.map simd_f32_not a)
        | _ -> eval_error "simd_f32x4_not: bad arguments"))
  ; ("simd_f32x4_select", VBuiltin ("simd_f32x4_select", function
        | [VF32x4 m; VF32x4 a; VF32x4 b] ->
          VF32x4 (simd_select simd_f32_is_highbit m a b)
        | _ -> eval_error "simd_f32x4_select: bad arguments"))
  ; ("simd_f32x4_any", VBuiltin ("simd_f32x4_any", function
        | [VF32x4 a] -> VBool (simd_any simd_f32_is_highbit a)
        | _ -> eval_error "simd_f32x4_any: bad arguments"))
  ; ("simd_f32x4_all", VBuiltin ("simd_f32x4_all", function
        | [VF32x4 a] -> VBool (simd_all simd_f32_is_highbit a)
        | _ -> eval_error "simd_f32x4_all: bad arguments"))
  ; ("simd_f32x4_first_set", VBuiltin ("simd_f32x4_first_set", function
        | [VF32x4 a] -> VInt (simd_first_set simd_f32_is_highbit a)
        | _ -> eval_error "simd_f32x4_first_set: bad arguments"))
  ; ("simd_f32x4_add", VBuiltin ("simd_f32x4_add", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> f32_round (a.(i) +. b.(i))))
        | _ -> eval_error "simd_f32x4_add: bad arguments"))
  ; ("simd_f32x4_sub", VBuiltin ("simd_f32x4_sub", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> f32_round (a.(i) -. b.(i))))
        | _ -> eval_error "simd_f32x4_sub: bad arguments"))
  ; ("simd_f32x4_mul", VBuiltin ("simd_f32x4_mul", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> f32_round (a.(i) *. b.(i))))
        | _ -> eval_error "simd_f32x4_mul: bad arguments"))
  ; ("simd_f32x4_div", VBuiltin ("simd_f32x4_div", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> f32_round (a.(i) /. b.(i))))
        | _ -> eval_error "simd_f32x4_div: bad arguments"))
  ; ("simd_f32x4_min", VBuiltin ("simd_f32x4_min", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> f32_round (simd_minnum_f a.(i) b.(i))))
        | _ -> eval_error "simd_f32x4_min: bad arguments"))
  ; ("simd_f32x4_max", VBuiltin ("simd_f32x4_max", function
        | [VF32x4 a; VF32x4 b] ->
          VF32x4 (Array.init 4 (fun i -> f32_round (simd_maxnum_f a.(i) b.(i))))
        | _ -> eval_error "simd_f32x4_max: bad arguments"))
  (* f32x4 fma runs the SAME operation as the compiled path by construction:
     [fma32_single_round] is a single-rounded binary32 fused multiply-add
     (round-to-odd emulation; see its definition above), bit-identical to
     llvm_emit.ml's llvm.fma.v4f32. The old formula here,
     [f32_round (Float.fma a b c)], was binary64-fused then narrowed -- two
     roundings -- and diverged in the last ulp (~1 random triple in 20M);
     test t15 in test/test_stdlib_suite.ml pins the boundary triples and
     test/native/simd_fma_fuzz.march is the compiled-vs-interpreted fuzz.
     f64x2 below needs no emulation (Float.fma IS binary64-fused). *)
  ; ("simd_f32x4_fma", VBuiltin ("simd_f32x4_fma", function
        | [VF32x4 a; VF32x4 b; VF32x4 c] ->
          VF32x4 (Array.init 4 (fun i -> fma32_single_round a.(i) b.(i) c.(i)))
        | _ -> eval_error "simd_f32x4_fma: bad arguments"))
  ; ("simd_f32x4_sqrt", VBuiltin ("simd_f32x4_sqrt", function
        | [VF32x4 a] -> VF32x4 (Array.map (fun x -> f32_round (sqrt x)) a)
        | _ -> eval_error "simd_f32x4_sqrt: bad arguments"))
  ; ("simd_f32x4_sum", VBuiltin ("simd_f32x4_sum", function
        | [VF32x4 a] -> VFloat (Array.fold_left (+.) 0.0 a)
        | _ -> eval_error "simd_f32x4_sum: bad arguments"))
  ; ("simd_f32x4_hmin", VBuiltin ("simd_f32x4_hmin", function
        | [VF32x4 a] -> VFloat (simd_hfold simd_minnum_f a)
        | _ -> eval_error "simd_f32x4_hmin: bad arguments"))
  ; ("simd_f32x4_hmax", VBuiltin ("simd_f32x4_hmax", function
        | [VF32x4 a] -> VFloat (simd_hfold simd_maxnum_f a)
        | _ -> eval_error "simd_f32x4_hmax: bad arguments"))

  (* ── F64x2 ── *)
  ; ("simd_f64x2_splat", VBuiltin ("simd_f64x2_splat", function
        | [VFloat v] -> VF64x2 (Array.make 2 v)
        | _ -> eval_error "simd_f64x2_splat: bad arguments"))
  ; ("simd_f64x2_make", VBuiltin ("simd_f64x2_make", function
        | [VFloat v0; VFloat v1] -> VF64x2 [| v0; v1 |]
        | _ -> eval_error "simd_f64x2_make: bad arguments"))
  ; ("simd_f64x2_extract", VBuiltin ("simd_f64x2_extract", function
        | [VF64x2 a; VInt i] ->
          if i < 0 || i >= 2 then
            eval_error "simd_f64x2_extract: lane %d out of range (0..1)" i;
          VFloat a.(i)
        | _ -> eval_error "simd_f64x2_extract: bad arguments"))
  ; ("simd_f64x2_replace", VBuiltin ("simd_f64x2_replace", function
        | [VF64x2 a; VInt i; VFloat x] ->
          if i < 0 || i >= 2 then
            eval_error "simd_f64x2_replace: lane %d out of range (0..1)" i;
          let a' = Array.copy a in
          a'.(i) <- x;
          VF64x2 a'
        | _ -> eval_error "simd_f64x2_replace: bad arguments"))
  ; ("simd_f64x2_load", VBuiltin ("simd_f64x2_load", function
        | [VNativeFloatArr arr; VInt i] ->
          simd_bounds_check "simd_f64x2_load" i 2 (Array.length arr);
          VF64x2 (Array.sub arr i 2)
        | _ -> eval_error "simd_f64x2_load: bad arguments"))
  ; ("simd_f64x2_store", VBuiltin ("simd_f64x2_store", function
        | [VNativeFloatArr arr; VInt i; VF64x2 v] ->
          simd_bounds_check "simd_f64x2_store" i 2 (Array.length arr);
          let arr' = Array.copy arr in
          Array.blit v 0 arr' i 2;
          VNativeFloatArr arr'
        | _ -> eval_error "simd_f64x2_store: bad arguments"))
  ; ("simd_f64x2_eq", VBuiltin ("simd_f64x2_eq", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> if a.(i) = b.(i) then simd_f64_allones else simd_f64_zero))
        | _ -> eval_error "simd_f64x2_eq: bad arguments"))
  ; ("simd_f64x2_lt", VBuiltin ("simd_f64x2_lt", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> if a.(i) < b.(i) then simd_f64_allones else simd_f64_zero))
        | _ -> eval_error "simd_f64x2_lt: bad arguments"))
  ; ("simd_f64x2_gt", VBuiltin ("simd_f64x2_gt", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> if a.(i) > b.(i) then simd_f64_allones else simd_f64_zero))
        | _ -> eval_error "simd_f64x2_gt: bad arguments"))
  ; ("simd_f64x2_and", VBuiltin ("simd_f64x2_and", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> simd_f64_and a.(i) b.(i)))
        | _ -> eval_error "simd_f64x2_and: bad arguments"))
  ; ("simd_f64x2_or", VBuiltin ("simd_f64x2_or", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> simd_f64_or a.(i) b.(i)))
        | _ -> eval_error "simd_f64x2_or: bad arguments"))
  ; ("simd_f64x2_xor", VBuiltin ("simd_f64x2_xor", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> simd_f64_xor a.(i) b.(i)))
        | _ -> eval_error "simd_f64x2_xor: bad arguments"))
  ; ("simd_f64x2_not", VBuiltin ("simd_f64x2_not", function
        | [VF64x2 a] -> VF64x2 (Array.map simd_f64_not a)
        | _ -> eval_error "simd_f64x2_not: bad arguments"))
  ; ("simd_f64x2_select", VBuiltin ("simd_f64x2_select", function
        | [VF64x2 m; VF64x2 a; VF64x2 b] ->
          VF64x2 (simd_select simd_f64_is_highbit m a b)
        | _ -> eval_error "simd_f64x2_select: bad arguments"))
  ; ("simd_f64x2_any", VBuiltin ("simd_f64x2_any", function
        | [VF64x2 a] -> VBool (simd_any simd_f64_is_highbit a)
        | _ -> eval_error "simd_f64x2_any: bad arguments"))
  ; ("simd_f64x2_all", VBuiltin ("simd_f64x2_all", function
        | [VF64x2 a] -> VBool (simd_all simd_f64_is_highbit a)
        | _ -> eval_error "simd_f64x2_all: bad arguments"))
  ; ("simd_f64x2_first_set", VBuiltin ("simd_f64x2_first_set", function
        | [VF64x2 a] -> VInt (simd_first_set simd_f64_is_highbit a)
        | _ -> eval_error "simd_f64x2_first_set: bad arguments"))
  ; ("simd_f64x2_add", VBuiltin ("simd_f64x2_add", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> a.(i) +. b.(i)))
        | _ -> eval_error "simd_f64x2_add: bad arguments"))
  ; ("simd_f64x2_sub", VBuiltin ("simd_f64x2_sub", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> a.(i) -. b.(i)))
        | _ -> eval_error "simd_f64x2_sub: bad arguments"))
  ; ("simd_f64x2_mul", VBuiltin ("simd_f64x2_mul", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> a.(i) *. b.(i)))
        | _ -> eval_error "simd_f64x2_mul: bad arguments"))
  ; ("simd_f64x2_div", VBuiltin ("simd_f64x2_div", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> a.(i) /. b.(i)))
        | _ -> eval_error "simd_f64x2_div: bad arguments"))
  ; ("simd_f64x2_min", VBuiltin ("simd_f64x2_min", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> simd_minnum_f a.(i) b.(i)))
        | _ -> eval_error "simd_f64x2_min: bad arguments"))
  ; ("simd_f64x2_max", VBuiltin ("simd_f64x2_max", function
        | [VF64x2 a; VF64x2 b] ->
          VF64x2 (Array.init 2 (fun i -> simd_maxnum_f a.(i) b.(i)))
        | _ -> eval_error "simd_f64x2_max: bad arguments"))
  ; ("simd_f64x2_fma", VBuiltin ("simd_f64x2_fma", function
        | [VF64x2 a; VF64x2 b; VF64x2 c] ->
          VF64x2 (Array.init 2 (fun i -> Float.fma a.(i) b.(i) c.(i)))
        | _ -> eval_error "simd_f64x2_fma: bad arguments"))
  ; ("simd_f64x2_sqrt", VBuiltin ("simd_f64x2_sqrt", function
        | [VF64x2 a] -> VF64x2 (Array.map (fun x -> sqrt x) a)
        | _ -> eval_error "simd_f64x2_sqrt: bad arguments"))
  ; ("simd_f64x2_sum", VBuiltin ("simd_f64x2_sum", function
        | [VF64x2 a] -> VFloat (Array.fold_left (+.) 0.0 a)
        | _ -> eval_error "simd_f64x2_sum: bad arguments"))
  ; ("simd_f64x2_hmin", VBuiltin ("simd_f64x2_hmin", function
        | [VF64x2 a] -> VFloat (simd_hfold simd_minnum_f a)
        | _ -> eval_error "simd_f64x2_hmin: bad arguments"))
  ; ("simd_f64x2_hmax", VBuiltin ("simd_f64x2_hmax", function
        | [VF64x2 a] -> VFloat (simd_hfold simd_maxnum_f a)
        | _ -> eval_error "simd_f64x2_hmax: bad arguments"))

  (* ── I32x4 ── *)
  ; ("simd_i32x4_splat", VBuiltin ("simd_i32x4_splat", function
        | [VInt v] -> VI32x4 (Array.make 4 (i32_wrap v))
        | _ -> eval_error "simd_i32x4_splat: bad arguments"))
  ; ("simd_i32x4_make", VBuiltin ("simd_i32x4_make", function
        | [VInt v0; VInt v1; VInt v2; VInt v3] -> VI32x4 [| i32_wrap v0; i32_wrap v1; i32_wrap v2; i32_wrap v3 |]
        | _ -> eval_error "simd_i32x4_make: bad arguments"))
  ; ("simd_i32x4_extract", VBuiltin ("simd_i32x4_extract", function
        | [VI32x4 a; VInt i] ->
          if i < 0 || i >= 4 then
            eval_error "simd_i32x4_extract: lane %d out of range (0..3)" i;
          VInt a.(i)
        | _ -> eval_error "simd_i32x4_extract: bad arguments"))
  ; ("simd_i32x4_replace", VBuiltin ("simd_i32x4_replace", function
        | [VI32x4 a; VInt i; VInt x] ->
          if i < 0 || i >= 4 then
            eval_error "simd_i32x4_replace: lane %d out of range (0..3)" i;
          let a' = Array.copy a in
          a'.(i) <- i32_wrap x;
          VI32x4 a'
        | _ -> eval_error "simd_i32x4_replace: bad arguments"))
  ; ("simd_i32x4_load", VBuiltin ("simd_i32x4_load", function
        | [VNativeI32Arr arr; VInt i] ->
          simd_bounds_check "simd_i32x4_load" i 4 (Array.length arr);
          VI32x4 (Array.sub arr i 4)
        | _ -> eval_error "simd_i32x4_load: bad arguments"))
  ; ("simd_i32x4_store", VBuiltin ("simd_i32x4_store", function
        | [VNativeI32Arr arr; VInt i; VI32x4 v] ->
          simd_bounds_check "simd_i32x4_store" i 4 (Array.length arr);
          let arr' = Array.copy arr in
          Array.blit v 0 arr' i 4;
          VNativeI32Arr arr'
        | _ -> eval_error "simd_i32x4_store: bad arguments"))
  ; ("simd_i32x4_eq", VBuiltin ("simd_i32x4_eq", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> if a.(i) = b.(i) then -1 else 0))
        | _ -> eval_error "simd_i32x4_eq: bad arguments"))
  ; ("simd_i32x4_lt", VBuiltin ("simd_i32x4_lt", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> if a.(i) < b.(i) then -1 else 0))
        | _ -> eval_error "simd_i32x4_lt: bad arguments"))
  ; ("simd_i32x4_gt", VBuiltin ("simd_i32x4_gt", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> if a.(i) > b.(i) then -1 else 0))
        | _ -> eval_error "simd_i32x4_gt: bad arguments"))
  ; ("simd_i32x4_and", VBuiltin ("simd_i32x4_and", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> i32_wrap (a.(i) land b.(i))))
        | _ -> eval_error "simd_i32x4_and: bad arguments"))
  ; ("simd_i32x4_or", VBuiltin ("simd_i32x4_or", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> i32_wrap (a.(i) lor b.(i))))
        | _ -> eval_error "simd_i32x4_or: bad arguments"))
  ; ("simd_i32x4_xor", VBuiltin ("simd_i32x4_xor", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> i32_wrap (a.(i) lxor b.(i))))
        | _ -> eval_error "simd_i32x4_xor: bad arguments"))
  ; ("simd_i32x4_not", VBuiltin ("simd_i32x4_not", function
        | [VI32x4 a] -> VI32x4 (Array.map (fun x -> i32_wrap (lnot x)) a)
        | _ -> eval_error "simd_i32x4_not: bad arguments"))
  ; ("simd_i32x4_select", VBuiltin ("simd_i32x4_select", function
        | [VI32x4 m; VI32x4 a; VI32x4 b] ->
          VI32x4 (simd_select simd_i32_is_highbit m a b)
        | _ -> eval_error "simd_i32x4_select: bad arguments"))
  ; ("simd_i32x4_any", VBuiltin ("simd_i32x4_any", function
        | [VI32x4 a] -> VBool (simd_any simd_i32_is_highbit a)
        | _ -> eval_error "simd_i32x4_any: bad arguments"))
  ; ("simd_i32x4_all", VBuiltin ("simd_i32x4_all", function
        | [VI32x4 a] -> VBool (simd_all simd_i32_is_highbit a)
        | _ -> eval_error "simd_i32x4_all: bad arguments"))
  ; ("simd_i32x4_first_set", VBuiltin ("simd_i32x4_first_set", function
        | [VI32x4 a] -> VInt (simd_first_set simd_i32_is_highbit a)
        | _ -> eval_error "simd_i32x4_first_set: bad arguments"))
  ; ("simd_i32x4_add", VBuiltin ("simd_i32x4_add", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> i32_wrap (a.(i) + b.(i))))
        | _ -> eval_error "simd_i32x4_add: bad arguments"))
  ; ("simd_i32x4_sub", VBuiltin ("simd_i32x4_sub", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> i32_wrap (a.(i) - b.(i))))
        | _ -> eval_error "simd_i32x4_sub: bad arguments"))
  ; ("simd_i32x4_mul", VBuiltin ("simd_i32x4_mul", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> i32_wrap (a.(i) * b.(i))))
        | _ -> eval_error "simd_i32x4_mul: bad arguments"))
  ; ("simd_i32x4_min", VBuiltin ("simd_i32x4_min", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> Stdlib.min a.(i) b.(i)))
        | _ -> eval_error "simd_i32x4_min: bad arguments"))
  ; ("simd_i32x4_max", VBuiltin ("simd_i32x4_max", function
        | [VI32x4 a; VI32x4 b] ->
          VI32x4 (Array.init 4 (fun i -> Stdlib.max a.(i) b.(i)))
        | _ -> eval_error "simd_i32x4_max: bad arguments"))
  ; ("simd_i32x4_shl", VBuiltin ("simd_i32x4_shl", function
        | [VI32x4 a; VInt n] ->
          let cnt = n land 31 in
          VI32x4 (Array.map (fun x -> i32_wrap (x lsl cnt)) a)
        | _ -> eval_error "simd_i32x4_shl: bad arguments"))
  ; ("simd_i32x4_shr", VBuiltin ("simd_i32x4_shr", function
        | [VI32x4 a; VInt n] ->
          let cnt = n land 31 in
          VI32x4 (Array.map (fun x -> i32_wrap (x asr cnt)) a)
        | _ -> eval_error "simd_i32x4_shr: bad arguments"))
  ; ("simd_i32x4_sum", VBuiltin ("simd_i32x4_sum", function
        | [VI32x4 a] -> VInt (Array.fold_left (+) 0 a)
        | _ -> eval_error "simd_i32x4_sum: bad arguments"))
  ; ("simd_i32x4_hmin", VBuiltin ("simd_i32x4_hmin", function
        | [VI32x4 a] -> VInt (simd_hfold Stdlib.min a)
        | _ -> eval_error "simd_i32x4_hmin: bad arguments"))
  ; ("simd_i32x4_hmax", VBuiltin ("simd_i32x4_hmax", function
        | [VI32x4 a] -> VInt (simd_hfold Stdlib.max a)
        | _ -> eval_error "simd_i32x4_hmax: bad arguments"))

  (* ── I64x2 ── *)
  ; ("simd_i64x2_splat", VBuiltin ("simd_i64x2_splat", function
        | [VInt v] -> VI64x2 (Array.make 2 (Int64.of_int v))
        | _ -> eval_error "simd_i64x2_splat: bad arguments"))
  ; ("simd_i64x2_make", VBuiltin ("simd_i64x2_make", function
        | [VInt v0; VInt v1] -> VI64x2 [| Int64.of_int v0; Int64.of_int v1 |]
        | _ -> eval_error "simd_i64x2_make: bad arguments"))
  ; ("simd_i64x2_extract", VBuiltin ("simd_i64x2_extract", function
        | [VI64x2 a; VInt i] ->
          if i < 0 || i >= 2 then
            eval_error "simd_i64x2_extract: lane %d out of range (0..1)" i;
          VInt (Int64.to_int a.(i))
        | _ -> eval_error "simd_i64x2_extract: bad arguments"))
  ; ("simd_i64x2_replace", VBuiltin ("simd_i64x2_replace", function
        | [VI64x2 a; VInt i; VInt x] ->
          if i < 0 || i >= 2 then
            eval_error "simd_i64x2_replace: lane %d out of range (0..1)" i;
          let a' = Array.copy a in
          a'.(i) <- Int64.of_int x;
          VI64x2 a'
        | _ -> eval_error "simd_i64x2_replace: bad arguments"))
  ; ("simd_i64x2_load", VBuiltin ("simd_i64x2_load", function
        | [VNativeIntArr arr; VInt i] ->
          simd_bounds_check "simd_i64x2_load" i 2 (Array.length arr);
          VI64x2 (Array.init 2 (fun k -> Int64.of_int arr.(i + k)))
        | _ -> eval_error "simd_i64x2_load: bad arguments"))
  ; ("simd_i64x2_store", VBuiltin ("simd_i64x2_store", function
        | [VNativeIntArr arr; VInt i; VI64x2 v] ->
          simd_bounds_check "simd_i64x2_store" i 2 (Array.length arr);
          let arr' = Array.copy arr in
          for k = 0 to 2 - 1 do arr'.(i + k) <- Int64.to_int v.(k) done;
          VNativeIntArr arr'
        | _ -> eval_error "simd_i64x2_store: bad arguments"))
  ; ("simd_i64x2_eq", VBuiltin ("simd_i64x2_eq", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> if Int64.equal a.(i) b.(i) then -1L else 0L))
        | _ -> eval_error "simd_i64x2_eq: bad arguments"))
  ; ("simd_i64x2_lt", VBuiltin ("simd_i64x2_lt", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> if Int64.compare a.(i) b.(i) < 0 then -1L else 0L))
        | _ -> eval_error "simd_i64x2_lt: bad arguments"))
  ; ("simd_i64x2_gt", VBuiltin ("simd_i64x2_gt", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> if Int64.compare a.(i) b.(i) > 0 then -1L else 0L))
        | _ -> eval_error "simd_i64x2_gt: bad arguments"))
  ; ("simd_i64x2_and", VBuiltin ("simd_i64x2_and", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> Int64.logand a.(i) b.(i)))
        | _ -> eval_error "simd_i64x2_and: bad arguments"))
  ; ("simd_i64x2_or", VBuiltin ("simd_i64x2_or", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> Int64.logor a.(i) b.(i)))
        | _ -> eval_error "simd_i64x2_or: bad arguments"))
  ; ("simd_i64x2_xor", VBuiltin ("simd_i64x2_xor", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> Int64.logxor a.(i) b.(i)))
        | _ -> eval_error "simd_i64x2_xor: bad arguments"))
  ; ("simd_i64x2_not", VBuiltin ("simd_i64x2_not", function
        | [VI64x2 a] -> VI64x2 (Array.map Int64.lognot a)
        | _ -> eval_error "simd_i64x2_not: bad arguments"))
  ; ("simd_i64x2_select", VBuiltin ("simd_i64x2_select", function
        | [VI64x2 m; VI64x2 a; VI64x2 b] ->
          VI64x2 (simd_select simd_i64_is_highbit m a b)
        | _ -> eval_error "simd_i64x2_select: bad arguments"))
  ; ("simd_i64x2_any", VBuiltin ("simd_i64x2_any", function
        | [VI64x2 a] -> VBool (simd_any simd_i64_is_highbit a)
        | _ -> eval_error "simd_i64x2_any: bad arguments"))
  ; ("simd_i64x2_all", VBuiltin ("simd_i64x2_all", function
        | [VI64x2 a] -> VBool (simd_all simd_i64_is_highbit a)
        | _ -> eval_error "simd_i64x2_all: bad arguments"))
  ; ("simd_i64x2_first_set", VBuiltin ("simd_i64x2_first_set", function
        | [VI64x2 a] -> VInt (simd_first_set simd_i64_is_highbit a)
        | _ -> eval_error "simd_i64x2_first_set: bad arguments"))
  ; ("simd_i64x2_add", VBuiltin ("simd_i64x2_add", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> Int64.add a.(i) b.(i)))
        | _ -> eval_error "simd_i64x2_add: bad arguments"))
  ; ("simd_i64x2_sub", VBuiltin ("simd_i64x2_sub", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> Int64.sub a.(i) b.(i)))
        | _ -> eval_error "simd_i64x2_sub: bad arguments"))
  ; ("simd_i64x2_mul", VBuiltin ("simd_i64x2_mul", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> Int64.mul a.(i) b.(i)))
        | _ -> eval_error "simd_i64x2_mul: bad arguments"))
  ; ("simd_i64x2_min", VBuiltin ("simd_i64x2_min", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> if Int64.compare a.(i) b.(i) <= 0 then a.(i) else b.(i)))
        | _ -> eval_error "simd_i64x2_min: bad arguments"))
  ; ("simd_i64x2_max", VBuiltin ("simd_i64x2_max", function
        | [VI64x2 a; VI64x2 b] ->
          VI64x2 (Array.init 2 (fun i -> if Int64.compare a.(i) b.(i) >= 0 then a.(i) else b.(i)))
        | _ -> eval_error "simd_i64x2_max: bad arguments"))
  ; ("simd_i64x2_shl", VBuiltin ("simd_i64x2_shl", function
        | [VI64x2 a; VInt n] ->
          let cnt = n land 63 in
          VI64x2 (Array.map (fun x -> Int64.shift_left x cnt) a)
        | _ -> eval_error "simd_i64x2_shl: bad arguments"))
  ; ("simd_i64x2_shr", VBuiltin ("simd_i64x2_shr", function
        | [VI64x2 a; VInt n] ->
          let cnt = n land 63 in
          VI64x2 (Array.map (fun x -> Int64.shift_right x cnt) a)
        | _ -> eval_error "simd_i64x2_shr: bad arguments"))
  ; ("simd_i64x2_sum", VBuiltin ("simd_i64x2_sum", function
        | [VI64x2 a] -> VInt (Int64.to_int (Array.fold_left Int64.add 0L a))
        | _ -> eval_error "simd_i64x2_sum: bad arguments"))
  ; ("simd_i64x2_hmin", VBuiltin ("simd_i64x2_hmin", function
        | [VI64x2 a] -> VInt (Int64.to_int (simd_hfold (fun x y -> if Int64.compare x y <= 0 then x else y) a))
        | _ -> eval_error "simd_i64x2_hmin: bad arguments"))
  ; ("simd_i64x2_hmax", VBuiltin ("simd_i64x2_hmax", function
        | [VI64x2 a] -> VInt (Int64.to_int (simd_hfold (fun x y -> if Int64.compare x y >= 0 then x else y) a))
        | _ -> eval_error "simd_i64x2_hmax: bad arguments"))

  (* ── U8x16 ── *)
  ; ("simd_u8x16_splat", VBuiltin ("simd_u8x16_splat", function
        | [VInt v] -> VU8x16 (Array.make 16 (u8_wrap v))
        | _ -> eval_error "simd_u8x16_splat: bad arguments"))
  ; ("simd_u8x16_make", VBuiltin ("simd_u8x16_make", function
        | [VInt v0; VInt v1; VInt v2; VInt v3; VInt v4; VInt v5; VInt v6; VInt v7; VInt v8; VInt v9; VInt v10; VInt v11; VInt v12; VInt v13; VInt v14; VInt v15] -> VU8x16 [| u8_wrap v0; u8_wrap v1; u8_wrap v2; u8_wrap v3; u8_wrap v4; u8_wrap v5; u8_wrap v6; u8_wrap v7; u8_wrap v8; u8_wrap v9; u8_wrap v10; u8_wrap v11; u8_wrap v12; u8_wrap v13; u8_wrap v14; u8_wrap v15 |]
        | _ -> eval_error "simd_u8x16_make: bad arguments"))
  ; ("simd_u8x16_extract", VBuiltin ("simd_u8x16_extract", function
        | [VU8x16 a; VInt i] ->
          if i < 0 || i >= 16 then
            eval_error "simd_u8x16_extract: lane %d out of range (0..15)" i;
          VInt a.(i)
        | _ -> eval_error "simd_u8x16_extract: bad arguments"))
  ; ("simd_u8x16_replace", VBuiltin ("simd_u8x16_replace", function
        | [VU8x16 a; VInt i; VInt x] ->
          if i < 0 || i >= 16 then
            eval_error "simd_u8x16_replace: lane %d out of range (0..15)" i;
          let a' = Array.copy a in
          a'.(i) <- u8_wrap x;
          VU8x16 a'
        | _ -> eval_error "simd_u8x16_replace: bad arguments"))
  ; ("simd_u8x16_load", VBuiltin ("simd_u8x16_load", function
        | [VNativeU8Arr arr; VInt i] ->
          simd_bounds_check "simd_u8x16_load" i 16 (Array.length arr);
          VU8x16 (Array.sub arr i 16)
        | _ -> eval_error "simd_u8x16_load: bad arguments"))
  ; ("simd_u8x16_store", VBuiltin ("simd_u8x16_store", function
        | [VNativeU8Arr arr; VInt i; VU8x16 v] ->
          simd_bounds_check "simd_u8x16_store" i 16 (Array.length arr);
          let arr' = Array.copy arr in
          Array.blit v 0 arr' i 16;
          VNativeU8Arr arr'
        | _ -> eval_error "simd_u8x16_store: bad arguments"))
  ; ("simd_u8x16_eq", VBuiltin ("simd_u8x16_eq", function
        | [VU8x16 a; VU8x16 b] ->
          VU8x16 (Array.init 16 (fun i -> if a.(i) = b.(i) then 255 else 0))
        | _ -> eval_error "simd_u8x16_eq: bad arguments"))
  ; ("simd_u8x16_lt", VBuiltin ("simd_u8x16_lt", function
        | [VU8x16 a; VU8x16 b] ->
          VU8x16 (Array.init 16 (fun i -> if a.(i) < b.(i) then 255 else 0))
        | _ -> eval_error "simd_u8x16_lt: bad arguments"))
  ; ("simd_u8x16_gt", VBuiltin ("simd_u8x16_gt", function
        | [VU8x16 a; VU8x16 b] ->
          VU8x16 (Array.init 16 (fun i -> if a.(i) > b.(i) then 255 else 0))
        | _ -> eval_error "simd_u8x16_gt: bad arguments"))
  ; ("simd_u8x16_and", VBuiltin ("simd_u8x16_and", function
        | [VU8x16 a; VU8x16 b] ->
          VU8x16 (Array.init 16 (fun i -> u8_wrap (a.(i) land b.(i))))
        | _ -> eval_error "simd_u8x16_and: bad arguments"))
  ; ("simd_u8x16_or", VBuiltin ("simd_u8x16_or", function
        | [VU8x16 a; VU8x16 b] ->
          VU8x16 (Array.init 16 (fun i -> u8_wrap (a.(i) lor b.(i))))
        | _ -> eval_error "simd_u8x16_or: bad arguments"))
  ; ("simd_u8x16_xor", VBuiltin ("simd_u8x16_xor", function
        | [VU8x16 a; VU8x16 b] ->
          VU8x16 (Array.init 16 (fun i -> u8_wrap (a.(i) lxor b.(i))))
        | _ -> eval_error "simd_u8x16_xor: bad arguments"))
  ; ("simd_u8x16_not", VBuiltin ("simd_u8x16_not", function
        | [VU8x16 a] -> VU8x16 (Array.map (fun x -> u8_wrap (lnot x)) a)
        | _ -> eval_error "simd_u8x16_not: bad arguments"))
  ; ("simd_u8x16_select", VBuiltin ("simd_u8x16_select", function
        | [VU8x16 m; VU8x16 a; VU8x16 b] ->
          VU8x16 (simd_select simd_u8_is_highbit m a b)
        | _ -> eval_error "simd_u8x16_select: bad arguments"))
  ; ("simd_u8x16_any", VBuiltin ("simd_u8x16_any", function
        | [VU8x16 a] -> VBool (simd_any simd_u8_is_highbit a)
        | _ -> eval_error "simd_u8x16_any: bad arguments"))
  ; ("simd_u8x16_all", VBuiltin ("simd_u8x16_all", function
        | [VU8x16 a] -> VBool (simd_all simd_u8_is_highbit a)
        | _ -> eval_error "simd_u8x16_all: bad arguments"))
  ; ("simd_u8x16_first_set", VBuiltin ("simd_u8x16_first_set", function
        | [VU8x16 a] -> VInt (simd_first_set simd_u8_is_highbit a)
        | _ -> eval_error "simd_u8x16_first_set: bad arguments"))

  (* ── TypedArray builtins — contiguous native arrays for columnar DataFrame storage ── *)
  (* typed_array_create(length, default) → TypedArray filled with default value *)
  ; ("typed_array_create", VBuiltin ("typed_array_create", function
        | [VInt n; default] when n >= 0 -> VTypedArray (Array.make n default)
        | [VInt _; _] -> eval_error "typed_array_create: length must be non-negative"
        | _ -> eval_error "typed_array_create: expected (Int, value)"))
  (* typed_array_get(arr, index) → O(1) element access *)
  ; ("typed_array_get", VBuiltin ("typed_array_get", function
        | [VTypedArray arr; VInt i] ->
          if i >= 0 && i < Array.length arr then arr.(i)
          else eval_error "typed_array_get: index %d out of bounds (length %d)" i (Array.length arr)
        | _ -> eval_error "typed_array_get: expected (TypedArray, Int)"))
  (* typed_array_set(arr, index, value) → returns new array with element replaced (functional) *)
  ; ("typed_array_set", VBuiltin ("typed_array_set", function
        | [VTypedArray arr; VInt i; v] ->
          if i >= 0 && i < Array.length arr then begin
            let arr2 = Array.copy arr in
            arr2.(i) <- v;
            VTypedArray arr2
          end else eval_error "typed_array_set: index %d out of bounds (length %d)" i (Array.length arr)
        | _ -> eval_error "typed_array_set: expected (TypedArray, Int, value)"))
  (* typed_array_length(arr) → Int *)
  ; ("typed_array_length", VBuiltin ("typed_array_length", function
        | [VTypedArray arr] -> VInt (Array.length arr)
        | _ -> eval_error "typed_array_length: expected TypedArray"))
  (* typed_array_slice(arr, start, len) → sub-array copy *)
  ; ("typed_array_slice", VBuiltin ("typed_array_slice", function
        | [VTypedArray arr; VInt start; VInt len] ->
          let alen = Array.length arr in
          let s = max 0 (min start alen) in
          let e = max s (min (s + len) alen) in
          VTypedArray (Array.sub arr s (e - s))
        | _ -> eval_error "typed_array_slice: expected (TypedArray, Int, Int)"))
  (* typed_array_map(arr, fn) → new TypedArray with fn applied to each element *)
  ; ("typed_array_map", VBuiltin ("typed_array_map", function
        | [VTypedArray arr; f] ->
          VTypedArray (Array.map (fun v -> !apply_hook f [v]) arr)
        | _ -> eval_error "typed_array_map: expected (TypedArray, fn)"))
  (* typed_array_filter(arr, bool_arr) → new TypedArray keeping elements where bool_arr is true *)
  ; ("typed_array_filter", VBuiltin ("typed_array_filter", function
        | [VTypedArray arr; VTypedArray mask] ->
          let n = Array.length arr in
          if n <> Array.length mask then
            eval_error "typed_array_filter: array length %d != mask length %d" n (Array.length mask);
          let kept = Array.to_seq arr
            |> Seq.zip (Array.to_seq mask)
            |> Seq.filter (fun (b, _) -> b = VBool true)
            |> Seq.map snd
            |> Array.of_seq in
          VTypedArray kept
        | _ -> eval_error "typed_array_filter: expected (TypedArray, TypedArray)"))
  (* typed_array_fold(arr, init, fn) → fold left: fn(acc, elem) → new_acc *)
  ; ("typed_array_fold", VBuiltin ("typed_array_fold", function
        | [VTypedArray arr; init; f] ->
          Array.fold_left (fun acc v -> !apply_hook f [acc; v]) init arr
        | _ -> eval_error "typed_array_fold: expected (TypedArray, value, fn)"))
  (* typed_array_from_list(list) → TypedArray *)
  ; ("typed_array_from_list", VBuiltin ("typed_array_from_list", function
        | [lst] ->
          let rec to_ocaml_list acc = function
            | VCon ("Nil", []) -> List.rev acc
            | VCon ("Cons", [h; t]) -> to_ocaml_list (h :: acc) t
            | _ -> eval_error "typed_array_from_list: expected a List"
          in
          VTypedArray (Array.of_list (to_ocaml_list [] lst))
        | _ -> eval_error "typed_array_from_list: expected one list argument"))
  (* typed_array_to_list(arr) → List *)
  ; ("typed_array_to_list", VBuiltin ("typed_array_to_list", function
        | [VTypedArray arr] ->
          Array.fold_right (fun v acc -> VCon ("Cons", [v; acc]))
            arr (VCon ("Nil", []))
        | _ -> eval_error "typed_array_to_list: expected TypedArray"))
  (* ---- Distributed OTP L4 — remote registry builtins ---- *)
  (* remote_ref_hashes(module, fn) → (sig_hash, impl_hash)
     Eval-path: returns deterministic FNV-1a hashes of the qualified name so
     that eval tests can exercise the full RemoteRef pipeline without the CAS
     pipeline. The compiled path constant-folds this to the real CAS hashes. *)
  ; ("remote_ref_hashes", VBuiltin ("remote_ref_hashes", function
        | [VString mod_name; VString fn_name] ->
          let fnv1a s =
            let h = ref 0xcbf29ce484222325L in
            String.iter (fun c ->
              h := Int64.logxor !h (Int64.of_int (Char.code c));
              h := Int64.mul !h 0x100000001b3L) s;
            Printf.sprintf "%016Lx%016Lx" !h (Int64.lognot !h) in
          let key = mod_name ^ "." ^ fn_name in
          VTuple [VString (fnv1a (key ^ ".sig")); VString (fnv1a (key ^ ".impl"))]
        | _ -> eval_error "remote_ref_hashes: expected (String, String)"))
  (* remote_register_stub(impl_hash, sig_hash, stub) → Int
     Eval-path: no-op returning 0 (stubs are not needed in the interpreter).
     The compiled path delegates to march_remote_register via mangle_extern. *)
  ; ("remote_register_stub", VBuiltin ("remote_register_stub", function
        | [VString _impl; VString _sig; _stub] -> VInt 0
        | _ -> eval_error "remote_register_stub: expected (String, String, stub)"))
  (* remote_count() → Int  — number of enrolled remote targets.
     Eval-path: always 0 (no C registry in the interpreter). *)
  ; ("remote_count", VBuiltin ("remote_count", function
        | [] | [VUnit] -> VInt 0
        | _ -> eval_error "remote_count: no arguments expected"))
  (* remote_check(impl_hash, sig_hash) → Int  — admission check against the remote
     registry: 0 = NoTarget (not enrolled), 1 = sig match, 2 = TypeMismatch.
     Eval-path: the interpreter has no registry (remote_register_stub is a no-op),
     so nothing is ever enrolled → always 0/NoTarget.  This matches the compiled
     path's march_remote_check_march on an empty registry.  Real RPC dispatch is
     exercised through the injected Targets table, not this C-registry fallback. *)
  ; ("remote_check", VBuiltin ("remote_check", function
        | [VString _impl; VString _sig] -> VInt 0
        | _ -> eval_error "remote_check: expected (String, String)"))
  (* remote_invoke(impl_hash, args) → Option(Result(List(Int), String))
     Eval-path: empty registry → always None (no stub to call), consistent with
     remote_check returning NoTarget. *)
  ; ("remote_invoke", VBuiltin ("remote_invoke", function
        | [VString _impl; _args] -> VCon ("None", [])
        | _ -> eval_error "remote_invoke: expected (String, List(Int))"))
  (* ── RingBuf builtins — fixed-capacity circular buffer, always_linear ──
     Every operation consumes the buffer and hands it back: the OCaml record
     is mutated in place and returned (push, clear) or returned beside the
     answer in a pair (the readers); to_list ends it; drop is a no-op here,
     since the interpreter has no destructor to run. The compiled backend
     keeps the same contract with one resource cell (runtime/march_runtime.c).
     Part C, Phase C2 of specs/plans/2026-09-25-send-data-race-freedom-plan.md. *)
  ; ("ring_buf_make", VBuiltin ("ring_buf_make", function
        | [VInt cap] ->
          if cap <= 0 then eval_error "ring_buf_make: capacity must be > 0, got %d" cap;
          (* RingBuf's fixed maximum capacity, 2^32 elements, checked before
             any allocation so a larger cap fails the same way in every mode
             whatever the allocator would do (Array.make here, calloc compiled,
             which can succeed lazily under overcommit).  Same bound and
             message as ring_buf_make in runtime/march_runtime.c.  Compared as
             Int64: in the browser build (js_of_ocaml) an OCaml int is 32 bits,
             where 2^32 does not fit.  A cap at or below the maximum that still
             cannot be allocated is "out of memory", as compiled, not an OCaml
             exception. *)
          if Int64.compare (Int64.of_int cap) 4294967296L > 0 then
            eval_error "ring_buf_make: capacity %d exceeds the maximum 4294967296" cap;
          (match ring_create cap with
           | r -> VRingBuf r
           | exception (Invalid_argument _ | Out_of_memory) ->
             eval_error "ring_buf_make: out of memory, capacity %d" cap)
        | _ -> eval_error "ring_buf_make: expected Int capacity"))
  ; ("ring_buf_push", VBuiltin ("ring_buf_push", function
        | [VRingBuf r; v] -> ring_push r v; VRingBuf r
        | _ -> eval_error "ring_buf_push: expected (RingBuf, value)"))
  ; ("ring_buf_pop", VBuiltin ("ring_buf_pop", function
        | [VRingBuf r] ->
          let v = match ring_pop_oldest r with
            | None   -> VCon ("None", [])
            | Some v -> VCon ("Some", [v]) in
          VTuple [v; VRingBuf r]
        | _ -> eval_error "ring_buf_pop: expected RingBuf"))
  ; ("ring_buf_get", VBuiltin ("ring_buf_get", function
        (* get(rb, i): 0 = oldest. Translate to internal index (0 = newest). *)
        | [VRingBuf r; VInt i] ->
          let v = match ring_get r (r.rb_size - 1 - i) with
            | None   -> VCon ("None", [])
            | Some v -> VCon ("Some", [v]) in
          VTuple [v; VRingBuf r]
        | _ -> eval_error "ring_buf_get: expected (RingBuf, Int)"))
  ; ("ring_buf_peek_oldest", VBuiltin ("ring_buf_peek_oldest", function
        | [VRingBuf r] ->
          let v = match ring_get r (r.rb_size - 1) with
            | None   -> VCon ("None", [])
            | Some v -> VCon ("Some", [v]) in
          VTuple [v; VRingBuf r]
        | _ -> eval_error "ring_buf_peek_oldest: expected RingBuf"))
  ; ("ring_buf_peek_newest", VBuiltin ("ring_buf_peek_newest", function
        | [VRingBuf r] ->
          let v = match ring_get r 0 with
            | None   -> VCon ("None", [])
            | Some v -> VCon ("Some", [v]) in
          VTuple [v; VRingBuf r]
        | _ -> eval_error "ring_buf_peek_newest: expected RingBuf"))
  ; ("ring_buf_size", VBuiltin ("ring_buf_size", function
        | [VRingBuf r] -> VTuple [VInt r.rb_size; VRingBuf r]
        | _ -> eval_error "ring_buf_size: expected RingBuf"))
  ; ("ring_buf_cap", VBuiltin ("ring_buf_cap", function
        | [VRingBuf r] -> VTuple [VInt r.rb_cap; VRingBuf r]
        | _ -> eval_error "ring_buf_cap: expected RingBuf"))
  ; ("ring_buf_clear", VBuiltin ("ring_buf_clear", function
        | [VRingBuf r] -> r.rb_head <- 0; r.rb_size <- 0; VRingBuf r
        | _ -> eval_error "ring_buf_clear: expected RingBuf"))
  ; ("ring_buf_snapshot", VBuiltin ("ring_buf_snapshot", function
        | [VRingBuf r] -> VTuple [ring_to_list r; VRingBuf r]
        | _ -> eval_error "ring_buf_snapshot: expected RingBuf"))
  ; ("ring_buf_to_list", VBuiltin ("ring_buf_to_list", function
        | [VRingBuf r] -> ring_to_list r
        | _ -> eval_error "ring_buf_to_list: expected RingBuf"))
  ; ("ring_buf_drop", VBuiltin ("ring_buf_drop", function
        | [VRingBuf _] -> VUnit
        | _ -> eval_error "ring_buf_drop: expected RingBuf"))
  ]
  (* UDP datagrams: lib/eval/eval_udp.ml mirrors runtime/march_udp.c. *)
  @ Eval_udp.builtins
  (* QUIC is a C library (ngtcp2 on OpenSSL): only a compiled program has it. *)
  @ List.map (fun name ->
      (name, VBuiltin (name, fun _ ->
         eval_error "Quic needs a compiled program: build it with `march --compile` or `forge build`")))
    [ "quic_listen"; "quic_connect"; "quic_accept"; "quic_local_port"; "quic_close_endpoint";
      "quic_open"; "quic_accept_stream"; "quic_conn_info"; "quic_stats"; "quic_close";
      "quic_write"; "quic_finish"; "quic_reset"; "quic_read"; "quic_stop" ]

(* Actor.reply_untyped runs the same code as actor_reply: a reply does not
   depend on how the call was made (specs/2026-12-15-typed-actor-call-design.md). *)
let base_env : env =
  let alias untyped typed =
    match List.assoc_opt typed base_env with
    | Some (VBuiltin (_, f)) -> (untyped, VBuiltin (untyped, f))
    | _ -> failwith ("Eval_builtins: alias needs builtin " ^ typed)
  in
  base_env
  @ [ alias "actor_reply_untyped" "actor_reply" ]

(* Handle boxes (lib/eval/eval_handle.ml): each kind's release runs the raw
   closer the stdlib used before boxes existed, looked up in the table above,
   so the box and the raw builtin can never disagree on how a resource is
   freed.  Mirrors runtime/march_handle.c's release_kind:
   - DIR closes its fd as TCP does ([tcp_close] is a bare close);
   - TLS closes the session, then its socket (the aux word);
   - PROCESS closes the child's streams, SIGTERMs a child still running
     and reaps it without blocking ([live_proc_release], as
     march_process_release_handle), so a dropped Process leaves no zombie;
   - TCP_BORROWED releases nothing. *)
let () =
  let raw_closer name =
    match List.assoc_opt name base_env with
    | Some (VBuiltin (_, f)) -> (fun v -> ignore (f [v]))
    | _ -> failwith ("Eval_builtins: handle releaser needs builtin " ^ name)
  in
  let file_close = raw_closer "file_close"
  and tcp_close = raw_closer "tcp_close"
  and udp_close = raw_closer "udp_close"
  and tls_close = raw_closer "tls_close"
  and tls_ctx_free = raw_closer "tls_ctx_free" in
  let open Eval_handle in
  set_releaser kind_file (fun raw _ -> file_close raw);
  set_releaser kind_dir (fun raw _ -> tcp_close raw);
  set_releaser kind_tcp (fun raw _ -> tcp_close raw);
  set_releaser kind_listener (fun raw _ -> tcp_close raw);
  set_releaser kind_udp (fun raw _ -> udp_close raw);
  set_releaser kind_tls (fun raw aux -> tls_close raw; tcp_close aux);
  set_releaser kind_tls_ctx (fun raw _ -> tls_ctx_free raw);
  set_releaser kind_process (fun raw _ ->
      match raw with
      | VInt id -> live_proc_release id
      | _ -> ())

let base_env : env = base_env @ Eval_handle.builtins

(* The qualified spelling of the four built-in interface methods names the
   same type-directed dispatcher as the bare one.  Bound HERE, in the builtin
   tail, so that it is the dispatcher itself and not whatever the program
   bound `show` to: a derived impl's body calls `Show.show(field)`, which a
   user's top-level `fn show` must not capture, and `module_registry`'s
   "Show.show" slot holds only the LAST impl evaluated.
   specs/progress/2026-11-10-derived-impl-calls-user-fn-named-like-method.md *)
let qualified_iface_methods : (string * string) list =
  [ ("Show.show", "show"); ("Eq.eq", "eq"); ("Ord.compare", "compare"); ("Hash.hash", "hash") ]

let base_env : env =
  base_env
  @ List.filter_map (fun (q, bare) ->
        Option.map (fun v -> (q, v)) (List.assoc_opt bare base_env))
      (qualified_iface_methods @ March_ast.Ast.unshadowable_builtins)

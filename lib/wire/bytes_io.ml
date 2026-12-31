(* The primitives of the byte form of a tree (see gen/gen_wire.ml, "Bytes"),
   which lib/inproc/wire_buf.c writes and the generated ast_bytes.ml reads. *)

type t = { s : string; mutable pos : int; mutable file : string }

let make s pos = { s; pos; file = "" }
let bad r what = raise (Wire_io.Bad (Printf.sprintf "bytes: expected %s at byte %d" what r.pos))

let byte r =
  let p = r.pos in
  if p >= String.length r.s then bad r "more bytes";
  r.pos <- p + 1;
  Char.code (String.unsafe_get r.s p)

let tag r =
  let b = byte r in
  if b < 128 then b
  else
    let rec go acc shift =
      let b = byte r in
      let acc = acc lor ((b land 127) lsl shift) in
      if b < 128 then acc else go acc (shift + 7)
    in
    go (b land 127) 7

let int r = let n = tag r in (n lsr 1) lxor (- (n land 1))
let bool r = match tag r with 0 -> false | 1 -> true | _ -> bad r "0 or 1"

let float r =
  if r.pos + 8 > String.length r.s then bad r "a float";
  let f = Int64.float_of_bits (String.get_int64_le r.s r.pos) in
  r.pos <- r.pos + 8;
  f

let string r =
  let n = tag r in
  if n < 0 || n > String.length r.s - r.pos then bad r "a string";
  let s = String.sub r.s r.pos n in
  r.pos <- r.pos + n;
  s

let list item r =
  let rec go acc = match byte r with 0 -> List.rev acc | 1 -> go (item r :: acc) | _ -> bad r "a list" in
  go []

let option item r = match byte r with 0 -> None | 1 -> Some (item r) | _ -> bad r "an option"

(* A flag (1: a new file name follows), the start line, the start column, the
   lines the span covers, and its end column. *)
let span r make =
  if tag r = 1 then r.file <- string r;
  let l = int r in
  let c = int r in
  let dl = int r in
  let ec = int r in
  make r.file l c (l + dl) ec

let finish r = if r.pos <> String.length r.s then bad r "the end"

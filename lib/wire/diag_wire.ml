(* A parse diagnostic in the wire format (see gen/gen_wire.ml), the companion
   of ast_wire.ml: what the March frontend sends for a program it rejects.

     ( code message span [ notes] fix tier)

   `fix` is an option of a fix kind, a variant in the order of
   Errors.fix_kind; `tier` is the index of the applicability.  A parse
   diagnostic is always an error and has no labels, so neither travels.
   selfhost/parse.march (`MarchParse.wire`) writes the same text. *)

module E = March_errors.Errors
module W = Wire_io.W
module R = Wire_io.R

let rec w_kind b : E.fix_kind -> unit = function
  | FInsert { after_line; text } -> W.tag b 0; W.int b after_line; W.string b text; W.close b
  | FDelete { start_line; end_line } -> W.tag b 1; W.int b start_line; W.int b end_line; W.close b
  | FReplace { span; text } -> W.tag b 2; W.sep b; Ast_wire.w_span b span; W.string b text; W.close b
  | FMulti edits -> W.tag b 3; W.list b (fun e -> W.sep b; w_kind b e) edits; W.close b

let tier_index : E.applicability -> int = function Machine_applicable -> 0 | Has_placeholders -> 1 | Maybe_incorrect -> 2

let write (d : E.diagnostic) : string =
  let b = Buffer.create 256 in
  W.open_ b;
  W.string b d.code;
  W.string b d.message;
  W.sep b;
  Ast_wire.w_span b d.span;
  W.list b (fun n -> W.string b n) d.notes;
  W.option b (fun (f : E.fix) -> W.sep b; w_kind b f.edit) d.fix;
  W.int b (match d.fix with Some f -> tier_index f.tier | None -> 0);
  W.close b;
  Buffer.contents b

let rec r_kind r : E.fix_kind =
  R.open_ r;
  let v : E.fix_kind =
    match R.int r with
    | 0 -> let after_line = R.int r in let text = R.string r in FInsert { after_line; text }
    | 1 -> let start_line = R.int r in let end_line = R.int r in FDelete { start_line; end_line }
    | 2 -> let span = Ast_wire.r_span r in let text = R.string r in FReplace { span; text }
    | 3 -> FMulti (R.list r_kind r)
    | k -> R.bad r (Printf.sprintf "fix kind %d" k)
  in
  R.close r;
  v

(** The diagnostic a wire text holds.  Raises [Wire_io.Bad] on text that is not one. *)
let read (s : string) : E.diagnostic =
  let r = R.make s in
  R.open_ r;
  let code = R.string r in
  let message = R.string r in
  let span = Ast_wire.r_span r in
  let notes = R.list R.string r in
  let edit = R.option r_kind r in
  let tier : E.applicability =
    match R.int r with 0 -> Machine_applicable | 1 -> Has_placeholders | 2 -> Maybe_incorrect | k -> R.bad r (Printf.sprintf "tier %d" k)
  in
  R.close r;
  R.finish r;
  { severity = E.Error; span; message; labels = []; notes; code; fix = Option.map (fun edit -> { E.edit; tier }) edit }

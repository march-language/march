(* Where a capture-set fix edits a function header (ocap phase 8c-2).

   [Ast.ty] carries no spans, so the end of a written parameter type, the
   result type and the `needs` clause are found in the source text, between
   the parameter list (whose span the AST keeps) and the header's `do`.  Lines
   are 1-based and columns 0-based, as in every [Ast.span]. *)

module Ast = March_ast.Ast

let cache : (string, string array option) Hashtbl.t = Hashtbl.create 8

(* Forget every file read: each analysis reads the source afresh (the editor's
   process lives across saves). *)
let reset () = Hashtbl.reset cache

let lines (file : string) : string array option =
  match Hashtbl.find_opt cache file with
  | Some l -> l
  | None ->
    let l =
      try Some (Array.of_list (String.split_on_char '\n' (In_channel.with_open_bin file In_channel.input_all)))
      with _ -> None
    in
    Hashtbl.replace cache file l;
    l

type pos = int * int  (** line, column *)

let at (file : string) ((l, c) : pos) : Ast.span =
  { Ast.file; start_line = l; start_col = c; end_line = l; end_col = c }

(* The characters from [start] onward, with their positions, skipping string
   literals and line comments (a `,` or `do` inside one is not the header's). *)
let scan (ls : string array) ((l0, c0) : pos) (f : pos -> char -> bool) : unit =
  let n = Array.length ls in
  let rec go l c in_str =
    if l > n then ()
    else
      let line = ls.(l - 1) in
      if c >= String.length line then go (l + 1) 0 in_str
      else
        let ch = line.[c] in
        if in_str then
          if ch = '\\' then go l (c + 2) true else go l (c + 1) (ch <> '"')
        else if ch = '"' then go l (c + 1) true
        else if ch = '-' && c + 1 < String.length line && line.[c + 1] = '-' then go (l + 1) 0 false
        else if f (l, c) ch then go l (c + 1) false
  in
  go l0 c0 false

let is_word ch = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch = '_'

(* The word starting at [(l, c)], if [c] starts one. *)
let word_at (ls : string array) ((l, c) : pos) : string option =
  let line = ls.(l - 1) in
  if c > 0 && is_word line.[c - 1] then None
  else
    let e = ref c in
    while !e < String.length line && is_word line.[!e] do incr e done;
    if !e = c then None else Some (String.sub line c (!e - c))

(* The position just after the last non-blank character before [p]. *)
(* Where line [l]'s code ends: before a `--` comment outside a string. *)
let code_end (ls : string array) (l : int) : int =
  let line = ls.(l - 1) in
  let n = String.length line in
  let rec go c in_str =
    if c >= n then n
    else
      let ch = line.[c] in
      if in_str then if ch = '\\' then go (c + 2) true else go (c + 1) (ch <> '"')
      else if ch = '"' then go (c + 1) true
      else if ch = '-' && c + 1 < n && line.[c + 1] = '-' then c
      else go (c + 1) false
  in
  go 0 false

let trim_back (ls : string array) ((l, c) : pos) : pos =
  let rec go l c =
    if c > 0 && (ls.(l - 1).[c - 1] = ' ' || ls.(l - 1).[c - 1] = '\t') then go l (c - 1)
    else if c = 0 && l > 1 then go (l - 1) (code_end ls (l - 1))
    else (l, c)
  in
  go l c

let trim_front (ls : string array) ((l, c) : pos) : pos =
  let rec go l c =
    if l > Array.length ls then (l, c)
    else if c >= String.length ls.(l - 1) then go (l + 1) 0
    else if ls.(l - 1).[c] = ' ' || ls.(l - 1).[c] = '\t' then go l (c + 1)
    else (l, c)
  in
  go l c

let slice (ls : string array) ((l1, c1) : pos) ((l2, c2) : pos) : string option =
  if l1 = l2 && c1 <= c2 then Some (String.sub ls.(l1 - 1) c1 (c2 - c1)) else None

(* The end of a parameter's written type: the last character before the `,`
   or `)` that ends it at depth 0, starting after its name. *)
let param_type_end ~(name : Ast.span) ~(text : string) : Ast.span option =
  match lines name.Ast.file with
  | Some ls
    when name.Ast.start_line >= 1 && name.Ast.start_line <= Array.length ls
         && word_at ls (name.Ast.start_line, name.Ast.start_col) = Some text ->
    let depth = ref 0 and found = ref None in
    scan ls (name.Ast.end_line, name.Ast.end_col) (fun ((l, c) as p) ch ->
        match ch with
        | '(' | '[' | '{' -> incr depth; true
        | ')' | ']' | '}' when !depth > 0 -> decr depth; true
        | ',' | ')' when !depth = 0 -> found := Some (trim_back ls p); false
        (* a default value (`f : T \\ v`) ends the type *)
        | '\\' when !depth = 0 && c + 1 < String.length ls.(l - 1) && ls.(l - 1).[c + 1] = '\\' ->
          found := Some (trim_back ls p); false
        | _ -> true);
    Option.map (at name.Ast.file) !found
  | _ -> None

(* A parameter's whole written type, when it is on one line: from the first
   character after its `:` to [param_type_end]. *)
let param_type_span ~(name : Ast.span) ~(text : string) : Ast.span option =
  match lines name.Ast.file, param_type_end ~name ~text with
  | Some ls, Some e ->
    let colon = ref None in
    scan ls (name.Ast.end_line, name.Ast.end_col) (fun p ch ->
        if ch = ':' then (colon := Some p; false) else ch = ' ' || ch = '\t');
    (match !colon with
     | Some (l, c) ->
       let l, c = trim_front ls (l, c + 1) in
       if l = e.Ast.start_line && c <= e.Ast.start_col then
         Some { e with Ast.start_line = l; start_col = c }
       else None
     | None -> None)
  | _ -> None

type header = {
  h_file : string;
  h_params_end : pos;  (** just after the parameter list's `)` *)
  h_colon : pos option;  (** the result type's `:` *)
  h_needs : pos option;  (** the clause's `needs` keyword *)
  h_do : pos;  (** the header's `do` (or guard's `when`) *)
}

(* The header after a parameter list: the `:`, `needs` and `do` at depth 0. *)
let header ~(params : Ast.span) : header option =
  match lines params.Ast.file with
  | Some ls
    (* A parameter list starts with `(`: a guarded, pattern or
       default-argument function's clause carries the whole declaration's
       span instead, and a source changed since parsing may not match. *)
    when params.Ast.start_line >= 1 && params.Ast.start_line <= Array.length ls
         && params.Ast.start_col < String.length ls.(params.Ast.start_line - 1)
         && ls.(params.Ast.start_line - 1).[params.Ast.start_col] = '(' ->
    let depth = ref 0 and colon = ref None and needs = ref None and stop = ref None in
    scan ls (params.Ast.end_line, params.Ast.end_col) (fun ((l, c) as p) ch ->
        match ch with
        | '(' | '[' | '{' -> incr depth; true
        | ')' | ']' | '}' -> decr depth; true
        | ':' when !depth = 0 && !colon = None && !needs = None -> colon := Some p; true
        | _ when !depth = 0 && is_word ch && (c = 0 || not (is_word ls.(l - 1).[c - 1])) ->
          (match word_at ls p with
           | Some ("do" | "when") -> stop := Some p; false
           | Some "needs" when !needs = None -> needs := Some p; true
           | _ -> true)
        | _ -> true);
    Option.map
      (fun d ->
         { h_file = params.Ast.file; h_params_end = (params.Ast.end_line, params.Ast.end_col); h_colon = !colon;
           h_needs = !needs; h_do = d })
      !stop
  | _ -> None

(* The result type's text and span, when written on one line. *)
let result_type (h : header) : (string * Ast.span) option =
  match lines h.h_file, h.h_colon with
  | Some ls, Some (l, c) ->
    let a = trim_front ls (l, c + 1) in
    let b = trim_back ls (Option.value ~default:h.h_do h.h_needs) in
    Option.map
      (fun t -> (t, { Ast.file = h.h_file; start_line = fst a; start_col = snd a; end_line = fst b; end_col = snd b }))
      (slice ls a b)
  | _ -> None

(* An edit that adds [vars] to the clause: after its last element, or a new
   `needs` clause before `do`. *)
let add_to_clause (h : header) (vars : string list) : (Ast.span * string) option =
  match lines h.h_file with
  | None -> None
  | Some ls ->
    let e = trim_back ls h.h_do in
    let vs = String.concat ", " vars in
    Some (at h.h_file e, match h.h_needs with Some _ -> ", " ^ vs | None -> " needs " ^ vs)

(* Every word in the header from the parameter list to `do`: the names a new
   capture variable must not take. *)
let words ~(params : Ast.span) (h : header) : string list =
  match lines h.h_file with
  | None -> []
  | Some ls ->
    let out = ref [] in
    scan ls (params.Ast.start_line, params.Ast.start_col) (fun p ch ->
        if p = h.h_do then false
        else begin
          (if is_word ch then match word_at ls p with Some w -> out := w :: !out | None -> ());
          true
        end);
    !out

(* The parameter list's text, joined onto one line. *)
let params_text ~(params : Ast.span) : string option =
  match lines params.Ast.file with
  | None -> None
  | Some ls ->
    let l1 = params.Ast.start_line and l2 = params.Ast.end_line in
    if l1 < 1 || l2 > Array.length ls || l1 > l2 then None
    else if l1 = l2 then slice ls (l1, params.Ast.start_col) (l2, params.Ast.end_col)
    else
      let first = String.sub ls.(l1 - 1) params.Ast.start_col (String.length ls.(l1 - 1) - params.Ast.start_col) in
      let mid = List.init (l2 - l1 - 1) (fun i -> String.trim ls.(l1 + i)) in
      let last = String.trim (String.sub ls.(l2 - 1) 0 params.Ast.end_col) in
      Some (String.concat " " ((first :: mid) @ [ last ]))

(* [text] with [ins] inserted at [p], where [text] starts at [start]; for a
   help line showing the edited signature. *)
let insert_in ~(start : Ast.span) (text : string) (p : Ast.span) (ins : string) : string option =
  if p.Ast.start_line = start.Ast.start_line && start.Ast.start_line = start.Ast.end_line then
    let k = p.Ast.start_col - start.Ast.start_col in
    if k >= 0 && k <= String.length text then Some (String.sub text 0 k ^ ins ^ String.sub text k (String.length text - k))
    else None
  else None

(* [text] with the span [p] replaced by [ins], where [text] starts at
   [start] and [p] is on its line. *)
let replace_in ~(start : Ast.span) (text : string) (p : Ast.span) (ins : string) : string option =
  if p.Ast.start_line = start.Ast.start_line && p.Ast.end_line = p.Ast.start_line
     && start.Ast.start_line = start.Ast.end_line then
    let k = p.Ast.start_col - start.Ast.start_col and e = p.Ast.end_col - start.Ast.start_col in
    if k >= 0 && k <= e && e <= String.length text then
      Some (String.sub text 0 k ^ ins ^ String.sub text e (String.length text - e))
    else None
  else None

(* The [n]th fresh capture variable name ([n] from 0): `c`, `c2`, `c3`, …,
   skipping [taken]. *)
let fresh_var (taken : string list) (n : int) : string =
  let rec go i k =
    let v = if i = 1 then "c" else "c" ^ string_of_int i in
    if List.mem v taken then go (i + 1) k else if k = 0 then v else go (i + 1) (k - 1)
  in
  go 1 n

(* ── the narrow form of a set written on an arrow ───────────────────────── *)

(* A set written on an arrow is the nearest one above every position inside
   it, so `(Conn -> Conn needs S)` also says both `Conn`s may capture [S]
   (8c-2): a caller then refuses the closure's result wherever a bare `Conn`
   is expected.  The narrow form writes `needs ()` on each position inside
   the arrow that can hold a function value and is not one the inference
   says carries the set, so the set describes what the closure itself
   reaches: `((Conn needs ()) -> (Conn needs ()) needs S)`.

   A position's [role] is whether the function being fixed hands its value
   out ([`Out]: what a returned closure returns, what the function passes to
   a callback parameter) or receives it from outside ([`In]: what a returned
   closure is given, what a callback parameter returns).  [keeps v] says the
   set must stay on the out position whose own set is [v]; an in position is
   given `needs ()` unless [keeps_in v] (by default never: nothing in the
   body says what outside code will hand it). *)

module T = Capture_ty

let own_set (t : T.t) : T.svar option =
  match t with T.Arrow (_, _, v) | T.Con (_, _, Some v) -> Some v | _ -> None

let unhole (t : T.t) : T.t = match t with T.Hole { h_ty = Some t; _ } -> t | t -> t

exception Unprintable

(* [w] as source, as written (no position changed). *)
let rec plain_text (w : Ast.ty) : string =
  match w with
  | Ast.TyCon (n, []) -> n.Ast.txt
  | Ast.TyCon (n, args) -> n.Ast.txt ^ "(" ^ String.concat ", " (List.map plain_text args) ^ ")"
  | Ast.TyVar n -> n.Ast.txt
  | Ast.TyArrow (a, b) -> arrow_param a ^ " -> " ^ plain_text b
  | Ast.TyTuple ts -> "(" ^ String.concat ", " (List.map plain_text ts) ^ ")"
  | Ast.TyRecord fs ->
    "{ " ^ String.concat ", " (List.map (fun ((n : Ast.name), t) -> n.Ast.txt ^ " : " ^ plain_text t) fs) ^ " }"
  (* a set inside a type's parentheses or a tuple must be parenthesised *)
  | Ast.TyNeeds (t, es) -> "(" ^ plain_text t ^ " needs " ^ Ast.show_needs es ^ ")"
  | Ast.TyLinear (Ast.Linear, t) -> "linear " ^ plain_text t
  | Ast.TyLinear (Ast.Affine, t) -> "affine " ^ plain_text t
  | Ast.TyLinear (_, t) -> plain_text t
  | Ast.TyScoped t -> "scoped " ^ plain_text t
  | Ast.TyNat n -> string_of_int n
  | Ast.TyNatOp _ | Ast.TyChan _ | Ast.TyRefine _ -> raise Unprintable

(* An arrow's parameter: parenthesised when it is itself an arrow. *)
and arrow_param (a : Ast.ty) : string =
  match a with Ast.TyArrow _ -> "(" ^ plain_text a ^ ")" | a -> plain_text a

(* The narrow text of a bare written type [w] whose capture shape is [t],
   the value the caller writes a set on, or [None] when no position inside
   it needs `needs ()` (the caller keeps the text as written) or it cannot
   be printed back. *)
let narrow ?(keeps_in = fun _ -> false) ~(keeps : T.svar -> bool) ~(top_role : [ `In | `Out ]) (w : Ast.ty) (t : T.t)
  : string option =
  let changed = ref false in
  let flip = function `In -> `Out | `Out -> `In in
  (* Whether the set must stay on a position: its own set does, or one of
     the positions inside it with the same role does (a value that holds a
     capturing one captures too). *)
  let rec stays role (t : T.t) : bool =
    let t = unhole t in
    (match own_set t with Some v -> if role = `Out then keeps v else keeps_in v | None -> false)
    ||
    match t with
    | T.Arrow (a, b, _) -> stays (flip role) a || stays role b
    | T.Con (_, ts, _) | T.Tuple ts -> List.exists (stays role) ts
    | T.Record fs -> List.exists (fun (_, x) -> stays role x) fs
    | _ -> false
  in
  let narrowed role (t : T.t) = own_set (unhole t) <> None && not (stays role t) in
  (* [w] at a position inside the set *)
  let rec pos role (w : Ast.ty) (t : T.t) : string =
    match w with
    (* a set written here already bounds everything inside it *)
    | Ast.TyNeeds _ | Ast.TyVar _ -> plain_text w
    | Ast.TyLinear (l, w') ->
      (match l with Ast.Linear -> "linear " | Ast.Affine -> "affine " | _ -> "") ^ pos role w' t
    | Ast.TyScoped w' -> "scoped " ^ pos role w' t
    | _ when narrowed role t ->
      changed := true;
      "(" ^ plain_text w ^ " needs ())"
    | _ -> inside role w t
  (* [w]'s own text, each position inside it narrowed *)
  and inside role (w : Ast.ty) (t : T.t) : string =
    match w, unhole t with
    | Ast.TyArrow (a, b), T.Arrow (ta, tb, _) ->
      let r = flip role in
      (match a with
       | Ast.TyArrow _ when not (narrowed r ta) -> "(" ^ inside r a ta ^ ")"
       | _ -> pos r a ta)
      ^ " -> "
      ^ (match b, unhole tb with
         (* The next arrow of a chain is the same function's next argument
            (`A -> B -> C` is how a two-argument function is written), and
            the set written at the end of the chain covers it: `needs ()`
            on it would contradict that set at every call. *)
         | Ast.TyArrow _, T.Arrow _ -> inside role b tb
         | _ -> pos role b tb)
    | Ast.TyCon (n, ws), T.Con (_, ts, _) when ws <> [] && List.length ws = List.length ts ->
      n.Ast.txt ^ "(" ^ String.concat ", " (List.map2 (pos role) ws ts) ^ ")"
    | Ast.TyTuple ws, T.Tuple ts when List.length ws = List.length ts ->
      "(" ^ String.concat ", " (List.map2 (pos role) ws ts) ^ ")"
    | _ -> plain_text w
  in
  match (try Some (inside top_role w t) with Unprintable -> None) with
  | Some s when !changed -> Some s
  | _ -> None

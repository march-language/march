(* The primitives of the AST wire format (see gen/gen_wire.ml): what the
   generated writer and reader in ast_wire.ml are made of. *)

exception Bad of string

module W = struct
  let sep b = Buffer.add_char b ' '
  let open_ b = Buffer.add_char b '('
  let close b = Buffer.add_char b ')'
  let tag b k = Buffer.add_char b '('; Buffer.add_string b (string_of_int k)
  let int b n = sep b; Buffer.add_string b (string_of_int n)
  let bool b v = sep b; Buffer.add_char b (if v then '1' else '0')
  let float b f = sep b; Buffer.add_string b (Printf.sprintf "%.17g" f)

  let raw_string b s =
    Buffer.add_char b '"';
    String.iter
      (function
        | '\\' -> Buffer.add_string b "\\\\"
        | '"' -> Buffer.add_string b "\\\""
        | '\n' -> Buffer.add_string b "\\n"
        | '\r' -> Buffer.add_string b "\\r"
        | c -> Buffer.add_char b c)
      s;
    Buffer.add_char b '"'

  let string b s = sep b; raw_string b s

  (* [item] writes its own leading space. *)
  let list b item xs = sep b; Buffer.add_char b '['; List.iter item xs; Buffer.add_char b ']'
  let option b item = function None -> sep b; Buffer.add_string b "()" | Some x -> sep b; open_ b; item x; close b
end

module R = struct
  type t = { s : string; mutable pos : int }

  let make s = { s; pos = 0 }

  let bad r what =
    let from = max 0 (r.pos - 30) in
    raise (Bad (Printf.sprintf "wire: expected %s at byte %d, near %S" what r.pos
                  (String.sub r.s from (min 60 (String.length r.s - from)))))

  let skip r =
    while r.pos < String.length r.s && (match r.s.[r.pos] with ' ' | '\n' | '\r' | '\t' -> true | _ -> false) do
      r.pos <- r.pos + 1
    done

  let peek r = skip r; if r.pos < String.length r.s then r.s.[r.pos] else '\000'
  let expect r c what = if peek r = c then r.pos <- r.pos + 1 else bad r what
  let open_ r = expect r '(' "`(`"
  let close r = expect r ')' "`)`"

  (* The run of bytes up to the next space or bracket. *)
  let word r =
    skip r;
    let start = r.pos in
    while r.pos < String.length r.s && (match r.s.[r.pos] with ' ' | '(' | ')' | '[' | ']' | '\n' -> false | _ -> true) do
      r.pos <- r.pos + 1
    done;
    String.sub r.s start (r.pos - start)

  let int r = match int_of_string_opt (word r) with Some n -> n | None -> bad r "an integer"
  let float r = match float_of_string_opt (word r) with Some f -> f | None -> bad r "a float"
  let bool r = match word r with "1" -> true | "0" -> false | _ -> bad r "0 or 1"

  let string r =
    expect r '"' "a string";
    let b = Buffer.create 32 in
    let rec go () =
      if r.pos >= String.length r.s then bad r "the end of a string";
      let c = r.s.[r.pos] in
      r.pos <- r.pos + 1;
      if c = '"' then ()
      else if c = '\\' then begin
        if r.pos >= String.length r.s then bad r "an escape";
        (match r.s.[r.pos] with
         | 'n' -> Buffer.add_char b '\n'
         | 'r' -> Buffer.add_char b '\r'
         | ('\\' | '"') as e -> Buffer.add_char b e
         | _ -> bad r "an escape");
        r.pos <- r.pos + 1;
        go ()
      end
      else begin Buffer.add_char b c; go () end
    in
    go ();
    Buffer.contents b

  let list item r =
    expect r '[' "`[`";
    let rec go acc = if peek r = ']' then (r.pos <- r.pos + 1; List.rev acc) else go (item r :: acc) in
    go []

  let option item r =
    open_ r;
    if peek r = ')' then (r.pos <- r.pos + 1; None)
    else begin
      let v = item r in
      close r;
      Some v
    end

  (* Nothing but blanks may follow the value. *)
  let finish r = skip r; if r.pos <> String.length r.s then bad r "the end of the text"
end

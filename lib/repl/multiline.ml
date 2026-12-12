(** Multi-line input completion heuristics for the REPL.
    Migrated from bin/main.ml. *)

(** Count exact whole-word occurrences of [tok] in [buf]. *)
let count_token tok buf =
  let words = Str.split (Str.regexp "[^a-zA-Z0-9_']") buf in
  List.length (List.filter (( = ) tok) words)


(** [buf] with `--` line comments and string literals (including
    triple-quoted ones) blanked to spaces, so keyword counting sees only
    code.  An unterminated string blanks to the end. *)
let code_only buf =
  let n = String.length buf in
  let out = Bytes.of_string buf in
  let blank i = if Bytes.get out i <> '\n' then Bytes.set out i ' ' in
  let i = ref 0 in
  while !i < n do
    if buf.[!i] = '-' && !i + 1 < n && buf.[!i + 1] = '-' then begin
      while !i < n && buf.[!i] <> '\n' do blank !i; incr i done
    end else if !i + 2 < n && String.sub buf !i 3 = "\"\"\"" then begin
      blank !i; blank (!i + 1); blank (!i + 2);
      i := !i + 3;
      while !i < n && not (!i + 2 < n && String.sub buf !i 3 = "\"\"\"") do blank !i; incr i done;
      for k = !i to min (n - 1) (!i + 2) do blank k done;
      i := !i + 3
    end else if buf.[!i] = '"' then begin
      blank !i; incr i;
      while !i < n && buf.[!i] <> '"' do
        if buf.[!i] = '\\' && !i + 1 < n then (blank !i; incr i);
        blank !i; incr i
      done;
      if !i < n then blank !i;
      incr i
    end else incr i
  done;
  Bytes.to_string out

(** Net depth of open blocks: do openers minus end closers, counted outside
    comments and string literals (a comment such as "-- rows that do not
    parse" used to leave the input waiting for an `end` that never came). *)
let do_end_depth buf =
  let code = code_only buf in
  count_token "do" code - count_token "end" code

(** Net depth of unmatched bracket/paren/brace characters, skipping over
    string literals (double-quoted) and line comments (--).
    Positive means we are inside an unclosed delimiter. *)
let bracket_depth buf =
  let n = String.length buf in
  let depth = ref 0 in
  let i = ref 0 in
  while !i < n do
    let c = buf.[!i] in
    (* Line comment: skip to end of line *)
    if c = '-' && !i + 1 < n && buf.[!i + 1] = '-' then begin
      while !i < n && buf.[!i] <> '\n' do incr i done
    end
    (* String literal: skip to closing double-quote, handling backslash escapes *)
    else if c = '"' then begin
      incr i;
      while !i < n && buf.[!i] <> '"' do
        if buf.[!i] = '\\' then incr i;
        incr i
      done;
      incr i
    end
    else begin
      (match c with
       | '(' | '[' | '{' -> incr depth
       | ')' | ']' | '}' -> decr depth
       | _ -> ());
      incr i
    end
  done;
  !depth

(** Last non-blank line in [buf], trimmed. *)
let last_non_blank_line buf =
  let lines = String.split_on_char '\n' buf in
  match List.rev (List.filter (fun l -> String.trim l <> "") lines) with
  | []     -> ""
  | l :: _ -> String.trim l

(** True if the last non-blank line ends with the token "with" (record update)
    or is a match opener ending in "do".  Both forms require more input. *)
let ends_with_with buf =
  let l = last_non_blank_line buf in
  let words = String.split_on_char ' ' (String.trim l) in
  match List.rev words with
  | "with" :: _ -> true
  | _            -> false

(** True if the last non-blank line starts with '|' (match arm continuation). *)
let starts_with_pipe buf =
  let l = last_non_blank_line buf in
  String.length l > 0 && l.[0] = '|'

(** True if the last non-blank line ends with a token that implies the
    expression continues on the next line: trailing [=] (let/fn binding),
    [->] (lambda or match arm arrow), [|>] (pipe forward), binary operators
    [++]/[+]/[-]/[*]/[/], or keywords [then]/[else]. *)
let ends_with_continuation buf =
  let l = last_non_blank_line buf in
  let n = String.length l in
  if n = 0 then false
  else begin
    (* Trailing -> (lambda/match arrow) but not |> *)
    let trailing_arrow =
      n >= 2 && l.[n-1] = '>' && l.[n-2] = '-' in
    (* Trailing |> (pipe forward) *)
    let trailing_pipe =
      n >= 2 && l.[n-1] = '>' && l.[n-2] = '|' in
    (* Trailing = but not ==, !=, <=, >= *)
    let trailing_eq =
      l.[n-1] = '='
      && not (n >= 2 &&
              (l.[n-2] = '=' || l.[n-2] = '!' || l.[n-2] = '<' || l.[n-2] = '>')) in
    (* Trailing binary operators that imply a right operand follows *)
    let trailing_binop =
      (n >= 2 && l.[n-1] = '+' && l.[n-2] = '+')  (* ++ *)
      || (l.[n-1] = '+' && (n < 2 || l.[n-2] <> '+'))  (* + but not ++ *)
      || (l.[n-1] = '-' && (n < 2 || (l.[n-2] <> '-' && l.[n-2] <> '>')))  (* - but not -- or -> *)
      (* * but not the glob of `use Foo.*` *)
      || (l.[n-1] = '*' && (n < 2 || l.[n-2] <> '.'))
      || (l.[n-1] = '/' && (n < 2 || l.[n-2] <> '/')) in  (* / but not // *)
    (* Trailing keyword: else (a right branch must follow).  `then` is not
       March syntax — submitting immediately surfaces the targeted error. *)
    let trailing_kw =
      let words = String.split_on_char ' ' (String.trim l) in
      match List.rev words with
      | w :: _ -> w = "else"
      | []     -> false
    in
    trailing_arrow || trailing_pipe || trailing_eq || trailing_binop || trailing_kw
  end

(** True when [buf] appears syntactically complete (safe to submit). *)
let is_complete buf =
  do_end_depth buf <= 0
  && bracket_depth buf <= 0
  && not (ends_with_with buf)
  && not (starts_with_pipe buf)
  && not (ends_with_continuation buf)

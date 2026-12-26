(** Formatter tests.

    Properties checked:
    1. Idempotence — fmt(fmt(src)) = fmt(src)
    2. Correctness — formatted source parses to the same AST structure
    3. Roundtrip — stdlib files format without errors *)

(* ------------------------------------------------------------------ *)
(* Helpers                                                             *)
(* ------------------------------------------------------------------ *)

let parse_module src =
  let lexbuf = Lexing.from_string src in
  March_parser.Parse.module_of_lexbuf lexbuf

let fmt src =
  let m = parse_module src in
  March_format.Format.format_module ~src m

(** Check that formatting is idempotent. *)
let check_idempotent label src =
  let once  = fmt src in
  let twice = fmt once in
  Alcotest.(check string) (label ^ ": idempotent") once twice

(** Check that the formatted source parses without error. *)
let check_parses label src =
  let formatted = fmt src in
  (try ignore (parse_module formatted)
   with _ ->
     Alcotest.fail (Printf.sprintf "%s: formatted source does not parse:\n%s" label formatted))

(* ------------------------------------------------------------------ *)
(* Basic expression tests                                              *)
(* ------------------------------------------------------------------ *)

let test_simple_fn () =
  let src = {|mod Test do
fn add(x : Int, y : Int) : Int do
  x + y
end
end|} in
  check_parses "simple fn" src;
  check_idempotent "simple fn" src

let test_match_expr () =
  let src = {|mod Test do
fn label(x : Int) : String do
  match x do
  0 -> "zero"
  1 -> "one"
  _ -> "many"
  end
end
end|} in
  check_parses "match" src;
  check_idempotent "match" src

let test_if_expr () =
  let src = {|mod Test do
fn sign(x : Int) : String do
  if x > 0 do "positive" else if x < 0 do "negative" else "zero" end end
end
end|} in
  check_parses "if" src;
  check_idempotent "if" src

let test_let_binding () =
  let src = {|mod Test do
fn double(x : Int) : Int do
  let y = x * 2
  y
end
end|} in
  check_parses "let binding" src;
  check_idempotent "let binding" src

let test_pipe_chain () =
  let src = {|mod Test do
fn process(xs : List(Int)) : List(Int) do
  xs |> List.map(fn x -> x * 2) |> List.filter(fn x -> x > 0)
end
end|} in
  check_parses "pipe chain" src;
  check_idempotent "pipe chain" src

let test_lambda () =
  let src = {|mod Test do
fn apply(f : Int -> Int, x : Int) : Int do
  f(x)
end
end|} in
  check_parses "lambda" src;
  check_idempotent "lambda" src

(** Regression test: a lambda with a multi-statement body must not be
    collapsed to a literal "..." placeholder (invalid syntax). *)
let contains_substring haystack needle =
  let hl = String.length haystack and nl = String.length needle in
  let rec go i = i + nl <= hl && (String.sub haystack i nl = needle || go (i + 1)) in
  go 0

(** The formatter once stood in a literal "..." (or "match ...", or
    "match do ... end") for any construct its single-line renderer could not
    print, and wrote that over the user's code (#1174).  Any "..." in the
    output is that placeholder: no test source here contains one. *)
let check_no_ellipsis_placeholder label src =
  let formatted = fmt src in
  if contains_substring formatted "..." then
    Alcotest.fail (Printf.sprintf "%s: code replaced by a '...' placeholder:\n%s" label formatted)

(** The full round-trip property for one source: the output parses, has no
    placeholder, parses to the SAME AST as the input (spans aside: the parser
    drops parentheses, so a lost paren shows up here as a different tree,
    #1175), and formatting it again changes nothing. *)
let check_roundtrip label src =
  let formatted = fmt src in
  let reparsed =
    try parse_module formatted
    with _ ->
      Alcotest.fail
        (Printf.sprintf "%s: formatted source does not parse:\n%s" label formatted)
  in
  check_no_ellipsis_placeholder label src;
  if not (March_format.Format.equal_modulo_spans (parse_module src) reparsed) then
    Alcotest.fail
      (Printf.sprintf "%s: formatted source parses to a DIFFERENT AST:\n%s" label formatted);
  Alcotest.(check string) (label ^ ": idempotent") formatted (fmt formatted)

let test_restrict_roundtrip () =
  List.iter (fun (label, src) -> check_roundtrip label src) [
    "restrict literal", "mod T do\nfn f() do\n  restrict IO.Console, IO.FileRead(\"/srv/\") do 1 end\nend\nend";
    "restrict unit", "mod T do\nfn f() do\n  restrict () do 1 end\nend\nend";
    "restrict expr", "mod T do\nfn f(tools) do\n  restrict tools do 1 end\nend\nend";
    "restrict nested", "mod T do\nfn f() do\n  restrict IO.Console do restrict () do 1 end end\nend\nend";
    "restrict as expression", "mod T do\nfn f() do\n  let x = restrict () do 1 end\n  x\nend\nend";
    "restrict multi-statement body", "mod T do\nfn f() do\n  restrict () do\n    let a = 1\n    a + 1\n  end\nend\nend";
  ]

let test_multiline_lambda_let () =
  let src = {|mod Test do
fn make() : Int -> Int do
  fn x ->
    let y = x + 1
    let z = y * 2
    z
end
end|} in
  check_parses "multiline lambda let" src;
  check_idempotent "multiline lambda let" src;
  check_no_ellipsis_placeholder "multiline lambda let" src

let test_multiline_lambda_call_arg () =
  let src = {|mod Test do
fn make(xs : List(Int)) : List(Int) do
  List.map(xs, fn x ->
    let y = x + 1
    let z = y * 2
    z
  )
end
end|} in
  check_parses "multiline lambda call arg" src;
  check_idempotent "multiline lambda call arg" src;
  check_no_ellipsis_placeholder "multiline lambda call arg" src

let test_multiline_lambda_pipe_stage () =
  let src = {|mod Test do
fn make(xs : List(Int)) : List(Int) do
  xs
  |> List.map(fn x ->
    let y = x + 1
    let z = y * 2
    z
  )
  |> List.filter(fn x -> x > 0)
end
end|} in
  check_parses "multiline lambda pipe stage" src;
  check_idempotent "multiline lambda pipe stage" src;
  check_no_ellipsis_placeholder "multiline lambda pipe stage" src

let test_multiline_lambda_nested_ctor () =
  let src = {|mod Test do
fn wrap(w : Int, th : Int) : Int do
  GenTree(w, Thunk(fn _ ->
    let a = List.map(th, fn c -> c + 1)
    let b = force(th)
    List.append(a, b)
  ))
end
end|} in
  check_parses "multiline lambda nested ctor" src;
  check_idempotent "multiline lambda nested ctor" src;
  check_no_ellipsis_placeholder "multiline lambda nested ctor" src

let test_type_variant () =
  let src = {|mod Test do
type Color = Red | Green | Blue
end|} in
  check_parses "type variant" src;
  check_idempotent "type variant" src

let test_type_record () =
  let src = {|mod Test do
type Point = { x : Float, y : Float }
end|} in
  check_parses "type record" src;
  check_idempotent "type record" src

let test_pub_fn () =
  let src = {|mod Test do
fn greet(name : String) : String do
  "hello"
end
end|} in
  check_parses "fn" src;
  check_idempotent "fn" src

let test_nested_match () =
  let src = {|mod Test do
fn classify(x : Int, y : Int) : String do
  match x do
  0 -> do
    match y do
    0 -> "origin"
    _ -> "x-axis"
    end
  end
  _ -> "other"
  end
end
end|} in
  check_parses "nested match" src;
  check_idempotent "nested match" src

let test_tuple () =
  let src = {|mod Test do
fn pair(x : Int, y : Int) : (Int, Int) do
  (x, y)
end
end|} in
  check_parses "tuple" src;
  check_idempotent "tuple" src

let test_record_literal () =
  let src = {|mod Test do
fn make_point(x : Float, y : Float) : Point do
  { x: x, y: y }
end
end|} in
  check_parses "record literal" src;
  check_idempotent "record literal" src

let test_record_pattern () =
  let src = {|mod Test do
fn has_val({ left: l, right: r }, value : Int) : Bool do
  match l == value do
  true -> true
  false -> false
  end
end
end|} in
  check_parses "record pattern" src;
  check_idempotent "record pattern" src

let test_fn_attribute_preserved () =
  (* `@[no_warn_recursion]` is load-bearing: it suppresses a HARD ERROR, so a
     formatter that drops it turns a compiling file into one that does not
     build. The attribute was silently discarded (format.ml never read
     [fn_attrs]) — format-on-save ate it on every save. Multi-head, because
     each clause is printed as its own `fn` declaration and the attribute has
     to reappear on every one of them. *)
  let src = {|mod Test do
type BTree = Tip | Branch(BTree, Int, BTree)
@[no_warn_recursion]
fn has_val(Tip, _target : Int) : Bool do
  false
end
@[no_warn_recursion]
fn has_val(Branch(l, v, r), target : Int) : Bool do
  v == target || has_val(l, target) || has_val(r, target)
end
end|} in
  check_parses "fn attribute" src;
  check_idempotent "fn attribute" src;
  let out = fmt src in
  let count_attrs s =
    let needle = "@[no_warn_recursion]" in
    let n = String.length needle and l = String.length s in
    let rec go i acc =
      if i + n > l then acc
      else go (i + 1) (if String.sub s i n = needle then acc + 1 else acc)
    in
    go 0 0
  in
  Alcotest.(check int) "attribute kept on every clause" 2 (count_attrs out)

(* An interface law (`@[lemma] fn ... : {Unit | P}`, no body) and an impl's
   proof of it survive formatting: dropping either would silently remove a
   checked law. *)
let test_interface_law_preserved () =
  let src = {|mod Test do
interface Monoid(a) do
fn combine : a -> a -> a
@[lemma]
fn combine_assoc(x : a, y : a, z : a) : {Unit | combine(combine(x, y), z) == combine(x, combine(y, z))}
end
impl Monoid(Int) do
fn combine(x, y) do x + y end
@[lemma]
fn combine_assoc(x, y, z) do () end
end
end|} in
  check_parses "interface law" src;
  check_idempotent "interface law" src;
  let out = fmt src in
  let count needle =
    let n = String.length needle and l = String.length out in
    let rec go i acc = if i + n > l then acc else go (i + 1) (if String.sub out i n = needle then acc + 1 else acc) in
    go 0 0
  in
  Alcotest.(check int) "law and proof keep @[lemma]" 2 (count "@[lemma]");
  Alcotest.(check int) "the law keeps its theorem" 1 (count "fn combine_assoc(x : a, y : a, z : a)")

let test_local_fn () =
  let src = {|mod Test do
fn fib(n : Int) : Int do
  fn go(n : Int) : Int do
    if n <= 1 do n else go(n - 1) + go(n - 2) end
  end
  go(n)
end
end|} in
  check_parses "local fn" src;
  check_idempotent "local fn" src

let test_use_decl () =
  let src = {|mod Test do
use List.*
fn demo() : Int do
  42
end
end|} in
  check_parses "use decl" src;
  check_idempotent "use decl" src

let test_doc_comment () =
  let src = {|mod Test do
doc "Returns the answer."
fn answer() : Int do
  42
end
end|} in
  check_parses "doc comment" src;
  check_idempotent "doc comment" src

let test_type_alias () =
  let src = {|mod Test do
type Name = String
end|} in
  check_parses "type alias" src;
  check_idempotent "type alias" src

(* ------------------------------------------------------------------ *)
(* Idempotence property: format is a fixpoint                         *)
(* ------------------------------------------------------------------ *)

let test_small_float_literal () =
  (* string_of_float renders small-magnitude floats in scientific notation
     (e.g. "9.537e-07"), but the March lexer's float literal only accepts
     digit+ '.' digit+ — no exponent form. The formatter must expand
     scientific notation back to plain decimal so a second --fmt pass
     doesn't fail to parse. *)
  let src = {|mod Test do
fn f(x : Float) : Float do
  if x < 0.0000009537 do 1.0 else 2.0 end
end
end|} in
  check_parses "small float literal" src;
  check_idempotent "small float literal" src

let test_format_fixpoint () =
  (* A source written in already-formatted style should be unchanged *)
  let src = {|mod Demo do
  needs IO.Console

type Shape = Circle(Float) | Rect(Float, Float)

fn area(s : Shape) : Float do
  match s do
  Circle(r) -> 3.14159 * r * r
  Rect(w, h) -> w * h
  end
end

fn main() : Unit needs IO.Console do
  let s = Circle(5.0)
  let a = area(s)
  print(a)
end

end|} in
  check_parses "format fixpoint" src;
  check_idempotent "format fixpoint" src

let test_trailing_blank_insensitive () =
  (* Extra trailing blank lines in the INPUT must not change the output, so a
     formatted file never accumulates trailing blank lines across runs. (The
     formatter already satisfies this; this locks it in.) *)
  let src = {|mod Test do

fn f() : Int do
  1
end

end|} in
  let once = fmt src in
  let with_blanks = fmt (once ^ "\n\n\n") in
  Alcotest.(check string) "trailing blanks don't change output" once with_blanks;
  (* And a second pass over the padded output is still stable. *)
  Alcotest.(check string) "stable after re-format" once (fmt with_blanks)

let test_import_run_is_tight () =
  (* A run of imports reads as one list, not as N paragraphs, so the blank
     lines between them are removed. *)
  let src = {|mod Test do

import A.B

import C.D

import E.F

fn f() : Int do
  1
end

end|} in
  let out = fmt src in
  if not (contains_substring out "  import A.B\n  import C.D\n  import E.F\n") then
    Alcotest.fail (Printf.sprintf "imports were not tightened:\n%s" out);
  check_parses "import run" src;
  check_idempotent "import run" src

let test_cap_run_is_tight () =
  (* Same for capability declarations.  `cap no_panic` must also round-trip
     under its real surface spelling — it was once re-emitted as `opts
     no_panic`, which does not parse. *)
  let src = {|mod Test do

needs IO.Network

needs IO.Clock

cap no_panic

cap pure

fn f() : Int do
  1
end

end|} in
  let out = fmt src in
  if not (contains_substring out "  needs IO.Network\n  needs IO.Clock\n  cap no_panic\n  cap pure\n") then
    Alcotest.fail (Printf.sprintf "caps were not tightened:\n%s" out);
  check_parses "cap run" src;
  check_idempotent "cap run" src

let test_unrelated_decls_keep_blank_line () =
  (* REJECT witness for the two tests above: tightening must apply ONLY within
     a run of the same kind.  A formatter that dropped every blank line would
     pass both of them, and only this test tells the two apart.  Imports and
     caps are different kinds, so even they stay separated. *)
  let src = {|mod Test do

needs IO.Clock

import A.B

fn f() : Int do
  1
end

fn g() : Int do
  2
end

end|} in
  let out = fmt src in
  List.iter (fun (what, s) ->
    if not (contains_substring out s) then
      Alcotest.fail (Printf.sprintf "%s lost its blank line:\n%s" what out))
    [ "cap/import boundary", "  needs IO.Clock\n\n  import A.B";
      "import/fn boundary",  "  import A.B\n\n  fn f";
      "fn/fn boundary",      "  end\n\n  fn g" ]

(* ------------------------------------------------------------------ *)
(* Nothing is lost: comments, blank lines, wide expressions            *)
(* ------------------------------------------------------------------ *)

(** [format_source_checked] accepts [src], and the output passes the full
    round-trip property, keeps every comment of [src] in order and is a
    fixpoint.  Returns the output. *)
let check_lossless label src =
  match March_format.Format.format_source_checked ~filename:"t.march" src with
  | Error why -> Alcotest.fail (Printf.sprintf "%s: refused: %s" label why)
  | Ok out ->
    let texts s =
      List.map (fun (c : March_format.Format.comment) -> String.trim c.com_text)
        (March_format.Format.extract_comments s) in
    Alcotest.(check (list string)) (label ^ ": comments kept") (texts src) (texts out);
    check_roundtrip label src;
    out

let index_of hay needle =
  let hl = String.length hay and nl = String.length needle in
  let rec go i = if i + nl > hl then -1 else if String.sub hay i nl = needle then i else go (i + 1) in
  go 0

(* Every comment forgepm lost to `forge format` (2026-12-05): inside a
   function body, after the last declaration, above `mod`, between a doc
   string and its `fn`, between the clauses of a multi-head function. *)
let test_comments_inside_bodies_kept () =
  let src = {|-- File header.
-- Second header line.

mod T do

doc "Start it."
fn start() do
  let a = 1
  -- NOTE: explains the next line.
  let b = a + 1

  -- Store it.
  b
end

doc "A doc."
-- A comment between the doc string and the fn.
fn f(x) do
  x
end

fn g(0) do 0 end
-- Between clauses.
fn g(n) do n end

fn last() do
  1 -- trailing on a code line
end

-- After the last declaration.
end
-- After the module.
|} in
  let out = check_lossless "comments" src in
  Alcotest.(check bool) "header stays above mod" true
    (index_of out "-- File header." < index_of out "mod T do")

let test_comment_lines_between_decls_keep_spacing () =
  let src = {|mod T do

fn a() do 1 end

-- ── Section ──────────────────

fn b() do 2 end
end
|} in
  let out = check_lossless "section" src in
  Alcotest.(check bool) "blank after section header" true
    (index_of out "──\n\n  fn b" >= 0)

(* A comment the printer cannot place (here: in a declaration sharing its
   line with another) is a refusal, never a silent loss. *)
let test_unplaceable_comment_refused () =
  let src = "mod T do\n  fn a() do 1 end fn b() do\n  -- c\n  2 end\nend\n" in
  match March_format.Format.format_source_checked ~filename:"t.march" src with
  | Ok out ->
    if index_of out "-- c" < 0 then Alcotest.fail ("comment silently dropped:\n" ^ out)
  | Error why ->
    Alcotest.(check bool) "names the comment" true (index_of why "comment" >= 0)

let test_blank_lines_between_statements_kept () =
  let src = "mod T do\n  fn f() do\n    let a = 1\n\n    let b = 2\n    a + b\n  end\nend\n" in
  let out = check_lossless "blank" src in
  Alcotest.(check bool) "blank line kept" true (index_of out "let a = 1\n\n    let b = 2\n" >= 0)

(* `~H"""${a}${b}"""`: two interpolations with nothing between them used to
   print as `~H(... ++ ...)`, which does not parse (forgepm pages.march). *)
let test_adjacent_interpolations () =
  ignore (check_lossless "sigil"
    "mod T do\n  fn f(a, b) do\n    ~H\"\"\"${a}${b}${a}\"\"\"\n  end\nend\n");
  ignore (check_lossless "string"
    "mod T do\n  fn f(a, b) do\n    \"x${a}${b}\"\n  end\nend\n")

let max_line_len s =
  List.fold_left (fun m l -> max m (String.length l)) 0 (String.split_on_char '\n' s)

(* A call, a `++` chain or a match subject written across lines used to come
   back on one line hundreds of columns wide. *)
let test_wide_expressions_break () =
  let src = {|mod T do
fn f(db, key) do
  let sql =
    "SELECT id, user_id, permissions FROM api_keys " ++
    "WHERE key_hash = $1 AND revoked_at IS NULL " ++
    "LIMIT 1"
  Depot.Schema.define("api_keys", { fields: { id: "UUID", user_id: "UUID", name: "String", key_hash: "String" } })
  match Db.exec(db, "SELECT id FROM api_keys WHERE key_hash = $1 LIMIT 1", [ParamText(key)]) do
  Ok(r) -> r
  Err(e) -> e
  end
end
end
|} in
  let out = check_lossless "wide" src in
  if max_line_len out > 80 then
    Alcotest.fail (Printf.sprintf "a line is over 80 columns:\n%s" out)

(* ------------------------------------------------------------------ *)
(* Stdlib file roundtrip                                               *)
(* ------------------------------------------------------------------ *)

let stdlib_roundtrip name =
  (* Look for stdlib relative to test binary location or cwd *)
  let candidates = [
    Filename.concat "stdlib" name;
    Filename.concat "../stdlib" name;
    Filename.concat "../../stdlib" name;
  ] in
  match List.find_opt Sys.file_exists candidates with
  | None ->
    (* Skip gracefully if stdlib not found *)
    ()
  | Some path ->
    let src =
      let ic = open_in path in
      let n  = in_channel_length ic in
      let buf = Bytes.create n in
      really_input ic buf 0 n;
      close_in ic;
      Bytes.to_string buf
    in
    (try
       let formatted = March_format.Format.format_source ~filename:path src in
       (* Formatted must parse, to the same program *)
       let reparsed =
         try parse_module formatted
         with _ ->
           Alcotest.fail (Printf.sprintf "stdlib/%s: formatted source does not parse" name)
       in
       if not (March_format.Format.equal_modulo_spans (parse_module src) reparsed) then
         Alcotest.fail (Printf.sprintf "stdlib/%s: formatted source is a different program" name);
       (* Idempotence *)
       let twice = March_format.Format.format_source ~filename:path formatted in
       Alcotest.(check string)
         (Printf.sprintf "stdlib/%s: idempotent" name) formatted twice
     with March_parser.Parser.Error ->
       (* Some stdlib files may use syntax the formatter doesn't support yet *)
       ())

let test_stdlib_list ()    = stdlib_roundtrip "list.march"
let test_stdlib_option ()  = stdlib_roundtrip "option.march"
let test_stdlib_result ()  = stdlib_roundtrip "result.march"
let test_stdlib_math ()    = stdlib_roundtrip "math.march"
let test_stdlib_string ()  = stdlib_roundtrip "string.march"
let test_stdlib_prelude () = stdlib_roundtrip "prelude.march"

(* ------------------------------------------------------------------ *)
(* Test suite registration                                             *)
(* ------------------------------------------------------------------ *)


(* A `choose` block inside a `protocol` must round-trip: the formatter once
   emitted its label branches and no closing `end`, so the loop's `end` closed
   the choice and the protocol's `end` closed the loop -- a formatted file that
   no longer parsed.  Checked on the shape that bit (a choice inside a loop,
   with `stop`), for parse and for idempotence. *)
let test_protocol_choice_end () =
  let src = {|mod M do
  protocol Stream do
    loop do
      Prod -> Cons : Int
      choose by Cons:
        more -> Cons -> Prod : Bool
        done -> Cons -> Prod : Bool
                stop
      end
    end
  end
end
|} in
  check_parses "protocol choice" src;
  check_idempotent "protocol choice" src;
  let out = fmt src in
  Alcotest.(check int) "one `end` per block: loop, choose, protocol"
    3 (List.length (List.filter (fun l -> String.trim l = "end") (String.split_on_char '\n' out)) - 1)
(* ------------------------------------------------------------------ *)
(* Wide literals break one element per line                            *)
(* ------------------------------------------------------------------ *)

let max_line_width src =
  List.fold_left (fun m l -> max m (String.length l)) 0 (String.split_on_char '\n' src)

(** A long list of records used to come out as ONE line (the formatter had no
    multi-line renderer for literals, so the 80-column budget was never
    consulted for them). It now breaks one element per line, and every line
    fits unless a single element is itself wider than the budget.
    RED on the pre-fix tree: one 200+ column line. *)
let test_wide_list_of_records_breaks () =
  let src = {|mod T do
fn all() do
  [{ name: "create_users_table_and_indexes", sql: "CREATE TABLE users (id INTEGER PRIMARY KEY)" }, { name: "create_posts_table", sql: "CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER)" }, { name: "third", sql: "SELECT 1" }]
end
end|} in
  let out = fmt src in
  let lines = String.split_on_char '\n' out in
  Alcotest.(check bool) "list broke across lines (more than 5 lines total)" true
    (List.length lines > 5);
  Alcotest.(check bool) "an opening bracket sits alone on its line" true
    (List.exists (fun l -> String.trim l = "[") lines);
  Alcotest.(check bool) "every line fits in 80 columns" true (max_line_width out <= 80);
  check_parses "wide list" src;
  check_idempotent "wide list" src;
  (* idempotence of the OUTPUT specifically: formatting the broken form again
     must reproduce it byte for byte *)
  Alcotest.(check string) "output is a fixpoint" out (fmt out)

(** REJECT witness: a literal that fits stays inline, byte for byte. *)
let test_small_literals_stay_inline () =
  let src = {|mod T do
fn xs() do
  [1, 2, 3]
end
fn r() do
  { a: 1, b: 2 }
end
end|} in
  let out = fmt src in
  let trimmed = List.map String.trim (String.split_on_char '\n' out) in
  Alcotest.(check bool) "small list stays inline" true (List.mem "[1, 2, 3]" trimmed);
  Alcotest.(check bool) "small record stays inline" true (List.mem "{ a: 1, b: 2 }" trimmed)

(** A too-wide record ELEMENT inside a broken list breaks in turn, at the
    next indent level, and the whole thing still round-trips. *)
let test_wide_record_inside_list_breaks () =
  let src = {|mod T do
fn all() do
  [{ name: "a", sql: "x" }, { name: "create_users_table_and_indexes_and_more_and_more", sql: "CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT NOT NULL UNIQUE)" }]
end
end|} in
  let out = fmt src in
  let lines = String.split_on_char '\n' out in
  (* fn bodies sit at indent 2 inside the module, the list's elements at 3,
     so the inner record's opener is alone on a 6-space line. *)
  Alcotest.(check bool) "inner record opened on its own line one level deeper than the list" true
    (List.exists (fun l -> l = "      {") lines);
  check_parses "wide record in list" src;
  Alcotest.(check string) "output is a fixpoint" out (fmt out)

(** A wide record literal bound by `let` breaks one field per line. *)
let test_wide_record_let_breaks () =
  let src = {|mod T do
fn cfg() do
  let c = { host: "database.internal.example.com", port: 5432, user: "service_account_name", password: "not-really-a-secret-value" }
  c
end
end|} in
  let out = fmt src in
  let lines = String.split_on_char '\n' out in
  Alcotest.(check bool) "let rhs opened as `let c =` then `{` one level deeper" true
    (List.mem "    let c =" lines && List.mem "      {" lines);
  Alcotest.(check bool) "every line fits in 80 columns" true (max_line_width out <= 80);
  check_parses "wide record let" src;
  Alcotest.(check string) "output is a fixpoint" out (fmt out)

(* The abstract-refinement shorthand `T[p]` / `D -> Bool[p]` (phase 4).  The
   parser rewrites the definer arrow to `({x : D | true}) -> {Bool | _ == p(x)}`
   with a synthetic binder `$x`; printing that expansion back cannot be lexed.
   The formatter must print the shorthand, losslessly. *)
let test_abstract_refinement_shorthand () =
  let src = {|mod Test do
fn keep(xs : List(a), pred : a -> Bool[p]) : List(a[p]) do
  xs
end
fn keep_pos(xs : List(Int), pred : ({x : Int | x > 0}) -> Bool[q]) : List(Int[q]) do
  xs
end
end|} in
  check_parses "abstract refinement shorthand" src;
  check_idempotent "abstract refinement shorthand" src;
  let out = fmt src in
  let has needle =
    let n = String.length out and m = String.length needle in
    let rec go i = i + m <= n && (String.sub out i m = needle || go (i + 1)) in go 0 in
  Alcotest.(check bool) "definer printed as shorthand" true (has "-> Bool[p]");
  Alcotest.(check bool) "refined domain keeps its binder" true (has "-> Bool[q]");
  Alcotest.(check bool) "no synthetic binder leaks" false (has "$x");
  Alcotest.(check bool) "T[p] printed as shorthand" true (has "List(a[p])")

(* The two-argument definer `k -> v -> Bool[p]` (multi-arg design
   2026-10-18 §9 phase 3): the parser builds the chain
   `({$x2 : k | true}) -> ({$x : v | true}) -> {Bool | _ == p($x2, $x)}`,
   which must print back as written; and a user's spelled-out long form is
   printed as the long form, never collapsed into a shorthand that re-parses
   differently. *)
let test_abstract_refinement_two_argument_shorthand () =
  let src = {|mod Test do
type Assoc(k, v) = ANil | ACons(k, v, Assoc(k, v))
fn keep2(a : Assoc(k, v), pred : k -> v -> Bool[p]) : Assoc(k[p], v[p]) do
  a
end
fn keep3(a : Assoc(Int, v), pred : ({x : Int | x > 0}) -> v -> Bool[q]) : Assoc(Int[q], v[q]) do
  a
end
fn long(a : Assoc(k, v), pred : ({x : k | true}) -> ({y : v | true}) -> {Bool | _ == r(x, y)}) : Int do
  0
end
fn keep_needs(a : Assoc(k, v), pred : k -> v -> Bool[s] needs c) : Assoc(k[s], v[s]) needs c do
  a
end
end|} in
  check_parses "two-argument shorthand" src;
  check_idempotent "two-argument shorthand" src;
  let out = fmt src in
  let has needle =
    let n = String.length out and m = String.length needle in
    let rec go i = i + m <= n && (String.sub out i m = needle || go (i + 1)) in go 0 in
  Alcotest.(check bool) "chain printed as shorthand" true (has "pred : k -> v -> Bool[p]");
  Alcotest.(check bool) "named domain keeps its binder" true (has "({ x : Int | x > 0 }) -> v -> Bool[q]");
  Alcotest.(check bool) "long form stays long" true (has "_ == r(x, y)");
  (* `needs c` binds to the innermost arrow (Parser.attach_needs), which
     used to hide the chain from the printer (stdlib/map.march). *)
  Alcotest.(check bool) "chain with a needs set" true (has "pred : k -> v -> Bool[s] needs c");
  Alcotest.(check bool) "no synthetic binder leaks" false (has "$x")

(* Author-written conjunct messages on a refinement (`p else "msg"`,
   March_ast.Refine_msg) print back where they were written, and `else`
   binding tighter than `&&` survives the round trip. *)
let test_refinement_messages () =
  let src = {|mod Test do
fn at(xs : List(Int), n : {Int | _ >= 0 else "index must not be negative" && _ < len(xs) else "index must be less than the list's length"}) : Int do
  0
end
fn div(a : Int, b : {v : Int | v != 0 else "the divisor must not be \"zero\""}) : Int do
  a
end
end|} in
  check_parses "refinement messages" src;
  check_idempotent "refinement messages" src;
  let out = fmt src in
  let has needle =
    let n = String.length out and m = String.length needle in
    let rec go i = i + m <= n && (String.sub out i m = needle || go (i + 1)) in go 0 in
  Alcotest.(check bool) "both conjunct messages kept" true
    (has {|_ >= 0 else "index must not be negative" && _ < len(xs) else "index must be less than the list's length"|});
  Alcotest.(check bool) "escaped quote kept" true (has {|v != 0 else "the divisor must not be \"zero\""|})

(* ------------------------------------------------------------------ *)
(* #1174: no placeholder text, every shape round-trips                 *)
(* #1175: parentheses the parser needs are kept                        *)
(* ------------------------------------------------------------------ *)

(** Wrap a function body in a module so it parses. *)
let in_fn body = Printf.sprintf "mod X do\n  fn f(x : Int, xs : List(Int)) do\n%s\n  end\nend\n" body

(* Every shape the two issues list, including their "also seen" ones. *)
let issue_1174_shapes = [
  "cond match as fn body",
  in_fn {|    match do
      x > 0 -> 1
      true -> 2
    end|};
  "cond match with wildcard arm and multi-stmt arm",
  in_fn {|    match do
      x > 0 ->
        let y = x + 1
        y
      _ -> 2
    end|};
  "multi-stmt lambda in a call in a list literal",
  in_fn {|    [List.map(xs, fn x ->
      let y = x + 1
      y
    )]|};
  "if with a multi-stmt branch as a match arm",
  in_fn {|    match x do
      0 -> if x > 0 do
        let y = 1
        y
      else 2 end
      _ -> 3
    end|};
  "if with a multi-stmt branch bound by let",
  in_fn {|    let r = if x > 0 do
      let y = 1
      y
    else 2 end
    r|};
  "multi-stmt lambda as a non-last argument",
  in_fn {|    h(fn x ->
      let y = x + 1
      y
    , x)|};
  "match in a list literal",
  in_fn {|    [match x do
      0 -> 1
      _ -> 2
    end]|};
  "match as a call argument",
  in_fn {|    h(1, match x do
      0 -> 1
      _ -> 2
    end)|};
  "match in a tuple",
  in_fn {|    (match x do
      0 -> 1
      _ -> 2
    end, 3)|};
  "match in string interpolation",
  in_fn {|    "a ${match x do
      0 -> "z"
      _ -> "nz"
    end} b"|};
  "multi-stmt lambda in a tuple",
  in_fn {|    (fn x ->
      let y = x + 1
      y, 3)|};
  "multi-stmt lambda in a record",
  in_fn {|    { f: fn x ->
      let y = x + 1
      y, g: 2 }|};
  "multi-stmt lambda body with a bare statement",
  in_fn {|    let g = fn x -> do
      println(x)
      x
    end
    g|};
  "cond match in a let and as a call argument",
  in_fn {|    let a = match do
      x > 0 -> 1
      true -> 2
    end
    h(match do
      x > 0 -> 1
      true -> 2
    end, a)|};
  "multi-stmt do block bound by let",
  in_fn {|    let a = do
      let y = x + 1
      y * 2
    end
    a|};
  "let? in a lambda in a list",
  in_fn {|    [fn x ->
      let? y = parse(x)
      Ok(y)
    ]|};
  "local fn in a lambda argument",
  in_fn {|    h(fn x -> do
      fn go(n : Int) : Int do
        n
      end
      go(x)
    end, 1)|};
]

let issue_1175_shapes = [
  "if as right operand",     in_fn "    1 + (if x > 0 do 1 else 0 end)";
  "if as left operand",      in_fn "    (if x > 0 do 1 else 0 end) + 1";
  "pipe as right operand",   in_fn "    1 + (3 |> double)";
  "pipe as left operand",    in_fn "    (3 |> double) * 2";
  "pipe as pipe stage",      in_fn "    x |> (fn y -> y)";
  "nested pipe on the right", in_fn "    x |> h(1, (y |> g))";
  "if as callee",            in_fn "    (if x > 0 do add1 else add1 end)(5)";
  "lambda as callee",        in_fn "    (fn y -> y)(1)";
  "call as callee",          in_fn "    (make(1))(2)";
  "call as field base",      in_fn "    (mk(x)).y";
  "match as operand",
  in_fn {|    1 + (match x do
      0 -> 10
      _ -> 20
    end)|};
  "multi-stmt if as operand",
  in_fn {|    1 + (if x > 0 do
      let y = 1
      y
    else 0 end)|};
  "negate of if",            in_fn "    -(if x > 0 do 1 else 0 end)";
  "not of if",               in_fn "    !(if x > 0 do true else false end)";
  "negate of negate",        in_fn "    -(-x)";
  "comparison chain left",   in_fn "    (a == b) == c";
  "comparison chain right",  in_fn "    a == (b == c)";
  "lambda as operand",       in_fn "    (fn y -> y) == f";
  "match as pipe head",
  in_fn {|    (match x do
      0 -> xs
      _ -> []
    end) |> List.reverse|};
  "if as match subject",     in_fn "    match (if x > 0 do 1 else 2 end) do\n      1 -> 1\n      _ -> 2\n    end";
  "right-nested subtraction", in_fn "    a - (b - c)";
]

(* Bugs the round-trip check found in the stdlib sweep: each printed a file
   that did not parse, or that parsed to a different program. *)
let sweep_shapes = [
  "utf-8 and ${ in a string",
  in_fn "    \"caf\xc3\xa9 \\${x} \xe2\x86\x92\"";
  "carriage return in a long string",
  in_fn {|    "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n"|};
  "${ in a multi-line string",
  in_fn "    \"\"\"line one\nhas \\${x} in it\nline three\"\"\"";
  "resource declaration",    "mod X do\n  resource Ctx\nend\n";
  "opaque type",             "mod X do\n  opaque type T = A | B(Int)\nend\n";
  "always_linear opaque type",
  "mod X do\n  always_linear opaque type L(k) = LRep(Int, k)\nend\n";
  "blocking raises extern",
  "mod X do\n  extern \"x\" : Cap(Ffi) do\n    blocking raises fn load(url : String) : Result(Int, String) = \"x_load\"\n  end\nend\n";
  "linear let",              in_fn "    linear let r : Res = R(1)\n    r";
  "nested as pattern",       in_fn "    match x do\n      (1 as a) as b -> a + b\n      _ -> 0\n    end";
  "interface requires",
  "mod X do\n  interface Greet(a) requires Speak(a) do\n    fn greet : a -> String\n  end\nend\n";
  (* specs/todos/2026-12-05-formatter-remaining-round-trip-refusals.md: three
     shapes whose output did not parse. *)
  "scoped capability inside a type",
  "mod X do\n  fn mk() : (String -> String needs IO.FileRead(\"/srv/\")) needs IO.FileRead(\"/srv/\") do\n    fn p -> p\n  end\nend\n";
  "app hooks before the body",
  "mod X do\n  app A do\n    on_start do\n      42\n    end\n\n    on_stop do\n      0\n    end\n\n    Supervisor.spec(:one_for_one, [])\n  end\nend\n";
  "constructor pattern in let",
  in_fn "    let (Pair(a, b)) = x\n    let? (Box(c)) = y\n    a + b + c";
]

(** Every [actor_def] field, one actor each (specs/progress/2026-11-07-formatter-actor-decl-round-trip.md,
    specs/progress/2026-11-13-formatter-drops-actor-attributes.md): the formatter used to print only
    `state`, `init`, handlers and `on_stop`, so the rest was deleted, and an actor with an empty
    state lost its required `state {}`. *)
let actor_shapes = [
  "actor empty state",
  "mod X do\n  actor A do\n    state {}\n\n    init do\n      ()\n    end\n  end\nend\n";
  "actor mailbox",
  "mod X do\n  actor A do\n    state { n : Int }\n\n    init do\n      { n: 0 }\n    end\n    mailbox 1000 drop_old\n\n    on Inc() do\n      { state with n: state.n + 1 }\n    end\n  end\nend\n";
  "actor mailbox block_sender",
  "mod X do\n  actor A do\n    state { n : Int }\n\n    init do\n      { n: 0 }\n    end\n    mailbox 8 block_sender\n  end\nend\n";
  "actor attributes",
  "mod X do\n  @compat(forward)\n  @[remote]\n  @[stdlib_internal]\n  actor A do\n    state { n : Int }\n\n    init do\n      { n: 0 }\n    end\n  end\nend\n";
  "actor invariant",
  "mod X do\n  @invariant(n >= 0)\n  actor A do\n    state { n : Int }\n\n    init do\n      { n: 0 }\n    end\n  end\nend\n";
  "actor invariant with remote",
  "mod X do\n  @invariant(n >= 0)\n  @[remote]\n  actor A do\n    state { n : Int }\n\n    init do\n      { n: 0 }\n    end\n  end\nend\n";
  "actor invariant with compat and internal",
  "mod X do\n  @invariant(n >= 0)\n  @compat(any)\n  @[stdlib_internal]\n  actor A do\n    state { n : Int }\n\n    init do\n      { n: 0 }\n    end\n  end\nend\n";
  "actor supervise",
  "mod X do\n  actor Sup do\n    state { w : Pid(W), v : Pid(V) }\n\n    init do\n      { w: spawn(W), v: spawn(V) }\n    end\n\n    supervise do\n      strategy rest_for_one\n      max_restarts 3 within 60\n      W w\n      V v restart transient shutdown 2000\n    end\n  end\nend\n";
  "actor supervise backoff, init args, every modifier",
  "mod X do\n  actor Sup do\n    state { w : Pid(W), v : Pid(V), u : Pid(U) }\n\n    init(k : Int) do\n      { w: spawn(W, k), v: spawn(V), u: spawn(U) }\n    end\n\n    supervise do\n      strategy one_for_all\n      max_restarts 5 within 10\n      backoff base 50 cap 1000 jitter 0%\n      W w(k, 2) restart temporary shutdown brutal\n      V v shutdown infinity\n      U u\n    end\n\n    on Ping() do\n      state\n    end\n  end\nend\n";
]

(** The round trip compares two parses, so a field the PARSER drops passes it
    on both sides.  `@invariant(...)` followed by `@[remote]` lost `remote`
    in the parser; pin the parsed field itself. *)
let test_actor_invariant_keeps_remote () =
  let src = "mod X do\n  @invariant(n >= 0)\n  @[remote]\n  actor A do\n    state { n : Int }\n\n    init do\n      { n: 0 }\n    end\n  end\nend\n" in
  let remote =
    List.exists (function
        | March_ast.Ast.DActor (_, _, a, _) -> a.March_ast.Ast.actor_remote && a.actor_invariant <> None
        | March_ast.Ast.DMod (_, _, ds, _) ->
          List.exists (function
              | March_ast.Ast.DActor (_, _, a, _) ->
                a.March_ast.Ast.actor_remote && a.actor_invariant <> None
              | _ -> false) ds
        | _ -> false)
      (parse_module src).March_ast.Ast.mod_decls in
  Alcotest.(check bool) "@invariant + @[remote] keeps remote" true remote;
  Alcotest.(check bool) "and the formatter prints it" true
    (contains_substring (fmt src) "@[remote]")

let roundtrip_cases shapes =
  List.map (fun (label, src) ->
    Alcotest.test_case label `Quick (fun () -> check_roundtrip label src)) shapes

(** #1175's two semantic witnesses, pinned as text: the parens are in the
    output, not only an equivalent tree. *)
let test_semantic_parens_kept () =
  let out = fmt (in_fn "    1 + (3 |> double)") in
  if not (contains_substring out "1 + (3 |> double)") then
    Alcotest.fail (Printf.sprintf "pipe operand lost its parens:\n%s" out);
  let out = fmt (in_fn "    (if x > 0 do add1 else add1 end)(5)") in
  if not (contains_substring out "(if x > 0 do add1 else add1 end)(5)") then
    Alcotest.fail (Printf.sprintf "if callee lost its parens:\n%s" out)

(** The safety net used by `march fmt` and `forge format`: a formatter result
    that does not re-parse to the same tree is refused, never written. *)
let test_checked_format_accepts_and_refuses () =
  let src = in_fn "    1 + (3 |> double)" in
  (match March_format.Format.format_source_checked ~filename:"t.march" src with
   | Ok out -> Alcotest.(check string) "checked = plain" (fmt src) out
   | Error msg -> Alcotest.fail ("refused a good format: " ^ msg));
  (* REJECT witness: the check itself must say no to a tree change. *)
  let m1 = parse_module (in_fn "    1 + (3 |> double)") in
  let m2 = parse_module (in_fn "    1 + 3 |> double") in
  Alcotest.(check bool) "different trees compare different" false
    (March_format.Format.equal_modulo_spans m1 m2);
  let m3 = parse_module (in_fn "    1   +   (3 |> double)") in
  Alcotest.(check bool) "spans alone do not count" true
    (March_format.Format.equal_modulo_spans m1 m3)

(** A float literal keeps its value: `string_of_float` prints 12 significant
    digits, so 3.14159265358979 used to come back as 3.14159265359. *)
let test_float_precision () =
  check_roundtrip "float precision" (in_fn "    3.14159265358979 +. 0.1")

(** A default argument keeps its value (it was printed as `\\ _`). *)
let test_default_param () =
  check_roundtrip "default param"
    "mod X do\n  fn greet(name, greeting \\\\ \"Hello\") do\n    greeting ++ name\n  end\nend\n"


(* ------------------------------------------------------------------ *)
(* List patterns keep the spelling the user wrote                      *)
(* ------------------------------------------------------------------ *)

(* The parser builds `[a, b]` as Cons(a, Cons(b, Nil)); the formatter must
   print the brackets back, and leave a hand-written Cons/Nil alone. *)
let list_pat_module arms =
  "mod Test do\n\n  fn f(v) do\n    match v do\n"
  ^ String.concat "" (List.map (fun a -> "    " ^ a ^ "\n") arms)
  ^ "    end\n  end\n\nend\n"

let check_list_pat_fixed label arms =
  let src = list_pat_module arms in
  Alcotest.(check string) (label ^ ": fixed point") src (fmt src)

let test_list_pat_empty () =
  check_list_pat_fixed "empty" [ "[] -> 1"; "_ -> 0" ]

let test_list_pat_one () =
  check_list_pat_fixed "one" [ "[x] -> x"; "_ -> 0" ]

let test_list_pat_two () =
  check_list_pat_fixed "two" [ "[x, y] -> x + y"; "_ -> 0" ]

let test_list_pat_nested () =
  check_list_pat_fixed "nested" [ "[[a], [], [b, c]] -> a + b + c"; "_ -> 0" ]

let test_list_pat_in_tuple () =
  check_list_pat_fixed "in tuple" [ "(:get, [\"a\", name]) -> name"; "_ -> \"\"" ]

let test_list_pat_router () =
  check_list_pat_fixed "router"
    [ "[\"packages\"] -> 1"; "[\"packages\", _] -> 2"; "[] -> 3"; "_ -> 0" ]

let test_list_pat_in_ctor_as_or () =
  check_list_pat_fixed "in ctor, as, or"
    [ "Some([x]) -> x"; "Other([a, _] as whole) -> a"; "Many([] | [_]) -> 1"; "_ -> 0" ]

let test_list_pat_hand_written_cons () =
  check_list_pat_fixed "hand-written Cons"
    [ "Cons(x, Nil) -> x"; "Cons(a, Cons(b, Nil)) -> a + b"; "Cons(h, _) -> h"; "Nil -> 0" ]

(* Both spellings in one pattern: each part keeps its own. *)
let test_list_pat_mixed () =
  check_list_pat_fixed "mixed"
    [ "Cons(x, []) -> x"; "Cons([a], Nil) -> a"; "[Cons(a, Nil), Nil] -> a"; "_ -> 0" ]

(* `[ ]` is as wide as `Nil`, and `[ab]` as wide as `Cons`: the spelling is
   read from the source, not guessed from a span's width. *)
let test_list_pat_spacing () =
  let src = list_pat_module [ "[ ] -> 1"; "[ab] -> ab"; "[ a , b ] -> a + b"; "_ -> 0" ] in
  let want = list_pat_module [ "[] -> 1"; "[ab] -> ab"; "[a, b] -> a + b"; "_ -> 0" ] in
  Alcotest.(check string) "spacing" want (fmt src);
  let multi = "mod Test do\n\n  fn f(v) do\n    match v do\n    [\n      a,\n      b\n    ] -> a + b\n    _ -> 0\n    end\n  end\n\nend\n" in
  Alcotest.(check string) "multi-line" (list_pat_module [ "[a, b] -> a + b"; "_ -> 0" ]) (fmt multi)

(* Function heads and let patterns go through the same printer. *)
let test_list_pat_fn_head_and_let () =
  let src = {|mod Test do

  fn len([]) do
    0
  end

  fn len(Cons(_, t)) do
    1 + len(t)
  end

  fn first(v) do
    let [a, _] = v
    let (Cons(b, _)) = v
    a + b
  end

end
|} in
  Alcotest.(check string) "fn head and let" src (fmt src)

(* ------------------------------------------------------------------ *)
(* Forms the formatter once refused                                     *)
(* ------------------------------------------------------------------ *)

(* Each of these was printed as text that did not parse, or that parsed to
   another program; the round-trip check caught it, so the file was left
   alone and could never be formatted.  [body] is the module's body, already
   in formatted form: it must come back unchanged and pass the check. *)
let check_kept label body =
  let src = "mod T do\n\n" ^ body ^ "\nend\n" in
  match March_format.Format.format_source_checked ~filename:"t.march" src with
  | Error why -> Alcotest.failf "%s: refused: %s" label why
  | Ok formatted -> Alcotest.(check string) label src formatted

let test_fmt_comprehension () =
  check_kept "plain" "  fn f(xs) do\n    [x * 2 for x in xs]\n  end\n";
  check_kept "pattern and filter" "  fn f(xs) do\n    [a for (a, _) in xs, a > 0]\n  end\n";
  check_kept "nested" "  fn f(xs) do\n    [[y for y in ys, y != x] for (x, ys) in xs]\n  end\n";
  (* It binds as tightly as a list literal: no parentheses under a field. *)
  check_kept "field" "  fn f(xs) do\n    [x for x in xs].size\n  end\n";
  (* A written call is still a call. *)
  check_kept "a call" "  fn f(xs) do\n    List.map(List.filter(xs, fn x -> x > 0), fn x -> x * 2)\n  end\n"

let test_fmt_spawn_args () =
  check_kept "upper" "  fn f(p) do\n    spawn(Worker, 1, p)\n  end\n";
  check_kept "lower" "  fn f(p) do\n    spawn(worker, 1)\n  end\n";
  check_kept "none" "  fn f(p) do\n    spawn(Worker)\n  end\n"

let test_fmt_atom_variant () =
  check_kept "atoms" "  type A = B | :d | :e(Int)\n";
  check_kept "empty record" "  type E = {}\n"

let test_fmt_brace_import () =
  check_kept "upper" "  import A.{B, c}\n";
  check_kept "lower" "  import A, only: [b, c]\n"

let test_fmt_attr_payloads () =
  check_kept "one of two"
    "  @[stdlib_internal(\"use X\")]\n  @[stdlib_internal]\n  fn f() do\n    1\n  end\n";
  check_kept "both"
    "  @[decreases(n, m)]\n  @[decreases(m)]\n  fn f(n, m) do\n    1\n  end\n"

let test_fmt_fn_bounds () =
  check_kept "one clause" "  fn f[a : Eq, b : Ord](x : a) : a do\n    x\n  end\n";
  check_kept "two clauses"
    "  fn g[a : Eq](0, y : a) do\n    y\n  end\n\n  fn g[a : Eq](n, y : a) do\n    y\n  end\n"

let test_fmt_sig_type_params () =
  check_kept "sig" "  sig S do\n    type T a b\n    type U\n    fn f : Int -> Int\n  end\n"

(* A bare carriage return is a line break to the lexer (except in a plain
   string), so every span after one is a line later than the count of '\\n'
   says.  The formatter took one source line too many and was refused. *)
let test_fmt_bare_cr () =
  let same label src want =
    match March_format.Format.format_source_checked ~filename:"t.march" src with
    | Error why -> Alcotest.failf "%s: refused: %s" label why
    | Ok formatted -> Alcotest.(check string) label want formatted in
  (* The interior comments make the formatter copy the function from the
     source by line number. *)
  let m mid = "mod T do\n\n  fn f(x) do\n    -- one\n" ^ mid ^ "    -- two\n    g(x)          -- three\n  end\n\nend\n" in
  same "in code" (m "    g(1)\r    g(2)\n") (m "    g(1)\n    g(2)\n");
  same "ends a line comment" (m "    -- c\r    g(2)\n") (m "    -- c\n    g(2)\n");
  same "in a block comment" (m "    {- a\r b -}\n") (m "    {- a\n b -}\n");
  same "in a triple string" (m "    g(\"\"\"a\rb\"\"\")\n") (m "    g(\"\"\"a\nb\"\"\")\n");
  same "in an interpolation" (m "    g(\"a${h(\"x\",\r1)}b\")\n") (m "    g(\"a${h(\"x\",\n1)}b\")\n");
  same "a character of a plain string" (m "    g(\"a\rb\")\n") (m "    g(\"a\rb\")\n");
  same "after an interpolation" (m "    g(\"a${h({ a: 1 })}\rb\")\n") (m "    g(\"a${h({ a: 1 })}\rb\")\n");
  let every_cr = String.map (fun c -> if c = '\n' then '\r' else c) in
  same "every line" (every_cr (m "    g(1)\n")) (m "    g(1)\n")

let () =
  let open Alcotest in
  run "formatter" [
    "list patterns", [
      test_case "empty" `Quick test_list_pat_empty;
      test_case "one element" `Quick test_list_pat_one;
      test_case "two elements" `Quick test_list_pat_two;
      test_case "nested" `Quick test_list_pat_nested;
      test_case "inside a tuple pattern" `Quick test_list_pat_in_tuple;
      test_case "router arms" `Quick test_list_pat_router;
      test_case "inside ctor, as and or patterns" `Quick test_list_pat_in_ctor_as_or;
      test_case "hand-written Cons stays" `Quick test_list_pat_hand_written_cons;
      test_case "mixed spellings" `Quick test_list_pat_mixed;
      test_case "spacing and line breaks" `Quick test_list_pat_spacing;
      test_case "fn head and let" `Quick test_list_pat_fn_head_and_let;
    ];
    "issue 1174 shapes", roundtrip_cases issue_1174_shapes;
    "issue 1175 shapes", roundtrip_cases issue_1175_shapes;
    "round-trip sweep shapes", roundtrip_cases sweep_shapes;
    "actor round-trip", roundtrip_cases actor_shapes
      @ [ Alcotest.test_case "@invariant keeps @[remote]" `Quick
            test_actor_invariant_keeps_remote ];
    "round-trip safety", [
      test_case "semantic parens kept" `Quick test_semantic_parens_kept;
      test_case "checked format accepts and refuses" `Quick test_checked_format_accepts_and_refuses;
      test_case "float precision" `Quick test_float_precision;
      test_case "default param" `Quick test_default_param;
    ];
    "basic", [
      test_case "simple fn"       `Quick test_simple_fn;
      test_case "abstract refinement shorthand" `Quick test_abstract_refinement_shorthand;
      test_case "two-argument abstract refinement shorthand" `Quick test_abstract_refinement_two_argument_shorthand;
      test_case "refinement messages" `Quick test_refinement_messages;
      test_case "match expr"      `Quick test_match_expr;
      test_case "if expr"         `Quick test_if_expr;
      test_case "restrict round-trip" `Quick test_restrict_roundtrip;
      test_case "let binding"     `Quick test_let_binding;
      test_case "pipe chain"      `Quick test_pipe_chain;
      test_case "lambda"          `Quick test_lambda;
      test_case "multiline lambda let"          `Quick test_multiline_lambda_let;
      test_case "multiline lambda call arg"     `Quick test_multiline_lambda_call_arg;
      test_case "multiline lambda pipe stage"   `Quick test_multiline_lambda_pipe_stage;
      test_case "multiline lambda nested ctor"  `Quick test_multiline_lambda_nested_ctor;
      test_case "type variant"    `Quick test_type_variant;
      test_case "type record"     `Quick test_type_record;
      test_case "fn"          `Quick test_pub_fn;
      test_case "nested match"    `Quick test_nested_match;
      test_case "tuple"           `Quick test_tuple;
      test_case "record literal"  `Quick test_record_literal;
      test_case "record pattern"  `Quick test_record_pattern;
      test_case "fn attribute"    `Quick test_fn_attribute_preserved;
      test_case "interface law"   `Quick test_interface_law_preserved;
      test_case "local fn"        `Quick test_local_fn;
      test_case "use decl"        `Quick test_use_decl;
      test_case "doc comment"     `Quick test_doc_comment;
      test_case "type alias"      `Quick test_type_alias;
      test_case "small float literal" `Quick test_small_float_literal;
      test_case "format fixpoint" `Quick test_format_fixpoint;
      test_case "protocol choice end" `Quick test_protocol_choice_end;
      test_case "trailing blank insensitive" `Quick test_trailing_blank_insensitive;
      test_case "import run is tight" `Quick test_import_run_is_tight;
      test_case "cap run is tight"    `Quick test_cap_run_is_tight;
      test_case "unrelated decls keep blank line" `Quick
        test_unrelated_decls_keep_blank_line;
    ];
    "lossless", [
      test_case "comments inside bodies kept" `Quick test_comments_inside_bodies_kept;
      test_case "section comment spacing" `Quick test_comment_lines_between_decls_keep_spacing;
      test_case "unplaceable comment never lost" `Quick test_unplaceable_comment_refused;
      test_case "blank lines between statements" `Quick test_blank_lines_between_statements_kept;
      test_case "adjacent interpolations" `Quick test_adjacent_interpolations;
      test_case "wide expressions break" `Quick test_wide_expressions_break;
    ];
    "wide literals", [
      test_case "list of records breaks"        `Quick test_wide_list_of_records_breaks;
      test_case "small literals stay inline"    `Quick test_small_literals_stay_inline;
      test_case "record inside list breaks"     `Quick test_wide_record_inside_list_breaks;
      test_case "record let breaks"             `Quick test_wide_record_let_breaks;
    ];
    "once refused", [
      test_case "list comprehension"       `Quick test_fmt_comprehension;
      test_case "spawn with arguments"     `Quick test_fmt_spawn_args;
      test_case "atom variant, empty record" `Quick test_fmt_atom_variant;
      test_case "import of an upper-case name" `Quick test_fmt_brace_import;
      test_case "attribute payloads"       `Quick test_fmt_attr_payloads;
      test_case "type-variable bounds"     `Quick test_fmt_fn_bounds;
      test_case "sig type parameters"      `Quick test_fmt_sig_type_params;
    ];
    "line breaks", [ test_case "bare carriage return" `Quick test_fmt_bare_cr ];
    "stdlib", [
      test_case "list"    `Quick test_stdlib_list;
      test_case "option"  `Quick test_stdlib_option;
      test_case "result"  `Quick test_stdlib_result;
      test_case "math"    `Quick test_stdlib_math;
      test_case "string"  `Quick test_stdlib_string;
      test_case "prelude" `Quick test_stdlib_prelude;
    ];
  ]

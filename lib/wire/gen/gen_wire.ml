(* gen_wire: reads the type definitions of lib/ast/ast.ml and writes, for the
   AST "wire" format, three things that must agree:

     gen_wire ocaml ast.ml    the OCaml writer and reader (lib/wire/ast_wire.ml)
     gen_wire march ast.ml    the March writer (selfhost/ast_wire.march)

   The wire format is how a tree built by the March frontend (selfhost/)
   reaches the OCaml compiler.  It is positional and carries every field:

     a variant      (K a b ...)    K is the constructor's index in ast.ml
     a record       ( a b ...)     the fields in the order of ast.ml
     a tuple        ( a b ...)
     a list         [ a b ...]
     an option      ()  or  ( a)
     a string       in double quotes; backslash, double quote, newline
                    and carriage return are escaped with a backslash
     an int, a float (%.17g), a bool (0 or 1)

   Every item is written with one space before it.  All three are generated
   from the same definitions, so a constructor or field added to ast.ml
   reaches the writer and the reader the next time this runs.  On the March
   side the types of selfhost/ast.march must follow by hand; the generated
   writer does not typecheck until they do. *)

type t = Prim of string | Ref of string | List of t | Option of t | Tuple of t list

type def = Variant of (string * t list) list | Record of (string * t) list

(* The parts of the tuple type [c].  OCaml 5.4 changed what [Ptyp_tuple] holds
   (each part got an optional label), so matching on it compiles on one side of
   5.4 only.  The iterator visits the parts in order on both.  It drops a
   label, but ast.ml cannot have one while OCaml 5.3 is supported. *)
let tuple_parts (c : Parsetree.core_type) : Parsetree.core_type list =
  let parts = ref [] in
  let it =
    { Ast_iterator.default_iterator with
      typ = (fun _ part -> parts := part :: !parts);
      attributes = (fun _ _ -> ()) }
  in
  Ast_iterator.default_iterator.typ it c;
  List.rev !parts

let rec of_core (c : Parsetree.core_type) : t =
  match c.ptyp_desc with
  | Ptyp_constr ({ txt = Lident ("string" | "int" | "float" | "bool" as p); _ }, []) -> Prim p
  | Ptyp_constr ({ txt = Lident "list"; _ }, [ a ]) -> List (of_core a)
  | Ptyp_constr ({ txt = Lident "option"; _ }, [ a ]) -> Option (of_core a)
  | Ptyp_constr ({ txt = Lident n; _ }, []) -> Ref n
  | Ptyp_tuple _ -> Tuple (List.map of_core (tuple_parts c))
  | _ -> failwith "gen_wire: a type expression this generator does not know"

(* What an entry point of the parser gives, by the name the entry point has on
   both sides of the seam ([Parse] in lib/parser, MarchParse in selfhost). *)
let roots : (string * t) list =
  [ ("module", Ref "module_"); ("repl_input", Ref "repl_input"); ("repl_sequence", List (Ref "repl_input"));
    ("expr", Ref "expr"); ("ty", Ref "ty") ]

let read_defs path : (string * def) list =
  let ic = open_in path in
  let structure = Parse.implementation (Lexing.from_channel ic) in
  close_in ic;
  List.concat_map
    (fun (item : Parsetree.structure_item) ->
      match item.pstr_desc with
      | Pstr_type (_, decls) ->
        List.filter_map
          (fun (d : Parsetree.type_declaration) ->
            let name = d.ptype_name.txt in
              match d.ptype_kind with
              | Ptype_variant ctors ->
                Some
                  ( name,
                    Variant
                      (List.map
                         (fun (c : Parsetree.constructor_declaration) ->
                           match c.pcd_args with
                           | Pcstr_tuple args -> (c.pcd_name.txt, List.map of_core args)
                           | Pcstr_record _ -> failwith "gen_wire: an inline record")
                         ctors) )
              | Ptype_record labels ->
                Some (name, Record (List.map (fun (l : Parsetree.label_declaration) -> (l.pld_name.txt, of_core l.pld_type)) labels))
              | _ -> failwith ("gen_wire: " ^ name ^ " is neither a variant nor a record"))
          decls
      | _ -> [])
    structure

let pf = Printf.printf
let sp = Printf.sprintf

(* ── OCaml ───────────────────────────────────────────────────────────── *)

let fresh = ref 0
let var () = incr fresh; sp "v%d" !fresh

(* The OCaml type of a root. *)
let rec ot = function
  | Ref n -> "A." ^ n
  | List a -> ot a ^ " list"
  | Prim _ | Option _ | Tuple _ -> failwith "gen_wire: an entry point gives a tree or a list of them"

(* A statement that writes the value of the expression [v], space first. *)
let rec ow (t : t) (v : string) : string =
  match t with
  | Prim p -> sp "W.%s b %s" p v
  | Ref n -> sp "(W.sep b; w_%s b %s)" n v
  | List a -> let x = var () in sp "W.list b (fun %s -> %s) %s" x (ow a x) v
  | Option a -> let x = var () in sp "W.option b (fun %s -> %s) %s" x (ow a x) v
  | Tuple ts ->
    let xs = List.map (fun _ -> var ()) ts in
    sp "(let (%s) = %s in W.sep b; W.open_ b; %s; W.close b)" (String.concat ", " xs) v
      (String.concat "; " (List.map2 ow ts xs))

(* The same for the value `x` of an entry point, which has no space first. *)
let ow_root = function
  | Ref n -> sp "w_%s b x" n
  | List a -> sp "Buffer.add_char b '['; List.iter (fun y -> %s) x; Buffer.add_char b ']'" (ow a "y")
  | Prim _ | Option _ | Tuple _ -> failwith "gen_wire: an entry point gives a tree or a list of them"

(* An expression that reads one value. *)
let rec or_ (t : t) : string =
  match t with
  | Prim p -> sp "R.%s r" p
  | Ref n -> sp "r_%s r" n
  | List a -> sp "R.list (fun r -> %s) r" (or_ a)
  | Option a -> sp "R.option (fun r -> %s) r" (or_ a)
  | Tuple ts ->
    let xs = List.map (fun _ -> var ()) ts in
    sp "(R.open_ r; %s R.close r; (%s))"
      (String.concat "" (List.map2 (fun t x -> sp "let %s = %s in " x (or_ t)) ts xs))
      (String.concat ", " xs)

let ocaml defs =
  pf "(* Generated by lib/wire/gen/gen_wire.ml from lib/ast/ast.ml.  Do not edit. *)\n";
  pf "module A = March_ast.Ast\nmodule W = Wire_io.W\nmodule R = Wire_io.R\n\n";
  List.iteri
    (fun i (name, def) ->
      pf "%s w_%s (b : Buffer.t) (x : A.%s) : unit =\n" (if i = 0 then "let rec" else "and") name name;
      match def with
      | Variant ctors ->
        pf "  match x with\n";
        List.iteri
          (fun k (c, args) ->
            let xs = List.map (fun _ -> var ()) args in
            pf "  | A.%s%s -> W.tag b %d; %sW.close b\n" c
              (if xs = [] then "" else sp " (%s)" (String.concat ", " xs))
              k
              (String.concat "" (List.map2 (fun t x -> ow t x ^ "; ") args xs)))
          ctors
      | Record fields ->
        pf "  W.open_ b;\n";
        List.iter (fun (f, t) -> pf "  %s;\n" (ow t (sp "x.A.%s" f))) fields;
        pf "  W.close b\n")
    defs;
  pf "\n";
  List.iteri
    (fun i (name, def) ->
      pf "%s r_%s (r : R.t) : A.%s =\n" (if i = 0 then "let rec" else "and") name name;
      match def with
      | Variant ctors ->
        pf "  R.open_ r;\n  let v : A.%s =\n    match R.int r with\n" name;
        List.iteri
          (fun k (c, args) ->
            let xs = List.map (fun _ -> var ()) args in
            pf "    | %d -> %sA.%s%s\n" k
              (String.concat "" (List.map2 (fun t x -> sp "let %s = %s in " x (or_ t)) args xs))
              c
              (if xs = [] then "" else sp " (%s)" (String.concat ", " xs)))
          ctors;
        pf "    | k -> R.bad r (Printf.sprintf \"constructor %%d of %s\" k)\n  in\n  R.close r;\n  v\n" name
      | Record fields ->
        pf "  R.open_ r;\n";
        List.iter (fun (f, t) -> pf "  let f_%s = %s in\n" f (or_ t)) fields;
        pf "  R.close r;\n  { %s }\n" (String.concat "; " (List.map (fun (f, _) -> sp "A.%s = f_%s" f f) fields)))
    defs;
  List.iter
    (fun (root, t) ->
      pf "\n(** What the entry point [%s] gives, as wire text. *)\n" root;
      pf "let write_%s (x : %s) : string =\n  let b = Buffer.create 65536 in\n  %s;\n  Buffer.contents b\n\n" root (ot t) (ow_root t);
      pf "(** The value a wire text holds.  Raises [Wire_io.Bad] on text that is not one. *)\n";
      pf "let read_%s (s : string) : %s =\n  let r = R.make s in\n  let x = %s in\n  R.finish r;\n  x\n" root (ot t) (or_ t))
    roots

(* ── March ───────────────────────────────────────────────────────────── *)

let camel s =
  String.concat ""
    (List.map String.capitalize_ascii (List.filter (fun p -> p <> "") (String.split_on_char '_' s)))

(* selfhost/ast.march: `Ast` before every type name. *)
let march_type n = "Ast" ^ camel n

(* The constructors selfhost/ast.march renames, because the stdlib has them. *)
let march_ctor = function
  | ("Unrestricted" | "Linear" | "Affine" | "Ghost") as c -> "Lin" ^ c
  | ("LitInt" | "LitFloat" | "LitString" | "LitBool" | "LitAtom") as c -> "Ast" ^ c
  | ("OneForOne" | "OneForAll" | "RestForOne") as c -> "Strat" ^ c
  | ("Permanent" | "Transient" | "Temporary") as c -> "Restart" ^ c
  | c -> c

let rec mt = function
  | Prim "string" -> "String"
  | Prim "int" -> "Int"
  | Prim "float" -> "Float"
  | Prim _ -> "Bool"
  | Ref n -> march_type n
  | List a -> sp "List(%s)" (mt a)
  | Option a -> sp "Option(%s)" (mt a)
  | Tuple ts -> sp "(%s)" (String.concat ", " (List.map mt ts))

(* [shape]: the same writer with every span written as `_`.  Two trees have
   the same shape text exactly when they are equal up to their spans, which is
   the formatter's round-trip check (lib/format, [equal_modulo_spans]). *)
let shape_mode = ref false

(* Tuple types get a function each, named by their position in this list. *)
let tuples : t list ref = ref []

let tuple_fn (t : t) : string =
  let rec find i = function
    | [] -> tuples := !tuples @ [ t ]; i
    | x :: rest -> if x = t then i else find (i + 1) rest
  in
  sp "o_tuple_%d" (find 0 !tuples)

(* The pieces of the text collected so far, last first, with those of the value
   [v] in front of [out]. *)
let rec mw (t : t) (v : string) (out : string) : string =
  match t with
  | Prim "string" -> sp "o_str(%s, %s)" v out
  | Prim "int" -> sp "Cons(int_to_string(%s), %s)" v out
  | Prim "float" -> sp "Cons(num(%s), %s)" v out
  | Prim _ -> sp "Cons(bool(%s), %s)" v out
  | Ref "span" when !shape_mode -> sp "Cons(\"_\", %s)" out
  | Ref "span" -> sp "Cons(w_span(%s), %s)" v out
  | Ref n -> sp "o_%s(%s, %s)" n v out
  | List a -> let x = var () and o = var () in sp "o_list(%s, %s, fn (%s, %s) -> %s)" v out x o (mw a x o)
  | Option a -> let x = var () and o = var () in sp "o_option(%s, %s, fn (%s, %s) -> %s)" v out x o (mw a x o)
  | Tuple _ -> sp "%s(%s, %s)" (tuple_fn t) v out

(* `(`, [tag], the values with a space before each, and `)`. *)
let bracketed (tag : string) (parts : (t * string) list) : string =
  match parts with
  | [] -> sp "Cons(\"(%s)\", out)" tag
  | (t, v) :: rest ->
    let first = mw t v (sp "Cons(\"(%s \", out)" tag) in
    sp "Cons(\")\", %s)" (List.fold_left (fun out (t, v) -> mw t v (sp "Cons(\" \", %s)" out)) first rest)

let march defs =
  if !shape_mode then begin
    pf "-- MarchAstShape: a `MarchAst` tree as text with every span left out.  Two\n";
    pf "-- trees give the same text exactly when they are equal up to their spans:\n";
    pf "-- the formatter's round-trip check (`Format.equal_modulo_spans`).\n";
    pf "--\n-- Generated by lib/wire/gen/gen_wire.ml from lib/ast/ast.ml (the writer of\n";
    pf "-- ast_wire.march, with `_` for a span).  Do not edit: run\n";
    pf "--   dune build @selfhost/gen/wire --auto-promote\n";
    pf "mod MarchAstShape do\n\n"
  end else begin
  pf "-- MarchAstWire: a `MarchAst` tree as wire text, the form in which a tree\n";
  pf "-- built here reaches the OCaml compiler (`March_wire.Ast_wire.read_module`).\n";
  pf "--\n-- Generated by lib/wire/gen/gen_wire.ml from lib/ast/ast.ml; the format is\n";
  pf "-- described at the top of that file.  Do not edit: run\n";
  pf "--   dune build @selfhost/gen/wire --auto-promote\n";
  pf "-- The OCaml writer is generated from the same definitions, and\n";
  pf "-- selfhost/test/test_selfhost.ml compares the two texts.\n";
  pf "mod MarchAstWire do\n\n"
  end;
  pf "  -- Each `o_` function puts the pieces of its text in front of `out`, which\n";
  pf "  -- holds those before them, last first.  Joining them once, at the end,\n";
  pf "  -- keeps the time linear in the text however deep the tree is.\n";
  pf "  pfn joined(out : List(String)) : String do string_join(List.reverse(out), \"\") end\n\n";
  pf "  pfn bool(b : Bool) : String do if b do \"1\" else \"0\" end end\n\n";
  pf "  -- As `float_of_string` in OCaml reads it: `1.0e999` is a literal too.\n";
  pf "  pfn num(f : Float) : String do\n    if float_is_nan(f) do \"nan\"\n    else if float_is_infinite(f) do (if f > 0.0 do \"inf\" else \"-inf\" end)\n    else MarchAstJson.float(f) end end\n  end\n\n";
  pf "  pfn o_items(xs : List(a), out : List(String), f : a -> List(String) -> List(String)) : List(String) do\n    match xs do\n      Nil -> out\n      Cons(x, rest) -> o_items(rest, f(x, Cons(\" \", out)), f)\n    end\n  end\n\n";
  pf "  pfn o_list(xs : List(a), out : List(String), f : a -> List(String) -> List(String)) : List(String) do\n    Cons(\"]\", o_items(xs, Cons(\"[\", out), f))\n  end\n\n";
  pf "  pfn o_option(x : Option(a), out : List(String), f : a -> List(String) -> List(String)) : List(String) do\n    match x do\n      Some(v) -> Cons(\")\", f(v, Cons(\"( \", out)))\n      None -> Cons(\"()\", out)\n    end\n  end\n\n";
  pf "  -- Is `s` written as it is?\n";
  pf "  pfn plain(s : String) : Bool do\n    !(string_contains(s, \"\\\\\") || string_contains(s, \"\\\"\") || string_contains(s, \"\\n\") || string_contains(s, \"\\r\"))\n  end\n\n";
  pf "  pfn o_str(s : String, out : List(String)) : List(String) do\n    if plain(s) do Cons(\"\\\"\", Cons(s, Cons(\"\\\"\", out))) else Cons(str(s), out) end\n  end\n\n";
  pf "  doc \"A string as the wire format writes it: quoted, with `\\\\\\\\`, `\\\\\\\"`, newline and carriage return escaped.\"\n";
  pf "  fn str(s : String) : String do\n";
  pf "    let a = string_replace_all(s, \"\\\\\", \"\\\\\\\\\")\n";
  pf "    let b = string_replace_all(a, \"\\\"\", \"\\\\\\\"\")\n";
  pf "    let c = string_replace_all(b, \"\\n\", \"\\\\n\")\n";
  pf "    \"\\\"\" ++ string_replace_all(c, \"\\r\", \"\\\\r\") ++ \"\\\"\"\n  end\n\n";
  let body = Buffer.create 65536 in
  let bp fmt = Printf.bprintf body fmt in
  List.iter
    (fun (name, def) ->
      if not (!shape_mode && name = "span") then begin
      if name = "span" then begin
        (* One string: a tree has more spans than anything else. *)
        bp "  doc \"A span as wire text.\"\n";
        bp "  fn w_span(x : AstSpan) : String do\n";
        bp "    let file = if plain(x.file) do \"\\\"\" ++ x.file ++ \"\\\"\" else str(x.file) end\n";
        (match def with
         | Record ((("file", Prim "string") :: rest)) when List.for_all (fun (_, t) -> t = Prim "int") rest ->
           bp "    \"( \" ++ file%s ++ \")\"\n"
             (String.concat "" (List.map (fun (f, _) -> sp " ++ \" \" ++ int_to_string(x.%s)" f) rest))
         | _ -> failwith "gen_wire: a span is no longer a file and numbers");
        bp "  end\n\n"
      end else begin
      bp "  @[no_warn_recursion]\n";
      bp "  pfn o_%s(x : %s, out : List(String)) : List(String) do\n" name (march_type name);
      (match def with
       | Variant ctors ->
         bp "    match x do\n";
         List.iteri
           (fun k (c, args) ->
             let xs = List.map (fun _ -> var ()) args in
             bp "      %s%s -> %s\n" (march_ctor c)
               (if xs = [] then "" else sp "(%s)" (String.concat ", " xs))
               (bracketed (string_of_int k) (List.combine args xs)))
           ctors;
         bp "    end\n"
       | Record fields -> bp "    %s\n" (bracketed "" (List.map (fun (f, t) -> (t, sp "x.%s" f)) fields)));
      bp "  end\n\n"
      end
      end)
    defs;
  (* The shape text is for whole modules only. *)
  List.iter
    (fun (root, t) ->
      bp "  doc \"What `MarchParse.%s` gives, as wire text.\"\n" (if root = "module" then "module_" else root);
      bp "  fn w_%s(x : %s) : String do joined(%s) end\n\n" (if root = "module" then "module_" else root) (mt t) (mw t "x" "Nil"))
    (if !shape_mode then [ List.hd roots ] else roots);
  (* A tuple's function can name another tuple, so go on until none is new. *)
  let rec emit i =
    if i < List.length !tuples then begin
      (match List.nth !tuples i with
       | Tuple ts as t ->
         let xs = List.map (fun _ -> var ()) ts in
         let parts = bracketed "" (List.combine ts xs) in
         bp "  @[no_warn_recursion]\n  pfn o_tuple_%d(x : %s, out : List(String)) : List(String) do\n    match x do\n      (%s) -> %s\n    end\n  end\n\n" i (mt t)
           (String.concat ", " xs) parts
       | _ -> ());
      emit (i + 1)
    end
  in
  emit 0;
  print_string (Buffer.contents body);
  pf "end\n"

(* ── March: the last source line of a declaration ────────────────────── *)

(* [Format.decl_end_line] walks a declaration's memory for every span in it.
   Here the walk is typed: for each type that [decl] can reach and that holds
   a span somewhere, a function giving the largest [end_line] inside. *)
let spans defs =
  let lookup n = List.assoc n defs in
  let rec refs = function
    | Prim _ -> [] | Ref n -> [ n ] | List a | Option a -> refs a | Tuple ts -> List.concat_map refs ts
  in
  let def_refs = function
    | Variant cs -> List.concat_map (fun (_, args) -> List.concat_map refs args) cs
    | Record fs -> List.concat_map (fun (_, t) -> refs t) fs
  in
  (* Types reachable from decl. *)
  let seen = Hashtbl.create 64 in
  let rec reach n = if not (Hashtbl.mem seen n) then begin Hashtbl.add seen n (); List.iter reach (def_refs (lookup n)) end in
  reach "decl";
  (* Types that hold a span: the least fixed point. *)
  let holds = Hashtbl.create 64 in
  Hashtbl.add holds "span" ();
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter
      (fun (n, d) ->
        if (not (Hashtbl.mem holds n)) && List.exists (Hashtbl.mem holds) (def_refs d) then begin
          Hashtbl.add holds n (); changed := true end)
      defs
  done;
  let rec has = function
    | Prim _ -> false | Ref n -> Hashtbl.mem holds n | List a | Option a -> has a | Tuple ts -> List.exists has ts
  in
  let tuple_fns : (t * int) list ref = ref [] in
  let pending = Buffer.create 1024 in
  (* An expression for the largest end line in the value [v] of type [t]. *)
  let rec me (t : t) (v : string) : string =
    match t with
    | Prim _ -> "0"
    | Ref "span" -> v ^ ".end_line"
    | Ref n -> sp "e_%s(%s)" n v
    | List a -> let x = var () in sp "most(List.map(%s, fn %s -> %s))" v x (me a x)
    | Option a ->
      let x = var () in
      sp "(match %s do\n      Some(%s) -> %s\n      None -> 0\n    end)" v x (me a x)
    | Tuple ts ->
      let k =
        match List.assoc_opt t !tuple_fns with
        | Some k -> k
        | None ->
          let k = List.length !tuple_fns in
          tuple_fns := (t, k) :: !tuple_fns;
          let xs = List.map (fun _ -> var ()) ts in
          let parts = List.filter_map (fun (t, x) -> if has t then Some (me t x) else None) (List.combine ts xs) in
          Printf.bprintf pending
            "  @[no_warn_recursion]\n  pfn e_tuple_%d(x : %s) : Int do\n    match x do\n      (%s) -> most([%s])\n    end\n  end\n\n" k (mt t)
            (String.concat ", " (List.map2 (fun t x -> if has t then x else "_") ts xs))
            (String.concat ", " parts);
          k
      in
      sp "e_tuple_%d(%s)" k v
  in
  pf "-- MarchAstSpans: the last source line of a declaration, the furthest end\n";
  pf "-- line of any span in it (`Format.decl_end_line`, which walks the value's\n";
  pf "-- memory; here the walk is typed).\n";
  pf "--\n-- Generated by lib/wire/gen/gen_wire.ml from lib/ast/ast.ml.  Do not edit:\n";
  pf "--   dune build @selfhost/gen/wire --auto-promote\n";
  pf "mod MarchAstSpans do\n\n";
  pf "  pfn most(xs : List(Int)) : Int do\n    match xs do\n      Nil -> 0\n      Cons(x, rest) ->\n        let m = most(rest)\n        if x > m do x else m end\n    end\n  end\n\n";
  let body = Buffer.create 65536 in
  List.iter
    (fun (name, def) ->
      if name <> "span" && Hashtbl.mem seen name && Hashtbl.mem holds name then begin
        if name = "decl" then Buffer.add_string body "  doc \"The largest end line of any span in a declaration.\"\n  @[no_warn_recursion]\n  fn e_decl(x : AstDecl) : Int do\n"
        else Printf.bprintf body "  @[no_warn_recursion]\n  pfn e_%s(x : %s) : Int do\n" name (march_type name);
        (match def with
         | Variant ctors ->
           Buffer.add_string body "    match x do\n";
           List.iter
             (fun (c, args) ->
               let xs = List.map (fun t -> if has t then var () else "_") args in
               let parts = List.filter_map (fun (t, x) -> if has t then Some (me t x) else None) (List.combine args xs) in
               Printf.bprintf body "      %s%s -> %s\n" (march_ctor c)
                 (if xs = [] then "" else sp "(%s)" (String.concat ", " xs))
                 (match parts with [] -> "0" | [ one ] -> one | ps -> sp "most([%s])" (String.concat ", " ps)))
             ctors;
           Buffer.add_string body "    end\n"
         | Record fields ->
           let parts = List.filter_map (fun (f, t) -> if has t then Some (me t (sp "x.%s" f)) else None) fields in
           Printf.bprintf body "    most([%s])\n" (String.concat ",\n          " parts));
        Buffer.add_string body "  end\n\n"
      end)
    defs;
  print_string (Buffer.contents body);
  print_string (Buffer.contents pending);
  pf "end\n"

(* ── Bytes: the same tree for a caller in the same process ───────────── *)

(* The wire text is for two processes.  When the March frontend is a library
   in the compiler's process (lib/inproc), its writer calls C functions that
   append to one buffer, and nothing is formatted or joined:

     int, tag     a varint, zigzag for an int
     string       its length as a varint, then its bytes
     a list       1 before each item, 0 at the end
     an option    0, or 1 and the value
     a span       lib/inproc/wire_buf.c, [march_wire_span]
     a record, a tuple, the arguments of a constructor: one after another *)

let bytes_ocaml defs =
  let rec rd (t : t) : string =
    match t with
    | Prim p -> sp "R.%s r" p
    | Ref n -> sp "r_%s r" n
    | List a -> sp "R.list (fun r -> %s) r" (rd a)
    | Option a -> sp "R.option (fun r -> %s) r" (rd a)
    | Tuple ts ->
      let xs = List.map (fun _ -> var ()) ts in
      sp "(%s(%s))" (String.concat "" (List.map2 (fun t x -> sp "let %s = %s in " x (rd t)) ts xs)) (String.concat ", " xs)
  in
  pf "(* Generated by lib/wire/gen/gen_wire.ml from lib/ast/ast.ml.  Do not edit. *)\n";
  pf "module A = March_ast.Ast\nmodule R = Bytes_io\n\n";
  List.iteri
    (fun i (name, def) ->
      pf "%s r_%s (r : R.t) : A.%s =\n" (if i = 0 then "let rec" else "and") name name;
      match def with
      | Variant ctors ->
        pf "  match R.tag r with\n";
        List.iteri
          (fun k (c, args) ->
            let xs = List.map (fun _ -> var ()) args in
            pf "  | %d -> %sA.%s%s\n" k
              (String.concat "" (List.map2 (fun t x -> sp "let %s = %s in " x (rd t)) args xs))
              c
              (if xs = [] then "" else sp " (%s)" (String.concat ", " xs)))
          ctors;
        pf "  | k -> R.bad r (Printf.sprintf \"constructor %%d of %s\" k)\n" name
      | Record fields when name = "span" ->
        pf "  R.span r (fun %s -> { %s })\n"
          (String.concat " " (List.map fst fields))
          (String.concat "; " (List.map (fun (f, _) -> sp "A.%s" f) fields))
      | Record fields ->
        List.iter (fun (f, t) -> pf "  let f_%s = %s in\n" f (rd t)) fields;
        pf "  { %s }\n" (String.concat "; " (List.map (fun (f, _) -> sp "A.%s = f_%s" f f) fields)))
    defs;
  List.iter
    (fun (root, t) ->
      pf "\n(** What the entry point [%s] gives, written at byte [pos] of [s].  Raises [Wire_io.Bad]. *)\n" root;
      pf "let read_%s (s : string) (pos : int) : %s =\n  let r = R.make s pos in\n  let x = %s in\n  R.finish r;\n  x\n" root (ot t) (rd t))
    roots

let bytes_march defs =
  (* A function for each list type; options and tuples are written in place. *)
  let lists : t list ref = ref [] in
  let list_fn t =
    let rec find i = function [] -> lists := !lists @ [ t ]; i | x :: rest -> if x = t then i else find (i + 1) rest in
    sp "b_list_%d" (find 0 !lists)
  in
  (* The statements that write [v], one a line at indent [ind]. *)
  let rec wr ind (t : t) (v : string) : string =
    match t with
    | Prim "int" -> sp "%sput_int(%s)\n" ind v
    | Prim "string" -> sp "%sput_str(%s)\n" ind v
    | Prim "float" -> sp "%sput_float(%s)\n" ind v
    | Prim _ -> sp "%sput_tag(if %s do 1 else 0 end)\n" ind v
    | Ref n -> sp "%sb_%s(%s)\n" ind n v
    | List a -> sp "%s%s(%s)\n" ind (list_fn a) v
    | Option a ->
      let x = var () in
      sp "%smatch %s do\n%s  Some(%s) ->\n%s    put_tag(1)\n%s%s  None -> put_tag(0)\n%send\n" ind v ind x ind
        (wr (ind ^ "    ") a x) ind ind
    | Tuple ts ->
      let xs = List.map (fun _ -> var ()) ts in
      sp "%smatch %s do\n%s  (%s) ->\n%s%send\n" ind v ind (String.concat ", " xs)
        (String.concat "" (List.map2 (wr (ind ^ "    ")) ts xs)) ind
  in
  pf "-- MarchAstBytes: a `MarchAst` tree as bytes, for a compiler in this process.\n";
  pf "-- Generated by lib/wire/gen/gen_wire.ml.  Do not edit.\n";
  pf "mod MarchAstBytes do\n  needs IO.Foreign\n\n";
  pf "  extern \"march_wire\" : Cap(IO.Foreign) do\n";
  pf "    fn put_tag(n : Int) : Unit = \"march_wire_tag\"\n";
  pf "    fn put_int(n : Int) : Unit = \"march_wire_int\"\n";
  pf "    fn put_float(x : Float) : Unit = \"march_wire_float\"\n";
  pf "    fn put_str(s : String) : Unit = \"march_wire_str\"\n";
  pf "    fn put_span(f : String, a : Int, b : Int, c : Int, d : Int) : Unit = \"march_wire_span\"\n  end\n\n";
  let body = Buffer.create 65536 in
  let bp fmt = Printf.bprintf body fmt in
  List.iter
    (fun (name, def) ->
      bp "  @[no_warn_recursion]\n  %s b_%s(x : %s) : Unit do\n" (if List.mem (Ref name) (List.map snd roots) then "fn" else "pfn") name (march_type name);
      (match def with
       | Variant ctors ->
         bp "    match x do\n";
         List.iteri
           (fun k (c, args) ->
             let xs = List.map (fun _ -> var ()) args in
             bp "      %s%s ->\n        put_tag(%d)\n%s" (march_ctor c)
               (if xs = [] then "" else sp "(%s)" (String.concat ", " xs)) k
               (String.concat "" (List.map2 (wr "        ") args xs)))
           ctors;
         bp "    end\n"
       | Record fields when name = "span" -> bp "    put_span(%s)\n" (String.concat ", " (List.map (fun (f, _) -> "x." ^ f) fields))
       | Record fields -> List.iter (fun (f, t) -> bp "%s" (wr "    " t ("x." ^ f))) fields);
      bp "  end\n\n")
    defs;
  bp "  @[no_warn_recursion]\n  fn b_repl_sequence(x : %s) : Unit do\n%s  end\n\n" (mt (List (Ref "repl_input")))
    (wr "    " (List (Ref "repl_input")) "x");
  let rec emit i =
    if i < List.length !lists then begin
      let t = List.nth !lists i in
      let item = wr "        " t "x" in
      bp "  @[no_warn_recursion]\n  pfn b_list_%d(xs : List(%s)) : Unit do\n    match xs do\n      Nil -> put_tag(0)\n      Cons(x, rest) ->\n        put_tag(1)\n%s        b_list_%d(rest)\n    end\n  end\n\n" i (mt t) item i;
      emit (i + 1)
    end
  in
  emit 0;
  print_string (Buffer.contents body);
  pf "end\n"

let () =
  let defs = read_defs Sys.argv.(2) in
  match Sys.argv.(1) with
  | "ocaml" -> ocaml defs
  | "march" -> march defs
  | "ocaml-bytes" -> bytes_ocaml defs
  | "march-bytes" -> bytes_march defs
  | "march-shape" -> shape_mode := true; march defs
  | "march-spans" -> spans defs
  | _ -> failwith "usage: gen_wire ocaml|march|ocaml-bytes|march-bytes|march-shape|march-spans ast.ml"

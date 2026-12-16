(** Per-IO-capability DICTIONARY SHAPES, derived mechanically from
    [builtin_cap_table] and [builtin_bindings].

    An IO capability has no declaration site a user owns, so it cannot carry a
    `with <DictType>` clause the way a proof capability can.  Its dictionary
    shape is therefore derived from the compiler's own tables: the record of
    the operations that capability authorizes.

    {2 Why a structural [TRecord] and not a generated stdlib module}

    The first attempt generated `stdlib/io_ops.march`.  Two things killed it:
    the field types reference types owned by many different stdlib modules
    ([FileError], [Csv.CsvRow], [FileStat]), which a standalone module cannot
    name; and a module whose values call IO builtins must declare `needs` for
    them, and a module's `needs` propagate to its importers — so every program
    in the world would suddenly demand all fifteen IO capabilities.

    Building the record structurally, from the builtins' own [ty] values,
    sidesteps both: the types are already valid wherever the builtins are, and
    nothing is declared anywhere.  [render] still exists, but as human-readable
    DOCUMENTATION (`march --emit-io-ops`), not as a file the compiler reads.

    {2 Three shape decisions, each forced by a language property}

    FIELDS ARE [Option].  [None] means "not overridden — use the ambient
    implementation".  March records unify EXACTLY (no width subtyping — see the
    [TRecord]/[TRecord] arm of [Typecheck_unify.report_mismatch], which reports
    both surplus and absent fields), so a mock must supply every field.  An
    all-[None] base plus record update is what makes overriding one operation
    bearable.

    ZERO-ARG OPERATIONS TAKE AN EXPLICIT UNIT.  March auto-applies a zero-arg
    function the moment it is named, so `unix_time` has type [Float], not
    [() -> Float], and cannot be stored in a field at all.  Verified: even a
    named `fn seven() : Int` passed as a value is rejected as [Int] against
    [() -> Int].  So [unix_time] becomes a field of type [(()) -> Float] and
    the call site passes [()].

    POLYMORPHIC BUILTINS ARE EXCLUDED.  A dictionary field holding a
    polymorphic operation needs rank-2 types, which March's records do not
    have.  19 of the 91 cap-requiring builtins are polymorphic — the whole
    [vault_*] family (so [IO.Mut] has no dictionary at all) plus the
    [*_spawn*] family.  They can never be intercepted and always take the
    ambient path.  That is a real hole in a mock, so [excluded_ops] reports
    them and [render] prints them rather than letting them go silently
    missing.

    SHADOWED BUILTINS ARE EXCLUDED.  A builtin whose name is also defined as a
    March function in the stdlib is DEAD as a builtin — the March definition is
    what a user's call resolves to, and it may have a different type entirely.
    [println] is the case that matters: the table types it [(String) -> ()],
    but `stdlib/prelude.march` defines `fn println(x) do print_line(show(x))
    end`, so the operation users actually call is polymorphic and accepts
    [println(42)].  A field derived from the table would be typed for a builtin
    nothing ever calls — worse than an absent field, because it looks like a
    working mock.  See [shadowed_by_stdlib]; a test cross-checks that list
    against the stdlib sources so it cannot drift. *)

open Typecheck_types

exception Unsupported of string

(** Builtin arrows are CURRIED ([TArrow (a, TArrow (b, c))]); March surface
    function types are UNCURRIED ([(A, B) -> C]).  Flatten the spine. *)
let rec flatten_arrow (t : ty) : ty list * ty =
  match repr t with
  | TArrow (a, b) -> let (args, ret) = flatten_arrow b in (a :: args, ret)
  | other -> ([], other)

(** Render [t] as March SURFACE syntax, for [render]'s documentation output.

    A multi-argument function type is spelled CURRIED — [A -> B -> C], the form
    `specs/lang/surface-syntax.md` documents and every interface method uses.
    This used to emit [(A, B) -> C], which in March is a function of ONE
    argument that is a tuple ([Tuple.apply]'s [f : (a, b) -> c] is called as
    [f(t)]). That spelling leaked into the documentation and, from there, into
    a design record and a day of probing that concluded — wrongly — that a
    record field could not hold a two-argument function. The compiler-built
    dictionaries were never affected, because they are built from [ty] values
    rather than from this string; only what a human copied out of the docs was.

    An arrow in argument position is parenthesised, since [->] is
    right-associative: [(A -> B) -> C] is not [A -> B -> C]. *)
let rec march_ty ?(arg = false) (t : ty) : string =
  match repr t with
  | TCon (n, []) -> n
  | TCon (n, args) -> Printf.sprintf "%s(%s)" n (String.concat ", " (List.map march_ty args))
  | TTuple [] -> "()"
  | TTuple ts -> Printf.sprintf "(%s)" (String.concat ", " (List.map march_ty ts))
  | TArrow _ as a ->
    let (args, ret) = flatten_arrow a in
    let s =
      String.concat " -> " (List.map (march_ty ~arg:true) args @ [ march_ty ret ])
    in
    if arg then "(" ^ s ^ ")" else s
  | TVar _ -> raise (Unsupported "type variable (needs rank-2 types)")
  | other -> raise (Unsupported (pp_ty other))

(** Every IO capability that owns at least one builtin, sorted. *)
let all_caps () : string list =
  List.map snd Typecheck_builtins.builtin_cap_table |> List.sort_uniq String.compare

let ops_of_cap (cap : string) : string list =
  List.filter_map (fun (name, c) -> if c = cap then Some name else None)
    Typecheck_builtins.builtin_cap_table
  |> List.sort_uniq String.compare

(** Builtins that a stdlib March function shadows, so the table's type is NOT
    the operation a user's call reaches.  [println]: a user's call resolves to
    the Prelude's polymorphic fn.  [random_bytes]: the raw builtin is
    stdlib-only (a user call is a [stdlib_internal] error), so users reach it
    only through [Crypto.random_bytes]; inside `stdlib/crypto.march` the bare
    name is Crypto's own fn.  Cross-checked against the stdlib
    sources by a test rather than trusted, because this list is exactly the
    kind of hand-maintained set that drifts.

    Intercepting these needs the elaboration to cover the stdlib as well as
    user code — `println` is only interceptable via the `print_line` it
    delegates to — which is a scope decision for that pass, not for this
    table. *)
let shadowed_by_stdlib : string list = [ "println"; "random_bytes" ]

(** [field_ty_of_builtin op] is the [ty] a dictionary field for [op] carries,
    or [None] when [op] cannot be a field at all (polymorphic, or a shape
    [march_ty] cannot render).  A zero-arg builtin already has the shape
    [TArrow (TTuple [], r)], which is exactly the explicit-unit field type the
    call site needs — no adjustment required. *)
let field_ty_of_builtin (op : string) : ty option =
  if List.mem op shadowed_by_stdlib then None
  else
  match List.assoc_opt op Typecheck_builtins.builtin_bindings with
  | Some (Mono t) -> (try ignore (march_ty t); Some t with Unsupported _ -> None)
  | _ -> None

(** [dict_fields cap] is [cap]'s dictionary as sorted [(field, ty)] pairs.
    Sorted because [Typecheck_unify] asserts the invariant that every
    [TRecord] is built with sorted field names. *)
let dict_fields (cap : string) : (string * ty) list =
  ops_of_cap cap
  |> List.filter_map (fun op ->
      match field_ty_of_builtin op with
      | Some t -> Some (op, TCon ("Option", [ t ]))
      | None -> None)
  |> List.sort (fun (a, _) (b, _) -> String.compare a b)

(** [excluded_ops cap] is the operations of [cap] that CANNOT be intercepted,
    so a mock of [cap] silently does not cover them. *)
let excluded_ops (cap : string) : string list =
  ops_of_cap cap |> List.filter (fun op -> field_ty_of_builtin op = None)

(** [dict_ty cap] is the dictionary record type for IO capability [cap], or
    [None] when the capability has no interceptable operation at all
    ([IO.Mut], whose every builtin is polymorphic). *)
let dict_ty (cap : string) : ty option =
  match dict_fields cap with [] -> None | flds -> Some (TRecord flds)

(* ── mock handlers (ocap phase 7) ──────────────────────────────────────── *)

(** The handler record a [mock] of capability [cap] takes: the dictionary's
    fields, or, for [IO.Mut] (whose [vault_*] builtins are polymorphic and
    have no dictionary), the one monomorphic hook a vault mock offers:
    [open], consulted by the checked opens ([Vault.new], [Vault.open],
    [Vault.whereis], [ns_get], [ns_drop]); [Err(reason)] fails that open.
    [[]] when [cap] cannot be mocked. *)
let mock_fields (cap : string) : (string * ty) list =
  if cap = "IO.Mut" then
    [ ("open",
       TCon ("Option",
             [ TArrow (TCon ("String", []),
                       TCon ("Result", [ TTuple []; TCon ("String", []) ])) ])) ]
  else dict_fields cap

(** The capabilities a [mock] may name. *)
let mock_caps () : string list =
  List.filter (fun c -> mock_fields c <> []) (all_caps () @ [ "IO.Mut" ])
  |> List.sort_uniq compare

(* ── dispatch wrappers ────────────────────────────────────────────────── *)

(** The prefix on a generated dispatch wrapper.  Leading underscores keep it
    out of the way of user code while staying a legal lower identifier — a `$`
    name, which the rest of the compiler uses for synthesized values, is not
    parseable as a source function name. *)
let dispatch_prefix = "__march_dispatch_"

let dispatch_name (op : string) : string = dispatch_prefix ^ op

(** True for a function this pass generated.  The capability-passing pass must
    skip these: a wrapper CALLS the very operation it wraps, so rewriting that
    call would make it dispatch to itself forever. *)
let is_dispatch_name (n : string) : bool =
  String.length n > String.length dispatch_prefix
  && String.sub n 0 (String.length dispatch_prefix) = dispatch_prefix

(** March source for one operation's dispatch wrapper (ocap phase 7).

    Generated as SOURCE and injected before typechecking, rather than built as
    TIR, so it is checked like anything else (the shape leans on [Option]'s
    niche encoding, and a wrong decode built directly as TIR would be a
    silent miscompile).

    The wrapper asks the current authority for the innermost [mock] covering
    the operation ([Authority.mock_for]).  With none it runs the operation
    itself: the path every un-mocked test build takes.  With one, it reads the
    handler record from the mock registry at the kind's dictionary type (a
    [Cap(KIND)]'s [cap_dict], which resolves the record type in a test build)
    and calls the handler's field; a [None] field runs the real operation,
    checked first against the authority outside the mock
    ([Authority.mock_fallthrough]). *)
let dispatch_wrapper (cap : string) (op : string) (op_ty : ty) : string option =
  let target = March_caps.Mock_target.(to_source (of_op cap op)) in
  let body ~params ~ret ~real ~mocked =
    Printf.sprintf
      "  pfn %s(%s) : %s do\n\
       \    match Authority.mock_for(\"%s\", %s) do\n\
       \      None -> %s\n\
       \      Some(id) ->\n\
       \        let c : Cap(%s) = mock_lookup(id)\n\
       \        match cap_dict(c) do\n\
       \          Some(d) ->\n\
       \            match d.%s do\n\
       \              Some(f) -> %s\n\
       \              None ->\n\
       \                let _ = Authority.mock_fallthrough(\"%s\", %s)\n\
       \                %s\n\
       \            end\n\
       \          None -> %s\n\
       \        end\n\
       \    end\n\
       \  end\n"
      (dispatch_name op) params ret cap target real cap op mocked cap target real real
  in
  match flatten_arrow op_ty with
  | ([], ret) ->
    (* An operation typed as a bare VALUE ([process_cwd : String]) is still
       called, [process_cwd()]: the field holds the mocked value itself. *)
    Some (body ~params:"" ~ret:(march_ty ret) ~real:(op ^ "()") ~mocked:"f")
  | (args, ret) ->
    (* A zero-arg builtin has the shape [TArrow (TTuple [], r)]: the wrapper
       takes no parameter, and the field (typed [(()) -> r], since March
       auto-applies a zero-arg function the moment it is named) gets [()]. *)
    let zero_arg = (match args with [ TTuple [] ] -> true | _ -> false) in
    let params =
      if zero_arg then []
      else List.mapi (fun i t -> Printf.sprintf "a%d : %s" i (march_ty t)) args
    in
    let actuals =
      if zero_arg then [] else List.mapi (fun i _ -> Printf.sprintf "a%d" i) args
    in
    let call_args = String.concat ", " actuals in
    let field_args = if zero_arg then "()" else call_args in
    Some
      (body ~params:(String.concat ", " params) ~ret:(march_ty ret)
         ~real:(Printf.sprintf "%s(%s)" op call_args)
         ~mocked:(Printf.sprintf "f(%s)" field_args))

(** The generated all-[None] base for a capability's dictionary — what
    `cap_ops_empty(c)` resolves to.

    Also generated as SOURCE rather than built as TIR: constructing the record
    directly would mean re-deriving [None]'s constructor type and duplicating
    lower's typecheck-ty -> TIR-ty translation, both of which already exist and
    neither of which is worth a second, unchecked copy. *)
let ops_empty_name (cap : string) : string =
  "__march_ops_empty_" ^ String.map (fun c -> if c = '.' then '_' else c) cap

let ops_empty_fn (cap : string) : string option =
  match mock_fields cap with
  | [] -> None
  | flds ->
    Some
      (Printf.sprintf "  pfn %s() do\n    { %s }\n  end\n"
         (ops_empty_name cap)
         (String.concat ", " (List.map (fun (n, _) -> n ^ ": None") flds)))

(** Every dispatch wrapper, as the body of a module the driver injects into a
    `--test` build. *)
let dispatch_wrappers_source () : string =
  let b = Buffer.create 8192 in
  Buffer.add_string b "mod MarchCapDispatch do\n";
  List.iter
    (fun cap ->
       match ops_empty_fn cap with
       | Some src -> Buffer.add_string b src
       | None -> ())
    (mock_caps ());
  List.iter
    (fun cap ->
       List.iter
         (fun (field, opt_ty) ->
            let op_ty = match opt_ty with TCon ("Option", [ t ]) -> t | t -> t in
            match dispatch_wrapper cap field op_ty with
            | Some src -> Buffer.add_string b src
            | None -> ())
         (dict_fields cap))
    (all_caps ());
  Buffer.add_string b "end\n";
  Buffer.contents b

(* ── human-readable documentation (`march --emit-io-ops`) ─────────────── *)

let render () : string =
  let b = Buffer.create 8192 in
  let p fmt = Printf.ksprintf (Buffer.add_string b) fmt in
  p "-- Per-capability dictionary shapes for the IO capabilities.\n";
  p "--\n";
  p "-- DOCUMENTATION, not a source file: these records are built structurally by\n";
  p "-- lib/typecheck/io_ops_gen.ml from the compiler's own `builtin_cap_table`,\n";
  p "-- because their field types name types owned by many different stdlib\n";
  p "-- modules and no single module could import them all.\n";
  p "--\n";
  p "-- Every field is an `Option`: `None` means \"not overridden, use the ambient\n";
  p "-- implementation\". Records unify exactly in March, so a mock supplies every\n";
  p "-- field -- start from the all-None base and override what you care about:\n";
  p "--\n";
  p "--   cap_impl(c, { cap_ops_empty(c) with println: Some(fn s -> capture(s)) })\n";
  p "--\n";
  p "-- A zero-argument operation takes an explicit unit, because March auto-applies\n";
  p "-- a zero-arg function as soon as it is named and so cannot store one:\n";
  p "-- `unix_time` is `() -> Float`, mocked as `fn _ -> 1234.0`.\n";
  List.iter
    (fun cap ->
       p "\n-- %s\n" cap;
       (match excluded_ops cap with
        | [] -> ()
        | ex ->
          p "--   NOT interceptable:\n";
          List.iter
            (fun op ->
               if List.mem op shadowed_by_stdlib then
                 p "--     %s (shadowed by a stdlib March fn; the builtin is dead, so a\n\
                    --       field for it would never be called -- intercept what it\n\
                    --       delegates to instead)\n" op
               else p "--     %s (polymorphic; a field would need rank-2 types)\n" op)
            ex);
       match dict_fields cap with
       | [] -> p "--   (no interceptable operations - this capability has no dictionary)\n"
       | flds ->
         p "{\n";
         let n = List.length flds in
         List.iteri
           (fun i (name, t) ->
              let inner = match t with TCon ("Option", [ x ]) -> x | x -> x in
              p "  %s : Option(%s)%s\n" name (march_ty inner) (if i = n - 1 then "" else ","))
           flds;
         p "}\n")
    (all_caps ());
  Buffer.contents b

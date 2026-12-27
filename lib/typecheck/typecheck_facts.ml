(** [march facts]: what the typechecker knows about a program, as facts.

    One fact per line, fields separated by tabs, lines sorted; the first line
    is [schema <n>].  The reader is [forge/march/facts.march], which loads the
    lines into the Datalog engine ([stdlib/datalog.march]).  The relations are
    documented in [docs/tooling.md], "Program facts".

    Nothing here is analysed anew.  Every relation is a table the capability
    checks already fill, read with the resolver those checks use, so a fact
    and a compiler verdict cannot disagree about what a name refers to:

    {v
    fn F ORIGIN MODULE     a function; ORIGIN is user, stdlib or synthetic
    at F FILE LINE         where a user function is declared
    module M FILE          the file that declares a user module
    refs F G               F's body names G (a call, or G used as a value)
    cap F C                F's own code needs capability C
    unknown F              F calls a function value whose origin is not known
    module_needs M C       module M declares `needs C`
    cap_parent K P         in the capability lattice, P directly contains K
    lemma F                user function F is marked `@[lemma]`
    obligation ID F KIND VERDICT LINE
                           a contract the refinement checker looked at in F
    v}

    [actor], [handler], [spawns], [supervises], [sends], [calls] and [makes]
    are documented in [actor_facts.ml].

    [obligation] lines need the refinement passes (z3), so only
    [march facts --obligations] prints them; [bin/main.ml] builds them from
    the ledger that `--refine-report` counts.

    Names are the typechecker's capability keys: [Mod.fn], the bare name for
    a function of the entry module, [Iface$Ty.method] for an impl method.

    Scope: every function that is not the stdlib's, and each stdlib function
    one of them reaches through [refs].  The rest of the stdlib is left out;
    no user function can reach it, so no rule over [refs] can tell.

    ORIGIN: [stdlib] is a function declared in a stdlib file.  [synthetic] is
    code the compiler wrote that is not the user's: a derived `eq` or an
    actor's handlers in a stdlib module, the prelude's bare-named entries, the
    dispatch node of a prelude interface method.  Everything else is [user],
    a dependency's code included.  A method call goes through its dispatch
    node: [refs caller Mod.area] and one [refs Mod.area Mod.Area$Ty.area] per
    impl, so a rule over [refs] reaches every impl a call could run.

    A builtin is not a function here.  What a builtin needs is a [cap] of the
    function that calls it.

    [cap] for a user function is its own signature, body and extern needs
    ([own_cap_closures], as [march caps] reads it); for a stdlib function it
    is what the body calls directly ([body_cap_closures]): a stdlib function's
    capabilities belong to whoever calls it. *)

open Typecheck_env

let schema_version = 1

(** A field with tab, newline and backslash escaped.  [forge/march/facts.march]
    undoes it. *)
let field (s : string) : string =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | '\t' -> Buffer.add_string b "\\t"
      | '\n' -> Buffer.add_string b "\\n"
      | '\\' -> Buffer.add_string b "\\\\"
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

let line (fields : string list) : string = String.concat "\t" (List.map field fields)

(** The functions [q]'s body names, resolved as the capability rows resolve
    them. *)
let resolved_refs (env : env) (q : string) : string list =
  Option.value ~default:[] (Hashtbl.find_opt env.fn_refs q)
  |> List.filter_map
       (March_caps.Cap_rows.resolve_ref ~scopes:env.fn_scopes ~mods:env.module_scopes env.fn_refs q)
  |> List.sort_uniq String.compare

(** [lines ~entry_module ~sites ~modules env]: the fact lines, sorted, the
    schema line first.  [entry_module] names the module whose functions are
    keyed bare.  [sites] is (key, file, line) for declared functions and
    [modules] is (module, file); both may list more than the program keeps,
    and only user entries are printed.  [extra] is printed as it is. *)
let lines ~(entry_module : string) ?(sites : (string * string * int) list = [])
    ?(modules : (string * string) list = [])
    ?(actors : (string * string * March_ast.Ast.actor_def) list = []) ?(extra : string list list = []) (env : env) : string list =
  (* The stdlib's functions.  [stdlib_fns] marks each function declared in a
     stdlib file, by span.  Code the compiler writes for a stdlib module (a
     derived `eq`, an actor's handlers) carries no such span, so a key is the
     stdlib's as well when its outermost module holds a marked function, or
     when it is bare: a listed file's module is never the entry module here,
     so a bare key is the prelude's or an interface method's dispatch node. *)
  let outer q = match String.index_opt q '.' with Some i -> Some (String.sub q 0 i) | None -> None in
  let stdlib_mods = Hashtbl.create 128 in
  Hashtbl.iter
    (fun q () -> Option.iter (fun m -> Hashtbl.replace stdlib_mods m ()) (outer q))
    env.stdlib_fns;
  let is_stdlib q =
    Hashtbl.mem env.stdlib_fns q
    || (match outer q with None -> true | Some m -> Hashtbl.mem stdlib_mods m)
  in
  let origin q =
    if Hashtbl.mem env.stdlib_fns q then "stdlib" else if is_stdlib q then "synthetic" else "user"
  in
  let keys = Hashtbl.create 256 in
  let note tbl = Hashtbl.iter (fun k _ -> Hashtbl.replace keys k ()) tbl in
  note env.fn_refs;
  note env.own_cap_closures;
  note env.body_cap_closures;
  (* Every user function, and the stdlib functions they reach. *)
  let kept = Hashtbl.create 256 in
  let rec reach q =
    if not (Hashtbl.mem kept q) then begin
      Hashtbl.replace kept q ();
      List.iter reach (resolved_refs env q)
    end
  in
  Hashtbl.iter (fun q () -> if not (is_stdlib q) then reach q) keys;
  let module_of q =
    let p = March_caps.Cap_rows.ref_prefix ~scopes:env.fn_scopes q in
    if p = "" then (if is_stdlib q then "" else entry_module)
    else String.sub p 0 (String.length p - 1)
  in
  let out = ref [] in
  let add fs = out := line fs :: !out in
  Hashtbl.iter
    (fun q () ->
       add [ "fn"; q; origin q; module_of q ];
       List.iter (fun g -> add [ "refs"; q; g ]) (resolved_refs env q);
       let caps =
         Hashtbl.find_opt (if is_stdlib q then env.body_cap_closures else env.own_cap_closures) q
         |> Option.value ~default:[]
       in
       List.iter (fun c -> add [ "cap"; q; c ]) (List.sort_uniq String.compare caps);
       (match Hashtbl.find_opt env.fn_row_bodies q with
        | Some bodies when (March_caps.Cap_rows.seed_of_bodies bodies).March_caps.Cap_rows.sd_unknown ->
          add [ "unknown"; q ]
        | _ -> ()))
    kept;
  let user_mod m = match outer (m ^ ".") with Some o -> not (Hashtbl.mem stdlib_mods o) | None -> false in
  List.iter
    (fun (m, caps) ->
       let m = if m = "" then entry_module else m in
       if m <> "" && user_mod m then List.iter (fun c -> add [ "module_needs"; m; c ]) caps)
    env.module_caps;
  List.iter
    (fun (q, file, ln) ->
       if Hashtbl.mem kept q && not (is_stdlib q) then add [ "at"; q; file; string_of_int ln ])
    sites;
  List.iter (fun (m, file) -> if user_mod m then add [ "module"; m; file ]) modules;
  List.iter add (Actor_facts.facts env ~actors ~keep:(fun q -> Hashtbl.mem kept q && not (is_stdlib q)));
  List.iter add extra;
  List.iter
    (function (k, Some p) -> add [ "cap_parent"; k; p ] | (_, None) -> ())
    March_caps.Cap_lattice.hierarchy;
  line [ "schema"; string_of_int schema_version ] :: List.sort_uniq String.compare !out

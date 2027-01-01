(** The order a program's modules are evaluated in.

    A module's `let`s are computed when the module is evaluated, so whatever
    their initialisers read has to be evaluated before.  The driver hands over
    a program's modules as it found them on disk: `mod Aa` with
    `let x = Zz.start * 2` came before `mod Zz`, and the run stopped with an
    unbound variable.  (Compiled code computes a `let` where it is read, and
    the entry file is evaluated last, so neither has the problem.) *)

open March_ast.Ast

module SSet = Set.Make (String)

let head name = match String.index_opt name '.' with
  | Some i -> String.sub name 0 i | None -> name

(** [decls] with each top-level module after the modules that its `let`s
    need: through the names an initialiser mentions, the functions it calls, in
    any module, and its module's imports.  Everything else keeps its place, and
    so do modules that need each other. *)
let sort (decls : decl list) : decl list =
  let tops : (string, decl) Hashtbl.t = Hashtbl.create 256 in
  List.iter (function
      | DMod (n, _, _, _) as d -> if not (Hashtbl.mem tops n.txt) then Hashtbl.add tops n.txt d
      | _ -> ()) decls;
  (* The bodies of each function by its full name, with none for a `let`. *)
  let members : (string, (string * expr) list) Hashtbl.t = Hashtbl.create 1024 in
  let rec index path ds =
    List.iter (function
        | DFn (def, _) ->
          Hashtbl.replace members (path ^ "." ^ def.fn_name.txt)
            (List.map (fun c -> (path, c.fc_body)) def.fn_clauses)
        | DLet (_, { bind_pat = PatVar n; _ }, _) -> Hashtbl.replace members (path ^ "." ^ n.txt) []
        | DMod (n, _, inner, _) -> index (path ^ "." ^ n.txt) inner
        | _ -> ()) ds in
  let indexed = lazy (Hashtbl.iter (fun n d ->
      match d with DMod (_, _, inner, _) -> index n inner | _ -> ()) tops) in
  let is_literal e = match e with ELit _ | ELam _ -> true | _ -> false in
  (* The top-level modules that computing the `let`s of module [top] needs. *)
  let needs top inner =
    let found = ref [] and seen = Hashtbl.create 16 and imports = ref [] in
    let add t = if t <> top && Hashtbl.mem tops t && not (List.mem t !found) then found := t :: !found in
    let rec reach path e =
      ignore (March_ast.Calls.exists_subexpr (fun e ->
          (match e with
           | EVar n | ECon (n, _, _) -> name path n.txt
           | EField ((EVar m | ECon (m, [], _)), f, _) -> name path (m.txt ^ "." ^ f.txt)
           | _ -> ());
          false) e)
    and name path n =
      if String.contains n '.' then add (head n);
      let rec find p =
        let full = if p = "" then n else p ^ "." ^ n in
        if Hashtbl.mem members full then Some full
        else if p = "" then
          List.find_map (fun m ->
              let full = m ^ "." ^ n in if Hashtbl.mem members full then Some full else None) !imports
        else find (match String.rindex_opt p '.' with Some i -> String.sub p 0 i | None -> "") in
      match find path with
      | Some full when not (Hashtbl.mem seen full) ->
        Hashtbl.replace seen full ();
        add (head full);
        List.iter (fun (path, body) -> reach path body) (Hashtbl.find members full)
      | _ -> () in
    let rec walk path ds =
      let computed = List.filter_map (function
          | DLet (_, b, _) when not (is_literal b.bind_expr) -> Some b.bind_expr
          | _ -> None) ds in
      if computed <> [] then begin
        Lazy.force indexed;
        List.iter (function
            | DUse ({ use_path = path; _ }, _) | DAlias ({ alias_path = path; _ }, _) ->
              imports := String.concat "." (List.map (fun (n : name) -> n.txt) path) :: !imports
            | _ -> ()) ds;
        List.iter (reach path) computed
      end;
      List.iter (function DMod (n, _, inner, _) -> walk (path ^ "." ^ n.txt) inner | _ -> ()) ds in
    walk top inner;
    List.rev !found in
  let placed = Hashtbl.create 256 in
  let rec place acc d =
    match d with
    | DMod (n, _, inner, _) ->
      if Hashtbl.mem placed (n.txt, n.span) then acc
      else begin
        Hashtbl.replace placed (n.txt, n.span) ();
        d :: List.fold_left (fun acc t -> place acc (Hashtbl.find tops t)) acc (needs n.txt inner)
      end
    | d -> d :: acc in
  List.rev (List.fold_left place [] decls)

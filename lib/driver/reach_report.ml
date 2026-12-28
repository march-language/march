(* The text of `march caps --reach`: what each dependency's reached code needs,
   for `forge audit --narrow` (forge/march/narrow.march).

     schema  1
     package NAME  used|unused
     reach   NAME  CAPABILITY  CHAIN    one per capability, with one call chain
     unknown NAME  CHAIN                the first call that cannot be traced
     wide    FILE  LINE  MESSAGE        a `needs` wider than its module's code
     edit    FILE  LINE  COL  LINE  COL  TEXT
                                        the text that narrows the `wide` row before it,
                                        put in place of what is between the two
                                        positions (lines from 1, columns in bytes from 0).
                                        Absent when the line must be changed by hand
     parent  CAPABILITY  PARENT         the capability lattice, one edge a line

   Fields are tab-separated and escaped as `march facts` escapes them. *)

module G = March_caps.Dep_grants

let line fields =
  String.concat "\t" (List.map March_typecheck.Typecheck_facts.field fields) ^ "\n"

let edit file (f : March_errors.Errors.fix) =
  let row l1 c1 l2 c2 text =
    [ line [ "edit"; file; string_of_int l1; string_of_int c1; string_of_int l2; string_of_int c2; text ] ] in
  match f.edit with
  | March_errors.Errors.FReplace { span; text } ->
    row span.March_ast.Ast.start_line span.start_col span.end_line span.end_col text
  | FDelete { start_line; end_line } -> row start_line 0 (end_line + 1) 0 ""
  | FInsert _ | FMulti _ -> []

let render ~(wide : March_errors.Errors.diagnostic list) (reached : G.reach list) : string =
  let package (r : G.reach) =
    line [ "package"; r.r_pkg; (if r.r_used then "used" else "unused") ]
    :: List.map (fun (c, chain) -> line [ "reach"; r.r_pkg; c; chain ]) r.r_caps
    @ (match r.r_unknown with Some chain -> [ line [ "unknown"; r.r_pkg; chain ] ] | None -> [])
  in
  String.concat ""
    (line [ "schema"; "1" ]
     :: List.concat_map package reached
     @ List.concat_map
         (fun (d : March_errors.Errors.diagnostic) ->
            let file = d.span.March_ast.Ast.file in
            line [ "wide"; file; string_of_int d.span.March_ast.Ast.start_line; d.message ]
            :: (match d.fix with Some f -> edit file f | None -> []))
         wide
     @ List.filter_map
         (fun (c, p) -> Option.map (fun p -> line [ "parent"; c; p ]) p)
         March_caps.Cap_lattice.hierarchy)

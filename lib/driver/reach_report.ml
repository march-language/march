(* The text of `march caps --reach`: what each dependency's reached code needs,
   for `forge audit --narrow` (forge/march/narrow.march).

     schema  1
     package NAME  used|unused
     reach   NAME  CAPABILITY  CHAIN    one per capability, with one call chain
     unknown NAME  CHAIN                the first call that cannot be traced
     wide    FILE  LINE  MESSAGE        a `needs` wider than its module's code
     parent  CAPABILITY  PARENT         the capability lattice, one edge a line

   Fields are tab-separated and escaped as `march facts` escapes them. *)

module G = March_caps.Dep_grants

let line fields =
  String.concat "\t" (List.map March_typecheck.Typecheck_facts.field fields) ^ "\n"

let render ~(wide : March_errors.Errors.diagnostic list) (reached : G.reach list) : string =
  let package (r : G.reach) =
    line [ "package"; r.r_pkg; (if r.r_used then "used" else "unused") ]
    :: List.map (fun (c, chain) -> line [ "reach"; r.r_pkg; c; chain ]) r.r_caps
    @ (match r.r_unknown with Some chain -> [ line [ "unknown"; r.r_pkg; chain ] ] | None -> [])
  in
  String.concat ""
    (line [ "schema"; "1" ]
     :: List.concat_map package reached
     @ List.map
         (fun (d : March_errors.Errors.diagnostic) ->
            line [ "wide"; d.span.March_ast.Ast.file; string_of_int d.span.March_ast.Ast.start_line; d.message ])
         wide
     @ List.filter_map
         (fun (c, p) -> Option.map (fun p -> line [ "parent"; c; p ]) p)
         March_caps.Cap_lattice.hierarchy)

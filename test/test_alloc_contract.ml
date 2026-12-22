(* @[no_alloc] allocation contracts — lib/tir/alloc_contract.ml.
   Design: specs/2026-09-03-allocation-contracts-design.md. *)
open Test_helpers
module AC = March_tir.Alloc_contract

let attrs_of src fn =
  let m = parse_and_desugar src in
  let rec find = function
    | [] -> None
    | March_ast.Ast.DFn (d, _) :: _
      when d.March_ast.Ast.fn_name.March_ast.Ast.txt = fn ->
      Some d.March_ast.Ast.fn_attrs
    | March_ast.Ast.DMod (_, _, inner, _) :: rest ->
      (match find inner with Some a -> Some a | None -> find rest)
    | _ :: rest -> find rest
  in
  find m.March_ast.Ast.mod_decls

let test_attr_forms_parse () =
  let src = {|mod T do
  @[no_alloc]
  fn a(x : Int) : Int do x end
  @[no_alloc(warn)]
  fn b(x : Int) : Int do x end
  @[no_alloc(assume)]
  fn c(x : Int) : Int do x end
end|} in
  Alcotest.(check (option (list string))) "hard" (Some ["no_alloc"]) (attrs_of src "a");
  Alcotest.(check (option (list string))) "warn" (Some ["no_alloc:warn"]) (attrs_of src "b");
  Alcotest.(check (option (list string))) "assume" (Some ["no_alloc:assume"]) (attrs_of src "c")

let test_form_of_attrs () =
  Alcotest.(check bool) "hard" true (AC.form_of_attrs ["no_alloc"] = Some AC.Hard);
  Alcotest.(check bool) "warn" true
    (AC.form_of_attrs ["vectorize"; "no_alloc:warn"] = Some AC.Warn);
  Alcotest.(check bool) "assume" true (AC.form_of_attrs ["no_alloc:assume"] = Some AC.Assume);
  Alcotest.(check bool) "none" true (AC.form_of_attrs ["vectorize"] = None)

let test_collect_qualifies_nested () =
  let m = parse_and_desugar {|mod T do
  mod Inner do
    @[no_alloc]
    fn helper(x : Int) : Int do x end
  end
  fn plain(x : Int) : Int do x end
end|} in
  let ds = AC.collect m in
  let find n = List.find_opt (fun d -> d.AC.d_name = n) ds in
  (match find "Inner.helper" with
   | Some d ->
     Alcotest.(check bool) "helper is Hard" true (d.AC.d_form = Some AC.Hard);
     Alcotest.(check int) "name span line" 4 d.AC.d_name_span.March_ast.Ast.start_line
   | None -> Alcotest.fail "Inner.helper not collected");
  (match find "plain" with
   | Some d -> Alcotest.(check bool) "plain has no form" true (d.AC.d_form = None)
   | None -> Alcotest.fail "plain not collected")

let msg_contains needle = function
  | Some m -> contains needle m
  | None -> false

let test_bad_payload_is_parse_error () =
  let msg = parse_error_msg {|mod T do
  @[no_alloc(strict)]
  fn a(x : Int) : Int do x end
end|} in
  Alcotest.(check bool) "mentions no_alloc" true (msg_contains "no_alloc" msg)

let test_no_alloc_on_actor_is_parse_error () =
  let msg = parse_error_msg {|mod T do
  @[no_alloc]
  actor Counter do
    state { value : Int }
    init { value: 0 }
    on Inc(n : Int) do { state with value: state.value + n } end
  end
end|} in
  Alcotest.(check bool) "mentions actors" true (msg_contains "actor" msg)

let tests = [
  Alcotest.test_case "attribute forms parse"          `Quick test_attr_forms_parse;
  Alcotest.test_case "form_of_attrs"                  `Quick test_form_of_attrs;
  Alcotest.test_case "collect qualifies nested names" `Quick test_collect_qualifies_nested;
  Alcotest.test_case "bad payload is a parse error"   `Quick test_bad_payload_is_parse_error;
  Alcotest.test_case "no_alloc on actor is rejected"  `Quick test_no_alloc_on_actor_is_parse_error;
]

(* ── Task 5: classifier + transitive set on hand-built TIR ─────────────── *)
module T = March_tir.Tir
let v n ty = { T.v_name = n; v_ty = ty; v_lin = T.Unr }
let fn name body = { T.fn_name = name; fn_params = []; fn_ret_ty = T.TInt;
                     fn_body = body; fn_kind = T.FnNormal }
let modl fns = { T.tm_name = "M"; tm_fns = fns;
                 tm_types = [T.TDVariant ("Box", [("Box", [T.TInt])])];
                 tm_externs = []; tm_exports = []; tm_tests = []; tm_io_fns = [] }
let call f = T.EApp (v f T.TInt, [])
let lit n = T.ALit (March_ast.Ast.LitInt n)
let decl ?form n = { AC.d_name = n; d_form = form;
                     d_name_span = March_ast.Ast.dummy_span;
                     d_decl_span = March_ast.Ast.dummy_span;
                     d_cap = None; d_alt_name = None }

let test_builtin_table_total_and_conservative () =
  Alcotest.(check bool) "+ does not allocate" false (AC.builtin_allocates "+");
  Alcotest.(check bool) "++ allocates" true (AC.builtin_allocates "++");
  Alcotest.(check bool) "int_to_string allocates" true (AC.builtin_allocates "int_to_string");
  Alcotest.(check bool) "specialized name is stripped" false (AC.builtin_allocates "+$Int");
  Alcotest.(check bool) "unknown name allocates" true
    (AC.builtin_allocates "totally_unknown_builtin");
  List.iter (fun c -> ignore (AC.builtin_allocates (March_tir.Builtin_name.to_string c)))
    March_tir.Builtin_name.all

let test_fixpoint_transitive () =
  let m = modl [ fn "g" (T.EAlloc (T.TCon ("Box", []), [lit 1]));
                 fn "f" (call "g");
                 fn "h" (T.EAtom (lit 0)) ] in
  let set = AC.allocating_fns ~decls:[] m in
  Alcotest.(check bool) "g direct" true (Hashtbl.mem set "g");
  (match Hashtbl.find_opt set "f" with
   | Some (AC.Callee ("g", AC.Ctor "Box")) -> ()
   | _ -> Alcotest.fail "f should be Callee(g, Ctor Box)");
  Alcotest.(check bool) "h clean" false (Hashtbl.mem set "h")

let test_assume_removes_and_unseeds () =
  let m = modl [ fn "wrap" (T.ECallPtr (T.AVar (v "cb" (T.TPtr T.TUnit)), []));
                 fn "user" (call "wrap") ] in
  let set = AC.allocating_fns ~decls:[decl ~form:AC.Assume "wrap"] m in
  Alcotest.(check bool) "assume is clean" false (Hashtbl.mem set "wrap");
  Alcotest.(check bool) "caller of assume is clean" false (Hashtbl.mem set "user");
  let set2 = AC.allocating_fns ~decls:[] m in
  (match Hashtbl.find_opt set2 "wrap" with
   | Some (AC.UnknownClosure "cb") -> ()
   | _ -> Alcotest.fail "ECallPtr without assume must fail")

let test_reuse_and_stack_pass_float_box_fails () =
  let x = v "x" T.TInt in
  let reuse = T.EReuse (T.AVar (v "o" (T.TCon ("Box", []))), T.TCon ("Box", []), [T.AVar x]) in
  let stack = T.EStackAlloc (T.TCon ("Box", []), [T.AVar x]) in
  let m = modl [ fn "r" reuse; fn "s" stack ] in
  let set = AC.allocating_fns ~decls:[] m in
  Alcotest.(check bool) "reuse clean" false (Hashtbl.mem set "r");
  Alcotest.(check bool) "stack clean" false (Hashtbl.mem set "s");
  (* A Float stored into an erased (TVar) payload is boxed even under reuse. *)
  let m2 = { (modl [ fn "fb" (T.EReuse (T.AVar (v "o" (T.TCon ("Some", []))),
                                        T.TCon ("Some", []),
                                        [T.AVar (v "f" T.TFloat)])) ])
             with T.tm_types = [T.TDVariant ("Option", [("None", []); ("Some", [T.TVar "a"])])] } in
  (match Hashtbl.find_opt (AC.allocating_fns ~decls:[] m2) "fb" with
   | Some AC.FloatBox -> ()
   | _ -> Alcotest.fail "Float into TVar payload must be FloatBox")

let test_spec_clone_resolves_to_decl () =
  let m = modl [ fn "wrap$Int" (T.ECallPtr (T.AVar (v "cb" (T.TPtr T.TUnit)), [])) ] in
  let set = AC.allocating_fns ~decls:[decl ~form:AC.Assume "wrap"] m in
  Alcotest.(check bool) "clone inherits assume" false (Hashtbl.mem set "wrap$Int")

(* Two declarations can share a base name.  The lookup used to be
   [List.find_opt] over the list, so the FIRST one decided; the index that
   replaced it (C3c) must keep that rule, at the lookup and in both places
   that read it: [check]'s verdict and the fixpoints' [is_assume]. *)
let test_duplicate_base_first_decl_wins () =
  let first = decl ~form:AC.Hard "f" and second = decl "f" in
  (match AC.decl_of (AC.index_decls [first; second]) "f$Int" with
   | Some d -> Alcotest.(check bool) "lookup: first decl" true (d == first)
   | None -> Alcotest.fail "lookup: f$Int must find a decl");
  (match AC.decl_of (AC.index_decls [second; first]) "f" with
   | Some d -> Alcotest.(check bool) "lookup, swapped: first decl" true (d == second)
   | None -> Alcotest.fail "lookup, swapped: f must find a decl");
  let m = modl [ fn "f$Int" (T.EAlloc (T.TCon ("Box", []), [lit 1])) ] in
  let diags decls =
    let allocating = AC.allocating_fns ~decls m in
    AC.check ~decls ~allocating:(Lazy.from_val allocating) ~opt:true m in
  Alcotest.(check int) "check: Hard first is judged" 1
    (List.length (diags [first; second]));
  Alcotest.(check int) "check: no form first is not" 0
    (List.length (diags [second; first]));
  let assume = decl ~form:AC.Assume "f" in
  Alcotest.(check bool) "fixpoint: Assume first exempts" false
    (Hashtbl.mem (AC.allocating_fns ~decls:[assume; second] m) "f$Int");
  Alcotest.(check bool) "fixpoint: Assume second does not" true
    (Hashtbl.mem (AC.allocating_fns ~decls:[second; assume] m) "f$Int")

let tests = tests @ [
  Alcotest.test_case "duplicate base name: first decl wins"  `Quick test_duplicate_base_first_decl_wins;
  Alcotest.test_case "builtin table total and conservative" `Quick test_builtin_table_total_and_conservative;
  Alcotest.test_case "fixpoint is transitive"                `Quick test_fixpoint_transitive;
  Alcotest.test_case "assume removes and unseeds"            `Quick test_assume_removes_and_unseeds;
  Alcotest.test_case "reuse/stack pass, float box fails"     `Quick test_reuse_and_stack_pass_float_box_fails;
  Alcotest.test_case "spec clone resolves to decl"           `Quick test_spec_clone_resolves_to_decl;
]

(* ── Task 6: end-to-end through `march --compile` ─────────────────────── *)
let compile ?(flags = "") src = Test_cap_ceiling.compile_with ~flags src

(* Keeps the binary, runs it, and also runs the interpreter: compiled parity. *)
let compile_and_run ?(flags = "") src =
  let exe = Test_cap_ceiling.compiler_exe in
  let f = Filename.temp_file "noalloc" ".march" in
  let oc = open_out f in
  output_string oc src;
  close_out oc;
  let bin = Filename.temp_file "noalloc" ".bin" in
  let log = Filename.temp_file "noalloc" ".log" in
  let read p =
    let ic = open_in p in
    let s = really_input_string ic (in_channel_length ic) in
    close_in ic; s
  in
  let rc = Sys.command (Printf.sprintf "%s %s --compile -o %s %s > %s 2>&1"
                          (Filename.quote exe) flags (Filename.quote bin)
                          (Filename.quote f) (Filename.quote log)) in
  let compile_out = read log in
  (* stdout ONLY for the two runs: the interpreter also prints unrelated
     diagnostics (e.g. the tail-recursion warning) on stderr, and folding
     those into the comparison would make parity depend on warning text. *)
  let run_out =
    if rc = 0 then begin
      ignore (Sys.command (Printf.sprintf "%s > %s 2>/dev/null" (Filename.quote bin) (Filename.quote log)));
      read log
    end else "" in
  ignore (Sys.command (Printf.sprintf "%s %s > %s 2>/dev/null"
                         (Filename.quote exe) (Filename.quote f) (Filename.quote log)));
  let interp_out = read log in
  List.iter (fun p -> try Sys.remove p with _ -> ()) [f; bin; log];
  (rc, compile_out, run_out, interp_out)

let accepts name ?(flags = "") src expected_stdout =
  let (rc, out, run_out, interp_out) = compile_and_run ~flags src in
  if rc <> 0 then Alcotest.failf "%s: expected accept, got rc=%d:\n%s" name rc out;
  Alcotest.(check string) (name ^ ": compiled output") expected_stdout run_out;
  Alcotest.(check string) (name ^ ": interpreter parity") expected_stdout interp_out;
  Alcotest.(check bool) (name ^ ": no contract diagnostic") false (contains "no_alloc" out)

let rejects name ?(flags = "") src needle =
  let (rc, out) = compile ~flags src in
  if rc = 0 then Alcotest.failf "%s: expected reject, compiled fine" name;
  if not (contains needle out) then Alcotest.failf "%s: missing %S in:\n%s" name needle out

let live_src = {|mod Main do
needs IO
ptype Box = Box(Int, String)
fn first(b : Box) : Int do
  match b do
    Box(x, _) -> x
  end
end
@[no_alloc]
fn bump_copied(b : Box) : Int do
  match b do
    Box(x, y) ->
      let updated = Box(x + 1, y)
      let old_x = first(b)
      first(updated) + old_x
  end
end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(bump_copied(Box(1, "two"))))) end
end|}

let test_reject_live_scrutinee () =
  rejects "live scrutinee" live_src "`bump_copied` is marked @[no_alloc] but allocates";
  rejects "names ctor" live_src "constructor `Box` is allocated here"

(* The callee must survive inlining or the allocation is honestly DIRECT, not
   transitive (the inliner folds a one-liner into its caller); a recursive
   callee is not inlined.  The callee's FIRST allocation in evaluation order
   is the one named. *)
let trans_src = {|mod Main do
needs IO
fn format_row(xs : List(String)) : String do
  match xs do
    Nil -> ""
    Cons(h, t) -> h ++ format_row(t)
  end
end
@[no_alloc]
fn render(xs : List(String)) : String do format_row(xs) end
fn main() : Unit needs IO do Authority.ignore(println(render(["a", "b"]))) end
end|}

let test_reject_transitive_names_callee () =
  rejects "transitive" trans_src
    "`render` calls `format_row`, which allocates (in `format_row`: string concatenation)"

let concat_src = {|mod Main do
needs IO
@[no_alloc]
fn greet(s : String) : String do "hi " ++ s end
fn main() : Unit needs IO do Authority.ignore(println(greet("x"))) end
end|}

let test_reject_string_concat () = rejects "concat" concat_src "string concatenation"

let callptr_src = {|mod Main do
needs IO
@[no_alloc]
fn process(f : Int -> Int, x : Int) : Int do f(x) end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(process(fn y -> y, 1)))) end
end|}

let test_reject_callptr_without_assume () =
  rejects "callptr" callptr_src
    "`process` is marked @[no_alloc] but calls through an unknown closure";
  rejects "callptr hint" callptr_src "mark `process` @[no_alloc(assume)]"

let replace_first s ~sub ~by =
  let n = String.length s and k = String.length sub in
  let rec go i = if i + k > n then s
    else if String.sub s i k = sub then String.sub s 0 i ^ by ^ String.sub s (i + k) (n - i - k)
    else go (i + 1) in
  go 0

let warn_src = replace_first live_src ~sub:"@[no_alloc]" ~by:"@[no_alloc(warn)]"

let test_warn_form_exit_zero () =
  let (rc, out) = compile warn_src in
  Alcotest.(check int) "rc 0" 0 rc;
  Alcotest.(check bool) "warning printed" true
    (contains "-- WARNING: CONTRACT " out && contains "is marked @[no_alloc] but allocates" out)

let test_no_opt_downgrades () =
  let (rc, out) = compile ~flags:"--no-opt" live_src in
  Alcotest.(check int) "rc 0 under --no-opt" 0 rc;
  Alcotest.(check bool) "names the flag" true
    (contains "(TIR optimisation was skipped by --no-opt; the normal build may pass.)" out)

let test_opt_level_does_not_change_verdict () =
  let (rc0, _) = compile ~flags:"--opt 0" live_src in
  let (rc2, _) = compile ~flags:"--opt 2" live_src in
  Alcotest.(check bool) "both reject" true (rc0 <> 0 && rc2 <> 0)

(* Runs [exe args file] on [src] in a temp file; (rc, stdout+stderr). *)
let run_cli ?(stdout_only = false) ~args src =
  let exe = Test_cap_ceiling.compiler_exe in
  let f = Filename.temp_file "noalloc" ".march" in
  let oc = open_out f in output_string oc src; close_out oc;
  let log = Filename.temp_file "noalloc" ".log" in
  let rc = Sys.command (Printf.sprintf "%s %s %s > %s %s"
                          (Filename.quote exe) args (Filename.quote f) (Filename.quote log)
                          (if stdout_only then "2>/dev/null" else "2>&1")) in
  let ic = open_in log in
  let out = really_input_string ic (in_channel_length ic) in
  close_in ic;
  List.iter (fun p -> try Sys.remove p with _ -> ()) [f; log];
  (rc, out)

let check_cli src = run_cli ~args:"--check" src

let count_substring needle hay =
  let n = String.length hay and k = String.length needle in
  let rec go i acc =
    if i + k > n then acc
    else if String.sub hay i k = needle then go (i + k) (acc + 1)
    else go (i + 1) acc in
  go 0 0

(* The interpreter never lowers, so it cannot judge the contract: it says so
   once and runs the program. *)
let test_interpreter_hints_and_runs () =
  let (_, _, _, interp_out) = compile_and_run live_src in
  Alcotest.(check string) "interpreted runs" "3\n" interp_out;
  let (rc, out) = run_cli ~args:"" live_src in
  Alcotest.(check int) "interpreter rc" 0 rc;
  Alcotest.(check int) "one no_alloc_unchecked hint" 1
    (count_substring "not when interpreting" out)

(* --check lowers on demand and gives the build's verdict (it used to be
   silent here). *)
let test_check_judges_attribute () =
  let (rc, out) = check_cli live_src in
  Alcotest.(check int) "--check rc" 1 rc;
  Alcotest.(check bool) "names the contract" true
    (contains "`bump_copied` is marked @[no_alloc] but allocates" out)

(* A program that mentions neither form pays nothing and prints nothing. *)
let test_check_without_contracts_is_silent () =
  let src = replace_first live_src ~sub:"@[no_alloc]" ~by:"" in
  let (rc, out) = check_cli src in
  Alcotest.(check int) "--check rc" 0 rc;
  Alcotest.(check bool) "silent" false (contains "no_alloc" out)

let e2e_tests = [
  Alcotest.test_case "reject: live scrutinee ctor"          `Quick test_reject_live_scrutinee;
  Alcotest.test_case "reject: transitive names callee"      `Quick test_reject_transitive_names_callee;
  Alcotest.test_case "reject: string concatenation"         `Quick test_reject_string_concat;
  Alcotest.test_case "reject: ECallPtr without assume"      `Quick test_reject_callptr_without_assume;
  Alcotest.test_case "warn form exits 0"                    `Quick test_warn_form_exit_zero;
  Alcotest.test_case "--no-opt downgrades to a warning"     `Quick test_no_opt_downgrades;
  Alcotest.test_case "--opt N does not change the verdict"  `Quick test_opt_level_does_not_change_verdict;
  Alcotest.test_case "interpreter hints once and runs"      `Quick test_interpreter_hints_and_runs;
  Alcotest.test_case "--check judges the attribute"         `Quick test_check_judges_attribute;
  Alcotest.test_case "--check without contracts is silent"  `Quick test_check_without_contracts_is_silent;
]
let tests = tests @ e2e_tests

(* Accept cases.  Each also runs the binary and compares with the
   interpreter (compiled-parity convention).  The TIR shape each one relies
   on was confirmed by hand with MARCH_DUMP_TXT=tir-native-map-inline:
   `reuse` for the tree/accumulator/assume cases, `reuse_hole` for the TRMC
   case (TRMC always runs), and no bare `alloc` in the annotated function. *)
let tree_src = {|mod Main do
needs IO
ptype Tree = Leaf(Int) | Node(Tree, Tree)
@[no_alloc]
fn inc_leaves(t : Tree) : Tree do
  match t do
    Leaf(n) -> Leaf(n + 1)
    Node(l, r) -> Node(inc_leaves(l), inc_leaves(r))
  end
end
fn sum(t : Tree) : Int do
  match t do
    Leaf(n) -> n
    Node(l, r) -> sum(l) + sum(r)
  end
end
fn main() : Unit needs IO do
  println(int_to_string(sum(inc_leaves(Node(Leaf(1), Leaf(2))))))
  ()
end
end|}

let test_accept_fbip_tree () = accepts "fbip tree" tree_src "5\n"

let acc_src = {|mod Main do
needs IO
@[no_alloc]
fn rev_inc(xs : List(Int), acc : List(Int)) : List(Int) do
  match xs do
    Nil -> acc
    Cons(h, t) -> rev_inc(t, Cons(h + 1, acc))
  end
end
fn main() : Unit needs IO do
  println(int_to_string(List.sum_int(rev_inc([1, 2, 3], Nil))))
  ()
end
end|}

let test_accept_accumulator_reuse () = accepts "accumulator" acc_src "9\n"

(* The base case returns the matched `xs` rather than a fresh `Nil`: a nullary
   constructor of a MIXED variant (unlike an all-nullary enum or a niche
   Option) is a real 16-byte heap cell in today's codegen, so building one
   would be a genuine allocation. *)
let trmc_src = {|mod Main do
needs IO
@[no_alloc]
fn inc_all(xs : List(Int)) : List(Int) do
  match xs do
    Nil -> xs
    Cons(h, t) -> Cons(h + 1, inc_all(t))
  end
end
fn main() : Unit needs IO do
  println(int_to_string(List.sum_int(inc_all([1, 2, 3]))))
  ()
end
end|}

let test_accept_trmc_producer () = accepts "trmc" trmc_src "9\n"

(* There used to be a TRMC note on the no_alloc diagnostic ("this function is
   TRMC-eligible ... something turned it off here"), guarded on TRMC being off
   (specs/progress/2026-09-17-trmc-note-is-reachable.md). TRMC cannot be
   turned off since --no-trmc was removed on 2026-09-22, so the note and its
   guard are gone. [trmc_note_src] is the fixture that proved the note
   reachable: TRMC-eligible (modulo-cons over a list) but still allocating
   the base case's `Nil`, which TRMC does not remove. It now pins that such a
   function gets the ordinary no_alloc rejection with NO TRMC wording. *)
let trmc_note_src = {|mod Main do
needs IO
@[no_alloc]
fn pairs(xs : List(Int)) : List((Int, Int)) do
  match xs do
    Nil -> Nil
    Cons(h, t) -> Cons((h, h), pairs(t))
  end
end
fn main() : Unit needs IO do
  println(int_to_string(List.length(pairs([1, 2, 3]))))
  ()
end
end|}

let test_no_trmc_note () =
  let (rc, out) = compile trmc_src in
  Alcotest.(check int) "rc" 0 rc;
  Alcotest.(check bool) "no TRMC note on an accepted producer" false
    (contains "TRMC-eligible" out);
  (* Non-vacuousness: this fixture DOES fail its contract, so the absence of
     the note is measured on a real no_alloc diagnostic, not an empty log. *)
  let (_, out_alloc) = compile trmc_note_src in
  Alcotest.(check bool) "no_alloc fires on the eligible-but-allocating fixture"
    true (contains "marked @[no_alloc] but allocates" out_alloc);
  Alcotest.(check bool) "and carries no TRMC note" false
    (contains "TRMC-eligible" out_alloc)

(* The flag itself is gone: `--no-trmc` must be an ordinary unknown option,
   not silently accepted. *)
let test_no_trmc_flag_rejected () =
  let (rc, out) = compile ~flags:"--no-trmc" trmc_src in
  Alcotest.(check bool) "--no-trmc exits non-zero" true (rc <> 0);
  Alcotest.(check bool) "as an unknown option" true
    (contains "unknown option '--no-trmc'" out)

let scalar_src = {|mod Main do
needs IO
type Mode = Fast | Slow
ptype P = P(Int, Int)
@[no_alloc]
fn score(m : Mode, p : P) : Int do
  match p do
    P(x, y) -> match m do
      Fast -> x * 2 + y
      Slow -> x + y
    end
  end
end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(score(Fast, P(3, 4))))) end
end|}

let test_accept_scalars_and_nullary_ctors () = accepts "scalars" scalar_src "10\n"

let assume_src = {|mod Main do
needs IO
@[no_alloc(assume)]
fn apply_twice(f : Int -> Int, x : Int) : Int do f(f(x)) end
@[no_alloc]
fn use_it(x : Int) : Int do apply_twice(fn y -> y + 1, x) end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(use_it(1)))) end
end|}

let test_accept_assume_and_its_caller () = accepts "assume" assume_src "3\n"

let intbox_src = {|mod Main do
needs IO
@[no_alloc]
fn bump(o : Option(Int)) : Option(Int) do
  match o do
    Some(x) -> Some(x + 1)
    None -> None
  end
end
fn main() : Unit needs IO do
  match bump(Some(2)) do
    Some(v) -> Authority.ignore(println(int_to_string(v)))
    None -> Authority.ignore(println("none"))
  end
end
end|}

let test_accept_int_option () = accepts "int option" intbox_src "3\n"

(* The Float sibling of [intbox_src]: identical shape, so the only thing that
   can change the verdict is the Float crossing an erased (TVar) payload. *)
let floatbox_src = {|mod Main do
needs IO
@[no_alloc]
fn bump(o : Option(Float)) : Option(Float) do
  match o do
    Some(x) -> Some(x +. 1.0)
    None -> None
  end
end
fn main() : Unit needs IO do
  match bump(Some(1.5)) do
    Some(v) -> Authority.ignore(println(float_to_string(v)))
    None -> Authority.ignore(println("none"))
  end
end
end|}

let test_reject_float_box () = rejects "float box" floatbox_src "a Float is boxed here"

(* ── Unboxed small scalar aggregates (Repr.Unboxed) ───────────────────────

   The motivating case for the representation: `forward` builds a Vec3 from
   three scalars, so there is no dying cell for FBIP to reuse and no caller
   whose frame it could be promoted into — under the boxed representation it
   is an unconditional march_alloc(40) and the contract cannot hold.  As an
   inline aggregate it is three doubles in registers and the contract does
   hold, transitively through a caller that only reads it back. *)
let unboxed_agg_src = {|mod Main do
needs IO
type Vec3 = Vec3(Float, Float, Float)
@[no_alloc]
fn forward(yaw : Float, pitch : Float) : Vec3 do
  let cp = Math.cos(pitch)
  Vec3(0.0 -. Math.sin(yaw) *. cp, Math.sin(pitch), 0.0 -. Math.cos(yaw) *. cp)
end
@[no_alloc]
fn dot(a : Vec3, b : Vec3) : Float do
  match a do
    Vec3(ax, ay, az) ->
      match b do
        Vec3(bx, b2, bz) -> ax *. bx +. ay *. b2 +. az *. bz
      end
  end
end
@[no_alloc]
fn energy(yaw : Float) : Float do
  let v = forward(yaw, 0.25)
  dot(v, v)
end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(float_round(energy(0.0) *. 1000.0)))) end
end|}

let test_accept_unboxed_aggregate () =
  accepts "unboxed aggregate" unboxed_agg_src "1000\n"

(* The RED control, and the exact diagnostic the representation removes.
   MARCH_NO_UNBOX=1 restores the pre-Milestone-3 representation, so the same
   program must fail with the boxed verdict — without this the accept above
   could pass for any reason at all.

   The source carries a distinguishing comment: the content-addressed artifact
   cache keys on source + compiler, and the accept run just compiled the same
   text, so an identical string would be answered from the cache and the
   control would be vacuous. *)
let unboxed_agg_boxed_src =
  "-- RED control: compiled with MARCH_NO_UNBOX=1\n" ^ unboxed_agg_src

let compile_env ~env src =
  let exe = Test_cap_ceiling.compiler_exe in
  let f = Filename.temp_file "noalloc_env" ".march" in
  let oc = open_out f in output_string oc src; close_out oc;
  let bin = Filename.temp_file "noalloc_env" ".bin" in
  let log = Filename.temp_file "noalloc_env" ".log" in
  let rc = Sys.command (Printf.sprintf "%s %s --compile -o %s %s > %s 2>&1"
                          env (Filename.quote exe) (Filename.quote bin)
                          (Filename.quote f) (Filename.quote log)) in
  let ic = open_in log in
  let out = really_input_string ic (in_channel_length ic) in
  close_in ic;
  List.iter (fun p -> try Sys.remove p with _ -> ()) [f; bin; log];
  (rc, out)

let test_reject_unboxed_aggregate_when_boxed () =
  let (rc, out) = compile_env ~env:"MARCH_NO_UNBOX=1" unboxed_agg_boxed_src in
  if rc = 0 then
    Alcotest.failf
      "RED control: with the boxed representation `forward` must fail its \
       contract, but the compile succeeded:\n%s" out;
  if not (contains "constructor `Vec3` is allocated here" out) then
    Alcotest.failf "RED control: missing the boxed verdict in:\n%s" out

let accept_tests = [
  Alcotest.test_case "accept: unboxed scalar aggregate"   `Quick test_accept_unboxed_aggregate;
  Alcotest.test_case "RED control: boxed Vec3 is rejected" `Quick test_reject_unboxed_aggregate_when_boxed;
  Alcotest.test_case "accept: FBIP tree transform"        `Quick test_accept_fbip_tree;
  Alcotest.test_case "accept: accumulator reuses Cons"    `Quick test_accept_accumulator_reuse;
  Alcotest.test_case "accept: TRMC producer"              `Quick test_accept_trmc_producer;
  Alcotest.test_case "no TRMC note on no_alloc"           `Quick test_no_trmc_note;
  Alcotest.test_case "--no-trmc is an unknown option"     `Quick test_no_trmc_flag_rejected;
  Alcotest.test_case "accept: scalars and nullary ctors"  `Quick test_accept_scalars_and_nullary_ctors;
  Alcotest.test_case "accept: assume and its caller"      `Quick test_accept_assume_and_its_caller;
  Alcotest.test_case "accept: Option(Int) reuse"          `Quick test_accept_int_option;
  Alcotest.test_case "reject: boxed Float in Option"      `Quick test_reject_float_box;
]
let tests = tests @ accept_tests

(* ── @[no_alloc(transient)] ───────────────────────────────────────────────

   "Allocates nothing that SURVIVES the call."  The property a frame loop
   actually has and the base contract cannot state: a dozen cells allocated
   and freed within the same frame is a net live-object delta of zero, but
   every one of them is an allocation. *)

let transient_accept_src = {|mod Main do
needs IO
ptype Box = Box(Int, String)
@[no_alloc(transient)]
fn label_len(i : Int) : Int do
  let b = Box(i, "n=" ++ int_to_string(i))
  match b do
    Box(_, s) -> String.byte_size(s)
  end
end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(label_len(42)))) end
end|}

let test_transient_accept_dead_allocation () =
  accepts "transient" transient_accept_src "4\n"

(* Whatever a function RETURNS outlives the call by definition. *)
let transient_returns_src = {|mod Main do
needs IO
ptype Box = Box(Int, String)
@[no_alloc(transient)]
fn make(i : Int) : Box do Box(i, "x") end
fn main() : Unit needs IO do
  match make(1) do Box(n, _) -> Authority.ignore(println(int_to_string(n))) end
end
end|}

let test_transient_reject_returned () =
  rejects "transient returns" transient_returns_src
    "`make` is marked @[no_alloc(transient)] but retains an allocation";
  rejects "transient names what" transient_returns_src
    "it returns a freshly allocated `Box`"

(* A callee that allocates freely and hands the value back, whose result the
   annotated function DROPS, is exactly what the form exists to allow — and is
   what the base contract rejects. *)
let transient_callee_src = {|mod Main do
needs IO
fn describe(i : Int) : String do "n=" ++ int_to_string(i) end
@[no_alloc(transient)]
fn width(i : Int) : Int do String.byte_size(describe(i)) end
@[no_alloc]
fn width_hard(i : Int) : Int do String.byte_size(describe(i)) end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(width(42)))) end
end|}

let test_transient_accepts_what_no_alloc_rejects () =
  (* The SAME body under the two forms: the base contract rejects it (a string
     really is allocated), the transient one accepts it (the string is gone by
     the time `width` returns).  Asserting both against one source is what
     makes this a contrast rather than two unrelated facts. *)
  let (rc, out) = compile transient_callee_src in
  if rc = 0 then
    Alcotest.failf "expected the @[no_alloc] half to fail:\n%s" out;
  if not (contains "`width_hard` is marked @[no_alloc] but allocates" out) then
    Alcotest.failf "missing the base-contract failure in:\n%s" out;
  if contains "`width` is marked @[no_alloc(transient)]" out then
    Alcotest.failf "the transient contract should hold for `width`:\n%s" out

(* An extern may keep what it is handed; this pass cannot read it. *)
let transient_extern_src = {|mod Main do
needs IO
needs Ffi
extern "m" : Cap(Ffi) do
  fn stash(s: String): Int = "cf_stash"
end
@[no_alloc(transient)]
fn keep(i : Int) : Int do stash("n=" ++ int_to_string(i)) end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(keep(1)))) end
end|}

let test_transient_reject_extern () =
  rejects "transient extern" transient_extern_src
    "it calls the extern `stash`"

(* Transitivity: a callee that LEAKS propagates; the diagnostic names it. *)
let transient_transitive_src = {|mod Main do
needs IO
needs Ffi
extern "m" : Cap(Ffi) do
  fn stash(s: String): Int = "cf_stash"
end
fn inner(i : Int) : Int do stash("n=" ++ int_to_string(i)) end
@[no_alloc(transient)]
fn outer(i : Int) : Int do inner(i) + 1 end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(outer(1)))) end
end|}

let test_transient_reject_transitive () =
  rejects "transient transitive" transient_transitive_src
    "it calls `inner`, which retains"

(* The typo guard covers the new payload too. *)
let test_transient_bad_payload_is_parse_error () =
  rejects "bad payload" {|mod Main do
needs IO
@[no_alloc(transiant)]
fn f(i : Int) : Int do i end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(f(1)))) end
end|}
    "`@[no_alloc(transient)]`"

let transient_tests = [
  Alcotest.test_case "accept: allocation dead before return" `Quick test_transient_accept_dead_allocation;
  Alcotest.test_case "accept: callee's result is dropped"    `Quick test_transient_accepts_what_no_alloc_rejects;
  Alcotest.test_case "reject: returns what it allocates"     `Quick test_transient_reject_returned;
  Alcotest.test_case "reject: hands a value to an extern"    `Quick test_transient_reject_extern;
  Alcotest.test_case "reject: transitive, names the callee"  `Quick test_transient_reject_transitive;
  Alcotest.test_case "typo payload is a parse error"         `Quick test_transient_bad_payload_is_parse_error;
]
let tests = tests @ transient_tests

(* ── Task 7: Tagged(_, NoAlloc) / Realtime policies use the same check ─── *)

(* `Tagged(X, T)` is a phantom TYPE with no value constructor, so a
   policy-tagged function is never called; it must still be checked, which
   means the pipeline has to keep it alive past DCE. *)
let policy_reuse_src = {|mod Main do
needs IO
type DSP = DSP
type NoAlloc = NoAlloc
ptype Box = Box(Int, String)
fn bump(_tag : Tagged(DSP, NoAlloc), b : Box) : Box do
  match b do
    Box(x, y) -> Box(x + 1, y)
  end
end
fn main() : Unit needs IO do Authority.ignore(println("ok")) end
end|}

let test_policy_accepts_reused_ctor () =
  let (rc, out) = compile policy_reuse_src in
  if rc <> 0 then
    Alcotest.failf "NoAlloc policy should accept a reused constructor:\n%s" out

let policy_alloc_src = {|mod Main do
needs IO
type DSP = DSP
type NoAlloc = NoAlloc
ptype Box = Box(Int, String)
fn first(b : Box) : Int do
  match b do
    Box(x, _) -> x
  end
end
fn bump(_tag : Tagged(DSP, NoAlloc), b : Box) : Int do
  match b do
    Box(x, y) ->
      let updated = Box(x + 1, y)
      let old_x = first(b)
      first(updated) + old_x
  end
end
fn main() : Unit needs IO do Authority.ignore(println("ok")) end
end|}

let test_policy_still_rejects_plain_alloc () =
  rejects "policy alloc" policy_alloc_src
    "`bump` is specialized to a NoAlloc policy but allocates"

(* A policy-tagged function is never called, so the pre-mono prune
   (lib/tir/dce_pre_mono.ml) must pin it or the audit never sees it. *)
let policy_unreached_src body = Printf.sprintf {|mod Pol do
needs IO.Console
type NoPanic = NoPanic
%s
fn main() : Unit needs IO.Console do Authority.ignore(println("ok")) end
end|} body

let test_policy_rejects_unreached_nopanic () =
  rejects "unreached NoPanic"
    (policy_unreached_src
       "fn risky(_t : Tagged(Int, NoPanic), a : Int, b : Int) : Int do a / b end")
    "`risky` (specialized to a NoPanic policy)"

let policy_tests = [
  Alcotest.test_case "NoPanic policy audits an unreached fn" `Quick test_policy_rejects_unreached_nopanic;
  Alcotest.test_case "NoAlloc policy accepts a reused ctor"  `Quick test_policy_accepts_reused_ctor;
  Alcotest.test_case "NoAlloc policy rejects a real alloc"   `Quick test_policy_still_rejects_plain_alloc;
]
let tests = tests @ policy_tests

(* ── Task 9: --report-contracts (the forge fix --contracts input) ─────── *)

(* `bump` reuses its Box in place (default scope); `add` is verified clean but
   has nothing to protect, so it is out of scope unless a glob names it. *)
let report_src = {|mod Main do
needs IO
ptype Box = Box(Int, String)
fn bump(b : Box) : Box do
  match b do
    Box(x, y) -> Box(x + 1, y)
  end
end
fn add(a : Int, b : Int) : Int do a + b end
fn main() : Unit needs IO do
  match bump(Box(1, "two")) do
    Box(x, _) -> Authority.ignore(println(int_to_string(x + add(1, 2))))
  end
end
end|}

let insert_lines out =
  List.filter (fun l -> contains "\"kind\":\"insert\"" l)
    (String.split_on_char '\n' out)

(* --report-contracts writes its NDJSON to stdout; compile_with captures both
   streams, which is what we want here. *)
let test_report_contracts_emits_one_insert () =
  let (rc, out) = compile ~flags:"--report-contracts" report_src in
  Alcotest.(check int) "rc 0" 0 rc;
  let lines = insert_lines out in
  Alcotest.(check int) "exactly one in-scope function" 1 (List.length lines);
  let l = List.hd lines in
  Alcotest.(check bool) "names bump" true (contains "`bump`" l);
  Alcotest.(check bool) "inserts the hard form" true (contains "@[no_alloc]" l);
  Alcotest.(check bool) "on the line before the declaration" true
    (contains "\"after_line\":3" l)

let test_report_contracts_glob_widens_scope () =
  let (_, out) = compile ~flags:"--report-contracts --contract-scope add" report_src in
  Alcotest.(check bool) "add is now in scope" true
    (List.exists (fun l -> contains "`add`" l) (insert_lines out))

let test_report_contracts_skips_annotated () =
  let annotated = replace_first report_src ~sub:"fn bump" ~by:"@[no_alloc]\nfn bump" in
  let (_, out) = compile ~flags:"--report-contracts" annotated in
  Alcotest.(check int) "nothing to insert" 0 (List.length (insert_lines out))

let test_report_contracts_skips_allocating () =
  let (_, out) = compile ~flags:"--report-contracts" live_src in
  Alcotest.(check bool) "bump_copied allocates, so no fix" false
    (List.exists (fun l -> contains "`bump_copied`" l) (insert_lines out))

(* The generation half prefers the STRONGEST form that holds: `@[no_alloc]`
   for a function that allocates nothing, `@[no_alloc(transient)]` for one
   that allocates but retains nothing.  Both functions below are in scope via
   the glob; only the verdict differs. *)
let report_transient_src = {|mod Main do
needs IO
fn describe(i : Int) : String do "n=" ++ int_to_string(i) end
fn width(i : Int) : Int do String.byte_size(describe(i)) end
fn twice(i : Int) : Int do i + i end
fn main() : Unit needs IO do Authority.ignore(println(int_to_string(width(1) + twice(2)))) end
end|}

let test_report_contracts_prefers_strongest_form () =
  let (rc, out) = compile ~flags:"--report-contracts --contract-scope width,twice"
      report_transient_src in
  Alcotest.(check int) "rc 0" 0 rc;
  let lines = insert_lines out in
  let line_for name = List.find_opt (fun l -> contains (Printf.sprintf "`%s`" name) l) lines in
  (match line_for "twice" with
   | None -> Alcotest.fail "`twice` allocates nothing; expected a hard-form insert"
   | Some l ->
     Alcotest.(check bool) "twice gets the hard form" true (contains "@[no_alloc]" l);
     Alcotest.(check bool) "and not the transient one" false
       (contains "no_alloc(transient)" l));
  (match line_for "width" with
   | None -> Alcotest.fail "`width` retains nothing; expected a transient insert"
   | Some l ->
     Alcotest.(check bool) "width gets the transient form" true
       (contains "@[no_alloc(transient)]" l))

let report_tests = [
  Alcotest.test_case "--report-contracts emits one insert" `Quick test_report_contracts_emits_one_insert;
  Alcotest.test_case "prefers the strongest form that holds" `Quick test_report_contracts_prefers_strongest_form;
  Alcotest.test_case "--contract-scope glob widens scope"  `Quick test_report_contracts_glob_widens_scope;
  Alcotest.test_case "already-annotated functions skipped" `Quick test_report_contracts_skips_annotated;
  Alcotest.test_case "allocating functions skipped"        `Quick test_report_contracts_skips_allocating;
]
let tests = tests @ report_tests

(* ── `cap no_alloc`: a module-wide hard contract ──────────────────────────
   specs/2026-09-15-refinement-remaining-designs.md §C.  The cap used to be a
   syntactic AST walk (lib/refinecheck/no_alloc.ml, deleted) with different
   answers; every case here is judged by the same TIR contract as
   @[no_alloc], under --compile and --check alike. *)

let test_collect_cap_marks_module () =
  let m = parse_and_desugar {|mod T do
  fn outside(x : Int) : Int do x end
  mod Dsp do
    cap no_alloc
    fn f(x : Int) : Int do x end
    @[no_alloc(warn)]
    fn g(x : Int) : Int do x end
    mod Inner do
      fn h(x : Int) : Int do x end
    end
  end
end|} in
  let ds = AC.collect m in
  let find n = match List.find_opt (fun d -> d.AC.d_name = n) ds with
    | Some d -> d | None -> Alcotest.failf "%s not collected" n in
  let f = find "Dsp.f" and g = find "Dsp.g" and h = find "Dsp.Inner.h"
  and o = find "outside" in
  Alcotest.(check bool) "f is Hard from the cap" true
    (f.AC.d_form = Some AC.Hard && f.AC.d_cap = Some "Dsp");
  Alcotest.(check bool) "explicit warn wins" true
    (g.AC.d_form = Some AC.Warn && g.AC.d_cap = None);
  Alcotest.(check bool) "nested module inherits" true
    (h.AC.d_form = Some AC.Hard && h.AC.d_cap = Some "Dsp");
  Alcotest.(check bool) "outside the module is untouched" true (o.AC.d_form = None)

let cap_src body = Printf.sprintf {|mod Main do
needs IO
%s
end|} body

(* NEW with the unification: the syntactic walk never looked at callees. *)
let cap_callee_src = cap_src {|fn format_row(xs : List(String)) : String do
  match xs do
    Nil -> ""
    Cons(h, t) -> h ++ format_row(t)
  end
end
mod Render do
  cap no_alloc
  fn render(xs : List(String)) : String do format_row(xs) end
end
fn main() : Unit needs IO do Authority.ignore(println(Render.render(["a", "b"]))) end|}

let test_cap_rejects_allocating_callee () =
  let needle = "`Render.render` is in `cap no_alloc` module `Render` but allocates" in
  rejects "cap callee" cap_callee_src needle;
  rejects "cap callee names it" cap_callee_src "calls `format_row`, which allocates";
  let (rc, out) = check_cli cap_callee_src in
  Alcotest.(check int) "--check rejects too" 1 rc;
  Alcotest.(check bool) "--check names the cap" true (contains needle out)

(* NEW with the unification: the syntactic walk rejected every constructor
   application, including one Perceus reuses in place. *)
(* Constructor names deliberately unlike any stdlib type's: a nested-module
   `Tree.Leaf` pattern matched from outside the module miscompiles today
   (compiled `panic: non-exhaustive pattern match`, missing `LWWRegister`),
   with or without the cap -- a separate namespace bug, not this contract. *)
let cap_reuse_src = cap_src {|mod Tree do
  cap no_alloc
  type Shape = Tip(Int) | Fork(Shape, Shape)
  fn inc_leaves(t : Shape) : Shape do
    match t do
      Tip(n) -> Tip(n + 1)
      Fork(l, r) -> Fork(inc_leaves(l), inc_leaves(r))
    end
  end
end
fn sum(t : Tree.Shape) : Int do
  match t do
    Tree.Tip(n) -> n
    Tree.Fork(l, r) -> sum(l) + sum(r)
  end
end
fn main() : Unit needs IO do
  println(int_to_string(sum(Tree.inc_leaves(Tree.Fork(Tree.Tip(1), Tree.Tip(2))))))
  ()
end|}

let test_cap_accepts_reused_ctor () =
  accepts "cap reuse" cap_reuse_src "5\n";
  let (rc, out) = check_cli cap_reuse_src in
  if rc <> 0 then Alcotest.failf "--check should accept:\n%s" out

let cap_tuple_src = cap_src {|mod Pair do
  cap no_alloc
  fn make_pair(a : Int, b : Int) : (Int, Int) do (a, b) end
end
fn main() : Unit needs IO do
  let (a, b) = Pair.make_pair(1, 2)
  println(int_to_string(a + b))
  ()
end|}

let test_cap_rejects_tuple () =
  let needle = "`Pair.make_pair` is in `cap no_alloc` module `Pair` but allocates" in
  rejects "cap tuple" cap_tuple_src needle;
  rejects "cap tuple reason" cap_tuple_src "a tuple is allocated here";
  let (rc, out) = check_cli cap_tuple_src in
  Alcotest.(check int) "--check rejects" 1 rc;
  Alcotest.(check bool) "--check message" true (contains needle out)

let cap_arith_src = cap_src {|mod Math do
  cap no_alloc
  fn max3(a : Int, b : Int, c : Int) : Int do
    if a > b do
      if a > c do a else c end
    else
      if b > c do b else c end
    end
  end
  fn abs_diff(a : Int, b : Int) : Int do
    let d = a - b
    if d > 0 do d else 0 - d end
  end
end
fn main() : Unit needs IO do
  println(int_to_string(Math.max3(1, 7, 3) + Math.abs_diff(2, 5)))
  ()
end|}

let test_cap_accepts_arithmetic () =
  accepts "cap arithmetic" cap_arith_src "10\n";
  let (rc, out) = check_cli cap_arith_src in
  if rc <> 0 then Alcotest.failf "--check should accept:\n%s" out

(* Nested modules and impl methods are covered (the walk saw neither). *)
let cap_nested_src = cap_src {|interface Mix(a) do
  fn mix: a -> Int
end
mod Dsp do
  cap no_alloc
  type Sample = Sample(Int)
  impl Mix(Sample) do
    fn mix(s) do
      match s do
        Sample(x) ->
          let (a, b) = pick((x, x + 1))
          a + b
      end
    end
  end
  pfn pick(p : (Int, Int)) : (Int, Int) do p end
  mod Inner do
    fn spread(x : Int) : (Int, Int) do (x, x + 1) end
  end
end
fn main() : Unit needs IO do
  let (a, _) = Dsp.Inner.spread(1)
  println(int_to_string(mix(Dsp.Sample(a))))
  ()
end|}

let test_cap_covers_nested_module_and_impl () =
  rejects "cap nested module" cap_nested_src
    "`Dsp.Inner.spread` is in `cap no_alloc` module `Dsp` but allocates";
  rejects "cap impl method" cap_nested_src
    "`impl Mix(Sample).mix` is in `cap no_alloc` module `Dsp` but allocates"

(* An explicit per-function form inside the module wins: the helper opts out
   visibly, as a warning, and the build succeeds. *)
let cap_warn_src = replace_first cap_tuple_src
    ~sub:"  fn make_pair" ~by:"  @[no_alloc(warn)]\n  fn make_pair"

let test_cap_explicit_warn_opts_out () =
  let (rc, out) = compile cap_warn_src in
  if rc <> 0 then Alcotest.failf "warn opt-out should build:\n%s" out;
  Alcotest.(check bool) "warning, not error" true
    (contains "-- WARNING: CONTRACT " out
     && contains "`Pair.make_pair` is marked @[no_alloc] but allocates" out
     && not (contains "-- CONTRACT " out))

let test_cap_interpreter_hints_once () =
  let (rc, out) = run_cli ~args:"" cap_tuple_src in
  Alcotest.(check int) "interpreter runs the program" 0 rc;
  Alcotest.(check bool) "program output" true (contains "3" out);
  Alcotest.(check int) "exactly one hint" 1 (count_substring "not when interpreting" out)

(* `march check` (the subcommand) judges it too.  It wraps each checked file
   in a module named after the file's own, so names come out qualified by it. *)
let test_march_check_subcommand_judges_cap () =
  let (rc, out) = run_cli ~args:"check" cap_tuple_src in
  Alcotest.(check int) "march check rc" 1 rc;
  Alcotest.(check bool) "names the cap" true
    (contains "is in `cap no_alloc` module `Main.Pair` but allocates" out)

(* A program the compiled backend cannot lower (the interpreter-only
   supervisor DSL) is not rejected by --check: its contract is reported as
   unchecked. *)
let unlowerable_src = {|mod WorkerDsl do
  needs IO.Console
  actor Counter do
    state { n : Int }
    init  { n: 0 }
    on Inc() do { n: state.n + 1 } end
  end
  @[no_alloc]
  fn add(a : Int, b : Int) : Int do a + b end
  fn main() needs IO.Console do
    let _spec = worker(Counter)
    println(int_to_string(add(1, 2)))
    ()
  end
end|}

let test_check_unlowerable_warns_unchecked () =
  let (rc, out) = check_cli unlowerable_src in
  Alcotest.(check int) "--check accepts" 0 rc;
  Alcotest.(check bool) "unchecked warning" true
    (contains "-- WARNING: CONTRACT " out
     && contains "`add` is under @[no_alloc], but its allocation contract was not checked" out)

let cap_tests = [
  Alcotest.test_case "collect: cap marks the module"         `Quick test_collect_cap_marks_module;
  Alcotest.test_case "cap: allocating callee rejected"       `Quick test_cap_rejects_allocating_callee;
  Alcotest.test_case "cap: reused constructor accepted"      `Quick test_cap_accepts_reused_ctor;
  Alcotest.test_case "cap: tuple rejected"                   `Quick test_cap_rejects_tuple;
  Alcotest.test_case "cap: arithmetic accepted"              `Quick test_cap_accepts_arithmetic;
  Alcotest.test_case "cap: nested module and impl covered"   `Quick test_cap_covers_nested_module_and_impl;
  Alcotest.test_case "cap: explicit warn opts out"           `Quick test_cap_explicit_warn_opts_out;
  Alcotest.test_case "cap: interpreter hints once"           `Quick test_cap_interpreter_hints_once;
  Alcotest.test_case "cap: march check judges it"            `Quick test_march_check_subcommand_judges_cap;
  Alcotest.test_case "--check: unlowerable is unchecked"     `Quick test_check_unlowerable_warns_unchecked;
]
let tests = tests @ cap_tests

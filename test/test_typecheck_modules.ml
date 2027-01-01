(* The store of typechecked project modules
   (specs/features/typecheck-module-store.md; lib/typecheck/typecheck_modstore.ml,
   lib/typecheck/typecheck_journal.ml, [Typecheck.check_decls_stored],
   lib/cas/tc_module_store.ml, bin/stage_typecheck.ml).

   Every test drives the real compiler, under a private HOME, on a program with
   one dependency (the store works on top of the dependency layer) and nine
   modules of its own, which declare what a real project might not: an actor,
   an interface and its impl, a recursive type, an always-linear type, a
   deprecated function, refinements, a lemma and a `cap no_panic` module.

   What is pinned:
   - after every step of a sequence of edits, each build reading what the one
     before it wrote, the check that reuses stored modules and a full check
     agree on everything a later stage can read (the verify mode), and the
     LLVM IR is the same byte for byte;
   - an edit rechecks the modules it should and no others, so the comparison is
     not of two full checks;
   - each part of a module's interface, and of what its check read, is needed:
     with the part left out a stale result is used and the verify mode says so;
   - a missing, cut off, altered or foreign file means the module is checked;
   - two builds at once both succeed;
   - only the builds it has been compared on use it. *)

module L = Test_typecheck_layer

let failf = L.failf
let contains = L.contains

let dep_src = {|mod Dep do
  fn inc(n : Int) : Int do n + 1 end
  fn keep(x) do x end
end
|}

let base_src = {|-- What the other modules use.
mod Base do
  needs IO.Console
  needs IO.Clock

  let limit = 3

  fn plain(x) do x + 1 end

  fn pair(a, b) do (a, b) end

  fn gone() : Int do 1 end

  fn quiet(n : Int) : Int do n + limit end

  fn now() : Int do
    match DateTime.now() do
      Ok(_) -> 1
      Err(_) -> 0
    end
  end

  fn loud(n : Int) : Unit do
    println(int_to_string(n))
    ()
  end

  fn apply2(f, a, b) do f(a, b) end

  @[deprecated("use `plain`")]
  fn old(x : Int) : Int do x end

  pfn hidden(x) do x end

  fn checked(n : Int) : Result(Unit, CapError) do IO.write(int_to_string(n)) end

  mod Inner do
    fn deep(x) do [x] end
  end
end
|}

let shapes_src = {|mod Shapes do
  needs IO.Console

  type Shape = Circle(Int) | Square(Int)
  type Point = { px : Int, py : Int }
  type Tree = Leaf | Node(Tree, Int, Tree)

  interface Area(a) do
    fn area : a -> Int
  end

  interface Act(a) do
    fn act : a -> Result(Unit, CapError)
  end

  impl Area(Shape) do
    fn area(s) do
      match s do
        Circle(r) -> 3 * r * r
        Square(w) -> w * w
      end
    end
  end

  impl Act(Shape) do
    fn act(_) do IO.write("act") end
  end

  fn moved(p : Point, d : Int) : Point do { p with px: p.px + d } end

  fn size(t : Tree) : Int do
    match t do
      Leaf -> 0
      Node(l, _, r) -> size(l) + 1 + size(r)
    end
  end
end
|}

let linear_src = {|mod LinearPart do
  always_linear type Ticket = Ticket(Int)
  fn open_ticket(n : Int) : Ticket do Ticket(n) end
  fn close_ticket(t : Ticket) : Int do match t do Ticket(n) -> n end end
end
|}

let counter_src = {|mod CounterPart do
  actor Counter do
    state { value : Int }
    init { value: 0 }
    on Get(reply_to : Reply(Int)) do
      Actor.reply(reply_to, state.value)
      state
    end
    on Add(n : Int) do
      { state with value: state.value + n }
    end
  end
end
|}

let laws_src = {|mod Laws do
  fn clamp(n : Int) : {Int | _ >= 0} do if n < 0 do 0 else n end end

  fn half(n : {Int | _ >= 0}) : Int do n / 2 end

  fn twice(n : Int) : Int do n + n end

  @[lemma]
  fn twice_is_double(n : Int) : {Unit | twice(n) == 2 * n} do () end
end
|}

let user_src = {|-- Uses everything; only the entry uses it.
mod User do
  needs IO.Console
  import Base

  fn numbers() : Int do
    Base.plain(1) + Base.gone() + Base.quiet(2) + Base.old(4) + Dep.inc(1)
  end

  fn shapes() : Int do
    Shapes.area(Shapes.Circle(2)) + Shapes.size(Shapes.Node(Shapes.Leaf, 1, Shapes.Leaf))
  end

  fn point() do Shapes.moved({ px: 1, py: 2 }, 3) end

  fn side(s : Shapes.Shape) : Int do
    match s do
      Shapes.Circle(r) -> r
      Shapes.Square(w) -> w
    end
  end

  fn swapped() do Base.pair("a", Base.Inner.deep(1)) end

  fn applied() : Int do Base.apply2(fn (a, b) -> a + b, 1, 2) end

  fn ticket() : Int do LinearPart.close_ticket(LinearPart.open_ticket(7)) end

  fn lawful(n : Int) : Int do Laws.half(Laws.clamp(n)) + Laws.half(6) end

  fn say() : Unit do loud(numbers()) end

  fn first() : Int do
    Base.checked(3)
    1
  end

  fn acted() : Int do
    act(Shapes.Circle(1))
    1
  end
end
|}

let runner_src = {|mod Runner do
  needs IO.Spawn
  fn run() : Int do
    let c = spawn(CounterPart.Counter)
    let _ = send(c, CounterPart.Add(5))
    match Actor.call(c, CounterPart.Get, 5000) do
      Ok(v) -> v
      Err(_) -> 0
    end
  end
end
|}

let careful_src = {|mod Careful do
  cap no_panic
  fn safe(n : Int) : Int do Base.plain(n) end
end
|}

(* Mentions no other module. *)
let apart_src = {|mod Apart do
  fn one() : Int do 1 end
end
|}

let entry_src = {|mod Entry do
  needs IO.Console
  needs IO.Clock
  needs IO.Spawn

  fn main() : Unit do
    User.say()
    println(int_to_string(User.shapes() + User.applied() + User.ticket() + User.lawful(9) + User.first()))
    println(int_to_string(Runner.run() + Careful.safe(1) + Apart.one() + User.acted()))
    ()
  end
end
|}

let sources =
  [ "deps/dep/dep.march", dep_src; "app/lib/apart.march", apart_src; "app/lib/base.march", base_src;
    "app/lib/shapes.march", shapes_src; "app/lib/linear_part.march", linear_src;
    "app/lib/counter.march", counter_src; "app/lib/laws.march", laws_src;
    "app/lib/user.march", user_src; "app/lib/runner.march", runner_src;
    "app/lib/careful.march", careful_src; "app/entry.march", entry_src ]

let with_project f =
  let dir = Filename.concat (Lazy.force L.suite_root) (Printf.sprintf "m%d" !L.scenario) in
  List.iter (fun (rel, src) ->
      let path = Filename.concat dir rel in
      L.mkdir_p (Filename.dirname path);
      L.write_file path src) sources;
  f dir

let lib_path = "../deps/dep:lib"

(* Every file of the project, the entry first: what `march check` is given. *)
let check_args dir =
  let libs = Array.to_list (Sys.readdir (Filename.concat dir "app/lib")) |> List.sort compare in
  "check" :: "entry.march" :: List.map (fun f -> "lib/" ^ f) libs

(* Run the compiler: exit status, output, and the [tcmodule] lines. *)
let march ?home ?(env = []) ~(modules : string) ~dir args =
  let (rc, out, _) =
    L.march ?home ~lib_path
      ~env:(("MARCH_TYPECHECK_MODULES", modules) :: ("MARCH_TYPECHECK_MODULES_DEBUG", "1") :: env)
      ~dir args in
  let is_note l = String.starts_with ~prefix:"[tcmodule] " l in
  let lines = String.split_on_char '\n' out in
  (rc, String.concat "\n" (List.filter (fun l -> not (is_note l)) lines),
   List.filter_map (fun l ->
       if is_note l then Some (String.sub l 11 (String.length l - 11)) else None) lines)

let named prefix notes =
  List.filter_map (fun l ->
      if not (String.starts_with ~prefix l) then None
      else
        let n = String.length prefix in
        let rest = String.sub l n (String.length l - n) in
        Some (match String.index_opt rest ':' with Some i -> String.sub rest 0 i | None -> rest)) notes
  |> List.sort compare

let checked = named "checked " and reused = named "reused "

(* These are checked on every build: `User` and `Careful` hold what the store
   does not keep (specs/features/typecheck-module-store.md, "What is not
   stored"). *)
let always = [ "Careful"; "User" ]

(* The verify mode: exit 3 when the two checks differ. *)
let verified ~what ?env ~dir args =
  let (rc, out, notes) = march ~modules:"verify" ?env ~dir args in
  if rc = 3 || not (List.exists (fun n -> String.starts_with ~prefix:"verify: identical" n) notes) then
    failf "%s: the reusing check and the full one differ (rc=%d):\n%s\n%s" what rc out
      (String.concat "\n" notes);
  (rc, out, notes)

let edit dir file ~from ~by = L.replace_in (Filename.concat dir ("app/" ^ file)) ~from ~by

(* ── Edit sequences ──────────────────────────────────────────────────── *)

type step = {
  name : string;
  apply : string -> unit;
  only : string list option;   (* the modules to be checked again, beside [always] *)
  ok : bool;                   (* accepted? *)
}

let step ?only ?(ok = true) name apply = { name; apply; only; ok }

let steps : step list = [
  step "nothing" (fun _ -> ()) ~only:[];
  step "a literal" ~only:[ "Base" ] (fun d -> edit d "lib/base.march" ~from:"x + 1" ~by:"x + 2");
  step "undo it" ~only:[] (fun d -> edit d "lib/base.march" ~from:"x + 2" ~by:"x + 1");
  step "a local's name" ~only:[ "Shapes" ] (fun d ->
      edit d "lib/shapes.march" ~from:"Square(w) -> w * w" ~by:"Square(v) -> v * v");
  step "a line above a function that others call and discard" ~only:[ "Base" ] (fun d ->
      edit d "lib/base.march" ~from:"  fn checked" ~by:"  -- a line\n\n  fn checked");
  step "a private function" ~only:[ "Base" ] (fun d ->
      edit d "lib/base.march" ~from:"  pfn hidden" ~by:"  pfn hidden2(y) do (y, y) end\n\n  pfn hidden");
  step "a public function" (fun d ->
      edit d "lib/base.march" ~from:"  fn gone()" ~by:"  fn extra(x) do [x] end\n\n  fn gone()");
  step "a result type, which breaks a caller" ~ok:false (fun d ->
      edit d "lib/base.march" ~from:"fn gone() : Int do 1 end" ~by:"fn gone() : String do \"1\" end");
  step "undo it" (fun d ->
      edit d "lib/base.march" ~from:"fn gone() : String do \"1\" end" ~by:"fn gone() : Int do 1 end");
  step "an inferred type, which breaks a caller" ~ok:false (fun d ->
      edit d "lib/base.march" ~from:"fn plain(x) do x + 1 end" ~by:"fn plain(x) do [x + 1] end");
  step "undo it" (fun d ->
      edit d "lib/base.march" ~from:"fn plain(x) do [x + 1] end" ~by:"fn plain(x) do x + 1 end");
  step "a record field" ~ok:false (fun d ->
      edit d "lib/shapes.march" ~from:"py : Int }" ~by:"py : Int, pz : Int }");
  step "the field where it is made" (fun d ->
      edit d "lib/user.march" ~from:"py: 2 }" ~by:"py: 2, pz: 3 }");
  step "a constructor, which a match lacks" (fun d ->
      edit d "lib/shapes.march" ~from:"| Square(Int)" ~by:"| Square(Int) | Dot";
      edit d "lib/shapes.march" ~from:"        Square(v) -> v * v" ~by:"        Square(v) -> v * v\n        Dot -> 0");
  step "an impl" (fun d ->
      edit d "lib/shapes.march" ~from:"  fn moved" ~by:"  impl Area(Point) do\n    fn area(p) do p.px end\n  end\n\n  fn moved");
  step "a handler's body" ~only:[ "CounterPart" ] (fun d ->
      edit d "lib/counter.march" ~from:"state.value + n }" ~by:"state.value + n + 0 }");
  step "a message" (fun d ->
      edit d "lib/counter.march" ~from:"    on Add(" ~by:"    on Reset() do\n      { state with value: 0 }\n    end\n    on Add(");
  step "a refinement, which breaks a proof in another module" ~ok:false (fun d ->
      edit d "lib/laws.march" ~from:"fn half(n : {Int | _ >= 0})" ~by:"fn half(n : {Int | _ >= 100})");
  step "undo it" (fun d ->
      edit d "lib/laws.march" ~from:"fn half(n : {Int | _ >= 100})" ~by:"fn half(n : {Int | _ >= 0})");
  step "a function a lemma is about" ~ok:false (fun d ->
      edit d "lib/laws.march" ~from:"do n + n end" ~by:"do n + n + 1 end");
  step "undo it" (fun d -> edit d "lib/laws.march" ~from:"do n + n + 1 end" ~by:"do n + n end");
  step "a file added" (fun d ->
      L.write_file (Filename.concat d "app/lib/added.march")
        "mod Added do\n  fn more(n : Int) : Int do Base.quiet(n) end\nend\n";
      edit d "lib/runner.march" ~from:"Ok(v) -> v" ~by:"Ok(v) -> Added.more(v)");
  step "a module renamed" (fun d ->
      edit d "lib/added.march" ~from:"mod Added" ~by:"mod Renamed";
      edit d "lib/runner.march" ~from:"Added.more" ~by:"Renamed.more");
  step "the file deleted" (fun d ->
      Sys.remove (Filename.concat d "app/lib/added.march");
      edit d "lib/runner.march" ~from:"Renamed.more(v)" ~by:"v");
  step "everything back, as a branch switch" (fun d ->
      List.iter (fun (rel, src) -> L.write_file (Filename.concat d rel) src) sources);
]

(* The steps are run in parts, at the same time: part [k] of [n] makes the
   edits of the parts before it in one go, builds, and goes on from there. *)
let run_steps ~dir ~part:(k, n) ~(first : unit -> unit) (each : step -> unit) =
  let size = (List.length steps + n - 1) / n in
  List.iteri (fun i s -> if i < k * size then s.apply dir) steps;
  first ();
  List.iteri (fun i s ->
      if i >= k * size && i < (k + 1) * size then begin s.apply dir; each s end) steps

(* `march check` after every step. *)
let test_sequence_check part () =
  with_project @@ fun dir ->
  run_steps ~dir ~part ~first:(fun () -> ignore (march ~modules:"1" ~dir (check_args dir))) (fun s ->
      let (rc, out, notes) = verified ~what:s.name ~dir (check_args dir) in
      if (rc = 0) <> s.ok then failf "%s: exit status %d\n%s" s.name rc out;
      match s.only with
      | None -> ()
      | Some only ->
        L.chk_strings (s.name ^ ": the modules checked again")
          (List.sort_uniq compare (only @ always)) (checked notes))

let artifacts dir =
  [ Filename.concat dir "app/.march/cas/artifacts-v2"; Filename.concat (L.home ()) ".march/cas/artifacts-v2" ]

(* `march --compile` after every step that is accepted: the same verdict and text, the same
   LLVM IR byte for byte, as a build that checks everything.  (Not the program's
   own bytes: its symbol table holds clang's temporary file names, which have
   the process id, so two builds of anything differ.) *)
let test_sequence_compile part () =
  with_project @@ fun dir ->
  let app = Filename.concat dir "app" in
  let ir_files () =
    List.filter (fun f -> Filename.check_suffix f ".ll") (Array.to_list (Sys.readdir app))
    |> List.sort compare in
  let build modules =
    (* Without the built artifacts, which would answer before the typecheck,
       and the stored objects, which would hide a difference in the IR. *)
    List.iter L.rm_rf (artifacts dir);
    List.iter (fun f -> Sys.remove (Filename.concat app f)) (ir_files ());
    let (rc, out, notes) =
      march ~modules ~env:[ "MARCH_NO_OBJECT_STORE", "1" ] ~dir [ "--compile"; "-o"; "prog"; "entry.march" ] in
    let ir = List.map (fun f ->
        f ^ " " ^ Digest.to_hex (Digest.string (L.read_file (Filename.concat app f)))) (ir_files ()) in
    if rc = 0 && ir = [] then failf "the build left no IR";
    (rc, out, ir, notes) in
  let total = ref 0 and builds = ref 0 in
  run_steps ~dir ~part ~first:(fun () -> ignore (build "1")) (fun s ->
      if s.ok then begin
      incr builds;
      let (rc, out, ir, notes) = build "1" in
      let (rc0, out0, ir0, notes0) = build "0" in
      if notes0 <> [] then failf "%s: a build without the store used it" s.name;
      total := !total + List.length (reused notes);
      L.chk_int (s.name ^ ": exit status") rc0 rc;
      L.chk_string (s.name ^ ": what it prints") out0 out;
      L.chk_strings (s.name ^ ": the IR") ir0 ir;
      if rc <> 0 then failf "%s: exit status %d\n%s" s.name rc out
      end);
  if !total < 2 * !builds then failf "only %d modules were reused in all" !total

(* ── Each part of the key is needed ──────────────────────────────────── *)

(* (part, edit, what a full check then says).  With the part left out of the
   key or the hash, the stale result must be used, and be caught. *)
let needed : (string * (string -> unit) * string) list =
  let b d ~from ~by = edit d "lib/base.march" ~from ~by in
  [ "source", (fun d -> b d ~from:"fn gone() : Int do 1 end" ~by:"fn gone() : Int do \"s\" end"), "error";
    "schemes", (fun d -> b d ~from:"fn plain(x) do x + 1 end" ~by:"fn plain(x) do [x + 1] end"), "error";
    "names", (fun d -> b d ~from:"fn gone()" ~by:"fn gonf()"), "error";
    (* A function with parameters has its arity in both. *)
    "arities,callback_arities", (fun d -> b d ~from:"fn pair(a, b) do (a, b) end" ~by:"fn pair(a) do fn b -> (a, b) end"), "";
    "callback_arities",
    (fun d -> b d ~from:"do f(a, b) end" ~by:"do\n    let g = f(a)\n    g(b)\n  end"), "";
    "caps", (fun d -> b d ~from:"do n + limit end" ~by:"do n + limit + now() end"), "IO.Clock";
    "needs", (fun d -> b d ~from:"  needs IO.Console" ~by:"  needs IO"), "IO";
    "deprecated", (fun d -> b d ~from:"use `plain`" ~by:"use `quiet`"), "use `quiet`";
    "world", (fun d -> edit d "lib/shapes.march" ~from:"| Square(Int)" ~by:"| Square(Int) | Dot"), "Dot";
    "let_names", (fun d ->
        edit d "lib/apart.march" ~from:"  fn one()" ~by:"  let act = 1\n\n  fn one()"), "";
    "needs_elsewhere", (fun d ->
        edit d "lib/apart.march" ~from:"  fn one()" ~by:"  needs IO.Foreign\n\n  fn one()"), "" ]

(* [User] is checked on every build, so what it would miss is asked of a module
   that is stored. *)
let client_src = {|mod Client do
  needs IO.Console
  needs IO.Foreign
  import Base

  fn say() : Unit do loud(1) end
  fn sums() : Int do Base.plain(1) + Base.gone() + Base.quiet(2) end
  fn swapped() do Base.pair("a", 1) end
  fn applied() : Int do Base.apply2(fn (a, b) -> a + b, 1, 2) end
  fn aged() : Int do Base.old(1) end
  fn side(s : Shapes.Shape) : Int do
    match s do
      Shapes.Circle(r) -> r
      Shapes.Square(w) -> w
    end
  end
  fn acted(s : Shapes.Shape) : Int do
    act(s)
    1
  end
end
|}

let with_client f =
  with_project @@ fun dir ->
  L.write_file (Filename.concat dir "app/lib/client.march") client_src;
  f dir

let test_part (part, apply, says) () =
  with_client @@ fun dir ->
  (* With every part in place the edit is seen. *)
  let (_, out0, n0) = march ~modules:"1" ~dir (check_args dir) in
  if List.mem "Client" (named "not stored " n0) then
    failf "Client is not stored:\n%s" (String.concat "\n" n0);
  let omit = [ "MARCH_TYPECHECK_MODULES_TEST_OMIT", part ] in
  ignore (march ~modules:"1" ~env:omit ~dir (check_args dir));
  apply dir;
  let (_, out1, _) = verified ~what:(part ^ ", after the edit") ~dir (check_args dir) in
  if out1 = out0 then failf "%s: the edit changes nothing a full check prints:\n%s" part out1;
  if not (contains out1 says) then failf "%s: a full check does not say %S:\n%s" part says out1;
  (* Without it, it is not. *)
  let (rc, out, notes) = march ~modules:"verify" ~env:omit ~dir (check_args dir) in
  if rc <> 3 || not (contains out "differs from a full one") then
    failf "%s: left out of the key, and the stale result was not noticed (rc=%d):\n%s\n%s" part rc out
      (String.concat "\n" notes)

(* ── The files ───────────────────────────────────────────────────────── *)

let store_dir home = Filename.concat home ".march/cas/tcmodules-v1"

let module_files home =
  Array.to_list (try Sys.readdir (store_dir home) with Sys_error _ -> [||])
  |> List.filter (fun f -> Filename.check_suffix f ".module")
  |> List.map (Filename.concat (store_dir home))

let own_home dir =
  let home = Filename.concat dir "home" in
  L.mkdir_p home;
  L.warm_home ~home;
  home

let test_damaged () =
  with_project @@ fun dir ->
  let home = own_home dir in
  let run modules = march ~home ~modules ~dir (check_args dir) in
  let (rc0, out0, _) = run "0" in
  let fill () = ignore (run "1") in
  fill ();
  let files = module_files home in
  if files = [] then failf "nothing was stored";
  let whole = List.map (fun f -> (f, L.read_file f)) files in
  let (_, _, before) = run "1" in
  if List.length (reused before) < 6 then failf "little is reused: %s" (String.concat " " (reused before));
  List.iter (fun (what, damage) ->
      List.iter (fun (f, s) -> damage f s) whole;
      let (rc, out, notes) = run "1" in
      L.chk_int (what ^ ": exit status") rc0 rc;
      L.chk_string (what ^ ": what it prints") out0 out;
      L.chk_strings (what ^ ": nothing is reused") [] (reused notes);
      (* ... and the build has put them right. *)
      let (_, _, notes) = run "1" in
      L.chk_strings (what ^ ": mended") (reused before) (reused notes))
    [ "deleted", (fun f _ -> try Sys.remove f with Sys_error _ -> ());
      "empty", (fun f _ -> L.write_file f "");
      "cut off", (fun f s -> L.write_file f (String.sub s 0 (String.length s * 2 / 3)));
      "one byte altered", (fun f s ->
          let b = Bytes.of_string s in
          let i = Bytes.length b * 3 / 4 in
          Bytes.set b i (Char.chr (Char.code (Bytes.get b i) lxor 0x41));
          L.write_file f (Bytes.to_string b));
      "another program's file", (fun f _ -> L.write_file f (String.make 5000 'x')) ]

let test_two_at_once () =
  with_project @@ fun dir ->
  let home = own_home dir in
  let (rc0, out0, _) = march ~home ~modules:"0" ~dir (check_args dir) in
  ignore (march ~home ~modules:"1" ~dir (check_args dir));
  List.iter L.rm_rf [ store_dir home ];
  let cmd i =
    Printf.sprintf
      "(cd %s && env HOME=%s MARCH_LIB_PATH=%s MARCH_TYPECHECK_LAYERS=eager MARCH_TYPECHECK_MODULES=1 \
       %s %s > %s 2>&1; echo $? > %s)"
      (Filename.quote (Filename.concat dir "app")) (Filename.quote home) (Filename.quote lib_path)
      (Filename.quote L.compiler_exe) (String.concat " " (List.map Filename.quote (check_args dir)))
      (Filename.quote (Filename.concat dir (Printf.sprintf "c%d.log" i)))
      (Filename.quote (Filename.concat dir (Printf.sprintf "c%d.rc" i))) in
  ignore (Sys.command (String.concat " & " (List.map cmd [ 1; 2; 3 ]) ^ " & wait"));
  List.iter (fun i ->
      L.chk_string (Printf.sprintf "build %d: exit status" i) (string_of_int rc0)
        (String.trim (L.read_file (Filename.concat dir (Printf.sprintf "c%d.rc" i))));
      L.chk_string (Printf.sprintf "build %d: what it prints" i) out0
        (L.read_file (Filename.concat dir (Printf.sprintf "c%d.log" i)))) [ 1; 2; 3 ];
  let (_, _, notes) = march ~home ~modules:"verify" ~dir (check_args dir) in
  L.chk_strings "only these are checked after it" always (checked notes);
  if Array.exists (fun f -> Filename.check_suffix f ".tmp") (Sys.readdir (store_dir home)) then
    failf "a temporary file is left"

let test_which_builds () =
  with_project @@ fun dir ->
  let uses args =
    List.iter L.rm_rf (artifacts dir);
    let (_, _, notes) = march ~modules:"1" ~dir args in
    notes <> [] in
  L.chk_bool "a plain --compile uses the store" true (uses [ "--compile"; "-o"; "p"; "entry.march" ]);
  L.chk_bool "march check uses it" true (uses (check_args dir));
  List.iter (fun args ->
      L.chk_bool (String.concat " " args ^ " does not use it") false (uses args))
    [ [ "--compile"; "--release"; "-o"; "p"; "entry.march" ];
      [ "--compile"; "--opt"; "2"; "-o"; "p"; "entry.march" ];
      [ "--compile"; "--test"; "-o"; "p"; "entry.march" ];
      [ "--compile"; "--target"; "js"; "-o"; "p.mjs"; "entry.march" ];
      [ "--compile"; "--hot-reload"; "User"; "-o"; "p"; "entry.march" ];
      [ "--emit-core-ast"; "core.json"; "entry.march" ];
      [ "--emit-llvm"; "entry.march" ]; [ "--check"; "entry.march" ]; [ "entry.march" ];
      "caps" :: List.tl (check_args dir) ];
  (* Opt-in. *)
  let (_, _, notes) = L.march ~lib_path ~env:[ "MARCH_TYPECHECK_MODULES_DEBUG", "1" ] ~dir (check_args dir) in
  ignore notes;
  let (_, out, _) = L.march ~lib_path ~env:[ "MARCH_TYPECHECK_MODULES_DEBUG", "1" ] ~dir (check_args dir) in
  L.chk_bool "off unless asked for" false (contains out "[tcmodule]")

let scenarios : (string * (unit -> unit)) list =
  List.concat_map (fun k ->
      let part = (k, 3) in
      [ Printf.sprintf "edits, part %d: --compile, the same IR" (k + 1), test_sequence_compile part;
        Printf.sprintf "edits, part %d: march check, everything compared" (k + 1), test_sequence_check part ])
    [ 0; 1; 2 ]
  @ [ "damaged files are checked again", test_damaged;
    "three builds at once", test_two_at_once;
    "which builds use the store", test_which_builds ]
  @ List.map (fun ((part, _, _) as p) -> ("needed: " ^ part, test_part p)) needed

let results = lazy (L.run_scenarios ~tag:"modules" scenarios)

let tests =
  List.map (fun (name, _) ->
      Alcotest.test_case name `Slow (fun () ->
          match List.assoc name (Lazy.force results) with
          | None -> ()
          | Some why -> Alcotest.fail why)) scenarios

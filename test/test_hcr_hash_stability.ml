(* A function's hot-reload hashes must not move when an unrelated function is
   added to its file.  Two things used to leak into them
   (specs/progress/2026-12-07-hcr-impl-hash-churn-on-added-function.md):
   - a residual type variable's typechecker id (`'_64419`), in the signature
     of a lifted lambda or of drop glue and in types the printer does not show;
   - the source line of a `panic`, through `__panic_site(file, line, ...)`;
   - the source line of a `restrict`, in its layer fn's "file:line"
     (specs/progress/2026-12-15-hcr-restrict-layer-line-in-hash.md).
   Each spurious change made `forge deploy hot` activate code that did not
   change. *)

let base = {|mod HashStable do
  needs IO.Console
  needs IO.FileRead

  pfn empty_pairs() do
    Nil
  end

  pfn pick(o, d) do
    match o do
      Some(x) -> x
      None -> d
    end
  end

  fn count(xs) do
    List.fold_left(xs, 0, fn (acc, _) -> acc + 1)
  end

  fn nothing() do
    let e = empty_pairs()
    count(e)
  end

  fn boom(n : Int) : Int do
    if n > 3 do panic("too big") else n end
  end

  fn ids() do
    let f = fn x -> x
    let _ = f(None)
    List.length(List.map(Nil, fn x -> x))
  end

  fn check_read(p : String) : Result((), CapError) do
    Authority.check("IO.FileRead", p)
  end

  fn scoped() : Int do
    let probe = restrict IO.FileRead("/srv/") do
      fn p -> check_read(p)
    end
    match probe("/srv/a") do
      Ok(_) -> 1
      Err(_) -> 0
    end
  end

  fn main() needs IO.Console, IO.FileRead do
    println(int_to_string(nothing() + pick(Some(1), 2) + boom(1) + ids() + scoped()))
  end
end
|}

let replace_once ~sub ~by s =
  match Str.search_forward (Str.regexp_string sub) s 0 with
  | i -> String.sub s 0 i ^ by ^ String.sub s (i + String.length sub)
           (String.length s - i - String.length sub)
  | exception Not_found -> Alcotest.failf "fixture has no %S" sub

(* One more function above everything else, and every later line moved down. *)
let added =
  replace_once base ~sub:"  pfn empty_pairs() do"
    ~by:"  fn zz_added(xs : List(Int)) : List((Int, Int)) do\n\
        \    List.map(xs, fn x -> (x, x))\n\
        \  end\n\n\
        \  -- a comment that moves the rest down\n\n\
        \  pfn empty_pairs() do"

(* A real change to one function. *)
let edited = replace_once base ~sub:"\"too big\"" ~by:"\"too large\""

(* The text of the `__march_hcr_manifest` global of an .ll file. *)
let manifest_of_ll (ll : string) : string =
  let re = Str.regexp "@__march_hcr_manifest[^\n]* c\"" in
  let start = match Str.search_forward re ll 0 with
    | _ -> Str.match_end ()
    | exception Not_found -> Alcotest.fail "no __march_hcr_manifest global in the IR" in
  let b = Buffer.create 65536 in
  let rec go i =
    match ll.[i] with
    | '"' -> ()
    | '\\' ->
      Buffer.add_char b (Char.chr (int_of_string ("0x" ^ String.sub ll (i + 1) 2)));
      go (i + 3)
    | c -> Buffer.add_char b c; go (i + 1) in
  go start;
  Buffer.contents b

(* name -> the rest of its manifest line: impl hash, sig hash, ABI fields. *)
let lines_of ~compiler ~dir (name : string) (source : string) : (string, string) Hashtbl.t =
  let sub = Filename.concat dir name in
  Sys.mkdir sub 0o755;
  Out_channel.with_open_bin (Filename.concat sub "p.march") (fun oc -> output_string oc source);
  let cmd = Printf.sprintf
      "cd %s && HOME=%s %s --emit-llvm --hot-reload HashStable p.march > out.log 2>&1"
      (Filename.quote sub) (Filename.quote dir) (Filename.quote compiler) in
  let rc = Sys.command cmd in
  let read f = In_channel.with_open_bin (Filename.concat sub f) In_channel.input_all in
  if rc <> 0 then Alcotest.failf "%s: compile failed (%d):\n%s" name rc (read "out.log");
  let t = Hashtbl.create 8192 in
  String.split_on_char '\n' (manifest_of_ll (read "p.ll"))
  |> List.iter (fun line ->
      if line <> "" && line.[0] <> '#' then
        match String.index_opt line ' ' with
        | Some i ->
          (* Not the `callers:` field: a new function is a new caller of what
             it calls, which is a true change and no hash. *)
          let fields =
            String.split_on_char ' ' (String.sub line (i + 1) (String.length line - i - 1))
            |> List.filter (fun f -> not (String.starts_with ~prefix:"callers:" f)) in
          Hashtbl.replace t (String.sub line 0 i) (String.concat " " fields)
        | None -> ());
  t

let test_added_function_moves_no_hash () =
  let compiler = Filename.concat (Filename.dirname Sys.executable_name) "../bin/main.exe" in
  let dir = Filename.temp_dir "hcr_hash_stability" "" in
  Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote dir)))
    (fun () ->
      let lines = lines_of ~compiler ~dir in
      let b = lines "base" base and a = lines "added" added and e = lines "edited" edited in
      (* The fixture must hold what the test is about. *)
      List.iter (fun n ->
          if not (Hashtbl.mem b n) then Alcotest.failf "the base manifest has no line for %s" n)
        [ "boom"; "count"; "ids"; "$lam0_count$apply$0_count"; "__drop$List_V0";
          "scoped"; "scoped$restrict0$auth_layer" ];
      let moved = Hashtbl.fold (fun n rest acc ->
          match Hashtbl.find_opt a n with
          | Some rest' when String.equal rest rest' -> acc
          | Some _ -> n :: acc
          | None -> (n ^ " (missing)") :: acc) b [] in
      Alcotest.(check (list string))
        "adding a function changes no other function's manifest line" []
        (List.sort String.compare moved);
      Alcotest.(check bool) "the new function has a line" true (Hashtbl.mem a "zz_added");
      (* The comparison can see a change: editing one function moves its hash,
         and only its line. *)
      let changed = Hashtbl.fold (fun n rest acc ->
          if Hashtbl.find_opt e n = Some rest then acc else n :: acc) b [] in
      Alcotest.(check (list string)) "an edited function's line changes, and no other"
        [ "boom" ] (List.sort String.compare changed))

let tests =
  [ Alcotest.test_case "adding a function moves no other function's hot-reload hashes"
      `Slow test_added_function_moves_no_hash ]

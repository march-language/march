(* The RPC admission and hot-reload hash tables (lib/cas/hash_tables.ml) are
   built from hashes the compiler already has, and not at all for a build
   that reads none of them.  Neither may change a single emitted byte.

   MARCH_VERIFY_HASH_TABLES=1 runs the original three hash walks beside the
   new path:
   - a build that needs the tables fails (exit 2) unless the reused hashes
     equal freshly computed ones;
   - a build that skips the tables emits with the original tables instead.
     Its IR is what a compiler without the skip emits, so it must equal the
     plain run's IR byte for byte.

   Each check is shown RED first, by MARCH_HASH_TABLES_PERTURB: a corrupted
   reused hash ("post", "pre") and a wrong skip ("skip"). *)

(* A remote constant whose target the optimizer removes, and one it keeps. *)
let remote_const = {|mod RemoteConst do
  needs IO.Console

  fn probe(t : Int) : List(Int) do List.map(Cons(t, Nil), fn x -> x + 1) end
  fn pad1(x : Int) : Int do x + 1 end
  fn live(x : Int) : Int do pad1(x) * 2 end
  fn main() needs IO.Console do
    let (s, i) = remote_ref_hashes("RemoteConst", "probe")
    let (s2, i2) = remote_ref_hashes("RemoteConst", "live")
    println(s ++ i ++ s2 ++ i2 ++ int_to_string(live(3)))
  end
end
|}

(* An RPC stub: emission registers it under its base function's hashes. *)
let rpc_stub = {|mod RpcStub do
  needs IO.Console

  fn add(a : Int, b : Int) : Int do a + b end

  pfn add__rpc_stub(args : List(Int)) : Result(List(Int), String) do
    match Msgpack.decode(args) do
      Err(e) -> Err(e)
      Ok(v) ->
        match v do
          Msgpack.Array(Cons(Msgpack.Int(a), Cons(Msgpack.Int(b), Nil))) ->
            Ok(Msgpack.encode(Msgpack.int(add(a, b))))
          _ -> Err("add: bad args")
        end
    end
  end

  fn main() needs IO.Console do
    let (_s, i) = remote_ref_hashes("RpcStub", "add")
    println(i)
  end
end
|}

(* Neither: the tables are skipped (unless --hot-reload is given). *)
let plain = {|mod Plain do
  needs IO.Console

  fn leaf(x : Int) : Int do x * 3 end
  fn mid(xs : List(Int)) : List(Int) do List.map(xs, fn x -> leaf(x)) end
  fn main() needs IO.Console do
    println(int_to_string(List.length(mid(Cons(1, Cons(2, Nil))))))
  end
end
|}

let compiler () = Filename.concat (Filename.dirname Sys.executable_name) "../bin/main.exe"

let read f = In_channel.with_open_bin f In_channel.input_all

(* Compile [source] to IR in a fresh directory under [dir]; (exit code, IR, log). *)
let emit ~dir ~env ~flags (name : string) (source : string) : int * string * string =
  let sub = Filename.concat dir name in
  Sys.mkdir sub 0o755;
  Out_channel.with_open_bin (Filename.concat sub "p.march") (fun oc -> output_string oc source);
  let cmd = Printf.sprintf "cd %s && HOME=%s %s %s --emit-llvm %s p.march > out.log 2>&1"
      (Filename.quote sub) (Filename.quote dir) env (Filename.quote (compiler ())) flags in
  let rc = Sys.command cmd in
  let ll = Filename.concat sub "p.ll" in
  (rc, (if Sys.file_exists ll then read ll else ""), read (Filename.concat sub "out.log"))

let with_dir f =
  let dir = Filename.temp_dir "hash_tables" "" in
  Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote dir)))
    (fun () -> f dir)

let contains ~sub s =
  match Str.search_forward (Str.regexp_string sub) s 0 with
  | _ -> true
  | exception Not_found -> false

let verify = "MARCH_VERIFY_HASH_TABLES=1"

(* (name, source, flags, a string its IR must hold: what the case is about) *)
let cases = [
  ("remote_const", remote_const, "", "@march_string_lit");
  ("rpc_stub", rpc_stub, "", "@march_remote_register(ptr @.rpc_impl_");
  ("plain", plain, "", "define");
  ("hot_plain", plain, "--hot-reload Plain", "@__march_hcr_manifest");
  ("hot_remote_const", remote_const, "--hot-reload RemoteConst", "@__march_hcr_manifest");
  ("hot_rpc_stub", rpc_stub, "--hot-reload RpcStub", "@march_remote_register(ptr @.rpc_impl_");
  ("so_plain", plain, "--compile-so", "define");
]

let test_verify_agrees () =
  with_dir (fun dir ->
      List.iter (fun (name, source, flags, marker) ->
          let rc, ll, log = emit ~dir ~env:"" ~flags name source in
          if rc <> 0 then Alcotest.failf "%s: compile failed (%d):\n%s" name rc log;
          Alcotest.(check bool) (name ^ ": the IR holds " ^ marker) true (contains ~sub:marker ll);
          let rc, vll, log = emit ~dir ~env:verify ~flags (name ^ "_verify") source in
          if rc <> 0 then Alcotest.failf "%s: verify run failed (%d):\n%s" name rc log;
          Alcotest.(check bool) (name ^ ": same IR with the original walks beside") true
            (String.equal ll vll))
        cases)

(* The remote constant must fold to real hashes, not to "". *)
let test_remote_const_folds () =
  with_dir (fun dir ->
      let rc, ll, log = emit ~dir ~env:"" ~flags:"" "rc" remote_const in
      if rc <> 0 then Alcotest.failf "compile failed (%d):\n%s" rc log;
      let hex64 = Str.regexp "c\"[0-9a-f]+\\\\00\"" in
      let n = ref 0 and i = ref 0 in
      (try
         while true do
           i := Str.search_forward hex64 ll !i + 1;
           if String.length (Str.matched_string ll) = 64 + 6 then incr n
         done
       with Not_found -> ());
      (* probe (removed by the optimizer) and live: a sig and an impl hash each. *)
      Alcotest.(check bool) "at least four 64-hex string constants" true (!n >= 4))

(* RED controls of the in-process comparison. *)
let test_perturbed_reuse_is_caught () =
  with_dir (fun dir ->
      List.iter (fun (which, name, source, flags) ->
          let env = verify ^ " MARCH_HASH_TABLES_PERTURB=" ^ which in
          let rc, _, log = emit ~dir ~env ~flags (name ^ "_" ^ which) source in
          Alcotest.(check int) (name ^ ": a corrupted " ^ which ^ "-opt hash fails the verify run") 2 rc;
          Alcotest.(check bool) (name ^ ": and says why") true
            (contains ~sub:"MARCH_VERIFY_HASH_TABLES" log))
        [ ("post", "hot_plain", plain, "--hot-reload Plain");
          ("pre", "hot_plain", plain, "--hot-reload Plain");
          ("post", "rpc_stub", rpc_stub, "");
          ("pre", "remote_const", remote_const, "") ])

(* RED control of the IR comparison: a build that wrongly skips the tables
   emits different IR from the verify run, which emits with the original ones. *)
let test_wrong_skip_is_caught () =
  with_dir (fun dir ->
      List.iter (fun (name, source) ->
          let skip = "MARCH_HASH_TABLES_PERTURB=skip" in
          let rc, ll, log = emit ~dir ~env:skip ~flags:"" name source in
          if rc <> 0 then Alcotest.failf "%s: compile failed (%d):\n%s" name rc log;
          let rc, vll, log = emit ~dir ~env:(verify ^ " " ^ skip) ~flags:"" (name ^ "_verify") source in
          if rc <> 0 then Alcotest.failf "%s: verify run failed (%d):\n%s" name rc log;
          Alcotest.(check bool) (name ^ ": a wrong skip changes the IR") false (String.equal ll vll))
        [ ("remote_const", remote_const); ("rpc_stub", rpc_stub) ])

(* The plan's guard (C2): a body edit to a leaf changes only the leaf's
   reload slot, while the Merkle hash of every caller changes.  The slot
   identity is the non-transitive table; the artifact key is the Merkle
   hash.  Reusing one for the other would show up here. *)
let chain = {|mod Chain do
  needs IO.Console

  fn leaf(n : Int, acc : Int) : Int do
    if n <= 0 do acc else leaf(n - 1, acc + n * 7) end
  end

  fn mid(n : Int) : Int do
    leaf(n, 0) + leaf(n + 1, 1)
  end

  fn top(n : Int) : Int do
    mid(n) + mid(n + 2)
  end

  fn main() needs IO.Console do
    println(int_to_string(top(5)))
  end
end
|}

let chain_edited = Test_hcr_hash_stability.replace_once chain ~sub:"acc + n * 7" ~by:"acc + n * 9"

(* name -> its .hcr_manifest line (the slot hashes), and name -> its
   --dump-impl-hashes Merkle hash, of a --hot-reload build. *)
let slots_and_merkle ~dir name source =
  let rc, ll, log = emit ~dir ~env:"" ~flags:"--hot-reload Chain --dump-impl-hashes" name source in
  if rc <> 0 then Alcotest.failf "%s: compile failed (%d):\n%s" name rc log;
  let slots = Hashtbl.create 1024 and merkle = Hashtbl.create 1024 in
  String.split_on_char '\n' (Test_hcr_hash_stability.manifest_of_ll ll)
  |> List.iter (fun line ->
      if line <> "" && line.[0] <> '#' then
        match String.index_opt line ' ' with
        | Some i -> Hashtbl.replace slots (String.sub line 0 i) line
        | None -> ());
  String.split_on_char '\n' (read (Filename.concat (Filename.concat dir name) "p.hashes"))
  |> List.iter (fun line ->
      match String.split_on_char '\t' line with
      | n :: impl :: _ -> Hashtbl.replace merkle n impl
      | _ -> ());
  (slots, merkle)

let changed a b =
  Hashtbl.fold (fun n v acc -> if Hashtbl.find_opt b n = Some v then acc else n :: acc) a []
  |> List.sort String.compare

let test_leaf_edit_moves_one_slot () =
  with_dir (fun dir ->
      let s0, m0 = slots_and_merkle ~dir "chain" chain in
      let s1, m1 = slots_and_merkle ~dir "chain_edited" chain_edited in
      List.iter (fun n ->
          Alcotest.(check bool) (n ^ " has a manifest line") true (Hashtbl.mem s0 n);
          Alcotest.(check bool) (n ^ " has a Merkle hash (not inlined away)") true (Hashtbl.mem m0 n))
        [ "leaf"; "mid"; "top"; "main" ];
      Alcotest.(check (list string)) "only the leaf's reload slot changes" [ "leaf" ] (changed s0 s1);
      Alcotest.(check (list string)) "the leaf's and every caller's Merkle hash changes"
        [ "leaf"; "main"; "mid"; "top" ] (changed m0 m1))

let tests = [
  Alcotest.test_case "reused hashes equal the original walks'; a skip changes no IR" `Slow
    test_verify_agrees;
  Alcotest.test_case "a remote constant still folds to real hashes" `Slow test_remote_const_folds;
  Alcotest.test_case "RED: a corrupted reused hash fails the verify run" `Slow
    test_perturbed_reuse_is_caught;
  Alcotest.test_case "RED: a wrong skip changes the IR" `Slow test_wrong_skip_is_caught;
  Alcotest.test_case "a leaf body edit moves one reload slot and every caller's Merkle hash" `Slow
    test_leaf_edit_moves_one_slot;
]

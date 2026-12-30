(* `forge outdated`'s report (forge/march/outdated.march) against a plain
   reference and against `forge deps`.

   Each generated case is a registry with packages that ask for each other.
   A project is installed from the older releases with the real `forge deps`;
   then the newer releases appear and `forge outdated` runs.  The reference
   knows every release's requirements, so it says who holds what back, what a
   newer release of the asker does about it, which release fits everyone and
   what is installed against a requirement.  What `forge outdated` says
   `forge deps` would change is checked by running `forge deps`.

   The registry is a directory.  forge talks to a registry through a client
   that it compiles with `march`; here `march --compile` hands out a shell
   script that copies files from the directory, so no test needs a network or
   a C compiler. *)

let env_path v =
  match Sys.getenv_opt v with
  | None | Some "" -> Printf.eprintf "test_outdated: %s is not set (see forge/test/dune).\n" v; exit 2
  | Some p -> if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p

let forge = lazy (env_path "MARCH_TEST_FORGE_BIN")
let march = lazy (env_path "MARCH_TEST_BIN")
let stdlib = lazy (env_path "MARCH_TEST_STDLIB_DIR")
let work = lazy (Filename.temp_dir "forge_outdated_test" "")

let read f = In_channel.with_open_bin f In_channel.input_all
let sh fmt = Printf.ksprintf (fun c -> if Sys.command c <> 0 then failwith ("failed: " ^ c)) fmt
let mk root rel text =
  let f = Filename.concat root rel in
  sh "mkdir -p %s" (Filename.quote (Filename.dirname f));
  Out_channel.with_open_bin f (fun oc -> output_string oc text)

let has text part =
  let n = String.length part in
  let rec at i = i + n <= String.length text && (String.sub text i n = part || at (i + 1)) in
  at 0

(* ── The stand-in registry client ──────────────────────────────────────── *)

let client = {|#!/bin/sh
get() {   # url, out -> 0 when served
  path=${1#http://registry.test/}
  case "$path" in */releases/*) ;; *) path=$path.json ;; esac
  [ -f "$REGISTRY_DIR/$path" ] || return 1
  cp "$REGISTRY_DIR/$path" "$2"
}
case "$FORGE_ACTION" in
  selfcheck) exit 0 ;;
  fetch) get "$FORGE_URL" "$FORGE_OUT" || exit 4 ;;
  fetch_many)
    i=0; : > "$FORGE_RESULT"
    while read -r meth url out; do
      if [ "$meth" = POST ]; then st=200
      elif get "$url" "$out"; then st=200; else st=404; fi
      printf '%s\t%s\n' "$i" "$st" >> "$FORGE_RESULT"
      i=$((i + 1))
    done < "$FORGE_LIST" ;;
  *) exit 1 ;;
esac
|}

let bin = lazy (
  let d = Filename.concat (Lazy.force work) "bin" in
  mk d "client" client;
  mk d "march" (Printf.sprintf "#!/bin/sh\nif [ \"$1\" = --compile ]; then cp %s/client \"$3\"; exit; fi\nexec %s \"$@\"\n"
                  d (Filename.quote (Lazy.force march)));
  sh "chmod +x %s/client %s/march" d d;
  d)

let path_env = lazy (match Sys.getenv_opt "PATH" with Some p -> p | None -> "/usr/bin:/bin")

let run ?(env = "") case args =
  let out = Filename.concat case "out.txt" in
  let rc =
    Sys.command
      (Printf.sprintf
         "cd %s/shop && env -i PATH=%s:%s HOME=%s/home MARCH_STDLIB=%s FORGE_REGISTRY=http://registry.test REGISTRY_DIR=%s/registry %s %s %s > %s 2>&1"
         case (Lazy.force bin) (Lazy.force path_env) case (Lazy.force stdlib) case env (Lazy.force forge) args out)
  in
  (rc, read out)

let ok (rc, text) = if rc <> 0 then Alcotest.failf "exit %d:\n%s" rc text else text

(* ── Releases ──────────────────────────────────────────────────────────── *)

type want = { text : string; allows : string -> bool }
type release = { version : string; retired : bool; asks : (string * want) list }
type universe = { packages : (string * release list) list; root : (string * want) list }   (* releases: oldest first *)

let manifest name version asks =
  Printf.sprintf "[package]\nname = \"%s\"\nversion = \"%s\"\ntype = \"lib\"\n\n[deps]\n%s" name version
    (String.concat "" (List.map (fun (d, w) -> Printf.sprintf "%s = { registry = \"forge\", version = \"%s\" }\n" d w.text) asks))

(* Put these releases, and no others, in the registry. *)
let publish case packages =
  List.iter (fun (name, releases) ->
      let base = "registry/api/v1/packages/" ^ name in
      let entry r =
        let tree = Printf.sprintf "%s/trees/%s-%s" case name r.version in
        let tar = tree ^ ".tar.gz" in
        if not (Sys.file_exists tar) then begin
          mk tree "forge.toml" (manifest name r.version r.asks);
          mk tree ("lib/" ^ name ^ ".march") (Printf.sprintf "mod %s do\n  fn v() : String do \"%s\" end\nend\n" (String.capitalize_ascii name) r.version);
          sh "tar -czf %s -C %s ." tar tree
        end;
        let hex = String.sub (let ic = Unix.open_process_in ("sha256sum " ^ tar) in
                              let l = input_line ic in ignore (Unix.close_process_in ic); l) 0 64 in
        sh "mkdir -p %s/%s/releases/%s && cp %s %s/%s/releases/%s/%s.tar.gz" case base r.version tar case base r.version hex;
        Printf.sprintf "{\"version\":\"%s\",\"checksum\":\"%s\",\"retired\":%b}" r.version hex r.retired
      in
      let entries = List.map entry releases in
      (* The metadata's URL is the name of the directory, so it is served from
         a file beside it. *)
      mk case (base ^ ".json") (Printf.sprintf "{\"name\":\"%s\",\"versions\":[%s]}" name (String.concat "," entries))) packages

let project case root =
  mk (case ^ "/shop") "forge.toml"
    (Printf.sprintf "[package]\nname = \"shop\"\nversion = \"0.1.0\"\ntype = \"app\"\n\n[deps]\n%s"
       (String.concat "" (List.map (fun (d, w) -> Printf.sprintf "%s = { registry = \"forge\", version = \"%s\" }\n" d w.text) root)));
  mk (case ^ "/shop") "lib/shop.march" "mod Shop do\n  fn main() do println(\"\") end\nend\n"

(* The packages of a lockfile with their versions. *)
let locked case =
  let value l = match String.split_on_char '"' l with _ :: v :: _ -> v | _ -> "" in
  let starts p l = String.starts_with ~prefix:p (String.trim l) in
  let rec go name acc = function
    | [] -> List.sort compare acc
    | l :: rest when starts "name" l -> go (value l) acc rest
    | l :: rest when starts "version" l && name <> "" -> go "" ((name, value l) :: acc) rest
    | _ :: rest -> go name acc rest
  in
  let text = read (case ^ "/shop/forge.lock") in
  let from = Str.search_forward (Str.regexp_string "[[package]]") (text ^ "[[package]]") 0 in
  go "" [] (String.split_on_char '\n' (String.sub (text ^ "[[package]]") from (String.length text - from)))

(* ── Generated registries ──────────────────────────────────────────────── *)

let rng = Random.State.make [| 20261230 |]
let pick n = Random.State.int rng n
let choose xs = List.nth xs (pick (List.length xs))

(* Every version there is, oldest first; the last has no release after it. *)
let line = [ "0.8.0"; "0.9.0"; "0.9.5"; "0.10.0"; "1.0.0"; "1.2.0"; "1.3.0"; "2.0.0-beta.1"; "2.0.0" ]
let rank v = Option.get (List.find_index (( = ) v) line)
let is_beta v = String.contains v '-'

(* A requirement and the versions it allows, written out by hand. *)
let wants =
  let among vs text = { text; allows = (fun v -> List.mem v vs) } in
  [ among [ "0.9.0"; "0.9.5" ] "~> 0.9";
    among [ "0.9.5" ] "0.9.5";
    among [ "0.9.0" ] "= 0.9.0";
    among [ "0.9.0"; "0.9.5"; "0.10.0" ] ">= 0.9, < 1.0";
    among [ "1.0.0"; "1.2.0"; "1.3.0" ] "~> 1.0";
    among [ "1.2.0" ] "~> 1.2.0";
    among [ "0.8.0"; "0.9.0"; "0.9.5"; "0.10.0"; "1.0.0"; "1.2.0"; "1.3.0"; "2.0.0" ] ">= 0.8";
    among [ "0.8.0"; "0.9.0"; "0.9.5"; "0.10.0"; "1.0.0" ] "<= 1.0.0" ]

let names = [ "alpha"; "beta"; "gamma"; "delta" ]

(* [old]: how many releases of each package exist at the first install. *)
let generate () =
  let releases = List.map (fun n -> (n, List.filter (fun _ -> pick 3 > 0) line)) names in
  let releases = List.map (fun (n, vs) -> (n, if List.length vs < 3 then [ "0.9.0"; "0.10.0"; "1.0.0" ] else vs)) releases in
  let old = List.map (fun (n, vs) -> (n, 1 + pick (List.length vs - 1))) releases in
  let early n = List.filteri (fun i _ -> i < List.assoc n old) (List.assoc n releases) in
  (* Only what the first install can satisfy: the test is not about failures. *)
  let want_for n =
    match List.filter (fun w -> List.exists w.allows (early n)) wants with
    | [] -> None
    | ws -> Some (n, choose ws)
  in
  let asks_of n =
    let later = List.filteri (fun i _ -> i > Option.get (List.find_index (( = ) n) names)) names in
    List.filter_map (fun d -> if pick 2 = 0 then want_for d else None) later
  in
  let packages =
    List.map (fun (n, vs) ->
        (n, List.mapi (fun i version -> { version; retired = i >= List.assoc n old && pick 6 = 0; asks = asks_of n }) vs))
      releases in
  let root = List.filter_map (fun n -> if n = "alpha" || pick 3 = 0 then want_for n else None) names in
  ({ packages; root }, old)

(* ── The reference ─────────────────────────────────────────────────────── *)

let newest vs = List.fold_left (fun best v -> match best with Some b when rank b >= rank v -> best | _ -> Some v) None vs

type about = Lifts of string | Lifts_held of string | Still of string * string list | No_newer
type answer = {
  held : (string * string * (string * string * about option) list * string option) list;
  free : (string * string) list;
  moves : (string * string * string) list;
  against : (string * string * string * string) list;      (* what [moves] would set against whom *)
  clash : (string * string * string * string) list }

let reference u lock =
  let live n = List.filter (fun r -> not r.retired) (List.assoc n u.packages) in
  let versions n = List.map (fun r -> r.version) (live n) in
  let release n v = List.find (fun r -> r.version = v) (List.assoc n u.packages) in
  let top n =
    let vs = versions n in
    let stable = List.filter (fun v -> not (is_beta v)) vs in
    newest (if is_beta (List.assoc n lock) || stable = [] then vs else stable) in
  let outdated =
    List.filter_map (fun (n, now) ->
        match top n with Some t when rank t > rank now -> Some (n, t) | _ -> None) lock in
  let asks =
    List.map (fun (d, w) -> ("shop", d, w)) u.root
    @ List.concat_map (fun (n, v) -> List.map (fun (d, w) -> (n, d, w)) (release n v).asks) lock in
  let blockers (d, t) = List.filter (fun (_, d', w) -> d' = d && not (w.allows t)) asks in
  let is_held n = List.exists (fun (d, t) -> d = n && blockers (d, t) <> []) outdated in
  let about (from, d, _) t =
    if from = "shop" then None
    else match List.assoc_opt from outdated with
      | None -> Some No_newer
      | Some v ->
        (match List.filter (fun (d', w) -> d' = d && not (w.allows t)) (release from v).asks with
         | [] -> Some (if is_held from then Lifts_held v else Lifts v)
         | ws -> Some (Still (v, List.map (fun (_, w) -> w.text) ws)))
  in
  let held =
    List.filter_map (fun (d, t) ->
        match blockers (d, t) with
        | [] -> None
        | bs ->
          let fit = newest (List.filter (fun v -> List.for_all (fun (_, d', w) -> d' <> d || w.allows v) asks) (versions d)) in
          let fit = match fit with Some v when rank v > rank (List.assoc d lock) -> fit | _ -> None in
          Some (d, t, List.sort compare (List.map (fun ((f, _, w) as b) -> (f, w.text, about b t)) bs), fit)) outdated in
  let moves =
    List.filter_map (fun (d, w) ->
        match newest (List.filter w.allows (versions d)) with
        | Some v when v <> List.assoc d lock -> Some (d, List.assoc d lock, v)
        | _ -> None) u.root in
  { held; moves;
    free = List.filter (fun (d, _) -> not (is_held d)) outdated;
    against =
      List.sort compare
        (List.concat_map (fun (d, _, v) ->
             List.filter_map (fun (f, d', w) -> if d' = d && f <> "shop" && not (w.allows v) then Some (d, v, f, w.text) else None) asks) moves);
    clash =
      List.sort compare
        (List.filter_map (fun (f, d, w) ->
             let now = List.assoc d lock in
             if w.allows now then None else Some (d, now, f, w.text)) asks) }

(* ── Reading the report back ───────────────────────────────────────────── *)

let words l = List.filter (( <> ) "") (String.split_on_char ' ' l)
let quoted l = match String.split_on_char '"' l with _ :: rest -> List.filteri (fun i _ -> i mod 2 = 0) rest |> List.filter (( <> ) "") | [] -> []
let who = function "forge.toml" -> "shop" | n -> n

let parse text =
  let empty = { held = []; free = []; moves = []; against = []; clash = [] } in
  let rec go mode a = function
    | [] -> a
    | l :: rest ->
      let indent = if String.starts_with ~prefix:"    " l then 4 else if String.starts_with ~prefix:"  " l then 2 else 0 in
      let bad () = Alcotest.failf "unexpected line %S in:\n%s" l text in
      match mode, indent, words l with
      | _, 0, [ d; t; "is"; "held"; "back:" ] -> go `Held { a with held = (d, t, [], None) :: a.held } rest
      | _, 0, "Allowed" :: _ -> go `Free a rest
      | _, 0, "`forge" :: _ -> go `Moves a rest
      | _, 0, "Installed" :: _ -> go `Clash a rest
      | _, 0, _ -> go `None a rest
      | `Free, 2, [ d; v ] -> go mode { a with free = (d, v) :: a.free } rest
      | `Moves, 2, [ d; now; "->"; v ] -> go mode { a with moves = (d, now, v) :: a.moves } rest
      | `Moves, 4, "against" :: f :: _ ->
        (match a.moves with
         | (d, _, v) :: _ -> go mode { a with against = (d, v, who f, List.hd (quoted l)) :: a.against } rest
         | [] -> bad ())
      | `Clash, 2, d :: v :: "but" :: f :: _ ->
        go mode { a with clash = (d, String.sub v 0 (String.length v - 1), who f, List.hd (quoted l)) :: a.clash } rest
      | `Held, _, ws ->
        (match a.held with
         | [] -> bad ()
         | (d, t, bs, fit) :: more ->
           let put bs fit = go mode { a with held = (d, t, bs, fit) :: more } rest in
           (match indent, ws, bs with
            | 2, v :: "is" :: "the" :: "newest" :: _, _ -> put bs (Some v)
            | 2, f :: _, _ when has l " asks for \"" -> put ((who f, List.hd (quoted l), None) :: bs) fit
            | 4, _, (f, w, None) :: bs ->
              let v = match ws with _ :: v :: _ -> v | _ -> "" in
              let what =
                if has l "there is no newer" then No_newer
                else if has l "allows it, but is held back too" then Lifts_held v
                else if has l "allows it" then Lifts v
                else if has l "does not allow it either" then Still (v, quoted l)
                else bad () in
              put ((f, w, Some what) :: bs) fit
            | _ -> bad ()))
      | `None, _, _ -> go mode a rest      (* the table and forge's own progress lines *)
      | _ -> bad ()
  in
  let a = go `None empty (String.split_on_char '\n' text) in
  let sorted x = List.sort compare x in
  { held = sorted (List.map (fun (d, t, bs, fit) -> (d, t, sorted bs, fit)) a.held); free = sorted a.free;
    moves = sorted a.moves; against = sorted a.against; clash = sorted a.clash }

let show a =
  let about = function
    | None -> "" | Some No_newer -> " none" | Some (Lifts v) -> " lifts " ^ v | Some (Lifts_held v) -> " lifts-held " ^ v
    | Some (Still (v, ws)) -> Printf.sprintf " still %s %s" v (String.concat "|" ws) in
  String.concat "\n"
    (List.map (fun (d, t, bs, fit) ->
         Printf.sprintf "held %s %s [%s] fits %s" d t
           (String.concat "; " (List.map (fun (f, w, r) -> f ^ " " ^ w ^ about r) bs)) (Option.value ~default:"-" fit)) a.held
     @ List.map (fun (d, v) -> Printf.sprintf "free %s %s" d v) a.free
     @ List.map (fun (d, x, y) -> Printf.sprintf "moves %s %s %s" d x y) a.moves
     @ List.map (fun (d, v, f, w) -> Printf.sprintf "against %s %s %s %s" d v f w) a.against
     @ List.map (fun (d, v, f, w) -> Printf.sprintf "clash %s %s %s %s" d v f w) a.clash)

let fresh_case =
  let n = ref 0 in
  fun () ->
    incr n;
    let d = Printf.sprintf "%s/c%d" (Lazy.force work) !n in
    sh "mkdir -p %s/home %s/registry" d d;
    d

let sort_answer a = { a with held = List.sort compare a.held; free = List.sort compare a.free; moves = List.sort compare a.moves }

(* `forge deps` warns about exactly the clashes of what it installed. *)
let warned want text =
  let got =
    List.filter_map (fun l ->
        match words l with
        | "warning:" :: d :: v :: "is" :: "installed," :: "but" :: f :: _ -> Some (d, v, who f, List.hd (quoted l))
        | "warning:" :: _ -> Alcotest.failf "unexpected warning %S" l
        | _ -> None) (String.split_on_char '\n' text) in
  if List.sort compare got <> want.clash then
    Alcotest.failf "forge deps should warn of:\n%s\n\noutput:\n%s" (show { want with held = []; free = []; moves = []; against = [] }) text

let test_generated () =
  let seen = Hashtbl.create 16 in
  let saw k = Hashtbl.replace seen k () in
  for i = 1 to 40 do
    let u, old = generate () in
    let case = fresh_case () in
    project case u.root;
    publish case (List.map (fun (n, rs) -> (n, List.filteri (fun i _ -> i < List.assoc n old) rs)) u.packages);
    let first = ok (run case "deps") in
    let lock = locked case in
    warned (reference u lock) first;
    publish case u.packages;
    let text = ok (run case "outdated") in
    let want = sort_answer (reference u lock) in
    let got = parse text in
    if show want <> show got then
      Alcotest.failf "case %d\nwanted:\n%s\n\ngot:\n%s\n\noutput:\n%s" i (show want) (show got) text;
    if want.held <> [] then saw "held";
    if want.free <> [] then saw "free";
    if want.against <> [] then saw "against";
    if want.clash <> [] then saw "clash";
    List.iter (fun (_, _, bs, fit) ->
        if fit <> None then saw "fits";
        List.iter (fun (_, _, r) ->
            saw (match r with None -> "own" | Some No_newer -> "no newer" | Some (Lifts _) -> "lifts"
                            | Some (Lifts_held _) -> "lifts, held" | Some (Still _) -> "still")) bs) want.held;
    (* What it says of `forge deps` is what `forge deps` does. *)
    let again = ok (run case "deps") in
    let after = locked case in
    warned (reference u after) again;
    let moved = List.filter_map (fun (d, _) ->
        let a = List.assoc d lock and b = List.assoc d after in
        if a = b then None else (saw "moved"; Some (d, a, b))) u.root in
    if List.sort compare moved <> got.moves then
      Alcotest.failf "case %d: forge deps moved %s, but forge outdated said:\n%s" i
        (String.concat ", " (List.map (fun (d, a, b) -> Printf.sprintf "%s %s -> %s" d a b) moved)) text
  done;
  List.iter (fun k -> if not (Hashtbl.mem seen k) then Alcotest.failf "no generated case had: %s" k)
    [ "held"; "free"; "against"; "clash"; "fits"; "own"; "no newer"; "lifts"; "lifts, held"; "still"; "moved" ]

(* ── Fixed cases ───────────────────────────────────────────────────────── *)

let any text = { text; allows = (fun _ -> true) }
let rel ?(retired = false) version asks = { version; retired; asks = List.map (fun (d, w) -> (d, any w)) asks }

let installed ~before ~after root =
  let case = fresh_case () in
  project case (List.map (fun (d, w) -> (d, any w)) root);
  publish case before;
  ignore (ok (run case "deps"));
  publish case after;
  case

let expect text parts = List.iter (fun p -> if not (has text p) then Alcotest.failf "expected %S in:\n%s" p text) parts
let reject text parts = List.iter (fun p -> if has text p then Alcotest.failf "did not expect %S in:\n%s" p text) parts

let depot = ("depot", [ rel "0.9.1" []; rel "0.10.0" [] ])

let test_text () =
  let web = [ rel "0.10.0" [ ("depot", "0.9.1") ] ] in
  let case =
    installed [ ("site", "~> 1.0") ]
      ~before:[ ("site", [ rel "1.0.0" [ ("web", "~> 0.10") ] ]); ("web", web); ("depot", [ rel "0.9.1" [] ]) ]
      ~after:[ ("site", [ rel "1.0.0" [ ("web", "~> 0.10") ] ]); ("web", web @ [ rel "0.11.0" [ ("depot", "0.10.0") ] ]); depot ] in
  let text = ok (run case "outdated") in
  expect text
    [ "\n2 dependencies are outdated.\n";
      "\ndepot 0.10.0 is held back:\n  web 0.10.0 (shop -> site -> web) asks for \"0.9.1\"\n    web 0.11.0 allows it, but is held back too\n";
      "\nweb 0.11.0 is held back:\n  site 1.0.0 asks for \"~> 0.10\"\n    there is no newer site\n" ];
  (* Without the March program the table stays, and so does its last line. *)
  let plain = ok (run ~env:"FORGE_MARCH_BIN=off" case "outdated") in
  expect plain [ "OUTDATED -> 0.10.0"; "2 dependencies are outdated. Update the version in forge.toml" ];
  reject plain [ "held back" ]

let test_other_sources () =
  (* A path dependency asks; a patched package is not the registry's. *)
  let case = fresh_case () in
  publish case [ ("depot", [ rel "0.9.1" [] ]) ];
  mk (case ^ "/local") "forge.toml" (manifest "local" "3.0.0" [ ("depot", any "= 0.9.1") ]);
  mk (case ^ "/shop") "forge.toml"
    "[package]\nname = \"shop\"\nversion = \"0.1.0\"\ntype = \"app\"\n\n[deps]\nlocal = { path = \"../local\" }\n";
  ignore (ok (run case "deps"));
  publish case [ depot ];
  expect (ok (run case "outdated"))
    [ "  local 3.0.0 asks for \"= 0.9.1\"\n    local does not come from the registry\n" ]

let test_quiet () =
  let one = [ ("depot", [ rel "0.9.1" [] ]) ] in
  let case = installed [ ("depot", "~> 0.9") ] ~before:one ~after:one in
  let text = ok (run case "outdated") in
  expect text [ "\nAll registry dependencies are up to date.\n" ];
  reject text [ "forge deps`"; "held"; "against" ];
  (* A pre-release is not what an ordinary requirement is waiting for. *)
  publish case [ ("depot", [ rel "0.9.1" []; rel "0.10.0-rc.1" [] ]) ];
  expect (ok (run case "outdated")) [ "All registry dependencies are up to date." ];
  (* The registry does not answer for it. *)
  sh "rm -r %s/registry/api" case;
  let text = ok (run case "outdated") in
  expect text [ "unknown ("; "\nNo newer release found.\n" ]

let test_not_installed () =
  let web = ("web", [ rel "0.10.0" [ ("depot", "0.9.1") ] ]) in
  let case = installed [ ("web", "~> 0.10") ] ~before:[ web; ("depot", [ rel "0.9.1" [] ]) ] ~after:[ web; depot ] in
  sh "rm -r %s/home/.march/cas/deps/web" case;
  expect (ok (run case "outdated")) [ "Not installed, so what they ask for is not known (run `forge deps`):\n  web\n" ]

let test_deps_warning () =
  let regs = [ ("web", [ rel "0.10.0" [ ("depot", "0.9.1") ] ]); ("site", [ rel "1.0.0" [ ("web", "~> 0.10") ] ]);
               ("depot", [ rel "0.9.1" []; rel "0.10.0" [] ]) ] in
  let case = installed [ ("site", "~> 1.0"); ("depot", "0.10.0") ] ~before:regs ~after:regs in
  let line = "warning: depot 0.10.0 is installed, but web 0.10.0 (shop -> site -> web) asks for \"0.9.1\"\n" in
  let note = "  `forge deps` uses the requirement nearest" in
  expect (ok (run case "deps")) [ line ^ note ];
  expect (ok (run ~env:"FORGE_OFFLINE=1" case "deps")) [ "offline: all 3 dependencies available"; line ^ note ];
  let plain = ok (run ~env:"FORGE_MARCH_BIN=off" case "deps") in
  reject plain [ "warning"; "error" ];
  (* The project says to use another one: nothing to warn about. *)
  let toml = read (case ^ "/shop/forge.toml") in
  let drop = Str.global_replace (Str.regexp "^depot = .*\n") "" toml in
  mk (case ^ "/shop") "forge.toml" (drop ^ "\n[patch]\ndepot = { registry = \"forge\", version = \"0.10.0\" }\n");
  let text = ok (run case "deps") in
  expect text [ "depot" ];
  reject text [ "warning"; "nearest" ];
  (* Everyone agrees. *)
  mk (case ^ "/shop") "forge.toml" drop;
  reject (ok (run case "deps")) [ "warning"; "nearest" ];
  if List.assoc "depot" (locked case) <> "0.9.1" then Alcotest.fail "depot should be back at 0.9.1"

(* `forge add` installs through `forge deps`, so what it adds can clash too. *)
let test_add_warning () =
  let regs = [ ("depot", [ rel "0.9.1" []; rel "0.10.0" [] ]) ] in
  let case = installed [ ("depot", "~> 0.10") ] ~before:regs ~after:regs in
  let library name asks =
    mk (case ^ "/" ^ name) "forge.toml" (manifest name "0.3.0" asks);
    mk (case ^ "/" ^ name) ("lib/" ^ name ^ ".march")
      (Printf.sprintf "mod %s do\n  fn v() : Int do 1 end\nend\n" (String.capitalize_ascii name)) in
  library "calm" [ ("depot", any "~> 0.10") ];
  library "stuck" [ ("depot", any "0.9.1") ];
  let add name = ok (run case (Printf.sprintf "add %s --path ../%s" name name)) in
  (* An addition that the installed version suits says nothing. *)
  let text = add "calm" in
  expect text [ "added calm to [deps]"; "\ndone.\n" ];
  reject text [ "warning"; "nearest" ];
  (* This one asks for another depot: said once, and the addition is kept. *)
  let text = add "stuck" in
  expect text [ "added stuck to [deps]"; "\ndone.\n" ];
  (match List.filter (String.starts_with ~prefix:"warning:") (String.split_on_char '\n' text) with
   | [ l ] -> Alcotest.(check string) "the warning" "warning: depot 0.10.0 is installed, but stuck 0.3.0 asks for \"0.9.1\"" l
   | ls -> Alcotest.failf "forge add should warn once, not %d times:\n%s" (List.length ls) text);
  expect (read (case ^ "/shop/forge.toml")) [ "\nstuck = " ];
  if List.assoc "depot" (locked case) <> "0.10.0" then Alcotest.fail "depot should stay at 0.10.0"

let test_add_registry () =
  let regs = [ ("web", [ rel "0.9.0" []; rel "0.10.0" [ ("depot", "0.9.1") ]; rel "0.11.0-rc.1" [] ]);
               ("depot", [ rel "0.9.1" []; rel "0.10.0" [] ]);
               ("early", [ rel "1.0.0-beta.1" []; rel "1.0.0-beta.2" [] ]);
               ("solid", [ rel "1.4.2" []; { (rel "2.0.0" []) with retired = true } ]);
               ("gone", [ { (rel "1.0.0" []) with retired = true } ]);
               ("broken", [ rel "1.0.0" [ ("nowhere", "~> 1.0") ] ]) ] in
  let case = installed [ ("web", "~> 0.9") ] ~before:regs ~after:regs in
  let toml () = read (case ^ "/shop/forge.toml") and lock () = read (case ^ "/shop/forge.lock") in
  let added name want version =
    let text = ok (run case ("add " ^ name)) in
    expect text [ Printf.sprintf "added %s to [deps]: { registry = \"forge\", version = \"%s\" }" name want; "\ndone.\n" ];
    expect (toml ()) [ Printf.sprintf "\n%s = { registry = \"forge\", version = \"%s\" }" name want ];
    let got = List.assoc_opt name (locked case) in
    if got <> Some version then
      Alcotest.failf "%s should be installed at %s, not %s" name version (Option.value ~default:"nothing" got);
    text in
  (* The newest release, up to the next breaking one. *)
  reject (added "solid" "~> 1.4" "1.4.2") [ "warning" ];
  ignore (added "early" "~> 1.0.0-beta.2" "1.0.0-beta.2");
  ignore (added "depot" "~> 0.10" "0.10.0");
  (* An add that cannot be done changes nothing and says so. *)
  let refused name parts =
    let before = (toml (), lock ()) in
    let rc, text = run case ("add " ^ name) in
    if rc = 0 then Alcotest.failf "forge add %s should fail:\n%s" name text;
    expect text parts;
    reject text [ "done." ];
    if (toml (), lock ()) <> before then Alcotest.failf "forge add %s should change neither file:\n%s" name (toml ()) in
  refused "nosuch" [ "cannot add `nosuch`: registry returned HTTP 4xx" ];
  refused "gone" [ "cannot add `gone`: http://registry.test has no release of it that can be installed" ];
  refused "broken" [ "nowhere"; "`broken` was not added; forge.toml is as it was." ];
  refused "local --path ../missing" [ "`local` was not added; forge.toml is as it was." ];
  refused "solid" [ "already exists" ];
  ignore (ok (run case "deps"))

(* `forge add --force` changes the entry that is there, however it is written,
   and leaves everything else in the file as it was. *)
let test_add_force () =
  let regs = [ ("depot", [ rel "0.9.1" []; rel "0.10.0" [] ]) ] in
  let case = installed [ ("depot", "0.9.1") ] ~before:regs ~after:regs in
  List.iter (fun name ->
      mk (case ^ "/" ^ name) "forge.toml" (manifest "tool" "0.3.0" []);
      mk (case ^ "/" ^ name) "lib/tool.march" "mod Tool do\n  fn v() : Int do 1 end\nend\n") [ "one"; "two" ];
  let head = "[package]\nname = \"shop\"\nversion = \"0.1.0\"\ntype = \"app\"\n\n" in
  let forced what args before after =
    mk (case ^ "/shop") "forge.toml" (head ^ before);
    let text = ok (run case ("add " ^ args ^ " --force")) in
    expect text [ "changed "; "\ndone.\n" ];
    Alcotest.(check string) what (head ^ after) (read (case ^ "/shop/forge.toml")) in
  forced "from the registry" "depot"
    "[deps]\ndepot = { registry = \"forge\", version = \"0.9.1\" }\n"
    "[deps]\ndepot = { registry = \"forge\", version = \"~> 0.10\" }\n";
  if List.assoc "depot" (locked case) <> "0.10.0" then Alcotest.fail "depot should now be at 0.10.0";
  forced "the short form" "depot" "[deps]\ndepot = \"0.9.1\"\n"
    "[deps]\ndepot = { registry = \"forge\", version = \"~> 0.10\" }\n";
  forced "a grant, a comment and the lines around it" "tool --path ../two"
    "[deps]\n# ours\ntool = { path = \"../one\", grant = ['IO.FileRead(\"/srv, a\")', \"IO.Clock\"] }  # local\ndepot = \"0.9.1\"\n\n[dev-only-deps]\ntool = { path = \"../one\", grant = ['IO.FileRead(\"/srv, a\")', \"IO.Clock\"] }\n"
    "[deps]\n# ours\ntool = { path = \"../two\", grant = [\"IO.FileRead(\\\"/srv, a\\\")\", \"IO.Clock\"] }  # local\ndepot = \"0.9.1\"\n\n[dev-only-deps]\ntool = { path = \"../one\", grant = ['IO.FileRead(\"/srv, a\")', \"IO.Clock\"] }\n";
  forced "a table" "tool --path ../two"
    "[deps]\ndepot = \"0.9.1\"\n\n[deps.tool]\n# why\nregistry = \"forge\"\nversion = \"0.1.0\"\ngrant = [\n  \"IO.Clock\", # time\n]\n\n[test-deps]\n"
    "[deps]\ndepot = \"0.9.1\"\n\n[deps.tool]\npath = \"../two\"\n# why\ngrant = [\n  \"IO.Clock\", # time\n]\n\n[test-deps]\n";
  forced "an entry that is there twice" "tool --path ../two"
    "[deps]\ntool = { path = \"../one\" }\ndepot = \"0.9.1\"\ntool = { path = \"../two\" }\n"
    "[deps]\ntool = { path = \"../two\" }\ndepot = \"0.9.1\"\n";
  expect (read (case ^ "/shop/forge.lock")) [ "path:../two" ];
  (* With nothing to change it adds. *)
  mk (case ^ "/shop") "forge.toml" (head ^ "[deps]\ndepot = \"0.9.1\"\n");
  expect (ok (run case "add tool --path ../one --force")) [ "added tool to [deps]" ];
  (* A failed one is undone. *)
  let before = read (case ^ "/shop/forge.toml") in
  let rc, _ = run case "add tool --path ../missing --force" in
  if rc = 0 || read (case ^ "/shop/forge.toml") <> before then Alcotest.fail "a failed --force should change nothing"

let test_no_version () =
  let regs = [ ("depot", [ rel "0.9.1" []; rel "0.10.0" [] ]) ] in
  let case = installed [ ("depot", "0.9.1") ] ~before:regs ~after:regs in
  mk (case ^ "/shop") "forge.toml"
    "[package]\nname = \"shop\"\nversion = \"0.1.0\"\ntype = \"app\"\n\n[deps]\ndepot = { registry = \"forge\" }\n";
  let rc, text = run case "deps" in
  if rc = 0 then Alcotest.failf "forge deps should fail:\n%s" text;
  expect text [ "depot: the dependency does not say which version it needs; version = \"~> 0.10\" would take the newest release" ];
  reject text [ "\"*\"" ]

let () =
  let quick n f = Alcotest.test_case n `Quick f in
  Alcotest.run "forge outdated"
    [ ("generated", [ quick "against a reference and forge deps" test_generated ]);
      ("fixed", [ quick "the text, and without forge-march" test_text; quick "path dependencies" test_other_sources;
                  quick "nothing to say" test_quiet; quick "a package that is not installed" test_not_installed;
                  quick "the warning of forge deps" test_deps_warning;
                  quick "the warning of forge add" test_add_warning;
                  quick "forge add from the registry" test_add_registry;
                  quick "forge add --force" test_add_force; quick "no version" test_no_version ]) ];
  ()

(** Registry query helpers — compile the registry client, fetch a package's
    metadata, and parse its available versions.  Extracted so `forge outdated`
    (and, later, a deduplicated `forge deps`) can share one implementation.

    The registry client is a small March program (`tasks/forge_registry.march`)
    compiled to a native binary because native TLS only works compiled
    ([Registry_binary]). Each [fetch] runs it for one URL; [fetch_many] runs it
    once for a whole list, over one HTTP/2 connection. *)

type reg_version = { rv_version : string; rv_checksum : string; rv_retired : bool }

(** Registry base URL: [FORGE_REGISTRY] env var, else the public default. *)
let registry_base_url () =
  match Sys.getenv_opt "FORGE_REGISTRY" with
  | Some r when r <> "" -> r
  | _ -> "https://forgepm.org"

let no_trailing_slash s =
  let n = String.length s in
  if n > 0 && s.[n - 1] = '/' then String.sub s 0 (n - 1) else s

let metadata_url ~base name =
  Printf.sprintf "%s/api/v1/packages/%s" (no_trailing_slash base) name

let read_whole path =
  try
    let ic = open_in_bin path in
    Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      let n = in_channel_length ic in
      let b = Bytes.create n in
      really_input ic b 0 n;
      Bytes.to_string b)
  with Sys_error _ -> ""

let registry_remedy =
  "The registry cannot be queried offline. A registry dependency already in \
   forge.lock is used from the local cache; anything that needs version \
   solving or fresh metadata needs network access."

(** A working registry client ([Registry_binary.get]); do not delete it.

    Gated by [Net_gate] even though compiling is local: the client exists only
    to talk to the registry, so under offline mode reaching this point is
    already a bug, and refusing here keeps an offline `forge outdated` / `forge
    add` from spending time in a `march --compile` before failing. *)
let compile_client ?(quiet = false) () =
  match Net_gate.permit ~what:"query the package registry" ~remedy:registry_remedy with
  | Error e -> Error e
  | Ok () -> Registry_binary.get ~quiet ()

(** Fetch [url] to [out] by running the compiled client [binary]. *)
let fetch_with_stdout ~stdout ~binary ~url ~out =
  match Net_gate.permit ~what:("fetch " ^ url) ~remedy:registry_remedy with
  | Error e -> Error e
  | Ok () ->
  let env = Registry_client.fetch_env ~url ~out in
  match Registry_binary.run_with_timeout ~stdout ~timeout:30.0 ~prog:binary ~args:[] ~env () with
  | `Exited 0 -> Ok ()
  | `Exited 4 -> Error (Printf.sprintf "registry returned HTTP 4xx for %s" url)
  | `Exited 3 -> Error (Printf.sprintf "transport error fetching %s" url)
  | `Exited n -> Error (Printf.sprintf "fetch of %s failed (exit %d)" url n)
  | `Signaled n -> Error (Printf.sprintf "fetch of %s killed by signal %d" url n)
  | `Timeout -> Error (Printf.sprintf "fetch of %s timed out" url)

let fetch ~binary ~url ~out =
  fetch_with_stdout ~stdout:Unix.stdout ~binary ~url ~out

type request = { meth : string; url : string; out : string option }

(** Send all of [reqs] to one host in one run of the client, and return each
    one's HTTP status in order ([None]: no answer). A 2xx body is written to
    [out]. Never fails: this only saves time, so a caller that gets [None] or a
    bad status asks again with [fetch], which has the error messages. *)
let fetch_many ~binary reqs =
  let none = List.map (fun _ -> None) reqs in
  let plain s = String.for_all (fun c -> Char.code c > 32) s in
  if reqs = [] || not (List.for_all (fun r -> plain r.url) reqs)
  || Result.is_error
       (Net_gate.permit ~what:("fetch " ^ (List.hd reqs).url) ~remedy:registry_remedy)
  then none
  else begin
    let list = Filename.temp_file "forge_fetch_" ".list" in
    let result = Filename.temp_file "forge_fetch_" ".result" in
    Fun.protect
      ~finally:(fun () -> Registry_binary.remove list; Registry_binary.remove result)
      (fun () ->
         Out_channel.with_open_bin list (fun oc ->
             List.iter (fun r ->
                 Printf.fprintf oc "%s\t%s\t%s\n" r.meth r.url
                   (Option.value ~default:"-" r.out)) reqs);
         let env = Registry_client.fetch_many_env ~list ~result in
         (* As long as the same requests could take one at a time. *)
         let timeout = 30.0 *. float_of_int (List.length reqs) in
         match
           Registry_binary.run_with_timeout ~stdout:Unix.stdout ~timeout ~prog:binary
             ~args:[] ~env ()
         with
         | `Exited 0 ->
           let statuses =
             List.filter_map (fun line ->
                 match String.split_on_char '\t' line with
                 | [ i; st ] ->
                   (match int_of_string_opt i, int_of_string_opt st with
                    | Some i, Some st -> Some (i, st)
                    | _ -> None)
                 | _ -> None)
               (String.split_on_char '\n' (read_whole result)) in
           List.mapi (fun i _ -> List.assoc_opt i statuses) reqs
         | _ -> none)
  end

(** Extract a top-level string value for [key] from flat registry JSON. *)
let json_str_after body key =
  let needle = Printf.sprintf "\"%s\":" key in
  let nl = String.length needle and bl = String.length body in
  let rec find i =
    if i + nl > bl then None
    else if String.sub body i nl = needle then Some (i + nl)
    else find (i + 1)
  in
  match find 0 with
  | None -> None
  | Some j ->
    let j = ref j in
    while !j < bl && (body.[!j] = ' ' || body.[!j] = '\t') do incr j done;
    if !j >= bl || body.[!j] <> '"' then None
    else begin
      incr j;
      let start = !j in
      while !j < bl && body.[!j] <> '"' do incr j done;
      Some (String.sub body start (!j - start))
    end

(** Parse the `versions` array of package metadata into [reg_version]s. *)
let parse_versions body =
  let marker = "\"versions\":" in
  let ml = String.length marker and bl = String.length body in
  let rec find i =
    if i + ml > bl then None
    else if String.sub body i ml = marker then Some (i + ml)
    else find (i + 1)
  in
  match find 0 with
  | None -> []
  | Some j ->
    let j = ref j in
    while !j < bl && body.[!j] <> '[' do incr j done;
    if !j >= bl then []
    else begin
      incr j;  (* past '[' *)
      let objs = ref [] in
      let depth = ref 0 in
      let obj_start = ref (-1) in
      let stop = ref false in
      while not !stop && !j < bl do
        (match body.[!j] with
         | '{' -> if !depth = 0 then obj_start := !j; incr depth
         | '}' ->
           decr depth;
           if !depth = 0 && !obj_start >= 0 then begin
             objs := String.sub body !obj_start (!j - !obj_start + 1) :: !objs;
             obj_start := -1
           end
         | ']' when !depth = 0 -> stop := true
         | _ -> ());
        incr j
      done;
      List.filter_map (fun obj ->
          match json_str_after obj "version", json_str_after obj "checksum" with
          | Some v, Some c ->
            let retired =
              let m = "\"retired\":" in
              let rec has i =
                if i + String.length m > String.length obj then false
                else if String.sub obj i (String.length m) = m then
                  let rest = String.sub obj (i + String.length m)
                      (String.length obj - i - String.length m) in
                  String.length (String.trim rest) >= 4
                  && String.sub (String.trim rest) 0 4 = "true"
                else has (i + 1)
              in has 0
            in
            Some { rv_version = v; rv_checksum = c; rv_retired = retired }
          | _ -> None
        ) (List.rev !objs)
    end

let is_pre vs = match Resolver_version.parse vs with Ok v -> v.Resolver_version.pre <> [] | Error _ -> false

(** Newest non-retired, parseable version in [versions], by semver order.  A
    pre-release only when [pre] is set or there is nothing else: no ordinary
    requirement selects one ({!Resolver_constraint.satisfies}).
    Pure — the core comparison logic, unit-tested independently of the network. *)
let pick_latest ?(pre = false) (versions : reg_version list) : string option =
  let live = List.filter (fun v -> not v.rv_retired) versions in
  let stable = List.filter (fun v -> not (is_pre v.rv_version)) live in
  let comparable v = Result.is_ok (Resolver_version.parse v.rv_version) in
  (if pre || not (List.exists comparable stable) then live else stable)
  |> List.filter_map (fun v ->
       match Resolver_version.parse v.rv_version with Ok _ -> Some v.rv_version | Error _ -> None)
  |> List.fold_left (fun acc vs ->
       match acc with
       | None -> Some vs
       | Some best ->
         (match Resolver_version.parse best, Resolver_version.parse vs with
          | Ok b, Ok c -> if Resolver_version.compare c b > 0 then Some vs else acc
          | _ -> acc)) None

(** What to ask for when [latest] is the newest release: it and the later
    releases that should not break the project (`~> 1.4`; below 1.0 only the
    same minor, `~> 0.4`).  A pre-release is written in full, because an
    ordinary requirement does not select one. *)
let requirement_for latest =
  match Resolver_version.parse latest with
  | Error _ as e -> e
  | Ok v when v.Resolver_version.pre <> [] -> Ok ("~> " ^ Resolver_version.to_string v)
  | Ok v -> Ok (Printf.sprintf "~> %d.%d" v.Resolver_version.major v.Resolver_version.minor)

(* Answers of the registry in this run, by metadata URL. *)
let prefetched : (string, reg_version list) Hashtbl.t = Hashtbl.create 16

(** Look up every one of [names] at once, so that [available_versions] on them
    needs no request. A name that fails is left for it to ask, and report. *)
let prefetch_versions ~binary ~registry names =
  let wanted =
    List.sort_uniq compare names
    |> List.map (fun n -> metadata_url ~base:registry n)
    |> List.filter (fun u -> not (Hashtbl.mem prefetched u)) in
  if List.length wanted > 1 then begin
    let reqs =
      List.map (fun url ->
          { meth = "GET"; url; out = Some (Filename.temp_file "forge_meta_" ".json") })
        wanted in
    Fun.protect
      ~finally:(fun () ->
          List.iter (fun r -> Option.iter Registry_binary.remove r.out) reqs)
      (fun () ->
         List.iter2 (fun r status ->
             match status, r.out with
             | Some 200, Some out ->
               (match parse_versions (read_whole out) with
                | [] -> ()
                | vs -> Hashtbl.replace prefetched r.url vs)
             | _ -> ())
           reqs (fetch_many ~binary reqs))
  end

(** Drop the answers kept from this run. *)
let forget () = Hashtbl.reset prefetched

(** High-level: fetch and parse a package's available versions from [registry]
    using the already-compiled client [binary]. *)
let available_versions ~binary ~registry name =
  let url = metadata_url ~base:registry name in
  match Hashtbl.find_opt prefetched url with
  | Some vs -> Ok vs
  | None ->
    let tmp = Filename.temp_file "forge_meta_" ".json" in
    Fun.protect ~finally:(fun () -> try Sys.remove tmp with Sys_error _ -> ())
      (fun () ->
        match fetch ~binary ~url ~out:tmp with
        | Error e -> Error e
        | Ok () ->
          let vs = parse_versions (read_whole tmp) in
          if vs <> [] then Hashtbl.replace prefetched url vs;
          Ok vs)

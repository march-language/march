(** Reading a streamed HTTP response: [tcp_recv_http_headers] and
    [tcp_recv_chunked_frame].

    The C twin is in runtime/march_http.c ("Reading a streamed response").
    The two must return the same results and word every error the same;
    test/test_codegen.ml's http stream parity test compares them.  Nothing is
    kept between calls, so each reads exactly its own bytes. *)

exception Fail of string

let max_head = 65536
let max_line = 8192
let max_frame = 64 * 1024 * 1024
let in_body = "http response: connection closed inside the body"

(* [recv: timed out] is the runtime's MARCH_RECV_TIMEOUT_MSG. *)
let recv ~timeout_msg fd buf off len =
  let rec go () =
    match Unix.recv fd buf off len [] with
    | n -> n
    | exception Unix.Unix_error (Unix.EINTR, _, _) -> go ()
    | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
      raise (Fail timeout_msg)
    | exception Unix.Unix_error _ -> raise (Fail "recv failed")
  in
  go ()

(** One line without its LF or CRLF. *)
let line ~timeout_msg fd ~cap ~at_eof =
  let b = Buffer.create 32 and one = Bytes.create 1 in
  let rec go () =
    if recv ~timeout_msg fd one 0 1 = 0 then raise (Fail at_eof);
    match Bytes.get one 0 with
    | '\n' ->
      let s = Buffer.contents b in
      let n = String.length s in
      if n > 0 && s.[n - 1] = '\r' then String.sub s 0 (n - 1) else s
    | c ->
      if Buffer.length b = cap then raise (Fail "http response: line too long");
      Buffer.add_char b c;
      go ()
  in
  go ()

let hex_digit = function
  | '0' .. '9' as c -> Char.code c - 48
  | 'a' .. 'f' as c -> Char.code c - 87
  | 'A' .. 'F' as c -> Char.code c - 55
  | _ -> -1

let chunk_size l =
  let n = String.length l in
  let rec go i size =
    let d = if i < n then hex_digit l.[i] else -1 in
    if d < 0 then (i, size)
    else
      let size = (size * 16) + d in
      if size > max_frame then raise (Fail "http response: chunk larger than 64 MiB");
      go (i + 1) size
  in
  let i, size = go 0 0 in
  if i = 0 || (i < n && l.[i] <> ';' && l.[i] <> ' ' && l.[i] <> '\t') then
    raise (Fail "http response: invalid chunk size");
  size

(** One chunk's data; [""] after the last chunk and its trailer fields. *)
let chunked_frame ~timeout_msg fd : (string, string) result =
  try
    let size = chunk_size (line ~timeout_msg fd ~cap:max_line ~at_eof:in_body) in
    if size = 0 then begin
      let rec trailers total =
        match line ~timeout_msg fd ~cap:max_line ~at_eof:"" with
        | "" | exception Fail "" -> Ok ""
        | l ->
          let total = total + String.length l in
          if total > max_head then Error "http response: trailers too long"
          else trailers total
      in
      trailers 0
    end else begin
      let data = Bytes.create size in
      let rec fill got =
        if got < size then begin
          let n = recv ~timeout_msg fd data got (size - got) in
          if n = 0 then raise (Fail in_body);
          fill (got + n)
        end
      in
      fill 0;
      match line ~timeout_msg fd ~cap:2 ~at_eof:in_body with
      | "" -> Ok (Bytes.unsafe_to_string data)
      | _ | exception Fail "http response: line too long" ->
        Error "http response: chunk longer than its size"
    end
  with Fail m -> Error m

let is_ows c = c = ' ' || c = '\t'

let trim_ows s =
  let n = String.length s in
  let i = ref 0 and j = ref n in
  while !i < n && is_ows s.[!i] do incr i done;
  while !j > !i && is_ows s.[!j - 1] do decr j done;
  String.sub s !i (!j - !i)

(* The bound is the C twin's INT64_MAX / 100. *)
let content_length v =
  let len = String.length v in
  let rec go i n =
    if i = len then Some n
    else
      match v.[i] with
      | '0' .. '9' as c when n < 92233720368547758 -> go (i + 1) ((n * 10) + Char.code c - 48)
      | _ -> None
  in
  if len = 0 then None else go 0 0

(** A response head up to and including its empty line: (the head, its
    Content-Length or -1, whether the body is chunked). *)
let headers ~timeout_msg fd : (string * int * bool, string) result =
  try
    let b = Buffer.create 1024 and one = Bytes.create 1 in
    let ends_head () =
      let n = Buffer.length b in
      n >= 4 && Buffer.sub b (n - 4) 4 = "\r\n\r\n" in
    while not (ends_head ()) do
      if Buffer.length b = max_head then
        raise (Fail "http response: headers longer than 65536 bytes");
      if recv ~timeout_msg fd one 0 1 = 0 then
        raise (Fail "http response: connection closed before the end of the headers");
      Buffer.add_bytes b one
    done;
    let head = Buffer.contents b in
    let length = ref (-1) and bad = ref false and chunked = ref false in
    String.split_on_char '\n' head |> List.tl
    |> List.iter (fun l ->
        match String.index_opt l ':' with
        | None -> ()
        | Some i ->
          let v = String.sub l (i + 1) (String.length l - i - 1) in
          let v =
            let n = String.length v in
            if n > 0 && v.[n - 1] = '\r' then String.sub v 0 (n - 1) else v in
          let v = trim_ows v in
          (match String.lowercase_ascii (String.sub l 0 i) with
           | "content-length" ->
             (match content_length v with
              | Some n when !length < 0 || !length = n -> length := n
              | _ -> bad := true)
           | "transfer-encoding" ->
             let last = List.hd (List.rev (String.split_on_char ',' v)) in
             chunked := String.lowercase_ascii (trim_ows last) = "chunked"
           | _ -> ()));
    if !bad && not !chunked then Error "http response: invalid Content-Length"
    else Ok (head, !length, !chunked)
  with Fail m -> Error m

(* An old escaping closure called by newer C work must route its nested boundary
   call through the creation epoch, including a top-level function-as-value. *)
let source = {|mod ClosureEpoch do
  needs IO.Console
  needs IO.Foreign
  extern "raw" : Cap(IO.Foreign) do
    fn probe(f : Int -> Int) : Int = "closure_epoch_probe"
    fn probe_panic(f : Int -> Int) : Int = "closure_epoch_probe_panic"
  end
  fn callee(x : Int) : Int do x + 10 end
  fn forward(x : Int) : Int do callee(x) end
  fn main(c : Cap(IO.Console), f : Cap(IO.Foreign)) : Unit do
    let offset = 1
    println(int_to_string(probe(fn x -> callee(x) + offset)))
    println(int_to_string(probe(forward)))
    fn recursive(n : Int) : Int do
      if n == 0 do panic("recursive closure panic")
      else recursive(n - 1) + offset end
    end
    println("panic=" ++ int_to_string(probe_panic(recursive)))
    let mapped = native_int_arr_map(native_int_arr_make(4, 1), fn x -> x + 1)
    println("map=" ++ int_to_string(native_int_arr_get(mapped, 0)))
    let paired = native_int_arr_map2(native_int_arr_make(4, 1), native_int_arr_make(4, 2), fn (x, y) -> x + y)
    println("map2=" ++ int_to_string(native_int_arr_get(paired, 0)))
    println("fold=" ++ int_to_string(native_int_arr_fold(0, native_int_arr_make(4, 1), fn (acc, x) -> acc + x)))
    fn deep(n : Int, acc : Int) : Int do
      if n == 0 do acc else deep(n - 1, acc + offset) end
    end
    println("deep=" ++ int_to_string(deep(200000, 0)))
    fn plain(n : Int, acc : Int) : Int do
      if n == 0 do acc else plain(n - 1, acc + 1) end
    end
    println("plain=" ++ int_to_string(plain(200000, 0)))
    ()
  end
end
|}

let shim = {|
#include "march_runtime.h"
#include "march_dispatch.h"
#include "march_scheduler.h"
#include <assert.h>
#include <stdint.h>
static int64_t replacement(int64_t a, int64_t b) { (void)a; (void)b; return 999; }
int64_t closure_epoch_probe(void *clo) {
    static uint32_t epoch = 1;
    uint32_t id = 0;
    assert(march_dispatch_name_to_id("callee", &id) == 1);
    assert(id);
    ++epoch;
    assert(march_epoch_reserve(epoch) == 0);
    assert(march_dispatch_publish_epoch(id, (void *)replacement, "new", "changed ABI", 0, epoch) >= 0);
    march_epoch_advance(epoch);
    march_frame_enter(epoch);
    march_incrc(clo); /* apply consumes the call's own reference */
    void *(*apply)(void *, void *) = *(void *(**)(void *, void *))((char *)clo + 16);
    void *result = apply(clo, (void *)(uintptr_t)3); /* tagged Int 1 */
    assert(march_sched_current_epoch() == epoch);
    march_frame_leave();
    return (int64_t)(intptr_t)result >> 1;
}
/* The trampoline supplies an Int argument of 3 to exercise non-tail recursive
 * self-aliases, inside the real runtime catch boundary. */
static int64_t panic_bridge(void *thunk, int64_t ignored) {
    (void)ignored;
    void *clo = ((void **)thunk)[3];
    march_incrc(clo);
    void *(*apply)(void *, void *) = *(void *(**)(void *, void *))((char *)clo + 16);
    return (int64_t)(intptr_t)apply(clo, (void *)(uintptr_t)7);
}
int64_t closure_epoch_probe_panic(void *clo) {
    int64_t refs = march_rc_peek(clo);
    uint32_t old_epoch = (uint32_t)((march_hdr *)clo)->pad;
    int64_t pins = march_epoch_pins(old_epoch);
    march_frame_enter(march_epoch_current());
    void *mark = march_frame_mark();
    int64_t thunk[] = {INT64_MAX, 0, (int64_t)(uintptr_t)panic_bridge, (int64_t)(uintptr_t)clo};
    void *result = march_try_call_val(thunk);
    assert(((march_hdr *)result)->tag == 1);
    assert(march_frame_mark() == mark);
    assert(march_rc_peek(clo) == refs);
    assert(march_epoch_pins(old_epoch) == pins);
    march_frame_leave();
    return 1;
}
|}

let test_compiled_escape ~opt () =
  let compiler = Filename.concat (Filename.dirname Sys.executable_name) "../bin/main.exe" in
  let dir = Filename.temp_dir "hcr_closure_epoch" "" in
  let socket = Printf.sprintf "/tmp/clo-epoch-%d.sock" (Unix.getpid ()) in
  let write name contents =
    let path = Filename.concat dir name in
    Out_channel.with_open_bin path (fun oc -> output_string oc contents);
    path
  in
  Fun.protect ~finally:(fun () ->
      ignore (Sys.command ("rm -rf " ^ Filename.quote dir));
      List.iter (fun suffix -> try Sys.remove (socket ^ suffix) with Sys_error _ -> ())
        [""; ".observe"; ".shell"])
    (fun () ->
      let src = write "closure.march" source and ffi = write "shim.c" shim in
      let bin = Filename.concat dir "app" and log = Filename.concat dir "output" in
      let cmd = Printf.sprintf
        "%s --compile --opt %d --hot-reload ClosureEpoch --ffi-c %s -o %s %s > %s 2>&1"
        (Filename.quote compiler) opt (Filename.quote ffi)
        (Filename.quote bin) (Filename.quote src) (Filename.quote log) in
      let rc = Sys.command cmd in
      let read () = In_channel.with_open_bin log In_channel.input_all in
      if rc <> 0 then Alcotest.failf "closure fixture compile (%d):\n%s" rc (read ());
      let rc = Sys.command (Printf.sprintf "HOME=%s MARCH_HOT_RELOAD_SOCKET=%s %s > %s 2>&1"
        (Filename.quote dir) (Filename.quote socket)
        (Filename.quote bin) (Filename.quote log)) in
      let output = read () in
      if rc <> 0 then Alcotest.failf "closure fixture exit (%d):\n%s" rc output;
      let lines = String.split_on_char '\n' output in
      Alcotest.(check bool) "capturing closure keeps old callee" true (List.mem "12" lines);
      Alcotest.(check bool) "function-value wrapper keeps old nested callee" true (List.mem "11" lines);
      Alcotest.(check bool) "recursive panic releases apply env aliases" true (List.mem "panic=1" lines);
      Alcotest.(check bool) "specialized apply accepts null environment" true (List.mem "map=2" lines);
      Alcotest.(check bool) "specialized map2 accepts null environment" true (List.mem "map2=3" lines);
      Alcotest.(check bool) "specialized fold accepts null environment" true (List.mem "fold=4" lines);
      Alcotest.(check bool) "capturing recursive apply stays tail recursive" true (List.mem "deep=200000" lines);
      Alcotest.(check bool) "capture-free recursive apply stays tail recursive" true (List.mem "plain=200000" lines))

(* HttpServer calls one pipeline closure, built at boot, for every request.
   Each request is fresh work (march_work_fresh_enter), so a deploy that keeps
   a function's ABI reaches the next request, on both server paths.  Before
   this, a hot deploy never changed what a running server answered. *)
let http_source = {|mod FreshHttp do
  needs IO.Process
  needs IO.NetListen
  needs IO.Foreign
  extern "raw" : Cap(IO.Foreign) do
    fn deploy_same_abi() : Int = "fresh_http_deploy_same_abi"
  end

  fn env_int(name) do
    match Authority.must(Process.env(name)) do
    Some(s) ->
      match string_to_int(s) do
      Some(n) -> n
      None -> 0
      end
    None -> 0
    end
  end

  fn render(n : Int) : Int do n + 10 end

  fn handle(conn) do
    match HttpServer.path_info(conn) do
    Cons("deploy", Nil) -> conn |> HttpServer.text(200, int_to_string(deploy_same_abi()))
    _ -> conn |> HttpServer.text(200, int_to_string(render(1)))
    end
  end

  fn main() needs IO.NetListen, IO.Process, IO.Foreign do
    Authority.must(HttpServer.new(env_int("MARCH_TEST_HTTP_PORT"))
    |> HttpServer.plug(fn conn -> handle(conn))
    |> HttpServer.listen())
  end
end
|}

let http_shim = {|
#include "march_runtime.h"
#include "march_dispatch.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
static int64_t replacement(int64_t n) { (void)n; return 77; }
/* A deploy of a new render with the running one's ABI, as forge deploy hot
   activates it: a new epoch, published, then made current. */
int64_t fresh_http_deploy_same_abi(void) {
    uint32_t id = 0, v = 0;
    if (march_dispatch_name_to_id("render", &id) != 1
            && march_dispatch_name_to_id("FreshHttp.render", &id) != 1) return -1;
    if (!march_dispatch_enter(id, &v)) return -2;
    char sig[65];
    snprintf(sig, sizeof sig, "%s", march_dispatch_sig_hash(id, v));
    march_dispatch_leave(id, v);
    if (!sig[0]) return -3;
    uint32_t epoch = march_epoch_next(march_epoch_current());
    if (march_epoch_reserve(epoch) != 0) return -4;
    if (march_dispatch_publish_epoch(id, (void *)replacement, "new", sig, 0, epoch) < 0) return -5;
    march_epoch_advance(epoch);
    return (int64_t)epoch;
}
|}

let http_get port path =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> try Unix.close s with Unix.Unix_error _ -> ())
    (fun () ->
      Unix.setsockopt_float s Unix.SO_RCVTIMEO 5.;
      Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
      let req = Printf.sprintf
        "GET %s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n" path in
      ignore (Unix.write_substring s req 0 (String.length req));
      let buf = Buffer.create 256 and chunk = Bytes.create 4096 in
      let rec loop () =
        match Unix.read s chunk 0 4096 with
        | 0 -> ()
        | n -> Buffer.add_subbytes buf chunk 0 n; loop ()
      in
      loop ();
      let resp = Buffer.contents buf in
      match Str.bounded_split (Str.regexp_string "\r\n\r\n") resp 2 with
      | [ _; body ] -> body
      | _ -> Alcotest.failf "GET %s: malformed response %S" path resp)

let rec wait_listening port deadline =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  let ok = (try Unix.connect s (Unix.ADDR_INET (Unix.inet_addr_loopback, port)); true
            with Unix.Unix_error _ -> false) in
  Unix.close s;
  if ok then ()
  else if Unix.gettimeofday () > deadline then Alcotest.fail "server never started listening"
  else (Unix.sleepf 0.05; wait_listening port deadline)

let free_port () =
  let s = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.bind s (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
  let port = match Unix.getsockname s with Unix.ADDR_INET (_, p) -> p | _ -> 0 in
  Unix.close s;
  port

let test_http_fresh_work () =
  let compiler = Filename.concat (Filename.dirname Sys.executable_name) "../bin/main.exe" in
  let dir = Filename.temp_dir "hcr_http_fresh" "" in
  let write name contents =
    let path = Filename.concat dir name in
    Out_channel.with_open_bin path (fun oc -> output_string oc contents);
    path
  in
  Fun.protect ~finally:(fun () -> ignore (Sys.command ("rm -rf " ^ Filename.quote dir)))
    (fun () ->
      let src = write "fresh.march" http_source and ffi = write "shim.c" http_shim in
      let bin = Filename.concat dir "app" and log = Filename.concat dir "compile.log" in
      let rc = Sys.command (Printf.sprintf
        "%s --compile --opt 2 --hot-reload FreshHttp --ffi-c %s -o %s %s > %s 2>&1"
        (Filename.quote compiler) (Filename.quote ffi)
        (Filename.quote bin) (Filename.quote src) (Filename.quote log)) in
      if rc <> 0 then
        Alcotest.failf "fresh-work fixture compile (%d):\n%s" rc
          (In_channel.with_open_bin log In_channel.input_all);
      List.iter (fun evloop ->
          let port = free_port () in
          let socket = Printf.sprintf "/tmp/http-fresh-%d-%s.sock" (Unix.getpid ()) evloop in
          let out = Filename.concat dir ("server-" ^ evloop ^ ".log") in
          let fd = Unix.openfile out [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC ] 0o644 in
          let env = Array.append (Unix.environment ()) [|
            "HOME=" ^ dir; "MARCH_HOT_RELOAD_SOCKET=" ^ socket;
            "MARCH_HTTP_EVLOOP=" ^ evloop;
            Printf.sprintf "MARCH_TEST_HTTP_PORT=%d" port |] in
          let pid = Unix.create_process_env bin [| bin |] env Unix.stdin fd fd in
          Unix.close fd;
          Fun.protect ~finally:(fun () ->
              (try Unix.kill pid Sys.sigkill with Unix.Unix_error _ -> ());
              ignore (Unix.waitpid [] pid);
              List.iter (fun suffix -> try Sys.remove (socket ^ suffix) with Sys_error _ -> ())
                [""; ".observe"; ".shell"])
            (fun () ->
              wait_listening port (Unix.gettimeofday () +. 20.);
              let label s = Printf.sprintf "%s (MARCH_HTTP_EVLOOP=%s)" s evloop in
              Alcotest.(check string) (label "boot code before the deploy") "11" (http_get port "/");
              let epoch = http_get port "/deploy" in
              if int_of_string_opt epoch = None || int_of_string epoch <= 1 then
                Alcotest.failf "deploy shim failed: %s" epoch;
              Alcotest.(check string) (label "next request runs the deployed render")
                "77" (http_get port "/");
              Alcotest.(check string) (label "and keeps running it") "77" (http_get port "/")))
        [ "1"; "0" ])

let tests =
  [ Alcotest.test_case "HTTP requests run the newest same-ABI code (fresh work)"
      `Slow test_http_fresh_work;
    Alcotest.test_case "escaping closures, panic cleanup and deep tail recursion (opt 2)"
      `Slow (test_compiled_escape ~opt:2);
    Alcotest.test_case "escaping closures, panic cleanup and deep tail recursion (opt 0)"
      `Slow (test_compiled_escape ~opt:0) ]

# `[P1]` Compiled `HttpTransport.stream_request_on` always panics (2026-12-22)

Found while checking `Host` headers
(`specs/progress/2026-12-22-http-client-host-header-port.md`); it was so before that change. Against
any server, a compiled

```march
HttpTransport.stream_request_on(s, req, fn chunk -> println(chunk))
```

sends the request, then panics with "no pattern of this `match` matched" in
`HttpTransport.stream_send_on`. The interpreter works.

`recv_headers_on` (`stdlib/http_transport.march`) matches the result of `tcp_recv_http_headers` as
`Ok((headers, content_length, is_chunked))`, which is what the interpreter returns.
`march_tcp_recv_http_headers` (`runtime/march_http.c`) returns `Ok(String)`, and
`lib/tir/llvm_builtins.ml` declares it `Result(String, String)`, so compiled code reads a string as a
tuple. `HttpClient`'s streaming calls go through the same function.

Fix: make the C function return the interpreter's triple (Content-Length, and whether the body is
chunked), correct the declared type, check what happens to body bytes read past the headers, and add
a compiled test against a live server with a Content-Length body and a chunked one.

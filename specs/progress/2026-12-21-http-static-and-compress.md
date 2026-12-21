# HttpStatic and HttpCompress: step 8 of the HTTP/2 plan (P4, P5, P8)

Date: 2026-12-21. Plan: `specs/plans/http2-http3-udp-plan.md`, step 8; todo:
`specs/todos/2026-12-14-http-server-arena-prerequisites.md`.

HTTP Arena requires compression and static-file serving to come from the
framework's own middleware, so both moved into the stdlib.

## What landed

- `stdlib/http_compress.march`, `HttpCompress.wrap(plug)` and
  `HttpCompress.response(conn)`: a 2xx response (not 204/206) of a
  compressible type, 256 bytes or more, with no Content-Encoding yet, is
  compressed with zstd, brotli or gzip (`Compress.best_encoding`). Every such
  response gets `Vary: Accept-Encoding`; a strong ETag on a compressed copy is
  made weak. An encoder error, or output no smaller than the input, sends the
  body as it is.
- `stdlib/http_static.march`, `HttpStatic.serve`, `serve_with_prefix`,
  `serve_indexed`: ported from Bastion's `Static`. Changes from Bastion's:
  - the ETag is size and mtime from `File.stat`, so a matching `If-None-Match`
    gets 304 without reading the file (Bastion read the whole file first);
  - `.br`/`.gz` siblings, each with its own ETag, and `Vary` when one exists;
  - only `GET` and `HEAD` are answered;
  - the production file listing is `serve_indexed`, chosen by the caller,
    instead of reading `MARCH_ENV` (which would add `IO.Process` to the
    module's `needs`, and every importer's).
- `HttpServer.put_resp_body` and `HttpServer.delete_resp_header`, which
  `HttpCompress` uses to rewrite a sent response.
- Both modules are in `lib/modules/stdlib_manifest.ml` after `uri.march`.

## Tests

- `test/stdlib/test_http_compress.march` (19) and
  `test/stdlib/test_http_static.march` (20): interpreted (`march test`) and
  compiled (`--compile --test`), both green; dune rules run both forms.
- `test_http2` (`test/test_https_native.ml`): the listeners server serves
  `/static` with `HttpStatic` and `/json` with `HttpCompress`; curl over h2
  checks the static file, its brotli sibling, a gzip response, and that
  `--compressed` decodes the JSON. P8: 64 KiB of every byte value echoes back
  exactly through a March handler over h2, h2c and HTTP/1.1.

## Found on the way

- `File`'s `FileStat` and `FileKind` constructors must be written qualified
  (`File.FileStat`), or the stdlib typecheck ratchet (`entry_mod_qual_erasure`)
  counts the module as failing to check; it still ran.
- A qualified nullary constructor in a pattern (`File.FileStat(_, File.Directory,
  _, _)`) appears to bind a variable instead of matching: the next arm is
  reported unreachable. `HttpStatic` compares the kind with `==`, as
  `test/stdlib/test_file.march` does. Not investigated further.

## Not done

- Bastion wrapping `HttpStatic` and adding `HttpCompress` to its generated
  pipeline (B4, B5): in the Bastion repo, after a March release.
- Range requests; a streamed (not read-whole) file body.
- Compression levels are the codecs' defaults; tune with h2load on the Linux
  benchmark machine.

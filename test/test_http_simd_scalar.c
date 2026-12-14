/* test/test_http_simd_scalar.c — the HTTP parser compiled with SIMD off.
 *
 * test_http_simd.c links this next to the normal build of
 * march_http_parse_simd.c and checks that the SIMD (SSE4.2 or NEON) and
 * scalar scanners parse every input identically. */
#define MARCH_HTTP_FORCE_SCALAR 1
#define march_http_parse_request_simd scalar_http_parse_request
#define march_http_parse_pipelined    scalar_http_parse_pipelined
#define march_http_simd_available     scalar_http_simd_available
#define march_http_body_copy          scalar_http_body_copy
#include "../runtime/march_http_parse_simd.c"

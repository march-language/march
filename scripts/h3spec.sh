#!/usr/bin/env bash
# Run the h3spec conformance suite (QUIC and HTTP/3 error cases) against a
# compiled March server.
#
#   scripts/h3spec.sh
#   H3SPEC=/path/to/h3spec scripts/h3spec.sh   # use this binary, no download
#   MARCH_BIN=/path/to/main.exe scripts/h3spec.sh
#
# The server is test/h3/server.march.  The cases that fail must be exactly the
# three in KNOWN below; one that starts to pass fails the run too, so that it is
# taken off the list.  They are nghttp3's, which is vendored unchanged.  The one
# 0-RTT case is pending, because the server offers no 0-RTT.
#
# Needs OpenSSL 3.5 or later (3.x); MARCH_OPENSSL_PREFIX=DIR names one that is not
# the system's.  Without it, or where h3spec has no release, prints SKIP, or fails
# when QUIC_REQUIRE=1.
#
# h3spec is pinned: version and SHA-256 below, downloaded from its GitHub release
# into ~/.cache/march-h3spec/ on first use.
set -euo pipefail

H3SPEC_VERSION=0.1.15
SHA_linux=c3c5f497153f4ba81f82023791ba7f9a4bc46d4141211e614196f141c5996830

# - The first is optional: "a receiver MAY treat" it as an error (RFC 9114, 7.2.4).
# - The second closes the connection, with H3_FRAME_UNEXPECTED for H3_ID_ERROR.
# - The third is a GOAWAY that claims 1 GB.  Nothing of it is buffered, which is
#   what the RFC is after; h3spec wants the connection closed for it.
KNOWN='HTTP/3 servers MUST NOT buffer an over-long frame on a control stream [HTTP/3 7.1]
HTTP/3 servers MUST send H3_ID_ERROR if CANCEL_PUSH names a push ID not allowed [HTTP/3 7.2.3]
HTTP/3 servers treats a repeated setting identifier as an error whatever its value [HTTP/3 7.2.4]'

root=$(cd "$(dirname "$0")/.." && pwd)
march=${MARCH_BIN:-$root/_build/default/bin/main.exe}
[ -x "$march" ] || { echo "h3spec.sh: no compiler at $march (dune build --root . bin/main.exe @test/stage-source-trees)" >&2; exit 2; }
case $march in /*) ;; *) march=$PWD/$march ;; esac
skip() { echo "SKIP h3spec: $*"; if [ "${QUIC_REQUIRE:-0}" = 1 ]; then exit 1; fi; exit 0; }

h3spec=${H3SPEC:-}
if [ -z "$h3spec" ]; then
  [ "$(uname -sm)" = "Linux x86_64" ] || skip "no pinned release for $(uname -sm); set H3SPEC"
  cache=${XDG_CACHE_HOME:-$HOME/.cache}/march-h3spec/$H3SPEC_VERSION
  h3spec=$cache/h3spec
  if [ ! -x "$h3spec" ]; then
    mkdir -p "$cache"
    url=https://github.com/kazu-yamamoto/h3spec/releases/download/v$H3SPEC_VERSION/h3spec-linux-x86_64
    curl -fsSL --retry 3 -o "$h3spec.part" "$url"
    got=$(sha256sum "$h3spec.part" | cut -d' ' -f1)
    if [ "$got" != "$SHA_linux" ]; then
      rm -f "$h3spec.part"
      echo "h3spec.sh: checksum mismatch for $url: got $got, want $SHA_linux" >&2; exit 2
    fi
    chmod +x "$h3spec.part"; mv "$h3spec.part" "$h3spec"
  fi
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/march-h3spec.XXXXXX")
srv=
trap '[ -z "$srv" ] || { kill -9 $srv; wait $srv; } 2>/dev/null || true; rm -rf "$work"' EXIT
cd "$work"
if ! "$march" --compile -o server "$root/test/h3/server.march" >compile.log 2>&1; then
  if grep -q '^march: HttpServer.http3 is used, but' compile.log; then skip "$(grep '^march: HttpServer.http3 is used' compile.log)"; fi
  cat compile.log >&2; exit 1
fi
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -keyout key.pem -out cert.pem \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>openssl.log || { cat openssl.log >&2; exit 1; }
read -r port tls2 clear < <(python3 -c '
import socket
ss = [socket.socket() for _ in range(3)]
for s in ss: s.bind(("127.0.0.1", 0))
print(*[s.getsockname()[1] for s in ss])')
H3_PORT=$port H3_TLS2_PORT=$tls2 H3_CLEAR_PORT=$clear H3_STATIC=$work H3_CERT=cert.pem H3_KEY=key.pem ./server >server.log 2>&1 &
srv=$!
up() { curl -s --cacert cert.pem --resolve "localhost:$port:127.0.0.1" -o /dev/null "https://localhost:$port/meta"; }
for _ in $(seq 100); do up && grep -q 'HTTP/3 on UDP port' server.log && break; sleep 0.1; done
up || { cat server.log >&2; echo "h3spec.sh: the server never came up" >&2; exit 1; }

echo "== h3spec $H3SPEC_VERSION"
status=0
# Not "localhost": that can be ::1, and the server listens on IPv4.  h3spec colours
# what it prints when it sees GitHub Actions, and the lines below read it.
env -u GITHUB_ACTIONS timeout 300 "$h3spec" -n 127.0.0.1 "$port" >out.txt 2>&1 || true   # it fails: KNOWN
summary=$(grep -E '^[0-9]+ examples, ' out.txt || true)
sed -nE 's/^  [0-9]+\) //p' out.txt | LC_ALL=C sort >failed.txt
# The count guards against a run that stops early and says nothing.
if [ "$summary" != "86 examples, 3 failures, 1 pending" ] || ! diff <(echo "$KNOWN") failed.txt >diff.txt; then
  status=1; cat out.txt; echo "h3spec: FAILED (${summary:-no summary}); against the known failures:" >&2
  cat diff.txt >&2 2>/dev/null || true
elif ! up; then
  status=1; echo "h3spec.sh: the server does not answer after the run:" >&2; tail -n 40 server.log >&2
else
  echo "$summary"
fi
exit $status

#!/usr/bin/env bash
# Run the h2spec HTTP/2 conformance suite against a compiled March server.
#
#   scripts/h2spec.sh               # every h2spec test, --strict, over TLS and h2c
#   H2SPEC=/path/to/h2spec scripts/h2spec.sh   # use this binary, no download
#   MARCH_BIN=/path/to/main.exe scripts/h2spec.sh
#
# It compiles test/h2spec/server.march (an HTTPS main port, a TLS listener
# offering h2 by ALPN and an HTTP/2-only cleartext port), makes a throwaway
# self-signed certificate, and runs h2spec with --strict (the RFC's SHOULDs
# too) against the TLS port and the h2c port.  Any failed case is red; the
# failures are printed, and the JUnit reports are kept in $H2SPEC_OUT (or the
# work dir).
#
# h2spec itself is pinned: version and SHA-256 below, downloaded from its
# GitHub release into ~/.cache/march-h2spec/ on first use.  Releases exist for
# x86_64 only (Apple silicon runs the darwin one under Rosetta).
#
# CI: the `h2spec` job in .github/workflows/ci.yml, on pull requests that touch
# the HTTP server, HTTP/2, TLS or this script (the h2spec-gate job decides).
set -euo pipefail

H2SPEC_VERSION=2.6.0
SHA_linux=157ee0de702e01ad40e752dbf074b366027e550c8e7504f9450da2809e279318
SHA_darwin=981cb9f90a6f5e36300063022bd4eb7438d3dcf66d63a146a8541359697d1601

root=$(cd "$(dirname "$0")/.." && pwd)
march=${MARCH_BIN:-$root/_build/default/bin/main.exe}
[ -x "$march" ] || { echo "h2spec.sh: no compiler at $march (dune build --root . bin/main.exe)" >&2; exit 2; }
command -v openssl >/dev/null || { echo "h2spec.sh: needs openssl" >&2; exit 2; }

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

fetch_h2spec() {
  local os sha cache tarball url
  case "$(uname -s)" in
    Linux)  os=linux;  sha=$SHA_linux ;;
    Darwin) os=darwin; sha=$SHA_darwin ;;
    *) echo "h2spec.sh: no h2spec release for $(uname -s); set H2SPEC" >&2; exit 2 ;;
  esac
  cache=${XDG_CACHE_HOME:-$HOME/.cache}/march-h2spec/$H2SPEC_VERSION
  if [ ! -x "$cache/h2spec" ]; then
    mkdir -p "$cache"
    tarball="$cache/h2spec_${os}_amd64.tar.gz"
    url="https://github.com/summerwind/h2spec/releases/download/v$H2SPEC_VERSION/h2spec_${os}_amd64.tar.gz"
    curl -fsSL --retry 3 -o "$tarball" "$url"
    local got; got=$(sha256 "$tarball")
    if [ "$got" != "$sha" ]; then
      rm -f "$tarball"
      echo "h2spec.sh: checksum mismatch for $url: got $got, want $sha" >&2; exit 2
    fi
    tar -xzf "$tarball" -C "$cache" h2spec
    rm -f "$tarball"
  fi
  echo "$cache/h2spec"
}

h2spec=${H2SPEC:-$(fetch_h2spec)}

work=$(mktemp -d "${TMPDIR:-/tmp}/march-h2spec.XXXXXX")
out=${H2SPEC_OUT:-$work}
mkdir -p "$out"
server_pid=
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi
  [ -n "${H2SPEC_KEEP:-}" ] || rm -rf "$work"
}
trap cleanup EXIT

# Three free ports, picked by the kernel.
read -r main_port tls_port h2c_port < <(python3 -c '
import socket
ss = [socket.socket() for _ in range(3)]
for s in ss: s.bind(("127.0.0.1", 0))
print(*[s.getsockname()[1] for s in ss])
for s in ss: s.close()')

openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=localhost -days 2 \
  -keyout "$work/key.pem" -out "$work/cert.pem" 2>/dev/null

# A private HOME: the compile cache lives under it, not the caller's.  The
# runtime is this checkout's own runtime/, not dune's staged copy (which a
# targeted `dune build bin/main.exe` does not refresh).
MARCH_RUNTIME_DIR=${MARCH_RUNTIME_DIR:-$root/runtime} HOME="$work/home" "$march" --compile -o "$work/server" "$root/test/h2spec/server.march" >"$work/compile.log" 2>&1 \
  || { cat "$work/compile.log" >&2; echo "h2spec.sh: the server did not compile" >&2; exit 1; }

H2SPEC_MAIN_PORT=$main_port H2SPEC_TLS_PORT=$tls_port H2SPEC_H2C_PORT=$h2c_port \
H2SPEC_CERT="$work/cert.pem" H2SPEC_KEY="$work/key.pem" \
  "$work/server" >"$work/server.log" 2>&1 &
server_pid=$!

# Ready when both listeners accept.
ready=0
for _ in $(seq 1 100); do
  if curl -s --max-time 1 --http2-prior-knowledge -o /dev/null "http://127.0.0.1:$h2c_port/" \
     && curl -sk --max-time 1 -o /dev/null "https://127.0.0.1:$tls_port/"; then ready=1; break; fi
  kill -0 "$server_pid" 2>/dev/null || break
  sleep 0.1
done
if [ "$ready" != 1 ]; then
  cat "$work/server.log" >&2; echo "h2spec.sh: the server never came up" >&2; exit 1
fi

status=0
run() {   # run LABEL ARGS...
  local label=$1; shift
  echo "== h2spec $H2SPEC_VERSION --strict over $label"
  if "$h2spec" --strict -h 127.0.0.1 -o 5 -j "$out/h2spec-$label.xml" "$@" >"$work/$label.txt" 2>&1; then
    tail -n 1 "$work/$label.txt"
  else
    status=1
    if grep -q '^Failures:' "$work/$label.txt"; then
      sed -n '/^Failures:/,$p' "$work/$label.txt"   # ends with the summary line
    else
      cat "$work/$label.txt"                        # h2spec itself failed
    fi
  fi
}
run h2c -p "$h2c_port"
run tls -p "$tls_port" -t -k

if ! kill -0 "$server_pid" 2>/dev/null; then
  status=1; echo "h2spec.sh: the server died during the run:" >&2; cat "$work/server.log" >&2
fi
[ "$status" = 0 ] && echo "h2spec: all passed" || echo "h2spec: FAILED" >&2
exit "$status"

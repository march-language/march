#!/bin/sh
# check-forge-march.sh -- prove that a release archive's forge runs its
# forge-march.
#
# Usage: scripts/check-forge-march.sh DIST
#
# Asks DIST/bin/forge the questions that only forge-march can answer
# (`tree --cycles`, `why --explain`) about a small project with a dependency
# cycle, and requires both answers and the program DIST/libexec/forge-march.
# Plain POSIX sh and no compiler: build.yml also runs it in bare alpine and
# debian containers, with DIST mounted read-only.
set -eu

[ $# -eq 1 ] || { sed -n '2,11p' "$0" >&2; exit 2; }
dist="$(cd "$1" && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home"
mkdir -p "$HOME"
unset FORGE_MARCH_BIN 2>/dev/null || true

manifest() { # NAME TYPE [DEP]
  mkdir -p "$work/$1/lib"
  {
    printf '[package]\nname = "%s"\nversion = "0.1.0"\ntype = "%s"\n\n[deps]\n' "$1" "$2"
    [ $# -lt 3 ] || printf '%s = { path = "../%s" }\n' "$3" "$3"
  } > "$work/$1/forge.toml"
}
manifest app app bastion
manifest bastion lib depot
manifest depot lib bastion
cd "$work/app"

fail=0
ask() { # WANT ARGS...
  want="$1"; shift
  if ! out="$(FORGE_MARCH_TRACE=1 "$dist/bin/forge" "$@" 2>&1)"; then
    echo "check-forge-march: \`forge $*\` failed:" >&2
    printf '%s\n' "$out" >&2; fail=1; return
  fi
  for part in "running $dist/libexec/forge-march" "$want"; do
    case "$out" in
      *"$part"*) ;;
      *) echo "check-forge-march: \`forge $*\` did not print '$part':" >&2
         printf '%s\n' "$out" >&2; fail=1; return ;;
    esac
  done
  echo "  ok: forge $*"
}
ask "bastion" tree --cycles
ask "reaches(app, depot)" why --explain depot
exit $fail

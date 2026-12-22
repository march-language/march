#!/usr/bin/env bash
# Point apt at Ubuntu mirrors outside ubuntu.com when the runner's default
# mirror does not resolve.
#
# Why: on 2026-11-11 Canonical's authoritative nameservers went unreachable.
# Every `apt-get install` on a GitHub ubuntu-24.04 runner (ours, and the one
# inside ocaml/setup-ocaml) then spent about a minute per package on
# "Temporary failure resolving 'azure.archive.ubuntu.com'" until the job hit
# its timeout. All three hosts in the image's /etc/apt/apt-mirrors.txt are
# under ubuntu.com, so apt's own mirror fallback did not help.
#
# What it does: nothing on a non-Linux runner, and nothing while the configured
# mirror resolves. Otherwise it rewrites the mirror list (amd64 image) and any
# direct ubuntu.com URI in ubuntu.sources (arm64 image) to university and
# kernel.org mirrors, then refreshes the package lists.
#
# Three more things, each for a way `Set up toolchain` failed in December 2026
# (7 of 36 failed CI jobs in two days, every one a red run for no fault of the
# change under test):
#
#   - Vendor repositories are switched off. The runner image ships apt sources
#     for packages.microsoft.com and others that no job here installs from;
#     when one answered 403, `apt-get update` exited 100 and the job with it.
#     Each file is renamed to <name>.disabled, which apt ignores silently.
#   - apt retries a failed download three times and gives up on a connection
#     that sends nothing for 30 s.
#   - A mirror that resolves but trickles counts as down. One run got ~60 kB/s
#     from azure.archive.ubuntu.com and spent its whole 40-minute setup budget
#     downloading compilers. The probe fetches one package index (~1.5 MB) and
#     takes the fallback path only if that TIMES OUT (curl exit 28): any other
#     failure of the probe itself changes nothing.
#
# A mirror can also pass the probe and slow down afterwards (2026-12-22: ~20
# kB/s, a whole 30-minute setup budget). So the packages the job is about to
# install, named in APT_PREFETCH, are downloaded here first, under a time limit
# (APT_PREFETCH_SECONDS, default 180; a healthy mirror takes well under a
# minute). Running out of time counts as a slow mirror. Nothing is installed:
# the job's own `apt-get install` finds the files in apt's cache. Any other
# prefetch failure changes nothing.
#
# APT_MIRROR_FALLBACK_FORCE=1 takes the fallback path even when the default
# mirror is fine (for testing the fallback itself). APT_MIRROR_PROBE_SECONDS
# (default 15) is the probe's time limit.
set -u

[ "$(uname -s)" = Linux ] || exit 0
command -v apt-get > /dev/null || exit 0

for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
  [ -f "$f" ] || continue
  [ "$(basename "$f")" = ubuntu.sources ] && continue
  echo "switching off the vendor apt source $f for this job"
  sudo mv "$f" "$f.disabled"
done

printf '%s\n' 'Acquire::Retries "3";' 'Acquire::http::Timeout "30";' 'Acquire::https::Timeout "30";' \
  | sudo tee /etc/apt/apt.conf.d/80march-ci-acquire > /dev/null

mirror_file=/etc/apt/apt-mirrors.txt
sources_file=/etc/apt/sources.list.d/ubuntu.sources

case "$(dpkg --print-architecture)" in
  amd64 | i386)
    probe=archive.ubuntu.com
    mirrors=(
      http://mirrors.edge.kernel.org/ubuntu/
      http://mirror.math.princeton.edu/pub/ubuntu/
      http://mirrors.mit.edu/ubuntu/
    )
    ;;
  *)
    probe=ports.ubuntu.com
    mirrors=(
      http://mirrors.mit.edu/ubuntu-ports/
      http://mirror.csclub.uwaterloo.ca/ubuntu-ports/
      http://mirrors.ocf.berkeley.edu/ubuntu-ports/
    )
    ;;
esac

# The host apt will actually try first, when the image names one.
if [ -s "$mirror_file" ]; then
  first=$(sed -nE 's#^https?://([^/[:space:]]+).*#\1#p' "$mirror_file" | head -n 1)
  [ -n "$first" ] && probe=$first
fi

resolves() {
  local _
  for _ in 1 2 3; do
    timeout 10 getent hosts "$1" > /dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

# The archive root apt downloads from: the image's mirror list (amd64), else
# the first URI in ubuntu.sources (arm64), else the stock host.
base=""
[ -s "$mirror_file" ] && base=$(sed -nE 's#^(https?://[^[:space:]]+).*#\1#p' "$mirror_file" | head -n 1)
[ -z "$base" ] && [ -f "$sources_file" ] \
  && base=$(sed -nE 's#^URIs:[[:space:]]*(https?://[^[:space:]]+).*#\1#p' "$sources_file" | head -n 1)
[ -z "$base" ] && base="http://$probe/ubuntu/"
base="${base%/}/"
codename=$(. /etc/os-release 2> /dev/null && echo "${VERSION_CODENAME:-noble}")

# True only when the index download hits its time limit.
trickles() {
  curl -fsS -m "${APT_MIRROR_PROBE_SECONDS:-15}" -o /dev/null \
    "${base}dists/${codename}/main/binary-$(dpkg --print-architecture)/Packages.xz"
  [ $? -eq 28 ]
}

# Download APT_PREFETCH's packages into apt's cache. Returns 1 only when the
# time limit ran out.
prefetch() {
  local rc attempt limit=${APT_PREFETCH_SECONDS:-180} pkgs
  read -r -a pkgs <<< "${APT_PREFETCH:-}"
  [ "${#pkgs[@]}" -gt 0 ] || return 0
  for attempt in 1 2; do
    sudo timeout -k 10 "$limit" apt-get install -y --download-only "${pkgs[@]}"
    rc=$?
    case $rc in
      0) return 0 ;;
      124 | 137) return 1 ;;
    esac
    # The image's package lists may name versions the mirror has replaced.
    [ "$attempt" = 1 ] || break
    sudo timeout -k 10 "$limit" apt-get update
    case $? in 124 | 137) return 1 ;; esac
  done
  echo "could not download the packages ahead of time (apt-get exit $rc); the install step will try again."
  return 0
}

why="does not resolve"
if [ "${APT_MIRROR_FALLBACK_FORCE:-0}" != 1 ] && resolves "$probe"; then
  if ! trickles; then
    if prefetch; then
      echo "apt mirror $probe resolves and answers; leaving apt as it is."
      exit 0
    fi
    why="is too slow (the job's packages took over ${APT_PREFETCH_SECONDS:-180} s to download)"
  else
    why="is too slow (a ~1.5 MB index took over ${APT_MIRROR_PROBE_SECONDS:-15} s)"
  fi
  echo "apt mirror $probe $why; trying the fallback mirrors."
fi

# Try the fallbacks in order. One counts only when it answers AND a full
# package-list refresh from it finishes, under a hard time limit: a mirror
# that accepts the connection and then stalls must not cost the job's timeout
# either (seen with one of these during the outage).
point_apt_at() {
  local chosen=$1 m n=2
  if [ -f "$mirror_file" ]; then
    {
      printf '%s\tpriority:1\n' "$chosen"
      for m in "${mirrors[@]}"; do
        [ "$m" = "$chosen" ] && continue
        printf '%s\tpriority:%d\n' "$m" "$n"
        n=$((n + 1))
      done
    } | sudo tee "$mirror_file" > /dev/null
  fi
  if [ -f "$sources_file" ]; then
    sudo sed -i -E \
      "s#^(URIs:[[:space:]]*)https?://[a-z0-9.-]+/(pub/)?ubuntu(-ports)?/?[[:space:]]*\$#\1${chosen}#" \
      "$sources_file"
  fi
}

# Keep what the image shipped, to put back if no fallback works.
backup=$(mktemp -d)
[ -f "$mirror_file" ] && cp "$mirror_file" "$backup/mirrors"
[ -f "$sources_file" ] && cp "$sources_file" "$backup/sources"

# Only Ubuntu's own archive is refreshed (a PPA or vendor repo keeps the lists
# the image shipped), and a failure to fetch counts as a failure.
refresh=(apt-get update
  -o Dir::Etc::sourcelist="$sources_file" -o Dir::Etc::sourceparts=/dev/null
  -o APT::Get::List-Cleanup=0 -o APT::Update::Error-Mode=any
  -o Acquire::Retries=1 -o Acquire::http::Timeout=20)

for m in "${mirrors[@]}"; do
  curl -fsS -m 20 -o /dev/null "${m}dists/noble/InRelease" || continue
  point_apt_at "$m"
  if sudo timeout -k 10 240 "${refresh[@]}"; then
    if prefetch; then
      echo "::warning::apt is using the fallback mirror $m for this job (default mirror $probe $why)."
      exit 0
    fi
  fi
  echo "fallback mirror $m did not finish a package-list refresh or the package downloads in time; trying the next."
done

[ -f "$backup/mirrors" ] && sudo cp "$backup/mirrors" "$mirror_file"
[ -f "$backup/sources" ] && sudo cp "$backup/sources" "$sources_file"
echo "::warning::apt mirror $probe $why and no fallback mirror worked; leaving apt as it is."
exit 0

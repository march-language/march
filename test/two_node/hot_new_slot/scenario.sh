# Scenario "hot_new_slot": functions new since the last restart registered at
# deploy (HCR ABI 6; specs/todos/2026-12-07-hcr-register-new-slots-at-deploy.md),
# four builds deployed in order to a running node, never restarted between them:
#
#   1 (node_a.march) Back.serve answers "v1"; there is no Greeter
#   2 (app_v2.march) adds Back.tag ("a") and the actor Greeter ("hi");
#                    Back.serve answers "v2:" ++ tag ++ ":" ++ Greeter's answer
#   3 (app_v3.march) changes only Back.tag, to "b"
#   4 (app_v4.march) changes only Greeter's handler: it answers word(), "yo",
#                    a function new in build 4
#
# Each node polls from an actor (a loop in main keeps its first epoch) and
# prints `answer: <Back.serve()>` and `greeters: <tag>=<answer> ...` each time
# one changes. A Greeter is spawned per tag, by whichever code first asks for
# it, and kept in a Vault, so a later handler reaches it only at its marker.
#
# Four legs, every node a separate process:
#   node-a  the plain path: deploy 2 registers Back.tag and Greeter_dispatch
#           (among others), deploy 3 is a patch of one slot (no carrier is
#           redeployed), deploy 4 swaps the Greeters build 2's code spawned (their
#           dispatch id named a real slot). A restart replays all of it.
#   node-b  the carrier leg: deploy 2 with NO_NEW_SLOTS=1 (--no-new-slots), so
#           the "a" Greeter is spawned by code that had no slot for it (dispatch
#           id 0); deploy 3 registers the functions and redeploys their callers;
#           after deploy 4 the "b" Greeter (spawned after deploy 3) answers yo,
#           the "a" one still hi: the documented limitation (design, Known
#           limitations). After a restart both answer yo.
#   node-c  the ssh path's retry: started with no room in its slot table
#           (MARCH_TEST_DISPATCH_MAX_SLOTS = its base count, read once at
#           dispatch init), deploy 2 is refused ERR slot_limit, forge says so,
#           retries the node without new slots, and the answer still moves.
#   p, q    the control-plane path (topology builds of the same sources; p,
#           pool main, is the control candidate, q, pool edge, runs only the
#           Agent, as control_plane's node c does): releases of builds 2 and 3 through
#           `hcr_deploy release` register on both nodes. q restarts with its
#           limit lowered to exactly what its replay registers; a release of
#           build 4 to q's pool needs one more slot (word), so its step halts with
#           advice naming --no-new-slots, and q still answers v2:b:hi.
#
# Not under AddressSanitizer: the control-plane leg's leader election and
# follow windows are timing-bound like control_plane's, and the carrier leg's
# sorted golden pins exact transitions. Exit 3 is the harness's "skipped".
if [ -n "${MARCH_SANITIZE:-}" ]; then
  echo "two-node[hot_new_slot]: skipped under MARCH_SANITIZE (timing-bound; see scenario.sh)"
  exit 3
fi
deploy=$root/_build/default/test/hcr_deploy.exe
need_built test/hcr_deploy.exe
cmp -s "$dir/node_a.march" "$dir/node_b.march" || fail "node_a.march and node_b.march must be one program"
cmp -s "$dir/node_a.march" "$dir/node_c.march" || fail "node_a.march and node_c.march must be one program"
mkdir -p "$work/keys" "$work/home_a" "$work/home_b" "$work/home_c"
"$deploy" keygen "$work/keys" || fail "keygen failed"
pk=$(cat "$work/keys/pk")

# p and q are started by this script, not start_node: the harness's cleanup
# kills a, b and c only, so extend it.
eval "hns_$(declare -f cleanup)"
cleanup() {
  local n p
  for n in p q; do p=$(pid_of "$n"); [ -n "$p" ] && kill9 "cleanup node-$n" "$p"; done
  hns_cleanup
}
pid_p=""; pid_q=""

COMPILE_FLAGS_a="--hot-reload HotSlot --signing-pubkey $pk"
COMPILE_FLAGS_b=$COMPILE_FLAGS_a
COMPILE_FLAGS_c=$COMPILE_FLAGS_a

# The topology builds (p, q): the same sources with main removed, so the
# generated main runs the pools' start hook (HotSlot.start).
cat > "$work/topology.json" <<JSON
{ "version": 1, "env": null, "sources": ["topology.toml"], "roles": [],
  "pools": [ { "name": "main", "start": "HotSlot.start", "serves": [], "serves_all": false, "initiates": null,
               "caps": null, "isolate": false, "public": [], "main": null, "replicas": null, "hosts": [] },
             { "name": "edge", "start": "HotSlot.start", "serves": [], "serves_all": false, "initiates": null,
               "caps": null, "isolate": false, "public": [], "main": null, "replicas": null, "hosts": [] } ],
  "drain": { "soft_ms": 2000, "hard_ms": 5000 }, "backend": null,
  "control": { "candidates": "control", "port": 7947 } }
JSON
tflags="--hot-reload HotSlot --signing-pubkey $pk --topology $work/topology.json"
for v in 1 2 3 4; do
  src=$dir/app_v$v.march; [ "$v" = 1 ] && src=$dir/node_a.march
  mkdir -p "$work/v$v" "$work/t$v"
  cp "$src" "$work/v$v/node.march"
  perl -0pe 's/  fn main\(\) : \(\) do\n.*?\n  end\n\n//s' "$src" > "$work/t$v/node.march"
  ! grep -q "fn main" "$work/t$v/node.march" || fail "build $v: main was not removed for the topology build"
  if [ "$v" = 1 ]; then
    bg_build "$work/t1" "$work/t1.log" "the topology base" "$MARCH" --compile $tflags -o "$work/t1/node" node.march
  else
    bg_build "$work/v$v" "$work/v$v.log" "build $v's patch" \
      "$MARCH" --compile --compile-so --hot-reload HotSlot -o "$work/v$v/v$v.so" node.march
    bg_build "$work/t$v" "$work/t$v.log" "build $v's topology patch" \
      "$MARCH" --compile --compile-so $tflags -o "$work/t$v/v$v.so" node.march
  fi
done
compile a b c
wait_builds
for v in 2 3 4; do
  [ -f "$work/v$v/v$v.so.hcr_manifest" ] || fail "no manifest for build $v's patch"
  [ -f "$work/t$v/v$v.so.hcr_manifest" ] || fail "no manifest for build $v's topology patch"
done
[ -f "$work/node_a.hcr_manifest" ] && [ -f "$work/t1/node.hcr_manifest" ] || fail "no manifest for a base build"

# within <seconds> <command...>: run it, killed after <seconds> (a server
# that accepts and never answers must not hang the scenario; no `timeout` on macOS).
within() { perl -e 'alarm shift; exec @ARGV or die' "$@"; }
# wait_count <node> <text> <n>: block until the node's stdout has <n> lines
# containing <text> (a restarted node prints its lines again).
wait_count() {
  local n=$1 text=$2 k=$3 i=0
  until [ "$(grep -cF -- "$text" "$work/$n.out" 2>/dev/null)" -ge "$k" ]; do
    i=$((i + 1)); [ "$i" -gt $((TIMEOUT * 10)) ] && fail "timed out waiting for node-$n to print \"$text\" $k time(s)"
    sleep 0.1
  done
}
# hns_deploy <node> <socket> <build> <log> [env...]: a hot deploy of build
# <build> (plain), against what the node ran before it.
prev_a="$work/node_a.schemas.json $work/node_a.hcr_manifest"; prev_b=$prev_a; prev_c=$prev_a
hns_deploy() {
  local n=$1 v=$2 log=$3 was; shift 3
  was=$(eval "echo \"\$prev_$n\"")
  # shellcheck disable=SC2086 # $was is words
  env "$@" "$deploy" deploy "$socks/$n.sock" "$work/keys" "$work/v$v/v$v.so" $was > "$log" 2>&1 \
    || { cat "$log" >&2; fail "deploy of build $v to node-$n failed"; }
  eval "prev_$n=\"$work/v$v/v$v.so.schemas.json $work/v$v/v$v.so.hcr_manifest\""
}
# Every registered name a deploy log's `registering` line lists, one per line.
registered() { sed -n 's/^registering [0-9]* new function(s): //p' "$1" | tr ',' '\n' | sed 's/^ *//'; }
must_register() {  # must_register <log> <name>...
  local log=$1 nm; shift
  for nm in "$@"; do registered "$log" | grep -qx "$nm" || fail "$log: no \`registering\` of $nm: $(grep -v '^  ' "$log")"; done
}

socks=$(mktemp -d /tmp/hns.XXXXXX)
HOME="$work/home_a" MARCH_HOT_RELOAD_SOCKET=$socks/a.sock start_node a
HOME="$work/home_b" MARCH_HOT_RELOAD_SOCKET=$socks/b.sock start_node b
wait_line a "answer: v1"
wait_line b "answer: v1"

# node-c's table has no room: its limit is its base count (SLOTS prints the
# highest base id, base count - 1). node_c is node_a's program and flags.
slots_a=$(within 10 "$deploy" reload "$socks/a.sock" SLOTS)
base_ids=$(echo "$slots_a" | sed -n 's/^SLOTS base:\([0-9]*\) added:0 .*/\1/p')
[ -n "$base_ids" ] || fail "node-a's SLOTS answer: $slots_a"
HOME="$work/home_c" MARCH_HOT_RELOAD_SOCKET=$socks/c.sock MARCH_TEST_DISPATCH_MAX_SLOTS=$((base_ids + 1)) start_node c
wait_line c "answer: v1"
slots_c=$(within 10 "$deploy" reload "$socks/c.sock" SLOTS)
case "$slots_c" in "SLOTS base:$base_ids added:0 max:0 "*) ;; *) fail "node-c's table is not full: $slots_c" ;; esac

# Build 2's Greeter table (a Vault) and spawns are authority the base's
# Back.serve and report never used: a widening the operator grants, as for
# hcr_new_code_session's console.
grant2=IO.Mut,IO.Spawn

# ── node-a: the plain path ───────────────────────────────────────────────────
hns_deploy a 2 "$work/a_v2.log" "GRANT_CAPS=$grant2"
must_register "$work/a_v2.log" Back.tag Greeter_dispatch
wait_line a "answer: v2:a:hi"
wait_line a "greeters: a=hi"
hns_deploy a 3 "$work/a_v3.log"
! grep -q "redeploying" "$work/a_v3.log" || fail "build 3 redeployed a carrier on node-a: $(grep redeploying "$work/a_v3.log")"
! grep -q "^registering" "$work/a_v3.log" || fail "build 3 registered on node-a: $(grep '^registering' "$work/a_v3.log")"
wait_line a "answer: v2:b:hi"
wait_line a "greeters: a=hi b=hi"
hns_deploy a 4 "$work/a_v4.log"
must_register "$work/a_v4.log" word
wait_line a "answer: v2:b:yo"
wait_line a "greeters: a=yo b=yo"
kill_node a
HOME="$work/home_a" MARCH_HOT_RELOAD_SOCKET=$socks/a.sock start_node a
wait_count a "node: up" 2
wait_count a "greeters: a=yo b=yo" 2
wait_count a "answer: v2:b:yo" 2

# ── node-b: the carrier leg ──────────────────────────────────────────────────
hns_deploy b 2 "$work/b_v2.log" NO_NEW_SLOTS=1 "GRANT_CAPS=$grant2"
grep -q "they ship inside their callers (--no-new-slots)" "$work/b_v2.log" \
  || fail "build 2 with NO_NEW_SLOTS=1: no carrier note: $(grep -v '^  ' "$work/b_v2.log")"
! grep -q "^registering" "$work/b_v2.log" || fail "build 2 with NO_NEW_SLOTS=1 registered: $(grep '^registering' "$work/b_v2.log")"
wait_line b "answer: v2:a:hi"
wait_line b "greeters: a=hi"
hns_deploy b 3 "$work/b_v3.log"
must_register "$work/b_v3.log" Back.tag Greeter_dispatch
grep -q "redeploying Back.serve: it carries Back.tag" "$work/b_v3.log" \
  || fail "build 3 did not redeploy Back.serve for Back.tag: $(grep -v '^  ' "$work/b_v3.log")"
wait_line b "answer: v2:b:hi"
wait_line b "greeters: a=hi b=hi"
hns_deploy b 4 "$work/b_v4.log"
wait_line b "answer: v2:b:yo"
wait_line b "greeters: a=hi b=yo"
kill_node b
HOME="$work/home_b" MARCH_HOT_RELOAD_SOCKET=$socks/b.sock start_node b
wait_count b "node: up" 2
wait_line b "greeters: a=yo b=yo"

# ── node-c: ERR slot_limit over the reload socket, retried with carriers ─────
hns_deploy c 2 "$work/c_v2.log" "GRANT_CAPS=$grant2"
grep -q "cannot register .*Back.tag.*: all $((base_ids + 1)) function slots are in use. Nothing was changed. Retrying without new slots" "$work/c_v2.log" \
  || fail "node-c: no slot_limit message: $(grep -v '^  ' "$work/c_v2.log")"
grep -q "they ship inside their callers (the node could not register them)" "$work/c_v2.log" \
  || fail "node-c: the retry did not take the carrier path: $(grep -v '^  ' "$work/c_v2.log")"
wait_line c "answer: v2:a:hi"
wait_line c "greeters: a=hi"
slots_c=$(within 10 "$deploy" reload "$socks/c.sock" SLOTS)
case "$slots_c" in "SLOTS base:$base_ids added:0 max:0 "*) ;; *) fail "node-c registered after all: $slots_c" ;; esac

# ── p, q: the control-plane path ─────────────────────────────────────────────
# Each runs the Agent and is a control candidate; the control API listens on
# its cluster port + 1000. Nothing reaches a node by ssh (a fake ssh records
# any attempt).
mkdir -p "$work/fakebin"
printf '#!/bin/sh\necho "ssh $*" >> "%s/ssh.log"\nexit 1\n' "$work" > "$work/fakebin/ssh"
chmod +x "$work/fakebin/ssh"
export PATH="$work/fakebin:$PATH"
cp "$work/t1/node" "$work/node_p"; cp "$work/t1/node" "$work/node_q"
cp_port() { case $1 in p) echo "$PORT_A" ;; q) echo "$PORT" ;; esac; }
cp_api() { echo "127.0.0.1:$(( $(cp_port "$1") + 1000 ))"; }
cp_start() {  # cp_start <p|q> <pool> <labels> <seeds> [env...]
  local n=$1 pool=$2 labels=$3 seeds=$4 d="$work/nodes/$1"; shift 4
  mkdir -p "$d/home"
  (
    export MARCH_NODE_NAME=$n MARCH_NODE_PORT=$(cp_port "$n") MARCH_NODE_LABELS=$labels MARCH_CLUSTER_NODES=$seeds
    export MARCH_CLUSTER_SECRET=hns MARCH_POOLS=$pool MARCH_NODE_CREATION=1
    export MARCH_TOPOLOGY_FILE="$work/topology.json" MARCH_TOPOLOGY_STATUS="$d/status"
    export MARCH_HOT_RELOAD_SOCKET="$socks/$n.sock" MARCH_CONTROL_DIR="$d/control"
    export MARCH_CONTROL_PORT_OFFSET=1000 MARCH_PLACEMENT_SETTLE_MS=1500 MARCH_PLACEMENT_TICK_MS=200
    export MARCH_CONTROL_POLL_MS=200 HOME="$d/home"
    for kv in "$@"; do export "${kv?}"; done
    run_node "$work/node_$n"
  ) >> "$work/$n.out" 2>> "$work/$n.err" &
  eval "pid_$n=$!"
}
cp_until() {  # cp_until <seconds> <what> <command...>
  local limit=$(( $1 * TIME_SCALE )) what=$2 i=0; shift 2
  until "$@" > /dev/null 2>&1; do
    i=$((i + 1)); [ "$i" -gt $((limit * 5)) ] && fail "timed out waiting for: $what"
    sleep 0.2
  done
}
cp_leader() { within 10 "$deploy" api "$(cp_api p)" LEADER 2> /dev/null | grep -q "^LEADER yes"; }
cp_reporting() {
  local s n
  s=$(within 10 "$deploy" status "$(cp_api p)") || return 1
  for n in "$@"; do echo "$s" | grep -q "^  $n: " || return 1; done
}
cp_release() {  # cp_release <build> <pools> <old build> <out>
  local v=$1 pools=$2 old=$3 out=$4 oldm olds
  if [ "$old" = 1 ]; then oldm="$work/t1/node.hcr_manifest"; olds="$work/t1/node.schemas.json"
  else oldm="$work/t$old/v$old.so.hcr_manifest"; olds="$work/t$old/v$old.so.schemas.json"; fi
  CANARY=0 FOLLOW_S=$FOLLOW within $((FOLLOW + 60)) "$deploy" release "$work/keys" "$(cp_api p)" "b$v" "$pools" \
    "$work/t$v/v$v.so" "$oldm" "$olds" > "$out" 2>&1
}

FOLLOW=$(( 90 * TIME_SCALE ))
cp_start p main control ""
sleep 1
cp_start q edge "" "127.0.0.1:$(cp_port p)"
wait_line p "answer: v1"
wait_line q "answer: v1"
cp_until 40 "a leader" cp_leader
cp_until 40 "both nodes reporting" cp_reporting p q

GRANT_CAPS=$grant2 cp_release 2 main,edge 1 "$work/release_v2.out" || { cat "$work/release_v2.out" >&2; fail "the release of build 2 failed"; }
grep -q "complete" "$work/release_v2.out" || fail "the release of build 2 did not complete: $(cat "$work/release_v2.out")"
wait_line p "answer: v2:a:hi"
wait_line q "answer: v2:a:hi"
for n in p q; do
  s=$(within 10 "$deploy" reload "$socks/$n.sock" SLOTS)
  case "$s" in "SLOTS base:"*" added:0 "*|"") fail "node-$n registered nothing for build 2: $s" ;; esac
done
cp_release 3 main,edge 2 "$work/release_v3.out" || { cat "$work/release_v3.out" >&2; fail "the release of build 3 failed"; }
grep -q "complete" "$work/release_v3.out" || fail "the release of build 3 did not complete: $(cat "$work/release_v3.out")"
wait_line p "answer: v2:b:hi"
wait_line q "answer: v2:b:hi"

# q restarts with room for exactly what its replay registers: p holds the
# same patch stack, so p's count is q's need.
slots_p=$(within 10 "$deploy" reload "$socks/p.sock" SLOTS)
p_base=$(echo "$slots_p" | sed -n 's/^SLOTS base:\([0-9]*\) added:\([0-9]*\) .*/\1/p')
p_added=$(echo "$slots_p" | sed -n 's/^SLOTS base:\([0-9]*\) added:\([0-9]*\) .*/\2/p')
[ -n "$p_base" ] && [ "${p_added:-0}" -gt 0 ] || fail "node-p's SLOTS answer: $slots_p"
kill_node q
cp_start q edge "" "127.0.0.1:$(cp_port p)" MARCH_NODE_CREATION=2 MARCH_TEST_DISPATCH_MAX_SLOTS=$((p_base + 1 + p_added))
wait_count q "answer: v2:b:hi" 2
slots_q=$(within 10 "$deploy" reload "$socks/q.sock" SLOTS)
case "$slots_q" in "SLOTS base:$p_base added:$p_added max:$p_added "*) ;; *) fail "node-q after its replay: $slots_q (node-p: $slots_p)" ;; esac
cp_until 40 "a leader after q's restart" cp_leader
cp_until 40 "both nodes reporting after q's restart" cp_reporting p q

if cp_release 4 edge 3 "$work/release_v4.out"; then
  fail "a release of build 4 to a node with a full slot table completed: $(cat "$work/release_v4.out")"
fi
grep -q -- "--no-new-slots" "$work/release_v4.out" || fail "the halted release names no --no-new-slots: $(cat "$work/release_v4.out")"
grep -q "slot_limit" "$work/release_v4.out" || fail "the release of build 4 failed, but not on the slot limit: $(cat "$work/release_v4.out")"
sleep 1
! grep -q "answer: v2:b:yo" "$work/q.out" || fail "node-q runs build 4 after its step was refused"
grep "^answer: " "$work/q.out" | tail -n 1 | grep -qx "answer: v2:b:hi" \
  || fail "node-q's last answer: $(grep '^answer: ' "$work/q.out" | tail -n 1)"
slots_q2=$(within 10 "$deploy" reload "$socks/q.sock" SLOTS)
[ "${slots_q2% images:*}" = "${slots_q% images:*}" ] || fail "node-q's table changed: $slots_q -> $slots_q2"
! grep -q "answer: v2:b:yo" "$work/p.out" || fail "node-p (pool main) ran build 4, released to edge only"
[ ! -s "$work/ssh.log" ] || fail "something tried to reach a node by ssh: $(cat "$work/ssh.log")"

for n in a b c p q; do kill_node "$n"; done
# HNS_KEEP=<dir>: keep the deploy logs and node output (the harness removes
# the work directory of a passing run).
[ -z "${HNS_KEEP:-}" ] || { mkdir -p "$HNS_KEEP" && cp "$work"/*.log "$work"/*.out "$HNS_KEEP"/ 2>/dev/null; }
rm -rf "$socks"

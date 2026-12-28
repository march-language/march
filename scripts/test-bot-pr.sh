#!/usr/bin/env bash
# test-bot-pr.sh: scripts/bot-pr.sh against a local remote and a fake gh.
# No network. The script only runs for real on main, after a merge.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fails=$((fails + 1)); fi; }

# The fake keeps the open pull request's number in $T/open and logs every write.
mkdir "$T/bin"
cat > "$T/bin/gh" <<'G'
#!/usr/bin/env bash
url=$2
# As the real one does: colour, even into a pipe, when CLICOLOR_FORCE says so.
[ "${CLICOLOR_FORCE:-0}" = 0 ] || [[ "$*" == *--jq* ]] || printf '\033[1;37m'
head=$(git -C "$T/remote.git" rev-parse refs/heads/bot/x)
case "$url" in
  *"/pulls?"*)  cat "$T/open" 2>/dev/null || true ;;
  */pulls)      if [ -e "$T/forbid" ]; then echo "not permitted to create" >&2; exit 1; fi
                echo "create $*" >> "$T/log"; echo 7 | tee "$T/open" ;;
  */pulls/7/files*) echo "[{\"filename\": \"$(cat "$T/file")\"}]" ;;
  */pulls/7)    if [ "${3:-}" = --jq ]; then echo "$head"
                else echo "{\"head\": {\"sha\": \"$head\"}, \"base\": {\"ref\": \"main\"}, \"changed_files\": 1}"; fi ;;
  */rules/branches/main)
                echo '[{"type": "required_status_checks", "parameters": {"required_status_checks": [{"context": "c1"}]}}]' ;;
  */statuses/*) echo "status ${url##*/} $*" >> "$T/log" ;;
  *) echo "fake gh: unexpected $*" >&2; exit 1 ;;
esac
G
chmod +x "$T/bin/gh"
export T PATH="$T/bin:$PATH" GITHUB_REPOSITORY=o/r GH_TOKEN=x BOT_PR_WAIT=0
# The OCaml setup action exports this into every later step of the browser REPL job.
export CLICOLOR_FORCE=1

git init -q --bare "$T/remote.git"
git init -q -b main "$T/w"; cd "$T/w"
git config user.name t; git config user.email t@example.com
mkdir -p docs/pagefind lib; echo 1 > docs/pagefind/a; echo 1 > docs/pagefind/old; echo 1 > lib/x.ml
git add docs lib; git commit -qm base; git remote add origin "$T/remote.git"; git push -q origin main
base=$(git rev-parse HEAD)
run() { "$HERE/bot-pr.sh" bot/x "the title" "the body" docs/pagefind > "$T/out" 2>&1; }
tip() { git -C "$T/remote.git" rev-parse refs/heads/bot/x; }
: > "$T/log"; echo docs/pagefind/a > "$T/file"

run
check "no change: nothing is pushed or opened" '[ ! -s "$T/log" ] && ! tip >/dev/null 2>&1'

echo 2 > docs/pagefind/a; rm docs/pagefind/old; echo 2 > lib/x.ml
run
check "a change opens a pull request" 'grep -q "^create .*title=the title.*base=main" "$T/log"'
check "its required checks pass, on the pushed commit" 'grep -q "^status $(tip) .*context=c1" "$T/log"'
check "only the named paths are committed, deletions too" \
  '[ "$(git -C "$T/remote.git" diff --name-status main bot/x | tr "\t\n" "  ")" = "M docs/pagefind/a D docs/pagefind/old " ]'
check "main is not pushed" '[ "$(git -C "$T/remote.git" rev-parse main)" = "$base" ]'

git reset -q --hard "$base"; echo 3 > docs/pagefind/a; : > "$T/log"
run
check "a second run reuses the open pull request" '! grep -q ^create "$T/log" && grep -q "Updated pull request #7" "$T/out"'
check "and replaces its commit" '[ "$(git -C "$T/remote.git" rev-list --count main..bot/x)" = 1 ] && grep -q "^status $(tip) " "$T/log"'

git reset -q --hard "$base"; echo 4 > docs/pagefind/a; : > "$T/log"; echo lib/x.ml > "$T/file"
run
check "a file CI does run for: no check is passed" '[ ! -s "$T/log" ]'

git reset -q --hard "$base"; echo 5 > docs/pagefind/a; rm "$T/open"; touch "$T/forbid"
check "creation refused: red, naming the setting" '! run && grep -q "Allow GitHub Actions to create" "$T/out"'

[ "$fails" = 0 ] || { echo "$fails failure(s); last output:"; cat "$T/out"; exit 1; }
echo "test-bot-pr: all passed"

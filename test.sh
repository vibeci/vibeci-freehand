#!/usr/bin/env bash
# Self-test for the v2 runner: local bare repos and a stub `freehand`.
# shellcheck disable=SC2016  # single-quoted stub scripts expand inside the stand-in container
# Usage: ./test.sh
set -euo pipefail
V2="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export VIBECI_HOME="$T/home" VIBECI_ETC="$T/etc" GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
pass=0; fail() { echo "FAIL: $*" >&2; exit 1; }; ok() { echo "ok - $*"; pass=$((pass + 1)); }

git init -q --bare -b main "$T/upstream.git"; git init -q --bare -b main "$T/fork.git"
git clone -q "$T/upstream.git" "$T/u"; (cd "$T/u" && echo 1 > a && git add a && git commit -qm base && git push -q origin main)
git -C "$T/fork.git" fetch -q "$T/upstream.git" main:main
cat > "$T/fork.env" <<CFG
FORK_URL=$T/fork.git
UPSTREAM_URL=$T/upstream.git
CHECK='test "\$(cat a)" != bad'
TIMEOUT=60
CFG

# Stand-in for the container: "agent" runs the stub with the real pre-push hook, "check" runs CHECK.
export VIBECI_CONTAINER_CMD='export VIBECI_CHECK="$(. "$T/fork.env"; echo "$CHECK")";
    if [ "$VIBECI_MODE" = agent ]; then cat >/dev/null; GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$V2/agent" bash "$T/agent"; else bash -c "$VIBECI_CHECK"; fi'
export T V2
stub() { printf '%s\n' "$1" > "$T/agent"; }
prod() { git -C "$T/fork.git" rev-parse main; }
upstream_commit() { (cd "$T/u" && echo "$1" > a && git commit -qam "$1" && git push -q origin main); }

stub 'echo "VIBECI: FAILED stub should not run"; exit 1'
"$V2/vibeci" once "$T/fork.env" || fail "noop run failed"; ok "no upstream change -> NOOP without invoking the agent"

stub 'echo "VIBECI: NOOP goal holds"'
"$V2/vibeci" once --force "$T/fork.env" || fail "forced pass failed"
grep -q "fork: goal audit pass" "$VIBECI_HOME/vibeci.log" || fail "--force did not run the agent"; ok "--force runs an audit pass even when nothing changed"

upstream_commit 2
stub 'git merge -q --no-edit upstream/main && git push -q origin main && echo "VIBECI: PUSHED"'
"$V2/vibeci" once "$T/fork.env" || fail "merge run failed"
[ "$(git -C "$T/fork.git" show main:a)" = 2 ] || fail "prod not updated"; ok "upstream change merged and pushed"

upstream_commit bad; old="$(prod)"
stub 'git merge -q --no-edit upstream/main; git push -q origin main; echo "VIBECI: PUSHED"'
"$V2/vibeci" once "$T/fork.env" && fail "failing checks reported success"
[ "$(prod)" = "$old" ] || fail "pre-push hook let failing checks through"; ok "pre-push hook blocks a push whose checks fail"

stub 'git merge -q --no-edit upstream/main; git push -q --no-verify origin main; echo "VIBECI: PUSHED"'
"$V2/vibeci" once "$T/fork.env" && fail "audit missed failing checks on prod"; [ "$(git -C "$T/fork.git" show main:a)" != bad ] || fail "bad commit promoted"; ok "host re-check refuses to promote a --no-verify push with failing checks"

upstream_commit 3
stub 'git reset -q --hard HEAD~2 && git push -q --no-verify -f origin main; echo "VIBECI: PUSHED"'
"$V2/vibeci" once "$T/fork.env" && fail "audit missed a history rewrite"; [ "$(git -C "$T/fork.git" show main:a)" = 2 ] || fail "prod was rewritten"; ok "a force-push cannot rewrite prod"

mkdir "$VIBECI_HOME/fork.lock"; echo $$ > "$VIBECI_HOME/fork.lock/pid"
stub 'echo "VIBECI: FAILED ran despite lock"; exit 1'
"$V2/vibeci" once "$T/fork.env" || fail "locked run should skip quietly"; ok "concurrent run is skipped"
echo 999999 > "$VIBECI_HOME/fork.lock/pid"; stub 'echo "VIBECI: NOOP"'
"$V2/vibeci" once "$T/fork.env" || fail "stale lock blocked the run"
[ ! -e "$VIBECI_HOME/fork.lock" ] || fail "stale lock not cleared"
mkdir "$VIBECI_HOME/fork.lock"; "$V2/vibeci" once "$T/fork.env" && [ ! -e "$VIBECI_HOME/fork.lock" ] || fail "pidless lock not cleared"
ok "stale lock from a dead run is cleared"

(cd "$T/u" && git tag v9 && git push -q origin v9); git -C "$T/fork.git" tag v9 "$(prod)"
upstream_commit 4
stub 'git merge -q --no-edit upstream/main; echo "VIBECI: FAILED pretend blocker"'
"$V2/vibeci" once "$T/fork.env" && fail "failed pass reported success"
git -C "$VIBECI_HOME/staging/fork.git" rev-parse -q --verify refs/heads/vibeci/wip >/dev/null || fail "wip not saved"
stub 'git rev-parse -q --verify origin/vibeci/wip >/dev/null && git merge -q --ff-only origin/vibeci/wip && git push -q origin main && echo "VIBECI: PUSHED"'
"$V2/vibeci" once "$T/fork.env" || fail "resume from wip failed"
[ "$(git -C "$T/fork.git" show main:a)" = 4 ] || fail "wip not promoted"
! git -C "$VIBECI_HOME/staging/fork.git" rev-parse -q --verify refs/heads/vibeci/wip >/dev/null || fail "wip not cleared"
ok "unfinished work is kept as vibeci/wip and resumed"

# PROMOTE=pr against a mock GitHub API (state in $T/api: pr, checks, merged).
mkdir "$T/api"; cat > "$T/api.py" <<'PY'
import http.server, json, os, sys, re
D = sys.argv[1]
def rd(n, d=None):
    try: return json.load(open(os.path.join(D, n)))
    except FileNotFoundError: return d
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, obj, code=200):
        b = json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if "/pulls?" in self.path: return self.send([rd("pr")] if rd("pr") else [])
        if "/check-runs" in self.path: return self.send({"check_runs": rd("checks", [])})
        self.send({}, 404)
    def do_POST(self):
        if "/rerun-failed-jobs" in self.path:
            open(os.path.join(D, "rerun"), "w").write(self.path); return self.send({}, 201)
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        json.dump({"number": 7, "head": {"sha": "x"}, "title": body["title"]}, open(os.path.join(D, "pr"), "w")); self.send({"number": 7}, 201)
    def do_PUT(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        if os.path.exists(os.path.join(D, "conflict")): return self.send({"message": "conflict"}, 409 if "/merge" in self.path else 422)
        open(os.path.join(D, "merged"), "w").write(self.path); os.remove(os.path.join(D, "pr")); self.send({"merged": True})
s = http.server.HTTPServer(("127.0.0.1", 0), H); open(os.path.join(D, "port"), "w").write(str(s.server_port)); s.serve_forever()
PY
python3 "$T/api.py" "$T/api" & api=$!; trap 'kill $api 2>/dev/null; rm -rf "$T"' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$T/api/port" ] && break; sleep 0.2; done
VIBECI_GITHUB_API="http://127.0.0.1:$(cat "$T/api/port")"; export VIBECI_GITHUB_API
printf 'PROMOTE=pr\nREPO=o/fork\n' >> "$T/fork.env"
upstream_commit 5; old="$(prod)"
stub 'git merge -q --no-edit upstream/main && git push -q origin main && echo "VIBECI: PUSHED"'
"$V2/vibeci" once "$T/fork.env" || fail "pr proposal failed"
[ "$(prod)" = "$old" ] || fail "PROMOTE=pr pushed to prod directly"
[ "$(git -C "$T/fork.git" show vibeci/update:a)" = 5 ] && [ -f "$T/api/pr" ] || fail "no PR proposed"; ok "PROMOTE=pr proposes a PR instead of pushing prod"
echo '[{"name":"build","status":"in_progress","conclusion":null}]' > "$T/api/checks"
stub 'echo "VIBECI: FAILED should be waiting"; exit 1'
"$V2/vibeci" once "$T/fork.env" || fail "waiting pass failed"; [ ! -f "$T/api/merged" ] || fail "merged before checks"; ok "pending PR checks: the pass waits"
echo '[{"name":"build","status":"completed","conclusion":"failure","details_url":"https://github.com/o/fork/actions/runs/42/job/1"}]' > "$T/api/checks"
stub 'echo "VIBECI: FAILED should be re-running CI"; exit 1'
"$V2/vibeci" once "$T/fork.env" || fail "rerun pass failed"; [ -f "$T/api/rerun" ] || fail "failed CI not re-run"; ok "failed PR checks: re-run once before involving the agent"
printf "SKIP_IF=true\n" >> "$T/fork.env"
stub 'git merge -q --ff-only origin/vibeci/wip && echo 6 > a && git commit -qam fix && git push -q origin main && echo "VIBECI: PUSHED $VIBECI_NOTES"'
VIBECI_CONTAINER_CMD="export VIBECI_NOTES=\"\$VIBECI_NOTES\"; $VIBECI_CONTAINER_CMD" "$V2/vibeci" once "$T/fork.env" || fail "CI-failure resume failed"
[ "$(git -C "$T/fork.git" show vibeci/update:a)" = 6 ] || fail "PR not updated after CI failure"; ok "failed PR checks: agent resumes from the PR branch"
echo '[{"name":"build","status":"completed","conclusion":"success"}]' > "$T/api/checks"
touch "$T/api/conflict"; stub 'git merge -q --ff-only origin/vibeci/wip && echo 7 > a && git commit -qam resolve && git push -q origin main && echo "VIBECI: PUSHED"'
"$V2/vibeci" once "$T/fork.env" || fail "conflict resume failed"
[ "$(git -C "$T/fork.git" show vibeci/update:a)" = 7 ] || fail "PR not updated after merge conflict"; ok "unmergeable green PR: agent resumes to resolve it"
rm "$T/api/conflict"
"$V2/vibeci" once "$T/fork.env" || fail "merge pass failed"; [ -f "$T/api/merged" ] || fail "green PR not merged"; ok "green PR checks: the runner merges"

echo "all $pass passed"

#!/usr/bin/env bash
# ==============================================================================
# Test Suite: scripts/deploy_release.sh (C6) - deployment, verification & rollback orchestration
# Purpose: Exercise the Jenkins-side release pin, bounded convergence request, release
#          identity verification and deterministic rollback path against a local sandbox.
# Scope:   Local only. A fake `ssh` runs remote commands in a sandbox; a fake Puppet agent
#          emulates the release lifecycle outcome; a local HTTP server emulates NGINX serving
#          the frontend (app-release-id meta) and /api/health (releaseId + X-App-Release).
#          The real Puppet lifecycle itself is covered by puppet/tests/test_phase5b_*.sh and
#          puppet/tests/test_release_pin_fact.sh.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
DEPLOY="${PROJECT_ROOT}/scripts/deploy_release.sh"
HEALTH="${PROJECT_ROOT}/puppet/modules/application/files/health_check.py"

SB="$(mktemp -d /tmp/test_deploy_release.XXXXXX)"
SERVER_PID=""
cleanup() { [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null || true; rm -rf "$SB"; }
trap cleanup EXIT

mkdir -p "$SB/bin" "$SB/facts.d" "$SB/lib" "$SB/opt"
: > "$SB/cmds"

# ---------------- fake remote host ----------------
cat > "$SB/bin/ssh" <<'EOF'
#!/usr/bin/env bash
cmd="${@: -1}"
printf '%s\n' "$cmd" >> "$SB/cmds"
if [[ -f "$SB/ssh_down" ]]; then echo "ssh: connect to host app-server port 22: Connection refused" >&2; exit 255; fi
if [[ "$cmd" == *"puppet agent"* ]]; then exec "$SB/bin/fake_puppet"; fi
exec bash -c "$cmd"
EOF
cat > "$SB/bin/sudo" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "-n" ]] && shift
exec "$@"
EOF
cat > "$SB/bin/nginx" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "-T" ]] && cat "$SB/nginx.conf"
EOF
cat > "$SB/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
[[ -f "$SB/svc_down" ]] && exit 3
exit 0
EOF
# Fake Puppet agent: emulates the OUTCOME of the real release lifecycle for the pinned fact.
#   ok        -> served=pinned, state promoted (previousKnownGood=old current), maintenance cleared, rc 2
#   gate_fail -> health gate failed: maintenance kept, served/state stay on old known-good, rc 4
#   stale     -> agent "succeeds" (rc 0) but nothing changed (e.g. stale catalog)
cat > "$SB/bin/fake_puppet" <<'EOF'
#!/usr/bin/env bash
mode="$(head -n1 "$SB/puppet_plan")"; tail -n +2 "$SB/puppet_plan" > "$SB/puppet_plan.n"; mv "$SB/puppet_plan.n" "$SB/puppet_plan"
python3 - "$mode" <<'PY'
import json, os, re, sys
sb = os.environ["SB"]; mode = sys.argv[1]
facts = open(f"{sb}/facts.d/gra_release.yaml").read()
rid = re.search(r'gra_release_version: "([^"]+)"', facts).group(1)
open(f"{sb}/puppet_saw", "a").write(rid + "\n")   # pin observed by the agent at convergence time
sha = re.search(r'gra_release_sha256: "([^"]+)"', facts).group(1)
sp = f"{sb}/lib/release-state.json"
state = json.load(open(sp)) if os.path.exists(sp) else {}
maint = f"{sb}/opt/maintenance.flag"
if mode == "ok":
    cur = state.get("currentKnownGood")
    if cur and cur.get("releaseId") != rid:
        state["previousKnownGood"] = cur
    state["currentKnownGood"] = {"releaseId": rid, "archiveSha256": sha}
    state["maintenance"] = {"active": False}
    json.dump(state, open(sp, "w"))
    open(f"{sb}/served_fe", "w").write(rid); open(f"{sb}/served_be", "w").write(rid)
    if os.path.exists(maint): os.remove(maint)
    print("Notice: Applied catalog"); sys.exit(2)
if mode == "gate_fail":
    open(maint, "w").write("{}")
    state["maintenance"] = {"active": True}
    json.dump(state, open(sp, "w"))
    print("Error: /Stage[main]/Application/Exec[app_verify_backend_health_gate]/returns: change from 'notrun' to ['0'] failed")
    sys.exit(4)
print("Notice: Applied catalog"); sys.exit(0)
PY
EOF
chmod +x "$SB/bin/"*

# ---------------- fake NGINX public listener ----------------
cat > "$SB/server.py" <<'EOF'
import http.server, json, os, sys
sb = os.environ["SB"]
def rd(n):
    p = f"{sb}/{n}"
    return open(p).read().strip() if os.path.exists(p) else "none"
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/api/health":
            rid = rd("served_be"); body = json.dumps({"status": "UP", "timestamp": "t", "releaseId": rid}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("X-App-Release", rid)
        else:
            body = f'<!doctype html><html><head><meta name="app-release-id" content="{rd("served_fe")}" /></head><body><div id="root"></div></body></html>'.encode()
            self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(f"{sb}/port", "w").write(str(srv.server_address[1]))
srv.serve_forever()
EOF
export SB
python3 -I "$SB/server.py" & SERVER_PID=$!
for _ in $(seq 1 50); do [[ -s "$SB/port" ]] && break; sleep 0.1; done
PORT="$(cat "$SB/port")"

printf 'server {\n  location /api/ { proxy_pass http://127.0.0.1:3000/api/; }\n}\n' > "$SB/nginx.conf"

export PATH="$SB/bin:$PATH"
export GRA_SSH_TARGET="ubuntu@app-server" GRA_VERIFY_HOST=127.0.0.1 GRA_PUBLIC_PORT="$PORT"
export GRA_FACT_FILE="$SB/facts.d/gra_release.yaml" GRA_STATE_FILE="$SB/lib/release-state.json"
export GRA_MAINT_FLAG="$SB/opt/maintenance.flag" GRA_REMOTE_HEALTH="$HEALTH"
export GRA_PUBLIC_ORIGIN="http://app.example.test"
export GRA_VERIFY_ATTEMPTS=1 GRA_VERIFY_DELAY=0 PUPPET_RETRY_DELAY_SEC=0 PUPPET_LOG_DIR="$SB/plogs"

SHA_A="$(printf a | sha256sum | cut -d' ' -f1)"
SHA_B="$(printf b | sha256sum | cut -d' ' -f1)"
A="20261129-123918"            # digit-leading id like the current live release
B="b7-0123456789ab"

PASSED=0; TOTAL=0
t() { # name expected_exit expected_text_or_empty -- command...
  local name="$1" exp="$2" text="$3"; shift 4
  TOTAL=$((TOTAL + 1)); echo -n "[Test ${TOTAL}] ${name}... "
  local rc=0; "$@" > "$SB/out" 2>&1 || rc=$?
  if [[ "$rc" == "$exp" ]] && { [[ -z "$text" ]] || grep -qF -- "$text" "$SB/out"; }; then
    echo "PASS (exit=${rc})"; PASSED=$((PASSED + 1))
  else
    echo "FAIL (exit=${rc} expected ${exp}; wanted '${text}')"; sed -n '1,15p' "$SB/out"
  fi
}
ok() { local name="$1"; shift; TOTAL=$((TOTAL + 1)); echo -n "[Test ${TOTAL}] ${name}... "
  if "$@"; then echo "PASS"; PASSED=$((PASSED + 1)); else echo "FAIL"; fi; }

echo "=============================================================================="
echo "Running Test Suite: C6 deploy_release.sh (pin / converge / verify / rollback)"
echo "=============================================================================="

t "read-prev with no release state -> empty PREV (first deployment)" 0 "PREV_RELEASE_ID=" -- bash "$DEPLOY" read-prev
ok "  ...and PREV value is genuinely empty" bash -c "grep -qx 'PREV_RELEASE_ID=' '$SB/out'"

# Baseline: deploy A
printf 'ok\n' > "$SB/puppet_plan"
t "activate A (pin -> converge rc 2 -> verify identity) succeeds" 0 "RESULT status=OK step=activate release=${A}" -- bash "$DEPLOY" activate "$A" "$SHA_A"
ok "Fact file written exactly, double-quoted (digit-leading id stays a YAML string), mode 0644" bash -c "
  grep -qx 'gra_release_version: \"${A}\"' '$GRA_FACT_FILE' && grep -qx 'gra_release_sha256: \"${SHA_A}\"' '$GRA_FACT_FILE' &&
  grep -qx 'gra_public_origin: \"http://app.example.test\"' '$GRA_FACT_FILE' &&
  [[ \$(stat -c %a '$GRA_FACT_FILE') == 644 ]] && ! ls '$SB/facts.d' | grep -q tmp"
ok "Puppet convergence requested via sudo -n with --detailed-exitcodes" grep -q '^sudo -n .*puppet agent .*--detailed-exitcodes' "$SB/cmds"
t "read-prev returns A as currentKnownGood" 0 "PREV_RELEASE_ID=${A}" -- bash "$DEPLOY" read-prev
ok "  ...with its archive sha256" grep -qx "PREV_RELEASE_SHA256=${SHA_A}" "$SB/out"

# Deploy B, which fails the Puppet health gate -> converge step fails; rollback to captured PREV (A)
printf 'gate_fail\nok\n' > "$SB/puppet_plan"
t "activate B with failing Puppet health gate -> exit 11, step=converge" 11 "step=converge release=${B}" -- bash "$DEPLOY" activate "$B" "$SHA_B"
ok "  ...maintenance left active (no traffic to an unverified release)" test -e "$GRA_MAINT_FLAG"
t "rollback = activate captured PREV A -> verified, maintenance cleared" 0 "RESULT status=OK step=activate release=${A}" -- bash "$DEPLOY" activate "$A" "$SHA_A"
ok "  ...maintenance flag removed and A served" bash -c "! test -e '$GRA_MAINT_FLAG' && [[ \$(cat '$SB/served_be') == '${A}' ]]"
ok "  ...pin written BEFORE each convergence: agent saw ${B} during deploy, then ${A} during rollback" \
  bash -c "[[ \"\$(tail -n 2 '$SB/puppet_saw' | tr '\n' ' ')\" == '${B} ${A} ' ]]"

# Deploy B successfully, then roll back after a post-deploy verification failure (demo path)
printf 'ok\nok\n' > "$SB/puppet_plan"
t "activate B succeeds (B promoted, A previous)" 0 "release=${B}" -- bash "$DEPLOY" activate "$B" "$SHA_B"
t "post-deploy rollback to A after promotion of B -> A verified" 0 "RESULT status=OK step=activate release=${A}" -- bash "$DEPLOY" activate "$A" "$SHA_A"
ok "  ...state: currentKnownGood=A, previousKnownGood=B" python3 -c "
import json; s=json.load(open('$GRA_STATE_FILE'))
assert s['currentKnownGood']['releaseId']=='${A}' and s['previousKnownGood']['releaseId']=='${B}'"

# Puppet reports success but nothing changed (stale catalog) -> identity verification must fail
printf 'stale\n' > "$SB/puppet_plan"
t "Puppet rc 0 without real change -> exit 12, step=verify-release-state" 12 "step=verify-release-state" -- bash "$DEPLOY" activate "$B" "$SHA_B"

# Individual verification guards (served release is A)
touch "$GRA_MAINT_FLAG"
t "verify fails while maintenance flag present" 12 "step=verify-maintenance" -- bash "$DEPLOY" verify "$A"
rm -f "$GRA_MAINT_FLAG"
cp "$SB/nginx.conf" "$SB/nginx.conf.bak"; sed -i 's/3000/3001/' "$SB/nginx.conf"
t "verify fails when NGINX /api/ upstream is not the systemd backend (3001)" 12 "step=verify-nginx-upstream" -- bash "$DEPLOY" verify "$A"
mv "$SB/nginx.conf.bak" "$SB/nginx.conf"
touch "$SB/svc_down"
t "verify fails when systemd backend is not active" 12 "step=verify-backend-service" -- bash "$DEPLOY" verify "$A"
rm -f "$SB/svc_down"
echo "$B" > "$SB/served_fe"
t "verify fails on frontend/backend identity mismatch (frontend meta=B, backend=A)" 12 "step=verify-loopback-identity" -- bash "$DEPLOY" verify "$A"
echo "$A" > "$SB/served_fe"
t "verify passes for the release actually served" 0 "RESULT status=OK step=verify release=${A}" -- bash "$DEPLOY" verify "$A"

# Input validation & transport
: > "$SB/cmds"
t "pin rejects path-traversal id before any SSH" 4 "step=validate" -- bash "$DEPLOY" pin "../evil" "$SHA_A"
t "pin rejects quote-injection id" 4 "step=validate" -- bash "$DEPLOY" pin "a'b" "$SHA_A"
t "pin rejects non-sha256 digest" 4 "step=validate" -- bash "$DEPLOY" pin "$B" "ABC"
ok "  ...no SSH command issued for rejected input" test ! -s "$SB/cmds"

# Public origin (application::cors_origin) - same Jenkins-owned file, required on every pin
: > "$SB/cmds"
t "pin without GRA_PUBLIC_ORIGIN refused (no fallback to a previous/stale origin)" 4 "PUBLIC_ORIGIN" -- env GRA_PUBLIC_ORIGIN= bash "$DEPLOY" pin "$B" "$SHA_B"
t "activate without GRA_PUBLIC_ORIGIN refused before any change" 4 "PUBLIC_ORIGIN" -- env GRA_PUBLIC_ORIGIN= bash "$DEPLOY" activate "$B" "$SHA_B"
for bad in "http://1.2.3.4/" "http://app.example.test/path" "http://app.example.test?x=1" "http://app.example.test#frag" \
           "http://user:pw@app.example.test" "ftp://app.example.test" "app.example.test" "http://*.example.test" \
           "http://app.example.test:0" "http://app.example.test:70000" "http://app.example.test, http://evil.test" \
           "http://app.example.test\"" "http://-bad.test"; do
  t "invalid public origin rejected: ${bad}" 4 "step=validate" -- env "GRA_PUBLIC_ORIGIN=${bad}" bash "$DEPLOY" pin "$B" "$SHA_B"
done
ok "  ...no SSH command issued for any missing/invalid origin" test ! -s "$SB/cmds"
ok "  ...previously pinned fact file untouched by refused pins" grep -qx 'gra_public_origin: "http://app.example.test"' "$GRA_FACT_FILE"
for good in "https://app.example.test" "http://15.206.1.2" "http://app-server:8443" "https://ec2-1-2-3-4.ap-south-1.compute.amazonaws.com"; do
  t "valid public origin accepted and written: ${good}" 0 "public_origin=${good}" -- env "GRA_PUBLIC_ORIGIN=${good}" bash "$DEPLOY" pin "$B" "$SHA_B"
  ok "  ...fact file carries exactly ${good} alongside the release pin" bash -c "
    grep -qx 'gra_public_origin: \"${good}\"' '$GRA_FACT_FILE' && grep -qx 'gra_release_version: \"${B}\"' '$GRA_FACT_FILE' &&
    [[ \$(grep -c '^gra_' '$GRA_FACT_FILE') == 3 ]]"
done
touch "$SB/ssh_down"
t "SSH transport failure during pin -> exit 10, step=pin" 10 "step=pin" -- bash "$DEPLOY" pin "$B" "$SHA_B"
rm -f "$SB/ssh_down"
echo '{not json' > "$GRA_STATE_FILE"
t "read-prev on corrupt release state -> exit 13" 13 "step=read-prev" -- bash "$DEPLOY" read-prev

ok "No remote command touched Puppet-managed NGINX/systemd config, lockfiles, or services" bash -c "
  ! grep -Eq 'sites-enabled|sites-available|git-repo-analyzer-backend\\.service|systemctl (restart|stop|start|disable)|agent_catalog_run|rm -' '$SB/cmds'"

echo "=============================================================================="
echo "C6 deploy_release.sh results: ${PASSED}/${TOTAL} checks passed."
echo "=============================================================================="
[[ $PASSED -eq $TOTAL ]]

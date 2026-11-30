#!/usr/bin/env bash
# ==============================================================================
# scripts/deploy_release.sh - Jenkins-side release activation, verification & rollback (C6)
#
# Runs on the Jenkins agent (cicd-server) and drives app-server over SSH. It never edits
# Puppet-managed configuration: it only
#   1. reads the Puppet release state (currentKnownGood) to capture the rollback target,
#   2. pins the desired release via a Jenkins-owned Facter external fact consumed by Hiera
#      (application::release_version / application::expected_sha256),
#   3. requests bounded Puppet convergence (scripts/request_puppet_convergence.sh),
#   4. verifies the release identity actually served (state, maintenance, NGINX upstream,
#      systemd backend, loopback + cross-host frontend/API identity via health_check.py).
# Deployment and rollback use the SAME `activate` path, so rollback is deterministic:
# re-pin the captured previous known-good release and prove it is what is being served.
#
# Usage:
#   deploy_release.sh read-prev                  -> prints PREV_RELEASE_ID=... / PREV_RELEASE_SHA256=...
#   deploy_release.sh pin      <RELEASE_ID> <SHA256>
#   deploy_release.sh verify   <RELEASE_ID>
#   deploy_release.sh activate <RELEASE_ID> <SHA256>   (pin -> converge -> verify)
#
# Every pin (deployment AND rollback) rewrites all three keys of the Jenkins-owned fact file:
#   gra_release_version, gra_release_sha256  -> application::release_version / expected_sha256
#   gra_public_origin                        -> application::cors_origin
# GRA_PUBLIC_ORIGIN is REQUIRED for pin/activate (Jenkins parameter PUBLIC_ORIGIN). The app-server
# public IP changes with every Terraform apply, so the origin is never committed to Git and is
# never carried over from a previous pin: missing/invalid -> refused before anything is written.
#
# Environment (defaults in brackets):
#   GRA_SSH_TARGET        [ubuntu@app-server]
#   GRA_SSH_OPTS          [-o BatchMode=yes -o ConnectTimeout=15]   (Jenkins passes -F <config>)
#   GRA_VERIFY_HOST       [app-server]  host used for the cross-host HTTP identity check
#   GRA_PUBLIC_PORT       [80]          NGINX public listener port
#   GRA_BACKEND_PORT      [3000]        expected NGINX /api/ upstream port (systemd backend)
#   GRA_FACT_FILE         [/etc/puppetlabs/facter/facts.d/gra_release.yaml]  (Jenkins-owned)
#   GRA_PUBLIC_ORIGIN     (required for pin/activate) http(s)://host[:port], no path/query/fragment
#   GRA_STATE_FILE        [/var/lib/git-repo-analyzer/release-state.json]
#   GRA_MAINT_FLAG        [/opt/git-repo-analyzer/maintenance.flag]
#   GRA_REMOTE_HEALTH     [/opt/git-repo-analyzer/bin/health_check.py]  (Puppet-deployed)
#   GRA_SERVICE           [git-repo-analyzer-backend]
#   GRA_VERIFY_ATTEMPTS   [10]   GRA_VERIFY_DELAY [3]
#   PUPPET_*              passed through to request_puppet_convergence.sh
#
# Exit codes: 0 ok | 4 usage | 10 pin failed | 11 convergence failed | 12 verification failed
#             | 13 state read failed
# Every failure prints one line: RESULT status=FAILED step=<step> release=<id> detail=<...>
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOCAL_HEALTH="${PROJECT_ROOT}/puppet/modules/application/files/health_check.py"
CONVERGE="${SCRIPT_DIR}/request_puppet_convergence.sh"

GRA_SSH_TARGET="${GRA_SSH_TARGET:-ubuntu@app-server}"
GRA_SSH_OPTS="${GRA_SSH_OPTS:--o BatchMode=yes -o ConnectTimeout=15}"
GRA_VERIFY_HOST="${GRA_VERIFY_HOST:-app-server}"
GRA_PUBLIC_PORT="${GRA_PUBLIC_PORT:-80}"
GRA_BACKEND_PORT="${GRA_BACKEND_PORT:-3000}"
GRA_FACT_FILE="${GRA_FACT_FILE:-/etc/puppetlabs/facter/facts.d/gra_release.yaml}"
GRA_PUBLIC_ORIGIN="${GRA_PUBLIC_ORIGIN:-}"
GRA_STATE_FILE="${GRA_STATE_FILE:-/var/lib/git-repo-analyzer/release-state.json}"
GRA_MAINT_FLAG="${GRA_MAINT_FLAG:-/opt/git-repo-analyzer/maintenance.flag}"
GRA_REMOTE_HEALTH="${GRA_REMOTE_HEALTH:-/opt/git-repo-analyzer/bin/health_check.py}"
GRA_SERVICE="${GRA_SERVICE:-git-repo-analyzer-backend}"
GRA_VERIFY_ATTEMPTS="${GRA_VERIFY_ATTEMPTS:-10}"
GRA_VERIFY_DELAY="${GRA_VERIFY_DELAY:-3}"

# Identical to release_manager.py VERSION_RE. Fact values are always written double-quoted,
# so numeric-looking ids (e.g. 20261129-123918) stay YAML strings.
VERSION_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'
SHA_RE='^[0-9a-f]{64}$'
PATH_RE='^/[A-Za-z0-9._/-]+$'
HOST_RE='^[A-Za-z0-9.-]+$'

fail() { # step code detail
  echo "RESULT status=FAILED step=$1 release=${CUR_RELEASE:-none} detail=$3" >&2
  exit "$2"
}

validate_inputs() {
  local id="$1" sha="${2:-}"
  [[ "$id" =~ $VERSION_RE && "$id" != *..* ]] || fail validate 4 "invalid release id '$id'"
  if [[ -n "$sha" || $# -ge 2 ]]; then
    [[ "$sha" =~ $SHA_RE ]] || fail validate 4 "invalid sha256 '$sha'"
  fi
  for p in "$GRA_FACT_FILE" "$GRA_STATE_FILE" "$GRA_MAINT_FLAG" "$GRA_REMOTE_HEALTH"; do
    [[ "$p" =~ $PATH_RE && "$p" != *..* ]] || fail validate 4 "unsafe path '$p'"
  done
  [[ "$GRA_VERIFY_HOST" =~ $HOST_RE ]] || fail validate 4 "unsafe verify host '$GRA_VERIFY_HOST'"
  [[ "$GRA_SERVICE" =~ ^[A-Za-z0-9@._-]+$ ]] || fail validate 4 "unsafe service name"
  for n in "$GRA_PUBLIC_PORT" "$GRA_BACKEND_PORT" "$GRA_VERIFY_ATTEMPTS" "$GRA_VERIFY_DELAY"; do
    [[ "$n" =~ ^[0-9]+$ ]] || fail validate 4 "numeric setting expected, got '$n'"
  done
}

remote() { # remote command string (all interpolated values are pre-validated)
  # shellcheck disable=SC2086
  ssh $GRA_SSH_OPTS "$GRA_SSH_TARGET" "$1"
}

cmd_read_prev() {
  validate_inputs "placeholder"
  local raw
  raw="$(remote "sudo -n sh -c 'if [ -f $GRA_STATE_FILE ]; then cat $GRA_STATE_FILE; else echo {}; fi'")" \
    || fail read-prev 13 "cannot read $GRA_STATE_FILE on $GRA_SSH_TARGET"
  printf '%s' "$raw" | python3 -I -c '
import json, re, sys
try:
    state = json.load(sys.stdin)
except Exception as exc:
    print(f"RESULT status=FAILED step=read-prev release=none detail=unparseable state: {exc}", file=sys.stderr)
    sys.exit(13)
kg = state.get("currentKnownGood") if isinstance(state, dict) else None
rid = kg.get("releaseId") if isinstance(kg, dict) else None
sha = kg.get("archiveSha256") if isinstance(kg, dict) else None
if isinstance(rid, str) and isinstance(sha, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", rid) \
        and ".." not in rid and re.fullmatch(r"[0-9a-f]{64}", sha):
    print(f"PREV_RELEASE_ID={rid}")
    print(f"PREV_RELEASE_SHA256={sha}")
else:
    print("PREV_RELEASE_ID=")
    print("PREV_RELEASE_SHA256=")
'
}

cmd_pin() {
  local id="$1" sha="$2"
  CUR_RELEASE="$id"
  validate_inputs "$id" "$sha"
  validate_origin
  local dir content readback
  dir="$(dirname "$GRA_FACT_FILE")"
  content="$(printf '# Managed by Jenkins (scripts/deploy_release.sh). Not managed by Puppet or Ansible.\ngra_release_version: "%s"\ngra_release_sha256: "%s"\ngra_public_origin: "%s"\n' "$id" "$sha" "$GRA_PUBLIC_ORIGIN")"
  echo "==> [pin] ${GRA_FACT_FILE} -> release=${id}"
  printf '%s\n' "$content" | remote "sudo -n sh -c 'umask 022; mkdir -p $dir && cat > $GRA_FACT_FILE.tmp.\$\$ && chmod 0644 $GRA_FACT_FILE.tmp.\$\$ && mv -f $GRA_FACT_FILE.tmp.\$\$ $GRA_FACT_FILE'" \
    || fail pin 10 "writing $GRA_FACT_FILE failed"
  readback="$(remote "sudo -n cat $GRA_FACT_FILE")" || fail pin 10 "reading back $GRA_FACT_FILE failed"
  [[ "$readback" == "$content" ]] || fail pin 10 "read-back mismatch for $GRA_FACT_FILE"
  echo "    pinned release=${id} sha256=${sha} public_origin=${GRA_PUBLIC_ORIGIN}"
}

validate_origin() {
  # Same rule as application::backend cors_origin, restricted to ONE origin:
  # scheme http/https, host [A-Za-z0-9][A-Za-z0-9.-]*, optional port 1-65535; no path, trailing
  # slash, query, fragment, credentials, wildcard, whitespace or quotes.
  local origin="$GRA_PUBLIC_ORIGIN" port
  [[ -n "$origin" ]] || fail validate 4 "GRA_PUBLIC_ORIGIN (Jenkins parameter PUBLIC_ORIGIN) is required; refusing to pin without the current app-server public origin"
  [[ "$origin" =~ ^https?://[A-Za-z0-9][A-Za-z0-9.-]*(:([0-9]{1,5}))?$ ]] \
    || fail validate 4 "invalid public origin '$origin' (expected http(s)://host[:port] with no path, query or fragment)"
  port="${BASH_REMATCH[2]:-}"
  if [[ -n "$port" ]] && (( 10#$port < 1 || 10#$port > 65535 )); then
    fail validate 4 "invalid port in public origin '$origin'"
  fi
}

cmd_converge() {
  echo "==> [converge] requesting bounded Puppet convergence on ${GRA_SSH_TARGET}"
  local rc=0
  PUPPET_SSH_TARGET="$GRA_SSH_TARGET" PUPPET_SSH_OPTS="$GRA_SSH_OPTS" bash "$CONVERGE" || rc=$?
  (( rc == 0 )) || fail converge 11 "request_puppet_convergence.sh exit=${rc}"
}

cmd_verify() {
  local id="$1"
  CUR_RELEASE="$id"
  validate_inputs "$id"
  echo "==> [verify] proving release=${id} is what app-server serves"
  # Remote, root-only checks: maintenance flag, Puppet release state, NGINX upstream,
  # systemd backend, and loopback identity through the real NGINX listener.
  local remote_out rc=0
  remote_out="$(remote "sudo -n /usr/bin/python3 - '$id' '$GRA_STATE_FILE' '$GRA_MAINT_FLAG' '$GRA_BACKEND_PORT' '$GRA_SERVICE' '$GRA_REMOTE_HEALTH' '$GRA_PUBLIC_PORT' '$GRA_VERIFY_ATTEMPTS' '$GRA_VERIFY_DELAY'" <<'PY'
import json, os, subprocess, sys
rid, state_file, maint, be_port, service, health, pub_port, attempts, delay = sys.argv[1:10]
def bad(step, detail):
    print(f"VERIFY_FAILED step={step} detail={detail}")
    sys.exit(1)
if os.path.lexists(maint):
    bad("maintenance", f"maintenance flag present at {maint}")
try:
    state = json.load(open(state_file))
except Exception as exc:
    bad("release-state", f"unreadable {state_file}: {exc}")
kg = state.get("currentKnownGood") or {}
if kg.get("releaseId") != rid:
    bad("release-state", f"currentKnownGood={kg.get('releaseId')!r} expected {rid!r}")
if (state.get("maintenance") or {}).get("active") is True:
    bad("release-state", "release-state.json reports maintenance active")
nt = subprocess.run(["nginx", "-T"], capture_output=True, text=True)
if nt.returncode != 0:
    bad("nginx-config", "nginx -T failed")
want = f"proxy_pass http://127.0.0.1:{be_port}/api/;"
if want not in nt.stdout:
    bad("nginx-upstream", f"'{want}' not found in active NGINX configuration")
sa = subprocess.run(["systemctl", "is-active", "--quiet", service])
if sa.returncode != 0:
    bad("backend-service", f"{service} is not active")
hc = subprocess.run(["/usr/bin/python3", health, "frontend", "--host", "127.0.0.1", "--port", pub_port,
                     "--expected-release", rid, "--attempts", attempts, "--delay", delay],
                    capture_output=True, text=True)
if hc.returncode != 0:
    bad("loopback-identity", (hc.stderr or hc.stdout).strip().replace("\n", " | "))
print(f"VERIFY_OK remote release={rid} upstream=127.0.0.1:{be_port} service={service}")
PY
)" || rc=$?
  printf '%s\n' "$remote_out"
  if (( rc != 0 )); then
    local step
    step="$(printf '%s' "$remote_out" | sed -n 's/.*VERIFY_FAILED step=\([^ ]*\).*/\1/p' | head -n1)"
    fail "verify-${step:-remote}" 12 "$(printf '%s' "$remote_out" | tail -n1)"
  fi
  # Cross-host check from the Jenkins agent through NGINX's public listener on app-server:
  # index.html app-release-id meta, /api/health releaseId + X-App-Release, and parity.
  local out
  if ! out="$(python3 -I "$LOCAL_HEALTH" frontend --host "$GRA_VERIFY_HOST" --port "$GRA_PUBLIC_PORT" \
        --expected-release "$id" --attempts "$GRA_VERIFY_ATTEMPTS" --delay "$GRA_VERIFY_DELAY" 2>&1)"; then
    fail verify-cross-host-identity 12 "$(printf '%s' "$out" | tr '\n' ' ')"
  fi
  printf '%s\n' "$out"
  echo "RESULT status=OK step=verify release=${id}"
}

usage() { sed -n '17,22p' "$0" >&2; exit 4; }

[[ $# -ge 1 ]] || usage
cmd="$1"; shift
case "$cmd" in
  read-prev) [[ $# -eq 0 ]] || usage; cmd_read_prev ;;
  pin)       [[ $# -eq 2 ]] || usage; cmd_pin "$1" "$2" ;;
  verify)    [[ $# -eq 1 ]] || usage; cmd_verify "$1" ;;
  activate)  [[ $# -eq 2 ]] || usage
             CUR_RELEASE="$1"; validate_inputs "$1" "$2"; validate_origin
             cmd_pin "$1" "$2"; cmd_converge; cmd_verify "$1"
             echo "RESULT status=OK step=activate release=$1" ;;
  *) usage ;;
esac

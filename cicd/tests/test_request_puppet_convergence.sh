#!/usr/bin/env bash
# ==============================================================================
# Test Suite: scripts/request_puppet_convergence.sh (C4) - fake-SSH behavioural tests
# Purpose: Verify privilege (sudo -n), Puppet --detailed-exitcodes mapping, lock-contention
#          retry bounds, remote timeout wiring, SSH transport failures, usage errors, and that
#          the helper never deletes lockfiles or stops/disables the Puppet agent.
# Scope:   Local only. A fake `ssh` on PATH emulates the remote agent; no network, no Puppet.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
HELPER="${PROJECT_ROOT}/scripts/request_puppet_convergence.sh"

TEST_TMP="$(mktemp -d /tmp/test_request_puppet_convergence.XXXXXX)"
trap 'rm -rf "${TEST_TMP}"' EXIT

mkdir -p "$TEST_TMP/bin"
# Fake ssh: consumes one "rc|output" entry per invocation from $FAKE_PLAN_FILE,
# records the remote command (last argument) to $FAKE_CMD_LOG.
cat > "$TEST_TMP/bin/ssh" <<'FAKE'
#!/usr/bin/env bash
remote_cmd="${@: -1}"
printf '%s\n' "$remote_cmd" >> "$FAKE_CMD_LOG"
line="$(head -n1 "$FAKE_PLAN_FILE")"
tail -n +2 "$FAKE_PLAN_FILE" > "$FAKE_PLAN_FILE.next" && mv "$FAKE_PLAN_FILE.next" "$FAKE_PLAN_FILE"
rc="${line%%|*}"; out="${line#*|}"
[[ -n "$out" ]] && printf '%b\n' "$out"
exit "$rc"
FAKE
chmod +x "$TEST_TMP/bin/ssh"

PASSED=0
TOTAL=0
LOCK_MSG='Notice: Run of Puppet configuration client already in progress; skipping  (/opt/puppetlabs/puppet/cache/state/agent_catalog_run.lock exists)'

# run_case NAME EXPECTED_EXIT EXPECTED_ATTEMPTS PLAN... -- [ENV=VAL ...]
run_case() {
  local name="$1" exp_rc="$2" exp_attempts="$3"; shift 3
  local plan=() envs=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do plan+=("$1"); shift; done
  [[ $# -gt 0 ]] && shift
  envs=("$@")
  TOTAL=$((TOTAL + 1))
  local dir="$TEST_TMP/case$TOTAL"; mkdir -p "$dir"
  printf '%s\n' "${plan[@]}" > "$dir/plan"; : > "$dir/cmds"
  set +e
  env PATH="$TEST_TMP/bin:$PATH" FAKE_PLAN_FILE="$dir/plan" FAKE_CMD_LOG="$dir/cmds" \
      PUPPET_SSH_TARGET="ubuntu@app-server" PUPPET_RETRY_DELAY_SEC=0 PUPPET_LOG_DIR="$dir/logs" \
      "${envs[@]}" bash "$HELPER" > "$dir/out" 2>&1
  local rc=$?
  set -e
  local attempts; attempts="$(wc -l < "$dir/cmds" | tr -d ' ')"
  echo -n "[Test ${TOTAL}] ${name}... "
  if [[ "$rc" == "$exp_rc" && ( "$exp_attempts" == "*" || "$attempts" == "$exp_attempts" ) ]]; then
    echo "PASS (exit=${rc}, attempts=${attempts})"; PASSED=$((PASSED + 1))
  else
    echo "FAIL (exit=${rc} expected ${exp_rc}; attempts=${attempts} expected ${exp_attempts})"
    sed -n '1,20p' "$dir/out"
  fi
  LAST_DIR="$dir"
}

assert_last() {
  local name="$1"; shift
  TOTAL=$((TOTAL + 1))
  echo -n "[Test ${TOTAL}] ${name}... "
  if "$@"; then echo "PASS"; PASSED=$((PASSED + 1)); else echo "FAIL"; sed -n '1,5p' "$LAST_DIR/cmds"; fi
}

echo "=============================================================================="
echo "Running Test Suite: C4 Puppet convergence helper (fake SSH)"
echo "=============================================================================="

run_case "Agent exit 0 (no changes) -> success" 0 1 "0|Notice: Applied catalog"
assert_last "Remote command runs as root via non-interactive sudo" grep -q '^sudo -n /opt/puppetlabs/bin/puppet agent ' "$LAST_DIR/cmds"
assert_last "Remote command uses --detailed-exitcodes and --no-usecacheonfailure" \
  bash -c "grep -q -- '--detailed-exitcodes' '$LAST_DIR/cmds' && grep -q -- '--no-usecacheonfailure' '$LAST_DIR/cmds'"
run_case "Agent exit 2 (changes applied) -> success" 0 1 "2|Notice: Applied catalog"
run_case "Agent exit 4 (resource failures) -> exit 3, no retry" 3 1 "4|Error: Exec[app_verify_backend_health_gate] returned 1"
run_case "Agent exit 6 (changes + failures) -> exit 3, no retry" 3 1 "6|Error: Exec[app_exit_maintenance] returned 1"
run_case "Lock contention then success -> retried, exit 0" 0 2 "1|${LOCK_MSG}" "2|Notice: Applied catalog"
run_case "Persistent lock contention -> bounded attempts, exit 2" 2 2 "1|${LOCK_MSG}" "1|${LOCK_MSG}" -- PUPPET_MAX_ATTEMPTS=2
run_case "Lock contention past PUPPET_MAX_TOTAL_SEC deadline -> exit 2 (attempts < max)" 2 '*' \
  "1|${LOCK_MSG}" "1|${LOCK_MSG}" "1|${LOCK_MSG}" "1|${LOCK_MSG}" "0|unused" -- PUPPET_MAX_TOTAL_SEC=1 PUPPET_RETRY_DELAY_SEC=2 PUPPET_MAX_ATTEMPTS=10
assert_last "Deadline (not attempt limit) ended the retries: fewer than 4 attempts, deadline message logged" \
  bash -c "[[ \$(wc -l < '$LAST_DIR/cmds') -lt 4 ]] && grep -q 'deadline exceeded' '$LAST_DIR/out'"
run_case "Agent exit 1 without lock text (catalog failure) -> exit 3, no retry" 3 1 "1|Error: Could not retrieve catalog from remote server"
run_case "apt 'Could not get lock' text is NOT Puppet lock contention -> exit 3" 3 1 "1|E: Could not get lock /var/lib/dpkg/lock-frontend"
run_case "Agent administratively disabled -> exit 3 (never re-enabled by helper)" 3 1 "1|Notice: Skipping run of Puppet configuration client; administratively disabled"
run_case "SSH transport failure (255) -> exit 5" 5 1 "255|ssh: connect to host app-server port 22: Connection timed out"
run_case "Remote timeout exit 124 -> exit 3" 3 1 "124|" -- PUPPET_REMOTE_TIMEOUT_SEC=5
assert_last "Remote timeout is enforced on the remote side (sudo -n timeout --kill-after=30 5 ...)" \
  grep -q '^sudo -n timeout --kill-after=30 5 /opt/puppetlabs/bin/puppet agent ' "$LAST_DIR/cmds"
run_case "Unexpected exit status -> exit 3" 3 1 "42|weird"
run_case "Missing PUPPET_SSH_TARGET -> usage exit 4" 4 0 "0|unused" -- PUPPET_SSH_TARGET=
run_case "Non-numeric config -> usage exit 4" 4 0 "0|unused" -- PUPPET_MAX_ATTEMPTS=abc
run_case "Agent command without --detailed-exitcodes rejected -> exit 4" 4 0 "0|unused" -- "PUPPET_AGENT_CMD=/opt/puppetlabs/bin/puppet agent --onetime"

TOTAL=$((TOTAL + 1))
echo -n "[Test ${TOTAL}] No case ever deleted lockfiles or stopped/disabled/restarted the agent... "
if ! cat "$TEST_TMP"/case*/cmds | grep -Eq 'rm |unlink|agent_catalog_run\.lock|systemctl|service puppet|--disable|--enable'; then
  echo "PASS"; PASSED=$((PASSED + 1))
else
  echo "FAIL"
fi

echo "=============================================================================="
echo "C4 convergence helper results: ${PASSED}/${TOTAL} checks passed."
echo "=============================================================================="
[[ $PASSED -eq $TOTAL ]]

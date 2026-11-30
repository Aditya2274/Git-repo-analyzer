#!/usr/bin/env bash
set -euo pipefail

# Requests a one-shot Puppet agent convergence on a remote host with bounded retry
# on Puppet lock contention only. Never deletes lockfiles, never stops/restarts
# the periodic Puppet agent.
#
# The remote run is executed as root (sudo -n, non-interactive) with
# --detailed-exitcodes so failed resources (e.g. release health gates) are NOT
# reported as success, and with --no-usecacheonfailure so a catalog compilation
# failure is never masked by silently applying the previously cached catalog.
#
# Required env:
#   PUPPET_SSH_TARGET   e.g. ubuntu@app-server
# Optional env:
#   PUPPET_SSH_OPTS            default: "-o BatchMode=yes -o ConnectTimeout=15"
#   PUPPET_AGENT_CMD           default: "/opt/puppetlabs/bin/puppet agent --onetime --no-daemonize
#                                        --detailed-exitcodes --no-usecacheonfailure --color=false"
#                              (always executed via "sudo -n" on the remote host)
#   PUPPET_MAX_ATTEMPTS        default: 10
#   PUPPET_RETRY_DELAY_SEC     default: 15
#   PUPPET_MAX_TOTAL_SEC       default: 300   (retry deadline checked before each attempt)
#   PUPPET_REMOTE_TIMEOUT_SEC  default: 0 (disabled). When > 0 the Puppet run itself is bounded
#                              ON THE REMOTE HOST via coreutils timeout (TERM, then KILL after 30s),
#                              and the local ssh client gets a +60s safety bound.
#   PUPPET_LOG_DIR             default: fresh mktemp directory
#
# Puppet agent --detailed-exitcodes contract:
#   0 = run succeeded, no changes          -> success
#   2 = run succeeded, changes applied     -> success
#   4 = run had resource failures          -> failure
#   6 = changes AND resource failures      -> failure
#   1 = run could not complete (includes "already in progress" lock contention) -> retry only if lock
#
# Exit codes of this helper:
#   0  convergence succeeded (agent exit 0 or 2)
#   2  lock contention retries exhausted / retry deadline exceeded
#   3  Puppet run failed (resource failures 4/6, non-lock exit 1, remote timeout 124/137, other)
#   4  usage/configuration error
#   5  SSH transport failure (ssh exit 255) - Puppet result unknown

PUPPET_SSH_TARGET="${PUPPET_SSH_TARGET:-}"
PUPPET_SSH_OPTS="${PUPPET_SSH_OPTS:--o BatchMode=yes -o ConnectTimeout=15}"
PUPPET_AGENT_CMD="${PUPPET_AGENT_CMD:-/opt/puppetlabs/bin/puppet agent --onetime --no-daemonize --detailed-exitcodes --no-usecacheonfailure --color=false}"
PUPPET_MAX_ATTEMPTS="${PUPPET_MAX_ATTEMPTS:-10}"
PUPPET_RETRY_DELAY_SEC="${PUPPET_RETRY_DELAY_SEC:-15}"
PUPPET_MAX_TOTAL_SEC="${PUPPET_MAX_TOTAL_SEC:-300}"
PUPPET_REMOTE_TIMEOUT_SEC="${PUPPET_REMOTE_TIMEOUT_SEC:-0}"
PUPPET_LOG_DIR="${PUPPET_LOG_DIR:-}"

if [[ -z "$PUPPET_SSH_TARGET" ]]; then
  echo "ERROR: PUPPET_SSH_TARGET is required" >&2
  exit 4
fi
for n in "$PUPPET_MAX_ATTEMPTS" "$PUPPET_RETRY_DELAY_SEC" "$PUPPET_MAX_TOTAL_SEC" "$PUPPET_REMOTE_TIMEOUT_SEC"; do
  if ! [[ "$n" =~ ^[0-9]+$ ]]; then
    echo "ERROR: numeric config expected, got '$n'" >&2
    exit 4
  fi
done
if (( PUPPET_MAX_ATTEMPTS < 1 || PUPPET_MAX_TOTAL_SEC < 1 )); then
  echo "ERROR: PUPPET_MAX_ATTEMPTS and PUPPET_MAX_TOTAL_SEC must be >= 1" >&2
  exit 4
fi
case "$PUPPET_AGENT_CMD" in
  *--detailed-exitcodes*) ;;
  *) echo "ERROR: PUPPET_AGENT_CMD must include --detailed-exitcodes (exit 0 would otherwise hide failed resources)" >&2
     exit 4 ;;
esac

if [[ -z "$PUPPET_LOG_DIR" ]]; then
  PUPPET_LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/puppet-convergence.XXXXXX")"
fi
mkdir -p "$PUPPET_LOG_DIR"

# Remote command: always root via non-interactive sudo; optionally bounded on the remote side.
if (( PUPPET_REMOTE_TIMEOUT_SEC > 0 )); then
  REMOTE_CMD="sudo -n timeout --kill-after=30 ${PUPPET_REMOTE_TIMEOUT_SEC} ${PUPPET_AGENT_CMD}"
else
  REMOTE_CMD="sudo -n ${PUPPET_AGENT_CMD}"
fi

start_epoch="$(date +%s)"
attempt=1

is_lock_contention() {
  local out_file="$1"
  # Puppet 8 agent lock contention: "Run of Puppet configuration client already in progress;
  # skipping (.../agent_catalog_run.lock exists)". Only consulted when the agent exits 1.
  grep -Eqi 'already in progress; skipping|agent_catalog_run\.lock|LockError' "$out_file"
}

while (( attempt <= PUPPET_MAX_ATTEMPTS )); do
  now_epoch="$(date +%s)"
  elapsed=$(( now_epoch - start_epoch ))
  if (( elapsed > PUPPET_MAX_TOTAL_SEC )); then
    echo "ERROR: Puppet convergence retry deadline exceeded (${elapsed}s > ${PUPPET_MAX_TOTAL_SEC}s)" >&2
    exit 2
  fi

  out_file="$PUPPET_LOG_DIR/puppet-convergence-attempt-${attempt}.log"
  echo "==> Puppet convergence attempt ${attempt}/${PUPPET_MAX_ATTEMPTS} (elapsed=${elapsed}s)"
  set +e
  if (( PUPPET_REMOTE_TIMEOUT_SEC > 0 )) && command -v timeout >/dev/null 2>&1; then
    # shellcheck disable=SC2086
    timeout "$(( PUPPET_REMOTE_TIMEOUT_SEC + 60 ))" ssh $PUPPET_SSH_OPTS "$PUPPET_SSH_TARGET" "$REMOTE_CMD" >"$out_file" 2>&1
    rc=$?
  else
    # shellcheck disable=SC2086
    ssh $PUPPET_SSH_OPTS "$PUPPET_SSH_TARGET" "$REMOTE_CMD" >"$out_file" 2>&1
    rc=$?
  fi
  set -e

  echo "--- puppet output (attempt ${attempt}, rc=${rc}) ---"
  cat "$out_file" || true
  echo "--- end puppet output ---"

  case "$rc" in
    0)
      echo "Puppet convergence succeeded on attempt ${attempt} (no changes)."
      exit 0 ;;
    2)
      echo "Puppet convergence succeeded on attempt ${attempt} (changes applied)."
      exit 0 ;;
    4|6)
      echo "ERROR: Puppet run reported resource failures (rc=${rc})." >&2
      exit 3 ;;
    124|137)
      echo "ERROR: Puppet run exceeded the remote timeout (${PUPPET_REMOTE_TIMEOUT_SEC}s, rc=${rc})." >&2
      exit 3 ;;
    255)
      echo "ERROR: SSH transport failure (rc=255); Puppet result unknown." >&2
      exit 5 ;;
    1)
      if is_lock_contention "$out_file"; then
        if (( attempt == PUPPET_MAX_ATTEMPTS )); then
          echo "ERROR: Puppet lock contention persisted after ${attempt} attempts." >&2
          exit 2
        fi
        now_epoch="$(date +%s)"
        elapsed=$(( now_epoch - start_epoch ))
        remaining=$(( PUPPET_MAX_TOTAL_SEC - elapsed ))
        if (( remaining <= 0 )); then
          echo "ERROR: Puppet convergence retry deadline exceeded after lock contention." >&2
          exit 2
        fi
        sleep_for="$PUPPET_RETRY_DELAY_SEC"
        if (( sleep_for > remaining )); then
          sleep_for="$remaining"
        fi
        echo "Lock contention detected; retrying in ${sleep_for}s (no lockfile deletion, no agent stop/restart)."
        sleep "$sleep_for"
        attempt=$(( attempt + 1 ))
        continue
      fi
      echo "ERROR: Puppet run could not complete (rc=1, not lock contention)." >&2
      exit 3 ;;
    *)
      echo "ERROR: Puppet convergence failed with unexpected exit status (rc=${rc})." >&2
      exit 3 ;;
  esac
done

echo "ERROR: Puppet convergence attempts exhausted." >&2
exit 2

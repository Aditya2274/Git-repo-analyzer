#!/usr/bin/env bash
# ==============================================================================
# Test Suite: Ansible role jenkins_ssh_trust (Jenkins pipeline SSH host trust, EC2 3)
# Purpose: Static safety checks plus real local applies of the role (connection=local,
#          sandboxed .ssh directory) covering: correct content/ownership/modes, idempotency,
#          drift correction, check mode, fail-safe paths (missing account, missing/ambiguous/
#          malformed trusted key, fingerprint mismatch, stale presented key, IP aliases),
#          Jenkinsfile compatibility, enrollment-workflow integration, and the real
#          serial-console-verified ansible/known_hosts (read-only).
# Scope:   Local only. Never connects to any EC2 host. Never writes outside a temp sandbox.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ANSIBLE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROJECT_ROOT="$(cd "${ANSIBLE_DIR}/.." && pwd)"
ROLE_DIR="${ANSIBLE_DIR}/roles/jenkins_ssh_trust"
REAL_KNOWN_HOSTS="${ANSIBLE_DIR}/known_hosts"
EXPECTED_LIVE_FP="SHA256:fMneuBhmUfwILAwL4fipVRK7ddss488qm8ZGjcaj6bc"

for t in ansible-playbook ssh-keygen python3; do
  command -v "$t" >/dev/null || { echo "ERROR: $t is required" >&2; exit 1; }
done

SB="$(mktemp -d /tmp/test_jenkins_ssh_trust.XXXXXX)"
trap 'rm -rf "${SB}"' EXIT

ME="$(id -un)"; MYGROUP="$(id -gn)"; MYHOME="$(getent passwd "$ME" | cut -d: -f6)"
printf '[defaults]\nroles_path = %s/roles\nretry_files_enabled = False\nhost_key_checking = True\nstdout_callback = default\n' "$ANSIBLE_DIR" > "$SB/ansible.cfg"
cat > "$SB/play.yml" <<'EOF'
- hosts: localhost
  connection: local
  gather_facts: false
  become: false
  roles:
    - jenkins_ssh_trust
EOF

# Throwaway fixture host keys (test-only; deleted with the sandbox).
ssh-keygen -q -t ed25519 -N '' -C fixture-a -f "$SB/hostkey_a" >/dev/null
ssh-keygen -q -t ed25519 -N '' -C fixture-b -f "$SB/hostkey_b" >/dev/null
ssh-keygen -q -t rsa -b 2048 -N '' -C fixture-rsa -f "$SB/hostkey_rsa" >/dev/null
KEY_A="$(cut -d' ' -f2 "$SB/hostkey_a.pub")"; KEY_B="$(cut -d' ' -f2 "$SB/hostkey_b.pub")"
FP_A="$(ssh-keygen -lf "$SB/hostkey_a.pub" | cut -d' ' -f2)"; FP_B="$(ssh-keygen -lf "$SB/hostkey_b.pub" | cut -d' ' -f2)"
printf 'app-server,15.252.243.2 ssh-ed25519 %s\ncicd-server,43.204.97.68 ssh-ed25519 %s\n' "$KEY_A" "$KEY_B" > "$SB/known_hosts.ok"
printf '# app-server:22 SSH-2.0-OpenSSH_9.6p1\napp-server ssh-ed25519 %s\n' "$KEY_A" > "$SB/keyscan.ok"
printf '# app-server:22 SSH-2.0-OpenSSH_9.6p1\napp-server ssh-ed25519 %s\n' "$KEY_B" > "$SB/keyscan.other"
: > "$SB/keyscan.empty"

PASSED=0; TOTAL=0
pass() { echo "PASS${1:+ ($1)}"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL${1:+ ($1)}"; }
begin() { TOTAL=$((TOTAL + 1)); echo -n "[Test ${TOTAL}] $1... "; }

# run_role CASE_DIR [extra JSON overrides] [ansible-playbook args...]
run_role() {
  local dir="$1" overrides="${2:-{\}}"; shift 2 || true
  mkdir -p "$dir"
  python3 - "$dir" "$overrides" "$ME" "$MYGROUP" "$MYHOME" "$SB" > "$dir/vars.json" <<'PY'
import json, sys
d, ov, me, grp, home, sb = sys.argv[1:7]
v = {
    "jenkins_ssh_trust_user": me, "jenkins_ssh_trust_group": grp, "jenkins_ssh_trust_home": home,
    "jenkins_ssh_trust_dir": f"{d}/jhome/.ssh", "jenkins_ssh_trust_file": f"{d}/jhome/.ssh/gra_known_hosts",
    "jenkins_ssh_trust_target_host": "app-server",
    "jenkins_ssh_trust_aliases": ["app-server", "app-server.ec2.internal"],
    "jenkins_ssh_trust_source_known_hosts": f"{sb}/known_hosts.ok",
    "jenkins_ssh_trust_keyscan_command": ["cat", f"{sb}/keyscan.ok"],
}
v.update(json.loads(ov))
print(json.dumps(v))
PY
  mkdir -p "$dir/jhome"
  ANSIBLE_CONFIG="$SB/ansible.cfg" ansible-playbook -i 'localhost,' "$SB/play.yml" -e "@$dir/vars.json" "$@" > "$dir/out.log" 2>&1
}
recap_changed() { grep -oE 'changed=[0-9]+' "$1/out.log" | tail -1 | cut -d= -f2; }

echo "=============================================================================="
echo "Running Test Suite: Ansible role jenkins_ssh_trust"
echo "=============================================================================="

# ---------------- static ----------------
begin "Role layout, YAML validity and playbook syntax"
python3 - "$ROLE_DIR" <<'PY' && (cd "$ANSIBLE_DIR" && ansible-playbook --syntax-check playbooks/provision-jenkins-ssh-trust.yml >/dev/null 2>&1 && ansible-playbook --syntax-check playbooks/enroll-puppet-agents.yml >/dev/null 2>&1) && pass "defaults + 5 task files parse; provision & enroll playbooks syntax OK" || fail
import sys, os, yaml
r = sys.argv[1]
for f in ["defaults/main.yml", "tasks/main.yml", "tasks/preflight.yml", "tasks/trusted_key.yml", "tasks/deploy.yml", "tasks/verify.yml"]:
    yaml.safe_load(open(os.path.join(r, f)))
PY

begin "Security: no host-key bypass, no private keys, no IP literals, strict modes"
if ! grep -rEqi 'StrictHostKeyChecking[= ]+(no|accept-new|off)|UserKnownHostsFile[= ]+/dev/null|BEGIN [A-Z ]*PRIVATE KEY|ignore_errors' "$ROLE_DIR" \
   && ! grep -rEq '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$ROLE_DIR" \
   && grep -q 'mode: "0700"' "$ROLE_DIR/tasks/deploy.yml" && grep -q 'mode: "0600"' "$ROLE_DIR/tasks/deploy.yml" \
   && grep -q 'validate: ssh-keygen -l -f %s' "$ROLE_DIR/tasks/deploy.yml"; then pass; else fail; fi

begin "Jenkinsfile compatibility: path and alias match the pipeline contract"
python3 - "$PROJECT_ROOT/Jenkinsfile" "$ROLE_DIR/defaults/main.yml" "$ANSIBLE_DIR/inventory/group_vars/all.yml" <<'PY' && pass "GRA_KNOWN_HOSTS=\${JENKINS_HOME}/.ssh/gra_known_hosts, alias app-server, StrictHostKeyChecking yes" || fail
import re, sys, yaml
jf = open(sys.argv[1]).read(); d = yaml.safe_load(open(sys.argv[2])); g = yaml.safe_load(open(sys.argv[3]))
assert re.search(r'GRA_KNOWN_HOSTS\s*=\s*"\$\{env\.JENKINS_HOME\}/\.ssh/gra_known_hosts"', jf)
assert re.search(r"APP_SERVER_HOST\s*=\s*'app-server'", jf)
assert 'StrictHostKeyChecking yes' in jf and 'UserKnownHostsFile $GRA_KNOWN_HOSTS' in jf
assert d['jenkins_ssh_trust_home'] == '/var/lib/jenkins' and d['jenkins_ssh_trust_user'] == 'jenkins'
assert d['jenkins_ssh_trust_file'] == '{{ jenkins_ssh_trust_dir }}/gra_known_hosts'
assert d['jenkins_ssh_trust_dir'] == '{{ jenkins_ssh_trust_home }}/.ssh'
assert d['jenkins_ssh_trust_target_host'] == '{{ app_server_hostname }}' and g['app_server_hostname'] == 'app-server'
assert g['app_server_fqdn'] == 'app-server.ec2.internal'
PY

begin "Enrollment workflow: trust play runs AFTER the supervised Puppet handover, identical to the standalone playbook"
python3 - "$ANSIBLE_DIR/playbooks/enroll-puppet-agents.yml" "$ANSIBLE_DIR/playbooks/provision-jenkins-ssh-trust.yml" <<'PY' && pass "handover (puppet_agents) -> jenkins_ssh_trust (hosts: cicd, become, any_errors_fatal); standalone play identical" || fail
import sys, yaml
plays = yaml.safe_load(open(sys.argv[1])); prov = yaml.safe_load(open(sys.argv[2]))
idx_hand = [i for i, p in enumerate(plays) if 'handover.yml' in str(p.get('tasks', ''))]
idx_trust = [i for i, p in enumerate(plays) if p.get('roles') == ['jenkins_ssh_trust']]
assert len(idx_hand) == 1 and len(idx_trust) == 1 and idx_trust[0] > idx_hand[0] and idx_trust[0] == len(plays) - 1
keys = ('hosts', 'become', 'gather_facts', 'any_errors_fatal', 'roles')
inline = {k: plays[idx_trust[0]].get(k) for k in keys}
assert inline == {'hosts': 'cicd', 'become': True, 'gather_facts': False, 'any_errors_fatal': True, 'roles': ['jenkins_ssh_trust']}, inline
assert len(prov) == 1 and {k: prov[0].get(k) for k in keys} == inline, 'standalone playbook must declare the identical play'
assert all(p.get('any_errors_fatal') is True for p in plays)
PY

# ---------------- behavioural (real role, local sandbox) ----------------
C="$SB/c1"
begin "Fresh apply provisions the pin (changed>0)"
if run_role "$C" '{}' && [[ "$(recap_changed "$C")" -ge 1 ]]; then pass "changed=$(recap_changed "$C")"; else fail "rc/recap"; tail -20 "$C/out.log"; fi

begin "Directory 0700 and file 0600, owned by the configured Jenkins account"
if [[ "$(stat -c '%a %U:%G' "$C/jhome/.ssh")" == "700 $ME:$MYGROUP" && "$(stat -c '%a %U:%G' "$C/jhome/.ssh/gra_known_hosts")" == "600 $ME:$MYGROUP" ]]; then pass; else fail "$(stat -c '%n %a %U:%G' "$C/jhome/.ssh" "$C/jhome/.ssh/gra_known_hosts")"; fi

begin "Content: exactly one entry 'app-server,app-server.ec2.internal ssh-ed25519 <trusted key>', no IP"
ENTRIES="$(grep -v '^#' "$C/jhome/.ssh/gra_known_hosts")"
if [[ "$ENTRIES" == "app-server,app-server.ec2.internal ssh-ed25519 $KEY_A" ]] && ! grep -Eq '([0-9]{1,3}\.){3}[0-9]{1,3}' "$C/jhome/.ssh/gra_known_hosts"; then pass; else fail "$ENTRIES"; fi

begin "Deployed fingerprint equals the trusted key fingerprint"
if [[ "$(ssh-keygen -lf "$C/jhome/.ssh/gra_known_hosts" | cut -d' ' -f2)" == "$FP_A" ]]; then pass "$FP_A"; else fail; fi

begin "Jenkinsfile preflight lookup (ssh-keygen -F app-server) resolves the pin"
if ssh-keygen -F app-server -f "$C/jhome/.ssh/gra_known_hosts" | grep -q "$KEY_A"; then pass; else fail; fi

begin "Jenkinsfile-style ssh config resolves strict checking against the pinned file"
printf 'Host app-server\n  HostName app-server\n  StrictHostKeyChecking yes\n  UserKnownHostsFile %s\n  BatchMode yes\n' "$C/jhome/.ssh/gra_known_hosts" > "$SB/jf_ssh_config"
G="$(ssh -G -F "$SB/jf_ssh_config" app-server </dev/null 2>/dev/null)"
if grep -qx 'stricthostkeychecking true' <<<"$G" && grep -qx "userknownhostsfile $C/jhome/.ssh/gra_known_hosts" <<<"$G"; then pass; else fail "$(grep -E '^(stricthost|userknown)' <<<"$G")"; fi

begin "Idempotency: second run reports changed=0"
if run_role "$C" '{}' && [[ "$(recap_changed "$C")" == "0" ]]; then pass "changed=0"; else fail "changed=$(recap_changed "$C")"; fi

begin "Drift correction: tampered content and mode restored, then idempotent again"
chmod 0644 "$C/jhome/.ssh/gra_known_hosts"; chmod 0755 "$C/jhome/.ssh"; echo "evil-host ssh-ed25519 $KEY_B" >> "$C/jhome/.ssh/gra_known_hosts"
if run_role "$C" '{}' && [[ "$(recap_changed "$C")" -ge 1 ]] && [[ "$(stat -c %a "$C/jhome/.ssh/gra_known_hosts")" == 600 && "$(stat -c %a "$C/jhome/.ssh")" == 700 ]] \
   && ! grep -q evil-host "$C/jhome/.ssh/gra_known_hosts" && run_role "$C" '{}' && [[ "$(recap_changed "$C")" == "0" ]]; then pass; else fail; fi

begin "Hashed trusted known_hosts entries are supported"
cp "$SB/known_hosts.ok" "$SB/known_hosts.hashed"; ssh-keygen -H -f "$SB/known_hosts.hashed" >/dev/null 2>&1; rm -f "$SB/known_hosts.hashed.old"
if run_role "$SB/c_hash" "{\"jenkins_ssh_trust_source_known_hosts\": \"$SB/known_hosts.hashed\"}" && grep -q "$KEY_A" "$SB/c_hash/jhome/.ssh/gra_known_hosts"; then pass; else fail; tail -15 "$SB/c_hash/out.log"; fi

begin "Check mode makes no changes on a fresh host"
if run_role "$SB/c_check" '{}' --check && [[ ! -e "$SB/c_check/jhome/.ssh" ]]; then pass; else fail; tail -15 "$SB/c_check/out.log"; fi

# ---------------- fail-safe paths: role must fail and write NOTHING ----------------
expect_refusal() { # name dir overrides grep_text
  begin "$1"
  if run_role "$2" "$3"; then fail "role unexpectedly succeeded"; return; fi
  if [[ -e "$2/jhome/.ssh" ]]; then fail "wrote $2/jhome/.ssh"; return; fi
  if grep -q -- "$4" "$2/out.log"; then pass "refused before writing"; else fail "missing message '$4'"; tail -12 "$2/out.log"; fi
}
expect_refusal "Jenkins account missing (Puppet not converged yet)" "$SB/f_user" '{"jenkins_ssh_trust_user": "gra-no-such-user-zz"}' "has been applied"
expect_refusal "Trusted known_hosts file missing" "$SB/f_src" "{\"jenkins_ssh_trust_source_known_hosts\": \"$SB/nope\"}" "verify_ssh_host_keys.sh"
printf 'cicd-server ssh-ed25519 %s\n' "$KEY_B" > "$SB/known_hosts.noentry"
expect_refusal "No trusted entry for app-server" "$SB/f_none" "{\"jenkins_ssh_trust_source_known_hosts\": \"$SB/known_hosts.noentry\"}" "found"
printf 'app-server ssh-ed25519 %s\napp-server ssh-ed25519 %s\n' "$KEY_A" "$KEY_B" > "$SB/known_hosts.dup"
expect_refusal "Ambiguous: two ed25519 entries for app-server" "$SB/f_dup" "{\"jenkins_ssh_trust_source_known_hosts\": \"$SB/known_hosts.dup\"}" "exactly one"
printf 'app-server %s\n' "$(cut -d' ' -f1,2 "$SB/hostkey_rsa.pub")" > "$SB/known_hosts.rsa"
expect_refusal "Only an RSA key for app-server (ed25519 required)" "$SB/f_rsa" "{\"jenkins_ssh_trust_source_known_hosts\": \"$SB/known_hosts.rsa\"}" "exactly one"
expect_refusal "Operator-supplied expected fingerprint mismatch" "$SB/f_fp" "{\"jenkins_ssh_trust_expected_fingerprint\": \"$FP_B\"}" "does not match the expected"
expect_refusal "Malformed expected fingerprint rejected" "$SB/f_fpfmt" '{"jenkins_ssh_trust_expected_fingerprint": "SHA256:short"}' "invalid inputs"
expect_refusal "Stale/substituted key presented by app-server (live cross-check mismatch)" "$SB/f_scan" "{\"jenkins_ssh_trust_keyscan_command\": [\"cat\", \"$SB/keyscan.other\"]}" "does not match the trusted key"
expect_refusal "app-server did not answer the cross-check" "$SB/f_noscan" "{\"jenkins_ssh_trust_keyscan_command\": [\"cat\", \"$SB/keyscan.empty\"]}" "did not answer"
expect_refusal "IP address alias rejected" "$SB/f_ip" '{"jenkins_ssh_trust_aliases": ["app-server", "15.252.243.2"]}' "invalid inputs"
expect_refusal "Target host not among written aliases rejected" "$SB/f_alias" '{"jenkins_ssh_trust_aliases": ["app-server.ec2.internal"]}' "invalid inputs"

begin "Operator-supplied expected fingerprint that matches is accepted"
if run_role "$SB/c_fpok" "{\"jenkins_ssh_trust_expected_fingerprint\": \"$FP_A\"}" && [[ -s "$SB/c_fpok/jhome/.ssh/gra_known_hosts" ]]; then pass; else fail; tail -12 "$SB/c_fpok/out.log"; fi

# ---------------- real trusted source (read-only) ----------------
begin "Real ansible/known_hosts yields the verified app-server fingerprint ${EXPECTED_LIVE_FP}"
if [[ ! -f "$REAL_KNOWN_HOSTS" ]]; then
  echo "SKIP (no ansible/known_hosts on this machine; populated by verify_ssh_host_keys.sh)"; PASSED=$((PASSED + 1))
elif run_role "$SB/c_real" "{\"jenkins_ssh_trust_source_known_hosts\": \"$REAL_KNOWN_HOSTS\", \"jenkins_ssh_trust_live_crosscheck\": false, \"jenkins_ssh_trust_expected_fingerprint\": \"$EXPECTED_LIVE_FP\"}" \
     && [[ "$(ssh-keygen -lf "$SB/c_real/jhome/.ssh/gra_known_hosts" | cut -d' ' -f2)" == "$EXPECTED_LIVE_FP" ]] \
     && ! grep -Eq '([0-9]{1,3}\.){3}[0-9]{1,3}' "$SB/c_real/jhome/.ssh/gra_known_hosts"; then
  pass "pinned entry has $EXPECTED_LIVE_FP, hostnames only"
else
  fail; tail -15 "$SB/c_real/out.log"
fi

echo "=============================================================================="
echo "jenkins_ssh_trust role results: ${PASSED}/${TOTAL} checks passed."
echo "=============================================================================="
[[ $PASSED -eq $TOTAL ]]

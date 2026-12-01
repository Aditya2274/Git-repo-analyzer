#!/usr/bin/env bash
# ==============================================================================
# Test Suite: Release pin via Facter external fact + rollback compatibility (C6 / Puppet)
# Purpose: Prove the Jenkins-owned fact pin (gra_release_version / gra_release_sha256) drives
#          application::release_version / application::expected_sha256 through the repo's real
#          Hiera data, fails safe, keeps checksum enforcement, and that re-pinning the previous
#          known-good release is a correct rollback with the unmodified release_manager.py.
# Note:    Locally, --pluginfactdest stands in for /etc/puppetlabs/facter/facts.d (the live,
#          Jenkins-written location; pluginfactdest itself is purged by pluginsync on agents).
# ==============================================================================
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PUPPET_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROJECT_ROOT="$(cd "${PUPPET_DIR}/.." && pwd)"
export PROJECT_ROOT
# Never inherit release-pin environment facts: this suite must exercise missing/invalid pins itself.
unset FACTER_gra_release_version FACTER_gra_release_sha256 FACTER_gra_public_origin

find_node24() {
  local c
  c="$(command -v node || true)"
  if [[ -n "$c" ]] && "$c" -v 2>/dev/null | grep -q '^v24\.'; then echo "$c"; return 0; fi
  for c in $(ls -d "${NVM_DIR:-$HOME/.nvm}"/versions/node/v24.*/bin/node 2>/dev/null | sort -rV); do
    [[ -x "$c" ]] && "$c" -v | grep -q '^v24\.' && { echo "$c"; return 0; }
  done
  return 1
}
NODE24_BIN="$(find_node24)" || { echo "ERROR: Node.js 24 is required (PATH or NVM)" >&2; exit 1; }
export NODE24_BIN
command -v puppet >/dev/null || { echo "ERROR: puppet is required" >&2; exit 1; }
for f in backend/dist/server.js frontend/dist/index.html; do
  [[ -f "$PROJECT_ROOT/$f" ]] || { echo "ERROR: missing compiled $f (run the backend/frontend builds first)" >&2; exit 1; }
done

echo "=============================================================================="
echo "Running Test Suite: Release pin fact + rollback compatibility"
echo "=============================================================================="
python3 -I - <<'PYEOF'
"""Release pin (Facter external fact -> Hiera) and rollback compatibility suite.

V1-V4: the Jenkins-owned fact pin through the REAL repo hiera.yaml + hieradata (common.yaml and
       nodes/app-server.yaml): next-run collection, Hiera resolution of both values, fail-safe
       handling of missing/invalid facts, and checksum enforcement of the staged artifact.
R1-R4: rollback compatibility with release_manager.py through the full `application` class
       (systemd mode, manage_service=false sandbox as in test_phase5b_application.sh Test 10).
"""
import hashlib, http.server, io, json, os, shutil, subprocess, sys, tarfile, tempfile, threading, time

REPO = os.environ['PROJECT_ROOT']
PUPPET_DIR = os.path.join(REPO, 'puppet')
NODE24 = os.environ['NODE24_BIN']

results = []
def check(name, cond, detail=''):
    results.append((name, bool(cond), detail))
    print(f"{'PASS' if cond else 'FAIL'}  {name}" + (f"  -- {detail}" if detail and not cond else ''))

sandbox = tempfile.mkdtemp(prefix='gra-vpin-')
try:
    for d in ('var/lib', 'etc', 'cache/staging', 'systemd', 'nginx/conf.d', 'nginx/sites-available',
              'nginx/sites-enabled', 'facts.d', 'hiera/hieradata/nodes'):
        os.makedirs(os.path.join(sandbox, d), exist_ok=True)

    # --- Hiera: the repo's real hiera.yaml hierarchy and hieradata (datadir made absolute) ---
    with open(os.path.join(sandbox, 'hiera/hiera.yaml'), 'w') as fh:
        fh.write(open(os.path.join(PUPPET_DIR, 'hiera.yaml')).read().replace(
            'datadir: hieradata', f"datadir: {PUPPET_DIR}/hieradata"))
    fact_file = os.path.join(sandbox, 'facts.d/gra_release.yaml')

    def pin(version, sha, *, raw=None):
        tmp = fact_file + '.tmp'
        with open(tmp, 'w') as fh:
            fh.write(raw if raw is not None else f'gra_release_version: "{version}"\ngra_release_sha256: "{sha}"\n')
        os.replace(tmp, fact_file)

    def unpin():
        if os.path.exists(fact_file):
            os.remove(fact_file)

    # --- fake backend/frontend servers (same contract as Test 10) ---
    class S: backend_code = 200
    st = S()
    def cur_rel():
        mf = os.path.join(sandbox, 'opt/current/release-manifest.json')
        return json.load(open(mf))['releaseId'] if os.path.isfile(mf) else '0.0.0'
    def fe_html():
        idx = os.path.join(sandbox, 'www/dist/index.html')
        return open(idx, 'rb').read() if os.path.isfile(idx) else b'<html><body><div id="root"></div></body></html>'
    def be(h, code):
        h.send_response(code); h.send_header('Content-Type', 'application/json')
        rel = cur_rel()
        if code == 200:
            h.send_header('X-App-Release', rel)
            body = json.dumps({'status': 'UP', 'timestamp': 't', 'releaseId': rel}).encode()
        else:
            body = b'{"status":"DOWN"}'
        h.end_headers(); h.wfile.write(body)
    class B(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == '/api/health': be(self, st.backend_code)
            else: self.send_response(404); self.end_headers()
        def log_message(self, *a): pass
    def mk_fe(gate):
        class F(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if gate and os.path.lexists(os.path.join(sandbox, 'opt/maintenance.flag')):
                    self.send_response(503); self.end_headers(); self.wfile.write(b'{"status":"MAINTENANCE"}'); return
                if self.path == '/':
                    self.send_response(200); self.send_header('Content-Type', 'text/html; charset=utf-8')
                    self.end_headers(); self.wfile.write(fe_html())
                elif self.path == '/api/health': be(self, st.backend_code)
                else: self.send_response(404); self.end_headers()
            def log_message(self, *a): pass
        return F
    servers = [http.server.ThreadingHTTPServer(('127.0.0.1', 0), h) for h in (B, mk_fe(True), mk_fe(False))]
    for s in servers: threading.Thread(target=s.serve_forever, daemon=True).start()
    b_port, f_port, v_port = (s.server_address[1] for s in servers)

    staging = os.path.join(sandbox, 'cache/staging')
    releases = os.path.join(sandbox, 'opt/releases')
    state_path = os.path.join(sandbox, 'var/lib/release-state.json')
    maint = os.path.join(sandbox, 'opt/maintenance.flag')

    def make_release(version):
        name = f"{version}.tar.gz"; path = os.path.join(staging, name)
        manifest = {"releaseId": version, "gitCommit": f"commit-{version}", "builtAt": "2026-11-30T00:00:00Z", "nodeVersion": "v24.13.1"}
        with tarfile.open(path, 'w:gz') as tar:
            def add(rel, data):
                ti = tarfile.TarInfo(name=f"release/{rel}"); ti.size = len(data); ti.mode = 0o644
                tar.addfile(ti, io.BytesIO(data))
            add('release-manifest.json', json.dumps(manifest).encode())
            for rel in ('backend/dist/server.js', 'backend/package.json', 'backend/package-lock.json'):
                add(rel, open(os.path.join(REPO, rel), 'rb').read())
            add('backend/node_modules/pkg/index.js', b'module.exports=1;\n')
            add('frontend/dist/index.html', open(os.path.join(REPO, 'frontend/dist/index.html'), 'rb').read())
        sha = hashlib.sha256(open(path, 'rb').read()).hexdigest()
        with open(path + '.sha256', 'w') as fh: fh.write(f"{sha}  {name}\n")
        time.sleep(0.02)
        return sha

    def apply(hiera_cfg=None):
        # NOTE: release_version / expected_sha256 deliberately NOT passed -> Automatic Parameter Lookup via Hiera.
        hiera_cfg = hiera_cfg or f'{sandbox}/hiera/hiera.yaml'
        expr = (
            "class { 'application': manage_packages => false, manage_users => false, manage_ownership => false, "
            "manage_service => false, manage_ipv6 => false, nginx_bin => '/nonexistent-nginx-bin', "
            f"verify_runtime => true, health_attempts => 1, health_delay => 1, node_bin => '{NODE24}', "
            f"base_dir => '{sandbox}/opt', cache_dir => '{sandbox}/cache', staging_dir => '{staging}', "
            f"www_dir => '{sandbox}/www', data_base_dir => '{sandbox}/var/lib', data_dir => '{sandbox}/var/lib/data', "
            f"state_file => '{state_path}', env_dir => '{sandbox}/etc/app', env_file => '{sandbox}/etc/app/backend.env', "
            f"systemd_unit_path => '{sandbox}/systemd/u.service', conf_d_dir => '{sandbox}/nginx/conf.d', "
            f"sites_available_dir => '{sandbox}/nginx/sites-available', sites_enabled_dir => '{sandbox}/nginx/sites-enabled', "
            f"backend_port => {b_port}, listen_port => {f_port}, nginx_verify_port => {v_port}, "
            f"cors_origin => 'http://127.0.0.1:{f_port}' }}"
        )
        return subprocess.run(['puppet', 'apply', '--detailed-exitcodes', f'--modulepath={PUPPET_DIR}/modules',
                               '--certname', 'app-server', f'--hiera_config={hiera_cfg}',
                               f'--pluginfactdest={sandbox}/facts.d', '-e', expr], capture_output=True, text=True)

    def state():
        return json.load(open(state_path)) if os.path.exists(state_path) else {}
    def active():
        p = os.path.join(sandbox, 'opt/current')
        return os.path.basename(os.path.realpath(p)) if os.path.islink(p) else None
    def snapshot():
        return (open(state_path).read() if os.path.exists(state_path) else None, active(), os.path.lexists(maint))

    sha_a = make_release('b1-aaaaaaaaaaaa')
    sha_b = make_release('b2-bbbbbbbbbbbb')
    sha_c = make_release('b3-cccccccccccc')
    A, Bv, C = 'b1-aaaaaaaaaaaa', 'b2-bbbbbbbbbbbb', 'b3-cccccccccccc'

    # ---------------- V2 (part): Hiera resolves BOTH values from facts ----------------
    pin(A, sha_a)
    r = subprocess.run(['puppet', 'apply', '--certname', 'app-server', f'--hiera_config={sandbox}/hiera/hiera.yaml',
                        f'--pluginfactdest={sandbox}/facts.d', '-e',
                        "notice(\"RV=${lookup('application::release_version')}|SHA=${lookup('application::expected_sha256')}\")"],
                       capture_output=True, text=True)
    check('V2 Hiera resolves release_version AND expected_sha256 from facts',
          f"RV={A}|SHA={sha_a}" in r.stdout, r.stdout[-400:] + r.stderr[-400:])

    # V2b: digit-leading id (format of the currently deployed live release) stays a string when quoted
    live_id, live_sha = '20261129-123918', 'a78ab0565bdb7d7638542b00606dc9942e1c0917946e447c40792d8a2b8992b1'
    pin(live_id, live_sha)
    r = subprocess.run(['puppet', 'apply', '--certname', 'app-server', f'--hiera_config={sandbox}/hiera/hiera.yaml',
                        f'--pluginfactdest={sandbox}/facts.d', '-e',
                        "$v = lookup('application::release_version') notice(\"RV=${v}|TYPE=${type($v, generalized)}|OK=${$v =~ Pattern[/\\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\\z/]}\")"],
                       capture_output=True, text=True)
    check('V2b quoted digit-leading release id (live format) resolves as an exact String',
          f"RV={live_id}|TYPE=String|OK=true" in r.stdout, r.stdout[-400:] + r.stderr[-400:])

    # ---------------- V1: facts collected on next run; lifecycle deploys pinned release ----------------
    pin(A, sha_a)
    r = apply()
    s = state()
    check('V1a pin A -> first run deploys & promotes A (rc=2)',
          r.returncode == 2 and active() == A and s.get('currentKnownGood', {}).get('releaseId') == A
          and s['currentKnownGood'].get('archiveSha256') == sha_a and not os.path.lexists(maint),
          f"rc={r.returncode} active={active()} {r.stderr[-800:]}")
    r = apply()
    check('V1b steady state with unchanged pin is idempotent (rc=0)', r.returncode == 0, f"rc={r.returncode} {r.stdout[-400:]}")
    pin(Bv, sha_b)
    r = apply()
    s = state()
    check('V1c re-pin to B is collected on the NEXT run -> B promoted, previousKnownGood A',
          r.returncode == 2 and active() == Bv and s['currentKnownGood']['releaseId'] == Bv
          and s['previousKnownGood']['releaseId'] == A, f"rc={r.returncode} active={active()} {r.stderr[-800:]}")

    # ---------------- V3: missing / invalid facts fail safely (no state, symlink or maintenance change) ----------------
    bad_cases = [
        ('missing fact file', None),
        ('version fact only (sha missing)', f'gra_release_version: "{C}"\n'),
        ('path traversal version', f'gra_release_version: "../evil"\ngra_release_sha256: "{sha_c}"\n'),
        ('quote injection version', f"gra_release_version: \"a'; touch /tmp/pwn; '\"\ngra_release_sha256: \"{sha_c}\"\n"),
        ('uppercase sha', f'gra_release_version: "{C}"\ngra_release_sha256: "{sha_c.upper()}"\n'),
        ('short sha', f'gra_release_version: "{C}"\ngra_release_sha256: "{sha_c[:40]}"\n'),
        ('empty values', 'gra_release_version: ""\ngra_release_sha256: ""\n'),
    ]
    for label, raw in bad_cases:
        before = snapshot()
        if raw is None: unpin()
        else: pin(None, None, raw=raw)
        r = apply()
        after = snapshot()
        check(f'V3 {label}: run fails, state/symlink/maintenance unchanged',
              r.returncode not in (0, 2) and before == after and not os.path.exists('/tmp/pwn'),
              f"rc={r.returncode} changed={before != after} {r.stderr[-300:]}")
    # YAML typing hazard documentation: unquoted numeric-looking version becomes a float
    pin(None, None, raw=f'gra_release_version: 1.10\ngra_release_sha256: "{sha_c}"\n')
    before = snapshot(); r = apply(); after = snapshot()
    check('V3 unquoted numeric version (1.10 -> 1.1) cannot silently deploy anything',
          r.returncode not in (0, 2) and before == after, f"rc={r.returncode}")

    # ---------------- V4: staged artifact validated against fact-supplied checksum ----------------
    wrong_sha = hashlib.sha256(b'not-the-archive').hexdigest()
    before = snapshot(); pin(C, wrong_sha); r = apply(); after = snapshot()
    check('V4a fact sha != staged archive sha -> prepare refuses, C not extracted, B stays active',
          r.returncode not in (0, 2) and before == after and not os.path.isdir(os.path.join(releases, C)),
          f"rc={r.returncode} {r.stderr[-300:]}")
    # tamper archive after its sidecar was written (fact pins the ORIGINAL sha)
    arc = os.path.join(staging, f"{C}.tar.gz")
    orig = open(arc, 'rb').read()
    with open(arc, 'ab') as fh: fh.write(b'TAMPER')
    before = snapshot(); pin(C, sha_c); r = apply(); after = snapshot()
    check('V4b tampered staged archive (sidecar/fact sha mismatch) -> refused, B stays active',
          r.returncode not in (0, 2) and before == after and not os.path.isdir(os.path.join(releases, C)),
          f"rc={r.returncode} {r.stderr[-300:]}")
    with open(arc, 'wb') as fh: fh.write(orig)

    # ---------------- V5: public origin (gra_public_origin -> application::cors_origin) ----------------
    # Compiles the REAL application::backend (production, release_active) with cors_origin resolved
    # through the repo Hiera data from the same fact file, so backend.pp's own validation decides.
    origin_dir = os.path.join(sandbox, 'origin-facts')
    os.makedirs(origin_dir, exist_ok=True)
    origin_fact = os.path.join(origin_dir, 'gra_release.yaml')
    def origin_compile(origin_line):
        with open(origin_fact, 'w') as fh:
            fh.write(f'gra_release_version: "{A}"\ngra_release_sha256: "{sha_a}"\n' + (origin_line or ''))
        expr = (
            "class { 'application::backend': release_active => true, node_env => 'production', "
            "cors_origin => lookup('application::cors_origin'), manage_users => false, manage_ownership => false, "
            f"manage_service => false, data_base_dir => '{sandbox}/v5/lib', data_dir => '{sandbox}/v5/lib/data', "
            f"env_dir => '{sandbox}/v5/etc', env_file => '{sandbox}/v5/etc/backend.env', "
            f"systemd_unit_path => '{sandbox}/v5/u.service', base_dir => '{sandbox}/v5/opt' }}"
        )
        return subprocess.run(['puppet', 'apply', '--noop', '--detailed-exitcodes', f'--modulepath={PUPPET_DIR}/modules',
                               '--certname', 'app-server', f'--hiera_config={sandbox}/hiera/hiera.yaml',
                               f'--pluginfactdest={origin_dir}', '-e', expr], capture_output=True, text=True)
    for good in ('http://app.example.test', 'https://app.example.test:8443', 'http://15.206.1.2'):
        r = origin_compile(f'gra_public_origin: "{good}"\n')
        check(f'V5 valid public origin {good} -> backend catalog compiles (CORS accepted)',
              r.returncode in (0, 2), f"rc={r.returncode} {r.stderr[-300:]}")
    r = origin_compile(None)
    check('V5 missing gra_public_origin -> fails closed (production requires non-empty cors_origin)',
          r.returncode not in (0, 2) and 'requires non-empty cors_origin' in r.stderr, f"rc={r.returncode} {r.stderr[-300:]}")
    r = origin_compile('gra_public_origin: ""\n')
    check('V5 empty gra_public_origin -> fails closed',
          r.returncode not in (0, 2) and 'requires non-empty cors_origin' in r.stderr, f"rc={r.returncode} {r.stderr[-300:]}")
    for bad in ('http://app.example.test/path', 'http://app.example.test/', 'http://app.example.test?x=1',
                'http://app.example.test#frag', 'http://user:pw@app.example.test', 'ftp://app.example.test',
                'http://*.example.test', 'http://app.example.test:70000'):
        r = origin_compile(f'gra_public_origin: "{bad}"\n')
        check(f'V5 invalid public origin {bad} -> catalog compilation refused',
              r.returncode not in (0, 2) and 'Invalid application::backend cors_origin' in r.stderr,
              f"rc={r.returncode} {r.stderr[-300:]}")
    check('V5 refused origins never wrote a backend.env', not os.path.exists(f'{sandbox}/v5/etc/backend.env'))

    # ---------------- R: rollback compatibility with unmodified release_manager.py ----------------
    # R1: B promoted (cur B, prev A). Jenkins-style rollback = re-pin previous known-good A.
    pin(A, sha_a); r = apply(); s = state()
    check('R1 rollback pin to previousKnownGood A after B promoted -> A active & promoted, prev=B, both retained, maintenance clear',
          r.returncode == 2 and active() == A and s['currentKnownGood']['releaseId'] == A
          and s['currentKnownGood']['archiveSha256'] == sha_a and s['previousKnownGood']['releaseId'] == Bv
          and os.path.isdir(os.path.join(releases, A)) and os.path.isdir(os.path.join(releases, Bv))
          and not os.path.lexists(maint) and s.get('maintenance', {}).get('active') is False
          and s.get('pendingActivation', {}).get('releaseId') == A,
          f"rc={r.returncode} active={active()} state={json.dumps(s)[:600]} {r.stderr[-600:]}")
    r = apply()
    check('R1b rolled-back state is idempotent (rc=0)', r.returncode == 0, f"rc={r.returncode}")
    # R2: roll forward again to B
    pin(Bv, sha_b); r = apply(); s = state()
    check('R2 roll-forward to B after rollback -> B current, A previous',
          r.returncode == 2 and active() == Bv and s['currentKnownGood']['releaseId'] == Bv
          and s['previousKnownGood']['releaseId'] == A, f"rc={r.returncode}")
    # R3: new release C fails backend health -> Puppet auto-reverts & keeps maintenance; then Jenkins re-pins PREV=B
    prev_before = state()['currentKnownGood']['releaseId']
    st.backend_code = 503
    pin(C, sha_c); r = apply(); s = state()
    check('R3a unhealthy C -> run fails, maintenance kept, currentKnownGood still B, symlink auto-reverted to B',
          r.returncode not in (0, 2) and os.path.lexists(maint) and s['currentKnownGood']['releaseId'] == Bv
          and active() == Bv, f"rc={r.returncode} active={active()}")
    st.backend_code = 200
    pin(prev_before, sha_b); r = apply(); s = state()
    check('R3b rollback pin to captured PREV (B) clears maintenance, B current, A still previous, A+B retained',
          r.returncode == 2 and not os.path.lexists(maint) and active() == Bv
          and s['currentKnownGood']['releaseId'] == Bv and s['previousKnownGood']['releaseId'] == A
          and os.path.isdir(os.path.join(releases, A)) and os.path.isdir(os.path.join(releases, Bv)),
          f"rc={r.returncode} active={active()} maint={os.path.lexists(maint)} {r.stderr[-600:]}")
    r = apply()
    check('R3c post-recovery steady state idempotent (rc=0)', r.returncode == 0, f"rc={r.returncode}")
    # R4: known-good protections - pruning never removes current or previous known-good
    s = state()
    check('R4 known-good protections intact (current & previous releases present, state references existing dirs)',
          all(os.path.isdir(os.path.join(releases, s[k]['releaseId'])) for k in ('currentKnownGood', 'previousKnownGood')))

    # ---------------- L: live transition from the pre-C3 state + Jenkins build #10 reproduction ----------------
    # Live app-server state written by the pre-C3 release_manager (legacy format: no backendRuntime /
    # dockerSynced keys, previousKnownGood null, serviceSynced true) for the active release.
    rm = os.path.join(PUPPET_DIR, 'modules/application/files/release_manager.py')
    cur, cur_sha = state()['currentKnownGood']['releaseId'], state()['currentKnownGood']['archiveSha256']
    legacy = {
        "currentKnownGood": {"archiveSha256": cur_sha, "promotedAt": "2026-11-29T15:34:30.543641+00:00", "releaseId": cur},
        "maintenance": {"active": False, "clearedAt": "2026-11-29T15:34:31.197993+00:00", "releaseId": cur},
        "pendingActivation": {"archiveSha256": cur_sha, "promotedAt": "2026-11-29T15:34:30.543641+00:00", "releaseId": cur, "serviceSynced": True},
        "previousKnownGood": None,
    }
    with open(state_path, 'w') as fh:
        json.dump(legacy, fh, indent=2)
    pin(cur, cur_sha)
    gate = subprocess.run(['python3', rm, 'is-known-good', '--version', cur, '--expected-sha256', cur_sha,
                           '--state-file', state_path, '--releases-dir', releases, '--current-link', f'{sandbox}/opt/current',
                           '--backend-link', f'{sandbox}/opt/backend', '--frontend-link', f'{sandbox}/www/dist',
                           '--maintenance-flag', maint, '--require-service-synced', '--deployment-mode', 'systemd',
                           '--retain-releases', '3'], capture_output=True, text=True)
    check('L1a legacy pre-C3 live state passes the systemd known-good + service-synced gate (no restart/re-activation)',
          gate.returncode == 0, f"rc={gate.returncode} {gate.stderr[-300:]}")
    before = snapshot(); r = apply(); after = snapshot()
    check('L1b first convergence of the C3-C6 code on the legacy live state is a release no-op (rc=0, state untouched)',
          r.returncode == 0 and before == after and active() == cur, f"rc={r.returncode} {r.stdout[-300:]} {r.stderr[-300:]}")

    # Build #10 reproduction: server-side node Hiera still hardcodes the release (pre-C3 data), so the
    # Jenkins-written pin is ignored -> Puppet reports success with no changes and nothing is activated.
    D = 'b10-dddddddddddd'
    sha_d = make_release(D)
    static_dir = os.path.join(sandbox, 'static-hiera')
    shutil.copytree(os.path.join(PUPPET_DIR, 'hieradata'), os.path.join(static_dir, 'hieradata'))
    node = os.path.join(static_dir, 'hieradata/nodes/app-server.yaml')
    text = open(node).read()
    text = text.replace('"%{facts.gra_release_version}"', f"'{cur}'").replace('"%{facts.gra_release_sha256}"', f"'{cur_sha}'")
    open(node, 'w').write(text)
    with open(os.path.join(static_dir, 'hiera.yaml'), 'w') as fh:
        fh.write(open(os.path.join(PUPPET_DIR, 'hiera.yaml')).read().replace('datadir: hieradata', f"datadir: {static_dir}/hieradata"))
    pin(D, sha_d)
    before = snapshot(); r = apply(hiera_cfg=os.path.join(static_dir, 'hiera.yaml')); after = snapshot()
    check('L2 reproduces build #10: static server-side Hiera ignores the new pin (rc=0, no activation, currentKnownGood unchanged)',
          r.returncode == 0 and before == after and active() == cur and not os.path.isdir(os.path.join(releases, D)),
          f"rc={r.returncode} active={active()}")

    # Guard: the repository's node Hiera must consume the pin (prevents re-introducing build #10's root cause).
    repo_node = open(os.path.join(PUPPET_DIR, 'hieradata/nodes/app-server.yaml')).read()
    check('L3 repository node Hiera binds release_version/expected_sha256/cors_origin to the release-pin facts (no static pin)',
          'application::release_version: "%{facts.gra_release_version}"' in repo_node
          and 'application::expected_sha256: "%{facts.gra_release_sha256}"' in repo_node
          and 'application::cors_origin: "%{facts.gra_public_origin}"' in repo_node)

    # With the delivered C3-C6 data the same pin activates the requested release and updates state correctly.
    r = apply(); s = state()
    check('L4 delivered code: new pin activates and promotes the requested release (rc=2)',
          r.returncode == 2 and active() == D and s['currentKnownGood']['releaseId'] == D
          and s['currentKnownGood']['archiveSha256'] == sha_d and not os.path.lexists(maint),
          f"rc={r.returncode} active={active()} {r.stderr[-600:]}")
    check('L5 release state after the transition: previousKnownGood = legacy current, pending = new release, maintenance cleared',
          s.get('previousKnownGood', {}).get('releaseId') == cur and s['previousKnownGood'].get('archiveSha256') == cur_sha
          and s['pendingActivation']['releaseId'] == D and s['pendingActivation'].get('backendRuntime') == 'systemd'
          and s.get('maintenance', {}).get('active') is False and os.path.isdir(os.path.join(releases, cur)),
          json.dumps(s)[:600])
    r = apply()
    check('L6 post-transition steady state idempotent (rc=0)', r.returncode == 0, f"rc={r.returncode}")
    pin(cur, cur_sha); r = apply(); s = state()
    check('L7 rollback to the legacy known-good release still works after the transition',
          r.returncode == 2 and active() == cur and s['currentKnownGood']['releaseId'] == cur
          and s['previousKnownGood']['releaseId'] == D and not os.path.lexists(maint), f"rc={r.returncode}")
finally:
    for s_ in locals().get('servers', []):
        s_.shutdown()
    shutil.rmtree(sandbox, ignore_errors=True)

failed = [n for n, ok, _ in results if not ok]
print(f"\nRESULT: {len(results) - len(failed)}/{len(results)} passed")
sys.exit(1 if failed else 0)
PYEOF

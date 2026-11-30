#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HELPER="$ROOT/puppet/modules/docker/files/verify-gpg-key.sh"
MODULEPATH="$ROOT/puppet/modules"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
FAIL=0

pass() {
    echo "PASS: $1"
    PASS=$((PASS + 1))
}

fail() {
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
}

echo "===== DOCKER MODULE TESTS ====="

# 1. Shell syntax
if bash -n "$HELPER"; then
    pass "GPG helper shell syntax"
else
    fail "GPG helper shell syntax"
fi

# 2. Puppet manifest syntax
if puppet parser validate "$ROOT"/puppet/modules/docker/manifests/*.pp; then
    pass "Puppet manifest syntax"
else
    fail "Puppet manifest syntax"
fi

# 3. Download official key into a temporary location
if "$HELPER" \
    https://download.docker.com/linux/ubuntu/gpg \
    "$TMP_DIR/docker.asc"; then
    pass "Official Docker key download and fingerprint validation"
else
    fail "Official Docker key download and fingerprint validation"
fi

# 4. Verify the installed temporary key
if "$HELPER" --check "$TMP_DIR/docker.asc"; then
    pass "Installed key fingerprint check"
else
    fail "Installed key fingerprint check"
fi

# 5. Reject a non-official URL
if "$HELPER" https://example.com/fake.gpg "$TMP_DIR/rejected.asc" \
    >/dev/null 2>&1; then
    fail "Reject non-official key URL"
else
    pass "Reject non-official key URL"
fi

# 6. Reject invalid key material and preserve the existing destination
mkdir -p "$TMP_DIR/fake-bin"
cat > "$TMP_DIR/fake-bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
while (($#)); do
    if [[ "$1" == "-o" ]]; then
        printf 'not a valid GPG key\n' > "$2"
        exit 0
    fi
    shift
done
exit 1
CURL
chmod +x "$TMP_DIR/fake-bin/curl"

printf 'existing-key-must-remain-unchanged\n' > "$TMP_DIR/existing.asc"
cp "$TMP_DIR/existing.asc" "$TMP_DIR/original.asc"

if PATH="$TMP_DIR/fake-bin:$PATH" \
    "$HELPER" https://download.docker.com/linux/ubuntu/gpg \
    "$TMP_DIR/existing.asc" >/dev/null 2>&1; then
    fail "Reject invalid downloaded key"
else
    pass "Reject invalid downloaded key"
fi

if cmp -s "$TMP_DIR/existing.asc" "$TMP_DIR/original.asc"; then
    pass "Preserve existing key after verification failure"
else
    fail "Preserve existing key after verification failure"
fi

# 7. Compile Docker with its common-module prerequisites in noop mode
if puppet apply --noop \
    --modulepath="$MODULEPATH" \
    --certname=cicd-server \
    -e "class { 'common': } -> class { 'docker': }" \
    > "$TMP_DIR/catalog.log" 2>&1; then

    if grep -q "Compiled catalog for cicd-server" "$TMP_DIR/catalog.log" &&
       ! grep -Eq "Error:|Skipping because of failed dependencies|Could not evaluate" \
           "$TMP_DIR/catalog.log"; then
        pass "Docker Puppet catalog compilation and dependencies"
    else
        cat "$TMP_DIR/catalog.log"
        fail "Docker Puppet catalog compilation and dependencies"
    fi
else
    cat "$TMP_DIR/catalog.log"
    fail "Docker Puppet catalog compilation"
fi

echo
echo "===== RESULTS: $PASS PASSED / $((PASS + FAIL)) TOTAL ====="

if (( FAIL > 0 )); then
    exit 1
fi

echo "ALL DOCKER MODULE TESTS PASSED"

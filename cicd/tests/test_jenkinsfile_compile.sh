#!/usr/bin/env bash
# ==============================================================================
# Test Suite: Jenkinsfile Groovy compilation check (deployment + analyzer pipelines)
# Purpose: Compile both Jenkinsfiles with the exact groovy-all release bundled inside
#          jenkins.war, catching Groovy-level syntax errors (e.g. invalid '\.' escapes
#          inside ''' strings) that make Jenkins reject a pipeline before any stage runs.
# Scope:   Groovy syntax only. Declarative-pipeline semantics (step/plugin availability)
#          still require a Jenkins controller and are NOT validated here.
# Usage:   bash cicd/tests/test_jenkinsfile_compile.sh   (JENKINS_WAR=/path/to/jenkins.war)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
JENKINS_WAR="${JENKINS_WAR:-/usr/share/java/jenkins.war}"

command -v java >/dev/null 2>&1 || { echo "ERROR: java is required" >&2; exit 1; }
command -v unzip >/dev/null 2>&1 || { echo "ERROR: unzip is required" >&2; exit 1; }
[[ -f "$JENKINS_WAR" ]] || { echo "ERROR: jenkins.war not found at '$JENKINS_WAR' (set JENKINS_WAR)" >&2; exit 1; }

TEST_TMP="$(mktemp -d /tmp/test_jenkinsfile_compile.XXXXXX)"
trap 'rm -rf "${TEST_TMP}"' EXIT

GROOVY_ENTRY="$(unzip -Z1 "$JENKINS_WAR" | grep -E '^WEB-INF/lib/groovy-all-[0-9.]+\.jar$' | head -n1 || true)"
[[ -n "$GROOVY_ENTRY" ]] || { echo "ERROR: groovy-all jar not found inside $JENKINS_WAR" >&2; exit 1; }
unzip -q -o "$JENKINS_WAR" "$GROOVY_ENTRY" -d "$TEST_TMP"
GROOVY_JAR="$TEST_TMP/$GROOVY_ENTRY"

PASSED=0
TOTAL=3

compile() {
  local src="$1" name="$2"
  cp "$src" "$TEST_TMP/${name}.groovy"
  java -cp "$GROOVY_JAR" org.codehaus.groovy.tools.FileSystemCompiler \
    -d "$TEST_TMP/out-${name}" "$TEST_TMP/${name}.groovy" >"$TEST_TMP/${name}.log" 2>&1
}

echo "Using $(basename "$GROOVY_ENTRY") from $JENKINS_WAR"

# Self-check: the harness must reject the exact defect class it exists to catch.
echo -n "[Test 1/${TOTAL}] Harness rejects an invalid '\\.' escape inside a ''' string... "
cat > "$TEST_TMP/bad.src" <<'BAD'
sh '''
grep -E 'proxy_pass http://127\.0\.0\.1:3000/api/'
'''
BAD
grep -qF '127\.0' "$TEST_TMP/bad.src" || { echo "FAIL (self-check snippet lost its backslash)"; exit 1; }
if compile "$TEST_TMP/bad.src" bad; then
  echo "FAIL (known-bad snippet compiled; harness is not detecting errors)"
else
  echo "PASS"; PASSED=$((PASSED + 1))
fi

for pair in "Jenkinsfile:deploy" "Jenkinsfile.analyzer:analyzer"; do
  file="${pair%%:*}"; name="${pair##*:}"
  echo -n "[Test $([[ $name == deploy ]] && echo 2 || echo 3)/${TOTAL}] ${file} compiles with Jenkins' bundled Groovy... "
  if compile "$PROJECT_ROOT/$file" "$name"; then
    echo "PASS"; PASSED=$((PASSED + 1))
  else
    echo "FAIL"; sed -n '1,8p' "$TEST_TMP/${name}.log"
  fi
done

echo "Jenkinsfile compile results: ${PASSED}/${TOTAL} checks passed."
[[ $PASSED -eq $TOTAL ]]

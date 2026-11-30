// ==============================================================================
// Git Repository Analyzer - Application Deployment Pipeline (C6)
//
// Trigger: operator "Build Now" after a developer push to GitHub (the existing GitHub
// Actions workflow validates the analyzer image on the same push). No webhook / pollSCM.
//
// Flow (runs on cicd-server; Docker is used for build/test/packaging only, never on app-server):
//   checkout GitHub @ commit -> backend & frontend tests (Node 24) -> package immutable release
//   (scripts/package_release.sh, release-manifest.json carries releaseId + gitCommit)
//   -> backend image build + smoke test on cicd -> capture previous known-good release
//   -> stage tarball+sha256 on app-server (scripts/stage_release.sh)
//   -> activate: pin release fact -> bounded Puppet convergence -> verify served identity
//      (scripts/deploy_release.sh; Puppet owns release activation, NGINX and the frontend)
//   -> on failure after activation started: rollback = activate the captured previous
//      known-good release through the same verified path.
//
// The sandboxed analyzer pipeline is preserved separately in Jenkinsfile.analyzer.
// ==============================================================================

def withAppServer(Closure body) {
  withCredentials([sshUserPrivateKey(credentialsId: env.SSH_CREDENTIALS_ID, keyFileVariable: 'GRA_SSH_KEY')]) {
    sh '''
      set -eu
      if [ ! -s "$GRA_KNOWN_HOSTS" ] || ! ssh-keygen -F "$APP_SERVER_HOST" -f "$GRA_KNOWN_HOSTS" >/dev/null; then
        echo "ERROR: no pinned host key for $APP_SERVER_HOST in $GRA_KNOWN_HOSTS (see demonstration runbook: verified host-key enrollment)" >&2
        exit 1
      fi
      umask 077
      cat > "$WORKSPACE/.gra_ssh_config" <<EOF
Host $APP_SERVER_HOST
  HostName $APP_SERVER_HOST
  User $APP_SERVER_USER
  IdentityFile $GRA_SSH_KEY
  IdentitiesOnly yes
  StrictHostKeyChecking yes
  UserKnownHostsFile $GRA_KNOWN_HOSTS
  BatchMode yes
  ConnectTimeout 15
  ServerAliveInterval 30
  ServerAliveCountMax 3
EOF
    '''
    withEnv(["GRA_SSH_OPTS=-F ${env.WORKSPACE}/.gra_ssh_config",
             "GRA_SSH_TARGET=${env.APP_SERVER_USER}@${env.APP_SERVER_HOST}",
             "GRA_VERIFY_HOST=${env.APP_SERVER_HOST}",
             "GRA_PUBLIC_ORIGIN=${params.PUBLIC_ORIGIN.trim()}"]) {
      body()
    }
  }
}

pipeline {
  agent any

  options {
    timeout(time: 60, unit: 'MINUTES')
    disableConcurrentBuilds()
    ansiColor('xterm')
  }

  parameters {
    string(name: 'PUBLIC_ORIGIN', defaultValue: '',
           description: 'REQUIRED. Current app-server public origin for CORS, e.g. http://<app-server-public-ip> (http/https, optional port, no path/query/fragment). Written with every release pin to the gra_public_origin fact (application::cors_origin). The operator MUST update this after any Terraform apply that changes the app-server public IP.')
    string(name: 'EXPECTED_COMMIT', defaultValue: '',
           description: 'Optional: commit SHA (7-40 hex) that GitHub Actions validated. The build fails if the checked-out HEAD differs.')
    choice(name: 'DEMO_INJECT_FAILURE', choices: ['none', 'verify'],
           description: "Demonstration only. 'verify' deploys and verifies the release for real, then deliberately fails the pipeline to exercise the real, verified rollback to the previous known-good release.")
  }

  environment {
    APP_SERVER_HOST       = 'app-server'                 // private DNS name (Ansible-managed /etc/hosts)
    APP_SERVER_USER       = 'ubuntu'
    SSH_CREDENTIALS_ID    = 'app-server-ssh'
    GRA_KNOWN_HOSTS       = "${env.JENKINS_HOME}/.ssh/gra_known_hosts"
    GIT_REPO_URL          = 'https://github.com/Aditya2274/Git-repo-analyzer.git'
    DEPLOY_BRANCH         = 'integration/release-v67'
    NODE_IMAGE            = 'node:24-bookworm'
    BACKEND_IMAGE_REPO    = 'git-repo-analyzer-backend'
    PUPPET_MAX_ATTEMPTS        = '10'
    PUPPET_RETRY_DELAY_SEC     = '15'
    PUPPET_MAX_TOTAL_SEC       = '300'
    PUPPET_REMOTE_TIMEOUT_SEC  = '900'
    GRA_VERIFY_ATTEMPTS   = '10'
    GRA_VERIFY_DELAY      = '3'
  }

  stages {
    stage('Checkout') {
      steps {
        script {
          cleanWs(deleteDirs: true, notFailBuild: true)
          checkout([
            $class: 'GitSCM',
            branches: [[name: "refs/heads/${env.DEPLOY_BRANCH}"]],
            userRemoteConfigs: [[url: env.GIT_REPO_URL]],
            extensions: [[$class: 'CloneOption', shallow: false, noTags: false]]
          ])
          env.GIT_COMMIT_SHA = sh(script: 'git rev-parse HEAD', returnStdout: true).trim()
          env.SHORT_SHA = env.GIT_COMMIT_SHA.substring(0, 12)
          env.RELEASE_ID = "b${env.BUILD_NUMBER}-${env.SHORT_SHA}"
          def origin = (params.PUBLIC_ORIGIN ?: '').trim()
          if (!(origin ==~ /https?:\/\/[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?/)) {
            error("PUBLIC_ORIGIN '${origin}' must be http(s)://host[:port] with no path, query or fragment (update it after every Terraform apply)")
          }
          def expected = (params.EXPECTED_COMMIT ?: '').trim().toLowerCase()
          if (expected) {
            if (!(expected ==~ /[0-9a-f]{7,40}/)) {
              error("EXPECTED_COMMIT '${expected}' is not a 7-40 character hex commit SHA")
            }
            if (!env.GIT_COMMIT_SHA.startsWith(expected)) {
              error("Checked-out HEAD ${env.GIT_COMMIT_SHA} does not match EXPECTED_COMMIT ${expected}")
            }
          }
          echo "Source: ${env.GIT_REPO_URL} branch=${env.DEPLOY_BRANCH} commit=${env.GIT_COMMIT_SHA} release=${env.RELEASE_ID} public_origin=${origin}"
          sh 'git --no-pager log -1 --format="%H %an %s"'
        }
      }
    }

    stage('Backend Build and Test') {
      steps {
        sh '''
          set -eu
          docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e npm_config_cache=/tmp/.npm \
            -v "$WORKSPACE:/ws" -w /ws/backend "$NODE_IMAGE" sh -euxc 'node -v; npm ci; npm run build; npm test'
        '''
      }
    }

    stage('Frontend Build and Test') {
      steps {
        sh '''
          set -eu
          docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e npm_config_cache=/tmp/.npm \
            -v "$WORKSPACE:/ws" -w /ws/frontend "$NODE_IMAGE" sh -euxc 'node -v; npm ci; npm run build; npm test'
        '''
      }
    }

    stage('Package Release') {
      steps {
        script {
          sh '''
            set -eu
            docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -e npm_config_cache=/tmp/.npm \
              -v "$WORKSPACE:/ws" -w /ws "$NODE_IMAGE" \
              bash scripts/package_release.sh -v "$RELEASE_ID" -o /ws/dist-release --skip-build
            cd dist-release
            sha256sum -c --strict "$RELEASE_ID.tar.gz.sha256"
            tar -xzOf "$RELEASE_ID.tar.gz" --wildcards '*release-manifest.json' > ../release-manifest.check.json
            cd ..
            python3 - "$RELEASE_ID" "$GIT_COMMIT_SHA" <<'PY'
import json, sys
rid, commit = sys.argv[1], sys.argv[2]
m = json.load(open('release-manifest.check.json'))
problems = []
if m.get('releaseId') != rid: problems.append(f"releaseId={m.get('releaseId')!r} expected {rid!r}")
if m.get('gitCommit') != commit: problems.append(f"gitCommit={m.get('gitCommit')!r} expected {commit!r}")
if not str(m.get('nodeVersion', '')).lstrip('v').startswith('24.'): problems.append(f"nodeVersion={m.get('nodeVersion')!r}")
if problems:
    sys.exit('Release manifest identity check FAILED: ' + '; '.join(problems))
print(f"release-manifest.json OK: releaseId={rid} gitCommit={commit} nodeVersion={m['nodeVersion']}")
PY
          '''
          def sidecar = readFile("dist-release/${env.RELEASE_ID}.tar.gz.sha256").trim()
          def digest = sidecar.tokenize(' ')[0]
          if (!(digest ==~ /[0-9a-f]{64}/)) {
            error("Invalid release sha256 sidecar content: '${sidecar}'")
          }
          env.RELEASE_SHA256 = digest
          echo "Release artifact: ${env.RELEASE_ID}.tar.gz sha256=${env.RELEASE_SHA256}"
        }
      }
    }

    stage('Backend Image Build and Smoke Test (cicd only)') {
      steps {
        sh '''
          set -eu
          IMAGE="$BACKEND_IMAGE_REPO:$RELEASE_ID"
          NAME="gra-smoke-$BUILD_NUMBER"
          docker build -t "$IMAGE" ./backend
          trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT
          docker run -d --name "$NAME" --memory=256m -p 127.0.0.1::3000 \
            -e NODE_ENV=production -e HOST=0.0.0.0 -e PORT=3000 -e DATA_DIR=/app/data \
            -e JENKINS_MOCK_MODE=true -e CORS_ORIGIN=http://localhost "$IMAGE" >/dev/null
          PORT="$(docker port "$NAME" 3000/tcp | head -n1 | awk -F: '{print $NF}')"
          for i in $(seq 1 30); do
            if curl -fsS "http://127.0.0.1:$PORT/api/health" > smoke-health.json; then break; fi
            sleep 1
          done
          python3 -c "import json,sys; p=json.load(open('smoke-health.json')); sys.exit(0 if p.get('status')=='UP' else 'smoke health not UP: %r' % p)"
          echo "Backend image $IMAGE smoke test: /api/health UP (image is a CI artifact; it is not deployed to app-server)"
        '''
      }
    }

    stage('Capture Previous Known-Good Release') {
      steps {
        script {
          withAppServer {
            def out = sh(script: 'bash scripts/deploy_release.sh read-prev', returnStdout: true).trim()
            def kv = [:]
            out.tokenize('\n').each { line ->
              def idx = line.indexOf('=')
              if (idx > 0) { kv[line.substring(0, idx)] = line.substring(idx + 1) }
            }
            env.PREV_RELEASE_ID = kv['PREV_RELEASE_ID'] ?: ''
            env.PREV_RELEASE_SHA256 = kv['PREV_RELEASE_SHA256'] ?: ''
          }
          echo(env.PREV_RELEASE_ID ? "Rollback target (currentKnownGood): ${env.PREV_RELEASE_ID}" :
               'No previous known-good release recorded: automatic rollback will be impossible for this build.')
        }
      }
    }

    stage('Stage Release Artifact') {
      steps {
        script {
          withAppServer {
            sh '''
              set -eu
              bash scripts/stage_release.sh -v "$RELEASE_ID" -d dist-release -H "$APP_SERVER_HOST" \
                -u "$APP_SERVER_USER" -i "$GRA_SSH_KEY" -F "$WORKSPACE/.gra_ssh_config"
            '''
          }
        }
      }
    }

    stage('Activate and Verify Release') {
      steps {
        script {
          env.ACTIVATION_ATTEMPTED = 'true'
          withAppServer {
            sh 'bash scripts/deploy_release.sh activate "$RELEASE_ID" "$RELEASE_SHA256"'
          }
        }
      }
    }

    stage('Demonstration Failure Injection') {
      when { expression { params.DEMO_INJECT_FAILURE == 'verify' } }
      steps {
        error("DEMO_INJECT_FAILURE=verify: release ${env.RELEASE_ID} was deployed and verified; failing deliberately to demonstrate rollback to ${env.PREV_RELEASE_ID ?: '(none)'}")
      }
    }
  }

  post {
    unsuccessful {
      script {
        if (env.ACTIVATION_ATTEMPTED != 'true') {
          echo 'Failure occurred before release activation: app-server was not changed; no rollback required.'
          env.ROLLBACK_OUTCOME = 'not-required'
        } else if (!env.PREV_RELEASE_ID) {
          echo 'ROLLBACK IMPOSSIBLE: no previous known-good release was recorded. app-server state left as-is (maintenance may be active).'
          env.ROLLBACK_OUTCOME = 'impossible'
        } else {
          echo "ROLLBACK: re-activating previous known-good release ${env.PREV_RELEASE_ID} through the verified activation path"
          int rc = 1
          try {
            withAppServer {
              rc = sh(script: 'bash scripts/deploy_release.sh activate "$PREV_RELEASE_ID" "$PREV_RELEASE_SHA256"', returnStatus: true)
            }
          } catch (err) {
            echo "ROLLBACK ERROR: ${err}"
            rc = 1
          }
          if (rc == 0) {
            env.ROLLBACK_OUTCOME = "succeeded:${env.PREV_RELEASE_ID}"
            echo "ROLLBACK SUCCEEDED: ${env.PREV_RELEASE_ID} is promoted and verified as the served release. The build stays FAILED because ${env.RELEASE_ID} was not kept."
          } else {
            env.ROLLBACK_OUTCOME = "FAILED(rc=${rc})"
            echo "ROLLBACK FAILED (exit ${rc}): see the 'RESULT status=FAILED step=...' line above. Maintenance and release state are left as-is for operator recovery."
          }
        }
      }
    }
    always {
      script {
        currentBuild.description = "release=${env.RELEASE_ID ?: '-'} commit=${env.SHORT_SHA ?: '-'}" +
          (env.ROLLBACK_OUTCOME ? " rollback=${env.ROLLBACK_OUTCOME}" : '')
        echo "==== Deployment Summary ===="
        echo "Branch/commit : ${env.DEPLOY_BRANCH} @ ${env.GIT_COMMIT_SHA ?: '-'}"
        echo "Release       : ${env.RELEASE_ID ?: '-'} sha256=${env.RELEASE_SHA256 ?: '-'}"
        echo "Previous good : ${env.PREV_RELEASE_ID ?: '(none)'}"
        echo "Result        : ${currentBuild.currentResult}${env.ROLLBACK_OUTCOME ? ' / rollback ' + env.ROLLBACK_OUTCOME : ''}"
      }
    }
    cleanup {
      cleanWs(deleteDirs: true, notFailBuild: true)
    }
  }
}

# Git Repository Analyzer — Engineering Context

> This file is the persistent engineering context for AI coding assistants working in this repository.
>
> Read this file before investigating or modifying the project.
> The actual repository state always takes precedence over historical information in this document. Verify current files, Git status, infrastructure state, and test results before making claims.

---

# 1. Project Overview

## Project Name

Git Repository Analyzer — Automated Contribution and Activity Tracking System.

## Objective

Build a deployable application that analyzes Git repositories and provides useful insights into repository activity and contributions.

The project also demonstrates practical DevOps engineering through:

- Infrastructure as Code.
- Configuration management.
- Containerization.
- CI/CD automation.
- Release management.
- Automated rollback.
- Infrastructure monitoring.

The goal is a working end-to-end demonstration, not an unnecessarily complex enterprise platform.

## Application Architecture

The application has:

- Frontend: React-based application.
- Backend: Node.js and TypeScript.
- API: REST.
- Containerization: Docker.
- Reverse proxy: Nginx.
- Data persistence: Backend analysis storage.

The repository contains application code, infrastructure code, configuration management, automation scripts, and tests.

---

# 2. Locked DevOps Architecture

The architecture consists of THREE EC2 instances.

Do not redesign this architecture without explicit authorization.

## Node 1: puppet-server

Responsibilities:

- Puppet Server.
- Configuration management.
- Common configuration.
- NRPE server.

## Node 2: app-server

Responsibilities:

- Git Repository Analyzer application (Puppet-managed systemd backend + Puppet-activated frontend release).
- Nginx.
- Nagios Core.
- NRPE client (`check_nrpe` plugin only; no NRPE daemon).
- No Docker (AGENTS.md §2/§6/§7, ADR 005, ADR 013). Docker runs only on cicd-server.

## Node 3: cicd-server

Responsibilities:

- Jenkins.
- Docker.
- CI/CD execution.

## Technology Responsibilities

| Technology | Responsibility |
|---|---|
| Terraform | Infrastructure provisioning |
| Ansible | Server orchestration and initial configuration |
| Puppet | Configuration management and desired-state enforcement |
| Docker | Application containerization |
| Jenkins | CI/CD pipeline |
| Nagios Core | Monitoring |
| NRPE | Remote monitoring checks |
| Nginx | Reverse proxy and frontend serving |

Do not introduce:

- Kubernetes.
- Prometheus.
- Grafana.
- Additional infrastructure nodes.
- Unnecessary microservices.
- Alternative configuration-management systems.

The architecture is already decided.

---

# 3. Repository Structure

The repository includes the following important components:

```text
Git-repo-analyzer/
│
├── backend/
│   ├── src/
│   ├── test/
│   ├── Dockerfile
│   └── .dockerignore
│
├── frontend/
│   ├── src/
│   ├── Dockerfile
│   ├── .dockerignore
│   └── docker.nginx.conf
│
├── ansible/
│   ├── inventory/
│   ├── playbooks/
│   ├── roles/
│   └── tests/
│
├── puppet/
│   ├── manifests/
│   ├── hieradata/
│   ├── modules/
│   └── tests/
│
├── terraform/
│   └── modules/
│
├── scripts/
│   └── request_puppet_convergence.sh
│
├── Jenkinsfile
├── Jenkinsfile.analyzer
├── docker-compose.yml
└── CLAUDE.md
```

This is a representative structure. Inspect the actual repository before assuming every path exists.

Preserve both Jenkinsfiles.

`Jenkinsfile` is the application deployment pipeline.

`Jenkinsfile.analyzer` preserves the earlier analyzer pipeline.

---

# 4. Project Roadmap and Progress

The project has been developed incrementally.

## Completed earlier phases

The Git Repository Analyzer application and its initial DevOps automation were implemented.

Completed components include:

- Repository analysis functionality.
- Docker integration.
- GitHub Actions.
- Jenkins integration.
- Terraform infrastructure work.
- Ansible configuration work.
- Puppet configuration-management work.
- Nagios/NRPE monitoring integration.

Do not repeat completed work unless a concrete defect is discovered.

## Current focus: C3–C6 integration

The current engineering effort is focused on completing the Jenkins/Puppet/Docker deployment lifecycle.

The immediate objective is to stabilize the existing implementation.

Do not start C7 or live deployment unless explicitly instructed.

---

# 5. Jenkins Configuration

Jenkins runs on the cicd-server.

Previously verified configuration:

- Jenkins 2.580.3.
- OpenJDK 21.
- systemd-managed Jenkins service.
- Port 8080.
- Jenkins login endpoint returned HTTP 200.
- Required pipeline, Git, credentials, cleanup, ANSI color, and JUnit plugins were installed.

The Jenkins job is:

`git-repo-analyzer`

The configured branch was:

`integration/release-v67`

The Jenkins SSH credential ID is:

`app-server-ssh`

Never expose its secret.

## Jenkins SCM Detail

The Jenkins job previously used a local repository snapshot:

`file:///srv/gra-ci-repo`

This was necessary because the local implementation contained changes that had not been pushed to GitHub.

Do not assume Jenkins is checking out the latest GitHub branch.

Verify the actual SCM configuration before changing it.

Current code (ADR 013): the root `Jenkinsfile` explicitly checks out
`https://github.com/Aditya2274/Git-repo-analyzer.git` branch `integration/release-v67` and records
the commit. This only builds what has been pushed; the live Jenkins job configuration (SCM,
job name, `PUBLIC_ORIGIN` parameter) is still unverified and must be checked read-only before use.

## Jenkins Deployment Responsibilities

The application Jenkins pipeline (root `Jenkinsfile`, ADR 013) does, in order:

1. Check out GitHub `integration/release-v67` and record the exact commit (optional `EXPECTED_COMMIT` guard); validate the required `PUBLIC_ORIGIN` parameter.
2. Run backend and frontend builds and tests in Node 24 containers on cicd-server (sequentially).
3. Package the immutable release (`scripts/package_release.sh`) and verify `release-manifest.json` (`releaseId`, `gitCommit`, Node 24) and the SHA-256 sidecar.
4. Build the backend Docker image and smoke-test it on cicd-server only (never deployed to app-server).
5. Capture the previous known-good release (`currentKnownGood`) as the rollback target.
6. Stage the release archive on app-server (`scripts/stage_release.sh`).
7. Activate: pin the three-key release fact, request bounded Puppet convergence (C4 helper), and verify the served identity, NGINX upstream `:3000`, systemd backend and absence of maintenance (`scripts/deploy_release.sh activate`).
8. On any failure after activation started: re-activate the previous known-good release through the same verified path; if that verification fails, leave maintenance/state as-is and report the failing step.

Never claim a successful deployment solely because Docker reports a running container.

The actual public application must serve the expected release.

---

# 6. Application Runtime Architecture

> **Current decision (2026-11-30, ADR 013):** the demonstration and deployment runtime is the
> Puppet-managed **systemd** backend (`application::deployment_mode: 'systemd'`). The Docker
> backend path below (C3) is implemented but **disabled**: Docker on app-server conflicts with
> AGENTS.md §2/§6/§7 and the ADR 005 memory budget and requires a separate approved ADR before
> use. Jenkins pins releases through `/etc/puppetlabs/facter/facts.d/gra_release.yaml`
> (`scripts/deploy_release.sh`): `gra_release_version`, `gra_release_sha256` and
> `gra_public_origin` (CORS). Puppet alone activates backend and frontend releases.
> The CORS origin is never committed to Git: the operator MUST update the Jenkins parameter
> `PUBLIC_ORIGIN` (and run a deployment) whenever Terraform changes the app-server public IP.
> Because only one runtime is active, analysis history lives in the single systemd `DATA_DIR`.

Two backend runtime paths exist in code (systemd active; Docker disabled).

## Systemd backend

Host address:

`127.0.0.1:3000`

Characteristics:

- Puppet-managed.
- Remains running and enabled.
- Acts as the fallback runtime.
- Uses the systemd application data directory.

Previously verified service:

`git-repo-analyzer-backend.service`

Previously used application directory:

`/opt/git-repo-analyzer`

Previously used data directory:

`/var/lib/git-repo-analyzer/data`

## Docker backend

Host address:

`127.0.0.1:3001`

Container address:

`container-port 3000`

Docker deployment uses the Docker-mode release lifecycle.

The intended design is:

- Docker backend runs independently on port 3001.
- Systemd fallback remains on port 3000.
- Nginx is managed exclusively by Puppet.
- Puppet changes the Nginx upstream after successful Docker health verification.

## Critical Rule

Never stop or disable the systemd backend as the first step of Docker deployment.

Never assume that a running systemd fallback automatically serves the latest Docker release.

Its in-memory release and the Docker release may differ.

That behavior must be understood and tested.

---

# 7. Puppet Responsibilities and Release Lifecycle

Puppet is the sole owner of Nginx configuration.

Jenkins must not directly edit Puppet-managed Nginx configuration.

Important Puppet components include:

- `puppet/modules/application/manifests/init.pp`
- `puppet/modules/application/manifests/backend.pp`
- `puppet/modules/application/manifests/release.pp`
- `puppet/modules/application/manifests/nginx.pp`
- `puppet/modules/application/files/release_manager.py`
- `puppet/modules/application/templates/nginx_git_repo_analyzer.conf.erb`
- `puppet/hieradata/nodes/app-server.yaml`

The application configuration includes a deployment mode:

- `systemd`
- `docker`

The Docker deployment uses the Docker backend upstream port.

The systemd deployment uses the systemd backend port.

## Release Manager

`release_manager.py` is a critical component.

It handles release lifecycle operations, including:

- Release activation.
- Health verification.
- Release promotion.
- Known-good release tracking.
- Maintenance mode.
- Rollback.
- Release retention/pruning.
- Runtime synchronization state.

Important synchronization concepts include:

- `serviceSynced`
- `dockerSynced`
- `backendRuntime`

These represent different runtime states.

Do not collapse them into one generic synchronization flag.

Do not mark a Docker release as synchronized merely because a state candidate exists.

Synchronization must correspond to the actual deployed and verified release.

## Puppet Convergence Helper

Script:

`scripts/request_puppet_convergence.sh`

Its purpose is to request bounded, controlled Puppet agent convergence remotely.

Its safety properties include:

- Bounded retry for lock contention.
- Actual SSH exit-status handling.
- Optional remote timeout.
- No manual catalog lock deletion.
- No stopping or restarting the Puppet agent.

Preserve these properties.

The exact Puppet CLI exit-code contract still requires appropriate verification.

---

# 8. Critical Outstanding Engineering Issues

> **Status (2026-12-01):** Issues 1–5 below are resolved in `1a5e0ce` (ADR 013) and the deployment and
> controlled rollback were demonstrated live (Jenkins builds #11 and #12; see README "Deployment
> Status"). The text below is kept as the historical problem statement. Current open items are listed
> in README "Known Limitations" and the latest `project_docs/WORK_LOG.md` entry.

These are the most important unfinished items.

Do not describe the project as deployment-ready until they are resolved and tested.

## Issue 1: Deterministic Rollback

The Jenkins pipeline has Docker image rollback logic.

However, restoring an older Docker image tag is not sufficient to prove that the previous known-good application release has been restored.

A correct rollback must restore and verify:

1. Previous known-good release identity.
2. Previous Docker image/runtime.
3. Correct release-manager metadata.
4. Correct Docker synchronization state.
5. Correct Puppet-managed Nginx upstream.
6. Correct public API release identity.
7. Correct frontend release identity.

If rollback verification fails:

- Keep maintenance mode enabled.
- Fail the Jenkins build.
- Report exactly which recovery step failed.
- Do not claim successful recovery.

Add local tests for rollback scenarios.

Do not perform a production rollback merely to test the code.

## Issue 2: Persistence Continuity

There are currently separate persistence locations.

Systemd:

`/var/lib/git-repo-analyzer/data`

Docker:

`backend-data:/app/data`

The backend analysis store uses `DATA_DIR` and persists analysis history in `analyses.json`.

The Docker named volume was selected because the host systemd directory and Docker container use different UIDs/GIDs.

Current implication:

Analysis history continuity across systemd and Docker runtime switching is not guaranteed.

Investigate the actual product requirement and code behavior before changing storage.

Do not blindly mount the systemd directory into Docker.

Do not modify or migrate production data without explicit authorization.

A persistence solution must be safe, tested, and compatible with both runtime modes if shared continuity is required.

## Issue 3: Release Identity Verification

The deployment must prove which release is actually serving requests.

Do not rely exclusively on:

- Docker container status.
- Docker image tags.
- A successful Puppet command.
- A synchronization flag.
- A successful local health check.

Verify release identity through the actual deployment path.

## Issue 4: Frontend Ownership

Jenkins previously copied frontend build files directly into:

`/var/www/git-repo-analyzer/dist`

The Puppet release architecture also manages frontend release paths and symlinks.

Investigate this interaction.

There must be one clear ownership model.

Puppet must remain the owner of its managed Nginx configuration and release structure.

## Issue 5: Jenkinsfile Validation

The Jenkinsfile has undergone substantial modification.

It requires:

- Declarative pipeline validation.
- Stage and environment validation.
- Credential handling review.
- Failure-path review.
- Rollback-path review.
- Appropriate runtime validation.

Static inspection alone is insufficient to claim full Jenkins pipeline validation.

Do not trigger a production Jenkins build without authorization.

---

# 9. Current Testing Information

Previously reported successful validations:

| Validation | Result |
|---|---|
| Python compilation | PASS |
| Bash syntax validation | PASS |
| Puppet parser validation | PASS |
| Puppet architecture tests | 15/15 |
| Docker module tests | 8/8 |
| Phase 5B release tests | 36/36 |
| Convergence helper fake-SSH tests | 7 scenarios passed |
| Docker Compose configuration | PASS |

The latest directly reported user-run result for:

`bash puppet/tests/test_phase5b_application.sh`

was:

`26/26 checks passed`

This is newer than an earlier OpenCode report that recorded a failed Test 20.

Use the latest available test log and actual test output when reporting results.

Do not assume all tests remain passing after subsequent changes.

## Resource Constraints

The local Ubuntu development machine previously experienced:

- Root filesystem reaching 100%.
- Swap exhaustion.
- High memory pressure.
- Multiple leftover browser and test processes.

Resources were subsequently recovered.

Before expensive test runs:

1. Check available disk.
2. Check available RAM and swap.
3. Check leftover test processes.
4. Inspect existing test logs.
5. Avoid running overlapping test suites.

Do not delete Docker volumes or application data as a cleanup shortcut.

Do not run destructive cleanup commands without explicit authorization.

---

# 10. Git Safety Rules

The repository previously had a dirty working tree.

Last known Git state:

- Branch: `integration/release-v67`
- HEAD: `090746402e6856cec1b2bcd9122f7ac82b62ede9`
- 29 modified tracked files.
- 23 untracked files.
- No staged changes.

This is historical information. Always inspect the actual state before acting.

Existing work includes unrelated Ansible, Terraform, Puppet, Jenkins, and application changes.

Preserve everything.

NEVER run these commands without explicit authorization:

```bash
git reset
git clean
git stash
git checkout -- .
git restore .
git add .
git add -A
git commit
git push
```

Do not stage every file.

Do not assume every modified file belongs to C3–C6.

Some files contain mixed or pre-existing changes.

Before proposing a commit:

1. Inspect `git status --short`.
2. Inspect tracked diffs.
3. Inspect untracked files.
4. Identify mixed-content files.
5. Identify file dependencies.
6. Propose an explicit staging manifest.
7. Wait for authorization before staging or committing.

A local engineering checkpoint must not be misrepresented as a deployment-ready release.

Never discard unrelated work.

---

# 11. Infrastructure and Production Safety

The project has an existing AWS environment in `ap-south-1`.

Do not change infrastructure unless explicitly authorized.

Prohibited without explicit authorization:

- Terraform apply.
- Terraform destroy.
- EC2 creation/deletion/replacement.
- EC2 resizing.
- Security group changes.
- IAM policy changes.
- Production file transfers.
- Production Puppet convergence.
- Production Jenkins builds.
- Production service changes.
- Production data migration.
- Production rollback.

Do not stop or disable production Puppet agents.

Do not manually manipulate Puppet catalog lockfiles.

Do not expose:

- AWS credentials.
- Private keys.
- `.pem` files.
- `.env` contents.
- API tokens.
- Jenkins secrets.
- Terraform state secrets.

Inspect configuration safely without printing secret values.

---

# 12. How AI Assistants Must Work

Act as a senior DevOps engineer reviewing an existing system.

The goal is to finish the agreed implementation, not redesign it.

## Required workflow

For each task:

1. Read this file.
2. Inspect actual repository state.
3. Understand dependencies.
4. Investigate the root cause.
5. Explain the proposed solution.
6. Implement the smallest coherent change.
7. Preserve existing work.
8. Run targeted tests.
9. Run broader tests when justified.
10. Report exact results.

## Important principles

- Do not overengineer.
- Do not introduce unnecessary features.
- Do not change the architecture.
- Do not weaken test assertions.
- Do not hide test failures.
- Do not assume failures are flaky.
- Do not make speculative changes across unrelated files.
- Do not silently modify project scope.
- Do not claim production verification from local testing.
- Do not claim rollback works without testing the complete rollback path.

## Reporting Format

At the end of each substantial task, report:

### Changes
Exact files modified and what changed.

### Tests
Exact commands and exit codes.

### Results
Actual test counts and outcomes.

### Risks
Known unresolved issues.

### Git
Branch, HEAD, modified files, untracked files, and whether anything was staged.

### Deployment
Clearly state whether anything was deployed to production.

---

# 13. Immediate Mission

The immediate objective is:

**Finish the existing C3–C6 Jenkins/Puppet/Docker integration and establish a reliable local engineering checkpoint.**

Priority order:

1. Understand the complete current codebase.
2. Investigate deterministic rollback.
3. Resolve persistence behavior.
4. Correct release identity synchronization.
5. Resolve frontend ownership.
6. Validate Jenkinsfile.
7. Run the required test suites.
8. Produce a final engineering readiness report.
9. Establish an explicit safe Git staging manifest.

Do not start C7.

Do not perform live deployment.

Do not change AWS infrastructure.

Do not commit or push without explicit authorization.

The final objective is a working, demonstrable end-to-end DevOps deployment using the architecture already established.
---

# 14. C3–C6: Engineering Work Package Definitions

These labels refer to the engineering work packages in the existing Jenkins/Puppet/Docker integration roadmap. They are project phase identifiers, not programming languages or technologies.

## C3 — Docker Deployment Lifecycle Integration

**Objective:** Integrate Docker deployment into the existing Puppet-managed application release lifecycle.

Scope:
- Introduce deployment modes: `systemd` and `docker`.
- Keep the systemd backend available as a fallback.
- Run the systemd backend on `127.0.0.1:3000`.
- Run the Docker backend on `127.0.0.1:3001`, mapping to container port 3000.
- Make the Puppet-managed Nginx upstream configurable.
- Integrate Docker runtime synchronization with `release_manager.py`.
- Preserve release integrity, health checks, maintenance mode, rollback, and known-good protections.

## C4 — Puppet Convergence Automation

**Objective:** Allow Jenkins to request controlled Puppet agent convergence on app-server.

Scope:
- Implement `scripts/request_puppet_convergence.sh`.
- Support bounded retries for Puppet catalog lock contention.
- Capture actual SSH and remote Puppet exit statuses.
- Support remote execution timeouts.
- Never delete Puppet catalog lockfiles.
- Never stop, disable, or restart the production Puppet agent.

## C5 — Persistence and Runtime Compatibility

**Objective:** Establish safe application data behavior across systemd and Docker runtime modes.

Scope:
- Inspect backend `DATA_DIR` behavior.
- Understand `backend/src/services/analysisStore.ts` and `analyses.json` persistence.
- Evaluate the systemd data directory versus the Docker named volume.
- Determine whether analysis history must survive runtime switching.
- Avoid unsafe UID/GID assumptions and blind volume mounts.
- Implement and test the smallest safe persistence design.
- Preserve existing application data.

## C6 — Jenkins CI/CD Integration

**Objective:** Integrate the Docker deployment lifecycle into Jenkins.

Scope:
- Build and deploy application Docker images.
- Verify Docker backend health and release identity.
- Update Docker synchronization state correctly.
- Request Puppet convergence through the C4 helper.
- Verify the Puppet-managed Nginx upstream.
- Verify the public frontend and API.
- Implement deterministic rollback to the previous known-good release.
- Verify rollback through the actual public application endpoint.
- Preserve `Jenkinsfile.analyzer`.

## C3–C6 Completion Criteria

C3–C6 are complete only when:
1. Their implementations are complete.
2. Dependencies between Puppet, Docker, Jenkins, and release management are correct.
3. Required tests pass.
4. Failure and rollback paths are validated.
5. Release identity is verified.
6. Remaining limitations are explicitly documented.

A passing local test does not establish production readiness.

C7 live deployment remains a separate activity and requires explicit authorization.


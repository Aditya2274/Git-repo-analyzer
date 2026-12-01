[![Docker CI/CD](https://github.com/Aditya2274/Git-repo-analyzer/actions/workflows/docker-ci.yml/badge.svg)](https://github.com/Aditya2274/Git-repo-analyzer/actions/workflows/docker-ci.yml)

# AI-Powered Git Repository Analyzer

An automated **Git Repository Analyzer and Operations Platform** that analyzes public GitHub repositories for commit activity, contributor concentration, Degree of Authorship (DOA) bus factor, code churn hotspots, stale branch drift, raster PNG charts, and Markdown architectural reports—backed by a React/TypeScript SPA, an Express/TypeScript API, a sandboxed Jenkins + Docker analyzer pipeline, transactional SSH release staging, Terraform/Ansible/Puppet infrastructure automation, and Nagios Core + NRPE monitoring.

---

## Table of Contents

- [Project Overview](#project-overview)
- [Architecture](#architecture)
  - [High-Level Topology](#high-level-topology)
  - [Continuous Integration (GitHub Actions)](#continuous-integration-github-actions)
  - [Continuous Delivery &amp; Operational Automation (Jenkins)](#continuous-delivery--operational-automation-jenkins)
  - [Release Engineering](#release-engineering)
  - [AWS Infrastructure &amp; Networking](#aws-infrastructure--networking)
  - [Monitoring (Nagios Core &amp; NRPE)](#monitoring-nagios-core--nrpe)
- [Technology Stack](#technology-stack)
- [Features](#features)
- [Project Structure](#project-structure)
- [Installation and Usage](#installation-and-usage)
- [Release Packaging and Staging](#release-packaging-and-staging)
- [Infrastructure Provisioning](#infrastructure-provisioning)
- [Testing](#testing)
- [Deployment Status and Limitations](#deployment-status-and-limitations)
- [Security](#security)
- [License](#license)

---

## Project Overview

The Git Repository Analyzer extracts quantitative repository health telemetry and generates structured visual and Markdown reports for Git repositories:

- **Commit & Contributor Metrics**: Total commits, 7-day and 30-day commit counts, commits per author, insertions/deletions, and most modified files.
- **Deterministic Risk Models (`ai/metrics.js`)**:
  - **Bus Factor / Degree of Authorship (DOA)**: File-level ownership concentration risk (`DOA(e,f) = 3.293 + 1.098(FA) + 0.164(DL) - 0.321 * ln(1 + AC)`).
  - **Hotspot Volatility**: 30-day exponentially decayed code churn (`lambda = 0.05`) highlighting high-churn files.
  - **Branch Drift**: Feature branch divergence age, commits on main since split, and sync merges.
- **Visualizations & Reporting**: Headless Chart.js PNG charts (`commits_per_author.png`, `daily_commit_activity.png`) plus interactive React/Recharts cards, optional Groq LLM architectural insights via LangChain when `GROQ_API_KEY` is provided at runtime, and a deterministic static Markdown report (`reports/summary.md`) when no LLM key is present.
- **Dockerized Execution**: Portable Ubuntu 22.04 container packaging Bash, Git, Node.js 20 LTS, Cairo/Pango graphics libraries, Chart.js, and LangChain/Groq modules.

The platform is organized around **two distinct workflows** that must not be conflated:

1. **Analyzer Workflow (Target Repository Analysis)**
   Analyzes a user-supplied Git repository. A user submits a public `https://github.com/<owner>/<repo>` URL in the React UI (or mounts a local repository into the analyzer container directly). The Express backend validates the URL, dispatches a parameterized Jenkins build over the private VPC network, Jenkins clones the target repository and runs the sandboxed analyzer container, and the backend ingests the resulting `metrics.json`, `summary.md`, and PNG charts for display in the web dashboard.
2. **Release and Infrastructure Workflow (Platform Build, Staging & Management)**
   Builds, packages, deploys, and operates the analyzer platform itself:
   - **Image CI**: GitHub Actions builds, self-validates, and pushes the analyzer Docker image to Docker Hub.
   - **Application Release Pipeline**: Operator/automation scripts compile the React frontend and Express backend under Node.js 24 LTS, create dual SHA-256–verified tarballs, stream them over transactional SSH staging to the application server, and let Puppet atomically activate and health-check the release.
   - **Infrastructure Automation**: Terraform provisions three AWS EC2 instances in `ap-south-1`, Ansible bootstraps the OS and Puppet CA enrollment, Puppet enforces continuous desired state, and Nagios Core + NRPE monitor fleet health.

---

## Architecture

![Git Repository Analyzer Architecture](./git-repo-analyzer-updated.png)

### High-Level Topology

```mermaid
flowchart LR
    User["Public Browser"] -->|"HTTPS/HTTP 80,443"| Nginx["EC2 2: app-server<br/>NGINX + React SPA"]
    Nginx -->|"/api/* -> 127.0.0.1:3000"| Api["Express Backend<br/>(Node.js 24, gitrepo user)"]
    Api -->|"VPC TCP 8080<br/>Basic Auth + CSRF Crumb"| Jenkins["EC2 3: cicd-server<br/>Jenkins Controller (:8080)"]
    Jenkins -->|"HTTPS clone (--depth 500)"| GitHub["Public GitHub Target Repo"]
    Jenkins -->|"docker pull"| DockerHub["Docker Hub<br/>adityaashok2274/git-repo-analyzer:latest"]
    Jenkins -->|"docker run (--memory=768m,<br/>--cpus=1.5, --pids-limit=100)"| Container["Ephemeral Analyzer Container<br/>(analyze2.sh + ai/*)"]
    Container -->|"reports/metrics.json,<br/>summary.md, charts/*.png"| Jenkins
    Api -->|"Poll & fetch artifacts (TCP 8080)"| Jenkins
    Jenkins -->|"SSH 22 (pinned host key): stage release,<br/>write release-pin fact, request Puppet run, verify"| Nginx

    Op["Operator Workstation"] -->|"SSH 22 (/32 CIDR)<br/>Ansible & stage_release.sh"| EC2["EC2 1, 2, 3"]
    Op -->|"SSH Tunnel 22 -> 127.0.0.1:8080"| Nagios["EC2 2: Nagios Core<br/>(Apache loopback :8080)"]
    Nagios -->|"check_nrpe (TCP 5666)"| PuppetSrv["EC2 1: puppet-server<br/>Puppet Server 8 + CA + NRPE"]
    Nagios -->|"check_nrpe (TCP 5666)"| Jenkins
    Api -.->|"mTLS Puppet Agent (TCP 8140)"| PuppetSrv
    Jenkins -.->|"mTLS Puppet Agent (TCP 8140)"| PuppetSrv
```

### Continuous Integration (GitHub Actions)

Defined in [`.github/workflows/docker-ci.yml`](.github/workflows/docker-ci.yml) and triggered on pushes to `main`, `feat/deterministic-metrics` or `integration/release-v67` (plus manual `workflow_dispatch`), GitHub Actions runs a single sequential `build-and-push` job (`ubuntu-latest`, 20-minute timeout):

1. **Checkout Source**: Uses `actions/checkout@v4` with `fetch-depth: 0` so full Git history is available for analyzer self-validation.
2. **Version Tagging**: Generates `VERSION=1.0.${{ github.run_number }}`.
3. **Local Docker Build**: Builds `adityaashok2274/git-repo-analyzer:${VERSION}` and tags `:latest` from [`Dockerfile`](Dockerfile) with zero build arguments or baked-in secrets.
4. **Pre-Publish Container Validation**: Executes the newly built local `:latest` image against the checked-out repository (`docker run --rm -e GROQ_API_KEY="$GROQ_API_KEY" -v "$PWD":/repo ...`). If validation fails, the job halts immediately before Docker Hub authentication.
5. **Artifact Upload**: Uploads `reports/` as the `git-analyzer-report` workflow artifact (14-day retention).
6. **Docker Hub Publish**: Authenticates with `docker/login-action@v3` and pushes both `1.0.<run_number>` and `latest` strictly after container validation succeeds.

### Continuous Delivery & Operational Automation (Jenkins)

Jenkins runs on EC2 3 (`cicd-server`) and is managed by Puppet module [`puppet/modules/jenkins/`](puppet/modules/jenkins/manifests/init.pp) (Java 21 `openjdk-21-jre-headless`, Jenkins LTS `2.580.3` baseline, `-Xms384m -Xmx512m`, 1 built-in executor, inbound TCP/JNLP agent port disabled `-1`, `DefaultCrumbIssuer(true)` CSRF protection, `setAllowAnonymousRead(false)`). Puppet pins the controller plugins in [`plugins.txt`](puppet/modules/jenkins/files/plugins.txt), including `matrix-auth:3.3` and `cloudbees-folder:6.1100.ve9eed61d16c4`.

**Authorization (live since 2026-12-01):** `ProjectMatrixAuthorizationStrategy`. The `admin` account has Overall/Administer; the service account `backend-service` has only Overall/Read globally plus Job/Read, Job/Build and Job/Cancel on `git-repo-analyzer-analysis`. It cannot configure or delete that job, read the deployment job `git-repo-analyzer`, manage Jenkins, credentials or users. The backend authenticates with an API token for this account (see [Security](#security)). Jenkins' root URL is `http://cicd-server:8080/`, the address the backend uses (the backend rejects Jenkins URLs on any other origin).

The declarative [`Jenkinsfile.analyzer`](Jenkinsfile.analyzer) implements the parameterized repository analysis pipeline (`REPO_URL`, 15-minute global timeout, concurrent builds disabled):

1. **Validate Parameters & Storage**: Enforces `^https:\/\/github\.com\/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+(\.git)?$` and checks for at least 5 GB (`5242880` KB) free workspace disk space.
2. **Pull Latest Analyzer Image**: Pulls `adityaashok2274/git-repo-analyzer:latest` from Docker Hub.
3. **Clone Target Repository**: 5-minute timeout; clones with `-c core.hooksPath=/dev/null`, `--no-recurse-submodules`, and `--depth 500`; aborts and deletes `target-repo` if cloned size exceeds 2 GB (`2097152` KB).
4. **Run Git Repository Analyzer**: 10-minute timeout; mounts `$WORKSPACE/target-repo:/repo` into an isolated container (`--rm`, `--user "$(id -u):$(id -g)"`, `--memory=768m`, `--cpus=1.5`, `--pids-limit=100`, no `/var/run/docker.sock` mount, no Jenkins credentials, no `GROQ_API_KEY`). Uses the analyzer's deterministic static Markdown fallback.
5. **Archive Reports & Cleanup**: Archives `target-repo/reports/**/*` with fingerprinting (`allowEmptyArchive: false`), then stops/removes the named container, deletes `target-repo`, and runs `cleanWs` in `post`.

The root [`Jenkinsfile`](Jenkinsfile) is the **application deployment pipeline** (ADR 013; job `git-repo-analyzer`, operator-triggered "Build with Parameters" after a push to `integration/release-v67`):

1. **Checkout** GitHub `integration/release-v67`, record the exact commit (optional `EXPECTED_COMMIT` guard), validate the required `PUBLIC_ORIGIN` parameter; `RELEASE_ID = b<build>-<sha12>`.
2. **Backend and frontend build/test** in Node.js 24 containers on `cicd-server` (sequential, within the 2 GB budget).
3. **Package** the immutable release with [`scripts/package_release.sh`](scripts/package_release.sh) and verify `release-manifest.json` (`releaseId`, `gitCommit`, Node 24) and the SHA-256 sidecar.
4. **Backend image build and smoke test on `cicd-server` only** (Docker never runs the application on `app-server`).
5. **Capture** the previous known-good release from `release-state.json`, then **stage** the archive with [`scripts/stage_release.sh`](scripts/stage_release.sh) over SSH with a pinned host key (`/var/lib/jenkins/.ssh/gra_known_hosts`, provisioned by the Ansible role `jenkins_ssh_trust`).
6. **Activate** with [`scripts/deploy_release.sh`](scripts/deploy_release.sh): write the Jenkins-owned fact `/etc/puppetlabs/facter/facts.d/gra_release.yaml` (`gra_release_version`, `gra_release_sha256`, `gra_public_origin`), request bounded Puppet convergence ([`scripts/request_puppet_convergence.sh`](scripts/request_puppet_convergence.sh): `sudo -n`, `--detailed-exitcodes`), then verify release state, maintenance flag, NGINX upstream `127.0.0.1:3000`, the systemd backend and frontend/API `releaseId` parity.
7. **Rollback**: any failure after activation started re-activates the captured previous known-good release through the same verified path. `DEMO_INJECT_FAILURE=verify` deploys and verifies for real, then fails deliberately to demonstrate it.

Puppet remains the only owner of release activation, the frontend and NGINX; Jenkins never writes Puppet-managed files.

### Release Engineering

Application releases for the React frontend and Express backend follow a transactional 11-step lifecycle spanning [`scripts/package_release.sh`](scripts/package_release.sh), [`scripts/stage_release.sh`](scripts/stage_release.sh), [`scripts/release-v67/`](scripts/release-v67/), and [`puppet/modules/application/`](puppet/modules/application/manifests/init.pp):

1. **Build Frontend and Backend**: Under strictly enforced Node.js 24 LTS, compiles TypeScript backend (`tsc -p tsconfig.build.json`) and Vite/React frontend (`tsc --noEmit && vite build`), and isolates backend production dependencies (`npm ci --omit=dev --ignore-scripts`).
2. **Assemble Release Bundle**: Copies `backend/dist`, `backend/package.json`, `backend/package-lock.json`, production `backend/node_modules`, `frontend/dist`, and `release-manifest.json` into a clean temporary directory—strictly rejecting `.env*`, `.git`, `src/`, `test/`, and devDependencies.
3. **Generate Versioned Archive & SHA-256 Sidecars**: [`scripts/release-v67/packaging_tx.sh`](scripts/release-v67/packaging_tx.sh) commits two hardlinked regular archives (`git-repo-analyzer-release-<VERSION>.tar.gz` and `<VERSION>.tar.gz`) plus `.sha256` sidecars under transaction locks and journals.
4. **Validate Release Artifacts**: Verifies hardlink inode identity, non-symlink regular file status, forbidden-key exclusion (`archiveSha256` prohibited in `release-manifest.json`), and `sha256sum -c --strict`.
5. **Transactional SSH Staging**: [`scripts/stage_release.sh`](scripts/stage_release.sh) delegates to [`scripts/release-v67/staging_tx.sh`](scripts/release-v67/staging_tx.sh), streaming `<VERSION>.tar.gz` exclusively over **SSH `stdin`** (zero `scp`) to an encoded, SHA-256–verified Python bootstrap on `app-server` while holding a per-version non-blocking kernel `flock` lock (`.gra-tx-<VERSION>.flock`) inside `/var/cache/git-repo-analyzer/staging`.
6. **Verify Remote Byte Count & SHA-256**: Remote execution reads exact `EXP_BYTES` (`head -c`), rejects truncated or trailing-byte streams, verifies `sha256sum` against `EXP_SHA`, and writes `0640` artifacts.
7. **Transactional Promotion & Journaling**: Records `manifest.env`, `tx_phase`, and per-artifact journals (`journal.ARCHIVE`, `journal.SIDECAR`); with `--overwrite`, backs up baseline files before atomic `mv -f -T` promotion, verifies post-promotion checksums, and retires transaction metadata with `AUTH_TAG` verification.
8. **Activate Release Through Puppet**: The release is selected by the Jenkins-owned release-pin fact consumed through Hiera (`application::release_version` / `application::expected_sha256`). Puppet (`application::release` + [`release_manager.py`](puppet/modules/application/files/release_manager.py)) verifies `.sha256` sidecars and Hiera `application::expected_sha256`, extracts the bundle safely (`O_NOFOLLOW`, symlink/hardlink/device-node rejection), stamps `<meta name="app-release-id">`, activates NGINX `503 MAINTENANCE` mode via `maintenance.flag`, atomically switches `/opt/git-repo-analyzer/current -> /opt/git-repo-analyzer/releases/<VERSION>`, and restarts `git-repo-analyzer-backend.service`.
9. **Backend & Frontend Health Checks**: [`health_check.py`](puppet/modules/application/files/health_check.py) probes `http://127.0.0.1:3000/api/health` and the internal loopback NGINX verification server (`127.0.0.1:8081`) to confirm `status: UP` and identical `releaseId` / `X-App-Release` and `<meta name="app-release-id">` values before promoting `previousKnownGood`, removing `maintenance.flag`, and pruning old releases (retaining 3 by default).
10. **Automatic Rollback**: Staging failures during `--overwrite` automatically restore baseline backups (`TX_ROLLED_BACK_VERIFIED`); Puppet activation or health-gate failures trigger `--revert-on-fail`, restoring the prior known-good `current` symlink and restarting services; the Jenkins deployment pipeline additionally re-pins and verifies the previous known-good release on any post-activation failure.
11. **Transaction Recovery**: Interrupted or `TX_RECOVERY_REQUIRED` staging transactions can be explicitly recovered via `scripts/stage_release.sh --recover --version <VERSION> --tx-token <TOKEN>` (and packaging transactions via `--recover` in `packaging_tx.sh`), validated by `TX_ID` binding and cryptographic `AUTH_TAG`.

### AWS Infrastructure & Networking

Defined in [`terraform/main.tf`](terraform/main.tf) and [`terraform/modules/ec2/main.tf`](terraform/modules/ec2/main.tf) for AWS region `ap-south-1` using Ubuntu 24.04 LTS AMIs resolved dynamically from AWS SSM Parameter Store and 50 GB total encrypted `gp3` EBS storage:

| Server                                      | Instance Type | EBS (`gp3`) | Swap | Responsibilities                                                                                                                                                                |
| ------------------------------------------- | ------------- | ------------- | ---- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Puppet Server** (`puppet-server`) | `t3.small`  | 15 GB         | 0 GB | Puppet Server 8, Puppet CA (`autosign = false`), NRPE (`nagios-nrpe-server`)                                                                                                |
| **App Server** (`app-server`)       | `t3.micro`  | 15 GB         | 1 GB | NGINX reverse proxy & SPA static hosting, React frontend, Node.js 24 Express backend, Puppet Agent 8, Nagios Core (`nagios4` + Apache loopback), NRPE client (`check_nrpe`) |
| **CI/CD Server** (`cicd-server`)    | `t3.small`  | 20 GB         | 2 GB | Jenkins Controller (Java 21), Docker Engine & Compose plugin, ephemeral analyzer containers, Puppet Agent 8, NRPE (`nagios-nrpe-server`)                                      |

All three instances launch in Default VPC public subnets (`associate_public_ip_address = true`) for direct outbound Internet access (`apt`, Docker Hub, GitHub) without a NAT Gateway, while directional AWS Security Groups lock down all ingress:

| Port / Protocol       | Source                                         | Destination                   | Purpose                                                        |
| --------------------- | ---------------------------------------------- | ----------------------------- | -------------------------------------------------------------- |
| `80`, `443` / TCP | `0.0.0.0/0`                                  | EC2 2 (`app_monitoring_sg`) | Public React SPA & `/api/` reverse proxy                     |
| `22` / TCP          | Operator IP `/32` (`var.allowed_ssh_cidr`) | EC2 1, EC2 2, EC2 3           | SSH management, Ansible, release staging, Nagios SSH tunnel    |
| `8080` / TCP        | EC2 2 (`app_monitoring_sg`)                  | EC2 3 (`cicd_analysis_sg`)  | Express `LiveJenkinsClient` $\rightarrow$ Jenkins REST API |
| `8140` / TCP        | EC2 2 & EC2 3 SGs                              | EC2 1 (`puppet_server_sg`)  | Puppet Agent $\rightarrow$ Puppet Server mTLS catalog pulls  |
| `5666` / TCP        | EC2 2 (`app_monitoring_sg`)                  | EC2 1 & EC2 3                 | Nagios Core `check_nrpe` $\rightarrow$ remote NRPE checks  |

### Monitoring (Nagios Core & NRPE)

Monitoring is implemented exclusively with **Nagios Core** and **NRPE** via [`puppet/modules/nagios/`](puppet/modules/nagios/manifests/init.pp) and [`puppet/modules/nrpe/`](puppet/modules/nrpe/manifests/init.pp):

- **Nagios Core (`app-server`, EC2 2)**:
  - Monitors local `app-server` disk space (`/`), CPU load, running processes, memory (`MemAvailable`, ADR 005: warning < 300 MiB, critical < 150 MiB), swap usage as an additional memory-pressure signal, the Nagios Core process itself (`check_nagios`), NGINX port `80` (`check_http_port!80`), backend API health through NGINX and directly on the systemd backend (`/api/health` must contain `"status":"UP"` on ports `80` and `3000`), and the frontend release page (`app-release-id`).
  - Polls remote nodes over TCP `5666` (`check_nrpe`, `dont_blame_nrpe=0`, zero arbitrary arguments):
    - `puppet-server` (EC2 1): `NRPE Connectivity` (`check_load`), `Puppet Server Service` (`check_puppetserver.sh`: systemd state + port `8140` status API), `Root Filesystem Disk Space` (`check_disk`), `Memory Available` (`check_mem`).
    - `cicd-server` (EC2 3): `NRPE Connectivity` (`check_load`; also proves the NRPE daemon is up), `Jenkins Service` (`check_jenkins.sh`), `Docker Service` (`check_docker.sh`), `Root Filesystem Disk Space` (`check_disk`), `Memory Available` (`check_mem`).
  - Served by Apache (`apache2`) bound strictly to `127.0.0.1:8080` with HTTP Basic Auth (`/etc/nagios4/htpasswd.users`, `root:www-data`, `0640`, provisioned out-of-band with `htpasswd`). Puppet disables Ubuntu's packaged `conf-enabled/nagios4-cgi.conf` (its IP-based `<DirectoryMatch>` would override `Require valid-user`) and enables `mod_cgi` so the Nagios CGIs execute.
- **NRPE (`puppet-server` & `cicd-server`)**:
  - `nagios-nrpe-server` listens on TCP `5666` with `allowed_hosts` restricted to loopback and `app-server`, exposing baseline system checks (`check_users`, `check_load`, `check_disk`, `check_mem`, `check_zombie_procs`, `check_total_procs`) plus node-targeted service scripts. The `check_mem_available.sh` script is also deployed on `app-server` (by `nrpe::client`) for the local memory check; app-server never runs the NRPE daemon.

---

## Technology Stack

| Layer                                        | Technology                                                                               | Role in Repository                                                                                                                                                                                                                                                      |
| -------------------------------------------- | ---------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Analyzer CLI & Scripting**           | **Bash** (`analyze2.sh`)                                                         | Interactive menu, zero-commit guard, Git stat extraction, orchestrates Node.js metric/chart/report modules                                                                                                                                                              |
| **Version Control Inspection**         | **Git**                                                                            | Local/remote history traversal (`git log`, `git shortlog`, `git for-each-ref`, `--numstat`) and shallow sandboxed cloning                                                                                                                                       |
| **Backend & Tooling Runtime**          | **Node.js**                                                                        | **20 LTS** inside the analyzer Docker container (`Dockerfile`); **24 LTS** for Express API, Vite builds, and `scripts/package_release.sh`                                                                                                               |
| **Frontend UI**                        | **React** (`18.3`, TypeScript, Vite, Tailwind CSS, Recharts, `react-markdown`) | Production SPA serving submission form, adaptive polling (`2s`–`10s`), metric/hotspot/DOA/branch cards, PNG chart viewer, and Markdown report rendering                                                                                                            |
| **Backend API**                        | **Express** (`4.21`, TypeScript, Zod)                                            | REST API (`/api/health`, `/api/analyses`, `/api/analyses/:id`, `/api/analyses/:id/results`, `/api/analyses/:id/charts/:name`), SSRF/URL validation, `FileAnalysisStore` JSON persistence, `LiveJenkinsClient`/`MockJenkinsClient`, `ArtifactIngestor` |
| **Charting**                           | **Chart.js** (`chart.js`, `chartjs-node-canvas`)                               | Headless Cairo/Pango PNG chart generation inside the analyzer container (`commits_per_author.png`, `daily_commit_activity.png`)                                                                                                                                     |
| **AI Insights (Optional)**             | **LangChain** (`@langchain/core`, `@langchain/groq`) & **Groq API**      | Converts deterministic `metrics.json` into architectural Markdown insights when `GROQ_API_KEY` is injected at runtime                                                                                                                                               |
| **Containerization**                   | **Docker**                                                                         | Packages the analyzer runtime (`Dockerfile`), runs sandboxed ephemeral analysis containers on EC2 3 (`docker-ce` + Compose plugin)                                                                                                                                  |
| **Continuous Integration**             | **GitHub Actions**                                                                 | Validates analyzer container against source repo before pushing tags to Docker Hub (`.github/workflows/docker-ci.yml`)                                                                                                                                                |
| **Container Registry**                 | **Docker Hub**                                                                     | Distributes validated `adityaashok2274/git-repo-analyzer` images (`latest` & `1.0.<run_number>`)                                                                                                                                                                  |
| **CD & Analysis Execution**            | **Jenkins** (LTS `2.580.3`, `Jenkinsfile` + `Jenkinsfile.analyzer`)            | Two separate jobs: `git-repo-analyzer-analysis` (`Jenkinsfile.analyzer`, `REPO_URL` parameter, sandboxed clone + analyzer container) and the operator-triggered deployment job `git-repo-analyzer` (root `Jenkinsfile`) |
| **Cloud Infrastructure**               | **AWS EC2** & **AWS S3**                                                     | 3-EC2 Ubuntu 24.04 fleet in `ap-south-1`; S3 bucket (`git-repo-analyzer-terraform-state-2026`) stores remote Terraform state with native lockfile                                                                                                                   |
| **Infrastructure as Code**             | **Terraform** (`hashicorp/aws ~> 6.0`)                                           | Provisions VPC EC2 instances, directional Security Groups, SSM AMI lookup, and `ansible_inventory_template`                                                                                                                                                           |
| **Bootstrap & Orchestration**          | **Ansible**                                                                        | Agentless SSH bootstrap: dynamic inventory sync, console SSH host-key trust, swap, `/etc/hosts`, Puppet Server/CA setup, controlled CSR enrollment, Docker CE, baseline NGINX                                                                                         |
| **Desired-State & Release Activation** | **Puppet** (`8.x`)                                                               | Pull-based mTLS (`8140`) convergence: manages `common`, `nrpe`, `nagios`, `jenkins`, and `application` (Node 24, systemd backend, NGINX vhost, transactional release activation & rollback)                                                                 |
| **Web & Reverse Proxy**                | **NGINX**                                                                          | Public `80`/`443` static SPA server, `503 MAINTENANCE` gate, and `/api/` reverse proxy to Express (`127.0.0.1:3000`)                                                                                                                                          |
| **Monitoring**                         | **Nagios Core** & **NRPE**                                                   | Central active monitoring on EC2 2 (`127.0.0.1:8080` Apache loopback) + remote service/system checks over TCP `5666` on EC2 1 and EC2 3                                                                                                                             |

---

## Features

### Repository Analyzer & Web Platform Features

- **Commit History Metrics**: Total commits, commits in the last 7 and 30 days, and contributor breakdown (`git shortlog`).
- **Code Churn & Most Modified Files**: Total insertions/deletions, top modified files, and 30-day exponentially weighted hotspot volatility scores (`ai/metrics.js`).
- **Bus Factor (DOA) & Stale Branch Detection**: Computes file-level author concentration (`DOA`) and branch divergence drift against the main branch.
- **Visual Activity Charts**: Generates `commits_per_author.png` (bar) and `daily_commit_activity.png` (line) via Chart.js, rendered alongside interactive Recharts cards in the React UI.
- **AI Architectural Insights + Static Markdown Fallback**: Uses LangChain + Groq API when `GROQ_API_KEY` is set; automatically writes a complete deterministic Markdown report when `GROQ_API_KEY` is absent or an API call fails.
- **Zero-Commit Repository Support**: Detects `ZERO_COMMITS=true` cleanly (`git rev-parse HEAD`), skips charts gracefully, and avoids `fatal: ambiguous argument 'HEAD'`.
- **Dockerized & Interactive Modes**: Supports headless CI/Jenkins execution (`[ ! -t 0 ]`) and an interactive 4-option terminal menu (`Run Full Analysis`, `Generate Charts Only`, `Show Commit Summary`, `Exit`).
- **Web Application Isolation & Persistence**: Exposes strictly application UUID v4 `analysisId` values (never leaking Jenkins `queueId` or `buildNumber`), validates URLs against SSRF/DNS rebinding/redirects, and recovers persisted job state across backend restarts via atomic JSON writes.

### Release Engineering Features

- **Reproducible, Secret-Free Release Bundles**: Packages compiled `backend/dist`, `frontend/dist`, production `node_modules`, and `release-manifest.json` while failing closed on `.env*`, `.git`, `src/`, `test/`, or devDependencies.
- **Dual Hardlinked Archives & SHA-256 Sidecars**: Produces both `git-repo-analyzer-release-<VERSION>.tar.gz` and hardlinked `<VERSION>.tar.gz` with strict GNU `.sha256` sidecars.
- **Transactional SSH `stdin` Staging**: Streams archives over SSH `stdin` without `scp`, verifies exact byte counts and SHA-256 digests, acquires per-version `flock` locks, maintains `manifest.env` + journals, supports `--overwrite` backup/rollback, and provides `--recover --tx-token` recovery.
- **Atomic Puppet Activation & Health Gating**: Performs `O_NOFOLLOW` archive checks, stamps frontend `<meta name="app-release-id">`, enables NGINX `503 MAINTENANCE` mode, atomically swaps `/opt/git-repo-analyzer/current`, verifies backend & loopback NGINX parity (`127.0.0.1:8081`), auto-reverts on failure, and prunes older releases.

---

## Project Structure

```text
Git-repo-analyzer/
├── .github/
│   └── workflows/
│       └── docker-ci.yml                 # GitHub Actions CI: build, validate container, push to Docker Hub
├── ai/                                   # Analyzer Node.js reporting & visualization modules
│   ├── chartGenerator.js                 # Chart.js PNG generator (author bar & daily activity line charts)
│   ├── metrics.js                        # Deterministic DOA bus factor, 30d hotspots, and branch drift engine
│   ├── prompt.js                         # Architectural review prompt builder for Groq LLM
│   ├── reportGenerator.js                # Groq/LangChain orchestration + static Markdown fallback
│   └── providers/
│       └── groqProvider.js               # ChatGroq client wrapper
├── analyze2.sh                           # Core Bash analyzer CLI (interactive & non-interactive container entrypoint)
├── Dockerfile                            # Ubuntu 22.04 + Git + Node.js 20 LTS + Cairo/Pango + Chart.js/LangChain
├── Jenkinsfile                           # Application deployment pipeline (job git-repo-analyzer, ADR 013)
├── Jenkinsfile.analyzer                  # Repository analysis pipeline (job git-repo-analyzer-analysis, REPO_URL)
├── git-repo-analyzer-updated.png         # Architecture diagram
├── README.md
├── AGENTS.md                             # Project architecture & governance specification
├── backend/                              # Express + TypeScript + Zod REST API
│   ├── package.json
│   ├── tsconfig.json
│   ├── tsconfig.build.json
│   ├── src/
│   │   ├── app.ts                        # Express middleware, security headers, CORS, JSON error handler
│   │   ├── server.ts                     # Bootstrapping, store recovery, Mock/Live Jenkins selection, graceful shutdown
│   │   ├── config/env.ts                 # Zod environment parser & fail-closed production guards
│   │   ├── routes/
│   │   │   ├── analyses.ts               # /api/analyses, /:id, /:id/results, /:id/charts/:name
│   │   │   └── health.ts                 # /api/health with startup releaseId & X-App-Release header
│   │   ├── services/
│   │   │   ├── analysisManager.ts        # Submission, UUID mapping, async polling, restart recovery
│   │   │   ├── analysisStore.ts          # Atomic JSON disk persistence (FileAnalysisStore)
│   │   │   ├── artifactIngestion.ts      # Zod schema, size, path & PNG magic-byte validation
│   │   │   ├── jenkinsClient.ts          # IJenkinsClient interface
│   │   │   ├── liveJenkinsClient.ts      # Same-origin Jenkins REST client (Basic Auth + CSRF crumb)
│   │   │   └── mockJenkinsClient.ts      # Deterministic mock client for local development/testing
│   │   ├── types/analysis.ts
│   │   ├── utils/errors.ts
│   │   └── validators/
│   │       ├── ipGuard.ts                # Public IPv4/IPv6 checks (blocks loopback/link-local/RFC1918/IMDS)
│   │       └── repoValidator.ts          # Strict HTTPS github.com URL + DNS pinning + redirect SSRF guard
│   └── test/                             # 8 backend unit & Jenkins protocol integration test suites
├── frontend/                             # React 18 + Vite + Tailwind + Recharts SPA
│   ├── .env.example
│   ├── index.html
│   ├── package.json
│   ├── vite.config.ts
│   ├── tailwind.config.js
│   ├── src/
│   │   ├── App.tsx                       # Main workflow, health check, session history, URL query sync
│   │   ├── api/client.ts                 # Relative /api/* HTTP client & PNG blob fetcher
│   │   ├── components/
│   │   │   ├── ActivityCharts.tsx        # Raster PNG charts & Recharts visualizations
│   │   │   ├── AnalysisProgress.tsx      # QUEUED/BUILDING/terminal state feedback
│   │   │   ├── MarkdownReport.tsx        # Safe AST react-markdown + remark-gfm viewer
│   │   │   ├── MetricCards.tsx           # Repository, DOA, hotspot, and branch drift cards
│   │   │   └── RepoInputForm.tsx         # GitHub HTTPS URL submission form
│   │   ├── hooks/useAnalysisPolling.ts   # Adaptive 2s->10s backoff polling hook (10m ceiling)
│   │   └── types/analysis.ts
│   └── test/                             # 5 Vitest + Testing Library frontend test files
├── scripts/
│   ├── package_release.sh                # Node.js 24 production build & release packager wrapper
│   ├── stage_release.sh                  # Transactional SSH stdin release stager wrapper
│   ├── deploy_release.sh                 # Release pin fact, Puppet convergence request, live identity verification
│   ├── request_puppet_convergence.sh     # Bounded remote Puppet agent run (lock-contention retry, timeouts)
│   └── release-v67/                      # Transactional packaging & staging engine + fault-injection suite
│       ├── design_common.sh
│       ├── packaging_tx.sh
│       ├── staging_tx.sh
│       └── run_design_tests.sh
├── cicd/
│   └── tests/                            # 8 CI/CD, sandboxing, packaging, staging and deployment test suites
│       ├── test_checkpoint_7_1.sh
│       ├── test_checkpoint_7_4.sh
│       ├── test_deploy_release.sh
│       ├── test_docker_ci_workflow.sh
│       ├── test_jenkinsfile_compile.sh
│       ├── test_package_release.sh
│       ├── test_request_puppet_convergence.sh
│       └── test_stage_release.sh
├── terraform/                            # AWS ap-south-1 3-EC2 provisioning & S3 remote state backend
│   ├── main.tf
│   ├── variables.tf
│   ├── output.tf
│   └── modules/ec2/
│       ├── main.tf
│       ├── outputs.tf
│       └── variables.tf
├── ansible/                              # Day-0/1 SSH bootstrap, CA enrollment, Docker & baseline NGINX
│   ├── ansible.cfg
│   ├── inventory/
│   │   ├── hosts.ini
│   │   └── group_vars/
│   ├── playbooks/
│   │   ├── site.yml
│   │   ├── enroll-puppet-agents.yml
│   │   ├── deploy-puppet-code.yml
│   │   ├── provision-jenkins-ssh-trust.yml
│   │   └── test-*.yml
│   ├── roles/
│   │   ├── common/
│   │   ├── puppet_server/
│   │   ├── puppet_agent/
│   │   ├── docker/
│   │   ├── jenkins_ssh_trust/
│   │   └── nginx/
│   ├── scripts/
│   │   ├── sync_terraform_inventory.sh
│   │   └── verify_ssh_host_keys.sh
│   └── tests/                            # 9 Ansible role & script test suites
├── puppet/                               # Steady-state Puppet 8 manifests, Hiera v5, and release activation
│   ├── hiera.yaml
│   ├── hieradata/common.yaml
│   ├── manifests/site.pp
│   ├── modules/
│   │   ├── common/
│   │   ├── nrpe/
│   │   ├── nagios/
│   │   ├── docker/
│   │   ├── jenkins/
│   │   └── application/                  # Node 24, systemd backend, NGINX vhost, release_manager.py, health_check.py
│   └── tests/                            # 10 Puppet syntax, catalog, DAG, and convergence test suites
└── project_docs/                         # Architecture decisions, status, handover, packaging/staging & work logs
```

---

## Installation and Usage

### Prerequisites

| Use Case                                         | Required Tools & Versions                                                                                                                 |
| ------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------- |
| **Docker Analyzer Execution**              | Docker Engine (`docker run`)                                                                                                            |
| **Native Analyzer CLI (`analyze2.sh`)**  | Git, Bash, **Node.js 20+** and `npm` (Node.js 20 LTS is used inside [`Dockerfile`](Dockerfile))                                  |
| **Web App Build & Release Packaging**      | **Node.js 24 LTS** (`^v?24(\.\|$)`, strictly enforced by `scripts/package_release.sh`), `npm`, `tar`, `sha256sum`, `git` |
| **Release Staging (`stage_release.sh`)** | `bash`, OpenSSH client (`ssh`), `python3`, `base64`, `sha256sum`                                                                |
| **Infrastructure & Automation**            | Terraform (`hashicorp/aws ~> 6.0`), Ansible (`2.16+`), Puppet (`8.x`), AWS CLI                                                      |

### 1. Docker Analyzer Execution (Recommended)

Pull and run the container against any local Git repository mounted at `/repo`:

```bash
docker pull adityaashok2274/git-repo-analyzer:latest

# Deterministic static Markdown report + PNG charts + metrics.json
docker run --rm -it \
  --user "$(id -u):$(id -g)" \
  -v "$(pwd)":/repo \
  adityaashok2274/git-repo-analyzer:latest
```

To enable Groq LLM architectural insights at runtime (optional):

```bash
docker run --rm \
  --user "$(id -u):$(id -g)" \
  -e GROQ_API_KEY="$GROQ_API_KEY" \
  -e GROQ_MODEL="groq/compound-mini" \
  -v "$(pwd)":/repo \
  adityaashok2274/git-repo-analyzer:latest
```

- When standard input is a TTY, `analyze2.sh` opens the 4-option interactive menu (`1) Run Full Analysis`, `2) Generate Charts Only`, `3) Show Commit Summary`, `4) Exit`).
- When stdin is non-interactive (`[ ! -t 0 ]`), `analyze2.sh` automatically runs the full analysis and exits `0`.

### 2. Native Analyzer Execution

```bash
chmod +x analyze2.sh
./analyze2.sh
```

If `chartjs-node-canvas` is absent locally, `analyze2.sh` installs `chartjs-node-canvas`, `chart.js`, `dotenv`, `@langchain/groq`, and `@langchain/core` (`--no-save`) before executing `/tool/ai/chartGenerator.js` / `/tool/ai/reportGenerator.js` (note: `analyze2.sh` references `/tool/ai/*.js` for container paths; Docker execution is recommended).

### 3. Analyzer Output Locations

Inside the analyzed repository root:

- `reports/metrics.json` — Structured repository, DOA bus factor, 30-day hotspot, and branch drift JSON metrics
- `reports/summary.md` — Final Markdown architectural report (AI-generated or deterministic static fallback)
- `reports/charts/commits_per_author.png` — Bar chart of commits per author
- `reports/charts/daily_commit_activity.png` — Line chart of daily commit frequency

### 4. Local Web Application (Mock Jenkins Mode)

```bash
# Terminal 1 — Express Backend API (http://127.0.0.1:3000)
npm --prefix backend ci
npm --prefix backend run build
NODE_ENV=development JENKINS_MOCK_MODE=true npm --prefix backend start

# Terminal 2 — React Vite Dev Server (http://127.0.0.1:5173, proxies /api -> :3000)
npm --prefix frontend ci
npm --prefix frontend run dev
```

*(Never use `vite` dev server in production; production builds are served as static files by NGINX.)*

### 5. Environment Variables

**Analyzer Runtime (`ai/reportGenerator.js`, `ai/providers/groqProvider.js`)**

| Variable         | Default                | Purpose                                                                                 |
| ---------------- | ---------------------- | --------------------------------------------------------------------------------------- |
| `GROQ_API_KEY` | *(unset)*            | Runtime-only Groq API key; if unset, writes deterministic static `reports/summary.md` |
| `GROQ_MODEL`   | `groq/compound-mini` | Groq model identifier passed to `ChatGroq`                                            |
| `REPORT_PATH`  | `reports/summary.md` | Destination Markdown report path                                                        |

**Backend API (`backend/src/config/env.ts`; production values rendered by Puppet into `/etc/git-repo-analyzer/backend.env`, token loaded from `/etc/git-repo-analyzer/jenkins-api-token.env`)**

| Variable                       | Default                                         | Purpose                                                                                                         |
| ------------------------------ | ----------------------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| `NODE_ENV`                   | `development`                                 | `development`, `test`, or `production`                                                                    |
| `PORT`                       | `3000`                                        | Express loopback listening port                                                                                 |
| `HOST`                       | `127.0.0.1`                                   | Express bind host                                                                                               |
| `DATA_DIR`                   | `<cwd>/data`                                  | Persistent storage for `analyses.json` and cached PNG artifacts (`/var/lib/git-repo-analyzer/data` in prod) |
| `CORS_ORIGIN`                | `http://localhost:5173` (dev) / `""` (prod) | Comma-separated allowed `http`/`https` origins (must be populated in production)                            |
| `SSRF_CHECK_DNS`             | `true`                                        | Enforces DNS + public IP SSRF check (cannot be `false` when `NODE_ENV=production`)                          |
| `ANALYSIS_TIMEOUT_MS`        | `600000`                                      | Maximum job duration before failure timeout (ms)                                                                |
| `POLL_INTERVAL_MS`           | `1500`                                        | Backend Jenkins polling interval (ms)                                                                           |
| `JENKINS_MOCK_MODE`          | `true`                                        | `true` uses `MockJenkinsClient`; `false` uses `LiveJenkinsClient`                                       |
| `JENKINS_URL`                | *(unset)*                                     | Private Jenkins URL, required when `JENKINS_MOCK_MODE=false` (production: `http://cicd-server:8080`)        |
| `JENKINS_USER`               | *(unset)*                                     | Jenkins service account username (e.g., `backend-service`)                                                    |
| `JENKINS_API_TOKEN`          | *(unset)*                                     | Jenkins API token (`11` + 32 lowercase hex), provisioned out-of-band only in `/etc/git-repo-analyzer/jenkins-api-token.env` (`root:gitrepo 0640`); never in `backend.env`, Hiera or Git |
| `JENKINS_JOB_NAME`           | `git-repo-analyzer`                           | Parameterized Jenkins job name (production Hiera sets `git-repo-analyzer-analysis`)                             |
| `JENKINS_REQUEST_TIMEOUT_MS` | `5000`                                        | Timeout per Jenkins REST HTTP request (ms)                                                                      |

**Frontend (`frontend/.env.example`)**

| Variable              | Default     | Purpose                                                                                      |
| --------------------- | ----------- | -------------------------------------------------------------------------------------------- |
| `VITE_API_BASE_URL` | *(empty)* | Keep empty so requests use relative `/api/...` routes via Vite proxy (dev) or NGINX (prod) |

### 6. Jenkins Pipelines

- **Deployment pipeline (root [`Jenkinsfile`](Jenkinsfile), job `git-repo-analyzer`)** — "Build with Parameters":
  - `PUBLIC_ORIGIN` (required): current app-server public origin, e.g. `http://<app-server-public-ip>`; update it after every Terraform apply that changes the IP.
  - `EXPECTED_COMMIT` (optional): commit SHA validated by GitHub Actions; the build fails if HEAD differs.
  - `DEMO_INJECT_FAILURE`: `none` (default) or `verify` (controlled failure + verified rollback).
- **Analyzer pipeline ([`Jenkinsfile.analyzer`](Jenkinsfile.analyzer), job `git-repo-analyzer-analysis`)** — parameter `REPO_URL` (e.g. `https://github.com/octocat/Hello-World.git`). The backend dispatches real analyses to this separate job (app-server Hiera: `jenkins_mock_mode: false`, `jenkins_url: http://cicd-server:8080`, `jenkins_user: backend-service`); the deployment job is never triggered by user submissions. The Jenkins API token is provisioned out-of-band in `/etc/git-repo-analyzer/jenkins-api-token.env` (runbook 7.5.6), never in Git or Hiera. Enforced limits:
  - Anchored HTTPS `github.com` regex check
  - Pre-clone workspace free-space gate: $\ge 5\text{ GB}$
  - Shallow clone (`--depth 500`, `--no-recurse-submodules`, `-c core.hooksPath=/dev/null`, 5-minute timeout) and $\le 2\text{ GB}$ post-clone size ceiling
  - Container sandbox: `--rm`, `--user "$(id -u):$(id -g)"`, `--memory=768m`, `--cpus=1.5`, `--pids-limit=100`, 10-minute timeout, zero `/var/run/docker.sock`, zero Jenkins credentials or `GROQ_API_KEY`
  - Reports archived from `target-repo/reports/**/*`, followed by container/workspace cleanup
  - Request flow: the backend triggers `buildWithParameters` with the submitted URL, maps the returned queue item to its build number, polls that build, and downloads `metrics.json`, `summary.md` and both charts from that build's own artifact URLs (never `lastBuild`). Builds run one at a time (1 executor, `disableConcurrentBuilds()`).

---

## Release Packaging and Staging

Detailed guides live in [`project_docs/RELEASE_PACKAGING.md`](project_docs/RELEASE_PACKAGING.md) and [`project_docs/RELEASE_STAGING.md`](project_docs/RELEASE_STAGING.md).

### 1. Packaging (`scripts/package_release.sh`)

```bash
# Standard build and package
scripts/package_release.sh 1.0.0

# Explicit options or skip rebuild when dist/ is current
scripts/package_release.sh -v 1.0.0 -o ./dist-release
scripts/package_release.sh -v 1.0.0 --skip-build
```

**CLI Options:**

- `-v, --version <VERSION>`: Required release ID matching `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$` without `..`
- `-o, --output-dir <DIR>`: Destination directory (default: `<PROJECT_ROOT>/dist-release`, chmod `0700`)
- `-s, --skip-build`: Skip `npm run build` for backend and frontend
- `-h, --help`: Show usage

**Outputs (dual hardlinked archives + GNU coreutils SHA-256 sidecars):**

- `git-repo-analyzer-release-<VERSION>.tar.gz` & `.sha256`
- `<VERSION>.tar.gz` & `.sha256` (hardlinked regular file sharing the exact inode so Puppet `release_manager.py` rejects symlinks cleanly)

### 2. Transactional SSH Staging (`scripts/stage_release.sh`)

```bash
# Stage release archive over SSH stdin to app-server
scripts/stage_release.sh \
  --version 1.0.0 \
  --archive-dir ./dist-release \
  --host app-server \
  --user ubuntu \
  --identity ~/.ssh/git-repo-analyzer.pem \
  --ssh-config ./ansible/ssh.cfg \
  --remote-dir /var/cache/git-repo-analyzer/staging

# Overwrite an existing staged version (with backup/rollback protection)
scripts/stage_release.sh -v 1.0.0 --overwrite

# Recover an interrupted or TX_RECOVERY_REQUIRED transaction
scripts/stage_release.sh --recover --version 1.0.0 --tx-token <SESSION_TOKEN>
```

**CLI Options & Environment Overrides (`STAGE_*`):**

- `-v, --version <VERSION>` (`STAGE_ARCHIVE_DIR` for `-d, --archive-dir`)
- `-H, --host` (`STAGE_SSH_HOST`, default `app-server`)
- `-u, --user` (`STAGE_SSH_USER`, default `ubuntu`)
- `-p, --port` (`STAGE_SSH_PORT`, default `22`)
- `-i, --identity` (`STAGE_SSH_KEY`, auto-detects `~/.ssh/git-repo-analyzer.pem` if present)
- `-F, --ssh-config` (`STAGE_SSH_CONFIG`, auto-detects `./ssh.cfg` or `./ansible/ssh.cfg` if present)
- `-r, --remote-dir` (`STAGE_REMOTE_DIR`, default `/var/cache/git-repo-analyzer/staging`)
- `--overwrite`: Permit transactional replacement with backup & automatic rollback (cannot combine with `--recover`)
- `--recover` & `--tx-token <TOKEN>`: Explicit recovery mode authorized against `TX_ID` and `AUTH_TAG` (`SHA-256(version:tx_id:token)[:32]`)

**Engine Guarantees (`scripts/release-v67/`):**

- **No `scp` / No Remote Shell Interpolation**: Streams binary tarballs over SSH `stdin` while sending a Base64-encoded script and JSON argument list verified via SHA-256 digests (`exit 71` on mismatch) to `/usr/bin/python3`, which invokes `/bin/bash -c` via `os.execv`.
- **Kernel Locking & Link Protections**: Opens `.gra-tx-<VERSION>.flock` with `O_CREAT | O_RDWR | O_NOFOLLOW`, asserts `st_nlink == 1`, `st_uid == euid`, post-`flock` `lstat`/`fstat` inode parity, and non-blocking `LOCK_EX | LOCK_NB` (`exit 75` `MUTEX_BUSY` on contention).
- **Journals, Rollback & Recovery**: Tracks `manifest.env` (`SCHEMA_VERSION=1`), `tx_phase`, and `journal.ARCHIVE`/`journal.SIDECAR`; restores baseline backups non-destructively on post-upload or promotion errors, or enters `TX_RECOVERY_REQUIRED` preserving backup evidence until explicit `--recover --tx-token`.

---

## Infrastructure Provisioning

1. **Terraform (`terraform/`)** — Provisions the three EC2 instances (`puppet-server`, `app-server`, `cicd-server`), directional Security Groups, encrypted `gp3` volumes, and `ansible_inventory_template` output in `ap-south-1`. Remote state is configured on AWS S3 (`bucket = "git-repo-analyzer-terraform-state-2026"`, `key = "git-repo-analyzer/terraform.tfstate"`, `region = "ap-south-1"`, `encrypt = true`, `use_lockfile = true`).
2. **Ansible (`ansible/`)** — Day-0/1 push orchestration over SSH (`22`):
   - `ansible/scripts/sync_terraform_inventory.sh`: Atomically populates `ansible/inventory/hosts.ini` from Terraform outputs.
   - `ansible/scripts/verify_ssh_host_keys.sh`: Verifies EC2 host keys against EC2 serial console logs (`aws ec2 get-console-output`) into git-ignored `ansible/known_hosts` (`0600`).
   - `ansible/playbooks/site.yml`: Applies `common` (non-blocking POSIX `fcntl.lockf` APT wait, `/etc/hosts`, per-node swap), `puppet_server` (Puppet Server 8, `-Xms1g -Xmx1g`, CA init, `autosign = false`), `puppet_agent` (installed stopped/disabled), `docker` (EC2 3 Docker CE + log rotation), and `nginx` baseline (EC2 2).
   - `ansible/playbooks/enroll-puppet-agents.yml`: 9-step controlled enrollment allowlisting `app-server` and `cicd-server` for individual CA signing (`puppetserver ca sign --certname ...`), supervised first catalog run (`--detailed-exitcodes`), `puppet` daemon activation, and a final post-handover play (role `jenkins_ssh_trust`) that pins app-server's serial-console-verified host key for the Jenkins deployment pipeline (standalone re-runs: `ansible/playbooks/provision-jenkins-ssh-trust.yml`).
   - `ansible/playbooks/deploy-puppet-code.yml`: Delivers `puppet/` (manifests, modules, Hiera) to `/etc/puppet/code/environments/production` on the Puppet Server; run it from a committed revision whenever Puppet code changes.
3. **Puppet (`puppet/`)** — Day-2+ pull convergence (`runinterval = 30m` over mTLS TCP `8140`):
   - [`puppet/manifests/site.pp`](puppet/manifests/site.pp) classifies:
     - `puppet-server`: `common` $\rightarrow$ `nrpe::server`
     - `app-server`: `common` $\rightarrow$ `nrpe::client` $\rightarrow$ `nagios` $\rightarrow$ `application`
     - `cicd-server`: `common` $\rightarrow$ `nrpe::server` $\rightarrow$ `docker` $\rightarrow$ `jenkins`
   - `application` deploys Node.js 24 LTS, extracts/verifies staged releases (`release_manager.py`), manages `git-repo-analyzer-backend.service` (`gitrepo:gitrepo`), `/etc/git-repo-analyzer/backend.env` (`0640`) and the metadata of the out-of-band token file `/etc/git-repo-analyzer/jenkins-api-token.env` (`root:gitrepo 0640`; a preflight check blocks a Puppet-managed backend (re)start in live mode until it holds one valid token line), replaces the NGINX baseline with the production SPA + `/api/` proxy + `503 MAINTENANCE` gate, and runs loopback release parity verification (`health_check.py`).

---

## Testing

### Recently Verified Test Suites (Local & Simulated)

**Full regression (2026-12-01, single run): 693/693 checks passed across 29 suites, plus 9/9 Ansible playbook syntax checks** (backend and frontend, 10 Puppet, 9 Ansible and 8 CI/CD suites; 0 failed, 0 skipped). Selected suites:

| Suite / Command                                                        | Result                                 | Scope & Validation Boundary                                                                                                                                                                                                                        |
| ---------------------------------------------------------------------- | -------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `cicd/tests/test_package_release.sh`                                 | **10/10 PASS**                   | **Local real build**: CLI validation, Node.js 24 guard, real frontend/backend production build, hardlink + SHA-256 sidecar checks, archive isolation, direct Python validation via `release_manager.py`                                    |
| `cicd/tests/test_stage_release.sh`                                   | **22/22 PASS**                   | **Simulated / mocked SSH**: runs against a local `mktemp` sandbox with a mocked `ssh` stub (`eval`) and failing `scp` stub; validates CLI, stream truncation/corruption, lock anchors, `--overwrite` rollback, and `--recover`   |
| `scripts/release-v67/run_design_tests.sh`                            | **106/106 PASS**                 | **Simulated / mocked SSH & fault injection**: tests Base64/JSON argument serialization, `O_NOFOLLOW`/hardlink rejection, `write_state_atomic` exit codes `1`/`2`, failure hooks, `TX_RECOVERY_REQUIRED`, and `AUTH_TAG` recovery |
| `cicd/tests/test_docker_ci_workflow.sh`                              | **8/8 PASS**                     | **Local static/semantic check**: PyYAML inspection of `.github/workflows/docker-ci.yml` verifying triggers, `fetch-depth: 0`, validation-before-push ordering, and runtime-only `GROQ_API_KEY`                                         |
| `npm --prefix backend test`                                          | **27/27 PASS**                   | **Local unit + loopback simulator**: Express endpoints, URL/SSRF guards, `FileAnalysisStore` recovery, `ArtifactIngestor`, and `LiveJenkinsClient` against a stateful loopback HTTP simulator                                          |
| `npm --prefix frontend test`                                         | **14/14 PASS**                   | **Local unit/DOM (Vitest + jsdom)**: submission validation, adaptive polling, markdown rendering, and workflow states                                                                                                                        |
| `ansible/tests/test_sync_inventory.sh` & `test_verify_ssh_keys.sh` | **5/5 PASS**, **8/8 PASS**        | **Local fixture/mocked CLI**: inventory parsing and EC2 serial console fingerprint comparison logic (Test 8 uses a stub `terraform`; no live AWS calls) |
| `cicd/tests/test_jenkinsfile_compile.sh`                             | **3/3 PASS**                     | **Local Groovy compile** of `Jenkinsfile` and `Jenkinsfile.analyzer` with the `groovy-all` bundled in `jenkins.war` |
| `cicd/tests/test_request_puppet_convergence.sh`                      | **21/21 PASS**                   | **Fake SSH**: `sudo -n`, `--detailed-exitcodes` mapping, lock-contention retry bounds, remote timeout, no lockfile deletion/agent restart |
| `cicd/tests/test_deploy_release.sh`                                  | **53/53 PASS**                   | **Fake SSH/agent + local HTTP**: release pin (incl. public-origin validation), pin-before-convergence ordering, identity verification, deterministic rollback |
| `puppet/tests/test_release_pin_fact.sh`                              | **44/44 PASS**                   | **Real Puppet apply (sandbox)**: fact -> Hiera -> activation, fail-closed facts, checksum enforcement, rollback, live pre-C3 transition and build #10 reproduction |
| `ansible/tests/test_jenkins_ssh_trust_role.sh`                       | **27/27 PASS**                   | **Real Ansible apply (local sandbox)**: pinned host-key provisioning, idempotency, drift correction, fail-safe refusals |
| `puppet/tests/test_phase5b_application.sh` / `test_phase5b_release.sh` | **27/27**, **36/36 PASS**      | **Real Puppet + NGINX + Node 24 sandbox**: release lifecycle, maintenance gating, auto-revert, DATA_DIR persistence, live Jenkins token-file gate (Test 27) |
| `puppet/tests/test_nagios_module.sh` / `test_nrpe_module.sh` / `test_phase5a_convergence.sh` | **26/26**, **21/21**, **8/8 PASS** | **Local catalog/template checks** for the monitoring configuration |
| `puppet/tests/test_puppet_architecture.sh`                           | **15/15 PASS**                   | **Local Puppet parser/syntax**: node layout, Hiera bindings, and Ansible playbook syntax checks                                                                                                                                              |
| `terraform -chdir=terraform fmt -check && validate`                  | **PASS**                         | **Local HCL syntax & module validation** (does not contact AWS or provision resources)                                                                                                                                                       |

### Additional Local Regression Suites Recorded in `project_docs/`

- [`project_docs/PROJECT_STATUS.md`](project_docs/PROJECT_STATUS.md) and [`project_docs/WORK_LOG.md`](project_docs/WORK_LOG.md) additionally record passing local fixture/container runs for `cicd/tests/test_checkpoint_7_1.sh` (25/25), `cicd/tests/test_checkpoint_7_4.sh` (13/13), `puppet/tests/test_jenkins_module.sh` (23/23), Phase 4 Ansible role/enrollment suites (208/208), Phase 5A Puppet suites (83/83), and Phase 5B Puppet application/release suites (62/62).

### Validation Boundary Summary

- **Local Automated Coverage**: Packaging, backend API, frontend SPA, Puppet syntax/catalog compilation, Terraform validation, and container analyzer execution have been verified locally.
- **Simulated SSH Tests**: `test_stage_release.sh` and `run_design_tests.sh` use a mocked `ssh` binary in local temporary directories; they verify engine state machines and failure-injection paths, not real TCP/SSH transport.
- **Live SSH and Deployment Validation**: Jenkins staged releases to app-server over SSH with strict host-key checking against the pinned `gra_known_hosts`, and the end-to-end deployment plus controlled rollback were executed on the live 3-EC2 fleet (see Deployment Status). Mid-transfer network interruption over real TCP has not been tested.

---

## Deployment Status and Limitations

### Current Verified State

- **Live 3-EC2 fleet (`ap-south-1`)**: `puppet-server` (`t3.small`), `app-server` (`t3.micro`) and `cicd-server` (`t3.small`) are running with the security-group boundaries above. Puppet agents on app-server and cicd-server converge against the Puppet Server (CA-signed, `autosign = false`). Puppet code from commit `4a3beb8` plus the Jenkins plugin pins (committed as `8cc79ad`) was delivered and converged on 2026-12-01 (monitoring fixes, live analyzer configuration, `matrix-auth`).
- **End-to-end deployment demonstrated (2026-11-30)**: Jenkins build **#11** checked out `1a5e0ce` from GitHub, built and tested on Node 24, packaged and staged release `b11-1a5e0cea219a`, pinned it through the Facter fact, and Puppet activated it on the systemd backend. Public `/` returned HTTP 200, `/api/health` returned `UP` with `releaseId` `b11-1a5e0cea219a`, and the frontend `app-release-id` matched.
- **Controlled failure and rollback demonstrated**: Jenkins build **#12** deployed `b12-1a5e0cea219a`, then failed deliberately (`DEMO_INJECT_FAILURE=verify`). The pipeline re-pinned and verified `b11-1a5e0cea219a`. Afterwards the public frontend and API served `b11-1a5e0cea219a` again, maintenance mode was inactive, and `release-state.json` recorded `currentKnownGood = b11-1a5e0cea219a`, `previousKnownGood = b12-1a5e0cea219a`.
- **Real repository analysis live (2026-12-01)**: the backend runs with `JENKINS_MOCK_MODE=false` against the analyzer job. Analyses submitted through the public app completed with metrics, Markdown report and both charts for `Aditya2274/Anomaly-Detection-and-Security-Enhancement-in-Wireless-Sensor-Networks-WSNs-` (build #2), `expressjs/cors` (build #3) and `Aditya2274/AlgoVault-API` (build #9); results were cross-checked against each repository's Git history. A nonexistent repository fails cleanly (build #5, analysis `FAILED`).
- **Docker Hub Image (`adityaashok2274/git-repo-analyzer`)**: `latest` and `1.0.51` (`sha256:812b5d32cbb03194dc8bdb0a6ab269e2e07d040150e7136dcc461f02682b2fa6`) were published by Docker CI/CD run #51 for commit `0b17ab9` (directory-symlink fix in `ai/metrics.js`).

| Tier | Status |
| ---- | ------ |
| **Deployed and verified live** | 3-EC2 fleet, Puppet Server + agents, Jenkins deployment pipeline (builds #11 success, #12 verified rollback), systemd backend + Puppet-activated frontend behind NGINX, public HTTP endpoint, release-pin fact, NRPE on puppet-server and cicd-server reachable from Nagios (`check_nrpe`), Jenkins project-matrix authorization, live analyzer job `git-repo-analyzer-analysis` with real analyses through the public app |
| **Configured, live verification pending** | Nagios web UI login (the Puppet fix is converged and the UI now demands HTTP Basic Auth, but `/etc/nagios4/htpasswd.users` has not been provisioned); the new monitoring checks' live status in Nagios; `>= 300 MB MemAvailable` telemetry acceptance |

### Known Limitations

- **Controlled Release Maintenance Window**: Puppet release activation on EC2 2 uses a brief `503 MAINTENANCE` window (`maintenance.flag`) while swapping `/opt/git-repo-analyzer/current`, restarting the backend service, and verifying release ID parity on `127.0.0.1:8081` (zero-downtime blue/green is not claimed).
- **Disk Exhaustion Residual Risk on EC2 3**: `Jenkinsfile.analyzer` checks for 5 GB free space before cloning and deletes cloned repositories exceeding 2 GB, but does not impose a hard OS-level filesystem quota.
- **Single-Node Monitoring Scope**: Nagios Core runs on EC2 2 (`app-server`); if EC2 2 goes down, the Nagios dashboard becomes unavailable alongside the web app.
- **Nagios Web UI Login Not Yet Provisioned**: the Puppet `nagios::web` fix is converged (packaged IP-based CGI config disabled, `mod_cgi` enabled; the UI returns HTTP 401 without credentials), but `/etc/nagios4/htpasswd.users` must still be created out-of-band before anyone can log in.
- **Analyzer Failures Can Look Like Polling Errors**: `analyze2.sh` exits `0` in non-interactive mode even if a Node.js step fails, so Jenkins marks the build SUCCESS with missing artifacts and the backend reports `PIPELINE_POLL_FAILED`. The known trigger (tracked symlinks to directories, e.g. `Aditya2274/AlgoVault-API`) is fixed in `ai/metrics.js` (`0b17ab9`).
- **Supported Repositories**: only public `https://github.com/<owner>/<repo>` URLs (no SSH URLs, other hosts or private repositories). Churn/hotspot metrics use a 30-day window, so repositories without recent commits report zero churn and no hotspots.
- **Live Configuration Not Yet Captured as Code**: the Jenkins authorization matrix, the `backend-service` account, the `git-repo-analyzer-analysis` job and the Jenkins root URL were configured on the live controller (2026-12-01; backup in `/root/jenkins-auth-backup-*` on cicd-server) and are not yet reproduced by Puppet. Several operator SSH ingress rules (including temporary ones) were added outside Terraform; a Terraform apply would currently remove them and, because the AMI lookup has drifted, replace all three EC2 instances. Do not run `terraform apply` until this drift is reconciled.
- **Leftover Docker Artefacts on app-server**: Ubuntu `docker.io`/`containerd` (active, enabled, about 87 MB RSS), a running but unused frontend container (`127.0.0.1:8082`, restart `unless-stopped`), a never-started backend container, an empty volume, 291 MB of images and about 70 MB of image tarballs in `/opt/git-repo-analyzer-deploy` remain from an earlier Docker-mode attempt. They are outside Puppet/Ansible ownership, unused by the systemd deployment (ADR 013), and removal requires operator approval.

---

## Security

- **Runtime-Only `GROQ_API_KEY` & Secret-Free Images**: `Dockerfile` and `.github/workflows/docker-ci.yml` never pass build args or bake secrets into image layers. In EC2 Jenkins analyzer runs (`Jenkinsfile.analyzer`), `GROQ_API_KEY` is omitted entirely, relying on the static Markdown fallback.
- **Out-of-Band Secret Boundaries**: Puppet manifests, Hiera, and Git contain zero passwords or tokens. The backend Jenkins API token lives exclusively in `/etc/git-repo-analyzer/jenkins-api-token.env` (`root:gitrepo`, `0640`, Puppet manages metadata only with `replace => false`; Puppet-rendered `backend.env` never contains it), and Nagios HTTP Basic Auth hashes live in `/etc/nagios4/htpasswd.users` (`root:www-data`, `0640`, Puppet `replace => false`).
- **SSH Host-Key Verification**: `ansible/scripts/verify_ssh_host_keys.sh` validates host keys against EC2 serial console fingerprints into `ansible/known_hosts` (`0600`), while `staging_tx.sh` and `ansible/ssh.cfg` enforce `BatchMode=yes` and `StrictHostKeyChecking=yes` with `~/.ssh/git-repo-analyzer.pem` (`0400`) stored outside the workspace.
- **Checksum & Staged Stream Integrity**: `package_release.sh`, `stage_release.sh`, `staging_tx.sh`, and Puppet's `release_manager.py` enforce `sha256sum -c --strict`, exact remote byte-count checks (`head -c`), and Hiera `application::expected_sha256` verification.
- **Transaction Directory Trust, Symlink & Hardlink Protections**:
  - `staging_tx.sh` transfers tarballs strictly over SSH `stdin` with Base64+SHA-256 verified Python bootstrap (zero `scp`, zero remote shell interpolation), checks parent directory ownership and non-group/world-writability (`(st_mode & 0o022) == 0`), rejects symlinks/hardlinks on `.gra-tx-<VERSION>.flock` (`O_NOFOLLOW`, `st_nlink == 1`, `lstat`/`fstat` inode match), and validates `TX_ID`/`AUTH_TAG` bindings.
  - `release_manager.py` verifies `O_NOFOLLOW` regular archives, rejects tar member traversal, chained symlinks, hardlinks, device/FIFO nodes, and prohibited files (`.env*`, `.git`, `src/`, `test/`).
- **Restricted AWS Security Groups & Internal Isolation**: Only EC2 2 exposes `80`/`443` publicly; SSH (`22`) is restricted to operator `/32`; Jenkins (`8080`), Puppet (`8140`), and NRPE (`5666`) accept ingress strictly from authorized peer security groups; Nagios Apache binds solely to `127.0.0.1:8080`.
- **Jenkins & Container Sandboxing**: `Jenkinsfile.analyzer` enforces anchored `github.com` HTTPS URLs, `-c core.hooksPath=/dev/null`, `--no-recurse-submodules`, non-root `--user`, `--memory=768m`, `--cpus=1.5`, `--pids-limit=100`, and zero `/var/run/docker.sock` mount. Controller initialization enforces `DefaultCrumbIssuer(true)`, `setAllowAnonymousRead(false)`, and `slaveAgentPort = -1`.
- **Least-Privilege Jenkins Service Account**: `backend-service` authenticates with an API token (`11` + 32 lowercase hex) and is limited by `ProjectMatrixAuthorizationStrategy` to Overall/Read plus Read/Build/Cancel on the analyzer job; it has no access to the deployment job, credentials or Jenkins administration. Its password is random and unused; the token was transferred directly into the token file without being displayed.
- **Backend Input/SSRF & Systemd Hardening**: `repoValidator.ts` + `ipGuard.ts` block non-HTTPS, credentials, custom ports, queries/fragments, non-`github.com` hosts, private/loopback/link-local/IMDS IPs, DNS rebinding, and cross-host redirects. The Express service runs as unprivileged `gitrepo:gitrepo` (`nologin`) under `systemd` hardening (`NoNewPrivileges=true`, `PrivateTmp=true`, `ProtectSystem=strict`, `ProtectHome=true`, `ReadWritePaths=/var/lib/git-repo-analyzer/data`).

---

## License

No `LICENSE` file is currently present in this repository. All rights are retained by the repository author unless an explicit license file is added.

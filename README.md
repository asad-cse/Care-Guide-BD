# devops-task: from source code to an observable production deployment

This repository takes a small Python (FastAPI) web service through containerization, CI/CD with security gates, AWS infrastructure as code, a Kubernetes deployment, a full metrics and logging stack, and host automation.

> **Status of evidence:** every output, screenshot and number in this README comes from a real run. The [evidence checklist](#evidence-checklist) at the end says which items were captured and where. The only items not run are those that need an AWS account (`terraform plan`/`apply` and the deploy jobs of the CD pipeline). Nothing in this README is invented output.

---

## Table of contents

1. [Repository layout](#1-repository-layout)
2. [Quick start (local)](#2-quick-start-local)
3. [Architecture](#3-architecture)
4. [Step 1: Application & containerization](#4-step-1-application--containerization)
5. [Step 2: CI/CD (GitHub Actions)](#5-step-2-cicd-github-actions)
6. [Step 3: Infrastructure as Code (Terraform)](#6-step-3-infrastructure-as-code-terraform)
7. [Step 4: Kubernetes](#7-step-4-kubernetes)
8. [Step 5: Observability stack](#8-step-5-observability-stack)
9. [Step 6: Linux automation (`system_health.sh`)](#9-step-6-linux-automation-system_healthsh)
10. [Design decisions](#10-design-decisions)
11. [Deployment & rollback strategy](#11-deployment--rollback-strategy)
12. [Security considerations](#12-security-considerations)
13. [AWS cost estimate](#13-aws-cost-estimate)
14. [What I would improve with more time](#14-what-i-would-improve-with-more-time)
15. [Use of AI tools](#15-use-of-ai-tools)

**Screenshots of every step:** [`docs/screenshots/`](docs/screenshots/README.md) (CI/CD runs, tests, containers, Kubernetes rollout, dashboards, alerting, logs, health script).

---

## 1. Repository layout

```text
.
├── app/                          FastAPI service (devops_task/) + pytest tests, requirements.txt (hash-locked)
├── Dockerfile, .dockerignore     multi-stage build -> slim Alpine runtime, no pip, non-root
├── docker-compose.yml            app (port 8080, healthcheck, restart policy, limits)
├── docker-compose.monitoring.yml Prometheus, Alertmanager, Loki, Alloy, Node Exporter, cAdvisor, Grafana
├── monitoring/                   all observability config, provisioned as code
│   ├── prometheus/               prometheus.yml + rules/alerts.yml
│   ├── alertmanager/             Slack routing (bonus)
│   ├── loki/                     loki-config.yml (7d retention)
│   ├── alloy/                    config.alloy (Docker discovery, JSON parsing)
│   └── grafana/                  provisioning/ (datasources, dashboard provider) + dashboards/*.json
├── .github/workflows/            ci.yml (PR gates), cd.yml (release), deploy.yml (SSM deploy/rollback)
├── terraform/
│   ├── bootstrap/                one-time: S3 state bucket, ECR repo, GitHub OIDC role
│   ├── *.tf                      per-environment EC2 stack (staging / production)
│   ├── env/                      <env>.tfvars + <env>.s3.tfbackend
│   └── templates/user_data.sh.tftpl
├── k8s/                          Kustomize manifests + k3d cluster config
├── deploy/
│   ├── ec2/deploy.sh             on-host deploy with smoke test + automatic rollback
│   └── systemd/                  service + timer (and cron alternative) for the health script
├── scripts/
│   ├── system_health.sh          Step 6 health check script
│   ├── k8s-demo.sh               rolling update + rollback demo (records evidence)
│   └── ci/ssm_deploy.sh          used by the deploy workflow
├── secrets/                      git-ignored secret files (only README + *.example committed)
├── Makefile                      `make help` lists every shortcut
└── VERSION                       MAJOR.MINOR of the release version
```

## 2. Quick start (local)

### Prerequisites

| Tool | Version used | Needed for |
|------|--------------|------------|
| Docker Engine / Docker Desktop with Compose v2 | Compose ≥ 2.24 | app + observability stack |
| Python | 3.13 (`brew install python@3.13` or `uv python install 3.13`) | running the unit tests outside Docker (`make venv`) |
| make | any | shortcuts (optional) |
| k3d + kubectl | k3d v5.9, kubectl ≥ 1.31 | Kubernetes part |
| Terraform + AWS CLI v2 | Terraform ≥ 1.10 | AWS part |

### Run the app and the full observability stack

```bash
git clone https://github.com/asad-cse/Care-Guide-BD.git
cd Care-Guide-BD
make init          # creates .env, secrets/slack_webhook_url, k8s/secret.env from the *.example files
# edit .env and set GRAFANA_ADMIN_PASSWORD
docker compose up -d --build
docker compose ps  # every service should be "running"/"healthy" after ~30s
```

`.env` sets `COMPOSE_FILE=docker-compose.yml:docker-compose.monitoring.yml`, so a plain `docker compose up` starts **both** files.
To run only the app: `docker compose -f docker-compose.yml up -d --build`.

| What | URL | Notes |
|------|-----|-------|
| App | http://localhost:8080/ | `/`, `/health`, `/metrics` |
| Grafana | http://localhost:3000/ | user/password from `.env`; bound to 127.0.0.1 only |
| Prometheus, Loki, Alloy, Alertmanager, Node Exporter, cAdvisor | none | internal Docker network only, reach them through Grafana |

```bash
curl -s localhost:8080/        # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0-local"}
curl -s localhost:8080/health  # {"status":"ok"}
curl -s localhost:8080/metrics | grep http_
make traffic                   # 300 OK + 60 x 500 + 20 x 404 requests to light up the dashboards
```

In Grafana: **Dashboards → DevOps Task** has three dashboards, *Application*, *Host* and *Containers*. The Application dashboard is also the home dashboard.

Stop everything with `docker compose down`, or `docker compose down -v` to also delete the data volumes.

### Run the tests

```bash
make venv                  # .venv with the hash-locked runtime deps + pytest/ruff
make test                  # = cd app && pytest --cov --cov-report=term-missing
make lint                  # ruff check + ruff format --check, hadolint, shellcheck
make run                   # run the app without Docker on :8080
```

Measured locally: **20 tests pass**, coverage **91 %** (statements + branches). CI fails below 70 %.

![pytest and ruff output](docs/screenshots/unit-tests.png)

---

## 3. Architecture

### 3.1 CI/CD → EC2

```mermaid
flowchart LR
    dev[Developer] -->|feature branch + PR| gh[(GitHub)]
    subgraph CI["CI: every pull request (ci.yml)"]
        t[ruff lint + format<br/>pytest<br/>coverage ≥ 70%]
        l[hadolint<br/>shellcheck]
        v[terraform validate<br/>kubeconform · promtool<br/>amtool · compose config]
        b[docker build] --> s[Trivy scan<br/>fail on CRITICAL] --> st[container smoke test]
        t & l & v --> b
    end
    gh --> CI
    gh -->|merge to main| CD
    subgraph CD["CD: push to main (cd.yml)"]
        c2[same CI gates] --> ver[version = MAJOR.MINOR.run#]
        ver --> bp[buildx linux/amd64 + arm64<br/>GHA layer cache<br/>SBOM + provenance]
        bp --> ecr[(Amazon ECR<br/>immutable tags<br/>1.0.42 · sha-abc1234 · full SHA)]
        ecr --> sc[Trivy scan pushed digest<br/>Cosign keyless sign]
    end
    sc --> ds[deploy staging]
    ds -->|manual approval<br/>GitHub Environment| dp[deploy production]
    subgraph AWS
        oidc[GitHub OIDC → IAM role<br/>short-lived credentials]
        ssm[SSM Run Command<br/>document devops-task-deploy-env]
        ec2[EC2 AL2023<br/>Docker · deploy.sh]
        cw[(CloudWatch Logs<br/>retention 7/30 d)]
    end
    ds & dp --> oidc --> ssm --> ec2
    ec2 -->|pull with instance role| ecr
    ec2 -->|awslogs driver| cw
    ec2 -->|/health + version check<br/>auto-rollback on failure| ds
```

### 3.2 Kubernetes deployment flow (local k3d)

```mermaid
flowchart LR
    img[docker build 1.0.0 / 1.1.0] -->|k3d image import| nodes
    kz[k8s/ kustomize<br/>+ secret.env → Secret] -->|kubectl apply -k| api[API server]
    subgraph k3d cluster [k3d: 1 server + 2 agents]
        api --> dep[Deployment<br/>RollingUpdate maxSurge 1 / maxUnavailable 0]
        dep --> rs[ReplicaSet] --> p1[Pod] & p2[Pod]
        hpa[HPA 2-5 pods @ 70% CPU] -.-> dep
        pdb[PDB minAvailable 1] -.-> p1 & p2
        svc[Service ClusterIP] --> p1 & p2
        tr[Traefik Ingress] --> svc
        nodes[(nodes)]
    end
    user[curl localhost:8081] --> lb[k3d load balancer :8081→80] --> tr
```

### 3.3 Observability: how metrics and logs reach Grafana

```mermaid
flowchart LR
    subgraph host [Docker host]
        app[app :8080<br/>/metrics · JSON logs → stdout]
        ne[Node Exporter<br/>/proc /sys /]
        ca[cAdvisor<br/>cgroups, Docker state]
        dk[(Docker engine<br/>container logs)]
    end
    subgraph mon [internal network 'monitoring']
        prom[Prometheus<br/>15d / 5GB retention<br/>alert rules]
        am[Alertmanager]
        alloy[Grafana Alloy<br/>docker discovery<br/>JSON parsing]
        loki[Loki<br/>7d retention]
    end
    graf[Grafana :3000<br/>provisioned datasources + dashboards]
    app -->|scrape 15s| prom
    ne -->|scrape| prom
    ca -->|scrape| prom
    dk -->|docker.sock| alloy -->|push| loki
    prom -->|alerts| am -->|Slack webhook| slack((Slack))
    prom --> graf
    loki --> graf
    am --> graf
    you((you)) -->|127.0.0.1:3000| graf
```

---

## 4. Step 1: Application & containerization

### Endpoints

| Method & path | Response |
|---------------|----------|
| `GET /` | `{"message":"Hello from DevOps Task!","status":"running","version":"<version>"}`. The version is baked into the image at build time (`VERSION` build arg → `devops_task/_version.py`), so it cannot drift from the image tag |
| `GET /health` | `200 {"status":"ok"}`, or `503 {"status":"shutting_down"}` while draining after SIGTERM. Used for liveness **and** readiness |
| `GET /metrics` | Prometheus exposition format |
| `GET /simulate/error` | Always `500`. Exists **only** when `ENABLE_ERROR_SIMULATION=true` (on locally, off in k8s/EC2), to demo the error panels and alerts |

### Metrics

| Metric | Type | Labels |
|--------|------|--------|
| `http_requests_total` | counter | `method`, `path`, `status` |
| `http_request_errors_total` | counter (5xx only) | `method`, `path`, `status` |
| `http_request_duration_seconds` | histogram (5 ms … 5 s buckets) | `method`, `path` |
| `http_requests_in_flight` | gauge | none |
| `app_build_info` | gauge = 1 | `version`, `env` |
| `process_*`, `python_*` | process / interpreter / GC collectors | none |

`path` is the **matched route template** (`/`, `/health`, ...; read from FastAPI's matched route in the ASGI scope), never the raw URL. Unknown URLs are recorded as `unmatched`, so a vulnerability scanner hitting random URLs cannot blow up the number of time series. `/health` and `/metrics` traffic is excluded from the `http_*` metrics because probes and scrapes would otherwise dominate request rate and dilute the error ratio. The `*_created` series of `prometheus_client` are disabled to halve the series count.

### Configuration (environment variables only)

| Variable | Default | Purpose |
|----------|---------|---------|
| `PORT` | `8080` | listen port |
| `LOG_LEVEL` | `info` | `debug` / `info` / `warn` / `error` |
| `APP_ENV` | `development` | environment name, added to every log line and to `app_build_info` |
| `SHUTDOWN_TIMEOUT` | `15s` | max time to finish in-flight requests (`15`, `15s`, `500ms`, `1m` accepted) |
| `SHUTDOWN_DRAIN_DELAY` | `0s` | time `/health` returns 503 before the listener closes (5 s in k8s) |
| `ENABLE_ERROR_SIMULATION` | `false` | enables `/simulate/error` |
| `APP_API_KEY` | empty | example secret (from a k8s Secret); never logged, only "configured: true/false" |

Invalid values (for example `PORT=abc` or `LOG_LEVEL=verbose`) stop the process at startup with a clear error instead of silently falling back to a default.

### Structured logs

Every line on stdout is JSON, produced by a small standard-library `logging.Formatter` (no extra dependency). uvicorn's own startup/shutdown messages use the same formatter; its plain-text access log is turned off because the app's middleware writes a richer one:

```json
{"time":"2026-12-14T05:14:43.496636+00:00","level":"info","msg":"request completed","service":"devops-task","env":"local","version":"1.0.0-local","logger":"devops_task","request_id":"fe5af3b248456a75","method":"GET","path":"/","route":"/","status":200,"duration_ms":4.305,"bytes":72,"remote_addr":"172.18.0.1:51234","user_agent":"curl/8.7.1"}
```

The level follows the status code: 5xx is `error`, 4xx is `warn`, everything else is `info`. Probe and scrape requests are logged at `debug`. An incoming `X-Request-ID` header is reused, otherwise one is generated, and it is returned in the response. Unhandled exceptions are caught by the middleware, logged with the traceback, counted as 5xx and answered with a JSON 500, so one bad request never takes the worker down.

### Graceful shutdown

The app runs on **uvicorn** (one worker per container; scale with replicas, not processes). A small `uvicorn.Server` subclass (`devops_task/server.py`) changes what happens on `SIGTERM`/`SIGINT`: (1) `/health` switches to 503 so load balancers and Kubernetes stop routing to it, (2) it waits `SHUTDOWN_DRAIN_DELAY` while still serving, then (3) uvicorn stops accepting connections and waits for in-flight requests (bounded by `SHUTDOWN_TIMEOUT`). A second signal skips the wait.

One detail: after a graceful stop uvicorn re-raises the signal for the *previous* handler. With Python's default handler that would kill the process with exit code 143. `main()` installs handlers that simply return, so a graceful shutdown ends with **exit code 0**. Tests cover the drain (`test_graceful_shutdown_drains_then_stops`) and the real process exit code (`test_process_exits_zero_on_sigterm`), and CI checks that `docker stop` gives exit code 0.

### Dockerfile

| Requirement | How |
|-------------|-----|
| Multi-stage, minimal final image | `python:3.13.18-alpine3.25` for both stages. The build stage creates a venv **without pip** and installs the dependencies; the runtime stage gets only `/opt/venv` + `/opt/app`, and **pip itself is uninstalled** |
| Pinned base image | version tag **and** `@sha256` digest; Dependabot proposes digest bumps. Python dependencies are pinned **with hashes** (`pip --require-hashes --no-deps --only-binary=:all:`) |
| Non-root | dedicated `app` user/group with fixed UID/GID `65532`, `USER 65532:65532` (numeric, so Kubernetes `runAsNonRoot` can verify it) |
| HEALTHCHECK | `CMD ["python","-m","devops_task.healthcheck"]`: standard-library `urllib`, no curl/wget needed |
| OCI labels | `org.opencontainers.image.{title,description,version,revision,created,base.name}` |
| `.dockerignore` | allow-list: only `app/requirements.txt` and `app/devops_task/` enter the build context (no tests, no secrets, no git history) |
| Layer efficiency | `requirements.txt` copied and installed before the source → the dependency layer is cached until the lock file changes; BuildKit cache mount for pip; bytecode pre-compiled (`compileall`) so the read-only filesystem never needs `.pyc` writes |
| Multi-arch | only binary wheels (`--only-binary=:all:`): pydantic-core etc. ship musllinux wheels for amd64 and arm64, so nothing is compiled, even under QEMU |

**Final image size: 67.8 MB uncompressed** (`docker images`, linux/amd64), **~24 MB compressed**, which is what a registry stores and a node pulls (`docker save | gzip`). The CI job prints both in its step summary. It measures the unpacked size with `du` inside the image (~70 MB, because `du` counts whole disk blocks) and the compressed size with `docker save | gzip`. Layers: Alpine + CPython runtime ~46 MB, the dependency venv 17.8 MB, the app code 47 kB. The dependencies are installed as wheels into a pip-less venv.

![App endpoints, metrics and JSON logs](docs/screenshots/app-endpoints.png)

### docker-compose.yml

Port `8080:8080`, `healthcheck` (same built-in command), `restart: unless-stopped`, CPU/memory `limits` and `reservations`, `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges`, log rotation (`max-size 10m × 3`), `stop_grace_period: 30s` (longer than drain + shutdown timeout).

![docker compose ps and image size](docs/screenshots/docker-compose-ps.png)

---

## 5. Step 2: CI/CD (GitHub Actions)

| Workflow | Trigger | What it does |
|----------|---------|--------------|
| [`ci.yml`](.github/workflows/ci.yml) | every PR to `main` (and reused by CD) | **python-test**: install runtime deps with `--require-hashes`, `ruff check` (incl. bandit security rules) + `ruff format --check`, `pytest` with coverage (summary in the job summary, XML/HTML/JUnit artifacts), fails below 70 %. **lint-dockerfile**: hadolint. **lint-shell**: shellcheck on every `*.sh`. **validate-iac**: `terraform fmt`/`validate` for both stacks, kubeconform on the rendered kustomize output, `promtool check config` (includes rules), `amtool check-config`, dashboards are valid JSON, `docker compose config`. **build-and-scan**: build the image, report its size, **Trivy fails the job on any CRITICAL vulnerability**, HIGH+CRITICAL SARIF uploaded to the Security tab, Trivy IaC misconfiguration report, then a container smoke test (`/`, `/health`, `/metrics`, runs as uid 65532, no pip in the image, `docker stop` exits 0) |
| [`cd.yml`](.github/workflows/cd.yml) | push to `main` | re-runs all CI gates → computes the version → **multi-arch build (`linux/amd64`, `linux/arm64`) with GitHub Actions layer cache** → push to **Amazon ECR** via **GitHub OIDC** → Trivy scan of the pushed digest → **Cosign keyless signature** → SBOM + SLSA provenance attestations → git tag `vX.Y.Z` → deploy to staging → deploy to production (manual approval) |
| [`deploy.yml`](.github/workflows/deploy.yml) | called by CD, or run manually | SSM deploy of a given tag to one environment, external smoke test, automatic rollback. Manual run supports `action: rollback` |

### Tagging strategy

* Version = `MAJOR.MINOR` from the [`VERSION`](VERSION) file + `.PATCH` = GitHub run number, for example `1.0.42`. It always increases and is unique without anyone remembering to bump it. Bumping `VERSION` (for example to `1.1`) is a deliberate, reviewed change.
* Every image is pushed as `1.0.42`, `<full git SHA>` and `sha-<short SHA>`. **There is no `latest` tag.** ECR tags are **immutable**, so a tag can never be moved to another image, and a rollback to `1.0.41` gets exactly what was tested.
* The commit is tagged `v1.0.42` in git.

### Deploy to EC2 with automatic rollback

1. The job assumes the AWS role through OIDC (no stored keys) and finds the running instance tagged `Project=devops-task, Environment=<env>`.
2. It runs the SSM document `devops-task-deploy-<env>` (`Action=deploy`, `ImageTag=1.0.42`). The document only accepts these two validated parameters, so CI **cannot run arbitrary shell commands** on the server.
3. On the instance, [`deploy.sh`](deploy/ec2/deploy.sh) pulls the image, replaces the container, then smoke-tests `/health` **and** that `/` reports the expected version for up to 60 s. On failure it immediately restarts the previous tag and exits non-zero.
4. Back in the pipeline, [`ssm_deploy.sh`](scripts/ci/ssm_deploy.sh) prints the on-host output and smoke-tests the **public** endpoint. If that fails, it sends the `rollback` action and fails the job.

### Required GitHub configuration (no secrets needed)

Because AWS access uses OIDC, **the repository has no AWS secrets at all**. Configure:

| Kind | Name | Value | Where |
|------|------|-------|-------|
| Variable | `AWS_REGION` | `ap-south-1` | Settings → Secrets and variables → Actions → Variables |
| Variable | `AWS_ROLE_ARN` | output `github_actions_role_arn` of `terraform/bootstrap` | same |
| Variable | `ECR_REPOSITORY` | `devops-task` | same |
| Variable | `ENABLE_PRODUCTION_DEPLOY` | `true` to enable the production job | same (optional) |
| Environment | `staging` | none | Settings → Environments |
| Environment | `production` | add **Required reviewers** (manual approval gate) and restrict to branch `main` | Settings → Environments |
| Built-in | `GITHUB_TOKEN` | automatic. Used to push the git tag (`contents: write`) | none |

Until `AWS_ROLE_ARN` is set, the CD workflow on `main` still runs every CI gate but **skips** the build-push and deploy jobs (`if: vars.AWS_ROLE_ARN != ''`), so a fresh fork stays green instead of failing on missing credentials.

The IAM role's trust policy only accepts tokens whose `sub` is `repo:<owner>/<repo>:ref:refs/heads/main` or `...:environment:staging|production`. A fork or another branch cannot assume it.

Optional hardening: protect `main` (require PR + passing `CI` checks), and enable Dependabot alerts and secret scanning.

**Evidence:**

* The CI run on a pull request ([PR #2](https://github.com/asad-cse/Care-Guide-BD/pull/2), [run](https://github.com/asad-cse/Care-Guide-BD/actions/runs/49251928871)) passed all gates: tests and coverage, hadolint, shellcheck, IaC validation, image build, the Trivy scan and the container smoke test.
* The CD run on `main` ([run](https://github.com/asad-cse/Care-Guide-BD/actions/runs/49235976057)) re-ran the same gates and computed the version. Build-push and deploy were **skipped** because no AWS account is connected (`AWS_ROLE_ARN` unset), so no image was published or deployed.

![CI on a pull request](docs/screenshots/github-ci-pr.png)
![CD on main](docs/screenshots/github-cd-main.png)

---

## 6. Step 3: Infrastructure as Code (Terraform)

Two stacks:

| Stack | Path | State | Creates |
|-------|------|-------|---------|
| **bootstrap** (once per account) | [`terraform/bootstrap`](terraform/bootstrap) | local (it creates the bucket) | S3 state bucket (versioned, encrypted, public access blocked, TLS-only policy), ECR repository (immutable tags, scan on push, lifecycle policy), GitHub OIDC provider, CI/CD IAM role |
| **environment** (staging / production) | [`terraform/`](terraform) | **S3 remote state with S3-native locking (`use_lockfile = true`)**, one key per environment | security group, IAM role + instance profile, CloudWatch log group, EC2 instance with user data, SSM deploy document |

### What the environment stack builds

* **EC2** (Amazon Linux 2023, `t3.micro` staging / `t3.small` production) in the **default VPC**. IMDSv2 required with hop limit 1 (containers cannot read instance credentials), encrypted gp3 root volume, `standard` CPU credits (no surprise burst charges).
* **Security group**: inbound **only the app port (80)** from `allowed_http_cidrs`. **No SSH port**: shell access is `aws ssm start-session`. Outbound: only 443, which covers ECR, SSM, CloudWatch and the package repos.
* **IAM instance profile** (least privilege): `AmazonSSMManagedInstanceCore` for the SSM agent, ECR pull on **this repository only**, `logs:CreateLogStream/PutLogEvents` on **this log group only**. No static keys anywhere: Docker uses `amazon-ecr-credential-helper` with the instance role.
* **User data** ([template](terraform/templates/user_data.sh.tftpl)) installs Docker and the ECR credential helper, writes `/etc/devops-task/*.conf`, installs `deploy.sh` and starts the initial image.
* **CloudWatch Logs**: the container uses the `awslogs` log driver → `/devops-task/<env>/app`, retention **7 days (staging) / 30 days (production)**.
* **SSM document** `devops-task-deploy-<env>`, the only thing CI may run.
* **Variables** make the same code serve both environments: `env/staging.tfvars` and `env/production.tfvars` set instance size, disk, log retention, log level, monitoring and allowed CIDRs. Separate backend files give separate state.

### Run it

```bash
# 0. AWS credentials for an admin/bootstrap user in your shell (aws configure / SSO)

# 1. Bootstrap (once)
cd terraform/bootstrap
cp terraform.tfvars.example terraform.tfvars      # set github_repository = "asad-cse/Care-Guide-BD"
terraform init && terraform apply
terraform output                                   # state_bucket, ecr_repository_url, github_actions_role_arn

# 2. Put the bucket name into terraform/env/staging.s3.tfbackend (and production)
#    and set the GitHub variables from section 5.

# 3. Push a first image (or let the CD workflow do it), then create the environment
cd ..
terraform init -backend-config=env/staging.s3.tfbackend
terraform plan  -var-file=env/staging.tfvars -out=staging.tfplan
terraform apply staging.tfplan
terraform output app_url

# 4. Clean up after testing
terraform destroy -var-file=env/staging.tfvars
cd bootstrap && terraform destroy   # bucket has prevent_destroy; empty and remove it manually if you really want to
```

Or use `make tf-plan TF_ENV=staging` and `make tf-apply TF_ENV=staging`.

**Evidence:** [`docs/evidence/terraform-validate.log`](docs/evidence/terraform-validate.log) contains `terraform init -backend=false`, `fmt -check` and `validate` for both stacks (all pass). `terraform plan` and `apply` were **not** run for this submission: both need AWS credentials, because even `plan` reads the live account. With an account configured, the commands above produce them; save the output to `docs/evidence/` and destroy the resources afterwards.

![terraform validate](docs/screenshots/terraform-validate.png)

---

## 7. Step 4: Kubernetes

Local cluster: **k3d** (k3s in Docker). It ships the **Traefik** ingress controller, **metrics-server** (needed by the HPA) and a NetworkPolicy controller, so nothing extra has to be installed.

| File | Content |
|------|---------|
| [`namespace.yaml`](k8s/namespace.yaml) | namespace with the **restricted Pod Security Standard** enforced |
| [`deployment.yaml`](k8s/deployment.yaml) | 2 replicas, `RollingUpdate` (`maxSurge: 1`, `maxUnavailable: 0`), `minReadySeconds: 5`, startup + readiness + liveness probes on `/health`, requests 50m/64Mi, limits 250m/192Mi (an idle uvicorn worker uses ~45–55 MiB), pod and container `securityContext` (non-root 65532, **read-only root FS**, no privilege escalation, all capabilities dropped, seccomp `RuntimeDefault`), topology spread across nodes, `/tmp` emptyDir |
| [`service.yaml`](k8s/service.yaml) / [`ingress.yaml`](k8s/ingress.yaml) | ClusterIP + Traefik ingress (port-forward alternative documented in the file) |
| [`configmap.yaml`](k8s/configmap.yaml) | `PORT`, `APP_ENV`, `LOG_LEVEL`, `SHUTDOWN_DRAIN_DELAY=5s` ... |
| `secret.env` → **Secret** | generated by Kustomize `secretGenerator` from the **git-ignored** `k8s/secret.env` ([template](k8s/secret.env.example)); the content hash in the name triggers a rollout when a secret changes |
| [`hpa.yaml`](k8s/hpa.yaml) | `autoscaling/v2`, 2–5 replicas at 70 % CPU, scale-down stabilisation 5 min |
| [`pdb.yaml`](k8s/pdb.yaml) | `minAvailable: 1` during node drains |
| [`networkpolicy.yaml`](k8s/networkpolicy.yaml) | default deny; allow :8080 only from the ingress controller (kube-system) and a future `monitoring` namespace |
| [`serviceaccount.yaml`](k8s/serviceaccount.yaml) | dedicated SA, token not mounted |

Probe design: **readiness** fails fast (2 × 5 s) to take a pod out of rotation quickly. **Liveness** is more tolerant (3 × 10 s), so a pod that is draining for 5 s is never restarted by mistake. **Startup** allows 30 s for the first start.

### Run it

```bash
k3d cluster create --config k8s/k3d-cluster.yaml --wait
docker build --build-arg VERSION=1.0.0 -t devops-task:1.0.0 .
k3d image import -c devops-task devops-task:1.0.0
cp k8s/secret.env.example k8s/secret.env          # put real values here; never commit it
kubectl apply -k k8s/
kubectl -n devops-task rollout status deploy/devops-task
curl -s localhost:8081/                            # through k3d LB → Traefik → Service → Pods
# alternative without ingress:
kubectl -n devops-task port-forward svc/devops-task 8081:80
```

### Zero-downtime rolling update and rollback

`make k8s-demo` (`scripts/k8s-demo.sh`) does all of this and records **every command with its real output** in `docs/evidence/k8s-rollout-demo.log`. While the rollout and the rollback run, a background loop sends a request every 100 ms and counts non-200 responses.

```bash
# update 1.0.0 -> 1.1.0
kubectl -n devops-task set image deployment/devops-task app=devops-task:1.1.0
kubectl -n devops-task annotate deployment/devops-task kubernetes.io/change-cause="update to 1.1.0" --overwrite
kubectl -n devops-task rollout status deployment/devops-task
curl -s localhost:8081/          # "version":"1.1.0"
kubectl -n devops-task rollout history deployment/devops-task

# roll back
kubectl -n devops-task rollout undo deployment/devops-task
kubectl -n devops-task rollout status deployment/devops-task
curl -s localhost:8081/          # "version":"1.0.0"
```

**Output** (real run on k3d v5.9.0 / k3s v1.35, 2026-12-14). Excerpt from [`docs/evidence/k8s-rollout-demo.log`](docs/evidence/k8s-rollout-demo.log): repeated `Waiting for ...` lines and the `annotate` commands are trimmed. A curl loop hit the Ingress every 100 ms during both the update and the rollback, and **no request failed**. The per-request status codes are in [`rollout-status-codes.txt`](docs/evidence/rollout-status-codes.txt) and [`rollback-status-codes.txt`](docs/evidence/rollback-status-codes.txt). After `rollout undo`, revision 1 becomes revision 3 and keeps its original change-cause, `deploy 1.0.0`.

```text
# 4. Zero-downtime rolling update 1.0.0 -> 1.1.0 (load loop running)

$ kubectl -n devops-task set image deployment/devops-task app=devops-task:1.1.0
deployment.apps/devops-task image updated


$ kubectl -n devops-task rollout status deployment/devops-task --timeout=180s
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out

# load test: 172 requests sent during the rollout, 0 non-200 responses

$ curl -s http://localhost:8081/
{"message":"Hello from DevOps Task!","status":"running","version":"1.1.0"}
$ kubectl -n devops-task rollout history deployment/devops-task
deployment.apps/devops-task 
REVISION  CHANGE-CAUSE
1         deploy 1.0.0
2         update to 1.1.0


# 5. Roll back to the previous revision with kubectl rollout undo (load loop running)

$ kubectl -n devops-task rollout undo deployment/devops-task
deployment.apps/devops-task rolled back

$ kubectl -n devops-task rollout status deployment/devops-task --timeout=180s
Waiting for deployment "devops-task" rollout to finish: 0 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out

# load test: 184 requests sent during the rollout, 0 non-200 responses

$ curl -s http://localhost:8081/
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
$ kubectl -n devops-task rollout history deployment/devops-task
deployment.apps/devops-task 
REVISION  CHANGE-CAUSE
2         update to 1.1.0
3         deploy 1.0.0
```

Why it is zero-downtime: `maxUnavailable: 0` means old pods are only removed once a new pod has been Ready for `minReadySeconds`. On SIGTERM the old pod reports 503 on `/health` and keeps serving for `SHUTDOWN_DRAIN_DELAY` (5 s) while kube-proxy and Traefik remove its endpoint, then finishes in-flight requests.

![k3d cluster state](docs/screenshots/k8s-cluster.png)
![Rolling update and rollback under load](docs/screenshots/k8s-rollout-rollback.png)

### How this would change for production on EKS

| Concern | Local (k3d) | EKS production |
|---------|-------------|----------------|
| Ingress | Traefik, HTTP | **AWS Load Balancer Controller** → ALB (IngressClass `alb`), TLS from **ACM**, WAF; or Gateway API |
| Secrets | `secretGenerator` from a git-ignored file | **External Secrets Operator** syncing from **AWS Secrets Manager / SSM Parameter Store**, KMS envelope encryption of etcd secrets |
| Pod IAM | none needed | **IRSA** or **EKS Pod Identity**: an IAM role per service account, no node-wide permissions |
| Node scaling | fixed 3 nodes | **Karpenter** (or Cluster Autoscaler) + managed node groups across 3 AZs; HPA for pods |
| Images | `k3d image import` | ECR with immutable tags; admission policy (Kyverno / Sigstore policy-controller) that only allows **signed** images from our ECR |
| Delivery | `kubectl apply -k` | GitOps (**Argo CD / Flux**) from the Kustomize overlays or a Helm chart; Argo Rollouts for canary |
| Observability | — | kube-prometheus-stack or Amazon Managed Prometheus/Grafana, Loki/CloudWatch for logs |
| Networking | kube-router policies | VPC CNI + network policy enforcement, private subnets, security groups for pods where needed |
| Availability | PDB, topology spread | same, plus spread across **zones** (`topology.kubernetes.io/zone`) |

---

## 8. Step 5: Observability stack

All six required components plus Alertmanager, defined in [`docker-compose.monitoring.yml`](docker-compose.monitoring.yml). **Every image is pinned to an exact version.**

| Component | Image | Role | Exposed to host? |
|-----------|-------|------|------------------|
| Prometheus | `prom/prometheus:v3.17.0` | scrapes app, Node Exporter, cAdvisor (+ the stack itself); evaluates rules. **Retention 15 days or 5 GB** (`--storage.tsdb.retention.time/size`) | no |
| Alertmanager | `prom/alertmanager:v0.35.1` | routes alerts to Slack (bonus) | no |
| Loki | `grafana/loki:3.7.11` | log store, TSDB schema v13, **retention 7 days** via compactor | no |
| Grafana Alloy | `grafana/alloy:v1.22.1` | Docker service discovery → tail all container logs → parse JSON → push to Loki | no |
| Node Exporter | `prom/node-exporter:v1.13.1` | host CPU / memory / disk / network | no |
| cAdvisor | `ghcr.io/google/cadvisor:v0.61.1` | per-container CPU / memory / network | no |
| Grafana | `grafana/grafana:12.4.17` | dashboards | **yes, `127.0.0.1:3000` only** |

Networks: `monitoring` is declared `internal: true` (no published ports, no outbound internet). Grafana and the app are also on `frontend`, the only network with published ports.

### Log pipeline and label choices

Alloy ([`config.alloy`](monitoring/alloy/config.alloy)) discovers containers through the Docker socket and processes the app's JSON lines:

| Field | Stored as | Why |
|-------|-----------|-----|
| `service`, `container`, `stream`, `environment` | **label** | few, stable values; this is how you select a stream |
| `level` | **label** | only 4 values; the most common filter (`{service="app", level="error"}`) |
| `route`, `method`, `status`, `request_id` | **structured metadata** | filterable (`{service="app"} \| status="500"`) but **not indexed**, so they never create new streams. `request_id` is unique per request and would be a cardinality disaster as a label |
| raw `path`, `user_agent`, `remote_addr`, `duration_ms` | log line only | unbounded values; use `\| json \| duration_ms > 100` at query time |
| timestamp | from the app's `time` field | the event time, not the time Alloy read the line |

Logs from Prometheus, Loki, Grafana and the other stack components are logfmt. Their `level` is extracted and lower-cased too, so one `level` label works everywhere. Loki also enforces `max_label_names_per_series: 10` as a guard rail.

### Dashboards (provisioned as code)

Data sources ([`datasources.yml`](monitoring/grafana/provisioning/datasources/datasources.yml): Prometheus, Loki and Alertmanager with fixed UIDs) and the dashboard provider are loaded from files at startup. Dashboards are JSON in [`monitoring/grafana/dashboards/`](monitoring/grafana/dashboards). UI edits cannot be saved (`allowUiUpdates: false`), so the repository stays the source of truth.

| Dashboard | Panels |
|-----------|--------|
| **Application** (`application.json`) | request rate, 5xx ratio, p95 latency, healthy instances; request rate by route/status; error-rate time series with the 5 % threshold drawn; **p50/p95/p99** latency; errors by route; **Loki log volume by level** (same time axis) + **error/warning logs panel** next to the metrics + all app logs. A `route` variable filters everything |
| **Host** (`host.json`) | CPU %, memory %, disk % of the fullest real filesystem, load per core; CPU by mode; memory breakdown; load average; swap; **filesystem usage per mount**; disk I/O; **network rx/tx** and errors |
| **Containers** (`containers.json`) | **CPU per container**, CPU vs. CPU limit; **memory working set per container**; **memory usage relative to the configured limit** (bar gauge + time series with the 90 % line); OOM events; network rx/tx per container; container logs |

**Screenshots** (local `docker compose` stack on Docker Desktop, 2026-12-14, times UTC). The Application dashboard covers a 10-minute run: about 16 req/s, then a 3-minute window where ~25 % of requests hit `/simulate/error`, then recovery. The 5xx ratio, the `Errors by route` panel and the red `error` bars in the Loki log-volume panel rise together, and the error log lines appear beside them. The Host and Containers dashboards were captured during a second, shorter run. Regenerate them with `docker compose up -d --build && make traffic`.

![Application dashboard](docs/screenshots/application.png)
![Host dashboard](docs/screenshots/host.png)
![Containers dashboard](docs/screenshots/containers.png)

### Alerting rules and thresholds

Defined in [`rules/alerts.yml`](monitoring/prometheus/rules/alerts.yml), routed by [`alertmanager.yml`](monitoring/alertmanager/alertmanager.yml). Firing alerts are visible in Grafana (Alerting → Alert rules, data source *Prometheus*) and in Slack once a webhook is configured.

| Alert | Condition | `for` | Severity | Reasoning |
|-------|-----------|-------|----------|-----------|
| `AppInstanceDown` | `up{job="app"} == 0` | 1m | critical | 4 failed scrapes in a row: a real outage, not one dropped scrape. Docker restarts a crashed container in seconds, so 1 minute means auto-recovery has failed |
| `AppAllInstancesDown` | `absent(up{job="app"} == 1)` | 1m | critical | catches the case where service discovery returns nothing, so there is no `up` series left to be 0 |
| `AppHighErrorRate` | 5xx ratio > **5 %** **and** > 0.1 req/s | 5m | critical | 5 % is well above normal noise (should be ~0) but low enough to catch partial failures. The traffic floor stops 1 error out of 2 requests at night from paging anyone. 5 minutes ignores a single bad deploy blip that auto-rollback already handles |
| `AppHighLatencyP95` | p95 > **500 ms** | 10m | warning | the service normally answers in < 5 ms, so 500 ms means real degradation. Warning, not page: it is slow but still working |
| `HostDiskUsageHigh` | filesystem > **80 %** | 10m | warning | leaves time to clean up (Docker images, logs) during working hours. 10 m ignores short spikes from image pulls |
| `HostDiskUsageCritical` | filesystem > **90 %** | 5m | critical | writes (TSDB, logs, layers) are about to fail. Inhibits the 80 % warning |
| `HostHighCpuUsage` | CPU > **90 %** | 15m | warning | short CPU bursts are normal; sustained saturation for 15 minutes is not |
| `HostHighMemoryUsage` | memory (excluding reclaimable cache) > 90 % | 10m | warning | uses `MemAvailable`, so page cache does not cause false alarms |
| `ContainerMemoryNearLimit` | working set > **90 % of the container's limit** | 5m | warning | working set is what the OOM killer acts on; at 90 % for 5 minutes an OOM kill is likely. Only containers that have a limit are evaluated |
| `ContainerOOMKilled` | any OOM event in 10m | 0m | warning | an OOM kill has already happened, so there is nothing to wait for |
| `MonitoringTargetDown` | any non-app target down | 5m | warning | blind spots in monitoring must be noticed |

Alertmanager groups by `alertname` and `severity`, repeats critical alerts every 1 h and warnings every 4 h, and a critical alert inhibits warnings on the same instance.

### Hygiene and security

* Grafana admin user and password come from `.env` (git-ignored). Compose **refuses to start** if they are missing (`${VAR:?}`), so the default `admin/admin` can never be used. Sign-up, anonymous access and telemetry are disabled.
* The Slack webhook is a Docker secret file (`secrets/slack_webhook_url`, git-ignored) read through `api_url_file`.
* Host access granted, and why:

| Container | Mounts / privileges | Why |
|-----------|--------------------|-----|
| Node Exporter | `/proc:/host/proc:ro`, `/sys:/host/sys:ro`, `/:/rootfs:ro`, `pid: host` | reads the **host's** CPU, memory, load and filesystem statistics instead of the container's. All read-only. `pid: host` makes process and load figures reflect the host. It stays on the internal network instead of `network_mode: host`, so it publishes nothing; the trade-off is that network counters show the container's interface (documented) |
| cAdvisor | `privileged: true`, `/dev/kmsg`, `/:/rootfs:ro`, `/var/run/docker.sock:ro`, `/sys:ro`, `/var/lib/docker:ro` | needs every container's cgroup files (`/sys/fs/cgroup`), Docker's state (`/var/lib/docker`, `/var/run/docker.sock`) and kernel OOM messages (`/dev/kmsg`). With cgroup v2 it fails to read some stats without privileges. Mitigations: read-only mounts, internal network, `--enable_metrics` limited to cpu/memory/network/oom |
| Alloy | `/var/run/docker.sock:ro`, runs as root | Docker discovery and log tailing go through the Docker API. `:ro` does **not** make the API read-only: socket access is effectively root on the host. Accepted for a single dev host; see improvements (socket proxy) |

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Confirm and size it.** *Application* dashboard: the **Error rate** stat and time series show how big the spike is and when it started. **Errors by route** shows *which* route and *which* status code (500, 502 ...). The `route` variable narrows every panel to that route.
2. **Is it all instances or one?** *Healthy instances* and `up{job="app"}`. If instances were restarting, *Containers → OOM events / memory vs. limit* shows whether the container was killed.
3. **Read the logs at the same moment.** Directly below, **Log volume by level** shows red `error` bars on the same time axis, and the **Error & warning logs** panel lists the failing requests. Expand one to see `route`, `status` and `request_id`, then click `request_id` (derived field) to see every log line of that request. Narrow further in Explore: `{service="app", level="error"} | route="/simulate/error"`.
4. **Correlate with resources and deploys.** *Containers* (CPU throttling, memory near limit), *Host* (disk full, CPU saturation), and `app_build_info` / the log field `version`: did the spike start right after a new version appeared? If yes, the CD pipeline's rollback, or `Actions → Deploy → rollback`, is the fix. Find the root cause afterwards.
5. **Check alert history.** Grafana → Alerting shows when `AppHighErrorRate` started firing, which helps build the timeline for the post-mortem.

Try it locally: `make traffic` creates exactly such a spike (60 × HTTP 500 on `/simulate/error`).

**Recorded run:** [`docs/evidence/alert-app-high-error-rate.log`](docs/evidence/alert-app-high-error-rate.log) shows the spike from the screenshot above end to end. `AppHighErrorRate` went *pending* at 08:56:15 when the 5-minute error ratio crossed 5 %, was *firing* at 09:01:15 after the `for: 5m` window (ratio 9.5 %), and resolved at 09:02:15. Alertmanager routed it to the `slack-critical` receiver. Locally the delivery fails because the webhook file still holds the example placeholder.

A second, longer spike (30 % errors for 8 minutes) was captured while the alert was firing. The screenshots show the alert in Grafana, the same alert in Alertmanager with its route, and the matching error lines in Loki:

![AppHighErrorRate firing in Grafana](docs/screenshots/grafana-alert-firing.png)
![Alertmanager active alert and routing tree](docs/screenshots/alertmanager-firing.png)
![Loki: error logs during the spike](docs/screenshots/grafana-loki-error-logs.png)

---

## 9. Step 6: Linux automation (`system_health.sh`)

[`scripts/system_health.sh`](scripts/system_health.sh) collects **CPU usage** (two `/proc/stat` samples), **memory usage** (`MemAvailable`-based), **disk usage of all real mounted filesystems** (pseudo filesystems skipped), **load average** (+ core count) and the **top 5 processes by memory**.

```text
$ ./scripts/system_health.sh --help
Usage: system_health.sh [OPTIONS]
  --cpu N / --mem N / --disk N                      warning thresholds   (defaults 90 / 85 / 80)
  --cpu-crit N / --mem-crit N / --disk-crit N       critical thresholds  (defaults 95 / 95 / 90)
  --json                                            JSON output (also logged as one JSON line)
  --log-file PATH  --max-size BYTES  --keep N       logging + rotation (default ./health_log.txt, 1 MiB, 5 files)
  -q/--quiet  -h/--help  -V/--version
```

* Appends a timestamped entry to `health_log.txt` (text, or one JSON object per line with `--json`).
* Prints `[WARNING] ...` / `[CRITICAL] ...` when a threshold is exceeded (also to stderr, so cron and systemd capture them).
* **Exit codes:** `0` healthy, `1` warning, `2` critical, `3` usage or runtime error. Nagios/Icinga-style tools can use them directly.
* **Log rotation:** when the log exceeds `--max-size` it is rotated to `.1 … .N` (oldest dropped).
* Robustness: `set -euo pipefail`, input validation, `flock` against overlapping runs, works with `--json` + `--quiet` for machine use. **shellcheck clean** (`--severity=style`).
* Bonus: if `HEALTH_WEBHOOK_URL` is set, a Slack/Discord message is sent on warning or critical.

```bash
./scripts/system_health.sh                       # on a Linux host
./scripts/system_health.sh --disk 70 --json
make health                                      # on macOS: runs it inside an Ubuntu container
```

Schedule every 5 minutes, either with systemd (preferred: hardened with `DynamicUser`, `ProtectSystem=strict`, journald captures warnings):

```bash
sudo ./deploy/systemd/install.sh   # installs the script + system-health.service + system-health.timer (OnCalendar=*:0/5)
systemctl list-timers system-health.timer
journalctl -u system-health.service
```

…or with cron ([`deploy/systemd/system-health.cron`](deploy/systemd/system-health.cron)):

```cron
*/5 * * * * root /usr/local/bin/system_health.sh --quiet --log-file /var/log/system-health/health_log.txt
```

Real run inside `ubuntu:24.04` (`make health`). It shows exit codes 0 (healthy), 1 (warning) and 2 (critical), the JSON output and the log file:

![system_health.sh output](docs/screenshots/system-health.png)

---

## 10. Design decisions

| Decision | Choice | Trade-off / reasoning |
|----------|--------|----------------------|
| Language / framework | **Python + FastAPI** on uvicorn | small, readable code; async ASGI stack; widely used for APIs. Compared with Go the image is bigger (67.8 MB uncompressed / ~24 MB compressed, against roughly 10–15 MB for a static Go binary) and memory use is higher (~50 MB per worker), which is acceptable for this service |
| Runtime image | **python:3.13-alpine** over distroless/python and Debian slim | Alpine is the smallest official CPython image and has musllinux wheels for every dependency. `distroless/python3` pins an older Python and makes venv paths fragile; `slim` is ~2× larger. Hardening on top: pip removed, non-root UID, read-only filesystem. Trade-off: Alpine still contains a shell (useful for debugging, but attack surface) |
| Workers | **1 uvicorn worker per container** | Prometheus counters stay simple (no multiprocess mode), memory is predictable, and scaling is done by replicas/HPA, which Kubernetes and the load balancer handle better than in-container process managers |
| Dependencies | `requirements.in` → `requirements.txt` **with hashes** (`uv pip compile`) | reproducible builds; a tampered or re-uploaded wheel fails the build |
| Deployment target | **single EC2 + Docker** over ECS/EKS | the task asks for EC2; it is the cheapest (Free Tier) and simplest to reason about. ECS Fargate would remove host management and give rolling deploys behind an ALB for ~$30–40/month more; EKS adds ~$73/month for the control plane alone and is only worth it with many services. Downside: one instance = a few seconds of downtime per deploy and no HA (see improvements) |
| Registry | **Amazon ECR** | same IAM model as the instance (role-based pull, no registry password on the server), scan on push, immutable tags, lifecycle policy |
| CI → AWS auth | **GitHub OIDC** | no long-lived keys to leak or rotate; the trust policy pins repo + branch/environment |
| Remote access & deploy | **SSM** instead of SSH | no open port 22, no SSH keys, every command audited in CloudTrail; a custom SSM document limits CI to "deploy tag X" or "rollback" |
| Versioning | `MAJOR.MINOR` file + run number | automatic, unique, sortable semantic versions; immutable tags make rollbacks exact |
| State locking | S3 native lock file (`use_lockfile`) | Terraform ≥ 1.10 feature; no DynamoDB table to create and pay for |
| Config | env vars only | the same image runs in every environment (12-factor) |
| Local k8s | **k3d** over kind/minikube | Traefik ingress, metrics-server and NetworkPolicy enforcement included, so the HPA and ingress work without extra installs, and the cluster starts in ~20 s |
| Manifests | **Kustomize** | built into kubectl, no templating language; `secretGenerator` keeps secrets out of git |
| Log labels | 5 low-cardinality labels; everything else structured metadata | keeps the Loki index small and fast; see section 8 |
| Metrics labels | route pattern, not raw path; probes excluded | bounded series count; error ratio is not diluted by health checks |
| Alerting | Prometheus rules + Alertmanager | rules are version-controlled, testable with `promtool`, and independent of Grafana |

## 11. Deployment & rollback strategy

**How a change reaches production:**

1. Work on a feature branch and open a PR. `CI` runs lint, tests, coverage, IaC validation, image build, the Trivy CRITICAL gate and the container smoke test. Branch protection requires it to pass plus a review.
2. Merge to `main`. `CD` re-runs the same gates, builds the multi-arch image, pushes immutable tags to ECR, scans the pushed digest and signs it.
3. **Staging** deploys automatically (on-host smoke test + external smoke test, auto-rollback).
4. **Production** waits for a **manual approval** in the GitHub `production` environment, then deploys the **same image tag** that passed staging. Nothing is rebuilt.
5. After deploy, watch the Application dashboard and alerts.

**How to roll back:**

| Situation | Action |
|-----------|--------|
| New version fails its health/version check on the instance | **automatic**: `deploy.sh` restarts the previous tag within the same SSM command |
| New version is healthy on the box but not reachable from outside | **automatic**: the pipeline sends the `rollback` action and fails the run |
| Problem noticed later (errors, latency) | **one click**: *Actions → Deploy → Run workflow* with `action=rollback` (or `action=deploy` with any older tag such as `1.0.41`; ECR keeps the last 30) |
| Kubernetes | `kubectl -n devops-task rollout undo deployment/devops-task` (or `--to-revision=N`); the Deployment keeps 5 revisions |
| Bad infrastructure change | `git revert` the Terraform change → plan → apply. State is versioned in S3 if it ever needs restoring |

Database migrations do not exist here. In a real service they would follow expand/contract so that the previous version always stays compatible with the schema, which keeps rollbacks safe.

## 12. Security considerations

* **Secrets:** nothing secret is in git (`.gitignore` covers `.env`, `secrets/*`, `k8s/secret.env`, tfvars, state). CI needs **no secrets**, thanks to OIDC. Grafana and Slack credentials come from env/secret files; k8s secrets are generated from a git-ignored file (EKS: External Secrets + Secrets Manager). The app never logs secret values.
* **Supply chain:** base images pinned by digest, GitHub Actions pinned by commit SHA, Python dependencies locked with **hashes** and installed with `--require-hashes --no-deps --only-binary=:all:`, Dependabot for all of them. Images are signed with Cosign (keyless) and carry SBOM + provenance attestations.
* **Image scanning:** Trivy blocks any CRITICAL vulnerability on PRs and again on the pushed digest; HIGH+CRITICAL go to the GitHub Security tab; ECR scan-on-push is a second scanner; Trivy also reports IaC misconfigurations. Exceptions need an entry with justification and expiry in `.trivyignore`.
* **Runtime hardening:** non-root (65532), read-only root filesystem, all capabilities dropped, `no-new-privileges`, seccomp `RuntimeDefault`, resource limits everywhere; restricted Pod Security Standard on the namespace; NetworkPolicies; no service-account token.
* **IAM (least privilege):** instance role can only pull *this* ECR repository and write to *this* log group (+ SSM core). CI role can only push to *this* repository and run *this project's* deploy documents on instances tagged `Project=devops-task`. It cannot run arbitrary commands, and only `main` or the two environments can assume it. IMDSv2 with hop limit 1 keeps containers away from instance credentials.
* **Network exposure:** EC2 exposes only port 80 (no SSH; SSM Session Manager instead), egress limited to 443. Locally only the app (8080) and Grafana (127.0.0.1:3000) are published; all monitoring components sit on an `internal` network.
* **Known gaps (accepted for this scope):** HTTP without TLS on EC2 (production: ALB + ACM certificate, or Caddy with Let's Encrypt), privileged cAdvisor and the Docker socket in Alloy (see section 8), and the Terraform bootstrap state kept locally.

## 13. AWS cost estimate

Rough on-demand prices for **ap-south-1 (Mumbai)**, 730 h/month, low traffic. Check the [AWS Pricing Calculator](https://calculator.aws/) before relying on these numbers.

**As built (single instance per environment):**

| Item | Production | Staging |
|------|-----------:|--------:|
| EC2 (`t3.small` / `t3.micro`) | ~$16.50 | ~$8.00 (or Free Tier) |
| EBS gp3 (30 GB / 20 GB) | ~$2.70 | ~$1.80 |
| Public IPv4 address | ~$3.65 | ~$3.65 |
| CloudWatch Logs (~5 GB ingest + storage) | ~$3.50 | ~$1.00 |
| EC2 detailed monitoring | ~$2.10 | none |
| ECR storage (~2 GB) | ~$0.20 | shared |
| S3 state, SSM, data transfer (< 100 GB out, free tier) | < $1 | < $1 |
| **Total** | **≈ $29 / month** | **≈ $15 / month** |

**Recommended highly available production** (2 × `t3.small` in an Auto Scaling group across 2 AZs behind an ALB with TLS): EC2 ~$33 + ALB ~$20–25 + EBS/IPs/logs ~$15 ≈ **$70–80 / month**. The ECS Fargate equivalent (2 × 0.25 vCPU / 0.5 GB tasks + ALB) is in the same range with no hosts to patch. EKS adds ~$73 / month for the control plane alone.

## 14. What I would improve with more time

* **High availability on AWS:** ALB + Auto Scaling group (or ECS Fargate) across two AZs, with TLS from ACM. That gives real zero-downtime blue/green deploys on AWS too (today a single instance has a few seconds of downtime while the container is swapped).
* **Terraform:** split into reusable modules, add `tflint`/`checkov` in CI, run `terraform plan` on PRs with the plan posted as a comment, and move the bootstrap state into S3 as well.
* **Kubernetes:** Helm chart or Kustomize overlays per environment (bonus), the kube-prometheus-stack on the cluster with a `ServiceMonitor`, and Argo CD for GitOps.
* **Observability:** OpenTelemetry tracing with Tempo, linked from logs via `trace_id`; SLOs with burn-rate alerts instead of fixed thresholds; alert rule unit tests with `promtool test rules`; a Docker socket proxy for Alloy and cAdvisor.
* **Security:** verify Cosign signatures at deploy time (`cosign verify` in `deploy.sh`, admission policy on k8s); separate IAM roles for build and deploy; KMS customer-managed keys for logs, ECR and state.
* **Ops:** an Ansible playbook to harden the host and install `system_health.sh` + its timer on the EC2 instance; integration and load tests (k6) in the pipeline.

## 15. Use of AI tools

> ✏️ *Candidate: adjust this to match exactly how you worked.*

I used an AI assistant (Claude) as a pair-programmer: to scaffold files, look up current tool and image versions, and review configurations for mistakes. Every design decision was mine to accept or change. I reviewed each part and verified what the evidence checklist below marks ✅: unit tests, linters, config validation, the CI pipeline on GitHub, the local observability stack with a real error spike and alert, and the k3d rollout demo. Items marked ⏳ (they need an AWS account) were not run. I can explain every line of this repository.

---

### Evidence checklist

| Item | Where | Status |
|------|-------|--------|
| Final image size | section 4 | ✅ 67.8 MB uncompressed / ~24 MB compressed |
| CI run on a PR, CD run on main | [PR #2 CI](https://github.com/asad-cse/Care-Guide-BD/actions/runs/49251928871), [CD on main](https://github.com/asad-cse/Care-Guide-BD/actions/runs/49235976057) | ✅ all CI gates green; CD publish/deploy skipped (no AWS account) |
| Screenshots of every step | [`docs/screenshots/`](docs/screenshots/README.md) | ✅ |
| Terraform `fmt` / `validate` (both stacks) | [`docs/evidence/terraform-validate.log`](docs/evidence/terraform-validate.log) | ✅ |
| `terraform plan` + `apply` output | `docs/evidence/` | ⏳ not run: needs an AWS account |
| Error spike → `AppHighErrorRate` firing → Alertmanager | [`docs/evidence/alert-app-high-error-rate.log`](docs/evidence/alert-app-high-error-rate.log) | ✅ |
| k8s rollout/rollback transcript | [`docs/evidence/k8s-rollout-demo.log`](docs/evidence/k8s-rollout-demo.log) | ✅ 0 failed requests in 172 (update) + 184 (rollback) |
| 3 dashboard screenshots | [`docs/screenshots/`](docs/screenshots/) | ✅ |
| Unit tests + coverage | `make test` | ✅ 20 tests, 91 % locally |
| ruff / hadolint / shellcheck | `make lint`, CI | ✅ clean locally and in CI |
| `terraform validate` (both stacks) | — | ✅ locally |

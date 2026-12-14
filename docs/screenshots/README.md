# Screenshots

Every image here was captured from a real run on 2026-12-14 (times in UTC). Terminal images are rendered from the captured command output; nothing was edited. Each section of the main [README](../../README.md) shows the relevant images in context.

| Assessment step | Screenshot | What it shows |
|---|---|---|
| 1. Application | [unit-tests.png](unit-tests.png) | `ruff` clean; `pytest`: 20 passed, 91 % coverage |
| 1. Application | [app-endpoints.png](app-endpoints.png) | `/` JSON, `/health` (with `x-request-id`), Prometheus metrics (requests, errors, latency histogram, `app_build_info`), JSON log lines |
| 1. Containerization | [docker-compose-ps.png](docker-compose-ps.png) | App and all monitoring services up and healthy, image size, container running as UID 65532 |
| 2. CI/CD | [github-ci-pr.png](github-ci-pr.png) | CI on pull request #1: tests, hadolint, shellcheck, IaC validation, build, Trivy and smoke test all green |
| 2. CI/CD | [github-cd-main.png](github-cd-main.png) | CD on `main`: CI gates and version green; build-push and deploy skipped (no AWS account connected) |
| 3. Terraform | [terraform-validate.png](terraform-validate.png) | `init -backend=false`, `fmt -check`, `validate` for the bootstrap and environment stacks |
| 4. Kubernetes | [k8s-cluster.png](k8s-cluster.png) | k3d nodes; Deployment (2 replicas), Service, Ingress, HPA, PDB, NetworkPolicies; non-root read-only securityContext |
| 4. Kubernetes | [k8s-rollout-rollback.png](k8s-rollout-rollback.png) | Rolling update 1.0.0 → 1.1.0 and `rollout undo`, with 0 failed requests under load |
| 5. Observability | [application.png](application.png) | Application dashboard: request rate, 5xx ratio, p50/p95/p99, errors by route, Loki log volume and error logs next to the metrics during an error spike |
| 5. Observability | [host.png](host.png) | Host dashboard (node-exporter): CPU, memory, disk, load, network |
| 5. Observability | [containers.png](containers.png) | Containers dashboard (cAdvisor): CPU, memory working set, memory vs. limit, OOM events, network |
| 5. Alerting | [grafana-alert-firing.png](grafana-alert-firing.png) | `AppHighErrorRate` firing in Grafana |
| 5. Alerting | [alertmanager-firing.png](alertmanager-firing.png) | The same alert in Alertmanager, routed to `slack-critical` (the webhook is a placeholder locally) |
| 5. Logs | [grafana-loki-error-logs.png](grafana-loki-error-logs.png) | Loki in Grafana Explore: `{service="app", level="error"} \| json` during the spike, with the parsed fields |
| 6. Linux automation | [system-health.png](system-health.png) | `system_health.sh`: healthy / warning / critical with exit codes 0 / 1 / 2, `--json` output, log file |

Not shown: `terraform plan`/`apply` and the deploy to EC2, because both need an AWS account.

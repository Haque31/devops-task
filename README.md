# devops-task

A small FastAPI service with a Docker image, a GitHub Actions pipeline, a local monitoring stack (Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor) and a host health-check script. Built as a DevOps engineer assessment.

The service has three endpoints: `/` (message and version), `/health` and `/metrics` (Prometheus format). The app is deliberately small. The work is in the image, the pipeline, the monitoring and the scripts around it.

## Status

Some parts are finished and tested, some are written but not run, and one is not done. The table says which.

| Part | State | Evidence |
|---|---|---|
| App, tests, Dockerfile, compose | Done, run locally | 5 tests pass, 93% coverage. Container healthy, runs as uid 10001. |
| CI on pull requests | Done, running | Three jobs pass on PR #4: lint/test/coverage, hadolint/shellcheck, build/scan/smoke test. |
| Release workflow (build, multi-arch, push to GHCR) | Done, ran once | "Build and release" run #1 succeeded on merge to `main`. |
| Deploy to EC2 with rollback | Written, **not run** | `main.yml` deploy job and `scripts/deploy.sh` exist. The job is switched off (`DEPLOY_ENABLED`) because no EC2 instance exists. The script's logic (deploy, rollback, first deploy) was checked with stubbed `docker` and `curl`, not with real containers. |
| Monitoring stack | Running locally | All six services start and Prometheus reports all four scrape targets up. Configs validated with `promtool`, Loki `-verify-config` and Alloy `validate`. Alert rules have unit tests. Dashboards are provisioned from JSON; screenshots below. |
| `system_health.sh` | Done, tested | Run in an Ubuntu container: warning (exit 1), critical (exit 2) and JSON output. Log rotation, the healthy case (exit 0) and bad-argument handling (exit 3) were checked separately on a Linux machine while the script was written. |
| Terraform (AWS) | **Not done** | Left out because of the time limit and because there is no AWS account to apply it to. Planned design is in the Terraform section. |
| Kubernetes | Done, run on kind | 2 replicas deployed from `k8s/`. Rolling update to v2 and `rollout undo` back to v1 with 225 probe requests, all 200. Ingress and HPA are written but not tested (no ingress controller or metrics-server installed). |

## Repository layout

```
app/                  service code, tests, healthcheck.py
Dockerfile            multi-stage image
docker-compose.yml    the app on port 8080
docker-compose.monitoring.yml   the six monitoring services
monitoring/           Prometheus, Loki, Alloy and Grafana config, rules, dashboards
k8s/                  Kubernetes manifests (Kustomize)
scripts/              system_health.sh, deploy.sh, systemd units
.github/workflows/    pr.yml (pull requests), main.yml (release and deploy)
VERSION               MAJOR.MINOR used for release tags
```

## Prerequisites

- Docker with Compose v2
- Python 3.12 or later (only to run the tests outside Docker)
- Git

## Run the app

```
docker compose up --build -d
curl http://localhost:8080/
curl http://localhost:8080/health
curl http://localhost:8080/metrics
docker compose down
```

Settings come from environment variables: `PORT` (default 8080), `LOG_LEVEL` (INFO), `ENVIRONMENT` and `APP_VERSION`. Logs are one JSON object per line on stdout. On SIGTERM the server finishes in-flight requests and exits. `docker compose stop` took 0.65 s here, so the signal reaches the app.

## Run the app with monitoring

1. Create the password file. It is git-ignored.
   ```
   cp .env.example .env
   ```
   Edit `.env` and set `GRAFANA_ADMIN_PASSWORD`. Compose refuses to start Grafana without it.
2. Start everything:
   ```
   docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d --build
   ```
3. Open Grafana at http://localhost:3000 and log in with the credentials from `.env`. The data sources and the three dashboards (Application, Host, Containers) are already there, because they are provisioned from files.
4. Make some traffic:
   ```
   for i in $(seq 1 40); do curl -s localhost:8080/ >/dev/null; curl -s localhost:8080/nope >/dev/null; done
   ```

Only Grafana (3000) and the app (8080) are published to the host. Prometheus, Loki, Alloy, Node Exporter and cAdvisor are reachable only by name on the Compose network.

## Run the tests

```
cd app
pip install -r requirements-dev.txt
pytest --cov=main
ruff check .
```

The alert rules have their own unit tests:

```
docker run --rm -v "$PWD/monitoring/prometheus:/p" --entrypoint promtool prom/prometheus:v3.16.0 test rules /p/tests/alerts_test.yml
```

## Run the health script

```
scripts/system_health.sh                       # text report
scripts/system_health.sh --json                # one line of JSON
scripts/system_health.sh --disk 80 --cpu 90 --mem 85
scripts/system_health.sh --help
```

It reports CPU, memory, every mounted filesystem, load average and the top 5 processes by memory. It appends to `health_log.txt` (or `--log-file`) and rotates the file at 1 MiB, keeping 5 old copies. Exit codes: `0` healthy, `1` warning, `2` critical, `3` bad arguments. Critical means the threshold plus 10 points (for load, twice the threshold). Set `HEALTH_WEBHOOK_URL` to post warnings to a Slack or Discord style webhook; I have not tested that against a real service.

To run it every 5 minutes with systemd:

```
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/system_health.sh
sudo cp scripts/systemd/system-health.* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now system-health.timer
```

The unit marks itself failed when the script exits non-zero, on purpose, so `systemctl --failed` shows a warning. A cron line would be `*/5 * * * * /usr/local/bin/system_health.sh --log-file /var/log/health_log.txt`.

## Terraform

Not done, because of the time limit and because there was no AWS account to apply it to. I did not want to submit infrastructure code that has never been planned or applied against a real account.

The design I would use:
- An EC2 instance in the default VPC, with a security group that opens only the application port and no SSH rule, because I would manage the instance through SSM.
- An instance profile that can only write to one CloudWatch log group, plus the AWS-managed SSM policy. No static access keys.
- A user-data script that installs Docker and starts the container.
- A CloudWatch log group with a fixed retention period.
- Remote state in an S3 bucket with locking, and one `.tfvars` file per environment (staging and production) over the same code.
- An IAM role for GitHub Actions, trusted through OIDC and limited to the `main` branch of this repository, that can run one command on that one instance.

The deploy job in `main.yml` and `scripts/deploy.sh` are the parts of the pipeline that would use that instance. Both are written but have never run against a real server.

## Kubernetes

Manifests are in `k8s/` and are applied with Kustomize. They are written for a local [kind](https://kind.sigs.k8s.io/) cluster.

| File | What it is |
|---|---|
| `namespace.yaml` | the `devops-task` namespace |
| `configmap.yaml` | `PORT`, `LOG_LEVEL`, `ENVIRONMENT` (non-sensitive) |
| `deployment.yaml` | 2 replicas, rolling update, probes on `/health`, resources, security context |
| `service.yaml` | ClusterIP service, port 80 to the pod's 8080 |
| `ingress.yaml` | Ingress for ingress-nginx. Needs a controller, so it is not part of the tested path. |
| `hpa.yaml` | autoscaling from 2 to 5 pods at 70% of the CPU request |
| `pdb.yaml` | keeps at least one pod during a node drain |

What the Deployment does and why:
- **Rolling update with `maxUnavailable: 0` and `maxSurge: 1`.** A new pod must be ready before an old one is removed, so capacity does not drop during an update.
- **Readiness, liveness and startup probes, all on `/health`.** Readiness keeps traffic away from a pod that is not ready. Liveness restarts a stuck one. The startup probe gives a slow first start time without loosening the liveness probe.
- **`preStop` sleep of 5 s.** It gives the Service time to stop routing to a pod before the app gets SIGTERM, which avoids dropped requests when a pod is removed.
- **Requests 50m CPU and 64 Mi, limits 250m and 128 Mi.** The memory limit matches the Compose limit.
- **Security context.** Non-root user 10001, `runAsNonRoot`, read-only root filesystem, no privilege escalation, all capabilities dropped, default seccomp profile. This matches the "restricted" Pod Security Standard.
- **Secrets.** The app has no secret values today, and nothing sensitive is committed. The Deployment reads an optional Secret, `app-secrets`, which is created from the command line:
  ```
  kubectl -n devops-task create secret generic app-secrets --from-literal=SOME_KEY=some-value
  ```
  In a real cluster I would use an external secret store (see the EKS notes below).

### Run it on kind

You need Docker, [kind](https://kind.sigs.k8s.io/) and `kubectl`. On Windows: `winget install Kubernetes.kind Kubernetes.kubectl`.

```
# 1. Two image versions, so there is something to roll out and roll back
docker build -t devops-task:v1 --build-arg APP_VERSION=v1 .
docker build -t devops-task:v2 --build-arg APP_VERSION=v2 .

# 2. Cluster, and load the local images into it (kind cannot see your Docker images otherwise)
kind create cluster --name devops-task
kind load docker-image devops-task:v1 devops-task:v2 --name devops-task

# 3. Deploy
kubectl apply -k k8s
kubectl -n devops-task rollout status deployment/app
kubectl -n devops-task get pods

# 4. Reach it from your machine (not run here, I checked from inside the cluster instead). The Ingress needs a controller.
kubectl -n devops-task port-forward svc/app 8081:80
curl http://localhost:8081/
```

To remove everything: `kind delete cluster --name devops-task`.

### Zero-downtime rolling update and rollback

A probe pod inside the cluster requests `/` about five times a second and logs every status code. It runs the whole time the image is updated to v2 and then rolled back. The probe goes through the Service, so it tests the readiness probes and the `preStop` delay, not just the pods. (`port-forward` would not work for this, because it attaches to one pod and breaks when that pod is replaced.)

```
kubectl -n devops-task run probe --restart=Never --image=curlimages/curl -- sh -c "while true; do curl -s -o /dev/null -w '%{http_code}\n' http://app/; sleep 0.2; done"
kubectl -n devops-task wait --for=condition=Ready pod/probe --timeout=60s

kubectl -n devops-task set image deployment/app app=devops-task:v2
kubectl -n devops-task rollout status deployment/app
kubectl -n devops-task rollout undo deployment/app
kubectl -n devops-task rollout status deployment/app

kubectl -n devops-task logs probe | Group-Object | Select-Object Count, Name
kubectl -n devops-task delete pod probe
```

Output from my run (the repeated "Waiting for deployment" lines are cut):

```
deployment.apps/app image updated
deployment "app" successfully rolled out

deployment.apps/app rolled back
deployment "app" successfully rolled out

Count Name
----- ----
  225 200
```

The revision history after the update showed revisions 1 and 2. A request to the Service returned `"version":"v1"` before the update, `"version":"v2"` after it, and `"version":"v1"` again after the undo.

All 225 probe requests returned 200, during both the update and the rollback. This is one client over about two minutes, not a load test. `rollout undo` prints a warning that it does not update the `last-applied-configuration` annotation. Rolling back with `kubectl apply` of the previous manifest would avoid that.

### Autoscaling

The HPA needs metrics-server, which kind does not include. To try it:

```
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl -n kube-system patch deployment metrics-server --type=json -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
kubectl -n devops-task get hpa
```

The `--kubelet-insecure-tls` flag is only acceptable on a local kind cluster, where the kubelet uses a self-signed certificate. I have not tested the HPA.

## Architecture

```mermaid
flowchart LR
    dev[Developer] -->|pull request| gh[GitHub]
    gh --> pr[PR checks: lint, tests,<br/>hadolint, shellcheck,<br/>Trivy scan, smoke test]
    pr -->|merge to main| rel[Release workflow:<br/>multi-arch build]
    rel -->|push tags| ghcr[(GHCR)]
    ghcr -.->|not built yet| ec2[EC2 via SSM<br/>deploy.sh + rollback]

    subgraph local[Local compose network]
        app[app :8080]
        prom[Prometheus]
        ne[Node Exporter]
        cad[cAdvisor]
        alloy[Alloy]
        loki[Loki]
        graf[Grafana :3000]
        prom -->|scrape /metrics| app
        prom --> ne
        prom --> cad
        alloy -->|Docker logs| loki
        graf --> prom
        graf --> loki
    end
```

Metrics path: Prometheus scrapes the app, Node Exporter and cAdvisor every 15 s, and Grafana queries Prometheus. Log path: Alloy discovers containers through the Docker socket, parses the app's JSON, and pushes to Loki, and Grafana queries Loki. The dashed line to EC2 is the part that is written but not built.

## CI/CD

**Pull requests** (`pr.yml`), three jobs in parallel:
- Lint (ruff), unit tests, coverage summary in the job summary. Runs on Python 3.12, the same minor version as the image.
- hadolint on the Dockerfile and shellcheck on `scripts/*.sh`.
- Build the image, scan it with Trivy, then start it and call `/health`. The build uses the GitHub Actions layer cache. The scan prints HIGH and CRITICAL findings and fails the job only on CRITICAL findings that have a fix.

**Push to main** (`main.yml`):
- Build `linux/amd64` and `linux/arm64`, with layer cache, SBOM and provenance attached, and push to GHCR.
- Tags: `<VERSION>.<run number>` (for example `0.1.1`), the short commit SHA, and `latest`. `latest` is never the only tag.
- A deploy job (SSM command, `/health` smoke test, rollback) that is currently switched off.

**Secrets and variables**

| Name | Kind | Used for | Needed now |
|---|---|---|---|
| `GITHUB_TOKEN` | automatic | pushing to GHCR | yes, nothing to set up |
| `AWS_ROLE_ARN` | secret | role GitHub assumes through OIDC | only for deploy |
| `DEPLOY_ENABLED` | variable | set to `true` to switch the deploy job on | only for deploy |
| `AWS_REGION` | variable | region of the instance | only for deploy |
| `EC2_INSTANCE_ID` | variable | instance to send the SSM command to | only for deploy |

No long-lived AWS keys are used anywhere. The deploy job exchanges GitHub's OIDC token for a short-lived role. The repository setting "Workflow permissions" must be "Read and write" for the GHCR push.

## Observability

| Component | Role | Retention or notes |
|---|---|---|
| Prometheus v3.16.0 | scrapes app, Node Exporter, cAdvisor; evaluates alert rules | 15 days or 2 GB, whichever first |
| Loki 3.7.11 | log storage, filesystem backend | 7 days (`retention_period: 168h`) |
| Grafana Alloy v1.22.0 | finds containers, parses logs, pushes to Loki | |
| Grafana 12.4.16 | dashboards | only published service, port 3000 |
| Node Exporter v1.13.1 | host metrics | |
| cAdvisor v0.61.1 | per-container metrics | |

All images are pinned to exact versions.

**Log labels.** Index labels are `service` (Compose service name), `container` and `level`, each with a small set of values. `path`, `method`, `status` and `duration_ms` are stored as structured metadata instead: still filterable in a query, but they do not create new log streams. Putting `path` or `status` in labels would multiply streams for little benefit. Loki also adds `service_name` automatically; I do not use it.

**Dashboards** (`monitoring/grafana/dashboards/`):
- Application: request rate, 5xx rate, p50/p95/p99 latency, status codes, ERROR log lines per minute, and a Loki logs panel in the same view.
- Host: CPU, memory, disk by mount point, disk I/O, network, load.
- Containers: CPU, memory, memory against the container's limit, CPU throttling, network, and a logs panel for the selected containers.

![Application dashboard](docs/img/dashboard-application.png)
![Host dashboard](docs/img/dashboard-host.png)
![Containers dashboard](docs/img/dashboard-containers.png)

**Alert rules** (`monitoring/prometheus/rules/alerts.yml`). Each `for` is long enough to ignore one bad scrape or a short spike, and short enough to notice a real outage within minutes.

| Alert | Fires when | For | Reasoning |
|---|---|---|---|
| AppDown | `up{job="app"} == 0` | 1 m | Four missed 15 s scrapes. A restart or one dropped scrape does not trigger it. |
| HighErrorRate | 5xx ratio over 5% and more than 0.1 requests/s | 5 m | The traffic floor stops one failed request on an idle service from alerting. |
| HighRequestLatencyP95 | p95 above 0.5 s | 10 m | The service normally answers in milliseconds. Percentiles are noisy at low traffic, so it waits longer. |
| HostDiskUsageHigh | any filesystem above 80% | 10 m | Leaves time to act. Disk fills slowly, so short spikes are ignored. |
| HostMemoryUsageHigh | above 90%, using MemAvailable | 10 m | MemAvailable excludes reclaimable cache. |
| ContainerMemoryNearLimit | working set above 90% of the limit | 5 m | Working set is what the kernel uses for OOM decisions. Containers with no limit are skipped. |
| ContainerRestarted | start time changed in 10 m | none | Informational. I did not unit test this one. |

The first six have promtool unit tests, including the case where a single error on an idle service must not alert.

**Access and privileges granted**

| Service | Granted | Why |
|---|---|---|
| Node Exporter | `/` mounted read-only at `/host`; host PID namespace | disk and process metrics of the host and not of the container |
| cAdvisor | `/`, `/sys`, `/var/lib/docker`, `/dev/disk` read-only; `/dev/kmsg` device | reads cgroup and Docker data to report per-container usage |
| Alloy | `/var/run/docker.sock` read-only | container discovery and log reading. Even read-only, Docker socket access is close to root on the host. |
| all six | `no-new-privileges`, CPU and memory limits | limits the damage if one is compromised |

**Walkthrough: an error spike appears on the Application dashboard.**
1. On the Application dashboard, check the "Requests by status code" and "Request rate by path" panels to see which path and which status code changed. Drag on the graph to select the time range.
2. The "ERROR log lines per minute" panel is built from Loki. If it rises at the same time as the 5xx rate, the app itself is logging the failures.
3. In the logs panel below, set the level filter to ERROR. Expand a line: it has the path, method, status, `duration_ms`, and a stack trace in the `exception` field for unhandled errors.
4. Open the Containers dashboard for the app container. Memory close to its limit, CPU throttling, or a restart points to a resource problem. The logs panel there shows the same container in the same time range.
5. Check the Host dashboard for disk, memory or CPU pressure on the machine itself.
6. If a recent release is the cause, roll back to the previous image tag (see below).

## Design decisions

- **Python and FastAPI.** I use Python for most of my projects, so I could write and debug this quickly and spend the time on the Docker, CI and monitoring parts instead of learning a new language. FastAPI gives me the three endpoints with very little code, and `prometheus-client` works with it directly. For a service this small the speed of the language does not matter. If it had to handle heavy traffic or ship as one small binary, I would look at Go.
- **Alpine, not distroless.** Distroless has less in it to attack, but it has no shell, so I cannot `exec` in to debug, and its Python version follows Debian's. Alpine keeps debugging possible. The image is 98.4 MB on disk and 23.6 MB compressed. Trivy results for the two bases were not compared, so the attack-surface difference here is not measured.
- **Multi-stage build.** Dependencies are installed in a builder stage, and only the installed packages and the code are copied into the final image. With these pure-wheel dependencies the saving is modest, and the runtime image still has pip from the base image.
- **Pinned base image.** The tag and the digest, so builds are reproducible and a human can still read the version.
- **Non-root with a numeric UID (10001).** Kubernetes can only verify `runAsNonRoot` when the user is numeric. The code is root-owned and read-only to the app user. Compose adds a read-only root filesystem, `cap_drop: ALL` and `no-new-privileges`.
- **Metrics labelled by route template.** `/random-url` becomes `path="unmatched"`, so scanners cannot create unlimited label values. Only 5xx responses count as errors, because a 404 from a typo is not a server fault.
- **GHCR, not ECR.** It works with the built-in token and needs no AWS account. The cost is that an EC2 instance must pull a public package, or I switch to ECR and an instance role.
- **SSM, not SSH, for deploys and access.** No inbound port 22 and no key to lose. Access is through IAM, and every command is recorded.
- **OIDC, not stored AWS keys.** GitHub proves its identity with a short-lived token, and the role only trusts workflows on `main` of this repository.
- **EC2, not ECS or EKS.** One service on one machine is easiest to understand and debug. ECS or EKS pay off with many services or instances, and cost more in setup and money.
- **Tagging.** Every image gets an increasing version (`MAJOR.MINOR.run-number`) and the commit SHA. A rollback means redeploying an older immutable tag. Automatic versioning from commit messages would be better.
- **Trivy as a pinned binary.** The `trivy-action` failed in 3 seconds because it depends on another action whose tag no longer exists. The workflow now downloads a fixed Trivy release and checks its SHA-256.
- **Node Exporter on the internal network.** This keeps the "only Grafana is published" rule, but its network panel shows its own network namespace, not every host interface. Host network mode gives full host traffic but would publish port 9100.
- **Node Exporter on Docker Desktop.** It also sees the Windows drives mounted into the VM, so the disk panel lists many mount points and the disk alert can fire because of a nearly full Windows drive. On a Linux server the list is short.
- **Host mount without `rslave`.** `/:/host:ro,rslave` fails on Docker Desktop's VM. The mounts are static for this use, so a plain read-only mount gives the same disk metrics. On a Linux server I would add `rslave` back.
- **Secrets.** Nothing sensitive is in the repository. The Grafana password comes from a git-ignored `.env`. Compose fails with a clear message if it is missing. AWS access uses OIDC, not stored keys.

## Deployment and rollback strategy

The intended path: a merged PR triggers the release workflow, which builds and pushes an image with a unique tag. The deploy job sends `scripts/deploy.sh <image:tag>` to the instance over SSM, so no SSH port or key is needed. The script remembers the running image, starts the new one, and retries `/health` for 20 seconds, because a started container is not necessarily ready. If the check fails, it removes the new container and starts the previous image again, then exits non-zero so the pipeline fails.

Limits: there is a few seconds of downtime on a single instance, and the first ever deploy has nothing to roll back to. **This script has not been run.** The release workflow that pushes the image did run.

To roll back by hand, deploy an older tag: `deploy.sh ghcr.io/haque31/devops-task:0.1.1`.

## Security considerations

- **Secrets:** none in the repository. `.env` is git-ignored. Each workflow job declares only the permissions it needs. The deploy job uses OIDC with a short-lived role.
- **Images:** pinned base digest, non-root, read-only root filesystem and dropped capabilities in Compose. A Trivy scan fails the PR on fixable CRITICAL findings. Release images carry an SBOM and provenance. They are not signed (no Cosign yet).
- **Network:** locally only ports 8080 and 3000 are published. Monitoring services talk over the internal Compose network. The planned EC2 security group would open only the application port.
- **IAM (planned):** an instance profile limited to writing CloudWatch Logs and SSM access, and a GitHub OIDC role limited to sending the deploy command. No static access keys.
- **Known risk:** Alloy reads the Docker socket, and cAdvisor and Node Exporter mount large parts of the host read-only. They are the most privileged containers in the stack.

## Cost estimate

Rough monthly figures for one small deployment in us-east-1 at on-demand list prices. These are my estimate and I have not checked them in the AWS calculator.

| Item | About |
|---|---|
| EC2 `t3.micro`, always on | $7.60 |
| 8 GB gp3 volume | $0.65 |
| Public IPv4 address | $3.65 |
| CloudWatch Logs, about 1 GB a month | $0.50 to $1 |
| **Total, single instance** | **about $12 to $13** |

A more realistic production setup, with two `t3.small` instances behind an Application Load Balancer, would be roughly $50 to $60 a month.

## How this would change on EKS

Design reasoning only. The manifests above target kind and are not changed for EKS.
- **Ingress:** the AWS Load Balancer Controller, or ingress-nginx behind a load balancer, instead of a port-forward.
- **Secrets:** AWS Secrets Manager through the External Secrets Operator or the CSI driver, instead of values in a manifest.
- **IAM:** IAM Roles for Service Accounts, so each pod gets its own narrow role and not the node's.
- **Scaling:** the Horizontal Pod Autoscaler for pods and Karpenter or Cluster Autoscaler for nodes.
- **Observability:** kube-prometheus-stack for metrics, with logs collected by Alloy running as a DaemonSet.
- **Rollout:** `RollingUpdate` with readiness probes on `/health`, and `kubectl rollout undo` for rollback.

## What I would improve

- Write the Terraform: the instance, security group, instance profile, S3 state with locking and the GitHub OIDC role described above. Then run the deploy job end to end and keep the logs as evidence, including a forced failure to prove the rollback. Until then the EC2 path is unproven.
- Add a CI job that runs `terraform validate` and a security scan on every pull request once the Terraform exists.
- Run the Kubernetes manifests with an ingress controller and metrics-server, and test the HPA under load.
- Alertmanager with Slack or Discord routing. Right now rules only show in Prometheus and Grafana.
- Cosign signing, and pinning every action to a commit SHA.
- Automatic semantic versioning from commit messages.
- Raise coverage above 93%. The uncovered lines are the lifespan hooks, the exception branch of the log formatter, and the `__main__` block.
- Run Node Exporter on the host network on a real Linux host, and keep Loki on S3 instead of local disk.
- A CI job that runs `promtool` on the monitoring config and the alert tests.

## Use of AI tools

I used Claude (Anthropic) during this task. It helped me plan the order of the work, drafted the app, Dockerfile, workflows, monitoring config, dashboards and scripts, and helped me read the errors I pasted from my terminal and from CI.

I ran everything myself: I built the images, started the stack, ran the kind demo, and fixed what failed (for example the Trivy action error and the `rslave` mount on Docker Desktop). I also decided what to leave out. I did not do Terraform because of the time limit and no AWS account, and I marked the deploy job, the Ingress and the HPA as not tested instead of claiming them.

I went through the files so I can explain the choices in the Design decisions section.

# magento-eks-platform

A production-grade **Magento 2 on Amazon EKS** GitOps platform. Published as a portfolio reference — every AWS account ID, hostname, and resource identifier in this repo is a placeholder.

Kubernetes cluster configuration for the Magento e-commerce platform.
Managed by **ArgoCD** via GitOps — every commit to this repo is reconciled into the cluster automatically.

---

## Table of Contents

1. [Repository Structure](#1-repository-structure)
2. [Architecture Overview](#architecture-overview)
3. [Blue/Green Deployment Mechanism](#3-bluegreen-deployment-mechanism)
4. [CI/CD Pipeline](#4-cicd-pipeline)
5. [Kustomize Overlays](#5-kustomize-overlays)
6. [ArgoCD](#6-argocd)
7. [Secrets Management](#7-secrets-management)
8. [Infrastructure Notes](#8-infrastructure-notes)
9. [Running Against Your Own AWS Account](#9-running-against-your-own-aws-account)

---

## 1. Repository Structure

See [STRUCTURE.md](./STRUCTURE.md) for the full directory layout and overlay marker convention.

Design docs for each major piece live under [`docs/design/`](./docs/design/).

---

## Architecture Overview

```mermaid
---
config:
  theme: dark
  themeVariables:
    fontSize: 20px
    primaryColor: transparent
    primaryBorderColor: '#ffffff'
    primaryTextColor: '#ffffff'
    lineColor: '#ffffff'
    secondaryColor: transparent
    tertiaryColor: transparent
    edgeLabelBackground: transparent
    clusterBkg: transparent
    clusterBorder: '#ffffff'
  flowchart:
    curve: basis
    padding: 30
    nodeSpacing: 50
    rankSpacing: 220
---
graph TD
    CF["<big><b>Cloudflare CDN</b></big>"]
    CF --> ALB_LIVE

    subgraph ALBs["<big><big><b>Load Balancers (Ingress)</b></big></big>"]
        ALB_LIVE["<big><b>ALB — Live</b><br/>Ingress: magento-ingress<br/>stage-magento.example.com</big>"]
        ALB_BLUE["<big><b>ALB — Blue QA</b><br/>Ingress: magento-ingress-blue<br/>stg-magento-blue.example.com</big>"]
        ALB_GREEN["<big><b>ALB — Green QA</b><br/>Ingress: magento-ingress-green<br/>stg-magento-green.example.com</big>"]
    end

    ALB_LIVE --> SVC_LIVE
    ALB_BLUE --> SVC_BLUE
    ALB_GREEN --> SVC_GREEN

    subgraph Services["<big><big><b>Services (svc)</b></big></big>"]
        SVC_BLUE["<big><b>magento-svc-blue</b><br/>svc — direct QA</big>"]
        SVC_LIVE["<big><b>magento-svc</b><br/>svc — selector: color = active</big>"]
        SVC_GREEN["<big><b>magento-svc-green</b><br/>svc — direct QA</big>"]
    end

    SVC_BLUE --> NGINX_B
    SVC_LIVE -->|"<big>active color</big>"| NGINX_B
    SVC_LIVE -->|"<big>active color</big>"| NGINX_G
    SVC_GREEN --> NGINX_G

    subgraph Blue["<big><big><b>Blue&nbsp;Deployment (stateless)</b></big></big>"]
        NGINX_B["<big><b>nginx-blue&nbsp;</b><br/>deploy + pod + hpa</big>"]
        NGINX_B -->|"<big>FastCGI :9000</big>"| PHP_B
        PHP_B["<big><b>php-fpm-blue&nbsp;</b><br/>deploy + pod + hpa</big>"]
    end

    subgraph Green["<big><big><b>Green Deployment (stateless)</b></big></big>"]
        NGINX_G["<big><b>nginx-green</b><br/>deploy + pod + hpa</big>"]
        NGINX_G -->|"<big>FastCGI :9000</big>"| PHP_G
        PHP_G["<big><b>php-fpm-green</b><br/>deploy + pod + hpa</big>"]
    end

    subgraph Cron["<big><big><b>Cron</b></big></big>"]
        ENVPHP[/"<big><b>magento-env-php-active</b><br/>Kubernetes Secret<br/>mirrors the active color's env.php<br/>managed by switch-traffic.sh</big>"/]
        CRON["<big><b>magento-cron</b><br/>deploy + pod<br/>bin/magento cron:run loop<br/>+ cron_consumers_runner → 22 consumers</big>"]
        ENVPHP -->|"<big>mount at /app/etc/env.php</big>"| CRON
    end

    PHP_B -->|"<big>blue</big>"| HUB
    PHP_G -->|"<big>green</big>"| HUB
    CRON -->|"<big>cron + async</big>"| HUB

    HUB{"<big><b>Shared Data Layer</b><br/>both colors connect identically</big>"}

    HUB -->|"<big>queries</big>"| RDS
    HUB -->|"<big>sessions + cache</big>"| REDIS
    HUB -->|"<big>publish + drain</big>"| MQ
    HUB -->|"<big>search</big>"| OS
    HUB -->|"<big>media upload</big>"| S3

    subgraph Shared["<big><big><b>In-Cluster Shared</b></big></big>"]
        OS["<big><b>OpenSearch 2.13</b><br/>deploy + svc</big>"]
    end

    subgraph Managed["<big><big><b>AWS Managed Services</b></big></big>"]
        RDS["<big><b>RDS MySQL</b><br/>application database</big>"]
        REDIS["<big><b>ElastiCache Redis</b><br/>DB 0: sessions<br/>DB 1: cache<br/>DB 2: FPC</big>"]
        MQ["<big><b>AmazonMQ</b><br/>RabbitMQ<br/>AMQP+TLS :5671</big>"]
        S3["<big><b>S3</b><br/>pub/media storage</big>"]
        SSM["<big><b>SSM + Secrets Manager</b><br/>ExternalSecret + ClusterSecretStore</big>"]
    end

    S3 -->|"<big>CDN</big>"| CFMEDIA["<big><b>CloudFront</b><br/>media delivery</big>"]

    subgraph Operators["<big><big><b>Cluster Operators</b></big></big>"]
        direction LR
        ARGO["<big><b>ArgoCD</b><br/>GitOps sync</big>"]
        ESO["<big><b>External Secrets</b><br/>Operator</big>"]
        KARP["<big><b>Karpenter</b><br/>node autoscaler</big>"]
        ALBC["<big><b>ALB Controller</b><br/>ingress provisioning</big>"]
    end

    ESO --> SSM
    ARGO -->|"<big>sync from git</big>"| SVC_LIVE

    subgraph CICD["<big><big><b>GitHub Actions</b></big></big>"]
        GH["<big><b>GitHub</b><br/>OIDC + workflow_dispatch</big>"]
    end

    GH -->|"<big>OIDC → STS</big>"| ARGO

    subgraph Observability["<big><big><b>In-Cluster Observability</b></big></big>"]
        direction LR
        ALLOY["<big><b>Alloy</b><br/>ds + pod</big>"]
        LOKI["<big><b>Loki</b><br/>single-binary<br/>deploy + svc</big>"]
        PROM["<big><b>Prometheus</b><br/>deploy + svc + pvc</big>"]
        GRAF["<big><b>Grafana</b><br/>deploy + svc</big>"]
        ALLOY --> LOKI
        ALLOY --> PROM
        LOKI --> GRAF
        PROM --> GRAF
    end

    NGINX_B & PHP_B & NGINX_G & PHP_G & CRON -.- ALLOY

    linkStyle default stroke:#ffffff,stroke-width:3px
    linkStyle 27,28,29,30,31 stroke:#ffffff,stroke-width:2px,stroke-dasharray:10 8

    style ALBs fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
    style Services fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
    style Blue fill:transparent,stroke:#4a9eff,stroke-width:2px,color:#ffffff
    style Green fill:transparent,stroke:#4ade80,stroke-width:2px,color:#ffffff
    style Shared fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
    style Managed fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
    style Operators fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
    style CICD fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
    style Cron fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
    style Observability fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
    style HUB fill:transparent,stroke:#ffffff,stroke-width:2px,color:#ffffff
```

**Reading the diagram:**
- **deploy + pod + hpa** — component auto-scales with load (HPA adjusts replicas between min and max based on CPU/memory).
- **deploy + pod** — fixed replica count (e.g. OpenSearch runs as a single node on staging).
- **ds + pod** — DaemonSet: exactly one pod per cluster node, scheduled onto every existing and newly-added node. Used for node-local agents that must see every pod's stdout or scrape every kubelet — Alloy is the only DaemonSet in this cluster.
- **deploy + svc** — Deployment fronted by a Kubernetes Service, so ephemeral pods are reachable via a stable internal ClusterIP/DNS name. Used by cluster-internal backends (OpenSearch, Loki, Grafana).
- **deploy + svc + pvc** — Same as `deploy + svc` plus a PersistentVolumeClaim (EBS-backed) so state survives restarts. Prometheus uses this to keep its time-series database.
- **svc** — a standalone Kubernetes Service (internal load balancer across pods) without an owning Deployment in the diagram (e.g., `magento-svc` whose selector points at whichever color is active).
- **secret** — a Kubernetes Secret. Drawn as a **parallelogram** to distinguish it from workload pods. `magento-env-php-active` is the only Secret shown.
- **Ingress** — AWS ALB provisioned by the ALB Controller (external entry point).
- **Shared Data Layer** — both blue and green colors connect to the same backing services; this is what enables zero-downtime traffic switches.
- **Stateless pods** — no PVC or shared filesystem. Static files baked into the Docker image or served via `static.php`. Media stored in S3, delivered via CloudFront CDN. Sessions and cache in Redis.
- **magento-cron** — singleton, non-color-aware pod running both Magento's scheduled jobs and all async queue consumers. Via the Shared Data Layer it hits **RDS** (`cron_schedule` + reindex), **Redis** (locks + cache) and **AmazonMQ** (publish + drain all 22 consumers via `cron_consumers_runner`). Its `env.php` is mounted from the `magento-env-php-active` Secret, which `switch-traffic.sh` keeps mirrored to the live color.
- **In-Cluster Observability** — Alloy DaemonSet collects pod stdout (dashed lines) and scrapes Prometheus metrics from every nginx/php-fpm/cron pod, forwarding logs to Loki. Loki runs in single-binary mode (one replica handling reads, writes, compaction) with S3 as the durable backend for chunks and the ruler; `/var/loki` is an `emptyDir` WAL buffer. Prometheus holds its TSDB on a 15Gi gp3 PVC (15-day retention). Grafana is the single read surface for Loki and Prometheus, accessed via `kubectl port-forward` — never publicly exposed. All four components are ArgoCD Applications; values edits on the environment branch auto-sync.
- **Color convention** — anything that exists once for the whole cluster is **white** (no color). The only colored containers are **blue** and **green**, which mark the two alternating Magento deployments.

---

## 3. Blue/Green Deployment Mechanism

Two identical deployment sets run side-by-side, labeled `color: blue` and `color: green`.

`magento-svc` has a selector `color: <active>`. Kubernetes routes live traffic only to the matching color's pods.

**Typical release flow:**

| Step | Action | Workflow |
|------|--------|----------|
| 1 | Scale idle color to 0 (free nodes) | `scale-inactive-to-zero` |
| 2 | Deploy new image to idle color (nginx + php-fpm + consumer) | `update-image-of-idle-deployment` |
| 3 | QA verifies at `stg-magento-<idle>.<DOMAIN>` | — |
| 4 | Switch live traffic to idle color (pre-warm + drain) | `switch-traffic` |
| 5 | Monitor for 24-48h; rollback = run `switch-traffic` again | — |

**Rollback** is always one workflow run — the old color keeps running until explicitly scaled to zero.

**Scale-out for traffic spikes** (sales, campaigns): run `bring-to-high-traffic-mode` before the spike, `bring-to-normal-mode` after.

---

## 4. CI/CD Pipeline

### Authentication

Each ops workflow uses **GitHub OIDC → AWS STS** (no stored kubeconfig, no long-lived AWS keys):

1. GitHub issues a short-lived JWT to the workflow (`permissions: id-token: write`).
2. `aws-actions/configure-aws-credentials` exchanges it for temporary credentials via `assume-role-with-web-identity`.
3. `aws eks update-kubeconfig` generates a kubeconfig on-the-fly.

### Environment targeting

| Branch | Cluster | IAM role |
|--------|---------|----------|
| `master` / `main` | `${CLUSTER_NAME}` (e.g. `magento-stage`) | `arn:aws:iam::${AWS_ACCOUNT_ID}:role/GitHubActionsCIRole` |
| `prod` | separate cluster (not included in this snapshot) | separate role |

The OIDC trust in AWS is scoped to the `repo:sajonaro/magento-eks-platform:*` subject. See [`.github/workflows/_VARS_REQUIRED.md`](./.github/workflows/_VARS_REQUIRED.md) for the full setup.

### Workflows

| Workflow | Trigger | Description |
|----------|---------|-------------|
| `validate.yml` | `push`, `pull_request` (auto) | `kubectl kustomize` on `cluster/base`, `cluster/overlay`, `cluster/observability/grafana-dashboards`. Runs without secrets. |
| `get-cluster-state.yml` | manual | Read-only snapshot: traffic routing, pods, image tags, HPA floors. |
| `teardown-apps.yml` | manual ⚠️ | Scale all deployments to 0, delete ArgoCD namespace. Requires `confirm=CONFIRM`. |
| `bootstrap-cluster.yml` | manual ⚠️ | Install ArgoCD + ESO + Karpenter + ALB Controller, apply Magento + observability Applications. Requires `confirm=CONFIRM`. |
| `switch-traffic.yml` | manual ⚠️ | Toggle live traffic blue↔green (auto-detected). Requires `confirm=CONFIRM`. |
| `scale-inactive-to-zero.yml` | manual | Write `replicas=0` for idle color to overlay → ArgoCD terminates idle pods. |
| `update-image-of-idle-deployment.yml` | manual | Deploy new image to idle color + optional Magento setup (see below). |
| `bring-to-high-traffic-mode.yml` | manual | Raise HPA floors on active color (defaults: nginx=3, php-fpm=6). |
| `bring-to-normal-mode.yml` | manual | Lower HPA floors on active color (defaults: nginx=2, php-fpm=2). |

> **⚠️ Safety guard**: `teardown-apps`, `bootstrap-cluster`, and `switch-traffic` require the `confirm` workflow input set to `CONFIRM`. Prevents accidental runs from the UI.

### `update-image-of-idle-deployment` inputs

| Input | Default | Description |
|-------|---------|-------------|
| `image_tag` | `latest` | ECR tag to deploy (e.g. `php-36d8ba5f`). |
| `desired_replicas` | `2` | Replicas to restore on the idle color. |
| `prepare_deployment` | `true` | Run Magento setup after deploy (see below). |
| `seed_db` | `false` | **DESTRUCTIVE** — seed DB from S3 (first-time setup only). |
| `s3_seed_bucket` | `${S3_BUCKET_MEDIA}` | S3 bucket for DB dump. |
| `s3_seed_key` | `demo.sql.gz` | S3 object key for the dump. |
| `skip_reindex` | `false` | Skip `indexer:reindex` (saves ~10 min). |

**When `prepare_deployment=true`**, the workflow runs `cluster/ci/prepare-magento-deployment.sh` after pods are Ready:

1. Pulls the `env.php` template, patches DB credentials + `base_url` via **SSM Parameter Store** under `/magento/${env}/*`.
2. Creates/updates the `magento-env-php-<color>` K8s Secret (`base_url` is locked via `system.default` scope — overrides any DB values).
3. Rolls the php-fpm deployment to pick up the new Secret.
4. Optionally seeds the DB from S3 (`seed_db=true`).
5. Runs `setup:upgrade` → cleans store-scoped DB overrides → `indexer:reindex` → `cache:flush` (`di:compile` + `static-content:deploy` are baked into the Docker image).
6. Restarts the nginx deployment to pick up any ConfigMap changes (nginx only reads config at startup).

### Scaling workflows

`bring-to-high-traffic-mode` and `bring-to-normal-mode` adjust the **HPA `minReplicas` floor** for nginx and php-fpm independently on the active color. HPA still auto-scales above the floor based on CPU/memory.

| Input | `high-traffic-mode` default | `normal-mode` default | Description |
|-------|----------------------------|-----------------------|-------------|
| `nginx_min_replicas` | 3 | 2 | HPA floor for nginx (range: 1-10). |
| `phpfpm_min_replicas` | 6 | 2 | HPA floor for php-fpm (range: 2-20). |

- Use `bring-to-high-traffic-mode` before a traffic spike to pre-warm pods.
- Use `bring-to-normal-mode` after the spike passes to let HPA scale back down.
- Override defaults for unusual events (e.g. `phpfpm_min_replicas=10` for a flash sale).

The current HPA floor is visible in `get-cluster-state` under "HPA SCALING FLOORS".

---

## 5. Kustomize Overlays

The overlay `kustomization.yaml` files are the only files modified by CI scripts. The `base/` is never touched.

Overlays contain marker-annotated lines that scripts patch with `sed`:

```yaml
# Image tags
- name: magento-php-fpm-blue
  newTag: 1.2.3   # BLUE_TAG
- name: magento-php-fpm-green
  newTag: 1.2.2   # GREEN_TAG

# Replica counts
- value: 2  # BLUE_NGINX_REPLICAS
- value: 0  # GREEN_NGINX_REPLICAS

# Traffic routing
- value: blue  #traffic-switch-marker

# HPA minReplicas floors
- value: 2  # BLUE_NGINX_HPA_MIN
- value: 2  # BLUE_PHPFPM_HPA_MIN
```

All overlay writes go through `commit_overlay_changes` in `cluster/ci/lib-common.sh`, which handles: `git diff` → `git add` → idempotent commit check → `git push` → ArgoCD refresh.

---

## 6. ArgoCD

Each cluster runs its own ArgoCD instance (staging and production are fully isolated).

ArgoCD Applications live under `cluster/argocd/` and are all applied at bootstrap:

| Application manifest | Watches | Purpose |
|----------------------|---------|---------|
| `cluster/argocd/app.yaml` | `cluster/overlay/` (branch-targeted) | Magento workloads: nginx, php-fpm, cron, consumer Deployments, Services, Ingress, HPAs, ConfigMaps, ExternalSecrets |
| `cluster/argocd/karpenter.yaml` | `cluster/karpenter/` | Karpenter scheduling policies (`NodePool`, `EC2NodeClass`). The controller itself is installed by Terraform (out of scope for this snapshot). |
| `cluster/argocd/observability-loki.yaml` | `grafana/loki` Helm chart + `cluster/observability/values-loki.yaml` | Loki single-binary + gateway |
| `cluster/argocd/observability-alloy.yaml` | `grafana/alloy` Helm chart + `cluster/observability/values-alloy.yaml` | Alloy DaemonSet (log collection, metrics forwarding) |
| `cluster/argocd/observability-prometheus.yaml` | `prometheus-community/kube-prometheus-stack` + `values-prometheus.yaml` | Prometheus, Alertmanager, Grafana, ServiceMonitors |
| `cluster/argocd/observability-grafana-dashboards.yaml` | `cluster/observability/grafana-dashboards/` | ConfigMap of Grafana dashboard JSON (ServerSideApply; the ConfigMap is ~610 KiB) |

`selfHeal: true` + `prune: true` on all Applications — ArgoCD reverts manual `kubectl` changes and deletes resources removed from git. **Always modify via git.**

### Bootstrap (one-time per cluster)

1. Trigger `bootstrap-cluster.yml` with `confirm=CONFIRM` from the default branch.
2. The workflow installs ArgoCD, then applies every `cluster/argocd/*.yaml` manifest. ArgoCD picks up the rest and converges the cluster.

If ArgoCD is stuck (nodes at capacity, CrashLoopBackOff), run `teardown-apps` first, then re-bootstrap.

---

## 7. Secrets Management

External Secrets Operator is installed by `bootstrap-cluster.sh` (Helm chart `external-secrets/external-secrets`) with an IRSA-bound service account pointed at AWS Secrets Manager / SSM. It is available cluster-wide.

The Magento workloads currently do **not** route their runtime secrets through ESO. `cluster/base/external-secrets.yaml` holds a set of `ExternalSecret` CRs (DB, Redis, SQS) but the file is commented out of `cluster/base/kustomization.yaml` — the resources are not applied.

Instead, the active flow is:

1. `prepare-magento-deployment.sh` runs after each deploy, fetches DB credentials and `base_url` from **AWS SSM Parameter Store** under `/magento/${env}/*`.
2. `cluster/ci/patch_env_php.py` substitutes those values into `cluster/configs/env.php.template`.
3. The patched `env.php` is written into a Kubernetes Secret `magento-env-php-<color>` and mounted into the php-fpm pods.
4. `switch-traffic.sh` mirrors the active color's Secret into `magento-env-php-active`, mounted into the singleton `magento-cron` pod.

The ESO manifests in `cluster/base/external-secrets.yaml` are retained as a reference implementation; re-enabling them would require uncommenting the kustomization line and removing the overlapping SSM/env.php path.

---

## 8. Infrastructure Notes

### Magento deployments

| Deployment | Purpose | HPA |
|-----------|---------|-----|
| `magento-nginx-{blue\|green}` | HTTP termination, static files, reverse proxy | min=1, max=10, CPU 60% |
| `magento-php-fpm-{blue\|green}` | PHP request processing | min=2, max=20, CPU 70% |
| `magento-consumer-{blue\|green}` | Async queue processing (RabbitMQ) | min=1, max=4, CPU 75% |
| `magento-cron` | Scheduled tasks + queue consumer runner | 1 replica (no HPA) |

### Karpenter

Node auto-provisioner. Responsibility is split:

- **Controller** (Helm release, SQS queue, EventBridge rules, IAM) — installed by Terraform (not included in this snapshot).
- **Scheduling policies** (`NodePool`, `EC2NodeClass`) — served from `cluster/karpenter/` by the `cluster/argocd/karpenter.yaml` Application.

Karpenter provisions EC2 nodes on demand when pods are pending. `update-image-of-idle-deployment` waits up to 600s to account for Karpenter provisioning time (~3-5 min).

### Ingress

Three ALBs are provisioned:
- `magento-ingress` → `stage-magento.example.com` (via Cloudflare) — live traffic
- `magento-ingress-blue` → `stg-magento-blue.example.com` — direct QA access to blue
- `magento-ingress-green` → `stg-magento-green.example.com` — direct QA access to green

### Session & Cache (Redis)

Sessions and cache are stored in shared Redis (AWS ElastiCache):

| Redis DB | Purpose | Shared across colors |
|----------|---------|---------------------|
| DB 0 | Sessions | Yes — enables zero-downtime blue/green switches |
| DB 1 | Default cache | Yes |
| DB 2 | Page cache (FPC) | Yes |

`cache:flush` clears DB 1 + DB 2 but does not affect sessions (DB 0).

### Queue Consumers (RabbitMQ)

Magento's async work (RabbitMQ over AMQP+TLS :5671, backed by AWS AmazonMQ) is drained by `cron_consumers_runner` inside the single `magento-cron` pod — see [docs/design/2026-04-08-cron-design.md](./docs/design/2026-04-08-cron-design.md) for the why.

The per-color `magento-consumer-{blue,green}` Deployments still exist in `cluster/base/` but are pinned to `replicas: 0` in the overlay. They were crash-looping on a malformed `bin/magento queue:consumers:start` command and will be removed along with their HPAs once the cron-based runner is confirmed stable.

### Design docs

Further reading for specific architectural pieces:

- [`docs/design/2026-04-05-observability-design.md`](./docs/design/2026-04-05-observability-design.md) — the Loki/Alloy/Prometheus/Grafana stack.
- [`docs/design/2026-04-08-cron-design.md`](./docs/design/2026-04-08-cron-design.md) — cron singleton + consumer runner.
- [`docs/design/2026-04-20-nginx-json-access-logs-design.md`](./docs/design/2026-04-20-nginx-json-access-logs-design.md) — structured nginx logs for Loki.
- [`docs/design/2026-04-20-prometheus-pvc-design.md`](./docs/design/2026-04-20-prometheus-pvc-design.md) — gp3 PVC sizing + retention.

---

## 9. Running Against Your Own AWS Account

This repo **will not deploy as-is**. Every identifier baked into YAML manifests is a placeholder. To make it work against your own AWS:

1. **Fill in `.env`.** Copy `.env.example` to `.env` and set your real AWS account ID, region, cluster name, domain, ECR repo, RDS endpoint, and S3 bucket suffixes. Shell scripts source `.env` automatically.
2. **Scrub the YAMLs.** The manifests under `cluster/` still contain the fake identifiers (account `123456789012`, cluster `magento-stage`, domain `example.com`, etc.). Either `sed`-replace them or maintain Kustomize overlays per environment. `.env.example` documents the full set of tokens.
3. **Populate GitHub repo settings.** See [`.github/workflows/_VARS_REQUIRED.md`](./.github/workflows/_VARS_REQUIRED.md) for the required Variables and Secrets.
4. **Set up OIDC trust.** Create an IAM role (e.g. `GitHubActionsCIRole`) trusted by `token.actions.githubusercontent.com` with a subject condition on `repo:sajonaro/magento-eks-platform:*` (or tighter).
5. **Bootstrap an EKS cluster.** Terraform/OpenTofu modules for the underlying infrastructure (VPC, EKS, RDS, ElastiCache, AmazonMQ, IAM roles) are **not included** in this snapshot.
6. **Run `bootstrap-cluster.yml`** with `confirm=CONFIRM` from the default branch. This installs ArgoCD + the rest, and ArgoCD takes over from there.

Until steps 1-5 are done, the ops workflows under `.github/workflows/` are `workflow_dispatch`-only scaffolding — they'll fail at the AWS credentials step.

---

## License

[MIT](./LICENSE).

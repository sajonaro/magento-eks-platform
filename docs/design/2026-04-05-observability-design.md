# In-Cluster Observability Stack Design Spec

Date: 2026-04-05

## Goal

Deploy a self-contained observability stack inside the EKS cluster: logs (Loki), metrics (Prometheus), dashboards (Grafana), collection (Alloy). Two-tier log access (general vs sensitive) with IRSA-based authorization. Zero external dependencies — the stack works even if the VPN or VPS is down.

---

## Architecture

```
Pod stdout/stderr (JSON)
       |
Alloy DaemonSet (every node)
  - collects container logs
  - scrapes Prometheus metrics
  - routes logs by "sensitive" field
       |                    |
   Loki                 Prometheus
   (multi-tenant)       (metrics)
    |         |              |
  general  sensitive      EBS 50Gi
  tenant   tenant         15-day hot
    |         |
  S3 bucket  S3 bucket
  general/   sensitive/
  (KMS-A)    (KMS-B, restricted IRSA)
       |                    |
       +---- Grafana -------+
             (port-forward or internal NLB via VPN)
```

### Components

| Component | Install method | Purpose |
|-----------|---------------|---------|
| **Alloy** | Helm (grafana/alloy) DaemonSet | Collect logs from all pod stdout/stderr, scrape Prometheus metrics endpoints |
| **Loki** | Helm (grafana/loki) | Log storage, multi-tenant (general + sensitive), S3 backend |
| **Prometheus** | Helm (prometheus-community/kube-prometheus-stack) | Metrics storage, includes node-exporter + kube-state-metrics |
| **Grafana** | Included in kube-prometheus-stack | Dashboards, NOT publicly exposed |

### Access

Grafana is accessed via `kubectl port-forward` (same pattern as ArgoCD). For persistent access, expose via internal-only NLB reachable through the existing VPN. No public ALB — zero attack surface.

---

## Two-Tier Log Access

### How it works

Loki multi-tenancy separates logs by `X-Scope-OrgID` header. Alloy reads the `sensitive` field from each JSON log entry and routes to the correct tenant.

| Tenant | Content | S3 prefix | KMS key | IRSA role | Grafana access |
|--------|---------|-----------|---------|-----------|----------------|
| `general` | nginx, php-fpm general, consumers, k8s events, operators | `s3://magento-logs/general/` | KMS key A | `magento-stage-loki-general` | All users |
| `sensitive` | Magento logs tagged `"sensitive": true` (admin, PII, payments) | `s3://magento-logs/sensitive/` | KMS key B | `magento-stage-loki-sensitive` | Admin org only |

### Alloy routing logic

Alloy parses JSON logs and routes by the `sensitive` field:

```yaml
loki.process "route_by_sensitivity" {
  stage.json {
    expressions = { sensitive = "sensitive" }
  }
  stage.tenant {
    source   = "sensitive"
    label    = "tenant"
    value    = "{{ if eq .sensitive \"true\" }}sensitive{{ else }}general{{ end }}"
  }
}
```

Non-JSON logs (nginx, k8s events, operators) default to the `general` tenant.

### IRSA separation

Two Loki components (or a single Loki with two storage configs) with separate IRSA roles:
- General IRSA: `s3:GetObject`/`s3:PutObject` on `magento-logs/general/*` only
- Sensitive IRSA: `s3:GetObject`/`s3:PutObject` on `magento-logs/sensitive/*` only

The general Loki service account CANNOT read the sensitive prefix. A compromised general-tenant query cannot access sensitive logs.

---

## What to Collect

### Logs (Alloy -> Loki)

| Source | K8s labels for Loki | Tenant | Notes |
|--------|-------------------|--------|-------|
| nginx access logs | `component=nginx, color=blue/green` | general | Request tracing, latency, status codes |
| nginx error logs | `component=nginx, color=blue/green` | general | Config errors, upstream failures |
| php-fpm stdout (Magento general) | `component=php-fpm, color=blue/green` | general | Application logs, non-sensitive |
| php-fpm stdout (Magento sensitive) | `component=php-fpm, color=blue/green` | sensitive | Routed by `"sensitive": true` in JSON |
| php-fpm stderr (PHP errors) | `component=php-fpm, color=blue/green` | general | Fatals, warnings, notices |
| consumer logs | `component=consumer, color=blue/green` | general | Queue processing, failures |
| ArgoCD | `namespace=argocd` | general | Sync status, drift |
| Karpenter | `namespace=karpenter` | general | Node provisioning/termination |
| External Secrets Operator | `namespace=external-secrets` | general | Secret sync status |
| Kubernetes events | cluster-wide | general | Pod restarts, OOM kills, scheduling |

### Metrics (Alloy -> Prometheus)

| Metric | Source | Dashboard use |
|--------|--------|--------------|
| Container CPU/memory usage | kubelet cAdvisor (built into kube-prometheus-stack) | Pod resource usage, OOM detection |
| Node CPU/memory/disk | node-exporter DaemonSet (built into kube-prometheus-stack) | Node capacity, Karpenter scaling decisions |
| nginx connections, request rate | nginx stub_status module | Traffic volume, error rates |
| php-fpm active processes, queue | php-fpm /status page | Pool saturation, capacity |
| HPA current/desired/min/max replicas | kube-state-metrics (built into kube-prometheus-stack) | Scaling visibility, floor verification |
| Pod restart count | kube-state-metrics | Crash detection |
| Loki/Prometheus health | self-instrumentation | Observability of observability |

---

## Storage and Retention

All values configurable via `cluster/observability/values.yaml`.

| Component | Storage | Default retention | Configurable via |
|-----------|---------|------------------|------------------|
| Loki general | S3 (`magento-logs/general/`) | 90 days | `loki.limits_config.retention_period` |
| Loki sensitive | S3 (`magento-logs/sensitive/`) | 90 days | `loki.limits_config.retention_period` |
| Prometheus | EBS PVC 50Gi | 15 days | `prometheus.prometheusSpec.retention` |
| Grafana | EBS PVC 5Gi (dashboards, settings) | n/a (persistent) | — |

### Environment sizing

| Setting | Staging | Production |
|---------|---------|------------|
| Loki replicas | 1 (single binary mode) | 3 (read/write/backend) |
| Prometheus replicas | 1 | 2 (HA pair) |
| Alloy per node | 1 (DaemonSet) | 1 (DaemonSet) |
| Grafana replicas | 1 | 1 |
| Prometheus PVC | 20Gi | 50Gi |

---

## Grafana Configuration

### Access

- NOT exposed via public ALB
- Access via `kubectl port-forward svc/grafana -n observability 3000:80` or internal NLB via VPN
- Admin credentials stored in SSM (`/magento/{env}/grafana/admin_password`)
- Add to `argocd-access.sh`-style convenience script: `grafana-access.sh <MFA_CODE>`

### Data sources (auto-provisioned via ConfigMap)

| Name | Type | Tenant | Access control |
|------|------|--------|---------------|
| Loki (general) | Loki | `X-Scope-OrgID: general` | All users |
| Loki (sensitive) | Loki | `X-Scope-OrgID: sensitive` | Admin org only |
| Prometheus | Prometheus | — | All users |

### Pre-built dashboards (auto-provisioned)

1. **Cluster Overview** — node count, total CPU/memory, pod count by namespace
2. **Magento Blue/Green** — per-color deployment status, replica counts, HPA scaling, pod restarts
3. **Traffic** — nginx request rate by color, latency percentiles (p50/p95/p99), 4xx/5xx rates
4. **PHP-FPM** — active/idle processes, queue depth, slow requests, memory per worker
5. **Queue Consumers** — consumer pod status, restarts, log error rate
6. **Logs Explorer** — pre-filtered views by component (nginx, php-fpm, consumer) and color

---

## Docker Image Changes (for Magento team)

### Change 1: PHP-FPM config (`/etc/php-fpm.d/www.conf`)

Uncomment/add these lines so PHP errors reach container stderr:

```ini
catch_workers_output = yes
decorate_workers_output = no
php_admin_value[error_log] = /proc/self/fd/2
```

Without this, PHP fatals, warnings, and `error_log()` output go to `/dev/null`.

### Change 2: Magento Monolog — JSON to stdout

Add a module (or use `di.xml` override) that replaces Magento's default file-based Monolog handler with:
- **Formatter**: `JsonFormatter` — outputs structured JSON instead of plain text
- **Handler**: `StreamHandler('php://stdout')` — writes to container stdout instead of `var/log/*.log`

The JSON output must include a `sensitive` field:

```json
{"timestamp":"2026-04-05T12:00:00","level":"INFO","channel":"main","message":"Order placed","context":{"order_id":123},"sensitive":false}
{"timestamp":"2026-04-05T12:00:01","level":"INFO","channel":"admin","message":"Admin login","context":{"user":"john"},"sensitive":true}
```

### Change 3: Sensitivity tagging convention

Magento developers pass `['sensitive' => true]` in Monolog context for any log entry containing:
- PII (customer names, emails, addresses, phone numbers)
- Payment data (transaction IDs, card details, payment gateway responses)
- Admin panel actions (logins, config changes, user management)
- Authentication events (failed logins, password resets, token generation)

Default is `false` — if not specified, the log goes to the general tenant.

```php
// General (default) — goes to general tenant
$this->logger->info('Cache flushed');
$this->logger->info('Product saved', ['sku' => 'ABC-123']);

// Sensitive — goes to sensitive tenant
$this->logger->info('Order placed', ['order_id' => $id, 'email' => $email, 'sensitive' => true]);
$this->logger->info('Admin login', ['user' => $username, 'ip' => $ip, 'sensitive' => true]);
```

### Change 4: Remove file-based logging

Remove or stop writing to `var/log/*.log` files. They are:
- Lost on pod restart (ephemeral filesystem)
- Not collected by any log aggregator
- A disk pressure risk if the pod runs long enough

After the Monolog stdout handler is in place, the log files serve no purpose.

---

## Cluster Integration

### New directory: `cluster/observability/`

```
cluster/observability/
  values-loki.yaml         # Loki Helm values (S3 config, retention, tenants)
  values-prometheus.yaml   # kube-prometheus-stack Helm values (retention, PVC, scrape targets)
  values-alloy.yaml        # Alloy Helm values (log routing, sensitivity filter)
  grafana-dashboards/      # JSON dashboard definitions (auto-provisioned)
    cluster-overview.json
    magento-blue-green.json
    traffic.json
    php-fpm.json
    consumers.json
    logs-explorer.json
```

### Bootstrap integration (`cluster/ci/bootstrap-cluster.sh`)

Add 3 new steps after existing step 7:

```
Step 8:  Install Loki + Alloy (Helm: grafana/loki, grafana/alloy)
         - Create observability namespace
         - IRSA: loki-general, loki-sensitive service accounts
         - Deploy Loki in single-binary mode (staging) or distributed (prod)
         - Deploy Alloy DaemonSet with log routing config

Step 9:  Install kube-prometheus-stack (Helm)
         - Includes: Prometheus, node-exporter, kube-state-metrics, Grafana
         - Grafana admin password from SSM
         - Auto-provision data sources (Loki general, Loki sensitive, Prometheus)
         - Auto-provision dashboards from grafana-dashboards/

Step 10: Verify observability stack
         - Check all pods in observability namespace are Running
         - Verify Alloy is collecting logs (query Loki for recent entries)
         - Print Grafana access instructions
```

### Troubleshooting script

Add `cluster/scripts/useful-for-troubleshooting/grafana-access.sh`:
```bash
bash authenticate-to-kubectl.sh "$MFA_CODE"
GRAFANA_PASS=$(kubectl -n observability get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)
echo "Username: admin / Password: $GRAFANA_PASS"
echo "-> http://localhost:3000"
kubectl port-forward svc/grafana -n observability 3000:80
```

---

## Terraform Requirements (infra repo)

| Resource | Purpose |
|----------|---------|
| S3 bucket `magento-logs` | Loki long-term log storage |
| KMS key A (general) | Encrypt general tenant logs at rest |
| KMS key B (sensitive) | Encrypt sensitive tenant logs at rest — restricted key policy |
| IAM role `loki-general` | S3 access to `general/` prefix only |
| IAM role `loki-sensitive` | S3 access to `sensitive/` prefix only |
| SSM parameter `/magento/{env}/grafana/admin_password` | Grafana admin credentials |

S3 bucket policy must deny `loki-general` role from accessing `sensitive/*` prefix.

---

## Security Summary

| Concern | Mitigation |
|---------|------------|
| Grafana exposed to internet | NOT exposed. Port-forward or internal NLB via VPN only |
| Sensitive logs readable by general users | Loki multi-tenancy + separate IRSA roles + separate KMS keys |
| S3 bucket cross-tenant access | IAM policy denies general role from sensitive prefix |
| Grafana admin credentials | Stored in SSM, injected at deploy time (same pattern as DB/Redis) |
| Log data at rest | KMS encryption, separate keys per tenant |
| Log data in transit | In-cluster (pod-to-Loki) is cluster-internal; S3 uses HTTPS |

---

## Implementation Order

1. **Terraform** — S3 bucket, KMS keys, IAM roles, SSM parameter
2. **Helm values** — `cluster/observability/values-*.yaml` for Loki, Prometheus, Alloy
3. **Grafana dashboards** — JSON files in `cluster/observability/grafana-dashboards/`
4. **Bootstrap script** — steps 8-10 in `bootstrap-cluster.sh`
5. **Grafana access script** — `grafana-access.sh`
6. **Docker image changes** — php-fpm config + Monolog handler (Magento team)
7. **Architecture diagram** — update README mermaid to include observability layer
8. **Test on staging** — verify logs flow, dashboards work, tenant isolation holds

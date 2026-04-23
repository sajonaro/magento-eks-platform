# Magento Cron + Async Consumers Design Spec

Date: 2026-04-08

## Goal

Replace the broken stub `magento-consumer-{blue,green}` deployments and the
unused `magento-cron-deployment.yaml` stub with a single, supported, official
Magento mechanism for running both Magento's scheduled cron jobs and the queue
consumers that process async work. The result must be production-grade for the
expected stage and prod workloads, must not require per-consumer K8s plumbing,
and must use only documented Magento config — no shell wrappers, no
supervisord-on-K8s, no per-pod consumer logic.

The chosen approach is **C-full**: a single `magento-cron` Deployment that runs
`bin/magento cron:run` in a loop, with Magento's `cron_consumers_runner`
configured in `env.php` to dispatch all async consumers as part of normal cron
ticks.

---

## Current state (why we need this)

As of 2026-04-08, the platform has **zero functional async processing**. Three
related stubs were created during initial development and never finished:

| File | Status | Detail |
|---|---|---|
| `cluster/base/magento-consumer-deployment-blue.yaml` | Crash-loop stub | Created 2026-04-04 with `bin/magento queue:consumers:start --single-thread --max-messages=10000` — missing the required `<consumer>` positional argument. Container exits at parse-time before any AMQP work. |
| `cluster/base/magento-consumer-deployment-green.yaml` | Crash-loop stub | Same as blue. 177 restarts over 15h on 2026-04-08, only because the deploy script's step 3/6 only validates php-fpm rollout, not consumer rollout. |
| `cluster/base/magento-cron-deployment.yaml` | Echo stub, not deployed | `command: ["/bin/sh", "-c", "while true; do echo 'Cron running...'; sleep 60; done"]` — does nothing Magento-related. Not in `cluster/base/kustomization.yaml` so it's never even applied to the cluster. |

Magento's queue framework declares **22 consumers** across `vendor/magento/module-{catalog,inventory*,import-export,media-*,sales-rule,async-config,product-alert}` and `vendor/mollie/magento2`. None of them have ever run on this stage. Anything async-dispatched (bulk admin operations, image resize jobs, async webapi requests, inventory cleanup) silently queues forever or falls back to synchronous execution depending on the calling code path.

As a stop-gap, on 2026-04-08 the consumer deployments were pinned to `replicas: 0` in the overlay (`stage-disable-broken-consumers-add-cron-design`). This stops the visible crash signal but does not address the root cause.

---

## Architecture (C-full)

```
                     ┌──────────────────────────────┐
                     │  magento-cron Deployment      │
                     │  (replicas: 1, singleton)     │
                     │                              │
                     │  while true; do              │
                     │    bin/magento cron:run      │
                     │    sleep 60                  │
                     │  done                        │
                     └──────────────┬───────────────┘
                                    │
                  ┌─────────────────┼──────────────────┐
                  │                 │                  │
                  ▼                 ▼                  ▼
       ┌─────────────────┐  ┌──────────────────┐  ┌─────────────────┐
       │ default cron    │  │ consumers_runner │  │ ~50 other       │
       │ jobs (indexer,  │  │ cron job         │  │ Magento cron    │
       │ catalog rule,   │  │                  │  │ jobs (newsletter│
       │ price update)   │  │ forks consumer   │  │ , sitemap, etc.)│
       └─────────────────┘  │ processes per    │  └─────────────────┘
                            │ env.php config   │
                            └────────┬─────────┘
                                     │
                       ┌─────────────┴─────────────┐
                       │ bin/magento queue:        │
                       │ consumers:start <name>    │
                       │ --max-messages=N          │
                       │ --single-thread           │
                       └─────────────┬─────────────┘
                                     │
                                     ▼
                 ┌────────────────────────────────────┐
                 │ Amazon MQ (RabbitMQ broker)        │
                 │ b-44d50420-...mq.[REGION].on.aws  │
                 │ AMQPS:5671 — TLS                   │
                 └────────────────────────────────────┘
```

### How `cron_consumers_runner` works

The `Magento\MessageQueue\Model\Cron\ConsumersRunner` class is registered as a
cron job named `consumers_runner` in
`vendor/magento/module-message-queue/etc/crontab.xml`. It runs every minute as
part of a normal cron tick. Each minute it does:

1. Reads the `cron_consumers_runner` block from `env.php`.
2. For each consumer in the `consumers` list (or all consumers if the list is
   empty), checks whether a process is already running by inspecting
   `var/<consumer-name>.pid`.
3. If no process exists for that consumer, forks a child process running
   `bin/magento queue:consumers:start <name> --max-messages=<N> --single-thread`.
4. The child process consumes up to `<N>` messages, then exits.
5. On the next cron tick, the cycle repeats.

The maximum restart latency for a crashed consumer is therefore **one cron
tick (~60 seconds)**, and the maximum staleness of consumers is the time it
takes to drain `max_messages`.

### Why one cron pod, not blue/green

Cron is a singleton service. There is exactly one schedule of jobs for the
Magento store, regardless of which color is serving live traffic. Running two
cron pods would double-execute every job, send duplicate emails, and create
duplicate index records — the framework's PID-file lock prevents *consumer*
double-starts but not *job* double-starts.

The cron pod is therefore **non-color-aware**. It mounts the same env.php
secret as the currently-active color via a stable Secret name (see "Open
question: env.php source for cron" below).

---

## Implementation steps

### 1. Rewrite `cluster/base/magento-cron-deployment.yaml` as a real cron pod

Replace the echo stub with a real Magento cron deployment.

Required attributes:
- `replicas: 1` (singleton)
- `image: 123456789012.dkr.ecr.eu-central-1.amazonaws.com/magento/app:<tag>` — same image as php-fpm
- Image tag managed by `update-image-tag.sh` like other deployments (add a `# CRON_TAG` marker)
- `command: ["/bin/sh", "-c", "while true; do bin/magento cron:run; sleep 60; done"]`
- `volumeMounts`:
  - `env.php` Secret mounted at `/var/www/html/app/etc/env.php` (subPath, readOnly) — see open question below
  - `var/` as an `emptyDir` for PID files and consumer state (NOT shared, not persistent — every pod restart resets the locks, which is intentional)
- `resources`:
  - `requests`: 256Mi memory, 100m cpu
  - `limits`: 1Gi memory, 1 cpu (cron + consumer dispatch can spike during bulk operations)
- `livenessProbe`: shell exec checking that the cron process group has run within the last 5 minutes (write a heartbeat file from the loop)
- `securityContext.fsGroup: 33` (www-data, same as php-fpm)
- `serviceAccountName: magento` (same as other Magento workloads — IRSA already wired for S3 media if any cron job touches it)
- `imagePullSecrets: [{name: ecr-registry}]`
- Standard labels: `component: cron`, `app: magento`

### 2. Add `magento-cron-deployment.yaml` to `cluster/base/kustomization.yaml`

Currently the file exists in the repo but is **not** referenced from
`cluster/base/kustomization.yaml`'s `resources:` list. One-line addition.

### 3. Add `cron_consumers_runner` config to `cluster/configs/env.php.template`

Add this block at the appropriate top-level position (alongside `'cache'`,
`'queue'`, `'session'`):

```php
'cron_consumers_runner' => [
    'cron_run' => true,
    'max_messages' => 1000,
    'consumers' => [],          // empty = run ALL declared consumers
    'multiple_processes' => [],
],
```

`cron_run => true` enables the dispatcher (default is also true but explicit is
better). `max_messages` is the per-batch ceiling — each consumer process exits
after this many messages and the next cron tick spawns a fresh one. Empty
`consumers` list means "all 22 consumers declared in queue_consumer.xml files"
which is the desired behavior. `multiple_processes` is for declaring how many
parallel workers to run for high-throughput consumers; leave empty for now.

The `KNOWN_PLACEHOLDERS` set in `cluster/ci/patch_env_php.py` does not need an
update — there are no new substitutable placeholders, just static config.

### 4. Pin cron image tag in the overlay

Add to `cluster/overlay/kustomization.yaml`'s `images:` block:

```yaml
- name: magento-cron
  newName: 123456789012.dkr.ecr.eu-central-1.amazonaws.com/magento/app
  newTag: php-36d8ba5f   # CRON_TAG
```

### 5. Teach `update-image-tag.sh` about the cron image marker

Add a third `sed` block alongside the existing nginx and consumer tag updates,
keyed on `# CRON_TAG`. The cron image tag should match the active color's php-
fpm tag (the cron pod runs the same Magento code as php-fpm).

### 6. Remove the broken consumer infrastructure

After verifying cron-driven consumers work end-to-end:

- Delete `cluster/base/magento-consumer-deployment-blue.yaml`
- Delete `cluster/base/magento-consumer-deployment-green.yaml`
- Remove both from `cluster/base/kustomization.yaml`
- Remove the `magento-consumer-blue` and `magento-consumer-green` images and
  patches from `cluster/overlay/kustomization.yaml`
- Remove the consumer image tag updates from `update-image-tag.sh`
- Delete the `magento-consumer-{blue,green}-hpa` blocks from `cluster/base/hpa.yaml`
  (kustomize will then clean up the HPAs from the cluster on next ArgoCD sync)
- Remove the `magento-mq-consumer` IRSA setup line from
  `cluster/ci/bootstrap-cluster.sh:146` (left over from the SQS-era design,
  no longer needed since cron pod uses the regular `magento` service account)

This is intentionally a separate cleanup step — do it AFTER the cron pod is
verified working in stage, NOT in the same MR as the cron rollout. Reverting
a cleanup MR is easier than reverting a "do the new thing AND remove the old
thing" MR if cron turns out to have a problem.

---

## Open questions / decisions to make before implementation

### Q1. env.php source for cron

The cron pod needs the same DB / Redis / MQ credentials as php-fpm. There
are two ways to get them:

| Option | Mount | Pros | Cons |
|---|---|---|---|
| **A: Mount the active color's secret** | Symlink-like: deploy script updates a stable secret name `magento-env-php-active` to mirror whichever color is live | Single secret, cron always sees current active config | Adds a "promote env.php to active" step to switch-traffic.sh |
| **B: Mount the green secret always** | `secretName: magento-env-php-green` hard-coded | Simple, no script change | Cron runs against green's credentials even when blue is live, which is fine because they're identical, but it's a footgun if they ever diverge |
| **C: Cron pod reads SSM directly** | Cron container does its own `aws ssm get-parameter` calls + env.php render at startup | No K8s secret coupling | Duplicates the deploy script logic; cron pod startup time grows by an SSM round trip |

**Recommendation: A.** Implement a stable `magento-env-php-active` Secret in
`switch-traffic.sh` that mirrors the active color's secret. Cron mounts that.

### Q2. What `max_messages` per consumer?

`1000` is a sensible default for most consumers. Some consumers may need
higher (image resize: 5000, async.operations.all: 10000) and some lower (any
consumer that does expensive per-message DB writes: 100). Tune after observing
real workload.

### Q3. Should we configure `multiple_processes` for any consumer?

Default is one process per consumer. The `multiple_processes` map in
`cron_consumers_runner` lets you declare e.g. `'media.storage.catalog.image.resize' => 4`
to run 4 parallel image-resize workers. Don't set this on first rollout — wait
to see real backlog metrics, then increase only the bottleneck consumers.

### Q4. Cron pod placement

Cron is a singleton. Should it have:
- A node selector / tolerations to land on a specific node pool?
- A PodDisruptionBudget?
- A preferred-during-scheduling anti-affinity from php-fpm pods?

**Recommendation: none of the above for first rollout.** Single replica means
PDB has nothing to protect; node selectors are premature optimization without
known cost data. Add later if cron CPU/memory turns out to be noisy enough to
disrupt php-fpm pods sharing a node.

---

## Pre-implementation audit checklist

Before merging the implementation MR, verify the following — turning on Magento
cron means **all 50+ scheduled jobs start running**, not just `consumers_runner`.

### Email-sending jobs (the highest-risk category)

Magento has cron jobs that send real emails:

- `newsletter_send_all` — dispatches the entire newsletter queue
- `sales_email_*` — order/shipment/invoice emails
- `customer_visitor_log_clean` — usually safe but check
- `wishlist_share_send` — shares wishlists
- `paypal_fetch_settlement_reports` — pulls PayPal settlements (writes to DB)
- Mollie / Braintree / etc. third-party module cron jobs

**Action**: before enabling cron, audit the `cron_schedule` table on stage to
see what's pending, and audit `newsletter_subscriber` and `sales_*_grid` for
test emails. If the DB has been freshly seeded from prod or contains real
addresses, **temporarily set `system/smtp/disable = 1`** in the admin or via
DB before the first cron run.

### Catalog/index/cache jobs

- `catalog_product_alert` — sends price/stock alert emails (covered above)
- `catalog_product_frontend_actions_flush` — DB cleanup, safe
- `catalog_index_refresh_price` — recompute prices, safe but CPU-heavy on
  large catalogs (currently catalog is empty so this is instant)
- `catalogrule_apply_all` — apply catalog rules, safe
- `cleanup_*` — cache and tmp cleanup, safe

### Consumer dispatch (the actual goal)

- `consumers_runner` — this is what we're trying to enable. Should fork one
  process per declared consumer per minute.

### Other jobs that may surprise you

- `analytics_collect_data` — sends usage data to Magento BI cloud
  (PII concerns; disable via admin)
- `magento_marketing_*` — sends data to Magento Cloud marketing
- `outdated_authentication_failures_cleanup` — safe
- `system_backup` — runs DB/media backups if enabled in admin (check status)

**Action**: before merging the cron MR, run `bin/magento cron:run` ONCE
manually inside an interactive pod, observe what fires, fix any surprises,
THEN deploy the cron pod. The `cron:run` command without arguments runs the
"default" group only — most of the dangerous stuff is in there. Some scary
jobs are in the "index" group which is run separately. Test both.

---

## Risks and mitigations

### Risk 1: Cron pod becomes a single point of failure for all queue work

**Mitigation**: K8s deployment with `replicas: 1`. If the pod dies,
kubernetes restarts it within seconds. Liveness probe ensures unresponsive
pods are killed. The longest queue work can be delayed is one cron tick after
restart (~60s).

### Risk 2: A misbehaving consumer can OOM the cron pod and take down all consumers

**Mitigation**: Memory limits (1Gi). If a single consumer balloons memory, the
pod is OOMKilled and restarted. The bad consumer will run again on the next
tick but `--max-messages=1000` bounds its blast radius.

### Risk 3: Logs from all 22 consumers + 50 cron jobs interleave in one stream

**Mitigation**: Use the in-cluster observability stack (see
`2026-04-05-observability-design.md`) to filter Loki by consumer name in the
log entry. Magento logs each consumer dispatch with its name in the prefix.

### Risk 4: Restart latency on a crashed consumer is up to 60s (the next cron tick)

**Mitigation**: Acceptable for current workloads. Inventory and image resize
queues are not real-time-critical; admins can wait a minute. If a real-time
consumer is added later, that specific consumer can be promoted to its own
K8s deployment (Option A from the original analysis) without affecting the
rest. The cron pod's `multiple_processes` config also lets you keep N
workers warm for high-throughput consumers, reducing the per-message cold
start overhead.

### Risk 5: Cron enables jobs that send real emails to test data

**Mitigation**: see "Pre-implementation audit checklist" above. Disable SMTP
or scrub email addresses before first cron run on stage if there's any doubt
about the email content of the DB.

### Risk 6: Two cron pods accidentally exist (e.g. during rollout)

**Mitigation**: K8s deployment `strategy: Recreate` (not RollingUpdate) on the
cron deployment. This ensures the old cron pod is fully terminated before the
new one starts. RollingUpdate would briefly run both, double-firing every job.

---

## Success criteria

After implementation, the following must all be true:

1. `kubectl get deploy magento-cron` shows `1/1` ready, no restarts
2. `kubectl logs deploy/magento-cron --tail=200` shows `bin/magento cron:run`
   completing once per minute, with consumer dispatches visible
3. `kubectl exec deploy/magento-cron -- bin/magento queue:consumers:list` shows
   all 22 consumers (this command works because cron pod has the same env.php
   as the main app)
4. `mysql ... -e "SELECT job_code, status, executed_at FROM cron_schedule
   ORDER BY executed_at DESC LIMIT 50"` shows recent jobs with `success`
   status, not `error` or `missed`
5. Run a deliberate async operation from admin (e.g., bulk attribute update on
   any product), confirm it processes within ~2 minutes (one cron tick to
   spawn the consumer + processing time)
6. `var/log/system.log` and `var/log/exception.log` show no recurring errors
   from cron jobs

---

## Alternatives considered

| Option | Why rejected |
|---|---|
| **A: One K8s deployment per consumer (22 deployments)** | Cleanest and most scalable but ~22 × (blue+green) = 44 pods minimum, each with its own image pull and bootstrap cost. Overkill for stage and current prod traffic. Defer until per-consumer scaling is actually needed. |
| **B: One pod, shell wrapper running all consumers as background processes** | Simplest, but officially recommended against by Magento docs. Failure of the wrapper kills all consumers. No PID-file lock, so a stuck consumer doesn't get auto-restarted. Hard to debug. |
| **C-narrow: Cron pod that only runs `queue:consumers:start` in a loop, NOT `cron:run`** | Loses the rest of Magento's cron framework — newsletter dispatch, catalog reindex schedules, etc. Functionally a slightly cleaner version of B. If the only goal is "make consumers work" and we have an independent solution for the rest of cron, this might be right; today we don't, so C-full wins. |
| **D: Scale consumers to 0, defer architecture decision** | This is what's happening today as a stop-gap (see the overlay comment). It's the right SHORT-term move because it stops the misleading crash signal, but it leaves async processing broken indefinitely. C-full is the planned medium-term fix. |

---

## Out of scope for this design

- **Karpenter spot-interruption SQS queue.** The Karpenter v1.x IAM policy
  references an interruption queue at
  `arn:aws:sqs:eu-central-1:123456789012:magento-stage` that does not
  exist in terraform. Spot interruption handling is silently disabled.
  Separate ticket; NOT a queue framework concern.
- **Magento Page Builder content editing queue.** Not currently used.
- **Karpenter / cluster autoscaler interaction with cron pod.** Cron is a
  singleton with low resources; no autoscaling interaction expected.
- **HPA on cron.** Cron is singleton — no HPA. Period.

---

## File-by-file change list (estimated diff size)

| File | Operation | Lines |
|---|---|---|
| `cluster/base/magento-cron-deployment.yaml` | rewrite | ~50 |
| `cluster/base/kustomization.yaml` | add 1 line to resources | 1 |
| `cluster/configs/env.php.template` | add `cron_consumers_runner` block | ~6 |
| `cluster/overlay/kustomization.yaml` | add `magento-cron` image entry | ~3 |
| `cluster/ci/update-image-tag.sh` | add `# CRON_TAG` sed block | ~6 |
| `cluster/ci/switch-traffic.sh` | manage `magento-env-php-active` Secret (Q1 option A) | ~10 |

**Total: roughly 75 lines added, 0 removed.** A second cleanup MR removes the
broken consumer deployments after verification (~150 lines removed across
6 files).

Estimated implementation time: **3–4 hours** for the rollout MR + **1 hour**
for the cleanup MR + **1–2 hours** of pre-implementation audit (cron job
inventory, SMTP gate, queue draining test). Total **5–7 hours** of focused
work, plus a deliberate quiet-window deploy to minimize blast radius.

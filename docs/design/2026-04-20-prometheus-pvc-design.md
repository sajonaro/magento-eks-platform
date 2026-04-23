# Prometheus Persistent Storage (EBS-Backed PVC)

Date: 2026-04-20

## Goal

Replace the emptyDir TSDB volume used by the staging Prometheus instance
with an EBS-backed PVC so that scraped metrics survive pod restarts and the
declared 15-day retention is actually honored.

Today Prometheus stores its TSDB on an emptyDir and loses everything on
every pod restart — the "1–2 days of data" symptom the user reported is
simply how long the current pod has been up, not a retention setting. This
spec makes 15 days of history real.

This spec is written to be implemented by a plan (and then by an executor)
as an isolated change on a feature branch cut from `origin/stage`, opened
as an MR against `stage` in parallel to the nginx JSON logs spec.

---

## Current state

1. **Chart & release.** kube-prometheus-stack (Helm chart
   `prometheus-community/kube-prometheus-stack`), deployed under release
   name `prometheus` into the `observability` namespace via
   `cluster/ci/bootstrap-cluster.sh`. Values file:
   `cluster/observability/values-prometheus.yaml`. Grafana is a subchart of
   the same release.

2. **Storage today.**
   `values-prometheus.yaml` has the PVC block commented out with the note
   *"No EBS CSI driver — disable PVC for now."* Prometheus therefore falls
   back to the chart's default emptyDir for `/prometheus`. The pod name the
   user inspected — `prometheus-prometheus-kube-prometheus-prometheus-db`
   — showed `EmptyDir` for the TSDB mount, confirming this.

3. **Retention setting is a lie.**
   `prometheusSpec.retention: 15d` is set in the values, but retention only
   bounds what Prometheus keeps when storage is durable; on emptyDir the
   effective retention is `pod_uptime`.

4. **CSI driver status is unknown.**
   The values-file comment is from an earlier bootstrap. Whether the EKS
   EBS CSI addon has since been installed on this cluster has not been
   verified in-session (kubectl auth kept expiring during brainstorming).
   The plan must verify this before it edits values; see the preflight
   section below.

5. **Other observability components do not need PVCs.**
   Loki is S3-backed; Alloy is a DaemonSet; Grafana uses emptyDir
   intentionally (dashboards are shipped via ConfigMaps + sidecar, not
   persisted locally). This spec addresses **only Prometheus**.

---

## Architecture

### Preflight (plan step 1, blocking)

Before any values edit, verify the cluster-level prerequisites:

```bash
kubectl get csidriver ebs.csi.aws.com
kubectl get sc
```

Two possible outcomes:

| Outcome | Action |
|---|---|
| `ebs.csi.aws.com` CSIDriver exists **and** a `gp3` (or `gp2`) StorageClass is present | Proceed to values edit. |
| CSI driver missing, **or** no suitable StorageClass | **Stop.** Installing the EKS EBS CSI addon requires IAM changes (IRSA role, EKS addon) which live in the `magento-infrastructure` (Terragrunt) repo, not here. The plan surfaces this as a blocking precondition to the user; this repo's MR is held until that infra work lands. |

If only the CSIDriver is present but no suitable StorageClass exists, the
plan creates a minimal `gp3` StorageClass in `cluster/observability/` as
part of this same change:

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp3
  annotations:
    storageclass.kubernetes.io/is-default-class: "false"
provisioner: ebs.csi.aws.com
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Delete
parameters:
  type: gp3
  encrypted: "true"
```

`WaitForFirstConsumer` is important on multi-AZ EKS — it defers volume
creation until the pod lands, so the EBS AZ matches the node AZ. `Delete`
reclaim policy is correct for staging (we accepted losing data on cutover;
we can accept losing it on later teardown too).

### Values change

In `cluster/observability/values-prometheus.yaml`, replace the commented
PVC block with an active one:

```yaml
prometheus:
  prometheusSpec:
    retention: 15d
    storageSpec:
      volumeClaimTemplate:
        spec:
          storageClassName: gp3
          accessModes: [ReadWriteOnce]
          resources:
            requests:
              storage: 15Gi
```

Sizing rationale (inline comment):

```yaml
# 15Gi @ 15d retention assumes ~1 GB/day ingestion for the current
# scrape targets (kube-state-metrics, node-exporter, Prometheus self,
# a handful of ServiceMonitors). This is tight — no headroom. gp3
# supports online resize if ingestion grows; add a disk-usage alert
# as a follow-up.
```

No other keys in the values file change. Grafana persistence stays
disabled. Alertmanager stays disabled.

### Rollout

`cluster/ci/bootstrap-cluster.sh` already contains the
`helm upgrade --install prometheus ... -f values-prometheus.yaml`
invocation. Re-run that step (or the full bootstrap; it is idempotent for
this component) against the staging cluster. The `StatefulSet` controller
reconciles the change: the running Prometheus pod is terminated, a new pod
is scheduled, a new PVC is bound via the volumeClaimTemplate, the new pod
starts on the empty EBS volume, scraping resumes.

Existing TSDB data on the emptyDir is **discarded** — this was explicitly
accepted during brainstorming (the 1–2 days of data on hand aren't worth
the fragility of a tar-snapshot-then-restore dance on stage).

Downtime during cutover: ~60–90s of missing samples while the new pod
starts. Acceptable on stage.

### ServiceMonitor / PodMonitor wiring

No change. The values already set
`serviceMonitorSelectorNilUsesHelmValues: false` and the podMonitor
equivalent, so any ServiceMonitor / PodMonitor in any namespace is picked
up. New scrape targets added after this change write to the PVC without
further work.

---

## Rollback

1. Revert the commit (restores commented PVC block).
2. Re-run the bootstrap helm upgrade step with the old values.
3. StatefulSet reconciles: the active Prometheus pod is replaced by one
   using the chart's default emptyDir. The PVC remains in the cluster
   (Retain would keep the volume; our `Delete` reclaim policy means
   deleting the PVC deletes the EBS volume).
4. If you also want to destroy the PVC: `kubectl delete pvc
   prometheus-prometheus-kube-prometheus-prometheus-db-0 -n observability`.

Rollback loses any metrics collected after the cutover — same trade-off as
the cutover itself, just in the other direction.

---

## Verification (evidence before marking done)

Every item must be demonstrated, not asserted:

1. **PVC is bound.**
   `kubectl -n observability get pvc` must show a PVC named something like
   `prometheus-prometheus-kube-prometheus-prometheus-db-0` in `Bound`
   state, `CAPACITY 15Gi`, `STORAGECLASS gp3`.

2. **Volume is actually EBS.**
   `kubectl -n observability describe pvc <name> | grep VolumeName` →
   `pvc-<uuid>`; `kubectl describe pv pvc-<uuid> | grep -A3 'Source'`
   must show CSI provider `ebs.csi.aws.com`.

3. **Pod uses the PVC, not emptyDir.**
   `kubectl -n observability describe pod prometheus-prometheus-kube-prometheus-prometheus-0 | grep -A5 prometheus-db`
   must show `ClaimName: prometheus-prometheus-kube-prometheus-prometheus-db-0`
   (no `EmptyDir`).

4. **Prometheus is Ready.**
   `kubectl -n observability port-forward svc/prometheus-kube-prometheus-prometheus 9090:9090 &`
   then `curl -s localhost:9090/-/ready` → `Prometheus Server is Ready.`

5. **Scraping works.**
   `curl -s 'localhost:9090/api/v1/query?query=up' | jq '.data.result | length'`
   must return > 0 within 60s of the pod becoming Ready.

6. **Durability test — the whole point of this change.**
   Delete the pod:
   `kubectl -n observability delete pod prometheus-prometheus-kube-prometheus-prometheus-0`
   Wait for the new pod to become Ready (~60s). Then:
   `curl -s 'localhost:9090/api/v1/query?query=up[10m]' | jq '.data.result[0].values | length'`
   must return a number that includes samples from **before the pod
   delete**. If the count corresponds only to post-restart samples, the
   PVC is not doing its job and the task is not done.

7. **Grafana still works.**
   Port-forward Grafana, load the cluster-overview / nodes /
   kube-state dashboards. They must render with no empty-data panels.
   (They were working before via emptyDir; they should stay working.)

If any of these fails, the task is not done — the fix is the task, not a
follow-up.

---

## Out of scope

- **EBS CSI addon installation** itself. If preflight shows it's missing,
  this spec hard-stops and a separate infra-repo task is created. This is
  not a "we'll do both" spec — keeping it narrow keeps the MR reviewable
  and the Magento platform branch cadence uncoupled from Terragrunt
  changes.
- **Loki WAL PVC.** Same root cause (emptyDir) but Loki is S3-backed for
  chunks and its WAL on emptyDir is less painful — separate ticket.
- **Grafana persistence.** Dashboards are ConfigMap-driven, users are SSO
  or recreated on restart; persisting Grafana's sqlite is not needed and
  is its own design decision.
- **Disk-usage alerting.** 15Gi at ~1 GB/day is tight. An alert (`node
  filesystem usage > 80% on the prometheus-db PV`) is a clear follow-up;
  tracked separately so this spec does not grow.
- **Longer retention / bigger volume.** 15d / 15Gi is an explicit "stage"
  choice; prod sizing is a prod-spec conversation.

---

## Dependencies

- **Potentially blocking:** EBS CSI driver present on the cluster. Plan
  preflight step makes this explicit; if missing, the MR is held and an
  infra-repo task is opened.
- **Independent of:** the nginx JSON logs spec
  (`2026-04-20-nginx-json-access-logs-design.md`). The two can merge in
  either order.

# Karpenter — Node Autoscaling for Magento Blue/Green Deployments

## What

[Karpenter](https://karpenter.sh/) watches for **Pending pods** and automatically provisions EC2 instances to satisfy their resource requests — typically within 30–60 seconds. When nodes become empty, Karpenter terminates them automatically (consolidation).

**Karpenter controls:** EC2 nodes (underlying VMs)
**Karpenter does NOT control:** pod replica counts, Deployments, or anything application-level

| File | Purpose |
|------|---------|
| `ec2nodeclass.yaml` | How to launch EC2 instances (AMI, subnets, security groups, IAM role) |
| `nodepool.yaml` | Which instances are allowed, resource limits, consolidation policy |

---

## Why: the blue/green capacity problem

During a deployment both colors run simultaneously (old active + new idle being rolled out), which can double pod count. With a fixed node group, extra pods go **Pending**. Karpenter detects this and provisions new nodes within ~60s. After `scale-inactive-to-zero` removes the idle color, nodes drain and Karpenter terminates them.

**Result:** zero manual node management, no wasted capacity, deployments never block on node availability.

---

## Human-in-the-loop: your control is fully preserved

Karpenter only reacts to:
1. **Pods go Pending** → Karpenter adds a node
2. **Nodes become empty/underutilized** → Karpenter removes the node (after `consolidateAfter: 60s`)

The blue/green workflow stays fully manual:

```
1. CI: update-image-of-idle-deployment  → idle color scales up → Karpenter provisions nodes if needed
2. *** YOU verify at stg-magento-<idle>.example.com ***     ← human gate
3. *** YOU run switch-traffic CI job ***                   ← human gate
4. *** YOU run scale-inactive-to-zero CI job ***           ← human gate
5. Idle pods terminate → nodes drain → Karpenter removes empty nodes
```

---

## Configuration

### EC2NodeClass (`ec2nodeclass.yaml`)

- **AMI family:** `AL2023` (EKS-optimised Amazon Linux)
- **IAM role:** `$KARPENTER_NODE_ROLE` (injected at bootstrap via `envsubst`, default: `magento-stage-karpenter-node`)
- **Subnet / security group discovery:** tag `karpenter.sh/discovery: <CLUSTER_NAME>` — Terraform must apply this tag

### NodePool (`nodepool.yaml`)

- **Architecture / OS:** `amd64` / `linux`
- **Capacity types:** `spot` (preferred) + `on-demand` (fallback)
- **Instance types:** `t3.large`, `t3.xlarge`, `m5.large`, `m5.xlarge`, `m6i.large`, `m6i.xlarge`
- **Limits:** 20 vCPU / 80 Gi memory (hard cap)
- **Consolidation:** `WhenEmptyOrUnderutilized`, `consolidateAfter: 60s`

---

## Installation (bootstrap-cluster.sh)

Karpenter is installed in `bootstrap-cluster.sh` as part of the one-time cluster setup:

1. Helm chart installed from `oci://public.ecr.aws/karpenter/karpenter` into the `karpenter` namespace
2. Reuses the pre-created `karpenter` service account (IRSA annotation → `magento-stage-karpenter-irsa`)
3. `KARPENTER_NODE_ROLE` and `CLUSTER_NAME` substituted into manifests via `envsubst`

### Required AWS prerequisites (Terraform side)

| Resource | Required |
|----------|---------|
| Private subnets | tag `karpenter.sh/discovery = <CLUSTER_NAME>` |
| Node security group | tag `karpenter.sh/discovery = <CLUSTER_NAME>` |
| IAM instance profile | name matches `KARPENTER_NODE_ROLE` |
| SQS interruption queue | named `<CLUSTER_NAME>` (handles Spot interruption notices) |
| Karpenter IRSA role | `<CLUSTER_NAME>-karpenter-irsa` |

### Overriding defaults

```bash
export KARPENTER_VERSION="1.2.0"
export KARPENTER_NODE_ROLE="my-custom-node-role"
export AWS_REGION="us-east-1"
./cluster/ci/bootstrap-cluster.sh staging

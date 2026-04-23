#!/bin/bash
# Bootstrap a fresh EKS cluster with ArgoCD and Magento application.
#
# Usage (from CI or locally):
#   ./bootstrap-cluster.sh [staging|production]   # defaults to staging
#
# Prerequisite: kubectl must already point at the target cluster (CI sets this up
# via OIDC auth before calling this script).
#
# All IRSA role ARNs default to staging values and can be overridden via env vars.

set -euo pipefail

# ── Configuration ─────────────────────────────────────────────────────────────

ENVIRONMENT=${1:-staging}
AWS_REGION=${AWS_REGION:-eu-central-1}
AWS_ACCOUNT_ID=${AWS_ACCOUNT_ID:-123456789012}
ECR_REPO=${ECR_REPO:-${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com/magento/app}
ECR_REGISTRY=${ECR_REGISTRY:-${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com}
KARPENTER_VERSION=${KARPENTER_VERSION:-1.9.0}
# ALB controller 3.2.2 regressed on VPC auto-discovery (IMDS timeout); stay
# on 3.1.0 until that's fixed upstream or we wire --set vpcId explicitly.
ALB_CHART_VERSION=${ALB_CHART_VERSION:-3.1.0}
# Loki / Alloy / kube-prometheus-stack chart versions are pinned in
# cluster/argocd/observability-*.yaml (ArgoCD manages those charts now).

# IRSA role ARNs — override via environment variables for production
IRSA_PREFIX="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${CLUSTER_NAME:-magento-stage}"
ALB_CONTROLLER_ROLE_ARN=${ALB_CONTROLLER_ROLE_ARN:-${IRSA_PREFIX}-alb-controller}
ARGOCD_IRSA_ROLE_ARN=${ARGOCD_IRSA_ROLE_ARN:-${IRSA_PREFIX}-argocd-irsa}
EXTERNAL_SECRETS_IRSA_ROLE_ARN=${EXTERNAL_SECRETS_IRSA_ROLE_ARN:-${IRSA_PREFIX}-external-secrets-irsa}
KARPENTER_IRSA_ROLE_ARN=${KARPENTER_IRSA_ROLE_ARN:-${IRSA_PREFIX}-karpenter-irsa}
MAGENTO_S3_IRSA_ROLE_ARN=${MAGENTO_S3_IRSA_ROLE_ARN:-${IRSA_PREFIX}-magento-s3-irsa}
MQ_CONSUMER_IRSA_ROLE_ARN=${MQ_CONSUMER_IRSA_ROLE_ARN:-${IRSA_PREFIX}-mq-consumer-irsa}
LOKI_IRSA_ROLE_ARN=${LOKI_IRSA_ROLE_ARN:-${IRSA_PREFIX}-loki-irsa}

# IAM role name (not ARN) for Karpenter-provisioned EC2 nodes (instance profile, not IRSA).
# Requires: AmazonEKSWorkerNodePolicy, AmazonEKS_CNI_Policy, AmazonEC2ContainerRegistryReadOnly.
KARPENTER_NODE_ROLE=${KARPENTER_NODE_ROLE:-${CLUSTER_NAME:-magento-stage}-karpenter-node}

# Derive cluster name from kubeconfig context (EKS context: arn:aws:eks:<region>:<account>:cluster/<name>)
CLUSTER_NAME=$(kubectl config current-context | awk -F/ '{print $NF}')

echo "========================================"
echo " Bootstrapping ${ENVIRONMENT} cluster"
echo " Cluster: $CLUSTER_NAME"
echo "========================================"

# ── Helper: create namespace + service account + IRSA annotation ──────────────
# Usage: irsa_setup <namespace> <service-account> <role-arn>
irsa_setup() {
  local ns="$1" sa="$2" role="$3"
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
  kubectl create serviceaccount "$sa" -n "$ns" --dry-run=client -o yaml | kubectl apply -f -
  kubectl annotate serviceaccount "$sa" -n "$ns" \
    eks.amazonaws.com/role-arn="$role" --overwrite
  echo "  ✓ $ns/$sa → $role"
}

# ── Step 1: Wait for a worker node to be Ready ────────────────────────────────

echo ""
echo "→ [1/10] Waiting for worker nodes..."
NODE_TIMEOUT=300
ELAPSED=0
INTERVAL=15
while true; do
  READY=$(kubectl get nodes --no-headers 2>/dev/null | grep -c " Ready" || true)
  [[ "$READY" -ge 1 ]] && { echo "  ✓ $READY node(s) Ready"; kubectl get nodes; break; }
  if [[ "$ELAPSED" -ge "$NODE_TIMEOUT" ]]; then
    echo "ERROR: No Ready nodes after ${NODE_TIMEOUT}s"
    kubectl get nodes -o wide || true
    exit 1
  fi
  echo "  waiting... (${ELAPSED}s / ${NODE_TIMEOUT}s, ${READY} ready)"
  sleep "$INTERVAL"; ELAPSED=$((ELAPSED + INTERVAL))
done

# ── Step 2: Install ArgoCD ────────────────────────────────────────────────────

echo ""
echo "→ [2/10] Installing ArgoCD..."
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
# server-side apply avoids annotation-size limits on CRDs; --force-conflicts handles re-runs
kubectl apply --server-side --force-conflicts -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

echo "  Waiting for argocd-server pod..."
if ! kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=argocd-server \
    -n argocd --timeout=300s; then
  echo "ERROR: argocd-server not Ready within 300s"
  kubectl get pods -n argocd
  kubectl describe pods -l app.kubernetes.io/name=argocd-server -n argocd
  exit 1
fi

# Reduce reconciliation interval from 3 min → 60 s so git commits land faster
kubectl patch configmap argocd-cm -n argocd --type merge \
  -p '{"data":{"timeout.reconciliation":"60s"}}'

irsa_setup argocd argocd-server "$ARGOCD_IRSA_ROLE_ARN"
echo "  ✓ ArgoCD ready"

# ── Step 3: GitLab credentials ────────────────────────────────────────────────

echo ""
echo "→ [3/10] Configuring GitLab credentials..."

# Registry pull secret for GitLab (blue deployment)
if [[ -n "${GITLAB_REGISTRY_USER:-}" && -n "${GITLAB_REGISTRY_TOKEN:-}" ]]; then
  kubectl create secret docker-registry gitlab-registry \
    --docker-server=registry.gitlab.com \
    --docker-username="$GITLAB_REGISTRY_USER" \
    --docker-password="$GITLAB_REGISTRY_TOKEN" \
    --namespace=default \
    --dry-run=client -o yaml | kubectl apply -f -
  echo "  ✓ GitLab registry pull secret (blue deployment)"
else
  echo "  WARNING: GITLAB_REGISTRY_USER/TOKEN not set — blue image pulls may fail"
fi

# Registry pull secret for AWS ECR (green deployment)
# ECR authentication is handled via IRSA (magento service account has ECR read permissions)
# Create an empty docker-config secret as a placeholder for pods that reference it
kubectl create secret docker-registry ecr-registry \
  --docker-server="${ECR_REGISTRY}" \
  --docker-username=AWS \
  --docker-password=placeholder \
  --namespace=default \
  --dry-run=client -o yaml | kubectl apply -f -
echo "  ✓ ECR registry pull secret (green deployment - uses IRSA for actual auth)"

# Repo credentials (ArgoCD reading the git repo)
if [[ -n "${GITLAB_TOKEN:-}" ]]; then
  kubectl delete secret gitlab-repo-creds -n argocd --ignore-not-found=true
  kubectl create secret generic gitlab-repo-creds -n argocd \
    --from-literal=type=git \
    --from-literal=url=https://github.com/sajonaro/magento-eks-platform.git \
    --from-literal=username=oauth2 \
    --from-literal=password="$GITLAB_TOKEN"
  kubectl label secret gitlab-repo-creds -n argocd \
    argocd.argoproj.io/secret-type=repository
  echo "  ✓ Repo credentials"
else
  echo "  WARNING: GITLAB_TOKEN not set — ArgoCD cannot access the private repo"
fi

# ── Step 4: IRSA for platform components ─────────────────────────────────────

echo ""
echo "→ [4/10] Configuring IRSA for platform components..."
irsa_setup external-secrets external-secrets "$EXTERNAL_SECRETS_IRSA_ROLE_ARN"
irsa_setup karpenter         karpenter       "$KARPENTER_IRSA_ROLE_ARN"
irsa_setup default           magento         "$MAGENTO_S3_IRSA_ROLE_ARN"
irsa_setup default           magento-mq-consumer "$MQ_CONSUMER_IRSA_ROLE_ARN"
irsa_setup kube-system       aws-load-balancer-controller "$ALB_CONTROLLER_ROLE_ARN"
irsa_setup observability     loki              "$LOKI_IRSA_ROLE_ARN"

# ── Step 5: External Secrets Operator ────────────────────────────────────────

echo ""
echo "→ [5/10] Installing External Secrets Operator..."

helm repo add external-secrets https://charts.external-secrets.io 2>/dev/null || true
helm repo update --fail-on-repo-update-fail 2>/dev/null || helm repo update

helm upgrade --install external-secrets external-secrets/external-secrets \
  -n external-secrets \
  --create-namespace \
  --set serviceAccount.create=false \
  --set serviceAccount.name=external-secrets \
  --wait --timeout=120s

if ! kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=external-secrets \
    -n external-secrets --timeout=120s; then
  echo "ERROR: External Secrets Operator not Ready within 120s"
  kubectl get pods -n external-secrets
  exit 1
fi
echo "  ✓ External Secrets Operator ready"
echo "  ESO will create magento-app-secrets from SSM once ArgoCD syncs."

# ── Step 6: Karpenter ─────────────────────────────────────────────────────────

echo ""
echo "→ [6/10] Installing Karpenter ${KARPENTER_VERSION}..."

CLUSTER_ENDPOINT=$(aws eks describe-cluster \
  --name "$CLUSTER_NAME" --region "$AWS_REGION" \
  --query cluster.endpoint --output text 2>/dev/null || true)

KARPENTER_ARGS=(
  --version "${KARPENTER_VERSION}"
  --namespace karpenter
  --set serviceAccount.create=false
  --set serviceAccount.name=karpenter
  --set settings.clusterName="$CLUSTER_NAME"
  --set settings.interruptionQueue="$CLUSTER_NAME"
)
[[ -n "$CLUSTER_ENDPOINT" ]] && \
  KARPENTER_ARGS+=(--set settings.clusterEndpoint="$CLUSTER_ENDPOINT")

helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
  "${KARPENTER_ARGS[@]}"

if ! kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=karpenter \
    -n karpenter --timeout=300s; then
  echo "ERROR: Karpenter pods not Ready within 300s"
  kubectl get pods -n karpenter -o wide
  kubectl logs -n karpenter -l app.kubernetes.io/name=karpenter --tail=50 2>/dev/null || true
  exit 1
fi

# Apply NodeClass + NodePool (envsubst injects KARPENTER_NODE_ROLE and CLUSTER_NAME)
export KARPENTER_NODE_ROLE CLUSTER_NAME
envsubst < cluster/karpenter/ec2nodeclass.yaml | kubectl apply -f -
kubectl apply -f cluster/karpenter/nodepool.yaml

# Allow Karpenter-provisioned nodes to join the cluster via aws-auth
KARPENTER_NODE_ROLE_ARN="arn:aws:iam::$(aws sts get-caller-identity --query Account --output text):role/${KARPENTER_NODE_ROLE}"
EXISTING_MAP_ROLES=$(kubectl get configmap aws-auth -n kube-system \
  -o jsonpath='{.data.mapRoles}' 2>/dev/null || echo "")

if echo "$EXISTING_MAP_ROLES" | grep -q "$KARPENTER_NODE_ROLE"; then
  echo "  ✓ Karpenter node role already in aws-auth"
else
  NEW_MAP_ROLES="${EXISTING_MAP_ROLES}
- rolearn: ${KARPENTER_NODE_ROLE_ARN}
  groups: [system:bootstrappers, system:nodes]
  username: system:node:{{EC2PrivateDNSName}}"
  kubectl patch configmap aws-auth -n kube-system --type merge \
    -p "{\"data\":{\"mapRoles\":$(echo "$NEW_MAP_ROLES" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))')}}"
  echo "  ✓ Karpenter node role added to aws-auth"
fi

# Install AWS Load Balancer Controller
helm repo add eks https://aws.github.io/eks-charts 2>/dev/null || true
helm repo update --fail-on-repo-update-fail 2>/dev/null || helm repo update
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --version "$ALB_CHART_VERSION" \
  -n kube-system \
  --set clusterName="$CLUSTER_NAME" \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --wait

echo "  ✓ Karpenter + ALB Controller ready"

# ── Step 7: Deploy ArgoCD Application ─────────────────────────────────────────

echo ""
echo "→ [7/10] Applying ArgoCD Application (cluster/argocd/app.yaml)..."
# server-side apply avoids triggering the cascade-deletion finalizer which can hang 30+ min
kubectl apply --server-side --force-conflicts -f cluster/argocd/app.yaml

# ── Step 8: Observability — Loki + Alloy + Prometheus (ArgoCD) ───────────────
#
# The three observability charts are now declared as ArgoCD Applications
# (cluster/argocd/observability-*.yaml) using the multi-source pattern:
# chart from the public Helm repo + values file from this git repo.
#
# Chart versions are pinned in the Application manifests, not in this
# script. Values changes merged to stage auto-sync. Why: previously the
# helm upgrade ran only during bootstrap, so git edits to values-*.yaml
# never reached the cluster until someone re-ran bootstrap.

echo ""
echo "→ [8/10] Applying observability ArgoCD Applications..."

# gp3 StorageClass is required by the Prometheus PVC (values-prometheus.yaml
# sets storageClassName: gp3). EKS clusters ship only the legacy in-tree
# gp2 SC out of the box; gp3 has to be declared explicitly against the
# ebs.csi.aws.com provisioner. Apply before the observability Applications
# so the prometheus-operator can provision the PVC on first sync.
kubectl apply -f cluster/storage/gp3.yaml
kubectl apply -f cluster/observability/namespace.yaml

kubectl apply --server-side --force-conflicts \
  -f cluster/argocd/observability-loki.yaml \
  -f cluster/argocd/observability-alloy.yaml \
  -f cluster/argocd/observability-prometheus.yaml

echo "  ✓ Applications submitted — ArgoCD will sync in the background"

# ── Step 9: Wait for observability stack to converge ─────────────────────────

echo ""
echo "→ [9/10] Waiting for observability stack to converge..."

# Grafana is the slowest of the three to reach Ready (pulls dashboards via
# the sidecar). If it's up, the rest of the stack is in reasonable shape.
if ! kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=grafana \
    -n observability --timeout=300s; then
  echo "  WARNING: Grafana not Ready within 300s — check ArgoCD app status:"
  echo "    kubectl get applications -n argocd"
  kubectl get pods -n observability
else
  echo "  ✓ Grafana ready"
fi

if ! kubectl wait --for=condition=ready pod -l app.kubernetes.io/name=loki \
    -n observability --timeout=60s 2>/dev/null; then
  echo "  WARNING: Loki not Ready — likely missing S3 bucket or IRSA role"
  kubectl get pods -n observability -l app.kubernetes.io/name=loki -o wide 2>/dev/null || true
else
  echo "  ✓ Loki ready"
fi

# ── Step 10: Verify observability stack ──────────────────────────────────────

echo ""
echo "→ [10/10] Verifying observability stack..."

echo "  Pods in observability namespace:"
kubectl get pods -n observability

echo ""
echo "  Access Grafana:"
echo "    kubectl port-forward svc/prometheus-grafana -n observability 3000:80"
echo "    Open: http://localhost:3000"
echo "    Or run: ./cluster/scripts/useful-for-troubleshooting/grafana-access.sh <MFA_CODE>"

echo ""
echo "========================================"
echo " Bootstrap complete! (ArgoCD + ESO + Karpenter + Observability + Magento)"
echo " ArgoCD will now sync Magento from git."
echo " Monitor with: kubectl get applications -n argocd"
echo "========================================"

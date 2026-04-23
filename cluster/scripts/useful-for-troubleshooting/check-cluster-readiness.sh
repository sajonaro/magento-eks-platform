#!/bin/bash
# Check EKS cluster readiness before bootstrapping
#
# Usage: ./check-cluster-readiness.sh <MFA_CODE> [staging|production]
#
# Authenticates via authenticate-to-kubectl.sh, then checks:
#   - kubectl context, API server, worker nodes
#   - ArgoCD namespace and pods
#   - AWS identity and EKS cluster status

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "${SCRIPT_DIR}/authenticate-to-kubectl.sh" "${1:?Usage: $0 <MFA_CODE> [staging|production]}"

ENVIRONMENT=${2:-staging}
CLUSTER_NAME="magento-${ENVIRONMENT}"
REGION="${AWS_REGION:-eu-central-1}"

echo "======================================"
echo " Cluster Readiness Check"
echo " Environment : $ENVIRONMENT"
echo " Cluster     : $CLUSTER_NAME"
echo " Region      : $REGION"
echo "======================================"
echo ""

PASS=0
FAIL=0

check() {
  local label="$1"
  local result="$2"
  local detail="$3"
  if [ "$result" = "ok" ]; then
    echo "  ✓ $label"
    PASS=$((PASS + 1))
  else
    echo "  ✗ $label"
    [ -n "$detail" ] && echo "    → $detail"
    FAIL=$((FAIL + 1))
  fi
}

# ─── 1. kubectl context ───────────────────────────────────────────────────────
echo "[ kubectl ]"
CONTEXT=$(kubectl config current-context 2>/dev/null || true)
if echo "$CONTEXT" | grep -q "$CLUSTER_NAME"; then
  check "kubectl context points to $CLUSTER_NAME" "ok"
else
  check "kubectl context points to $CLUSTER_NAME" "fail" \
    "Current context: '${CONTEXT:-<none>}'. Run: aws eks update-kubeconfig --name $CLUSTER_NAME --region $REGION"
fi

# ─── 2. API server reachable ──────────────────────────────────────────────────
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
if kubectl cluster-info 2>/dev/null | grep -q "running"; then
  check "API server reachable ($SERVER)" "ok"
else
  check "API server reachable ($SERVER)" "fail" \
    "Cannot reach EKS API. Check endpoint access and CIDR restrictions."
fi

# ─── 3. Worker nodes ──────────────────────────────────────────────────────────
echo ""
echo "[ Nodes ]"
NODE_COUNT=$(kubectl get nodes --no-headers 2>/dev/null | wc -l || echo 0)
READY_COUNT=$(kubectl get nodes --no-headers 2>/dev/null | grep -c " Ready" || echo 0)

if [ "$READY_COUNT" -ge 1 ]; then
  check "$READY_COUNT/$NODE_COUNT node(s) Ready" "ok"
else
  check "Worker nodes Ready" "fail" \
    "0 of $NODE_COUNT nodes are Ready. Check node group / Karpenter."
fi

echo ""
kubectl get nodes -o wide 2>/dev/null || echo "  (no nodes)"

# ─── 4. ArgoCD namespace / pods ───────────────────────────────────────────────
echo ""
echo "[ ArgoCD ]"
if kubectl get namespace argocd &>/dev/null; then
  check "argocd namespace exists" "ok"
  ARGOCD_PODS=$(kubectl get pods -n argocd --no-headers 2>/dev/null | wc -l)
  ARGOCD_RUNNING=$(kubectl get pods -n argocd --no-headers 2>/dev/null | grep -c "Running" || true)
  if [ "$ARGOCD_RUNNING" -ge 1 ]; then
    check "$ARGOCD_RUNNING/$ARGOCD_PODS ArgoCD pod(s) Running" "ok"
  else
    check "ArgoCD pods Running" "fail" \
      "$ARGOCD_RUNNING of $ARGOCD_PODS pods are Running"
  fi
  echo ""
  kubectl get pods -n argocd 2>/dev/null || true
else
  check "argocd namespace exists" "fail" "ArgoCD not yet installed — bootstrap required"
fi

# ─── 5. AWS identity ──────────────────────────────────────────────────────────
echo ""
echo "[ AWS Identity ]"
CALLER=$(aws sts get-caller-identity --region "$REGION" 2>/dev/null || true)
if [ -n "$CALLER" ]; then
  ACCOUNT=$(echo "$CALLER" | grep -o '"Account": *"[^"]*"' | awk -F'"' '{print $4}')
  ARN=$(echo "$CALLER" | grep -o '"Arn": *"[^"]*"' | awk -F'"' '{print $4}')
  check "AWS credentials valid (account: $ACCOUNT)" "ok"
  echo "    ARN: $ARN"
else
  check "AWS credentials valid" "fail" \
    "Run: aws sts get-caller-identity   to debug"
fi

# ─── 6. EKS cluster status ────────────────────────────────────────────────────
echo ""
echo "[ EKS Cluster ]"
CLUSTER_STATUS=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" \
  --query 'cluster.status' --output text 2>/dev/null || echo "NOT_FOUND")
if [ "$CLUSTER_STATUS" = "ACTIVE" ]; then
  check "EKS cluster ACTIVE" "ok"
else
  check "EKS cluster ACTIVE" "fail" "Status: $CLUSTER_STATUS"
fi

ENDPOINT_PUBLIC=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" \
  --query 'cluster.resourcesVpcConfig.endpointPublicAccess' --output text 2>/dev/null || echo "unknown")
PUBLIC_CIDRS=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" \
  --query 'cluster.resourcesVpcConfig.publicAccessCidrs' --output text 2>/dev/null || echo "unknown")
echo "    Public endpoint: $ENDPOINT_PUBLIC  |  Allowed CIDRs: $PUBLIC_CIDRS"
MY_IP=$(curl -s --max-time 5 https://checkip.amazonaws.com || echo "unknown")
echo "    Your public IP:  $MY_IP"

# ─── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "======================================"
echo " Summary: $PASS passed, $FAIL failed"
echo "======================================"

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi

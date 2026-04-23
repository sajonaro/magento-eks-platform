#!/bin/bash
# Diagnose why magento-ingress has no ALB address
#
# Checks:
#   1. ArgoCD application sync status
#   2. Actual annotations on magento-ingress (confirms cert ARN was applied)
#   3. AWS Load Balancer Controller logs for errors related to magento-ingress
#
# PREREQUISITES:
#   - aws CLI, kubectl, jq installed and configured
#   - AWS profile "dev" configured with permission to assume cross-account role
#
# USAGE:
#   ./cluster/scripts/useful-for-troubleshooting/diagnose-ingress.sh <MFA_CODE> [staging|production]
#   ./cluster/scripts/useful-for-troubleshooting/diagnose-ingress.sh <MFA_CODE>   # defaults to staging

set -e

MFA_CODE=${1:-}
ENVIRONMENT=${2:-staging}

# Resolve repo root relative to this script's location (cluster/scripts/useful-for-troubleshooting/)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Source repo-level .env if present.
[ -f "${REPO_ROOT}/.env" ] && . "${REPO_ROOT}/.env"

AWS_REGION=${AWS_REGION:-eu-central-1}

# Map environment to EKS cluster name. Override CLUSTER_NAME in .env to use a different name.
if [ -n "${CLUSTER_NAME:-}" ]; then
  :  # already set via .env / environment
elif [ "$ENVIRONMENT" = "production" ]; then
  CLUSTER_NAME="magento-prod"
elif [ "$ENVIRONMENT" = "staging" ]; then
  CLUSTER_NAME="magento-stage"
else
  echo "ERROR: Unknown environment '$ENVIRONMENT'. Use 'staging' or 'production'."
  exit 1
fi

echo "=========================================="
echo "Ingress Diagnostics"
echo "Environment : $ENVIRONMENT"
echo "Cluster     : $CLUSTER_NAME"
echo "=========================================="
echo ""

bash "${SCRIPT_DIR}/authenticate-to-kubectl.sh" "${MFA_CODE:?Usage: $0 <MFA_CODE> [staging|production]}"
echo ""

# ── 1. ArgoCD application sync status ──────────────────────────────────────
echo "=========================================="
echo "1. ArgoCD Application Status"
echo "=========================================="
kubectl get applications -n argocd 2>/dev/null || echo "(no ArgoCD applications found)"
echo ""

# ── 2. magento-ingress annotations ─────────────────────────────────────────
echo "=========================================="
echo "2. magento-ingress Annotations"
echo "=========================================="
echo "Checking if certificate-arn annotation is present..."
kubectl get ingress magento-ingress \
  -o jsonpath='{.metadata.annotations}' 2>/dev/null \
  | python3 -m json.tool 2>/dev/null \
  || echo "(could not retrieve annotations)"
echo ""

# Also show full ingress status
echo "Full ingress list:"
kubectl get ingress
echo ""

# ── 3. AWS Load Balancer Controller logs ────────────────────────────────────
echo "=========================================="
echo "3. AWS Load Balancer Controller Logs"
echo "   (filtering for magento-ingress / errors)"
echo "=========================================="
kubectl logs -n kube-system \
  -l app.kubernetes.io/name=aws-load-balancer-controller \
  --tail=100 2>/dev/null \
  | grep -iE "magento-ingress|certificate|error|Error|failed|Failed|reconcil" \
  || echo "(no matching log lines found — controller may not be running)"
echo ""

echo "=========================================="
echo " Diagnostics complete."
echo "=========================================="

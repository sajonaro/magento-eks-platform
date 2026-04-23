#!/bin/bash
# Re-apply ArgoCD Application manifests from your local machine
#
# Use this script after changing the ArgoCD app definitions (e.g. targetRevision)
# to force ArgoCD to pick up the new configuration without waiting for a CI run.
#
# PREREQUISITES (must be installed and configured before running):
#   - aws CLI  : https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html
#   - kubectl  : https://kubernetes.io/docs/tasks/tools/
#   - jq       : https://stedolan.github.io/jq/download/
#
# AWS PROFILE SETUP:
#   This script uses the AWS profile "dev" which must be configured
#   in ~/.aws/config and ~/.aws/credentials on your local machine.
#
#   The profile must have permission to assume the cross-account role
#   arn:aws:iam::123456789012:role/magento-stage-PlatformRole
#   (your IAM user must be in that role's trust policy)
#
#   To configure: aws configure --profile dev
#
# USAGE:
#   ./cluster/scripts/useful-for-troubleshooting/reapply-argocd.sh [staging|production] [MFA-TOKEN]
#   ./cluster/scripts/useful-for-troubleshooting/reapply-argocd.sh                       # defaults to staging, prompts for MFA
#   ./cluster/scripts/useful-for-troubleshooting/reapply-argocd.sh staging 123456        # non-interactive

set -e

ENVIRONMENT=${1:-staging}
MFA_TOKEN=${2:-}

# Resolve repo root relative to this script's location (cluster/scripts/useful-for-troubleshooting/)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Source repo-level .env if present.
[ -f "${REPO_ROOT}/.env" ] && . "${REPO_ROOT}/.env"

AWS_REGION=${AWS_REGION:-eu-central-1}

# Map environment to EKS cluster name. Override CLUSTER_NAME in .env to use a
# different name. cluster/argocd/app.yaml is branch-specific — the branch IS
# the environment.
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

APP_MANIFEST="$REPO_ROOT/cluster/argocd/app.yaml"

echo "=========================================="
echo "ArgoCD Re-apply Helper"
echo "Environment : $ENVIRONMENT"
echo "Cluster     : $CLUSTER_NAME"
echo "Manifest    : $APP_MANIFEST"
echo "=========================================="
echo ""

if [ -z "${MFA_TOKEN:-}" ]; then
  read -rp "MFA token: " MFA_TOKEN
fi
bash "${SCRIPT_DIR}/authenticate-to-kubectl.sh" "$MFA_TOKEN"
echo ""

# Re-apply the ArgoCD Application manifest
echo "Applying $APP_MANIFEST to argocd namespace..."
kubectl apply -f "$APP_MANIFEST" -n argocd
echo ""

echo "=========================================="
echo " Done! ArgoCD app updated."
echo "=========================================="
echo ""
echo "ArgoCD will now sync from the branch defined in cluster/argocd/app.yaml."
echo "Watch sync status:"
echo "  kubectl get applications -n argocd"
echo ""
echo "Or access the ArgoCD UI:"
echo "  ./cluster/scripts/useful-for-troubleshooting/argocd-access.sh $ENVIRONMENT"

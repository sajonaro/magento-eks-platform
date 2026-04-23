#!/bin/bash
################################################################################
# argocd-access.sh — Open ArgoCD UI via port-forward.
#
# Reuses authenticate-to-kubectl.sh for MFA + role assumption, then
# prints the admin credentials and starts a port-forward to the ArgoCD server.
#
# Usage:
#   ./argocd-access.sh <MFA_CODE>
#
# Then open: https://localhost:8080
# Press Ctrl+C to stop.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Authenticate (writes credentials to ~/.aws/credentials [eks] profile)
bash "${SCRIPT_DIR}/authenticate-to-kubectl.sh" "${1:?Usage: $0 <MFA_CODE>}"

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  ArgoCD Credentials"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

ARGOCD_PASSWORD=$(kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || echo "")

if [ -n "$ARGOCD_PASSWORD" ]; then
  echo "  Username: admin"
  echo "  Password: $ARGOCD_PASSWORD"
else
  echo "  [WARN] Password not found — ArgoCD may not be installed yet"
  echo "         Run the bootstrap-cluster CI job first"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  ArgoCD UI → https://localhost:8080"
echo "  Press Ctrl+C to stop"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

kubectl port-forward svc/argocd-server -n argocd 8080:443

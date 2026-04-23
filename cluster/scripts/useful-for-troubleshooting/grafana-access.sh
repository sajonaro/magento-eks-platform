#!/bin/bash
################################################################################
# grafana-access.sh — Open Grafana UI via port-forward.
#
# Reuses authenticate-to-kubectl.sh for MFA + role assumption, then
# prints the admin credentials and starts a port-forward to the Grafana svc.
#
# Usage:
#   ./grafana-access.sh <MFA_CODE>
#
# Then open: http://localhost:3000
# Press Ctrl+C to stop.
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Authenticate (writes credentials to ~/.aws/credentials [eks] profile)
bash "${SCRIPT_DIR}/authenticate-to-kubectl.sh" "${1:?Usage: $0 <MFA_CODE>}"

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Grafana Credentials"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

GRAFANA_PASSWORD=$(kubectl -n observability get secret prometheus-grafana \
  -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d 2>/dev/null || echo "")

if [ -n "$GRAFANA_PASSWORD" ]; then
  echo "  Username: admin"
  echo "  Password: $GRAFANA_PASSWORD"
else
  echo "  [WARN] Password not found — Grafana may not be installed yet"
  echo "         Run the bootstrap-cluster CI job first (steps 8-10)"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Grafana UI → http://localhost:3000"
echo "  Press Ctrl+C to stop"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

kubectl port-forward svc/prometheus-grafana -n observability 3000:80

#!/usr/bin/env bash
# Adds staging QA hostnames to the Windows hosts file (WSL-aware).
#
# stg-magento-blue.${DOMAIN}  → blue ALB  (direct blue pod access, bypasses traffic switch)
# stg-magento-green.${DOMAIN} → green ALB (direct green pod access, bypasses traffic switch)
#
# NOTE: stage-magento.example.com uses a real Cloudflare CNAME and needs no hosts entry.
#
# Usage:
#   sudo ./local-port-forward.sh           # add entries
#   sudo ./local-port-forward.sh --remove  # remove entries

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
[ -f "${REPO_ROOT}/.env" ] && . "${REPO_ROOT}/.env"
: "${DOMAIN:=example.com}"

MARKER="# magento-staging-alb"
WIN_HOSTS="C:\\Windows\\System32\\drivers\\etc\\hosts"
POWERSHELL="/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe"

# Fetch ALB hostnames dynamically from the cluster (requires kubectl configured)
BLUE_ALB=$(kubectl get ingress magento-ingress-blue -n default -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)
GREEN_ALB=$(kubectl get ingress magento-ingress-green -n default -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)

if [[ -z "$BLUE_ALB" ]]; then
  echo "ERROR: Could not get blue ALB from cluster. Is kubectl configured? Run cluster-info-local.sh first."
  exit 1
fi
if [[ -z "$GREEN_ALB" ]]; then
  echo "ERROR: Could not get green ALB from cluster. Is kubectl configured? Run cluster-info-local.sh first."
  exit 1
fi

echo "Blue ALB:  $BLUE_ALB"
echo "Green ALB: $GREEN_ALB"

if [[ "${1:-}" == "--remove" ]]; then
  "$POWERSHELL" -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -Command \"(Get-Content ''${WIN_HOSTS}'') | Where-Object { \$_ -notlike ''*${MARKER}*'' } | Set-Content ''${WIN_HOSTS}''\"' -Wait"
  echo "Removed $MARKER entries from Windows hosts file."
  exit 0
fi

BLUE_IP=$(dig +short "$BLUE_ALB" | grep -E '^[0-9]+\.' | head -1)
GREEN_IP=$(dig +short "$GREEN_ALB" | grep -E '^[0-9]+\.' | head -1)

if [[ -z "$BLUE_IP" ]]; then
  echo "ERROR: Could not resolve $BLUE_ALB"
  exit 1
fi
if [[ -z "$GREEN_IP" ]]; then
  echo "ERROR: Could not resolve $GREEN_ALB"
  exit 1
fi

echo "Resolved: $BLUE_ALB  -> $BLUE_IP"
echo "Resolved: $GREEN_ALB -> $GREEN_IP"

"$POWERSHELL" -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -Command \"Add-Content -Path ''${WIN_HOSTS}'' -Value ''${BLUE_IP}    stg-magento-blue.${DOMAIN}    ${MARKER}''; Add-Content -Path ''${WIN_HOSTS}'' -Value ''${GREEN_IP}    stg-magento-green.${DOMAIN}    ${MARKER}''\"' -Wait"

echo ""
echo "Done. Access in your browser:"
echo "  http://stg-magento-blue.${DOMAIN}"
echo "  http://stg-magento-green.${DOMAIN}"
echo ""
echo "To remove: sudo $0 --remove"

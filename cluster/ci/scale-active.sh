#!/bin/bash
# scale-active.sh -- Set HPA minReplicas floor for the ACTIVE (live) color.
#
# GitOps-native: writes new minReplicas values to the overlay, commits, and
# pushes. ArgoCD detects the commit and applies the updated HPAs.
#
# Usage: ./scale-active.sh <NGINX_MIN> <PHPFPM_MIN>
#   NGINX_MIN   -- HPA minReplicas for nginx  (range: 1-10)
#   PHPFPM_MIN  -- HPA minReplicas for php-fpm (range: 2-20)
#
# Examples:
#   ./scale-active.sh 3 6    # high-traffic mode
#   ./scale-active.sh 2 2    # normal mode

set -euo pipefail

NGINX_MIN="${1:?Usage: $0 <NGINX_MIN> <PHPFPM_MIN>}"
PHPFPM_MIN="${2:?Usage: $0 <NGINX_MIN> <PHPFPM_MIN>}"

SCRIPT_DIR="$(dirname "$0")"
source "${SCRIPT_DIR}/lib-common.sh"

# ── Validate inputs ──────────────────────────────────────────────────────────

for VAR in NGINX_MIN PHPFPM_MIN; do
  if ! [[ "${!VAR}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: ${VAR} must be a positive integer, got '${!VAR}'" >&2
    exit 1
  fi
done

if (( NGINX_MIN < 1 || NGINX_MIN > 10 )); then
  echo "ERROR: NGINX_MIN=${NGINX_MIN} out of range (1-10)" >&2; exit 1
fi
if (( PHPFPM_MIN < 2 || PHPFPM_MIN > 20 )); then
  echo "ERROR: PHPFPM_MIN=${PHPFPM_MIN} out of range (2-20)" >&2; exit 1
fi

# ── Detect active color ─────────────────────────────────────────────────────

ACTIVE_COLOR=$(get_active_color)
OVERLAY=$(get_overlay_path)
ACTIVE_UPPER=$(echo "$ACTIVE_COLOR" | tr '[:lower:]' '[:upper:]')

echo "Active color : ${ACTIVE_COLOR}"
echo "Overlay      : ${OVERLAY}"
echo "Target       : nginx min=${NGINX_MIN}  php-fpm min=${PHPFPM_MIN}"
echo ""

# ── Write new HPA minReplicas ────────────────────────────────────────────────

set_overlay_marker "$OVERLAY" "${ACTIVE_UPPER}_NGINX_HPA_MIN" "$NGINX_MIN"
set_overlay_marker "$OVERLAY" "${ACTIVE_UPPER}_PHPFPM_HPA_MIN" "$PHPFPM_MIN"

# ── Commit, push, ArgoCD ────────────────────────────────────────────────────

commit_overlay_changes "$OVERLAY" \
  "scaling: ${ACTIVE_COLOR} nginx-min=${NGINX_MIN} phpfpm-min=${PHPFPM_MIN}"

echo ""
echo "[OK] HPA floors updated: nginx=${NGINX_MIN}, php-fpm=${PHPFPM_MIN} on ${ACTIVE_COLOR}"
echo "[OK] ArgoCD will apply the updated HPAs"

notify_slack ":chart_with_upwards_trend: *[${ENV:-staging}]* HPA floors: \`${ACTIVE_COLOR}\` nginx=${NGINX_MIN} php-fpm=${PHPFPM_MIN}"

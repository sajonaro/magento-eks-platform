#!/bin/bash
# update-image-tag.sh — Deploy a new image to the idle (non-live) color.
#
# GitOps: writes image tag + replica count to git, ArgoCD syncs the cluster.
#
# Usage: ./update-image-tag.sh <IMAGE_TAG> [DESIRED_REPLICAS]

set -euo pipefail

IMAGE_TAG="${1:?Usage: $0 <IMAGE_TAG> [DESIRED_REPLICAS]}"
EXPLICIT_REPLICAS="${2:-}"

SCRIPT_DIR="$(dirname "$0")"

# Source repo-level .env if present.
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
[ -f "${REPO_ROOT}/.env" ] && . "${REPO_ROOT}/.env"
: "${DOMAIN:=example.com}"

source "${SCRIPT_DIR}/lib-common.sh"

# ── 1. Determine colors ──────────────────────────────────────────────────────
ACTIVE_COLOR=$(get_active_color)
COLOR=$(get_idle_color)

echo "[INFO] Active: ${ACTIVE_COLOR} → deploying to idle: ${COLOR}"

# ── 2. Determine overlay + replica count ─────────────────────────────────────
OVERLAY=$(get_overlay_path)
COLOR_UPPER=$(echo "$COLOR" | tr '[:lower:]' '[:upper:]')
ACTIVE_UPPER=$(echo "$ACTIVE_COLOR" | tr '[:lower:]' '[:upper:]')

if [[ -n "$EXPLICIT_REPLICAS" ]]; then
  DESIRED_REPLICAS="$EXPLICIT_REPLICAS"
else
  DERIVED=$(grep "# ${ACTIVE_UPPER}_NGINX_REPLICAS" "$OVERLAY" \
    | grep -oE 'value: [0-9]+' | grep -oE '[0-9]+' | head -1)
  DESIRED_REPLICAS="${DERIVED:-2}"
  echo "[INFO] Derived replicas from active (${ACTIVE_COLOR}) overlay: ${DESIRED_REPLICAS}"
fi

echo "========================================"
echo "Deploying ${COLOR} → image: ${IMAGE_TAG}, replicas: ${DESIRED_REPLICAS}"
echo "Overlay: ${OVERLAY}"
echo "========================================"
echo ""

# ── 3. Update overlay in git ─────────────────────────────────────────────────
set_overlay_tag "$OVERLAY" "${COLOR_UPPER}_TAG" "${IMAGE_TAG}"

COMMIT_HASH=$(echo "$IMAGE_TAG" | sed 's/^php-//')
NGINX_TAG="nginx-${COMMIT_HASH}"
set_overlay_tag "$OVERLAY" "${COLOR_UPPER}_NGINX_TAG" "${NGINX_TAG}"
echo "[INFO] ${COLOR} deployment: nginx tag set to ${NGINX_TAG}"

set_overlay_tag "$OVERLAY" "${COLOR_UPPER}_CONSUMER_TAG" "${IMAGE_TAG}"
echo "[INFO] ${COLOR} deployment: consumer tag set to ${IMAGE_TAG}"

set_overlay_tag "$OVERLAY" "CRON_TAG" "${IMAGE_TAG}"
echo "[INFO] cron deployment: tag set to ${IMAGE_TAG}"

set_overlay_marker "$OVERLAY" "${COLOR_UPPER}_NGINX_REPLICAS" "${DESIRED_REPLICAS}"
set_overlay_marker "$OVERLAY" "${COLOR_UPPER}_PHPFPM_REPLICAS" "${DESIRED_REPLICAS}"
# Consumer replicas intentionally NOT restored — broken stubs pinned to 0.

commit_overlay_changes "$OVERLAY" \
  "deploy - update ${COLOR}: image=${IMAGE_TAG} replicas=${DESIRED_REPLICAS}"

# ── 4. Wait for pods to be Ready ─────────────────────────────────────────────
wait_for_deployments "$COLOR" "${WAIT_TIMEOUT:-600}" || exit 1

echo ""
echo "[OK] ${COLOR} deployed: image=${IMAGE_TAG}, replicas=${DESIRED_REPLICAS}"

# ── 5. Optional: prepare the deployment (env.php + DB seed + setup:upgrade) ──
if [[ "${PREPARE_DEPLOYMENT:-false}" == "true" ]]; then
  echo ""
  echo "[INFO] PREPARE_DEPLOYMENT=true — running Magento setup on ${COLOR} deployment"
  bash "$(dirname "$0")/prepare-magento-deployment.sh" "$COLOR"
else
  echo "[OK] Run the switch-traffic CI job when QA approves."
fi

notify_slack ":package: *[${ENV:-staging}]* Idle \`${COLOR}\` deployed | image=\`${IMAGE_TAG}\` replicas=\`${DESIRED_REPLICAS}\` | QA: https://stg-magento-${COLOR}.${DOMAIN}"

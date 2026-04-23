#!/bin/bash
# scale-down-inactive.sh — Scale the idle (non-live) color to 0 replicas.
#
# GitOps-native: writes replicas=0 for the idle color to the overlay
# kustomization.yaml, commits, and pushes. ArgoCD detects the commit and
# terminates the idle pods. No direct kubectl scale calls — cluster state is
# always driven from git.
#
# WHY THIS EXISTS:
#   After a traffic switch, both blue and green deployments are still running.
#   The idle color occupies node capacity that isn't needed until the next
#   deployment cycle. Scaling it to 0 frees those pod slots.
#
# WHEN TO RUN:
#   After switch-traffic succeeds and the live color is healthy.
#   The idle color is restored automatically by update-image-of-idle-deployment.
#
# WHAT IT DOES NOT TOUCH:
#   - Active color: replicas unchanged (live traffic keeps flowing)
#   - Image tags: unchanged
#   - Ingress / Services: unchanged
#
# Usage: ./scale-down-inactive.sh
#   No arguments — idle color is auto-detected from the magento-svc selector.
#
# Prerequisites:
#   - kubectl must be configured and pointing at the correct cluster
#   - git remote "origin" must be authenticated
#   - CI_COMMIT_BRANCH must be set (GitLab injects this automatically)

set -euo pipefail

SCRIPT_DIR="$(dirname "$0")"
source "${SCRIPT_DIR}/lib-common.sh"

# ── 1. Detect active and idle colors ─────────────────────────────────────────
ACTIVE_COLOR=$(get_active_color)
IDLE_COLOR=$(get_idle_color)
OVERLAY=$(get_overlay_path)

IDLE_UPPER=$(echo "$IDLE_COLOR" | tr '[:lower:]' '[:upper:]')

echo "Active color : ${ACTIVE_COLOR}  (keeping at current replicas — DO NOT TOUCH)"
echo "Idle color   : ${IDLE_COLOR}    (scaling to 0)"
echo "Overlay      : ${OVERLAY}"
echo ""

# ── 2. Write replicas=0 for idle color ───────────────────────────────────────
# Matches marker-annotated lines so only the idle color's entries are touched.
set_overlay_marker "$OVERLAY" "${IDLE_UPPER}_NGINX_REPLICAS" "0"
set_overlay_marker "$OVERLAY" "${IDLE_UPPER}_PHPFPM_REPLICAS" "0"
set_overlay_marker "$OVERLAY" "${IDLE_UPPER}_CONSUMER_REPLICAS" "0"

# ── 3. Commit, push, and trigger ArgoCD ──────────────────────────────────────
commit_overlay_changes "$OVERLAY" \
  "ops - scale down idle ${IDLE_COLOR} (replicas=0, active=${ACTIVE_COLOR})"

echo ""
echo "[OK] Overlay updated: nginx, php-fpm, and consumer for ${IDLE_COLOR} → 0 replicas"
echo "[OK] ArgoCD will detect this commit and terminate the idle pods"
echo ""
echo "To restore idle deployment later, run: update-image-of-idle-deployment"
echo ""

notify_slack ":arrow_down: *[${ENV:-staging}]* Idle \`${IDLE_COLOR}\` scaled to 0 | active=\`${ACTIVE_COLOR}\`"

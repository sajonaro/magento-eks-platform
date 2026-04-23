#!/bin/bash
# switch-traffic.sh — Toggle live traffic to the idle color (blue↔green).
#
# GitOps-native: updates the service selector in git, pushes the commit, and
# waits for ArgoCD to sync and apply the change. No direct kubectl patch —
# cluster state is always driven from git (selfHeal-safe).
#
# Usage: ./switch-traffic.sh
#   No arguments — idle color is auto-detected from the live service selector.
#
# Prerequisites:
#   - kubectl must be configured and pointing at the correct cluster
#   - git remote "origin" must be authenticated
#   - CI_COMMIT_BRANCH must be set (GitLab injects this automatically)

set -euo pipefail

SCRIPT_DIR="$(dirname "$0")"
source "${SCRIPT_DIR}/lib-common.sh"
source "${SCRIPT_DIR}/validate-deployment-ready.sh"

# ── 1. Determine colors ──────────────────────────────────────────────────────
CURRENT_COLOR=$(get_active_color)
COLOR=$(get_idle_color)

echo ""
echo "Active: ${CURRENT_COLOR} → switching to: ${COLOR} (idle)"

# ── 2. Validate target is ready ──────────────────────────────────────────────
# Exits 1 if the idle color is scaled to 0 or pods are not yet Ready.
validate_deployment_ready "$COLOR"

# ── 2b. Pre-warm the target color ────────────────────────────────────────────
# Hit key URLs via the in-cluster direct Service to warm OPcache, config
# cache, and block HTML cache. Uses the color-specific Service (not the
# live magento-svc) so we don't affect current traffic.
# Failures are non-fatal — warm caches are a nice-to-have, not a gate.
echo ""
echo "→ Pre-warming ${COLOR} caches via magento-svc-${COLOR}..."
PREWARM_SVC="magento-svc-${COLOR}"
for PREWARM_URL in "/" "/customer/account/login"; do
  HTTP_CODE=$(kubectl exec deploy/magento-php-fpm-${COLOR} -- \
    curl -sf -o /dev/null -w '%{http_code}' "http://${PREWARM_SVC}${PREWARM_URL}" 2>/dev/null) || true
  echo "  ${PREWARM_URL} → ${HTTP_CODE:-failed}"
done
echo "✓ Pre-warm complete"

# ── 3. Update service selector in git ───────────────────────────────────────
# The overlay kustomization owns the live color per environment via JSON patches
# with a `#traffic-switch-marker` comment on the `value:` line.
# sed replaces only those lines — hardcoded QA service patches are left untouched.
# Base files carry a neutral default (color: blue) and are never modified here.
OVERLAY=$(get_overlay_path)

# GitLab CI checks out a detached HEAD (specific commit SHA), which may be
# behind origin/<branch>. Reset only the overlay file to the remote tip so
# the subsequent sed patch is applied on top of the current remote state,
# not a stale CI checkout. This avoids `git reset --soft FETCH_HEAD` which
# silently moves HEAD to the wrong place when fetch fails.
BRANCH="${CI_COMMIT_BRANCH:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "stage")}"
git fetch origin "${BRANCH}"
git checkout "origin/${BRANCH}" -- "$OVERLAY"   # reset overlay to remote state only

echo ""
echo "Updating service color in git: ${CURRENT_COLOR} → ${COLOR}"
sed -i "s/value: [a-z]*  #traffic-switch-marker/value: ${COLOR}  #traffic-switch-marker/" "$OVERLAY"

# Resolve image tag for commit message — read from the same overlay kustomization.
COLOR_UPPER=$(echo "$COLOR" | tr '[:lower:]' '[:upper:]')
ACTIVE_IMAGE=$(grep "# ${COLOR_UPPER}_TAG" "$OVERLAY" \
  | grep -oE 'newTag: [^ ]+' | awk '{print $2}' | head -1 || echo "unknown")

# commit_overlay_changes shows the diff, stages, and commits.
# Pass "no-refresh" so we can call argocd_refresh unconditionally below
# (we always want to refresh, even when there is nothing new to commit).
commit_overlay_changes "$OVERLAY" \
  "ops: live traffic → ${COLOR} image=${ACTIVE_IMAGE}" \
  "no-refresh"

# ── 3b. Mirror env.php secret for cron pod ──────────────────────────────────
# The cron singleton mounts magento-env-php-active. Copy the new active
# color's secret so cron always has the correct DB/Redis/MQ credentials.
echo ""
echo "→ Promoting magento-env-php-${COLOR} → magento-env-php-active"
kubectl get secret "magento-env-php-${COLOR}" -o json \
  | jq '.metadata.name = "magento-env-php-active" | del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp)' \
  | kubectl apply -f -
echo "✓ magento-env-php-active updated"

# Always trigger a refresh — even if the overlay was already at the target
# state, the cluster might be drifted and a refresh forces ArgoCD to reconcile.
argocd_refresh

# ── 4. Wait for ArgoCD to apply ──────────────────────────────────────────────
argocd_wait_sync "$COLOR" || exit 1

# ── 4b. Drain wait ────────────────────────────────────────────────────────────
# Allow ALB to finish draining old-color connections. The ALB deregistration
# delay (default 300s) handles long-lived TCP connections; this wait ensures
# Kubernetes Service endpoint propagation is complete cluster-wide.
echo ""
echo "→ Draining old-color connections (30s)..."
sleep 30
echo "✓ Drain complete"

# ── 5. Notify + Summary ──────────────────────────────────────────────────────
notify_slack ":traffic_light: *[${ENV:-staging}]* Traffic switched: \`${CURRENT_COLOR}\` → \`${COLOR}\` | image=\`${ACTIVE_IMAGE}\`"

echo ""
echo "✓ Traffic successfully switched to ${COLOR}!"
echo ""
echo "Next steps:"
echo "  Monitor:  kubectl get pods -l color=${COLOR}"
echo "  Logs:     kubectl logs -l color=${COLOR} --prefix -f"
echo "  Rollback: run the switch-traffic CI job again (will auto-switch back to ${CURRENT_COLOR})"
echo "  Scale down idle ${CURRENT_COLOR}: run the scale-down-inactive CI job"

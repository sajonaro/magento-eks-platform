#!/bin/bash
# lib-common.sh — Shared helpers for blue/green deployment scripts.
# Source this file: source "$(dirname "$0")/lib-common.sh"

# ── UI ───────────────────────────────────────────────────────────────────────

print_step() { printf '\n━━━ %s ━━━\n\n' "$*"; }

# ── Pod helpers ──────────────────────────────────────────────────────────────

# Wait for a Running+Ready pod matching K8S_LABELS, set TARGET_POD to its name.
# Requires caller to have K8S_LABELS, K8S_DEPLOY, TARGET_POD in scope.
wait_for_pod() {
  local timeout=120 interval=5 elapsed=0

  echo "  phase 1: kubectl wait for condition=ready (up to ${timeout}s)..."
  kubectl wait pod -l "$K8S_LABELS" \
    --for=condition=ready --timeout="${timeout}s" 2>/dev/null || true

  echo "  phase 2: resolving Running pod name..."
  while [[ $elapsed -lt $timeout ]]; do
    TARGET_POD=$(
      kubectl get pods -l "$K8S_LABELS" \
        -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}' \
        2>/dev/null | head -1
    ) || true

    if [[ -n "${TARGET_POD:-}" ]]; then
      return 0
    fi

    sleep "$interval"
    elapsed=$((elapsed + interval))

    if (( elapsed % 15 == 0 )); then
      echo "  still waiting... (${elapsed}/${timeout}s)"
      kubectl get pods -l "$K8S_LABELS" --no-headers 2>/dev/null || true
    fi
  done

  echo "ERROR: no Running pod found for ${K8S_DEPLOY} after ${timeout}s"
  kubectl get pods -l "$K8S_LABELS" -o wide 2>/dev/null || true
  return 1
}

# Wait for two deployments (nginx + php-fpm) to reach desired ready replicas.
# Usage: wait_for_deployments <color> [timeout]
wait_for_deployments() {
  local color="$1"
  local timeout="${2:-600}"
  local interval=10 elapsed=0

  echo ""
  echo "Waiting for magento-nginx-${color} and magento-php-fpm-${color} to be Ready"
  echo "(timeout: ${timeout}s, polling every ${interval}s)"
  echo ""

  while true; do
    local ng_ready ng_desired php_ready php_desired
    ng_ready=$(kubectl get deployment "magento-nginx-${color}" \
      -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    ng_desired=$(kubectl get deployment "magento-nginx-${color}" \
      -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")
    php_ready=$(kubectl get deployment "magento-php-fpm-${color}" \
      -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")
    php_desired=$(kubectl get deployment "magento-php-fpm-${color}" \
      -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")

    echo "  [${elapsed}s] nginx-${color}: ${ng_ready}/${ng_desired}  php-fpm-${color}: ${php_ready}/${php_desired}"

    # Surface pending pod events every 30s
    if (( elapsed > 0 && elapsed % 30 == 0 )); then
      local pending
      pending=$(kubectl get pods -l "color=${color}" --field-selector=status.phase=Pending \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
      if [[ -n "$pending" ]]; then
        echo "      [WARN] Pending pods:"
        while IFS= read -r pod; do
          local reason
          reason=$(kubectl describe pod "$pod" 2>/dev/null \
            | grep -A1 "^  Warning  FailedScheduling" | tail -1 | sed 's/^[[:space:]]*//' || true)
          echo "        ${pod} — ${reason}"
        done <<< "$pending"
      fi
    fi

    if [[ "$ng_desired" -gt 0 && "$ng_ready" == "$ng_desired" \
       && "$php_desired" -gt 0 && "$php_ready" == "$php_desired" ]]; then
      echo ""
      echo "[OK] All ${color} pods are Ready!"
      return 0
    fi

    if [[ $elapsed -ge $timeout ]]; then
      echo ""
      echo "ERROR: Timeout after ${timeout}s — ${color} pods not Ready."
      echo "       kubectl get pods -l color=${color}"
      echo "       ArgoCD may still be syncing — check its UI or run get-cluster-state."
      return 1  # caller must handle (|| exit 1) or rely on set -e
    fi

    sleep $interval
    elapsed=$((elapsed + interval))
  done
}

# Run bin/magento inside TARGET_POD as www-data.
magento_cmd() {
  kubectl exec "$TARGET_POD" -- bash -c \
    "cd /var/www/html && (command -v gosu >/dev/null 2>&1 && gosu www-data bin/magento $* || bin/magento $*)"
}

# Run mysql inside TARGET_POD. Pass mysql args as a single string.
mysql_pod() {
  kubectl exec "$TARGET_POD" -- bash -c \
    "mysql -h '${DB_HOST}' -u '${DB_USER}' -p'${DB_PASS}' ${1}"
}

# ── Color detection ──────────────────────────────────────────────────────────

get_active_color() {
  kubectl get svc magento-svc -o jsonpath='{.spec.selector.color}' 2>/dev/null || echo ""
}

get_idle_color() {
  local active
  active=$(get_active_color)
  [[ -n "$active" ]] || { echo "ERROR: Cannot read active color from magento-svc. Is kubectl configured?" >&2; return 1; }
  case "$active" in
    blue)  echo "green" ;;
    green) echo "blue"  ;;
    *)     echo "ERROR: Unexpected color '${active}'." >&2; return 1 ;;
  esac
}

# ── Overlay helpers ──────────────────────────────────────────────────────────

get_overlay_path() { echo "cluster/overlay/kustomization.yaml"; }

# Replace value on a marker-annotated line: value: X  # MARKER
set_overlay_marker() {
  local overlay="$1" marker="$2" value="$3"
  sed -i "s|value: [^ ]* *# ${marker}|value: ${value}  # ${marker}|" "$overlay"
}

# Replace image tag on a marker-annotated line: newTag: X  # MARKER
set_overlay_tag() {
  local overlay="$1" marker="$2" tag="$3"
  sed -i "s|newTag: .* # ${marker}|newTag: ${tag}   # ${marker}|" "$overlay"
}

# ── Git helpers ──────────────────────────────────────────────────────────────

git_push() {
  local branch="${CI_COMMIT_BRANCH:-$(git rev-parse --abbrev-ref HEAD)}"
  git pull --rebase origin "${branch}"
  git push origin HEAD:refs/heads/"${branch}"
}

git_setup_ci() {
  git config --global user.email "ci-bot@example.com"
  git config --global user.name "GitLab CI"
  git remote set-url origin "https://oauth2:${GITLAB_TOKEN}@github.com/sajonaro/magento-eks-platform.git"
}

# ── Overlay commit ───────────────────────────────────────────────────────────

# Diff, stage, commit, push overlay changes. Idempotent (no-op if remote is current).
# Usage: commit_overlay_changes <overlay_path> <commit_message> [no-refresh]
commit_overlay_changes() {
  local overlay="$1" msg="$2" refresh_mode="${3:-refresh}"
  local _branch="${CI_COMMIT_BRANCH:-$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo stage)}"

  echo "Changes made:"
  git diff "$overlay"
  echo ""

  # Save desired content, hard-reset to remote tip to avoid accidentally
  # committing changes from concurrent jobs, then restore only our overlay.
  local new_content
  new_content=$(cat "$overlay")

  git fetch origin "$_branch"
  git reset --hard FETCH_HEAD

  printf '%s\n' "$new_content" > "$overlay"
  git add "$overlay"

  if git diff --cached --quiet; then
    echo "[OK] No changes — overlay already up to date on remote."
    return 0
  fi

  git commit -m "$msg"

  if ! git push origin HEAD:refs/heads/"$_branch"; then
    echo "  [WARN] Push rejected — rebasing and retrying..."
    git pull --rebase origin "$_branch"
    git push origin HEAD:refs/heads/"$_branch"
  fi

  [[ "$refresh_mode" == "no-refresh" ]] || argocd_refresh
}

# ── Slack ────────────────────────────────────────────────────────────────────

notify_slack() {
  local message="$1"
  [[ -n "${SLACK_WEBHOOK_URL:-}" ]] || return 0
  local payload http_code
  payload=$(jq -n --arg text "$message" '{"text": $text}')
  http_code=$(curl -s -o /dev/null -w "%{http_code}" \
    -X POST -H 'Content-type: application/json' \
    --data "$payload" "$SLACK_WEBHOOK_URL" 2>/dev/null)
  if [[ "$http_code" == "200" ]]; then
    echo "[OK] Slack notification sent (HTTP ${http_code})"
  else
    echo "[WARN] Slack notification failed (HTTP ${http_code})" >&2
  fi
}

# ── ArgoCD ───────────────────────────────────────────────────────────────────

# Trigger immediate hard-refresh (bypasses git cache).
argocd_refresh() {
  local app_name="magento-${ENV:-staging}"
  kubectl annotate application "$app_name" -n argocd \
    argocd.argoproj.io/refresh=hard --overwrite 2>/dev/null \
    && echo "[OK] ArgoCD hard-refresh triggered for ${app_name}" \
    || echo "[WARN] Could not annotate ArgoCD app — will rely on polling interval"
}

# Wait for ArgoCD to apply the target color to magento-svc selector.
# Re-triggers hard refresh every 30s if stuck.
argocd_wait_sync() {
  local target_color="$1" timeout="${2:-180}"
  local app_name="magento-${ENV:-staging}"
  local waited=0 last_refresh=0

  echo ""
  echo "Waiting for ArgoCD to sync magento-svc selector to color=${target_color} (up to ${timeout}s)..."

  while true; do
    local live_color
    live_color=$(kubectl get svc magento-svc \
      -o jsonpath='{.spec.selector.color}' 2>/dev/null || echo "unknown")

    [[ "$live_color" != "$target_color" ]] || {
      echo "  ✓ magento-svc selector is now color=${target_color}"
      return 0
    }

    if [[ "$waited" -ge "$timeout" ]]; then
      echo "  ERROR: Timed out after ${timeout}s — selector still '${live_color}'"
      echo ""
      echo "  ArgoCD application status:"
      kubectl get application "${app_name}" -n argocd \
        -o jsonpath='  sync={.status.sync.status} health={.status.health.status} revision={.status.sync.revision}{"\n"}' \
        2>/dev/null || true
      echo ""
      echo "  Recent ArgoCD conditions:"
      kubectl get application "${app_name}" -n argocd \
        -o jsonpath='{range .status.conditions[*]}  [{.type}] {.message}{"\n"}{end}' \
        2>/dev/null || true
      echo ""
      echo "  Run: kubectl describe application ${app_name} -n argocd | tail -30"
      return 1
    fi

    # Re-trigger refresh every 30s
    if [[ "$((waited - last_refresh))" -ge 30 ]]; then
      last_refresh="$waited"
      argocd_refresh
    fi

    local sync_status health_status
    sync_status=$(kubectl get application "${app_name}" -n argocd \
      -o jsonpath='{.status.sync.status}' 2>/dev/null || echo "?")
    health_status=$(kubectl get application "${app_name}" -n argocd \
      -o jsonpath='{.status.health.status}' 2>/dev/null || echo "?")

    echo "    selector='${live_color}'... (${waited}s) [argocd: sync=${sync_status} health=${health_status}]"
    sleep 5
    waited=$((waited + 5))
  done
}

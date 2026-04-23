#!/bin/bash
# get-cluster-state.sh — Read-only diagnostic: prints a snapshot of the current cluster state.
#
# Usage: ./get-cluster-state.sh [ENV_NAME]
#   ENV_NAME — optional label printed in the header (e.g. "staging", "production")
#
# Prerequisites: kubectl must be configured and pointing at the target cluster.

set -euo pipefail

# Source repo-level .env if present.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
[ -f "${REPO_ROOT}/.env" ] && . "${REPO_ROOT}/.env"

: "${DOMAIN:=example.com}"

ENV="${1:-unknown}"

# ── ANSI colors ────────────────────────────────────────────────────────────────
BLUE_C="\033[1;34m"
GREEN_C="\033[1;32m"
YELLOW="\033[1;33m"
RESET="\033[0m"

# Print a colored color name (blue → bold-blue, green → bold-green)
color_label() {
  case "$1" in
    blue)  printf "%b" "${BLUE_C}blue${RESET}" ;;
    green) printf "%b" "${GREEN_C}green${RESET}" ;;
    *)     printf "%s" "$1" ;;
  esac
}

# Print a top-level section header with double blank-line spacer
# Pads with ━ characters to a fixed width of 44 visible characters.
section_header() {
  local title="$1"
  local total=44
  local pad=$(( total - ${#title} - 1 ))
  local dashes
  printf -v dashes '%*s' "$pad" '' && dashes="${dashes// /━}"
  echo ""
  echo ""
  echo "$title $dashes"
  echo ""
}

# Print the per-color sub-header: "  <color> (ACTIVE|idle)" + separator line
color_group_header() {
  local color="$1" active="$2"
  printf "  "
  color_label "$color"
  if [ "$color" = "$active" ]; then
    echo -e " ${YELLOW}(ACTIVE)${RESET}"
    echo -e "${YELLOW}  ────────────────────────────────────────────────────${RESET}"
  else
    echo " (idle)"
    echo "  ────────────────────────────────────────────────────"
  fi
}

# ── Main header ────────────────────────────────────────────────────────────────
echo "=========================================="
echo "${ENV} CLUSTER STATE"
echo "=========================================="

ACTIVE_COLOR=$(kubectl get svc magento-svc \
  -o jsonpath='{.spec.selector.color}' 2>/dev/null || echo "unknown")

# ── Traffic routing ────────────────────────────────────────────────────────────
section_header "TRAFFIC ROUTING"
printf "  Live traffic → "
color_label "$ACTIVE_COLOR"
printf "  (magento-svc selector: color=%s)\n" "$ACTIVE_COLOR"
echo ""

# ── Ingress URLs ───────────────────────────────────────────────────────────────
MAIN_ALB=$(kubectl get ingress magento-ingress \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
BLUE_ALB=$(kubectl get ingress magento-ingress-blue \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
GREEN_ALB=$(kubectl get ingress magento-ingress-green \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)

section_header "INGRESS URLs"

[ -n "$MAIN_ALB" ] \
  && echo "  Main  : https://stage-magento.${DOMAIN}  (Cloudflare → $MAIN_ALB)" \
  || echo "  Main  : (ALB not ready yet)"

for ALB_COLOR in blue green; do
  ALB_VAR="${ALB_COLOR^^}_ALB"
  ALB="${!ALB_VAR}"
  URL_HOST="stg-magento-${ALB_COLOR}.${DOMAIN}"
  if [ -n "$ALB" ]; then
    if [ "$ALB_COLOR" = "$ACTIVE_COLOR" ]; then
      printf "  "
      color_label "$ALB_COLOR"
      printf "  : https://%s  ← ACTIVE  (ALB: %s)\n" "$URL_HOST" "$ALB"
    else
      printf "  "
      color_label "$ALB_COLOR"
      printf "  : https://%s  (ALB: %s)\n" "$URL_HOST" "$ALB"
    fi
  else
    printf "  "
    color_label "$ALB_COLOR"
    echo "  : (ALB not ready yet)"
  fi
done
echo ""

# ── Storefront health (application-layer probe) ───────────────────────────────
# Hits each color's PUBLIC hostname from the script runner so the probe path
# matches what real users hit (Cloudflare → ALB → nginx → php-fpm → Magento).
#
# Why this exists: today's "site unreachable" bug had pods Ready, ALB targets
# Healthy, /nginx-health returning 200 — but Magento was serving 302 →
# http://localhost/ for every request because its config cache was poisoned
# at image build time. That class of bug is invisible to TCP/L7 ALB checks
# AND invisible to bin/magento config:show (which bypasses the runtime cache
# layer). The only way to catch it is to actually GET / and look at the
# response. This section does exactly that.
#
# Probing from the runner (not from inside a pod) avoids the cross-node
# pod-to-pod networking flakiness we've also seen, and means this probe stays
# useful even when in-cluster service routing is partially broken.
section_header "STOREFRONT HEALTH"

if ! command -v curl >/dev/null 2>&1; then
  echo "    (curl not available on this host — skipping app-layer probe)"
else
  probe_storefront() {
    local url="$1" label="$2"
    # %{http_code}  — first response status (we do NOT follow redirects, so a
    #                 302 stays a 302 and we see exactly what Magento emits).
    # %{redirect_url} — absolute URL the Location header resolves to, empty
    #                 when no Location header is present.
    # 5s connect, 15s total — fast enough to keep the diagnostic snappy,
    # generous enough that a cold-cache Magento bootstrap (~1-2s) doesn't
    # report a false negative.
    local result
    result=$(curl -s -o /dev/null --connect-timeout 5 --max-time 15 \
      -w 'http=%{http_code} time=%{time_total}s redirect=%{redirect_url}' \
      "$url" 2>/dev/null) || result="http=000 time=error redirect="
    printf "    %-22s  %s\n" "$label" "$result"

    # Specifically flag the cache-poisoning regression that bit us before.
    # If you see this alert, the recovery is documented in
    # cluster/base/magento-php-fpm-deployment-green.yaml (var/cache emptyDir
    # volumeMount comment block).
    if echo "$result" | grep -q 'redirect=http://localhost'; then
      printf "      %bMagento is redirecting to http://localhost — config cache poisoned.%b\n" \
        "$YELLOW" "$RESET"
      echo "        Quick recovery: flush cache on EVERY php-fpm replica of the color, e.g."
      echo "          for p in \$(kubectl get pods -l color=<color>,component=php-fpm -o name); do"
      echo "            kubectl exec \$p -- bin/magento cache:flush"
      echo "          done"
      echo "        Permanent fix is the var/cache emptyDir mount in the green Deployment."
    fi
  }

  probe_storefront "https://stage-magento.${DOMAIN}/"     "Main (live)"
  probe_storefront "https://stg-magento-blue.${DOMAIN}/"  "Blue"
  probe_storefront "https://stg-magento-green.${DOMAIN}/" "Green"
fi
echo ""

# ── Deployments (grouped by color) ────────────────────────────────────────────
section_header "DEPLOYMENTS"

for COLOR in blue green; do
  color_group_header "$COLOR" "$ACTIVE_COLOR"
  kubectl get deployments -l "color=${COLOR}" \
    -o custom-columns="    NAME:.metadata.name,DESIRED:.spec.replicas,READY:.status.readyReplicas,AVAILABLE:.status.availableReplicas,IMAGE:.spec.template.spec.containers[0].image" \
    2>/dev/null || echo "    (no ${COLOR} deployments found)"
  echo ""
done

# ── Pods (grouped by color) ────────────────────────────────────────────────────
section_header "PODS"

for COLOR in blue green; do
  color_group_header "$COLOR" "$ACTIVE_COLOR"
  kubectl get pods -l "color=${COLOR}" -o wide 2>/dev/null \
    || echo "    (no ${COLOR} pods running)"
  echo ""
done

# ── Consumers (grouped by color) ──────────────────────────────────────────────
section_header "CONSUMERS"

for COLOR in blue green; do
  color_group_header "$COLOR" "$ACTIVE_COLOR"
  kubectl get deployment "magento-consumer-${COLOR}" \
    -o custom-columns="    NAME:.metadata.name,DESIRED:.spec.replicas,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image" \
    2>/dev/null || echo "    (not found)"
  echo ""
done

# ── Cron (singleton) ──────────────────────────────────────────────────────────
section_header "CRON (singleton — cron:run + consumer dispatch)"

CRON_DEPLOY=$(kubectl get deployment magento-cron \
  -o custom-columns="    NAME:.metadata.name,DESIRED:.spec.replicas,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image" \
  --no-headers 2>/dev/null || true)
if [[ -n "$CRON_DEPLOY" ]]; then
  echo "    NAME                DESIRED   READY    IMAGE"
  echo "$CRON_DEPLOY"
  echo ""
  # Pod details + restarts
  kubectl get pods -l component=cron \
    -o custom-columns="    POD:.metadata.name,STATUS:.status.phase,RESTARTS:.status.containerStatuses[0].restartCount,AGE:.metadata.creationTimestamp" \
    --no-headers 2>/dev/null || true
  # Heartbeat — how recently cron:run completed
  CRON_POD=$(kubectl get pod -l component=cron -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  if [[ -n "$CRON_POD" ]]; then
    HEARTBEAT=$(kubectl exec "$CRON_POD" -- cat /tmp/cron-heartbeat 2>/dev/null || true)
    if [[ -n "$HEARTBEAT" ]]; then
      NOW=$(date +%s)
      AGO=$(( NOW - HEARTBEAT ))
      echo "  last cron:run heartbeat: ${AGO}s ago"
    else
      echo "  last cron:run heartbeat: (no heartbeat yet — pod may be starting)"
    fi
  fi
else
  echo "  (magento-cron deployment not found)"
fi
# env.php-active secret (cron depends on this)
ACTIVE_SECRET=$(kubectl get secret magento-env-php-active --no-headers 2>/dev/null || true)
if [[ -n "$ACTIVE_SECRET" ]]; then
  echo "  magento-env-php-active: ✓ ${ACTIVE_SECRET}"
else
  echo "  magento-env-php-active: ✗ MISSING — cron pod will start without credentials"
fi
echo ""

# ── PHP-FPM image tags ─────────────────────────────────────────────────────────
section_header "PHP-FPM IMAGE TAGS"

for COLOR in blue green; do
  color_group_header "$COLOR" "$ACTIVE_COLOR"
  kubectl get pods -l "color=${COLOR}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"  →  "}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' \
    2>/dev/null | grep php-fpm || echo "    (no php-fpm pods running)"
  echo ""
done

# ── HPA scaling floors ─────────────────────────────────────────────────────────
# Shows minReplicas (floor set by scale-out/scale-in) and current/max replicas
# for each color's nginx and php-fpm HPAs.
section_header "HPA SCALING FLOORS"

for COLOR in blue green; do
  color_group_header "$COLOR" "$ACTIVE_COLOR"
  for COMPONENT in nginx php-fpm; do
    HPA_NAME="magento-${COMPONENT}-${COLOR}-hpa"
    HPA_INFO=$(kubectl get hpa "$HPA_NAME" \
      -o jsonpath='min={.spec.minReplicas} current={.status.currentReplicas} max={.spec.maxReplicas}' \
      2>/dev/null || echo "(not found)")
    printf "    %-28s  %s\n" "${HPA_NAME}" "${HPA_INFO}"
  done
    HPA_NAME="magento-consumer-${COLOR}-hpa"
    HPA_INFO=$(kubectl get hpa "$HPA_NAME" \
      -o jsonpath='min={.spec.minReplicas} current={.status.currentReplicas} max={.spec.maxReplicas}' \
      2>/dev/null || echo "(not found)")
    printf "    %-28s  %s\n" "${HPA_NAME}" "${HPA_INFO}"
  echo ""
done

# ── OpenSearch ─────────────────────────────────────────────────────────────────
section_header "OPENSEARCH  (shared service)"

OS_DEPLOY=$(kubectl get deployment opensearch \
  -o custom-columns="    NAME:.metadata.name,DESIRED:.spec.replicas,READY:.status.readyReplicas,AVAILABLE:.status.availableReplicas,IMAGE:.spec.template.spec.containers[0].image" \
  2>/dev/null || echo "    (opensearch deployment not found)")
echo "$OS_DEPLOY"
echo ""

OS_PODS=$(kubectl get pods -l component=opensearch -o wide 2>/dev/null \
  || echo "    (no opensearch pods running)")
echo "$OS_PODS"

# Show cluster health if OpenSearch pod is Running
OS_POD=$(kubectl get pod -l component=opensearch \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [[ -n "$OS_POD" ]]; then
  OS_STATUS=$(kubectl get pod "$OS_POD" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  if [[ "$OS_STATUS" == "Running" ]]; then
    OS_HEALTH=$(kubectl exec "$OS_POD" -- \
      curl -sf http://localhost:9200/_cluster/health?pretty=false 2>/dev/null \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print('status=%s  nodes=%s  shards=%s'%(d.get('status','?'),d.get('number_of_nodes','?'),d.get('active_shards','?')))" \
      2>/dev/null || echo "    (health check failed)")
    echo "  cluster health: $OS_HEALTH"
  fi
fi
echo ""

# ── Deployment history ─────────────────────────────────────────────────────────
echo ""
echo ""
bash "$(dirname "$0")/deployment-history.sh" 50

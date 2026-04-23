#!/bin/bash
# validate-deployment-ready.sh — Validates blue/green deployment readiness
#
# Ensures deployments are properly scaled up and all pods are Ready before
# a traffic switch is allowed. Prevents 503 errors caused by switching to
# deployments that are scaled to 0 or still coming up.
#
# Designed for NON-INTERACTIVE (CI/CD) mode only — no prompts, fails hard.
#
# Usage: source this file, then call validate_deployment_ready <color>
#
#   source "$(dirname "$0")/validate-deployment-ready.sh"
#   validate_deployment_ready "$COLOR"
#
# Exit codes:
#   0 — all pods for <color> are Ready
#   1 — deployments scaled to 0 OR pods not fully ready (hard fail)

validate_deployment_ready() {
  local COLOR="$1"

  if [[ -z "$COLOR" ]]; then
    echo "ERROR: validate_deployment_ready requires a color argument (blue|green)"
    exit 1
  fi

  local NGINX_READY NGINX_DESIRED PHP_READY PHP_DESIRED

  NGINX_DESIRED=$(kubectl get deployment "magento-nginx-${COLOR}" \
    -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")
  NGINX_READY=$(kubectl get deployment "magento-nginx-${COLOR}" \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")

  PHP_DESIRED=$(kubectl get deployment "magento-php-fpm-${COLOR}" \
    -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "0")
  PHP_READY=$(kubectl get deployment "magento-php-fpm-${COLOR}" \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")

  # Treat empty readyReplicas (field absent when 0) as 0
  NGINX_READY="${NGINX_READY:-0}"
  PHP_READY="${PHP_READY:-0}"

  echo "Checking ${COLOR} deployments are ready..."
  echo "  Nginx ${COLOR}:   ${NGINX_READY}/${NGINX_DESIRED} replicas ready"
  echo "  PHP-FPM ${COLOR}: ${PHP_READY}/${PHP_DESIRED} replicas ready"
  echo ""

  # ── HARD BLOCK: desired replicas = 0 ──────────────────────────────────────
  # This is the primary safety guard. Switching to a deployment scaled to 0
  # guarantees 503 errors for all users.
  if [[ "$NGINX_DESIRED" == "0" || "$PHP_DESIRED" == "0" ]]; then
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "ERROR: Cannot switch traffic to '${COLOR}' — deployments are scaled to 0!"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  magento-nginx-${COLOR}:   DESIRED=${NGINX_DESIRED}"
    echo "  magento-php-fpm-${COLOR}: DESIRED=${PHP_DESIRED}"
    echo ""
    echo "Fix: run 'update-image-of-idle-deployment' first:"
    echo "  1. Trigger CI job: update-image-of-idle-deployment"
    echo "        IMAGE_TAG=<your-tag>  DESIRED_REPLICAS=2"
    echo "  2. Wait for job to succeed (polls until all pods are Ready)"
    echo "  3. QA-test at the idle-color ingress URL (shown by get-cluster-state)"
    echo "  4. Then trigger: switch-traffic"
    echo ""
    exit 1
  fi

  # ── HARD BLOCK: pods not fully ready ──────────────────────────────────────
  # Desired > 0 but not all pods passed readiness probes yet.
  # Switching now would cause partial errors (some requests hit unready pods).
  if [[ "$NGINX_READY" != "$NGINX_DESIRED" || "$PHP_READY" != "$PHP_DESIRED" ]]; then
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "ERROR: Cannot switch traffic to '${COLOR}' — pods are not fully ready!"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    echo "  magento-nginx-${COLOR}:   ${NGINX_READY}/${NGINX_DESIRED} ready"
    echo "  magento-php-fpm-${COLOR}: ${PHP_READY}/${PHP_DESIRED} ready"
    echo ""
    echo "Fix: wait for pods to become Ready, then re-trigger switch-traffic."
    echo "  kubectl get pods -l color=${COLOR} -w"
    echo ""
    exit 1
  fi

  echo "  ✓ ${COLOR} deployments are fully ready (nginx: ${NGINX_READY}/${NGINX_DESIRED}, php-fpm: ${PHP_READY}/${PHP_DESIRED})"
  echo ""
}

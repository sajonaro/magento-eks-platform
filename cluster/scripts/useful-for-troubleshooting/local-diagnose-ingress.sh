#!/bin/bash
################################################################################
# local-diagnose-ingress.sh
#
# Comprehensive diagnostic script for Magento staging cluster ingress and 
# deployment health. Performs authentication via MFA, then runs systematic
# checks on ALB connectivity, pod health, filesystem structure, and application
# endpoints.
#
# Usage: 
#   ./cluster/scripts/local-diagnose-ingress.sh <MFA_CODE>
#
# Requirements:
#   - aws CLI with 'dev' profile configured
#   - jq, curl, kubectl, nslookup
#
# Output:
#   - Console output (tee'd to /tmp/diagnose-ingress-output.txt)
#   - Temp files: /tmp/green-response.html, /tmp/green-index-response.html
#
# Exit codes:
#   0 - Script completed successfully (does not indicate cluster health)
#   1 - Missing MFA code or authentication failure
################################################################################

set -euo pipefail

# Source repo-level .env if present.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
[ -f "${REPO_ROOT}/.env" ] && . "${REPO_ROOT}/.env"
: "${DOMAIN:=example.com}"

# Configuration constants
readonly OUTPUT="/tmp/diagnose-ingress-output.txt"

# Validate input
MFA_CODE="${1:-}"
if [ -z "$MFA_CODE" ]; then
  echo "Error: MFA code required"
  echo "Usage: $0 <MFA_CODE>"
  exit 1
fi

# Redirect all output to both console and file
exec > >(tee "$OUTPUT") 2>&1

################################################################################
# SECTION 1: AUTHENTICATION
# Delegates to authenticate-to-kubectl.sh which handles MFA + role assumption
################################################################################

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "AUTHENTICATION"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "${SCRIPT_DIR}/authenticate-to-kubectl.sh" "${MFA_CODE}"

################################################################################
# SECTION 2: INGRESS & LOAD BALANCER CHECKS
# Verifies ALB hostnames, DNS resolution, and basic HTTP connectivity
################################################################################

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "INGRESS & LOAD BALANCER STATUS"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

echo "→ Step 4: Ingress resource ALB mappings"
echo "  Purpose: Shows which ALB serves each ingress (main, blue, green)"
kubectl get ingress magento-ingress magento-ingress-blue magento-ingress-green \
  -o custom-columns="NAME:.metadata.name,HOST:.spec.rules[0].host,ALB:.status.loadBalancer.ingress[0].hostname"

# Extract ALB hostnames for use in later tests
BLUE_ALB=$(kubectl get ingress magento-ingress-blue -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || echo "")
GREEN_ALB=$(kubectl get ingress magento-ingress-green -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || echo "")

echo ""
echo "→ Step 5: Direct ALB health checks (bypass Cloudflare)"
echo "  Purpose: Tests ALB → nginx connectivity without Cloudflare caching/proxy"
echo "  Endpoint: /nginx-health (static endpoint, no PHP/app dependencies)"
for COLOR in blue green; do
  ALB_VAR="${COLOR^^}_ALB"
  ALB="${!ALB_VAR}"
  HOST="stg-magento-${COLOR}.${DOMAIN}"
  
  if [ -z "$ALB" ]; then
    echo "  ⚠ $COLOR: ALB hostname not found in ingress status"
    continue
  fi
  
  RESULT=$(curl -s -o /dev/null -w "HTTP %{http_code}  time=%{time_total}s" \
    -H "Host: $HOST" "http://${ALB}/nginx-health" --max-time 10 2>&1 || echo "UNREACHABLE/TIMEOUT")
  echo "  • $HOST → $RESULT"
done

echo ""
echo "→ Step 6: DNS resolution check"
echo "  Purpose: Verifies DNS points to expected IPs (ALB vs Cloudflare proxy)"
for HOST in stg-magento-blue.${DOMAIN} stg-magento-green.${DOMAIN}; do
  echo ""
  echo "  $HOST:"
  nslookup "$HOST" 2>&1 | grep -E "(Server:|Address:|Name:)" | sed 's/^/    /'
done

################################################################################
# SECTION 3: POD FILESYSTEM & CONFIGURATION
# Verifies container filesystems, mounts, and critical file locations
################################################################################

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "GREEN DEPLOYMENT FILESYSTEM ANALYSIS"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

echo "→ Step 7: Container root directory contents"
echo "  Purpose: Verifies ECR image has application files at /var/www/html"
echo ""
echo "  nginx-green container:"
kubectl exec deployment/magento-nginx-green -- ls -la /var/www/html/ 2>&1 | head -15 | sed 's/^/    /'

echo ""
echo "  php-fpm-green container:"
kubectl exec deployment/magento-php-fpm-green -- ls -la /var/www/html/ 2>&1 | head -15 | sed 's/^/    /'

echo ""
echo "→ Step 8: Static content directory check"
echo "  Purpose: Verifies pub/static has compiled CSS/JS (empty = not deployed yet)"
echo ""
echo "  nginx-green pub/static:"
kubectl exec deployment/magento-nginx-green -- ls -la /var/www/html/pub/static/ 2>&1 | head -10 | sed 's/^/    /'

echo ""
echo "  php-fpm-green pub/static:"
kubectl exec deployment/magento-php-fpm-green -- ls -la /var/www/html/pub/static/ 2>&1 | head -10 | sed 's/^/    /'

echo ""
echo "→ Step 9: index.php location verification"
echo "  Purpose: Finds Magento entry point (critical for PHP-FPM routing)"
echo "  Context: Magento 2 uses /pub as web root, so index.php is in pub/ subdirectory"
echo ""
echo "  Checking /var/www/html/index.php:"
if kubectl exec deployment/magento-nginx-green -- ls -la /var/www/html/index.php 2>/dev/null; then
  echo "    ✓ Found at root level"
else
  echo "    ✗ Not found (expected for Magento 2 - should be in pub/)"
fi

echo ""
echo "  Checking /var/www/html/pub/index.php:"
if kubectl exec deployment/magento-nginx-green -- ls -la /var/www/html/pub/index.php 2>/dev/null; then
  echo "    ✓ Found in pub/ subdirectory (correct for Magento 2)"
else
  echo "    ✗ Not found (ERROR - Magento won't work)"
fi

echo ""
echo "  All index.php locations in container:"
kubectl exec deployment/magento-nginx-green -- find /var/www/html -name "index.php" -type f 2>&1 | head -10 | sed 's/^/    /'

################################################################################
# SECTION 4: NGINX CONFIGURATION & LOGS
# Checks nginx settings and recent error logs
################################################################################

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "NGINX CONFIGURATION & ERROR LOGS"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

echo "→ Step 10: Nginx web root configuration"
echo "  Purpose: Shows where nginx looks for files (must match index.php location)"
echo "  Expected: 'root /var/www/html/pub;' for Magento 2"
echo ""
kubectl exec deployment/magento-nginx-green -- cat /etc/nginx/conf.d/default.conf 2>&1 | \
  grep -E '(server_name|root|index|location /)' | head -10 | sed 's/^/    /'

echo ""
echo "→ Step 11: Recent nginx errors"
echo "  Purpose: Identifies runtime issues (e.g., 'Primary script unknown' = wrong root path)"
echo ""
ERRORS=$(kubectl logs deployment/magento-nginx-green --tail=20 2>&1 | grep -i "error\|warn" || echo "")
if [ -n "$ERRORS" ]; then
  echo "$ERRORS" | sed 's/^/    /'
else
  echo "    ✓ No errors in last 20 log lines"
fi

echo ""
echo "→ Step 12: Recent PHP-FPM errors"
echo "  Purpose: Checks for PHP application errors"
echo ""
PHP_ERRORS=$(kubectl logs deployment/magento-php-fpm-green --tail=20 2>&1 | grep -i "error\|warn" || echo "")
if [ -n "$PHP_ERRORS" ]; then
  echo "$PHP_ERRORS" | sed 's/^/    /'
else
  echo "    ✓ No errors in last 20 log lines"
fi

################################################################################
# SECTION 5: ENDPOINT TESTING
# Tests actual HTTP responses from application endpoints
################################################################################

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "APPLICATION ENDPOINT TESTING"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

if [ -n "$GREEN_ALB" ]; then
  echo "→ Step 13: Green deployment HTTP responses"
  echo "  Purpose: Tests actual Magento application (not just health endpoint)"
  echo ""
  
  echo "  Test 1: Root path /"
  RESULT=$(curl -s -o /tmp/green-response.html -w "HTTP %{http_code}" \
    -H "Host: stg-magento-green.${DOMAIN}" "http://${GREEN_ALB}/" --max-time 10 2>&1 || echo "UNREACHABLE")
  echo "    Status: $RESULT"
  echo "    Response preview (first 200 chars):"
  head -c 200 /tmp/green-response.html 2>&1 | sed 's/^/      /' || echo "      (empty response)"
  
  echo ""
  echo "  Test 2: Direct index.php request"
  echo "    Purpose: Bypasses nginx rewrite rules to test PHP-FPM directly"
  RESULT2=$(curl -s -o /tmp/green-index-response.html -w "HTTP %{http_code}" \
    -H "Host: stg-magento-green.${DOMAIN}" "http://${GREEN_ALB}/index.php" --max-time 10 2>&1 || echo "UNREACHABLE")
  echo "    Status: $RESULT2"
  echo "    Response preview (first 200 chars):"
  head -c 200 /tmp/green-index-response.html 2>&1 | sed 's/^/      /' || echo "      (empty response)"
else
  echo "⚠ Green ALB hostname not available - skipping endpoint tests"
fi

################################################################################
# SECTION 6: COMPARISON WITH WORKING DEPLOYMENT
# Checks blue deployment for reference (working configuration)
################################################################################

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "BLUE DEPLOYMENT REFERENCE (WORKING CONFIG)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

echo "→ Step 14: Blue deployment index.php location"
echo "  Purpose: Shows where working blue deployment has index.php for comparison"
echo ""
echo "  Checking /app/index.php:"
if kubectl exec deployment/magento-nginx-blue -- ls -la /app/index.php 2>/dev/null | sed 's/^/    /'; then
  echo "    ✓ Found at /app/index.php"
else
  echo "    ✗ Not found at /app/index.php"
fi

echo ""
echo "  Checking /app/pub/index.php:"
if kubectl exec deployment/magento-nginx-blue -- ls -la /app/pub/index.php 2>/dev/null | sed 's/^/    /'; then
  echo "    ✓ Found at /app/pub/index.php"
else
  echo "    ✗ Not found at /app/pub/index.php"
fi

################################################################################
# SUMMARY
################################################################################

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "DIAGNOSTIC COMPLETE"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "Full output saved to: $OUTPUT"
echo ""
echo "Key troubleshooting tips:"
echo "  • HTTP 404 'File not found' → Check nginx root path matches index.php location"
echo "  • 'Primary script unknown' → PHP-FPM can't find script (wrong SCRIPT_FILENAME)"
echo "  • Empty pub/static → Run static content deploy or mount from different source"
echo "  • ALB health 200 but app 404 → nginx/PHP config issue, not infrastructure"
echo ""

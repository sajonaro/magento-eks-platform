#!/bin/bash
# Run bin/magento cron:run once inside an interactive pod for auditing.
#
# Use this BEFORE enabling the cron deployment to see what jobs fire,
# check for email-sending jobs, and verify no surprises.
#
# Usage: ./dry-run-cron.sh <MFA_CODE> [green|blue]
#   Defaults to the currently active color.
#
# Optional: pass DISABLE_SMTP=1 to disable outbound email first.
#   DISABLE_SMTP=1 ./dry-run-cron.sh <MFA_CODE>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "${SCRIPT_DIR}/authenticate-to-kubectl.sh" "${1:?Usage: $0 <MFA_CODE> [green|blue]}"
shift

COLOR="${1:-$(kubectl get svc magento-svc -o jsonpath='{.spec.selector.color}' 2>/dev/null || echo green)}"
POD=$(kubectl get pod -l "component=php-fpm,color=${COLOR}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

if [[ -z "$POD" ]]; then
  echo "ERROR: no php-fpm pod found for color=${COLOR}"
  exit 1
fi

echo "Target: ${POD} (${COLOR})"
echo ""

if [[ "${DISABLE_SMTP:-0}" == "1" ]]; then
  echo "→ Disabling SMTP (system/smtp/disable = 1) ..."
  kubectl exec "$POD" -- php bin/magento config:set system/smtp/disable 1
  echo "  Done. Re-enable with: kubectl exec $POD -- php bin/magento config:set system/smtp/disable 0"
  echo ""
fi

echo "→ Listing pending cron jobs in cron_schedule ..."
kubectl exec "$POD" -- php -r "
\$env = include '/var/www/html/app/etc/env.php';
\$db = \$env['db']['connection']['default'];
\$pdo = new PDO(\"mysql:host={\$db['host']};dbname={\$db['dbname']}\", \$db['username'], \$db['password']);
\$rows = \$pdo->query(\"SELECT job_code, status, COUNT(*) as cnt FROM cron_schedule GROUP BY job_code, status ORDER BY job_code, status\")->fetchAll(PDO::FETCH_ASSOC);
foreach (\$rows as \$r) echo sprintf(\"  %-50s %-10s %d\n\", \$r['job_code'], \$r['status'], \$r['cnt']);
if (empty(\$rows)) echo \"  (empty — no jobs scheduled yet)\n\";
"
echo ""

echo "→ Running: bin/magento cron:run (default group) ..."
echo "─────────────────────────────────────────────────"
kubectl exec "$POD" -- php bin/magento cron:run 2>&1
echo "─────────────────────────────────────────────────"
echo ""

echo "→ Running: bin/magento cron:run --group=index ..."
echo "─────────────────────────────────────────────────"
kubectl exec "$POD" -- php bin/magento cron:run --group=index 2>&1
echo "─────────────────────────────────────────────────"
echo ""

echo "→ Post-run cron_schedule status ..."
kubectl exec "$POD" -- php -r "
\$env = include '/var/www/html/app/etc/env.php';
\$db = \$env['db']['connection']['default'];
\$pdo = new PDO(\"mysql:host={\$db['host']};dbname={\$db['dbname']}\", \$db['username'], \$db['password']);
\$rows = \$pdo->query(\"SELECT job_code, status, executed_at, messages FROM cron_schedule WHERE executed_at IS NOT NULL ORDER BY executed_at DESC LIMIT 30\")->fetchAll(PDO::FETCH_ASSOC);
foreach (\$rows as \$r) {
  \$msg = \$r['messages'] ? ' — ' . substr(\$r['messages'], 0, 80) : '';
  echo sprintf(\"  %-50s %-10s %s%s\n\", \$r['job_code'], \$r['status'], \$r['executed_at'], \$msg);
}
"
echo ""
echo "Done. Review output above for unexpected email/external jobs before deploying the cron pod."

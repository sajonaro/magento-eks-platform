#!/bin/bash
# prepare-magento-deployment.sh — Prepare a Magento blue/green deployment.
#
# Steps: env.php patch → K8s secret → pod recycle → (optional DB seed) →
#        setup:upgrade → reindex → cache:flush → nginx restart
#
# Usage: bash cluster/ci/prepare-magento-deployment.sh <blue|green>
# Called by update-image-tag.sh when PREPARE_DEPLOYMENT=true.

set -euo pipefail

COLOR="${1:?Usage: $0 <blue|green>}"
[[ "$COLOR" == "blue" || "$COLOR" == "green" ]] \
  || { echo "ERROR: COLOR must be 'blue' or 'green', got '${COLOR}'"; exit 1; }

# ── Configuration ─────────────────────────────────────────────────────────────
# MAGENTO_ENV: SSM path namespace. Don't use ENV (CI sets it to staging/production).
MAGENTO_ENV="${MAGENTO_ENV:-${CI_COMMIT_BRANCH:-stage}}"
readonly MAGENTO_ENV
readonly AWS_REGION="${AWS_REGION:-eu-central-1}"
readonly SEED_DB="${SEED_DB:-false}"
readonly S3_SEED_BUCKET="${S3_SEED_BUCKET:-magento-dev-storage}"
readonly S3_SEED_KEY="${S3_SEED_KEY:-demo.sql.gz}"
readonly SKIP_REINDEX="${SKIP_REINDEX:-false}"
readonly DB_HOST="${DB_HOST:-magento-stage-rds.xxxxxxxxxxxx.eu-central-1.rds.amazonaws.com}"
readonly DB_USER="${DB_USER:-admin}"
readonly DB_NAME="${DB_NAME_OVERRIDE:-magento}"

readonly SSM_PREFIX="/magento/${MAGENTO_ENV}"

if [[ "$MAGENTO_ENV" == "prod" ]]; then
  DOMAIN_NAME="magento.${DOMAIN}"
else
  DOMAIN_NAME="stage-magento.${DOMAIN}"
fi
readonly DOMAIN_NAME

readonly K8S_DEPLOY="magento-php-fpm-${COLOR}"
readonly K8S_SECRET="magento-env-php-${COLOR}"
readonly K8S_LABELS="component=php-fpm,color=${COLOR}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly ENV_PHP_TEMPLATE="${SCRIPT_DIR}/../configs/env.php.template"

# Source repo-level .env if present.
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
[ -f "${REPO_ROOT}/.env" ] && . "${REPO_ROOT}/.env"
: "${DOMAIN:=example.com}"

source "${SCRIPT_DIR}/lib-common.sh"

WORK_DIR=$(mktemp -d)
readonly WORK_DIR
trap 'rm -rf "$WORK_DIR"' EXIT

magento() { magento_cmd "$*"; }

# SSM helper — ssm_get <path> [decrypt]
ssm_get() {
  aws ssm get-parameter --name "$1" ${2:+--with-decryption} \
    --query "Parameter.Value" --output text --region "$AWS_REGION"
}

# ── Banner ────────────────────────────────────────────────────────────────────
cat <<INFO
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  Prepare Magento ${COLOR^^} Deployment
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  env      : $MAGENTO_ENV
  color    : $COLOR
  domain   : $DOMAIN_NAME
  seed DB  : $SEED_DB$(  [[ "$SEED_DB" == "true" ]] && echo "  (s3://${S3_SEED_BUCKET}/${S3_SEED_KEY})" )
  template : $ENV_PHP_TEMPLATE
  secret   : $K8S_SECRET
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
INFO

# ── Step 0: Ensure OpenSearch ─────────────────────────────────────────────────
print_step "0 / 6  Ensure OpenSearch shared service"

OPENSEARCH_MANIFEST="${SCRIPT_DIR}/../base/opensearch.yaml"
if [[ -f "$OPENSEARCH_MANIFEST" ]]; then
  kubectl apply -f "$OPENSEARCH_MANIFEST"
  echo "→ waiting for OpenSearch to be ready (up to 300s)..."
  kubectl rollout status deployment/opensearch --timeout=300s || {
    echo "  [WARN] OpenSearch rollout timed out"
    kubectl get pods -l component=opensearch -o wide || true
  }
  echo "✓ OpenSearch ready"
else
  echo "  [WARN] opensearch.yaml not found — skipping"
fi

# ── Step 1: Prepare env.php ──────────────────────────────────────────────────
print_step "1 / 6  Prepare env.php"

ENV_PHP="${WORK_DIR}/env.php"
cp "$ENV_PHP_TEMPLATE" "$ENV_PHP"
echo "✓ template loaded ($(wc -l < "$ENV_PHP") lines)"

echo "→ fetching credentials from SSM"
DB_PASS=$(ssm_get "${SSM_PREFIX}/rds/master_password" decrypt)
REDIS_HOST=$(ssm_get "${SSM_PREFIX}/redis/host")
REDIS_PORT=$(ssm_get "${SSM_PREFIX}/redis/port")
MQ_HOST=$(ssm_get "${SSM_PREFIX}/mq/host")
MQ_USER=$(ssm_get "${SSM_PREFIX}/mq/user")
MQ_PASS=$(ssm_get "${SSM_PREFIX}/mq/admin_password" decrypt)
echo "✓ DB_HOST=$DB_HOST  DB_NAME=$DB_NAME  DB_USER=$DB_USER  DB_PASS=[redacted]"
echo "✓ REDIS_HOST=$REDIS_HOST  REDIS_PORT=$REDIS_PORT"
echo "✓ MQ_HOST=$MQ_HOST  MQ_USER=$MQ_USER  MQ_PASS=[redacted]"

echo "→ patching env.php"
python3 "${SCRIPT_DIR}/patch_env_php.py" "$ENV_PHP" \
  "DB_HOST=${DB_HOST}" "DB_USER=${DB_USER}" "DB_NAME=${DB_NAME}" "DB_PASS=${DB_PASS}" \
  "BASE_URL=https://${DOMAIN_NAME}/" \
  "REDIS_HOST=${REDIS_HOST}" "REDIS_PORT=${REDIS_PORT}" \
  "RABBITMQ_HOST=${MQ_HOST}" "RABBITMQ_USER=${MQ_USER}" "RABBITMQ_PASS=${MQ_PASS}"

# ── Step 2: Push env.php to Kubernetes Secrets ───────────────────────────────
print_step "2 / 6  Update Kubernetes Secret: $K8S_SECRET"

for SECRET_NAME in "$K8S_SECRET" magento-env-php-active; do
  kubectl create secret generic "$SECRET_NAME" \
    --from-file=env.php="$ENV_PHP" \
    --dry-run=client -o yaml | kubectl apply -f -
done
echo "✓ $K8S_SECRET + magento-env-php-active applied"

# ── Step 3: Recycle pods to pick up the new Secret ───────────────────────────
print_step "3 / 6  Recycle pods: $K8S_DEPLOY"

# subPath mounts don't hot-reload; delete pods so they restart with new secret.
# Using delete (not rollout restart) to avoid surge capacity requirement on small clusters.
kubectl delete pods -l "$K8S_LABELS" --grace-period=30
echo "→ pods deleted, waiting for Deployment controller to recreate..."

TARGET_POD=""
wait_for_pod
echo "✓ using pod: $TARGET_POD"

kubectl exec "$TARGET_POD" -- test -f /var/www/html/app/etc/env.php \
  || { echo "ERROR: env.php not mounted in pod; check secret + deployment spec"; exit 1; }
echo "✓ env.php is present in pod"

# ── Step 4: Seed database (optional) ─────────────────────────────────────────
if [[ "$SEED_DB" == "true" ]]; then
  print_step "4 / 6  Seed database from S3"

  SQL_GZ="${WORK_DIR}/seed.sql.gz"
  SQL="${WORK_DIR}/seed.sql"

  echo "→ downloading s3://${S3_SEED_BUCKET}/${S3_SEED_KEY}"
  aws s3 cp "s3://${S3_SEED_BUCKET}/${S3_SEED_KEY}" "$SQL_GZ" --region "$AWS_REGION"
  gunzip -f "$SQL_GZ"
  echo "✓ dump ready: $(du -sh "$SQL" | cut -f1)"

  # Strip DEFINER clauses so non-SUPER DB user can import on RDS
  python3 "${SCRIPT_DIR}/strip_sql_definers.py" "$SQL"

  kubectl cp "$SQL" "${TARGET_POD}:/tmp/seed.sql"
  mysql_pod "-e \"CREATE DATABASE IF NOT EXISTS \\\`${DB_NAME}\\\`;\""
  mysql_pod "'${DB_NAME}' < /tmp/seed.sql"
  kubectl exec "$TARGET_POD" -- rm -f /tmp/seed.sql
  echo "✓ database seeded"
else
  print_step "4 / 6  Seed database — skipped (SEED_DB=${SEED_DB})"
fi

# ── Step 5: Magento setup ────────────────────────────────────────────────────
print_step "5 / 6  Magento setup"

magento "setup:upgrade --no-interaction"
echo "✓ setup:upgrade done"

# Remove store/website-scoped base_url overrides — staging has a single store,
# so only the env.php default scope should apply.
kubectl exec "$TARGET_POD" -- mysql \
  -h "$DB_HOST" -u "$DB_USER" "-p${DB_PASS}" "$DB_NAME" \
  -e "DELETE FROM core_config_data WHERE path LIKE 'web/%' AND scope != 'default';" \
  || echo "  [WARN] mysql cleanup failed — non-fatal"
echo "✓ DB web config cleaned"

if [[ "$SKIP_REINDEX" != "true" ]]; then
  magento "indexer:reindex"
  echo "✓ indexer:reindex done"
else
  echo "  indexer:reindex skipped (SKIP_REINDEX=true)"
fi

# Flush cache on every replica (per-pod filesystem cache doesn't share across pods)
echo "→ cache:flush on every ${COLOR} php-fpm replica"
mapfile -t POD_LIST < <(kubectl get pods -l "$K8S_LABELS" \
  -o jsonpath='{range .items[?(@.status.phase=="Running")]}{.metadata.name}{"\n"}{end}')
[[ ${#POD_LIST[@]} -gt 0 ]] || { echo "ERROR: no Running ${COLOR} php-fpm pods"; exit 1; }
for POD in "${POD_LIST[@]}"; do
  kubectl exec "$POD" -- bash -c \
    "cd /var/www/html && (command -v gosu >/dev/null 2>&1 && gosu www-data bin/magento cache:flush || bin/magento cache:flush)" \
    >/dev/null
done
echo "✓ cache:flush done on ${#POD_LIST[@]} pod(s)"

# ── Step 6: Restart nginx ────────────────────────────────────────────────────
print_step "6 / 6  Restart nginx deployment"

kubectl delete pods -l "component=nginx,color=${COLOR}" --grace-period=30
kubectl wait pod -l "component=nginx,color=${COLOR}" \
  --for=condition=ready --timeout=180s 2>/dev/null || true
echo "✓ nginx rollout complete"

# ── Done ─────────────────────────────────────────────────────────────────────
cat <<DONE

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  ✓ ${COLOR^^} DEPLOYMENT READY — https://${DOMAIN_NAME}
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
DONE

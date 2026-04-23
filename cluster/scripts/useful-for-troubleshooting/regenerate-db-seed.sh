#!/bin/bash
################################################################################
# regenerate-db-seed.sh
#
# Dumps the current Magento RDS database into a clean, importable .sql.gz and
# uploads it to S3.  Uses --skip-definer + --skip-triggers so the dump can be
# imported by any non-SUPER DB user without privilege errors.
#
# Usage:
#   bash cluster/scripts/useful-for-troubleshooting/regenerate-db-seed.sh [blue|green]
#
# Environment (all optional — stage defaults provided):
#   MAGENTO_ENV     SSM namespace: "stage" or "prod"  (default: CI_COMMIT_BRANCH → stage)
#   DB_HOST         RDS endpoint  (default: stage endpoint)
#   DB_USER         DB username   (default: admin)
#   DB_NAME         Database name (default: magento)
#   S3_SEED_BUCKET  Target bucket (default: magento-dev-storage)
#   S3_SEED_KEY     Target key    (default: demo.sql.gz)
#   AWS_REGION                    (default: eu-central-1)
################################################################################

set -euo pipefail

COLOR="${1:-blue}"
if [[ "$COLOR" != "blue" && "$COLOR" != "green" ]]; then
  echo "ERROR: COLOR must be 'blue' or 'green', got '${COLOR}'"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=cluster/ci/lib-common.sh
source "${SCRIPT_DIR}/../../ci/lib-common.sh"

MAGENTO_ENV="${MAGENTO_ENV:-${CI_COMMIT_BRANCH:-stage}}"

if [[ "$MAGENTO_ENV" == "prod" ]]; then
  echo ""
  echo "  ⚠  WARNING: You are about to regenerate a PRODUCTION database seed."
  echo "     This will dump the PRODUCTION database to S3."
  echo ""
  read -rp "  Type 'yes' to continue: " CONFIRM
  if [[ "$CONFIRM" != "yes" ]]; then
    echo "  Aborted."
    exit 0
  fi
fi
AWS_REGION="${AWS_REGION:-eu-central-1}"
DB_HOST="${DB_HOST:-magento-stage-rds.xxxxxxxxxxxx.eu-central-1.rds.amazonaws.com}"
DB_USER="${DB_USER:-admin}"
DB_NAME="${DB_NAME:-magento}"
SSM_DB_PASS="/magento/${MAGENTO_ENV}/rds/master_password"
S3_SEED_BUCKET="${S3_SEED_BUCKET:-magento-dev-storage}"
S3_SEED_KEY="${S3_SEED_KEY:-demo.sql.gz}"

WORK_DIR=$(mktemp -d)
readonly WORK_DIR
trap 'rm -rf "$WORK_DIR"' EXIT

cat <<INFO
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  Regenerate DB Seed
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  source   : ${DB_HOST}/${DB_NAME}
  pod      : ${COLOR}
  target   : s3://${S3_SEED_BUCKET}/${S3_SEED_KEY}
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
INFO

# ── 1. Find the target pod ────────────────────────────────────────────────────
echo "→ locating ${COLOR} php-fpm pod"
K8S_LABELS="component=php-fpm,color=${COLOR}"
K8S_DEPLOY="magento-php-fpm-${COLOR}"
TARGET_POD=""
wait_for_pod
echo "✓ using pod: $TARGET_POD"

# ── 2. Fetch DB password from SSM ────────────────────────────────────────────
echo "→ fetching DB password from SSM: $SSM_DB_PASS"
DB_PASS=$(aws ssm get-parameter \
  --name "$SSM_DB_PASS" --with-decryption \
  --query "Parameter.Value" --output text --region "$AWS_REGION")
if [[ -z "$DB_PASS" ]]; then
  echo "ERROR: empty DB_PASS from $SSM_DB_PASS"
  exit 1
fi
echo "✓ DB credentials ready"

# ── 3. Dump ───────────────────────────────────────────────────────────────────
echo "→ running mysqldump inside pod (this may take a few minutes)"
DUMP_OUT="${WORK_DIR}/seed.sql"
kubectl exec "$TARGET_POD" -- bash -c \
  "mysqldump \
    -h '${DB_HOST}' -u '${DB_USER}' -p'${DB_PASS}' \
    --skip-definer \
    --set-gtid-purged=OFF \
    --single-transaction \
    --no-tablespaces \
    --skip-triggers \
    --skip-comments \
    --compact \
    '${DB_NAME}'" \
  > "$DUMP_OUT"

echo "✓ dump complete: $(wc -l < "$DUMP_OUT") lines, $(du -sh "$DUMP_OUT" | cut -f1)"

# ── 4. Sanity check — no DEFINER should remain with --skip-definer ────────────
DEFINER_COUNT=$(grep -c 'DEFINER=' "$DUMP_OUT" || true)
if [[ "$DEFINER_COUNT" -gt 0 ]]; then
  echo "  [WARN] ${DEFINER_COUNT} DEFINER occurrences found — applying strip fallback"
  python3 "${SCRIPT_DIR}/../../ci/strip_sql_definers.py" "$DUMP_OUT"
  DEFINER_COUNT=$(grep -c 'DEFINER=' "$DUMP_OUT" || true)
  if [[ "$DEFINER_COUNT" -ne 0 ]]; then
    echo "ERROR: ${DEFINER_COUNT} DEFINER occurrences still remain — aborting"
    exit 1
  fi
  echo "✓ fallback strip complete"
else
  echo "✓ clean — no DEFINER occurrences"
fi

# ── 5. Compress and upload ────────────────────────────────────────────────────
DUMP_GZ="${DUMP_OUT}.gz"
echo "→ compressing"
gzip -9 -c "$DUMP_OUT" > "$DUMP_GZ"
echo "✓ compressed: $(du -sh "$DUMP_GZ" | cut -f1)"

echo "→ uploading to s3://${S3_SEED_BUCKET}/${S3_SEED_KEY}"
aws s3 cp "$DUMP_GZ" "s3://${S3_SEED_BUCKET}/${S3_SEED_KEY}" --region "$AWS_REGION"

cat <<DONE

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  ✓ Seed uploaded: s3://${S3_SEED_BUCKET}/${S3_SEED_KEY}
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
DONE

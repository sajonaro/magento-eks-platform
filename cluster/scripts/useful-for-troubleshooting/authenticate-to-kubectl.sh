#!/bin/bash
################################################################################
#
# Usage:
#   ./authenticate-to-kubectl.sh <MFA_CODE>
#
# Requirements:
#   - aws CLI with 'dev' profile configured
#   - jq installed
#
# How it works:
#   1. Gets MFA session token using your dev profile
#   2. Assumes the PlatformRole for EKS access
#   3. Writes the assumed-role credentials to ~/.aws/credentials [eks]
#   4. Updates kubeconfig to use that profile for kubectl authentication
#
#   After running, kubectl works in any terminal — no need to source this script.
#   Credentials expire after 1 hour (role session limit).
#
# Exit codes:
#   0 - Authentication successful, kubectl configured
#   1 - Missing MFA code or authentication failure
################################################################################

set -euo pipefail

# Source repo-level .env if present (defines AWS_ACCOUNT_ID, CLUSTER_NAME, etc.).
[ -f "$(git rev-parse --show-toplevel 2>/dev/null)/.env" ] && . "$(git rev-parse --show-toplevel)/.env"

# Configuration — override via env vars or .env; sane fake defaults baked in.
: "${AWS_ACCOUNT_ID:=123456789012}"
: "${CLUSTER_NAME:=magento-stage}"
: "${AWS_REGION:=eu-central-1}"
: "${AWS_PROFILE_DEV:=dev}"
: "${AWS_PROFILE_EKS:=eks}"

readonly MFA_SERIAL="arn:aws:iam::${AWS_ACCOUNT_ID}:mfa/authenticator"
readonly PLATFORM_ROLE="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${CLUSTER_NAME}-PlatformRole"
readonly CLUSTER="${CLUSTER_NAME}"
readonly REGION="${AWS_REGION}"
readonly AWS_PROFILE_NAME="${AWS_PROFILE_EKS}"

# Validate input
MFA_CODE="${1:-}"
if [ -z "$MFA_CODE" ]; then
  echo "Error: MFA code required"
  echo "Usage: $0 <MFA_CODE>"
  exit 1
fi


################################################################################
# SECTION 1: AUTHENTICATION
# Establishes AWS session with MFA and assumes platform role for EKS access
################################################################################

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "AUTHENTICATION"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

echo "→ Step 1: Obtaining MFA session token"
STS_JSON=$(AWS_PROFILE="$AWS_PROFILE_DEV" aws sts get-session-token \
  --serial-number "$MFA_SERIAL" \
  --token-code "$MFA_CODE" \
  --duration-seconds 43200 \
  --output json)

MFA_ACCESS_KEY=$(echo "$STS_JSON" | jq -r '.Credentials.AccessKeyId')
MFA_SECRET_KEY=$(echo "$STS_JSON" | jq -r '.Credentials.SecretAccessKey')
MFA_SESSION_TOKEN=$(echo "$STS_JSON" | jq -r '.Credentials.SessionToken')
echo "  ✓ MFA session obtained (key: ${MFA_ACCESS_KEY:0:8}...)"

echo ""
echo "→ Step 2: Assuming PlatformRole"
ROLE_JSON=$(AWS_ACCESS_KEY_ID="$MFA_ACCESS_KEY" \
  AWS_SECRET_ACCESS_KEY="$MFA_SECRET_KEY" \
  AWS_SESSION_TOKEN="$MFA_SESSION_TOKEN" \
  aws sts assume-role \
    --role-arn "$PLATFORM_ROLE" \
    --role-session-name local-diag \
    --duration-seconds 3600 \
    --output json)

ROLE_ACCESS_KEY=$(echo "$ROLE_JSON" | jq -r '.Credentials.AccessKeyId')
ROLE_SECRET_KEY=$(echo "$ROLE_JSON" | jq -r '.Credentials.SecretAccessKey')
ROLE_SESSION_TOKEN=$(echo "$ROLE_JSON" | jq -r '.Credentials.SessionToken')
echo "  ✓ Role assumed"

echo ""
echo "→ Step 3: Saving credentials to AWS profile [${AWS_PROFILE_NAME}]"
# Write assumed-role credentials to a named profile so they persist on disk.
# kubectl's exec-based auth (aws eks get-token) reads from this profile —
# no environment variables needed, works across shell sessions.
aws configure set aws_access_key_id "$ROLE_ACCESS_KEY" --profile "$AWS_PROFILE_NAME"
aws configure set aws_secret_access_key "$ROLE_SECRET_KEY" --profile "$AWS_PROFILE_NAME"
aws configure set aws_session_token "$ROLE_SESSION_TOKEN" --profile "$AWS_PROFILE_NAME"
aws configure set region "$REGION" --profile "$AWS_PROFILE_NAME"
echo "  ✓ Credentials written to ~/.aws/credentials [${AWS_PROFILE_NAME}]"

echo ""
echo "→ Step 4: Configuring kubectl"
# --profile embeds the profile name in the kubeconfig exec block so kubectl
# uses the stored credentials (not environment variables) for authentication.
aws eks update-kubeconfig \
  --region "$REGION" \
  --name "$CLUSTER" \
  --profile "$AWS_PROFILE_NAME" > /dev/null
echo "  ✓ Context: $(AWS_PROFILE="$AWS_PROFILE_NAME" kubectl config current-context)"

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  kubectl is ready — credentials expire in 1 hour"
echo "  Try: kubectl get pods"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

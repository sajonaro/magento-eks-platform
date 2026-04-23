#!/bin/bash
# refresh-argocd-creds.sh — Refresh ArgoCD's GitLab repo credentials from GITLAB_TOKEN.
#
# ArgoCD stores git credentials in a K8s secret (gitlab-repo-creds) that is created
# once during cluster bootstrap and never auto-rotates.  Without this script, rotating
# GITLAB_TOKEN in GitLab CI/CD variables has no effect on what ArgoCD uses — causing
# ComparisonError / "authentication required" failures until bootstrap is re-run.
#
# Run this as part of every cluster job's before_script so that updating GITLAB_TOKEN
# in GitLab CI/CD variables is a single-step operation (no bootstrap re-run needed).
#
# Usage: ./refresh-argocd-creds.sh
#   Reads GITLAB_TOKEN from the environment.
#   Requires kubectl to be configured and pointing at the target cluster.

set -euo pipefail

if [[ -z "${GITLAB_TOKEN:-}" ]]; then
  echo "[WARN] GITLAB_TOKEN not set — ArgoCD repo credentials NOT refreshed" >&2
  exit 0
fi

kubectl create secret generic gitlab-repo-creds -n argocd \
  --from-literal=type=git \
  --from-literal=url=https://github.com/sajonaro/magento-eks-platform.git \
  --from-literal=username=oauth2 \
  --from-literal=password="${GITLAB_TOKEN}" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl label secret gitlab-repo-creds -n argocd \
  argocd.argoproj.io/secret-type=repository --overwrite

echo "[OK] ArgoCD repo credentials refreshed from GITLAB_TOKEN"

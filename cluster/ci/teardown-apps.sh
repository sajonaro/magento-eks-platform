#!/bin/bash
# Teardown all application workloads from the cluster to prepare for a clean bootstrap.
#
# Usage: ./teardown-apps.sh
#
# WHY THE ORDER MATTERS:
#   ArgoCD has selfHeal=true. If Magento Deployments are scaled down BEFORE ArgoCD is
#   removed, ArgoCD immediately detects the drift from git and restores the pods.
#   This leaves nodes full when bootstrap tries to run → "Too many pods" errors.
#   Fix: delete ArgoCD FIRST (stops selfHeal), then scale down Magento workloads.
#
# WHAT THIS SCRIPT DOES:
#   1. Deletes the argocd namespace (stops selfHeal reconciliation)
#   2. DELETES all default-namespace Deployments/StatefulSets entirely
#      (not just scales to 0 — deleting removes the stale spec.replicas so
#       bootstrap creates them fresh from git with the correct replica count)
#   3. Waits for pods to actually terminate (frees node pod slots)
#   4. Reports final pod capacity
#
# WHAT IT DOES NOT TOUCH:
#   - Ingress objects / ALBs (stable DNS names preserved across resets)
#   - PersistentVolumes / PVCs (data preserved)
#   - Kubernetes nodes / EKS cluster

set -e

echo "=========================================="
echo "RESETTING CLUSTER FOR CLEAN BOOTSTRAP"
echo "=========================================="
echo ""
echo "Current cluster state:"
kubectl get pods --all-namespaces -o wide 2>/dev/null || echo "  (cannot reach cluster)"
echo ""

# ---------------------------------------------------------------------------
# Step 1 — Remove ArgoCD FIRST to stop selfHeal
# ---------------------------------------------------------------------------
echo "Step 1 - Removing ArgoCD (stops selfHeal before we scale down workloads)..."
echo "  NOTE: If Magento were scaled first, ArgoCD selfHeal would immediately restore"
echo "  the pods from git, leaving nodes full and bootstrap unable to schedule."

if kubectl get namespace argocd &>/dev/null 2>&1; then
  echo "  Removing finalizers from ArgoCD Applications (unblocks namespace deletion)..."
  kubectl get applications -n argocd -o name 2>/dev/null | while read -r app; do
    kubectl patch "$app" -n argocd \
      -p '{"metadata":{"finalizers":[]}}' \
      --type=merge 2>/dev/null || true
  done

  echo "  Removing namespace finalizers..."
  kubectl patch namespace argocd \
    -p '{"spec":{"finalizers":[]}}' \
    --type=merge 2>/dev/null || true

  echo "  Deleting argocd namespace..."
  kubectl delete namespace argocd --wait=true --timeout=300s
  echo "  ✓ argocd namespace deleted"
else
  echo "  argocd namespace does not exist — skipping"
fi

echo ""

# ---------------------------------------------------------------------------
# Step 2 — Scale down all default-namespace workloads
# ---------------------------------------------------------------------------
echo "Step 2 - Deleting all default-namespace workloads (frees pod slots)..."
echo "  ArgoCD is already gone so selfHeal cannot restore these pods."
echo "  Deployments are DELETED (not just scaled to 0) so that bootstrap creates"
echo "  them fresh from git — avoids stale spec.replicas causing extra Pending pods."

kubectl delete deployments --all -n default --ignore-not-found=true 2>/dev/null || true
kubectl delete statefulsets --all -n default --ignore-not-found=true 2>/dev/null || true

echo "  Waiting for default-namespace pods to terminate (up to 120s)..."
WAITED=0
while true; do
  RUNNING=$(kubectl get pods -n default --no-headers 2>/dev/null \
    | grep -v "Completed\|Evicted" | grep -c "." || true)
  RUNNING=${RUNNING:-0}
  if [ "${RUNNING}" -eq 0 ]; then
    echo "  ✓ All default-namespace pods terminated"
    break
  fi
  if [ "$WAITED" -ge 120 ]; then
    echo "  WARNING: ${RUNNING} pod(s) still running after 120s — force-deleting..."
    kubectl delete pods --all -n default --grace-period=0 --force 2>/dev/null || true
    break
  fi
  echo "    ${RUNNING} pod(s) still running... (${WAITED}s)"
  sleep 10
  WAITED=$((WAITED + 10))
done
echo "  ✓ Default namespace workloads cleared"

echo ""

# ---------------------------------------------------------------------------
# Step 3 — Report final state
# ---------------------------------------------------------------------------
echo "Step 3 - Cluster state after teardown:"
kubectl get pods --all-namespaces -o wide 2>/dev/null
echo ""
echo "Node pod capacity:"
kubectl describe nodes | grep -E "Non-terminated Pods|pods \(" | head -10
echo ""
echo "Teardown complete. You can now run the bootstrap-cluster job."

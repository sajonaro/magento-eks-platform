# Debugging Scripts — Quick kubectl Reference

## Cluster & Application State

```bash
# Full cluster state snapshot (traffic routing, pods, image tags, HPA floors)
./cluster/ci/get-cluster-state.sh staging

# General cluster info
kubectl cluster-info
kubectl get all -n default
```

## Traffic Routing

```bash
# Which color is live?
kubectl get svc magento-svc -o jsonpath='{.spec.selector.color}'

# All services and their selectors
kubectl get svc -o wide
```

## Pods

```bash
# Pods by color
kubectl get pods -l color=blue -o wide
kubectl get pods -l color=green -o wide

# Pod logs (follow)
kubectl logs -l color=blue --prefix -f
kubectl logs -l color=green -c php-fpm --prefix -f

# Describe a stuck/pending pod
kubectl describe pod <pod-name>
```

## HPA (Horizontal Pod Autoscaler)

```bash
# Show all HPAs with current / min / max replicas
kubectl get hpa

# Live HPA status (watch)
kubectl get hpa -w
```

## Ingress & ALB

```bash
# Show ingress objects and ALB hostnames
kubectl get ingress -A
kubectl describe ingress magento-ingress | head -30

# AWS Load Balancer Controller logs (if ALB not provisioning)
kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
kubectl get pods -n kube-system | grep aws-load-balancer-controller
```

## ArgoCD

```bash
# Application sync status
kubectl get applications -n argocd

# Describe application (shows sync errors)
kubectl describe application magento-staging -n argocd

# Force re-apply ArgoCD Application CR (app.yaml is branch-specific)
kubectl apply -f cluster/argocd/app.yaml

# Trigger immediate ArgoCD sync (without waiting for 60s poll)
kubectl annotate application magento-staging -n argocd \
  argocd.argoproj.io/refresh=normal --overwrite
```

## Karpenter (Node Autoscaler)

```bash
# Show Karpenter-managed nodes
kubectl get nodes -l karpenter.sh/initialized=true

# Pending pods (waiting for node provisioning)
kubectl get pods --field-selector=status.phase=Pending

# Karpenter controller logs
kubectl logs -n karpenter -l app.kubernetes.io/name=karpenter --prefix -f
```

## External Secrets

```bash
# Check sync status
kubectl get externalsecrets
kubectl describe externalsecret magento-secrets

kubectl -n external-secrets get deploy external-secrets 
kubectl -n external-secrets scale deployment external-secrets --replicas=0
kubectl -n external-secrets scale deployment external-secrets --replicas=1

```




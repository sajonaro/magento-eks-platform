# How ArgoCD Manages This Cluster

## The Big Picture

```
Git (stage/prod branch)
  └─ cluster/overlay/kustomization.yaml            ← replica counts, image tags, HPA floors, traffic color
  └─ cluster/base/*.yaml                            ← all K8s resource definitions

       ↓  ArgoCD polls git every 60s (or on refresh annotation trigger)

ArgoCD Application (magento-staging / magento-production)
  └─ runs: kustomize build cluster/overlay
  └─ applies result to: EKS cluster (default namespace)

       ↓  Kustomize merges base + overlay

Live Cluster
  └─ magento-nginx-blue    (replicas = BLUE_NGINX_REPLICAS,   HPA min = BLUE_NGINX_HPA_MIN)
  └─ magento-nginx-green   (replicas = GREEN_NGINX_REPLICAS,  HPA min = GREEN_NGINX_HPA_MIN)
  └─ magento-php-fpm-blue  (image    = registry.../php-fpm:BLUE_TAG)
  └─ magento-php-fpm-green (image    = registry.../php-fpm:GREEN_TAG)
  └─ magento-svc           (selector: color = #traffic-switch-marker value)
  └─ ... (consumer, cron, ingresses, HPAs, etc.)
```

---

## ArgoCD Application CR

A single `app.yaml` file — the branch IS the environment:

| Branch | Cluster | app name | targetRevision |
|--------|---------|----------|----------------|
| `stage` | Staging | `magento-staging` | `stage` |
| `prod` | Production | `magento-production` | `prod` |

Each cluster runs its own isolated ArgoCD instance. `app.yaml` on the `stage` branch carries staging values; on the `prod` branch it carries production values — branches diverge permanently and are never merged.

```yaml
syncPolicy:
  automated:
    prune: true       # deletes cluster resources that are removed from git (e.g. consumer/cron)
    selfHeal: true    # reverts any manual kubectl changes back to git state within ~60s
```

`selfHeal: true` means git is the **single source of truth**. Running `kubectl scale deploy magento-nginx-blue --replicas=0` manually will be reverted by ArgoCD within ~60s.

---

## How Kustomize Merges Base + Overlay

`kustomize build cluster/overlay` produces the final YAML ArgoCD applies:

```yaml
# base/magento-php-fpm-deployment-blue.yaml says:
spec:
  replicas: 1
  template:
    spec:
      containers:
        - image: magento-php-fpm-blue   # symbolic name

# cluster/overlay/kustomization.yaml patches it to:
spec:
  replicas: 2                           # BLUE_PHPFPM_REPLICAS patch
  template:
    spec:
      containers:
        - image: registry.gitlab.com/.../php-fpm:1.2.3   # BLUE_TAG resolved
```

The overlay also patches HPA `minReplicas` and the `magento-svc` color selector.

---

## Deployment Flow (Day-2 Operations)

```
CI runs update-image-of-idle-deployment (IMAGE_TAG=1.2.4)
    ↓
update-image-tag.sh commits to overlay:
  newTag: 1.2.4                  # GREEN_TAG
  value: 2  # GREEN_NGINX_REPLICAS   (restored from 0)
  value: 2  # GREEN_PHPFPM_REPLICAS
    ↓
ArgoCD detects git change → syncs → rolls out new green pods
    ↓
QA verifies at stg-magento-green.example.com
    ↓
switch-traffic CI job: switch-traffic.sh commits:
  value: green  #traffic-switch-marker
  → ArgoCD applies → magento-svc selector flips → traffic on green
    ↓
(24-48h later) scale-inactive-to-zero CI job:
  value: 0  # BLUE_NGINX_REPLICAS
  value: 0  # BLUE_PHPFPM_REPLICAS
  → ArgoCD scales blue to 0
```

Every state change is a **git commit** — fully auditable. Rollback = run `switch-traffic` again (auto-detects current active and flips back).

---

## Bootstrap (one-time per cluster)

Run from the `stage` or `prod` branch with `CONFIRM_VALUE=CONFIRM`:

1. **`bootstrap-cluster`** CI job:
   - Installs ArgoCD
   - Creates GitLab registry pull secret
   - Applies `cluster/argocd/app.yaml` (branch-specific values)
   - ArgoCD syncs → all Magento resources deployed automatically

2. AWS Load Balancer Controller (installed by bootstrap) sees new Ingress objects → provisions 3 ALBs.

3. External Secrets Operator sees `ExternalSecret` CRs → pulls secrets from AWS Secrets Manager.

If bootstrap fails (nodes full, ArgoCD stuck): run **`teardown-apps`** first (also requires `CONFIRM_VALUE=CONFIRM`), then re-run `bootstrap-cluster`.

> Note: when creating the `prod` branch from `stage`, update `app.yaml` on the `prod` branch:
> change `name: magento-staging` → `magento-production` and `targetRevision: stage` → `prod`.

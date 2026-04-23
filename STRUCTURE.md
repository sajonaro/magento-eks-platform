# Repository Structure

```
magento-eks-platform/
│
├── .env.example                            # Documented env vars + fake defaults
├── .github/workflows/                      # GitHub Actions (validate + workflow_dispatch ops jobs)
├── LICENSE                                 # MIT
├── README.md                               # Project overview
├── STRUCTURE.md                            # This file
├── debugging_scripts.md                    # Quick kubectl reference
│
├── docs/design/                            # Design docs for major architectural pieces
│
└── cluster/
    │
    ├── base/                               # Shared K8s manifests (all environments inherit)
    │   ├── kustomization.yaml
    │   ├── magento-web-deployment-blue.yaml
    │   ├── magento-web-deployment-green.yaml
    │   ├── magento-php-fpm-deployment-blue.yaml
    │   ├── magento-php-fpm-deployment-green.yaml
    │   ├── magento-cron-deployment.yaml
    │   ├── magento-consumer-deployment.yaml
    │   ├── magento-service.yaml            # selector: color=<active>  ← traffic switch
    │   ├── magento-php-fpm-service.yaml
    │   ├── ingress.yaml                    # 3 ALBs: main, blue, green
    │   ├── hpa.yaml                        # HPA for nginx + php-fpm (both colors)
    │   ├── pdb.yaml
    │   ├── configmaps.yaml
    │   ├── nginx-configmap.yaml
    │   ├── external-secrets.yaml
    │   ├── magento-storage-local.yaml
    │   └── magento-storage-prod.yaml.example
    │
    ├── overlay/                            # THIS branch's environment state (only file modified by CI)
    │   └── kustomization.yaml              # image tags, replica counts, HPA floors, traffic color
    │
    │   The branch IS the environment:
    │     stage branch → staging cluster   (ArgoCD: magento-staging,    targetRevision: stage)
    │     prod  branch → production cluster (ArgoCD: magento-production, targetRevision: prod)
    │
    │   Both ArgoCD CRs point to cluster/overlay/ — the branch supplies environment-specific state.
    │   Branches diverge permanently after initial setup and are never merged.
    │
    ├── argocd/                             # ArgoCD Application CR (applied once at bootstrap)
    │   ├── app.yaml                        # Branch-specific: stage→magento-staging, prod→magento-production
    │   └── README.md                       # How ArgoCD + Kustomize work together
    │
    ├── karpenter/                          # Node auto-provisioner config
    │   ├── ec2nodeclass.yaml               # EC2 instance config (AMI, subnets, IAM role)
    │   ├── nodepool.yaml                   # Allowed instance types, limits, consolidation policy
    │   └── README.md                       # Karpenter setup and rationale
    │
    ├── ci/                                 # Shell scripts called by CI jobs
    │   ├── lib-common.sh                   # Shared helpers: get_active_color, commit_overlay_changes, …
    │   ├── bootstrap-cluster.sh            # One-time: install ArgoCD + Karpenter + pull secret
    │   ├── teardown-apps.sh                # One-time: scale to 0 + delete ArgoCD (pre-bootstrap reset)
    │   ├── switch-traffic.sh               # Toggle live traffic blue↔green
    │   ├── scale-down-inactive.sh          # Set idle color replicas=0 in overlay
    │   ├── scale-active.sh                 # Adjust HPA minReplicas floor for active color
    │   ├── update-image-tag.sh             # Deploy new image to idle color + restore replicas
    │   ├── get-cluster-state.sh            # Read-only diagnostic snapshot
    │   ├── validate-deployment-ready.sh    # Check idle color pods are Ready before traffic switch
    │   └── deployment-history.sh           # Show git log of overlay commits
    │
    └── scripts/
        └── useful-for-troubleshooting/     # Local diagnostics, port-forward helpers
```

## Overlay marker convention

CI scripts use `sed` to patch specific lines in `cluster/overlay/kustomization.yaml`.
Each patchable line carries a marker comment:

| Marker | Patched by | Purpose |
|--------|-----------|---------| 
| `# BLUE_TAG` / `# GREEN_TAG` | `update-image-tag.sh` | PHP-FPM image tag per color |
| `# BLUE_NGINX_REPLICAS` etc. | `update-image-tag.sh`, `scale-down-inactive.sh` | Deployment replica count |
| `#traffic-switch-marker` | `switch-traffic.sh` | Service selector color |
| `# BLUE_NGINX_HPA_MIN` etc. | `scale-active.sh` | HPA minReplicas floor |

All writes go through `commit_overlay_changes` in `lib-common.sh`:
`git diff` → `git add` → idempotent commit check → `git push` → ArgoCD refresh annotation.

The `base/` directory is **never modified** by scripts or CI.

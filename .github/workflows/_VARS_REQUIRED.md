# Variables and Secrets required to run these workflows

The `workflow_dispatch` workflows in this directory mirror an internal CI pipeline. They will fail without these GitHub repo settings.

## Repository Variables (Settings → Secrets and variables → Actions → Variables)

| Variable           | Example value             | Used by                                                           |
|--------------------|---------------------------|-------------------------------------------------------------------|
| `AWS_ACCOUNT_ID`   | `123456789012`            | every ops workflow (OIDC role ARN)                                |
| `AWS_REGION`       | `eu-central-1`            | every ops workflow                                                |
| `CLUSTER_NAME`     | `magento-stage`           | every ops workflow (`aws eks update-kubeconfig`)                  |
| `DOMAIN`           | `example.com`             | `get-cluster-state.yml` (probe URLs)                              |
| `ECR_REPO`         | `123…/magento/app`        | `update-image-of-idle-deployment.yml`                             |
| `S3_BUCKET_MEDIA`  | `magento-stage-media-...` | default seed bucket for `update-image-of-idle-deployment.yml`     |

## Repository Secrets (Settings → Secrets and variables → Actions → Secrets)

| Secret                    | Purpose                                                            |
|---------------------------|--------------------------------------------------------------------|
| `REPO_PUSH_TOKEN`         | PAT with `contents:write` — needed by workflows that commit overlay changes back to the repo (switch-traffic, scale-inactive-to-zero, bring-to-high/normal-mode, update-image-of-idle-deployment). `GITHUB_TOKEN` works if branch protection allows it. |
| `GITLAB_REGISTRY_USER`    | (optional) Registry username for the blue deployment's image pull secret |
| `GITLAB_REGISTRY_TOKEN`   | (optional) Registry password/token paired with the above           |
| `GITLAB_TOKEN`            | (optional) Used by `bootstrap-cluster.sh` to create ArgoCD repo credentials |

No long-lived AWS keys — every ops workflow uses OIDC to assume an IAM role.

## OIDC trust setup (one-time)

In your AWS account, create an IAM role (e.g., `GitHubActionsCIRole`) with:

- **Trusted entity:** the GitHub OIDC provider (`token.actions.githubusercontent.com`).
- **Condition:** `token.actions.githubusercontent.com:sub` matches `repo:sajonaro/magento-eks-platform:*` (or scope tighter to a specific branch).
- **Permissions:** scoped to the EKS cluster, the ECR repo, and any S3/SSM your scripts need (RDS describe, ElastiCache describe, etc.).

Workflows construct the full ARN as `arn:aws:iam::${{ vars.AWS_ACCOUNT_ID }}:role/GitHubActionsCIRole`.

## Why none of this is wired up here

This repo is a sanitized portfolio snapshot. The workflows show the operational shape of a real platform; making them runnable against any specific account is left to a forker.

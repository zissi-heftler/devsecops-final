# devsecops-final

DevSecOps final project — Python FastAPI service deployed on AWS EKS via GitOps.

## Stack

- **App**: FastAPI + SQLite (`/health`, `/items` CRUD incl. DELETE, non-root container)
- **CI**: GitHub Actions — pytest (80% cov), Bandit HIGH, pip-audit (app + dev requirements), Gitleaks, Trivy, Checkov, read-only Terraform plan on PRs; image pushed to ECR and signed with cosign on main
- **CD**: GitHub Actions — deploy-dev → e2e smoke tests → deploy-prod; each deploy verifies the cosign signature and waits for Argo CD to sync
- **IaC**: Terraform — S3 remote state, ECR, IAM OIDC, EKS (t3.large), Argo CD via Helm
- **GitOps**: Argo CD + Kustomize overlays (dev / production)
- **Monitoring**: Prometheus + Grafana (`kube-prometheus-stack`), installed by Argo CD; dashboards in Git, no alerting
- **Auth**: GitHub OIDC → two scoped IAM roles (CI read-only, used for `terraform plan`; CD ECR push + EKS)

---

## CI/CD flow

```
PR opened
  └── ci.yml: pytest · Bandit · pip-audit · Gitleaks · Trivy · Checkov · terraform plan
      (all gates must pass — build-push skipped on PRs)
      also runs: monitoring manifest validation (not a required check)

Merged to main
  └── ci.yml: same gates + build-push to ECR (sha-<git-short-sha>), then cosign signing
      └── cd.yml (triggered on ci.yml success):
            deploy-dev:  verify cosign signature → kustomize edit set image → push overlay commit
                         → poll Argo CD until Synced at new commit
                         → kubectl rollout status (dev)
                         → e2e smoke tests via port-forward
            deploy-prod: (only if deploy-dev passes)
                         verify cosign signature → kustomize edit set image → push overlay commit
                         → poll Argo CD until Synced at new commit
                         → kubectl rollout status (production)
                         → read-only smoke tests (GET only) against production
```

---

## Security demo

| Act | Branch | What is planted | Tool that catches it | Result |
|-----|--------|-----------------|----------------------|--------|
| 1 | `demo/gitleaks-finding` | Hardcoded AWS access key | Gitleaks | PR blocked |
| 2 | `demo/trivy-finding` | PyYAML 5.1 (CVE-2020-14343, Critical 9.8) | Trivy + pip-audit | PR blocked |
| 3 | `demo/bandit-finding` | String-concatenated SQL query | Bandit HIGH | PR blocked |

The demo PRs are closed; their CI results still show the blocks. **The branches are never merged.**

---

## Monitoring

`make up` installs Prometheus and Grafana. Both are reached by port-forward only:

```bash
make grafana     # http://localhost:3000, prints the admin password
make prometheus  # http://localhost:9090
make load        # traffic on dev (make load NS=production sends reads only)
```

Grafana has two dashboards of our own: **Items API** (request rate, errors, latency, items
created and deleted; dev or production) and **Deployment** (Argo CD sync and health, running
image tag, pod restarts). Metrics are temporary and are lost when the cluster is destroyed.

Chart versions are pinned in `infra/cluster/monitoring.tf` and updated by hand: Dependabot does
not see them. The same applies to the VPC CNI add-on version in `infra/cluster/main.tf`.

### Demo: healthy pod, broken app

1. Run `make grafana` and `make load` in two terminals. Open **Items API**, environment `dev`,
   time range "Last 15 minutes".
2. Delete the database:
   ```bash
   kubectl exec -n dev deploy/items-api -- python -c "import os; os.remove('/data/items.db')"
   ```
3. `/items` now returns 500, while `/health` stays green. `kubectl get pods -n dev` shows the pod
   Ready with no restarts, so Kubernetes sees no problem.
4. Within about a minute the error rate turns red.
5. Replace the pod. It creates a fresh database and the errors stop:
   ```bash
   kubectl delete pod -n dev -l app=items-api
   ```

---

## Rollback

Argo CD tracks the git state of `deploy/overlays/`. To roll back either environment:

```bash
# Find the overlay commit to revert
git log --oneline deploy/overlays/production/

# Revert it — Argo CD syncs the previous image tag automatically
git revert <overlay-commit-sha>
git push origin main
```

No manual kubectl or Argo CD commands needed — the revert commit is the source of truth.

---

## Local dev

```bash
make dev        # run app with hot-reload (uvicorn)
make test       # pytest + 80% coverage gate (e2e tests excluded)
```

---

## Session ops

```bash
make bootstrap  # run once: S3 state bucket, ECR, IAM OIDC
make up         # each session: EKS cluster + Argo CD (10–15 min)
make kubeconfig # wire kubectl after make up
make argocd     # Argo CD dashboard at http://localhost:8080 (port-forward, Ctrl+C to stop)
make grafana    # Grafana at http://localhost:3000
make prometheus # Prometheus at http://localhost:9090
make load       # generate traffic for the dashboards
make down       # end of session: delete Argo CD apps, then terraform destroy

# If cluster was recreated mid-session and ECR tag already exists (immutable):
gh workflow run cd.yml --repo zissi-heftler/devsecops-final -f tag=sha-<sha>
```

---

## Repo layout

```
app/
  main.py               # FastAPI: /health + /items CRUD
  tests/test_api.py     # unit tests (TestClient, 80% coverage gate)
  tests/test_e2e.py     # smoke tests — run by cd.yml via port-forward (not in make test)
  pytest.ini            # excludes e2e marker from default pytest run
deploy/
  base/                 # Deployment, ClusterIP Service, NetworkPolicy
  overlays/dev/         # image tag — updated by cd.yml on every main push
  overlays/production/  # image tag — promoted by cd.yml after e2e passes
  monitoring/           # chart values, ServiceMonitors, Grafana dashboards
scripts/                # load generator, monitoring manifest validation
infra/
  bootstrap/            # S3, ECR, IAM OIDC — run once per AWS account
  cluster/              # EKS, node group, Argo CD helm_release — run each session
.github/workflows/
  ci.yml                # PR + push: security gates + build-push (main only)
  cd.yml                # after CI on main: deploy-dev → e2e → deploy-prod
Dockerfile              # python:3.12-slim, non-root user
Makefile                # cluster lifecycle, port-forwards, load
DESIGN.md               # all architecture decisions (ADR-0001 – ADR-0015)
```

---

## Cost controls

- EKS cluster **destroyed after every session** (`make down`)
- AWS Budgets alert at **$20** (monthly, alerts at 85% and 100% of actual spend) — never cut
- `make down` two-step: delete Argo CD apps first → `terraform destroy` (avoids finalizer hangs)

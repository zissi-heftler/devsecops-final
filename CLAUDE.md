# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

A small FastAPI + SQLite service (`app/main.py`) whose real subject is the pipeline around it: GitHub Actions security gates → ECR → Argo CD on EKS. `DESIGN.md` holds the architecture decisions (ADR-0001 to ADR-0015); code comments cite them by number. Where `DESIGN.md` or `README.md` disagree with the workflows, the workflows are what actually runs.

## Commands

Python 3.12 is what CI and the image use. Run pytest from `app/`.

```bash
make dev                      # installs requirements-dev.txt, then uvicorn --reload on :8000
make test                     # unit tests + 80% coverage gate, same as CI; does not install deps

cd app
pytest tests/test_api.py::test_delete_item                                       # single test
E2E_BASE_URL=http://localhost:8000 pytest tests/test_e2e.py -m e2e               # against a running server
```

Security gates as CI runs them, from the repo root (pinned versions are in `ci.yml`):

```bash
bandit -r app/ -lll -i -x app/tests
pip-audit -r app/requirements.txt
pip-audit -r app/requirements-dev.txt
checkov -f Dockerfile --framework dockerfile --config-file .checkov.yaml
checkov -d infra/ --framework terraform --config-file .checkov.yaml
```

Cluster lifecycle (real AWS cost; the cluster is destroyed after every session):

```bash
make bootstrap   # once per AWS account: state bucket, ECR, IAM OIDC roles
make up          # EKS + Argo CD, 10–15 min
make kubeconfig
make grafana     # port-forward to Grafana; also: make prometheus, make argocd
make load        # traffic for the dashboards
make down        # deletes Argo CD apps first, then terraform destroy
```

Don't replace `make down` with a bare `terraform destroy`: the Argo CD Applications have finalizers that make it hang.

## How a change reaches production

1. A PR runs `ci.yml`: pytest, Bandit, pip-audit, Gitleaks, Trivy, Checkov, and read-only `terraform plan` for `infra/cluster` and `infra/bootstrap` (skipped for fork and Dependabot PRs). The main ruleset requires the eight blocking checks to pass before merge, so renaming a job means updating the ruleset too.
2. On push to main, the same gates run, then `build-push` pushes `sha-<7-char sha>` to ECR, with an SBOM and a keyless cosign signature.
3. `cd.yml` triggers when CI succeeds on main. It never builds. `deploy-dev` verifies the image's cosign signature (identity: `ci.yml` on main), commits the new tag to `deploy/overlays/dev/`, waits for Argo CD to report `Synced` at a revision that pins that tag or contains that commit, runs the rollout check, then runs the e2e tests through a port-forward.
4. If that passes, `deploy-prod` verifies the signature again, commits the tag to `deploy/overlays/production/`, waits for Argo CD and the rollout the same way, then runs read-only smoke tests (`app/tests/test_e2e_readonly.py`, GET only) against the production service. Production can also be started by hand with `gh workflow run cd.yml -f tag=sha-<sha>`.

Consequences that aren't obvious from any one file:

- **Image tags in `deploy/overlays/*/kustomization.yaml` are owned by `cd.yml`.** It pushes straight to protected main using a GitHub App token on the ruleset bypass list, so local main falls behind after each merge. Roll back by reverting the overlay commit.
- **`deploy/base/` changes skip the dev → e2e → production gate.** Argo CD auto-syncs both overlays from HEAD, and a push touching only `deploy/**` doesn't trigger CI or CD. To try something in dev first, patch it in the dev overlay.
- **`paths-ignore: deploy/**` in `ci.yml` prevents an infinite loop** of tag commit → build → tag commit.
- **CD fails whenever the cluster is down**, after it has already committed the dev tag. The dev overlay being ahead of production is therefore normal. After `make up`, redeploy with `gh workflow run cd.yml -f tag=sha-<sha>`.
- **ECR tags are immutable**, and only the last 10 images are kept (signatures count), so old tags may be gone.

## Monitoring

`infra/cluster/monitoring.tf` creates three Argo CD Applications: `monitoring-crds`, `monitoring-stack` (chart values in `deploy/monitoring/values.yaml`) and `monitoring-config` (ServiceMonitors and dashboards in `deploy/monitoring/`). See ADR-0015; `MONITORING_PLAN.md` records how it was built.

- They read `main`. To test a branch before merge, push it, then run `TF_VAR_monitoring_revision=<branch> make up`.
- `deploy/monitoring/` changes skip CI on push to main, like the rest of `deploy/**`, and Argo CD applies them directly. The PR's `monitoring` job (`scripts/validate-monitoring.sh`) validates them but is not a required check.
- Chart versions and the VPC CNI add-on version are updated by hand: Dependabot does not see them.
- The NetworkPolicy is enforced: only pods in the app's namespace and in `monitoring` reach port 8000.

## OIDC trust

The IAM roles in `infra/bootstrap/main.tf` match on the GitHub token's `sub` claim. The CD role trusts `...:ref:refs/heads/main` (for `build-push`), `...:environment:dev` (for `deploy-dev`) and `...:environment:production` (for `deploy-prod`). The CI role trusts `...:pull_request` and is read-only: it runs the `terraform plan` jobs and has view-only EKS access. Adding or renaming `environment:` on a job that uses AWS changes its `sub`, so the trust policy must change with it. An environment `sub` carries no branch, so the `dev` and `production` environments must each be restricted to `main` in GitHub settings (both are, as of PR #64 and the `dev` change). Trust policy changes need `make bootstrap` to take effect.

## Terraform

Both modules use the S3 state bucket: `infra/bootstrap/` at `bootstrap/terraform.tfstate` (it holds what must survive teardown: state bucket, ECR, OIDC provider, CI and CD roles), and `infra/cluster/` at `cluster/terraform.tfstate`. The cluster is disposable, including Argo CD and its five Applications (two for the app, three for monitoring). The cluster needs a git-ignored `terraform.tfvars` (copy the `.example`) with `cd_role_arn` and `ci_role_arn` from the bootstrap outputs. `make bootstrap` prompts for `github_org` and `github_repo` unless they are in a tfvars file. Lock files are committed, so provider versions are pinned.

## Constraints

- Gates as configured: `bandit -lll -i` fails on HIGH severity only; `pip-audit` fails on any known vulnerability in either requirements file; Trivy fails on fixable CRITICAL vulnerabilities only; Gitleaks fails on any secret.
- Checkov exceptions go in `.checkov.yaml` with a reason beside each.
- The pod has a read-only root filesystem; `/data` (an `emptyDir`, where `DB_PATH` points) is the only writable path, and its data is lost when the pod is replaced.
- `main.py` reads `DB_PATH` and creates the table at import time, so `app/conftest.py` must set the variable before anything imports `main`.
- `demo/gitleaks-finding`, `demo/trivy-finding` and `demo/bandit-finding` contain planted vulnerabilities to show the gates blocking. Never merge them or "fix" them.

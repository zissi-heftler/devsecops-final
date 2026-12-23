# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

A small FastAPI + SQLite service (`app/main.py`) whose real subject is the pipeline around it: GitHub Actions security gates → ECR → Argo CD on EKS. `DESIGN.md` holds the architecture decisions (ADR-0001 to ADR-0014); code comments cite them by number. Where `DESIGN.md` or `README.md` disagree with the workflows, the workflows are what actually runs.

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
make down        # deletes Argo CD apps first, then terraform destroy
```

Don't replace `make down` with a bare `terraform destroy`: the Argo CD Applications have finalizers that make it hang.

## How a change reaches production

1. A PR runs `ci.yml`: pytest, Bandit, pip-audit, Gitleaks, Trivy, Checkov.
2. On push to main, the same gates run, then `build-push` pushes `sha-<7-char sha>` to ECR, with an SBOM and a keyless cosign signature.
3. `cd.yml` triggers when CI succeeds on main. It never builds. `deploy-dev` commits the new tag to `deploy/overlays/dev/`, waits for Argo CD to sync that exact commit, then runs the e2e tests through a port-forward.
4. If that passes, `deploy-prod` commits the tag to `deploy/overlays/production/`.

Consequences that aren't obvious from any one file:

- **Image tags in `deploy/overlays/*/kustomization.yaml` are owned by `cd.yml`.** It pushes straight to protected main using a GitHub App token on the ruleset bypass list, so local main falls behind after each merge. Roll back by reverting the overlay commit.
- **`deploy/base/` changes skip the dev → e2e → production gate.** Argo CD auto-syncs both overlays from HEAD, and a push touching only `deploy/**` doesn't trigger CI or CD. To try something in dev first, patch it in the dev overlay.
- **`paths-ignore: deploy/**` in `ci.yml` prevents an infinite loop** of tag commit → build → tag commit.
- **CD fails whenever the cluster is down**, after it has already committed the dev tag. The dev overlay being ahead of production is therefore normal. After `make up`, redeploy with `gh workflow run cd.yml -f tag=sha-<sha>`.
- **ECR tags are immutable**, and only the last 10 images are kept (signatures count), so old tags may be gone.

## OIDC trust

The IAM roles in `infra/bootstrap/main.tf` match on the GitHub token's `sub` claim. The CD role trusts `...:ref:refs/heads/main` (for `build-push`) and `...:environment:dev` (for `deploy-dev`). Adding or renaming `environment:` on a job that uses AWS changes its `sub`, so the trust policy must change with it. An environment `sub` carries no branch, so the `dev` environment must be restricted to `main` in GitHub settings. Trust policy changes need `make bootstrap` to take effect.

## Terraform

`infra/bootstrap/` uses local state and holds what must survive teardown; `infra/cluster/` uses the S3 backend and is disposable, including Argo CD and its two Applications. Each needs a git-ignored `terraform.tfvars` (copy the `.example`). The cluster's `cd_role_arn` comes from the bootstrap outputs.

## Constraints

- Gates are stricter than their job names: `bandit -lll -i` fails on HIGH severity only, and `pip-audit` fails on any known vulnerability in either requirements file. Only Trivy is limited to fixable CRITICALs.
- Checkov exceptions go in `.checkov.yaml` with a reason beside each.
- The pod has a read-only root filesystem; `/data` (an `emptyDir`, where `DB_PATH` points) is the only writable path, and its data is lost when the pod is replaced.
- `main.py` reads `DB_PATH` and creates the table at import time, so `app/conftest.py` must set the variable before anything imports `main`.
- `demo/gitleaks-finding`, `demo/trivy-finding` and `demo/bandit-finding` contain planted vulnerabilities to show the gates blocking. Never merge them or "fix" them.

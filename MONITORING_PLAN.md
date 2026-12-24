# Monitoring plan: Prometheus and Grafana

Working plan for adding monitoring to this project. The goal is to learn, so each
step should be understood and explained, not only completed.

**Starting a new chat?** Say: "Read MONITORING_PLAN.md, we are working on step N."

## Status

| Step | What | Branch | Status |
|---|---|---|---|
| 1 | Move the node to t3.large | `feat/node-t3-large` | Done (#87) |
| 2 | Add metrics to the app | `feat/app-metrics` | Done (#86) |
| 3 | Install Prometheus and Grafana | `feat/monitoring-stack` | In progress |
| 4 | Connect the app and Argo CD | `feat/monitoring-scrape` | In progress |
| 5 | Build the dashboards | `feat/grafana-dashboards` | In progress |
| 6 | Enforce the NetworkPolicy | `feat/enforce-networkpolicy` | In progress |
| 7 | Finish the docs | `docs/monitoring` | Not started |

One PR per step. Update this table in the same PR: `Not started`, `In progress`, `Done (#PR)`.
Steps 1 and 2 are independent. Steps 3 to 5 go in order, and step 3 needs step 1 applied.
Step 6 needs step 4.

## Decisions

| Topic | Decision | Why |
|---|---|---|
| Node | t3.large instead of t3.medium | t3.medium allows 17 pods and 13 were running on 2026-12-23. The stack adds about 5. t3.large allows 35 and has twice the memory, for about $0.04/hour more. |
| Alerts | None: no Alertmanager, no alert rules | Dashboards are enough for this project. |
| NetworkPolicy | Turn enforcement on (step 6) | The policy exists, but the cluster ignores it today. |
| Stack | `kube-prometheus-stack` Helm chart, version pinned (96.9.4 when planned) | The common choice. Includes Prometheus, Grafana, node-exporter and kube-state-metrics. |
| Installation | Terraform creates three Argo CD Applications, and Argo CD installs the rest from Git | Same pattern as the app (ADR-0008). |
| Storage | Temporary (`emptyDir`) | The cluster has no EBS driver and is destroyed after each session. |
| Access | `kubectl port-forward` only | Same as the app and Argo CD (ADR-0012). |
| Grafana password | `make up` generates it into a Kubernetes Secret | It must not be in Git, or in Terraform state, which the PR role can read. |

The three Applications:

- `monitoring-crds`: only the Prometheus Operator CRDs (`prometheus-operator-crds` chart), with `ServerSideApply=true`.
- `monitoring-stack`: `kube-prometheus-stack` with its own CRDs turned off.
- `monitoring-config`: our ServiceMonitors and dashboards, from `deploy/monitoring/`.

**Why the CRDs are separate:** they are too large for a normal apply, so they need server-side
apply. Argo CD here is 2.13.2 on Kubernetes 1.35, and Deployments on this cluster have a newer
status field (`terminatingReplicas`) that this version may not know. Server-side apply on
Deployments may therefore fail. This risk is inferred, not tested.

## Steps

### Step 1: Move the node to t3.large

- Change the default in `infra/cluster/variables.tf` and the value in `terraform.tfvars.example`.
- Change the local, git-ignored `infra/cluster/terraform.tfvars` too: it overrides the default.
- `DESIGN.md`: add ADR-0015 (monitoring), mark ADR-0005 as superseded, update ADR-0001.
- This replaces the node, so apply it on a fresh `make up`.

**Done when:** a fresh `make up` gives a node with 35 allocatable pods.

### Step 2: Add metrics to the app

- Add `prometheus-fastapi-instrumentator` to `app/requirements.txt` (8.1.1 resolves with the current pins).
- Expose `/metrics` in `app/main.py`. Leave `/health` and `/metrics` out of the request metrics.
- Add custom counters: items created and items deleted.
- Unit tests: `/metrics` responds, the counters increase, and a 500 is counted.
- Can be built and tested on a laptop. Merge while the cluster is up, or CD fails.

**Done when:** CI passes and `/metrics` works in dev.

### Step 3: Install Prometheus and Grafana

- Terraform: the `monitoring` namespace and the three Applications, with sync retries.
- Chart values in `deploy/monitoring/`: resource requests and limits, short retention,
  Alertmanager off, alert rules off, operator admission webhooks off.
- Keep the recording rules, because the built-in dashboards use them.
- Turn off scraping of etcd, the scheduler, the controller manager and kube-proxy. AWS hides the
  control-plane parts, and kube-proxy is not needed.
- Let Prometheus select ServiceMonitors that the chart did not create
  (`serviceMonitorSelectorNilUsesHelmValues: false`).
- Makefile: generate the Grafana Secret during `make up`; add `make grafana` and `make prometheus`.
- CI: a job that renders the chart and the manifests and validates them. Not blocking at first;
  making it blocking means adding it to the main ruleset.

**Done when:** all Applications are Synced and Healthy, Grafana opens, and `make down` followed
by `make up` works cleanly. Test the teardown in this step: it is a real risk.

### Step 4: Connect the app and Argo CD

- Name the port in `deploy/base/service.yaml`, so a ServiceMonitor can refer to it.
- NetworkPolicy: allow port 8000 from the `monitoring` namespace.
- These two files are in `deploy/base/`, which skips the dev gate. Patch the dev overlay first,
  then move the change to base.
- ServiceMonitors for dev and production go in `deploy/monitoring/`, not `deploy/base/`, so a
  monitoring problem cannot block an app deployment.
- Turn on Argo CD metrics in the Terraform `helm_release` and scrape them.

**Done when:** every target in Prometheus is UP.

### Step 5: Build the dashboards

- App dashboard with a dev/production selector: request rate, error rate (turns red), latency,
  items created and deleted.
- Deployment dashboard: Argo CD sync and health status, running image tag, pod restarts.
- Store them as JSON in Git, loaded from ConfigMaps.
- Add `make load` to generate traffic.

**Done when:** the dashboards appear by themselves on a new cluster, and the demo below works.

### Step 6: Enforce the NetworkPolicy

- Manage the VPC CNI add-on in Terraform with `enableNetworkPolicy` on. Pin its version, so the
  read-only CI role does not need extra permissions to look it up.

**Done when:** a pod in another namespace cannot reach the app, while Prometheus scraping, the
health probes and the CD port-forward tests still work.

### Step 7: Finish the docs

- Update `README.md`, `CLAUDE.md` and `DESIGN.md` for monitoring, and write the demo script.
- Fix what was already outdated:
  - `ci.yml` and `infra/bootstrap/main.tf` comments say bootstrap uses local state. It is in S3.
  - ADR-0014 says bootstrap is not planned in CI, and omits the production environment trust.
  - The README CD flow omits the production smoke test, and says the demo PRs are open. They are closed.
- Note that chart version updates are manual: Dependabot does not see them.

## The demo

1. Run `make load` and open the app dashboard.
2. Delete the SQLite file (`/data/items.db`) inside the dev pod.
3. Expected: `/items` returns 500 while `/health` stays green, so Kubernetes sees no problem.
4. The dashboard shows the errors climbing.
5. Delete the pod. The new pod creates a fresh database and the errors stop.

## Good to know

- **Testing before merge:** Argo CD reads `main`. Temporarily point the monitoring Applications at
  the branch (`targetRevision`), and switch them back afterwards.
  Push the branch, then run `TF_VAR_monitoring_revision=<branch> make up`.
- **`/metrics` has no login.** Accepted: the app is not public, and step 6 limits access.
- **Cost:** run `make down` after every session.

## Out of scope

Log collection (Loki), tracing, permanent metric storage, public access, and automatic rollback
based on metrics.

## Outside this plan

- `cd.yml` puts the manual `tag` input directly into a shell script (possible shell injection).
  Pass it through `env:` instead. Small separate PR.

## Open question

- Is there a submission or presentation date? If it is close, do steps 1 to 5 first: they give a
  complete demo.

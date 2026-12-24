.PHONY: dev test bootstrap up down kubeconfig argocd grafana-secret grafana prometheus load

dev:
	cd app && pip install -r requirements-dev.txt && uvicorn main:app --reload --port 8000

test:
	cd app && pytest --cov=. --cov-report=term-missing --cov-fail-under=80

bootstrap:
	cd infra/bootstrap && terraform init && terraform apply

up:
	cd infra/cluster && terraform init && terraform apply
	$(MAKE) kubeconfig
	$(MAKE) grafana-secret

# ADR-0012: two-step teardown — delete Argo CD apps first to avoid finalizer
# hangs, then destroy the cluster.  Skipping step 1 causes terraform destroy
# to block on finalizers or leave dangling AWS resources.
# The monitoring apps go first, so the CRDs (monitoring-crds) are still there
# while the resources that use them are removed. The script also removes a
# Prometheus finalizer that would block the delete forever.
down:
	scripts/delete-monitoring.sh
	kubectl delete application -n argocd --all --ignore-not-found
	cd infra/cluster && terraform destroy

# Convenience: wire kubectl to the cluster after make up
kubeconfig:
	aws eks update-kubeconfig --region us-east-1 --name devsecops-final

# Argo CD dashboard: prints the initial admin password, then port-forwards the
# server to http://localhost:8080 (user: admin). Ctrl+C stops the forward.
argocd:
	@echo "Argo CD: http://localhost:8080  user: admin"
	@echo "password: $$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
	kubectl port-forward svc/argocd-server -n argocd 8080:80

# Grafana's admin password (ADR-0015): generated on the first `make up` of a
# cluster and kept only in the cluster. Does nothing if the Secret exists.
grafana-secret:
	@kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1 || \
	kubectl -n monitoring create secret generic grafana-admin \
		--from-literal=admin-user=admin \
		--from-literal=admin-password="$$(openssl rand -hex 16)"

# Grafana: prints the password, then port-forwards to http://localhost:3000.
grafana:
	@echo "Grafana: http://localhost:3000  user: admin"
	@echo "password: $$(kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)"
	kubectl port-forward svc/monitoring-stack-grafana -n monitoring 3000:80

# Prometheus: port-forwards to http://localhost:9090.
prometheus:
	@echo "Prometheus: http://localhost:9090"
	kubectl port-forward svc/monitoring-stack-kube-prom-prometheus -n monitoring 9090:9090

# Traffic for the dashboards. NS=production sends reads only. Ctrl+C stops it.
NS ?= dev
load:
	scripts/load.sh $(NS)

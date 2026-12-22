.PHONY: dev test bootstrap up down kubeconfig argocd

dev:
	cd app && pip install -r requirements-dev.txt && uvicorn main:app --reload --port 8000

test:
	cd app && pytest --cov=. --cov-report=term-missing --cov-fail-under=80

bootstrap:
	cd infra/bootstrap && terraform init && terraform apply

up:
	cd infra/cluster && terraform init && terraform apply
	$(MAKE) kubeconfig

# ADR-0012: two-step teardown — delete Argo CD apps first to avoid finalizer
# hangs, then destroy the cluster.  Skipping step 1 causes terraform destroy
# to block on finalizers or leave dangling AWS resources.
down:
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

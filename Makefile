SHELL := /usr/bin/env bash

CLUSTER_NAME ?= development
TF_DIR := infra/terraform/environments/dev

.PHONY: help up tf-init tf-apply argo-bootstrap argo-ui mage-ui postgres-pf status reset kind-down kafka-connect-pf starrocks-pf airflow-image airflow-secrets airflow-ui

help:
	@echo "Targets:"
	@echo "  make up            - kind up + terraform apply + apply app-of-apps"
	@echo "  make tf-apply      - terraform apply only"
	@echo "  make argo-bootstrap [APPS=\"postgres airflow-dev\"] - deploy all apps, or only these"
	@echo "  make argo-ui       - port-forward Argo CD UI + print password"
	@echo "  make mage-ui       - port-forward Mage AI UI"
	@echo "  make postgres-pf   - port-forward Postgres (localhost:5432)"
	@echo "  make status        - show Argo Applications + key namespaces"
	@echo "  make reset             - delete cluster + clean terraform state (local) + remove repo kubeconfig"
	@echo "  make kind-down         - delete kind cluster only"
	@echo "  make kafka-connect-pf  - port-forward Kafka Connect REST API (localhost:8083)"
	@echo "  make starrocks-pf      - port-forward StarRocks FE (mysql localhost:9030, http localhost:8030)"
	@echo "  make airflow-image     - pull + kind-load the Airflow and app images the dev/prod values use"
	@echo "  make airflow-secrets   - create Airflow GCP credentials, keys and analytics-postgres Secrets in develop and prod"
	@echo "  make airflow-ui        - port-forward Airflow UI (ENV=dev → :8081, ENV=prod → :8082)"

up:
	@APPS="$(APPS)" bash scripts/bootstrap.sh

tf-init:
	@cd $(TF_DIR) && terraform init

tf-apply:
	@cd $(TF_DIR) && terraform init && terraform apply -auto-approve

argo-bootstrap:
	@bash scripts/argo-apps.sh $(APPS)

argo-ui:
	@bash scripts/argocd-ui.sh

mage-ui:
	@bash scripts/mage-ui.sh

postgres-pf:
	@bash scripts/postgrespf.sh

kafka-connect-pf:
	@bash scripts/kafka-connect-pf.sh

starrocks-pf:
	@bash scripts/starrocks-pf.sh

airflow-image:
	@bash scripts/airflow-image.sh

airflow-secrets:
	@bash scripts/airflow-secrets.sh

airflow-ui:
	@bash scripts/airflow-ui.sh $(ENV)

status:
	@echo "== Argo Applications =="
	@kubectl get applications -n argocd || true
	@echo
	@echo "== Namespaces =="
	@kubectl get ns | egrep 'argocd|dev|develop|ingress-nginx' || true

kind-down:
	@bash scripts/kind-down.sh $(CLUSTER_NAME)

reset:
	@bash scripts/reset.sh $(CLUSTER_NAME)

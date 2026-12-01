#!/usr/bin/env bash
set -euo pipefail

# Ends an EKS session: the matchmaker back on Fargate first, then the cluster
# destroyed, then its kubeconfig entries removed.
#
# Usage: bash scripts/eks-down.sh
#
# The order is the point. Destroyed while the matchmaker still pointed at
# it, every Find Match would fail until someone noticed and switched back -
# so the destroy refuses to start until the Lambda reads fargate.
#
# Left in place on purpose: the allocator TLS parameter in SSM (free, and
# reused next session) and the certificates in ~/.ground-trace.

source "$(dirname "$0")/eks-common.sh"

step "Preflight"
require_tools aws terraform kubectl jq
# The destroy alone takes 10-15 minutes.
check_aws_session 30

# --- 1. The matchmaker back on Fargate -----------------------------------------
step "Matchmaker"
ORCH="$(lambda_orchestrator)" || die "Couldn't read $LAMBDA's configuration."
if [ "$ORCH" != "fargate" ]; then
  info "On '$ORCH' - switching back to Fargate (terraform apply in infrastructure/aws)."
  # No variables: their defaults are fargate and no allocator URL, which is
  # also what CI deploys. The plan should change only the matchmaker's
  # environment; if it shows anything else, main has moved since the last
  # deploy - decline and let CI handle that first.
  terraform -chdir="$ROOT/infrastructure/aws" apply -lock-timeout=10m
  ORCH="$(lambda_orchestrator)"
  [ "$ORCH" = "fargate" ] \
    || die "The matchmaker is still on '$ORCH'. Not destroying the cluster it depends on."
fi
info "On fargate."

# --- 2. The cluster ------------------------------------------------------------
step "Destroying the cluster (terraform destroy in infrastructure/eks - 10-15 minutes)"
terraform -chdir="$ROOT/infrastructure/eks" destroy -lock-timeout=10m

# Terraform's word, checked against AWS's: the cluster and its instance are
# what bill.
if aws eks describe-cluster --name "$EKS_CLUSTER" >/dev/null 2>&1; then
  die "$EKS_CLUSTER still exists (destroy declined or failed). It is still billing."
fi
LEFT="$(aws ec2 describe-instances \
  --filters "Name=tag:eks:cluster-name,Values=$EKS_CLUSTER" \
            "Name=instance-state-name,Values=pending,running,stopping" \
  --query 'Reservations[].Instances[].InstanceId' --output text)"
[ -z "$LEFT" ] || die "Instances still running for $EKS_CLUSTER: $LEFT"
info "Cluster and node gone."

# --- 3. Kubeconfig --------------------------------------------------------------
step "Kubeconfig"
# update-kubeconfig added a cluster and a user (both named by the cluster's
# ARN) besides the context. A fresh cluster next session has a new
# endpoint and certificate, so none of the three is worth keeping.
if kubectl config get-contexts "$CONTEXT" >/dev/null 2>&1; then
  KCLUSTER="$(kubectl config view -o jsonpath="{.contexts[?(@.name==\"$CONTEXT\")].context.cluster}")"
  KUSER="$(kubectl config view -o jsonpath="{.contexts[?(@.name==\"$CONTEXT\")].context.user}")"
  kubectl config delete-context "$CONTEXT" >/dev/null
  [ -n "$KCLUSTER" ] && kubectl config delete-cluster "$KCLUSTER" >/dev/null 2>&1 || true
  [ -n "$KUSER" ] && kubectl config delete-user "$KUSER" >/dev/null 2>&1 || true
  info "Removed context '$CONTEXT'."
fi
if kubectl config get-contexts "$LOCAL_CONTEXT" >/dev/null 2>&1; then
  kubectl config use-context "$LOCAL_CONTEXT" >/dev/null
  info "Current context: $LOCAL_CONTEXT"
fi

step "Down"
info "Matchmaker on fargate; nothing EKS is billing."

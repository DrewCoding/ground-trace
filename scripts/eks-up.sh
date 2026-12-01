#!/usr/bin/env bash
set -euo pipefail

# Brings up the session EKS cluster with Agones and the warm pool, ready for
# the matchmaker - everything Module 7 did by hand, in the order that works.
# Costs about $0.18/hour from the apply until eks-down.sh.
#
# Usage:
#   bash scripts/eks-up.sh            # cluster, Agones, warm pool, smoke test
#   bash scripts/eks-up.sh --agones   # ...then switch the matchmaker to it
#
# Safe to re-run: every step either checks first or applies idempotently.
# Terraform still asks before changing anything - read each plan.
#
#   SMOKE_TEST=0   skip the allocation through the allocator's public port
#   LOGIN_SESSION_HOURS=N   if your aws login sessions aren't 12 hours

source "$(dirname "$0")/eks-common.sh"

SWITCH_MATCHMAKER=false
case "${1:-}" in
  "") ;;
  --agones) SWITCH_MATCHMAKER=true ;;
  *) die "Unknown option $1. Usage: bash scripts/eks-up.sh [--agones]" ;;
esac

step "Preflight"
require_tools aws terraform kubectl helm jq openssl curl git

# Apply (~15 min), installs and waits (~10), then the session itself.
check_aws_session 90

for f in ca.crt ca.key client.crt client.key; do
  [ -f "$ALLOCATOR_CERTS/$f" ] || die "Missing $ALLOCATOR_CERTS/$f."
done
for f in server.crt server.key; do
  [ -f "$WEBHOOK_CERTS/$f" ] || die "Missing $WEBHOOK_CERTS/$f (the pinned webhook certificate)."
done

# Argo CD deploys what's on GitHub's main, not this checkout. An unpushed
# fix to a values file simply doesn't exist for it - the cluster comes up
# with the old one and nothing says why.
git -C "$ROOT" fetch -q origin main || info "Couldn't reach GitHub to compare - continuing."
if [ "$(git -C "$ROOT" rev-parse HEAD)" != "$(git -C "$ROOT" rev-parse origin/main)" ]; then
  info "WARNING: this checkout isn't origin/main. Argo CD deploys origin/main."
fi
if [ -n "$(git -C "$ROOT" status --porcelain -- infrastructure/k8s)" ]; then
  info "WARNING: uncommitted changes under infrastructure/k8s. Argo CD won't see them."
fi

# --- 1. The allocator's server certificate ---------------------------------
#
# The wildcard covers any node's public DNS name in the region, so one
# certificate serves every session even though each gets a new node. Made
# once and reused; only generated here if it's missing.
step "Allocator certificate"
SERVER_CRT="$ALLOCATOR_CERTS/server-eks.crt"
SERVER_KEY="$ALLOCATOR_CERTS/server-eks.key"
if [ ! -f "$SERVER_CRT" ] || [ ! -f "$SERVER_KEY" ]; then
  info "No server-eks certificate yet - issuing one from the allocator CA."
  (
    cd "$ALLOCATOR_CERTS"
    umask 077
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout server-eks.key -out server-eks.csr -subj "/CN=agones-allocator" 2>/dev/null
    openssl x509 -req -in server-eks.csr -CA ca.crt -CAkey ca.key -CAserial ca.srl \
      -days 1780 -sha256 -out server-eks.crt -extfile <(printf '%s\n' \
      "basicConstraints=critical,CA:FALSE" \
      "keyUsage=critical,digitalSignature" \
      "extendedKeyUsage=serverAuth" \
      "subjectAltName=DNS:*.${REGION}.compute.amazonaws.com,DNS:agones-allocator.agones-system.svc,DNS:agones-allocator.agones-system.svc.cluster.local") 2>/dev/null
    rm -f server-eks.csr
  )
fi
openssl verify -CAfile "$ALLOCATOR_CERTS/ca.crt" "$SERVER_CRT" >/dev/null \
  || die "$SERVER_CRT isn't signed by the allocator CA."
openssl x509 -in "$SERVER_CRT" -noout -checkend 86400 >/dev/null \
  || die "$SERVER_CRT expires within a day. Delete server-eks.* and re-run to reissue it."
openssl x509 -in "$SERVER_CRT" -noout -ext subjectAltName | grep -qF "*.${REGION}.compute.amazonaws.com" \
  || die "$SERVER_CRT doesn't cover *.${REGION}.compute.amazonaws.com."
info "server-eks.crt: valid, signed by the CA, covers *.${REGION}.compute.amazonaws.com."

# --- 2. The cluster ------------------------------------------------------------
step "Cluster (terraform apply in infrastructure/eks - about 15 minutes)"
terraform -chdir="$ROOT/infrastructure/eks" init -input=false >/dev/null
terraform -chdir="$ROOT/infrastructure/eks" apply -lock-timeout=10m

step "Kubeconfig"
mkdir -p "$(dirname "$KUBECONFIG")"
aws eks update-kubeconfig --name "$EKS_CLUSTER" --alias "$CONTEXT" >/dev/null
info "Context '$CONTEXT' in $KUBECONFIG."

step "Waiting for the node"
# The node group reports created a little before its node registers, and
# `kubectl wait` errors on zero matches instead of waiting for one.
for _ in $(seq 1 60); do
  [ -n "$(kubectl_eks get nodes -o name 2>/dev/null)" ] && break
  sleep 10
done
kubectl_eks wait --for=condition=Ready node --all --timeout=10m >/dev/null
info "Node Ready: $(node_public_dns)"

# --- 3. Argo CD ----------------------------------------------------------------
step "Argo CD"
helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
helm upgrade --install argocd argo/argo-cd --version "$ARGOCD_CHART_VERSION" \
  --kube-context "$CONTEXT" -n argocd --create-namespace \
  -f "$ROOT/infrastructure/k8s/argocd/values-local.yaml" \
  --wait --timeout 10m >/dev/null
info "Installed (chart $ARGOCD_CHART_VERSION)."

# --- 4. Namespace and Secrets, before anything that needs them ----------------
#
# This order is the point. Applied before agones-system existed, the Agones
# app failed its sync five times in a few minutes and then stopped trying -
# automated sync doesn't retry a revision that already failed. Everything
# here goes through `create --dry-run | apply`, so a re-run updates instead
# of erroring on what already exists.
step "Namespace and Secrets"
apply_secret() { kubectl_eks create "$@" --dry-run=client -o yaml | kubectl_eks apply -f - >/dev/null; }

kubectl_eks create namespace agones-system --dry-run=client -o yaml | kubectl_eks apply -f - >/dev/null
apply_secret secret generic agones-cert -n agones-system \
  --from-file=server.crt="$WEBHOOK_CERTS/server.crt" \
  --from-file=server.key="$WEBHOOK_CERTS/server.key"
apply_secret secret tls allocator-tls -n agones-system \
  --cert="$SERVER_CRT" --key="$SERVER_KEY"
apply_secret secret generic allocator-tls-ca -n agones-system \
  --from-file=tls-ca.crt="$ALLOCATOR_CERTS/ca.crt"
apply_secret secret generic allocator-client-ca -n agones-system \
  --from-file=client-ca.crt="$ALLOCATOR_CERTS/client.crt"
info "agones-system: agones-cert, allocator-tls, allocator-tls-ca, allocator-client-ca"

# The game servers' heartbeat key: the deployed Lambda's real API_KEY. Held
# in a variable and piped, never an argument (visible in ps). Checked
# before it's stored - a failed lookup in a pipeline once produced a Secret
# holding an empty key, and every heartbeat would have been a 401.
KEY="$(aws lambda get-function-configuration --function-name "$LAMBDA" \
  --query 'Environment.Variables.API_KEY' --output text)"
if [ -z "$KEY" ] || [ "$KEY" = "None" ]; then
  die "Couldn't read API_KEY from $LAMBDA."
fi
printf '%s' "$KEY" | kubectl_eks create secret generic matchmaker-key -n default \
  --from-file=key=/dev/stdin --dry-run=client -o yaml | kubectl_eks apply -f - >/dev/null
unset KEY
info "default: matchmaker-key (the Lambda's API_KEY)"

# What the servers verify join tokens with. It has to be the very value the
# Lambda signs with - Terraform generates it (random_password.join_token) -
# or every matched player is refused at the server.
SECRET="$(aws lambda get-function-configuration --function-name "$LAMBDA" \
  --query 'Environment.Variables.JOIN_TOKEN_SECRET' --output text)"
if [ -z "$SECRET" ] || [ "$SECRET" = "None" ]; then
  die "Couldn't read JOIN_TOKEN_SECRET from $LAMBDA - is the player-auth change deployed?"
fi
printf '%s' "$SECRET" | kubectl_eks create secret generic join-token-secret -n default \
  --from-file=secret=/dev/stdin --dry-run=client -o yaml | kubectl_eks apply -f - >/dev/null
unset SECRET
info "default: join-token-secret (the Lambda's JOIN_TOKEN_SECRET)"

# --- 5. Hand the cluster to Argo CD --------------------------------------------
step "root-eks"
kubectl_eks apply -f "$ROOT/infrastructure/k8s/argocd/root-eks.yaml" >/dev/null
info "Applied. Argo CD now deploys Agones and the Fleet from GitHub."

step "Waiting for a Ready GameServer (up to 15 minutes)"
# If a sync still gives up - the Fleet's first attempt can land before
# Agones' CRDs and webhooks exist - start it again, as the Argo CD UI's Sync
# button would. Only when it has failed and nothing is already running.
resync_if_failed() {
  local app="$1" sync="$2" phase pending
  phase="$(kubectl_eks get application "$app" -n argocd -o jsonpath='{.status.operationState.phase}' 2>/dev/null || true)"
  pending="$(kubectl_eks get application "$app" -n argocd -o jsonpath='{.operation}' 2>/dev/null || true)"
  if { [ "$phase" = "Failed" ] || [ "$phase" = "Error" ]; } && [ -z "$pending" ]; then
    info "$app: last sync $phase - starting another."
    kubectl_eks patch application "$app" -n argocd --type merge \
      -p "{\"operation\":{\"initiatedBy\":{\"username\":\"eks-up.sh\"},\"sync\":$sync}}" >/dev/null
  fi
}

ready=false
for i in $(seq 1 90); do
  if kubectl_eks get gameservers -o jsonpath='{range .items[*]}{.status.state}{"\n"}{end}' 2>/dev/null \
      | grep -qx Ready; then
    ready=true
    break
  fi
  resync_if_failed agones '{"syncOptions":["ServerSideApply=true"]}'
  resync_if_failed game-server-fleet '{}'
  if [ $(( i % 6 )) -eq 0 ]; then
    info "$(kubectl_eks get applications -n argocd --no-headers 2>/dev/null \
      | awk '{printf "%s %s/%s  ", $1, $2, $3}')"
  fi
  sleep 10
done
$ready || die "No Ready GameServer after 15 minutes. Look at:
    kubectl --context $CONTEXT get applications -n argocd
    kubectl --context $CONTEXT get pods -n agones-system
    kubectl --context $CONTEXT get gs,pods"
kubectl_eks get gameservers -o wide

# --- 6. Smoke test --------------------------------------------------------------
NODE="$(node_public_dns)"
[ -n "$NODE" ] || die "The node has no ExternalDNS address."
ALLOCATOR_URL="https://${NODE}:${ALLOCATOR_PORT}"

if [ "${SMOKE_TEST:-1}" != "0" ]; then
  # The matchmaker's exact path from outside: the node's public name, the
  # NodePort, mutual TLS with its client certificate. The server this
  # allocates exits after its empty timer and the Fleet replaces it.
  step "Smoke test: allocating through $ALLOCATOR_URL"
  body=""
  for _ in $(seq 1 6); do
    response="$(curl -sS --max-time 15 \
      --cacert "$ALLOCATOR_CERTS/ca.crt" \
      --cert "$ALLOCATOR_CERTS/client.crt" --key "$ALLOCATOR_CERTS/client.key" \
      -X POST "$ALLOCATOR_URL/gameserverallocation" \
      -H 'Content-Type: application/json' \
      -d "{\"namespace\":\"default\",\"gameServerSelectors\":[{\"matchLabels\":{\"agones.dev/fleet\":\"${PROJECT}\"}}]}" \
      -w '\n%{http_code}' 2>&1 || true)"
    code="${response##*$'\n'}"
    if [ "$code" = "200" ]; then
      body="${response%$'\n'*}"
      break
    fi
    info "Not yet (${response//$'\n'/ }) - retrying in 10s."
    sleep 10
  done
  [ -n "$body" ] || die "The allocator never answered 200. The cluster is up; eks-down.sh still tears it down."
  info "$(printf '%s' "$body" | jq -r '"Allocated \(.gameServerName) at \((.addresses[]? | select(.type=="ExternalIP") | .address) // .address):\(.ports[0].port)"')"
fi

# --- 7. Optionally, point the matchmaker at it ---------------------------------
if $SWITCH_MATCHMAKER; then
  step "Switching the matchmaker to Agones"
  bash "$ROOT/scripts/put-allocator-tls.sh"
  terraform -chdir="$ROOT/infrastructure/aws" apply -lock-timeout=10m \
    -var orchestrator=agones -var "agones_allocator_url=$ALLOCATOR_URL"
  [ "$(lambda_orchestrator)" = "agones" ] \
    || die "The matchmaker still isn't on agones (apply declined?). The cluster is up regardless."
  info "The matchmaker now allocates from this cluster."
  info "Until eks-down.sh: push nothing under infrastructure/aws/ - CI applies"
  info "without these variables and would silently switch back to Fargate."
fi

step "Up"
info "Node:      $NODE"
info "Allocator: $ALLOCATOR_URL"
info "Matchmaker orchestrator: $(lambda_orchestrator)"
info "Billing about \$0.18/hour. Tear down with: bash scripts/eks-down.sh"

# Shared by eks-up.sh and eks-down.sh - settings and checks, no actions.
# Sourced, not run: the caller owns `set -euo pipefail`.

REGION="${AWS_REGION:-us-west-1}"
PROJECT="${PROJECT_NAME:-ground-trace}"
EKS_CLUSTER="${EKS_CLUSTER:-${PROJECT}-eks}"
LAMBDA="${PROJECT}-matchmaker"
CONTEXT="${KUBE_CONTEXT:-eks}"
LOCAL_CONTEXT="${LOCAL_KUBE_CONTEXT:-k3s}"
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.20.0}"
ALLOCATOR_CERTS="${ALLOCATOR_CERTS:-$HOME/.ground-trace/allocator}"
WEBHOOK_CERTS="${WEBHOOK_CERTS:-$HOME/.ground-trace/webhook}"
ALLOCATOR_PORT=30443

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Every aws call names its region. The CLI's own default here is us-east-1,
# where nothing of this project exists - a lookup without --region once
# "succeeded" into an empty matchmaker-key Secret.
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"

# The user's kubeconfig, not k3s's root-owned /etc/rancher/k3s/k3s.yaml,
# which update-kubeconfig can't write to.
export KUBECONFIG="${KUBECONFIG_FILE:-$HOME/.kube/config}"

step() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

require_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || die "$tool is not installed."
  done
}

b64url_decode() {
  local s
  s="$(tr '_-' '/+')"
  while [ $(( ${#s} % 4 )) -ne 0 ]; do s="$s="; done
  printf '%s' "$s" | base64 -d 2>/dev/null
}

# Refuses to start unless the AWS session will outlast the work. A session
# that expired halfway through the first EKS apply left a stale state lock,
# an errored.tfstate to push back by hand and a tainted cluster - minutes of
# recovery for a check that takes a second.
#
# `aws login` hands out 15-minute credentials and refreshes them by itself,
# so their expiry says nothing useful. What runs out is the login session,
# which started when the ID token in its cache was issued (`iat`) and lasts
# LOGIN_SESSION_HOURS - 12 by default; set it if your account's console
# session duration differs. Other credential types fall back to their own
# expiry, and long-lived keys pass.
check_aws_session() {
  local min_minutes="$1" arn now cache started expires remaining
  arn="$(aws sts get-caller-identity --query Arn --output text 2>/dev/null)" \
    || die "No working AWS credentials. Run: aws login"
  case "$arn" in
    *:root) die "Signed in as the root user. EKS refuses it; sign in as gt-admin." ;;
  esac
  info "AWS identity: $arn"

  now="$(date +%s)"
  remaining=""

  # The newest login cache, but only if it's live: its access token is
  # refreshed every 15 minutes while the session is in use, so a cache whose
  # token expired long ago belongs to some other, finished login.
  cache="$(ls -t "$HOME"/.aws/login/cache/*.json 2>/dev/null | head -1 || true)"
  if [ -n "$cache" ]; then
    expires="$(jq -r '.accessToken.expiresAt // empty' "$cache" 2>/dev/null || true)"
    if [ -n "$expires" ] && [ "$(date -d "$expires" +%s)" -gt $(( now - 3600 )) ]; then
      started="$(jq -r '.idToken // empty' "$cache" | cut -d. -f2 | b64url_decode | jq -r '.iat // empty' 2>/dev/null || true)"
      if [ -n "$started" ]; then
        remaining=$(( started + ${LOGIN_SESSION_HOURS:-12} * 3600 - now ))
      fi
    fi
  fi

  if [ -z "$remaining" ]; then
    expires="$(aws configure export-credentials --format process 2>/dev/null | jq -r '.Expiration // empty' || true)"
    [ -z "$expires" ] && { info "Credentials don't expire."; return; }
    remaining=$(( $(date -d "$expires" +%s) - now ))
  fi

  if [ "$remaining" -lt $(( min_minutes * 60 )) ]; then
    die "The AWS session has $(( remaining / 60 )) minutes left; this needs ${min_minutes}. Run: aws login"
  fi
  info "AWS session: about $(( remaining / 60 )) minutes left."
}

lambda_orchestrator() {
  aws lambda get-function-configuration --function-name "$LAMBDA" \
    --query 'Environment.Variables.ORCHESTRATOR' --output text
}

kubectl_eks() { kubectl --context "$CONTEXT" "$@"; }

node_public_dns() {
  kubectl_eks get nodes \
    -o jsonpath='{.items[0].status.addresses[?(@.type=="ExternalDNS")].address}'
}

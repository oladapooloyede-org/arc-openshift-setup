#!/usr/bin/env bash
#
# Create the deployer ServiceAccount for the Spring Boot hello workflow and
# store its credentials as GitHub Actions secrets:
#
#   OPENSHIFT_SERVER  API URL of the cluster you are logged in to
#   OPENSHIFT_TOKEN   long-lived ServiceAccount token (does not expire)
#   OPENSHIFT_CA      CA bundle for the API's self-signed certificate
#
# The token lives as long as the github-deployer-token Secret, so this only
# needs re-running when the cluster is rebuilt or you want to rotate:
#   ROTATE=1 ./create-deploy-secret.sh
#
# Idempotent. Never prints the token.
#
# Usage:
#   ./create-deploy-secret.sh
#   REPO=owner/name ./create-deploy-secret.sh
#
set -euo pipefail

NAMESPACE="${NAMESPACE:-hello-app}"
TOKEN_SECRET="${TOKEN_SECRET:-github-deployer-token}"
REPO="${REPO:-oladapooloyede-org/arc-openshift-setup}"
ROTATE="${ROTATE:-0}"
HERE="$(cd "$(dirname "$0")" && pwd)"

die() { echo "error: $*" >&2; exit 1; }

command -v oc >/dev/null 2>&1 || die "oc not found on PATH"
command -v gh >/dev/null 2>&1 || die "gh not found on PATH"
oc whoami >/dev/null 2>&1 || die "not logged in to a cluster -- run 'oc login' first"
gh auth status >/dev/null 2>&1 || die "not logged in to GitHub -- run 'gh auth login' first"

SERVER="$(oc whoami --show-server)"
echo "cluster   : $SERVER"
echo "namespace : $NAMESPACE"
echo "repo      : $REPO"
echo

if [ "$ROTATE" = "1" ]; then
  echo "rotating: deleting $TOKEN_SECRET (invalidates the old token)"
  oc delete secret "$TOKEN_SECRET" -n "$NAMESPACE" --ignore-not-found
fi

oc apply -f "$HERE/deploy/deployer-rbac.yaml"

# The token controller fills in .data.token asynchronously.
echo "waiting for the token to be issued..."
for _ in $(seq 1 30); do
  token_b64="$(oc get secret "$TOKEN_SECRET" -n "$NAMESPACE" \
    -o jsonpath='{.data.token}' 2>/dev/null || true)"
  [ -n "$token_b64" ] && break
  sleep 2
done
[ -n "${token_b64:-}" ] || die "token was not populated in secret $TOKEN_SECRET after 60s"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
printf '%s' "$token_b64" | base64 -d > "$workdir/token"
oc get secret "$TOKEN_SECRET" -n "$NAMESPACE" \
  -o jsonpath='{.data.ca\.crt}' | base64 -d > "$workdir/ca.crt"
[ -s "$workdir/ca.crt" ] || die "secret $TOKEN_SECRET has no ca.crt"

# Prove the exact credentials the workflow will use: strict TLS against the
# stored CA, using the token, with a throwaway kubeconfig.
echo "verifying token + CA against $SERVER..."
whoami="$(KUBECONFIG="$workdir/kubeconfig" oc whoami \
  --server="$SERVER" \
  --certificate-authority="$workdir/ca.crt" \
  --token="$(cat "$workdir/token")" 2>&1)" \
  || die "verification failed: $whoami"
echo "authenticated as $whoami"
KUBECONFIG="$workdir/kubeconfig" oc auth can-i create buildconfigs -n "$NAMESPACE" \
  --server="$SERVER" --certificate-authority="$workdir/ca.crt" \
  --token="$(cat "$workdir/token")" >/dev/null \
  || die "$whoami cannot create buildconfigs in $NAMESPACE -- check the RoleBinding"

echo
echo "setting GitHub Actions secrets on $REPO..."
printf '%s' "$SERVER" | gh secret set OPENSHIFT_SERVER --repo "$REPO"
gh secret set OPENSHIFT_TOKEN --repo "$REPO" < "$workdir/token"
gh secret set OPENSHIFT_CA --repo "$REPO" < "$workdir/ca.crt"

echo
gh secret list --repo "$REPO"
echo
echo "Done. Start a new run of 'Spring Boot Hello World' from the Actions tab."

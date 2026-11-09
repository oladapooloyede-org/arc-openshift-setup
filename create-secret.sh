#!/usr/bin/env bash
#
# Create (or rotate) the GitHub App credentials secret consumed by the
# ARC AutoscalingRunnerSet in the arc-runners namespace.
#
# The controller polls for this secret, so no Helm reinstall is needed --
# applying it is enough to move the AutoscalingRunnerSet out of "Pending".
#
# Usage:
#   ./create-secret.sh
#   PRIVATE_KEY=/path/to/app.pem ./create-secret.sh
#   NAMESPACE=gh-runners WAIT_FOR_ARS=0 ./create-secret.sh   # plain-Deployment runners
#
set -euo pipefail

NAMESPACE="${NAMESPACE:-arc-runners}"
RUNNER_SET="${RUNNER_SET:-arc-runners}"
SECRET_NAME="${SECRET_NAME:-arc-github-app}"
APP_ID="${APP_ID:-5384273}"
INSTALLATION_ID="${INSTALLATION_ID:-173114391}"
WAIT_FOR_ARS="${WAIT_FOR_ARS:-1}"
PRIVATE_KEY="${PRIVATE_KEY:-$HOME/Downloads/arc-openshift-runners.2026-10-19.private-key.pem}"

die() { echo "error: $*" >&2; exit 1; }

command -v oc >/dev/null 2>&1 || die "oc not found on PATH"
oc whoami >/dev/null 2>&1 || die "not logged in to a cluster -- run 'oc login' first"
oc get namespace "$NAMESPACE" >/dev/null 2>&1 || die "namespace $NAMESPACE does not exist"

[ -f "$PRIVATE_KEY" ] || die "private key not found: $PRIVATE_KEY
  Pass an explicit path:  PRIVATE_KEY=/path/to/app.pem $0"

grep -q "BEGIN RSA PRIVATE KEY\|BEGIN PRIVATE KEY" "$PRIVATE_KEY" \
  || die "$PRIVATE_KEY does not look like a PEM private key"

echo "cluster      : $(oc whoami --show-server)"
echo "namespace    : $NAMESPACE"
echo "secret       : $SECRET_NAME"
echo "app id       : $APP_ID"
echo "installation : $INSTALLATION_ID"
echo "private key  : $PRIVATE_KEY"
echo

# dry-run | apply makes this idempotent, so the same script rotates the key.
oc create secret generic "$SECRET_NAME" \
  --namespace "$NAMESPACE" \
  --from-literal=github_app_id="$APP_ID" \
  --from-literal=github_app_installation_id="$INSTALLATION_ID" \
  --from-file=github_app_private_key="$PRIVATE_KEY" \
  --dry-run=client -o yaml | oc apply -f -

[ "$WAIT_FOR_ARS" = 1 ] || exit 0

echo
echo "waiting for the AutoscalingRunnerSet to leave Pending (up to 120s)..."
for _ in $(seq 1 24); do
  phase="$(oc get autoscalingrunnerset "$RUNNER_SET" -n "$NAMESPACE" \
    -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [ -n "$phase" ] && [ "$phase" != "Pending" ]; then
    echo "AutoscalingRunnerSet phase: $phase"
    break
  fi
  sleep 5
done

echo
oc get autoscalingrunnerset -n "$NAMESPACE"
oc get autoscalinglistener -A
echo
echo "With minRunners: 0 no runner pods appear until a job is queued -- that is expected."
echo "Confirm registration at: Settings -> Actions -> Runners -> Runner groups"

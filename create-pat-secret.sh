#!/usr/bin/env bash
#
# Create (or rotate) the GitHub PAT secret for the PAT-authenticated ARC
# instance (arc-runners-pat). The controller polls for it, so applying it is
# enough -- no Argo CD sync or restart needed.
#
# PAT permissions for an org-level scale set:
#   fine-grained : Organization -> Self-hosted runners: Read and write
#                  (resource owner = the org; org may require approval)
#   classic      : admin:org
#
# The PAT is read from $GITHUB_PAT or prompted for (hidden). It is never
# passed on a command line, so it does not show up in `ps` or shell history.
#
# Usage:
#   ./create-pat-secret.sh
#   GITHUB_PAT=... ./create-pat-secret.sh     # non-interactive
#
set -euo pipefail

NAMESPACE="${NAMESPACE:-arc-runners-pat}"
RUNNER_SET="${RUNNER_SET:-arc-runners-pat}"
SECRET_NAME="${SECRET_NAME:-arc-github-pat}"
ORG="${ORG:-oladapooloyede-org}"

die() { echo "error: $*" >&2; exit 1; }

command -v oc >/dev/null 2>&1 || die "oc not found on PATH"
command -v curl >/dev/null 2>&1 || die "curl not found on PATH"
oc whoami >/dev/null 2>&1 || die "not logged in to a cluster -- run 'oc login' first"
oc get namespace "$NAMESPACE" >/dev/null 2>&1 \
  || die "namespace $NAMESPACE does not exist yet -- has Argo CD synced arc-runners-pat?"

if [ -z "${GITHUB_PAT:-}" ]; then
  [ -t 0 ] || die "GITHUB_PAT is not set and stdin is not a terminal"
  read -r -s -p "GitHub PAT for $ORG: " GITHUB_PAT
  echo
fi
[ -n "$GITHUB_PAT" ] || die "empty PAT"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
chmod 700 "$workdir"
printf '%s' "$GITHUB_PAT" > "$workdir/github_token"
printf 'Authorization: Bearer %s\n' "$GITHUB_PAT" > "$workdir/auth-header"
unset GITHUB_PAT

# Same permission the listener needs: list the org's self-hosted runners.
echo "checking the PAT against github.com/$ORG..."
status="$(curl -sS -o "$workdir/resp" -w '%{http_code}' \
  -H @"$workdir/auth-header" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "https://api.github.com/orgs/$ORG/actions/runners?per_page=1")"
case "$status" in
  200) echo "PAT can manage self-hosted runners in $ORG" ;;
  401) die "GitHub rejected the PAT (401) -- expired or mistyped?" ;;
  403|404) die "PAT lacks access to $ORG runners ($status). Needs 'Self-hosted runners: Read and write' (fine-grained, owner $ORG) or admin:org (classic)." ;;
  *) die "unexpected HTTP $status from GitHub: $(head -c 300 "$workdir/resp")" ;;
esac

echo
echo "cluster   : $(oc whoami --show-server)"
echo "namespace : $NAMESPACE"
echo "secret    : $SECRET_NAME"
echo

oc create secret generic "$SECRET_NAME" \
  --namespace "$NAMESPACE" \
  --from-file=github_token="$workdir/github_token" \
  --dry-run=client -o yaml | oc apply -f -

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
oc get autoscalingrunnerset -n "$NAMESPACE"
echo
echo "Use it with:  runs-on: $RUNNER_SET"

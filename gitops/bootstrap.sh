#!/usr/bin/env bash
#
# Bootstrap GitOps (OpenShift GitOps / Argo CD) management of the ARC and
# plain-Deployment runners. After this, git is the source of truth: changes
# merged to main are synced to the cluster automatically.
#
# Steps (each is idempotent, so the script is safe to re-run):
#   1. install the OpenShift GitOps operator, wait for Argo CD
#   2. switch Argo CD to annotation-based resource tracking
#   3. grant Argo CD cluster-admin, register the ARC OCI chart repo
#   4. create a read-only deploy key for this private repo and register it
#   5. apply the root app (gitops/bootstrap/root-app.yaml)
#   6. create the arc-github-app Secret in arc-runners and gh-runners
#      (via ../create-secret.sh) and the arc-github-pat Secret in
#      arc-runners-pat (via ../create-pat-secret.sh) -- never stored in git
#
# Needs: cluster-admin (oc), gh logged in with admin on the repo, ssh-keygen.
#
# Usage:
#   gitops/bootstrap.sh
#   PRIVATE_KEY=/path/to/app.pem gitops/bootstrap.sh
#
set -euo pipefail

REPO="${REPO:-oladapooloyede-org/arc-openshift-setup}"
REPO_URL="git@github.com:${REPO}.git"
ARGO_NS=openshift-gitops
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

wait_until() {  # wait_until <seconds> <description> <command...>
  local timeout="$1" what="$2"; shift 2
  local deadline=$(( $(date +%s) + timeout ))
  until "$@" >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$deadline" ] || die "timed out after ${timeout}s waiting for $what"
    sleep 5
  done
}

command -v oc >/dev/null 2>&1 || die "oc not found on PATH"
command -v gh >/dev/null 2>&1 || die "gh not found on PATH"
command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen not found on PATH"
oc whoami >/dev/null 2>&1 || die "not logged in to a cluster -- run 'oc login' first"
oc auth can-i '*' '*' --all-namespaces >/dev/null 2>&1 || die "cluster-admin is required"
gh auth status >/dev/null 2>&1 || die "not logged in to GitHub -- run 'gh auth login' first"

echo "cluster : $(oc whoami --show-server)"
echo "repo    : $REPO_URL"

step "1. OpenShift GitOps operator"
oc apply -f "$HERE/bootstrap/gitops-operator.yaml"
wait_until 600 "the ArgoCD CRD" oc get crd argocds.argoproj.io
wait_until 600 "the openshift-gitops ArgoCD instance" oc get argocd openshift-gitops -n "$ARGO_NS"
wait_until 600 "the Argo CD server" oc rollout status deploy/openshift-gitops-server -n "$ARGO_NS" --timeout=5s

step "2. Annotation-based resource tracking"
# ARC copies the scale set's labels onto the runner pods and runner sets it
# creates. With label tracking, Argo CD would treat those as stray members of
# the arc-runners app and prune them -- killing runners mid-job. Annotation
# tracking ignores copied annotations whose ID does not match the resource.
oc patch argocd openshift-gitops -n "$ARGO_NS" --type merge \
  -p '{"spec":{"resourceTrackingMethod":"annotation"}}'

step "3. Argo CD permissions and the ARC chart repository"
oc apply -f "$HERE/bootstrap/argocd-cluster-admin.yaml"
oc apply -f "$HERE/bootstrap/ghcr-helm-repo.yaml"

step "4. Deploy key for $REPO"
REPO_SECRET=repo-arc-openshift-setup
if oc get secret "$REPO_SECRET" -n "$ARGO_NS" >/dev/null 2>&1; then
  echo "repository secret $REPO_SECRET already exists; keeping it"
else
  keydir="$(mktemp -d)"
  trap 'rm -rf "$keydir"' EXIT
  title="argocd $(oc whoami --show-server | sed -E 's#https://api\.([^.:]+).*#\1#')"
  ssh-keygen -q -t ed25519 -N "" -C "$title" -f "$keydir/id"
  # Deploy keys are read-only unless --allow-write is given.
  gh repo deploy-key add "$keydir/id.pub" --repo "$REPO" --title "$title"
  oc create secret generic "$REPO_SECRET" -n "$ARGO_NS" \
    --from-literal=type=git \
    --from-literal=url="$REPO_URL" \
    --from-file=sshPrivateKey="$keydir/id"
  oc label secret "$REPO_SECRET" -n "$ARGO_NS" argocd.argoproj.io/secret-type=repository
  echo "added read-only deploy key '$title'"
fi

step "5. Root application"
oc apply -f "$HERE/bootstrap/root-app.yaml"

step "6. GitHub App secrets (not stored in git)"
wait_until 300 "namespace arc-runners" oc get namespace arc-runners
wait_until 300 "namespace gh-runners" oc get namespace gh-runners
for ns in arc-runners gh-runners; do
  if oc get secret arc-github-app -n "$ns" >/dev/null 2>&1; then
    echo "$ns: arc-github-app already exists; keeping it"
  else
    wait_ars=1; [ "$ns" = arc-runners ] || wait_ars=0
    NAMESPACE="$ns" WAIT_FOR_ARS="$wait_ars" "$ROOT/create-secret.sh"
  fi
done

# PAT instance. Prompts for the PAT unless GITHUB_PAT is set; skipped (with a
# reminder) when neither is possible, e.g. in CI.
wait_until 300 "namespace arc-runners-pat" oc get namespace arc-runners-pat
if oc get secret arc-github-pat -n arc-runners-pat >/dev/null 2>&1; then
  echo "arc-runners-pat: arc-github-pat already exists; keeping it"
elif [ -n "${GITHUB_PAT:-}" ] || [ -t 0 ]; then
  "$ROOT/create-pat-secret.sh"
else
  echo "arc-runners-pat: no PAT available -- run ./create-pat-secret.sh later"
fi

step "Status"
oc get applications.argoproj.io -n "$ARGO_NS"

# Releases installed earlier with `helm install` keep their release records.
# Argo CD now owns the resources; the records only matter if someone runs
# helm again, which would fight Argo CD.
leftover="$(oc get secret -A -l owner=helm -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.labels.name}{"\n"}{end}' 2>/dev/null \
  | grep -E '^(arc-system/arc-system|arc-runners/arc-runners)$' | sort -u || true)"
if [ -n "$leftover" ]; then
  echo
  echo "Helm release records still exist for:"
  echo "$leftover" | sed 's/^/  /'
  echo "Once those Applications show Synced/Healthy, remove the records (NOT helm uninstall,"
  echo "which deletes the resources Argo CD now manages):"
  echo "$leftover" | while IFS=/ read -r ns name; do
    echo "  oc delete secret -n $ns -l owner=helm,name=$name"
  done
fi

echo
echo "Argo CD UI: https://$(oc get route openshift-gitops-server -n "$ARGO_NS" -o jsonpath='{.spec.host}')"

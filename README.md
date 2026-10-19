# ARC self-hosted runners on OpenShift

Actions Runner Controller (`gha-runner-scale-set` 0.15.0) running org-level
ephemeral runners for `oladapooloyede-org` on OpenShift.

## Layout

| Path | Purpose |
| --- | --- |
| `create-secret.sh` | Creates/rotates the GitHub App secret the controller reads. Idempotent. |
| `scc.yaml` | The `github-arc` SecurityContextConstraint and its ClusterRole. |
| `values-kubernetes-mode.yaml` | **Live** Helm values for the runner scale set. |
| `values-novolume.yaml` | Reference only — the `kubernetes-novolume` attempt that fails. Do not apply. |
| `.github/workflows/arc-smoke-test.yml` | Reference only — earlier two-stage smoke test, kept for comparison. |

The validation workflow that actually exercises the runners lives in a separate
repo: [oladapooloyede-org/arc-runner-test](https://github.com/oladapooloyede-org/arc-runner-test).

The GitHub App private key is **not** in this repo and must never be committed
(`*.pem` is gitignored). `create-secret.sh` reads it from a path on disk.

## Current deployment

| | |
| --- | --- |
| Cluster | `api.cluster-m86lh.dyn.redhatworkshops.io:6443` |
| Controller | `arc-system` ns, release `arc-system` |
| Runners | `arc-runners` ns, release `arc-runners` |
| `runs-on` label | `arc-runners` (the Helm release name) |
| Container mode | `kubernetes`, RWX work volume on `ocs-external-storagecluster-cephfs` |
| Scaling | `minRunners: 2` (warm pool), `maxRunners: 20` |
| Helm revision | 4 — values in `values-kubernetes-mode.yaml` |
| Runner SA | `arc-runners-gha-rs-kube-mode` |
| SCC | custom `github-arc`, pins uid 1001, allows gid 123 and 1001 |
| Controller SA | `arc-system-gha-rs-controller-1` (note the `-1`) |
| Auth | GitHub App 5384273, installation 173114391 |

## Rebuild from scratch

Order matters: the SCC must exist before any runner pod is created, and the
runner ServiceAccount referenced in step 4 only exists after step 3.

**1. SCC and ClusterRole** (needs cluster-admin):

```bash
oc apply -f scc.yaml
```

**2. Controller:**

```bash
helm install arc-system -n arc-system --create-namespace \
  --set serviceAccount.name=arc-system-gha-rs-controller \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller
```

Now check which ServiceAccount the controller *actually* runs as. On this
cluster it came out as `arc-system-gha-rs-controller-1` despite the name passed
above — the Deployment name and the ServiceAccount name differ:

```bash
oc get deploy -n arc-system \
  -o jsonpath='{.items[*].spec.template.spec.serviceAccountName}'
```

Put that exact string into `values-kubernetes-mode.yaml` under
`controllerServiceAccount.name` before continuing. If it is wrong, the runner
chart writes the wrong subject into the `arc-runners-gha-rs-manager`
RoleBinding, and the controller silently cannot read secrets in `arc-runners`:
EphemeralRunners get created but pods never do.

**3. Runner scale set:**

```bash
helm install arc-runners -n arc-runners --create-namespace \
  -f values-kubernetes-mode.yaml \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set
```

The release name is the `runs-on` label, so this is what makes
`runs-on: arc-runners` resolve.

**4. Bind the SCC to the runner ServiceAccount** (created by step 3):

```bash
oc policy add-role-to-user system:openshift:scc:github-arc \
  -z arc-runners-gha-rs-kube-mode -n arc-runners
```

**5. GitHub App credentials:**

```bash
./create-secret.sh
```

Easy to forget, and the failure is opaque: without the secret the controller
cannot register the scale set with GitHub, so the `AutoscalingRunnerSet` sits
in `Pending` with no listener and no events.

**6. Verify:**

```bash
oc get autoscalingrunnerset -n arc-runners   # PHASE should be Running
oc get pods -n arc-system                    # controller + listener pods
oc get pods -n arc-runners                   # minRunners warm pods
```

## Changing the configuration

Edit `values-kubernetes-mode.yaml`, then re-apply with `upgrade` (same chart
version, so no reinstall needed):

```bash
helm upgrade arc-runners -n arc-runners \
  -f values-kubernetes-mode.yaml \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set
```

Minor *chart* version bumps are different — those can change CRDs and may
require uninstall/reinstall rather than upgrade.

## Notes

- The private key is never copied into this repo. `create-secret.sh` reads it
  from `~/Downloads` by default; override with `PRIVATE_KEY=/path/to/app.pem`.
- GitHub App permissions for an **org-level** scale set: Repository →
  Metadata (read), Organization → Self-hosted runners (read/write).
  `Administration: read/write` is only needed for repo-level scale sets.
- Every job must declare `container:` because
  `ACTIONS_RUNNER_REQUIRE_JOB_CONTAINER=true`. Disabling that check would grant
  runner pods direct API access to create pods and read secrets.
- `docker build` does not work — there is no daemon. Use Buildah or Kaniko.
- `kubernetes-novolume` was tried first and failed inside the container hook
  with the generic "Executing the custom container implementation failed"
  ([#423](https://github.com/actions/runner-container-hooks/issues/423)).
  Classic `kubernetes` mode on CephFS works; do not switch back.
- The SCC must allow **two** gids: 123 for the runner pod and 1001 for the
  hook-created workflow pod. Allowing only 123 lets runners start but fails
  every job at workflow-pod admission.
- `controllerServiceAccount.name` is `arc-system-gha-rs-controller-1` — note
  the `-1`. The Deployment is named without it, but the ServiceAccount it runs
  as has it. Getting this wrong leaves EphemeralRunners created but no pods.
- Jobs cannot `apt-get`/`dnf install`; the SCC pins uid 1001. Use an image that
  already ships what you need (UBI for curl, etc).
- Runners are ephemeral by design: one job per pod, then pod and PVC are
  deleted. `minRunners` keeps a warm *pool* — individual pods are still
  replaced after every job.
- A GitHub **Re-run** replays the workflow at that run's original commit, not
  `main`. After pushing a fix, start a fresh run instead.

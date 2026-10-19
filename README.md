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
| SCC | custom `github-arc`, pins uid 1001 / gid 123 |
| Auth | GitHub App 5384273, installation 173114391 |

## Rebuild from scratch

1. Apply the `github-arc` SCC and the `system:openshift:scc:github-arc` ClusterRole.
2. Install the controller:
   ```bash
   helm install arc-system -n arc-system --create-namespace \
     --set serviceAccount.name=arc-system-gha-rs-controller \
     oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller
   ```
3. Install the scale set with `values.yaml` (`containerMode.type: kubernetes-novolume`,
   `githubConfigSecret: arc-github-app`, runner securityContext 1001/123).
4. Bind the SCC to the runner service account:
   ```bash
   oc policy add-role-to-user system:openshift:scc:github-arc \
     -z arc-runners-gha-rs-kube-mode -n arc-runners
   ```
5. Run `./create-secret.sh`.

Step 5 is the one that was missed originally: without the secret the controller
cannot register the scale set with GitHub, so the `AutoscalingRunnerSet` sits in
`Pending` with no listener and no events.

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

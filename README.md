# ARC self-hosted runners on OpenShift

Actions Runner Controller (`gha-runner-scale-set` 0.15.0) running org-level
ephemeral runners for `oladapooloyede-org` on OpenShift.

## Layout

| Path | Purpose |
| --- | --- |
| `create-secret.sh` | Creates/rotates the GitHub App secret the controller reads. Idempotent. |
| `scc.yaml` | The `github-arc` SecurityContextConstraint and its ClusterRole. |
| `values-kubernetes-mode.yaml` | **Live** Helm values for the runner scale set. |
| `values-pat.yaml` | Helm values for the second, **PAT-authenticated** scale set (`arc-runners-pat`), run by the shared `arc-system` controller. See [PAT scale set](#second-arc-scale-set-pat-authenticated). |
| `create-pat-secret.sh` | Validates a GitHub PAT and stores it as the `arc-github-pat` Secret. |
| `values-novolume.yaml` | Reference only — the `kubernetes-novolume` attempt that fails. Do not apply. |
| `plain-deployment/` | Alternative: plain Kubernetes Deployment of runners, no ARC. See [below](#alternative-plain-deployment-no-arc). |
| `.github/workflows/plain-smoke-test.yml` | Smoke test for the plain-Deployment runners (manual trigger). |
| `.github/workflows/arc-smoke-test.yml` | Reference only — earlier two-stage smoke test, kept for comparison. |
| `build-cache.yaml` | Persistent `arc-build-cache` PVC plus the container hook template that mounts it at `/cache` in every workflow pod. |
| `.github/workflows/springboot-hello.yml` | Builds, tests and deploys `springboot-hello/` to the `hello-app` namespace. Maven repo cached on `/cache`. |
| `springboot-hello/` | Spring Boot hello-world app (Java 21, Maven). |
| `create-deploy-secret.sh` | Creates the hello-app deployer ServiceAccount and stores its token, API URL and CA as GitHub secrets. |
| `gitops/` | Argo CD (OpenShift GitOps) management of both ARC and the plain Deployment. See [GitOps installation](#gitops-installation). |
| `deploy/` | Deployer ServiceAccount/RBAC, BuildConfig/Service/Route, Deployment template, and Dockerfile for the hello app. |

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

**6. Persistent build cache** (before the runner pods need it — runner pods
cannot start if the `arc-hook-template` ConfigMap is missing, so if step 3 ran
first they stay in `ContainerCreating` until this is applied):

```bash
oc apply -f build-cache.yaml
```

**7. Verify:**

```bash
oc get autoscalingrunnerset -n arc-runners   # PHASE should be Running
oc get pods -n arc-system                    # controller + listener pods
oc get pods -n arc-runners                   # minRunners warm pods
```

## Spring Boot hello-world workflow

`.github/workflows/springboot-hello.yml` runs on `arc-runners` in two jobs:

1. **build** (`maven:3.9-eclipse-temurin-21`): `mvn verify` with
   `-Dmaven.repo.local=/cache/m2/repository`, then uploads `app.jar`.
2. **deploy** (`quay.io/openshift/origin-cli`, `main` only): applies
   `deploy/hello-app.yaml`, runs a binary Docker build on the cluster (the
   runner has no Docker daemon), rolls out the Deployment pinned to the new
   image digest, and curls the Route.

**Caching.** Runner work volumes are deleted with their runner after every job,
so the cache lives on a separate PVC (`arc-build-cache`, RWX CephFS). The
runner reads `ACTIONS_RUNNER_CONTAINER_HOOK_TEMPLATE`, and the container hook
merges that template into every workflow pod it creates, mounting the PVC at
`/cache`. `container.volumes` in a workflow file does not do this in
`kubernetes` mode. The first run downloads all dependencies; later runs reuse
them. The build logs the cache size before and after so you can see the reuse.
`springboot-hello/.mvn/maven.config` enables Maven's file locking because
concurrent jobs share the same volume.

**One-time setup:**

```bash
oc apply -f build-cache.yaml        # if not done during rebuild
helm upgrade arc-runners -n arc-runners --version 0.15.1 -f values-kubernetes-mode.yaml \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set
```

Then create the deployer credentials and store them as repo secrets
(`OPENSHIFT_SERVER`, `OPENSHIFT_TOKEN`, `OPENSHIFT_CA`) in one step:

```bash
./create-deploy-secret.sh
```

The token belongs to the `github-deployer` ServiceAccount in `hello-app` and
does not expire. Re-run the script only when the cluster is rebuilt, or with
`ROTATE=1` to invalidate the old token and issue a new one. Before saving
anything, it checks that the token and CA work for login. `OPENSHIFT_CA` is
required because the API certificate is self-signed by the cluster; the
workflow verifies TLS against it instead of skipping verification.

To clear the cache, wait until no jobs are running, then
`oc delete pvc arc-build-cache -n arc-runners && oc apply -f build-cache.yaml`.

## GitOps installation

`gitops/` puts both runner setups under OpenShift GitOps (Argo CD). After the
one-time bootstrap, git is the source of truth: anything merged to `main` is
synced to the cluster, and manual drift is reverted (`selfHeal`).

```
gitops/
  bootstrap.sh                    one-time setup, idempotent
  bootstrap/
    gitops-operator.yaml          OpenShift GitOps operator (channel latest)
    argocd-cluster-admin.yaml     lets Argo CD create SCCs, CRDs, namespaces
    ghcr-helm-repo.yaml           ARC charts as an OCI Helm repo
    root-app.yaml                 app of apps -> gitops/apps/
  apps/
    cluster-config.yaml           scc.yaml                          (wave -2)
    arc-system.yaml               controller chart 0.15.1           (wave -1)
    arc-runners.yaml              scale set chart 0.15.1 + values-kubernetes-mode.yaml
                                  + build-cache.yaml + SCC RoleBinding
    plain-runners.yaml            plain-deployment/ (kustomize)
    arc-runners-pat.yaml          PAT scale set + values-pat.yaml + cache + SCC binding
                                  (reconciled by the same arc-system controller)
  manifests/
    arc-runners/                  SCC RoleBinding (declarative rebuild step 4)
    arc-runners-pat/              SCC RoleBinding, cache PVC + hook template
```

The apps use the same files as the manual instructions above
(`values-kubernetes-mode.yaml`, `build-cache.yaml`, `scc.yaml`,
`plain-deployment/`), so there is one copy of each configuration.

**Install** (cluster-admin, `gh` with admin on this repo):

```bash
gitops/bootstrap.sh
# or: PRIVATE_KEY=/path/to/app.pem gitops/bootstrap.sh
```

It installs the operator, switches Argo CD to annotation tracking, adds a
**read-only deploy key** to this repo (the repo is private), applies the root
app, then runs `create-secret.sh` for `arc-runners` and `gh-runners` if the
`arc-github-app` Secret is missing. That Secret holds the App private key, so it
is the one piece that never goes into git.

**Annotation tracking is required.** ARC copies the scale set's labels onto the
runner pods and EphemeralRunnerSets it creates. With Argo CD's label tracking
those look like stray members of the `arc-runners` app and get pruned, killing
runners mid-job. `bootstrap.sh` sets `resourceTrackingMethod: annotation`.

**Taking over the existing Helm installs.** Argo CD renders the same charts
and values, and the result matches the live Helm manifests exactly, so the
first sync adopts the resources without changing them. Afterwards, delete the
Helm release records so nobody runs `helm upgrade` against Argo CD. Use
`oc delete secret`, **not** `helm uninstall`, which would delete the
resources:

```bash
oc delete secret -n arc-system  -l owner=helm,name=arc-system
oc delete secret -n arc-runners -l owner=helm,name=arc-runners
```

**Day 2 under GitOps.** Edit the file and merge to `main`; do not use
`helm upgrade`, `oc apply` or `oc scale`, which `selfHeal` reverts:

| Change | Edit |
| --- | --- |
| Runner scale set values | `values-kubernetes-mode.yaml` |
| ARC chart version | `targetRevision` in all three ARC apps: `arc-system`, `arc-runners`, `arc-runners-pat` |
| Plain runner replicas, labels, scripts | `plain-deployment/` |
| SCC | `scc.yaml` |
| PAT scale set values | `values-pat.yaml` |
| Rotate the GitHub App key | still `./create-secret.sh` (not in git) |
| Rotate the PAT | still `./create-pat-secret.sh` (not in git) |

```bash
oc get applications.argoproj.io -n openshift-gitops   # SYNC/HEALTH per app
```

Not managed by GitOps: the `arc-github-app` Secrets, the hello-app deployer
credentials (`create-deploy-secret.sh`), and the Spring Boot app itself, which
its workflow deploys. Deleting an Application leaves its resources in place
(no `resources-finalizer`), so removing a file from `gitops/apps/` cannot wipe
the ARC CRDs and every runner with them.

## Second ARC scale set (PAT-authenticated)

A second runner scale set, authenticated with a GitHub **personal access
token** instead of the GitHub App, in its own namespace. It shares the
`arc-system` controller with `arc-runners`, and is managed only through
GitOps; there are no manual Helm steps for it.

| | App scale set | PAT scale set |
| --- | --- | --- |
| Controller | `arc-system` | `arc-system` (shared) |
| Runners / `runs-on` | `arc-runners` | `arc-runners-pat` |
| Credentials | `arc-github-app` (`create-secret.sh`) | `arc-github-pat` (`create-pat-secret.sh`) |
| Values | `values-kubernetes-mode.yaml` | `values-pat.yaml` |
| Scaling | 2–20, warm pool | 0–10, scale from zero |
| Build cache | `arc-build-cache` in `arc-runners` | its own `arc-build-cache` in `arc-runners-pat` |

**One controller, many scale sets.** `arc-system` has no
`watchSingleNamespace`, so it reconciles every AutoscalingRunnerSet in the
cluster. Each scale set brings its own credentials Secret. The runner chart
binds the controller's ServiceAccount (`controllerServiceAccount` in the
values file) to a manager Role in that namespace, so the controller can read
it. Adding a third scale set takes only another values file and app; no new
controller is needed.

**PAT permissions** (org-level scale set):

- fine-grained: resource owner `oladapooloyede-org`, Organization →
  **Self-hosted runners: Read and write**. The org may need to approve it.
- classic: `admin:org`.

PATs expire. When one does, the listener can no longer reach GitHub, so jobs
for `arc-runners-pat` stay queued. That is the main trade-off against the
App, whose tokens are minted automatically.

**Install / rotate:** once Argo CD has created the `arc-runners-pat`
namespace, run:

```bash
./create-pat-secret.sh            # prompts for the PAT (hidden input)
```

The script checks the PAT against the org's runners API before storing it,
and never passes the token on a command line.

**Use it:**

```yaml
jobs:
  build:
    runs-on: arc-runners-pat
    container:
      image: ubuntu:24.04       # required, as with arc-runners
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

## Alternative: plain Deployment (no ARC)

`plain-deployment/` runs self-hosted runners as an ordinary Deployment, with no
controller, CRDs or Helm. Use it when ARC can't be installed (no cluster-admin
for CRDs) or you want the simplest possible setup. ARC remains the primary path;
the two can run side by side.

How it works: each pod has two containers sharing an in-memory `emptyDir`.

- `token-refresher` (UBI 9) signs a JWT with the GitHub App key, swaps it for
  an installation token, then mints an org **registration** token and
  **removal** token. It does this every 30 min; the tokens last 1 hour.
- `runner` (`ghcr.io/actions/actions-runner`) registers with `--ephemeral`,
  runs one job, deletes `_work` and the registration files, then registers
  again. A `preStop` hook removes the runner from GitHub when the pod is
  deleted.

It reuses the GitHub App, the `arc-github-app` secret layout and the
`github-arc` SCC. The App permissions are the same as for ARC.

| | ARC (`arc-runners`) | Plain Deployment (`gh-runners`) |
| --- | --- | --- |
| `runs-on` | `arc-runners` | `[self-hosted, openshift-plain]` |
| Scaling | autoscaled on queued jobs, 2–20 | fixed `replicas`, scale by hand |
| Isolation | new pod + PVC per job | same pod is reused; only `_work` is wiped between jobs |
| Job `container:` | required | **not supported** (no Docker, no container hook) |
| Runner K8s API access | via container hook | none (`automountServiceAccountToken: false`) |

### Deploy

**1. SCC** (needs cluster-admin; skip if ARC is already installed):

```bash
oc apply -f scc.yaml
```

**2. Namespace and GitHub App secret.** The secret must exist before the
pods start, or they wait in `ContainerCreating`:

```bash
oc apply -f plain-deployment/namespace.yaml
NAMESPACE=gh-runners WAIT_FOR_ARS=0 ./create-secret.sh
```

**3. ServiceAccount, SCC binding, scripts ConfigMap and Deployment:**

```bash
oc apply -k plain-deployment/
```

`rbac.yaml` binds `system:openshift:scc:github-arc` to the `gh-runner`
ServiceAccount, the same thing `oc policy add-role-to-user` does. The
RoleBinding and the Deployment go in together, so the pods are admitted under
`github-arc` the first time.

**4. Verify:**

```bash
oc get pods -n gh-runners                          # 2/2 Running per replica
oc logs -n gh-runners deploy/gh-runner -c token-refresher   # "tokens refreshed"
oc logs -n gh-runners deploy/gh-runner -c runner            # "Listening for Jobs"
```

The runners should appear under org **Settings → Actions → Runners**, named
after their pods.

Then run **Actions → Plain Runner Smoke Test → Run workflow** in this repo
(`.github/workflows/plain-smoke-test.yml`). It checks that:

| Job | Validates |
| --- | --- |
| `identity` | The job landed on a `gh-runner-*` pod. uid/gid are 1001/123 (SCC), no ServiceAccount token is mounted, and outbound HTTPS works. |
| `parallel` | 2 overlapping jobs, so both replicas take work. |
| `checkout` | `actions/checkout@v4` and workspace writes as uid 1001. |
| `wipe` | `_work` is empty when the next job starts. Leftovers in `/tmp` only raise a warning. |

That is 5 jobs on 2 replicas, so at least one pod has to take a second job.
If jobs sit in **Queued** after the first two finish, the re-register loop in
`runner.sh` is broken. The `wipe` check is only strict when it lands on the
same pod as `checkout`. Run it with `--replicas=1` to force that.

**5. Use it in a workflow.** Jobs run directly in the runner container, so
leave out `container:`:

```yaml
jobs:
  build:
    runs-on: [self-hosted, openshift-plain]
    steps:
      - uses: actions/checkout@v4
      - run: ./build.sh
```

### Operate

```bash
# Scale
oc scale deploy/gh-runner -n gh-runners --replicas=5

# Change org, labels, group, resources: edit plain-deployment/deployment.yaml, then
oc apply -k plain-deployment/
# Script changes create a new ConfigMap name (kustomize hash suffix), which
# rolls the pods automatically.

# Rotate the GitHub App key
NAMESPACE=gh-runners WAIT_FOR_ARS=0 PRIVATE_KEY=/path/to/new.pem ./create-secret.sh
oc rollout restart deploy/gh-runner -n gh-runners

# Tear down (preStop deregisters each runner)
oc delete -k plain-deployment/
```

### Caveats

- **Not isolated per job.** Only `_work` is wiped between jobs. Anything a
  job writes elsewhere (`/tmp`, `~/.cache`, the tool cache) is still there for
  the next job on that pod. Use ARC if jobs need a clean pod each time. The
  pod is reused because the kubelet applies CrashLoopBackOff to every
  container restart, exit 0 included, so exiting after each job would leave
  pods in backoff for up to 5 minutes.
- **No autoscaling.** Idle replicas cost their resource requests the whole
  time. You can put a KEDA `ScaledObject` (`github-runner` scaler) on the
  Deployment, but scale-down may then kill a pod that is mid-job.
- **Scale-down and rollouts can interrupt a job.** `preStop` deregisters the
  runner, and a running job gets up to `terminationGracePeriodSeconds` (300s)
  to finish before it is killed.
- If a pod is force-deleted and `preStop` doesn't run, it leaves an offline
  runner behind. GitHub removes offline ephemeral runners on its own after
  about a day, or you can remove them in the UI.
- Same SCC limits as ARC: uid 1001, no `apt-get`/`dnf install`, no
  `docker build`.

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

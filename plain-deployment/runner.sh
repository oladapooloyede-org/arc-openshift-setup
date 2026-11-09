#!/usr/bin/env bash
#
# Runner container entrypoint.
#
#   runner.sh             register --ephemeral, run one job, wipe, repeat
#   runner.sh deregister  preStop hook: remove this runner from GitHub
#
# Why loop instead of letting the container exit after each job: the kubelet
# applies CrashLoopBackOff to *every* restart, including exit 0, so short jobs
# would leave the pod sitting in backoff for up to 5 minutes between jobs.
set -euo pipefail
cd /home/runner

STOP_FLAG=/tmp/stopping
NAME="$(hostname)"   # pod name -- unique per replica

wait_for() { until [ -s "$1" ]; do echo "waiting for $1"; sleep 2; done; }

if [ "${1:-}" = deregister ]; then
  touch "$STOP_FLAG"
  wait_for /shared/remove-token
  # Fails (harmlessly) if a job is still running; the runner is ephemeral, so
  # GitHub drops it once that job ends.
  ./config.sh remove --token "$(cat /shared/remove-token)" || true
  exit 0
fi

while [ ! -e "$STOP_FLAG" ]; do
  rm -rf _work .runner .credentials .credentials_rsaparams
  wait_for /shared/registration-token

  ./config.sh --unattended --ephemeral --replace --disableupdate \
    --url "https://github.com/$GITHUB_ORG" \
    --token "$(cat /shared/registration-token)" \
    --name "$NAME" \
    --runnergroup "${RUNNER_GROUP:-Default}" \
    --labels "${RUNNER_LABELS:-openshift-plain}" \
    --work _work

  ./run.sh || echo "run.sh exited with $?"
done

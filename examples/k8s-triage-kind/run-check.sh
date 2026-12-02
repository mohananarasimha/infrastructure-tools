#!/usr/bin/env bash
# Live check of k8s-triage on kind-idp-local.
# One namespace, one pod. The only change between runs is the image tag.
#
#   run-check.sh good     # registry.k8s.io/pause:3.10
#   run-check.sh bad      # registry.k8s.io/pause:tag-does-not-exist-exp09
set -euo pipefail

MODE="${1:-}"
case "${MODE}" in
  good) IMAGE="registry.k8s.io/pause:3.10" ;;
  bad) IMAGE="registry.k8s.io/pause:tag-does-not-exist-exp09" ;;
  *) echo "Usage: $0 good|bad" >&2; exit 1 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
RESULTS="${SCRIPT_DIR}/results"
NS="exp09-triage"
CTX="kind-idp-local"
mkdir -p "${RESULTS}"

k() { kubectl --context "${CTX}" "$@"; }

cleanup() { k delete namespace "${NS}" --wait=false --ignore-not-found >/dev/null; }
trap cleanup EXIT

k delete namespace "${NS}" --ignore-not-found --wait=true >/dev/null
k create namespace "${NS}" >/dev/null
k -n "${NS}" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: pause
  labels:
    app: exp09-triage
spec:
  containers:
    - name: pause
      image: ${IMAGE}
EOF

deadline=$((SECONDS + 120))
reason=""
phase=""
while (( SECONDS < deadline )); do
  phase="$(k -n "${NS}" get pod pause -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  reason="$(k -n "${NS}" get pod pause -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)"
  if [[ "${MODE}" == "good" && "${phase}" == "Running" ]]; then
    break
  fi
  if [[ "${MODE}" == "bad" && ( "${reason}" == "ErrImagePull" || "${reason}" == "ImagePullBackOff" ) ]]; then
    break
  fi
  sleep 3
done

k -n "${NS}" get pod pause -o json | python3 -c '
import json, sys
pod = json.load(sys.stdin)
status = pod.get("status") or {}
containers = status.get("containerStatuses") or [{}]
state = (containers[0].get("state") or {})
waiting = state.get("waiting") or {}
running = state.get("running") or {}
print(json.dumps({
    "image": pod["spec"]["containers"][0]["image"],
    "phase": status.get("phase"),
    "waiting_reason": waiting.get("reason"),
    "waiting_message": (waiting.get("message") or "")[:300],
    "running": bool(running),
}))
' > "${RESULTS}/${MODE}-pod.json"

set +e
uv run --project "${REPO_ROOT}" k8s-triage inspect \
  --namespace "${NS}" --context "${CTX}" --format json --fail-on high \
  > "${RESULTS}/${MODE}.json" 2> "${RESULTS}/${MODE}.err"
code=$?
set -e
echo "${code}" > "${RESULTS}/${MODE}.exit"
echo "mode=${MODE} phase=${phase} reason=${reason} exit=${code}"

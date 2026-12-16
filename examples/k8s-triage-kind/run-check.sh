#!/usr/bin/env bash
# Live check of k8s-triage on kind-idp-local.
# One namespace, one pod per case. Each case changes one thing in the pod spec.
#
#   run-check.sh healthy             # pause:3.10, no fault
#   run-check.sh image-tag           # tag that does not exist        -> KT003
#   run-check.sh missing-configmap   # env from a ConfigMap not there -> KT004
#   run-check.sh crashloop           # container exits 1 on start    -> KT002
#   run-check.sh unschedulable       # requests 64 CPUs               -> KT005
set -euo pipefail

CASE="${1:-}"
PAUSE="registry.k8s.io/pause:3.10"
BUSYBOX="registry.k8s.io/e2e-test-images/busybox:1.36.1-1"
IMAGE="${PAUSE}"
EXTRA=""
case "${CASE}" in
  healthy) EXPECT="" ;;
  image-tag) EXPECT="KT003"; IMAGE="registry.k8s.io/pause:tag-does-not-exist" ;;
  missing-configmap)
    EXPECT="KT004"
    EXTRA='      env:
        - name: SETTING
          valueFrom:
            configMapKeyRef:
              name: app-settings
              key: setting'
    ;;
  crashloop)
    EXPECT="KT002"; IMAGE="${BUSYBOX}"
    EXTRA='      command: ["sh", "-c", "exit 1"]'
    ;;
  unschedulable)
    EXPECT="KT005"
    EXTRA='      resources:
        requests:
          cpu: "64"'
    ;;
  *) echo "Usage: $0 healthy|image-tag|missing-configmap|crashloop|unschedulable" >&2; exit 1 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
RESULTS="${SCRIPT_DIR}/results"
NS="k8s-triage-live"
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
  name: app
spec:
  containers:
    - name: app
      image: ${IMAGE}
${EXTRA}
EOF

# Wait for the state the case is meant to produce, then run the tool once.
expected_state() {
  case "${CASE}" in
    healthy) [[ "${state}" == Running/* ]] ;;
    image-tag) [[ "${state}" == */ErrImagePull/* || "${state}" == */ImagePullBackOff/* ]] ;;
    missing-configmap) [[ "${state}" == */CreateContainerConfigError/* ]] ;;
    crashloop) [[ "${state}" == */CrashLoopBackOff/* ]] ;;
    unschedulable) [[ "${state}" == *scheduled=False ]] ;;
  esac
}

deadline=$((SECONDS + 180))
state=""
while (( SECONDS < deadline )); do
  state="$(k -n "${NS}" get pod app -o json | python3 -c '
import json, sys
s = json.load(sys.stdin).get("status") or {}
cs = (s.get("containerStatuses") or [{}])[0]
waiting = ((cs.get("state") or {}).get("waiting") or {}).get("reason") or ""
sched = next((c["status"] for c in s.get("conditions") or [] if c["type"] == "PodScheduled"), "")
print("%s/%s/scheduled=%s" % (s.get("phase"), waiting or "-", sched))
')"
  if expected_state; then
    break
  fi
  sleep 3
done
if ! expected_state; then
  echo "Timed out waiting for case=${CASE}; last pod state=${state}" >&2
  exit 1
fi

k -n "${NS}" get pod app -o json | python3 -c '
import json, sys
pod = json.load(sys.stdin)
status = pod.get("status") or {}
cs = (status.get("containerStatuses") or [{}])[0]
waiting = (cs.get("state") or {}).get("waiting") or {}
print(json.dumps({
    "image": pod["spec"]["containers"][0]["image"],
    "phase": status.get("phase"),
    "waiting_reason": waiting.get("reason"),
    "waiting_message": (waiting.get("message") or "")[:300],
    "restart_count": cs.get("restartCount"),
    "pod_scheduled": next((c["status"] for c in status.get("conditions") or [] if c["type"] == "PodScheduled"), None),
}))
' > "${RESULTS}/${CASE}-pod.json"

set +e
uv run --project "${REPO_ROOT}" k8s-triage inspect \
  --namespace "${NS}" --context "${CTX}" --format json --fail-on high \
  > "${RESULTS}/${CASE}.json" 2> "${RESULTS}/${CASE}.err"
code=$?
set -e
echo "${code}" > "${RESULTS}/${CASE}.exit"
[[ -s "${RESULTS}/${CASE}.err" ]] || rm -f "${RESULTS}/${CASE}.err"

rules="$(python3 -c 'import json,sys; print(",".join(f["rule_id"] for f in json.load(open(sys.argv[1]))["findings"]))' "${RESULTS}/${CASE}.json")"
expected_code=1
if [[ "${CASE}" == "healthy" ]]; then
  expected_code=0
fi
echo "case=${CASE} state=${state} exit=${code} expected_exit=${expected_code} rules=[${rules}] expected=[${EXPECT}]"
[[ "${code}" == "${expected_code}" && "${rules}" == "${EXPECT}" ]]

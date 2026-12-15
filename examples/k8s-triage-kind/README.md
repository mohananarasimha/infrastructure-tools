# k8s-triage against a kind cluster

## QUESTION

The offline fixtures show which rule fires for each snapshot. Does the live collector, pointed at `kind`, report the same rule for a real pod in each of the common failure states, report nothing for a healthy pod, and avoid reporting a second rule for the same fault?

An earlier run (#10) checked one fault, a missing image tag. This run covers five cases.

## HYPOTHESIS

| Case | Change to the pod spec | Expected pod state | Expected report |
| --- | --- | --- | --- |
| `healthy` | none, `registry.k8s.io/pause:3.10` | Running | exit 0, no findings |
| `image-tag` | image `registry.k8s.io/pause:tag-does-not-exist` | `ErrImagePull` or `ImagePullBackOff` | exit 1, `KT003` only |
| `missing-configmap` | env from ConfigMap `app-settings`, which does not exist | `CreateContainerConfigError` | exit 1, `KT004` only |
| `crashloop` | busybox running `sh -c "exit 1"` | `CrashLoopBackOff` | exit 1, `KT002` only (`KT002` supersedes `KT008` for the same container) |
| `unschedulable` | requests 64 CPUs | Pending, `PodScheduled=False` | exit 1, `KT005` only |

## SETUP

- **Cluster:** `kind-idp-local`, Kubernetes v1.35.0, one control-plane node and one worker, both Ready.
- **Namespace:** `k8s-triage-live`, recreated for each case and deleted afterwards. One pod named `app`, one container named `app`.
- **Tool:** `k8s-triage inspect --namespace k8s-triage-live --context kind-idp-local --format json --fail-on high`.

[`run-check.sh`](run-check.sh) waits (up to 180 s) until the pod reaches the state its case is meant to produce, records the pod status, runs the tool once, and exits non-zero unless the reported `rule_id` list equals the expected one.

```bash
for c in healthy image-tag missing-configmap crashloop unschedulable; do
  ./examples/k8s-triage-kind/run-check.sh "$c"
done
```

## VARIABLE

The one field each case changes in the pod spec (image, env, command, or CPU request). Namespace, pod name, cluster and command line are the same.

## METRIC

The tool's exit code and the `rule_id` list in the JSON report. The pod's phase, waiting reason, restart count and `PodScheduled` condition are recorded next to each report.

## RESULT

Run on Dec 15.

| Case | Pod when the tool ran | Exit | Findings |
| --- | --- | --- | --- |
| `healthy` | Running | 0 | none (`total_findings` 0) |
| `image-tag` | Pending, `ErrImagePull` | 1 | one `KT003` HIGH |
| `missing-configmap` | Pending, `CreateContainerConfigError` | 1 | one `KT004` HIGH |
| `crashloop` | Running, waiting `CrashLoopBackOff`, 1 restart | 1 | one `KT002` HIGH |
| `unschedulable` | Pending, `PodScheduled=False` | 1 | one `KT005` HIGH |

`documents_scanned` was 3 in every report: the pod and the two nodes. Neither node produced `KT007`.

The finding messages:

- `KT003`: `Container 'app' failed to pull image 'registry.k8s.io/pause:tag-does-not-exist' (ErrImagePull). Detail: Failed to pull image ... not found`
- `KT004`: `Container 'app' failed container creation (CreateContainerConfigError). Detail: configmap "app-settings" not found`
- `KT002`: `Container 'app' is in CrashLoopBackOff (restarts=1, last_reason=Error, last_exit_code=1). Event: Back-off restarting failed container app ...`
- `KT005`: `Pod is Pending/Unschedulable (insufficient CPU/memory capacity; node taint/toleration mismatch). Evidence: 0/2 nodes are available: 1 Insufficient cpu, 1 node(s) had untolerated taint(s). ...`

Raw files: `results/<case>.json`, `results/<case>-pod.json` and `results/<case>.exit`.

## INTERPRETATION

- Each fault was reported as exactly one rule, and the healthy pod as none. The live path matched the offline fixtures for all four rules tested.
- The crash-looping pod's phase was `Running`. A check on pod phase alone would have called it healthy. The container's waiting reason is what identifies it.
- `KT005` reported two causes because the scheduler gave two: the worker had too little CPU, and the control-plane node has a taint the pod did not tolerate. Both are true on this cluster. Only the first is the fault this case introduced.
- The `KT002` finding came at the first back-off, with one restart, so `KT008` (three or more restarts) could not have fired yet. This run shows `KT002` firing early. It does not exercise the `KT002`-over-`KT008` dedup.

## LESSON

The common pod failures each leave a distinct, read-only trace in pod status and events: a waiting reason for image, config and crash faults, and a `PodScheduled=False` condition for scheduling. Triage can be done from those without logs or exec. When the scheduler reports several reasons, the tool repeats all of them. Picking the one that matters still needs a person.

## LIMITATIONS

- One cluster, one run per case. No private registry, no `imagePullSecrets`, no probe failure (`KT006`), no OOM kill (`KT001`), no node problem (`KT007`).
- The image-tag pod was still `ErrImagePull` when the tool ran; it did not wait for `ImagePullBackOff`.
- The crash loop was caught at 1 restart. Behavior after many restarts, where `KT008`'s dedup matters, was not measured live.
- `--fail-on high` was set. Every finding here was HIGH, so a MEDIUM-only result would still exit 0 and was not tested.

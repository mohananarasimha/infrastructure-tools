# k8s-triage against a kind cluster

## QUESTION

The offline fixtures already show that `KT003` fires on an `ImagePullBackOff` snapshot. Does the live collector, pointed at `kind`, report that rule for a pod whose image tag does not exist, and stay quiet for the same pod when the tag does exist?

## HYPOTHESIS

- `registry.k8s.io/pause:3.10` reaches Running. `k8s-triage inspect --fail-on high` exits 0 with no findings.
- `registry.k8s.io/pause:tag-does-not-exist-exp09` stays Pending in `ErrImagePull` or `ImagePullBackOff`. The same command exits 1 with one `KT003` finding for that pod, and no other rule.

## SETUP

- **Cluster:** `kind-idp-local`, Kubernetes v1.35.0. Both nodes were Ready. No non-Running pods before the runs.
- **Namespace:** `exp09-triage`, created for the run and deleted afterwards. One pod, named `pause`, one container.
- **Tool:** `k8s-triage inspect --namespace exp09-triage --context kind-idp-local --format json --fail-on high`.

[`run-check.sh`](run-check.sh) waits until the good pod is Running, or the bad pod's waiting reason is `ErrImagePull` or `ImagePullBackOff` (up to 120 s), then runs the tool.

```bash
./examples/k8s-triage-kind/run-check.sh good
./examples/k8s-triage-kind/run-check.sh bad
```

## VARIABLE

The image tag. Registry, repository, pod name, namespace, and command are the same.

## METRIC

The tool's exit code and the `rule_id` list in the JSON report. The pod's phase and waiting reason are recorded next to the report.

## RESULT

| Run | Image | Pod | Exit | Findings |
| --- | --- | --- | --- | --- |
| good | `registry.k8s.io/pause:3.10` | `Running` | 0 | none (`total_findings` 0, `passed` true) |
| bad | `registry.k8s.io/pause:tag-does-not-exist-exp09` | `Pending`, waiting reason `ErrImagePull` | 1 | one `KT003` HIGH |

The bad pod's kubelet message was: `failed to pull and unpack image "registry.k8s.io/pause:tag-does-not-exist-exp09": ... not found`.

The finding was:

- `rule_id`: `KT003`
- `resource`: `Pod/exp09-triage/pause`
- `location`: `container/pause`
- `message`: `Container 'pause' failed to pull image 'registry.k8s.io/pause:tag-does-not-exist-exp09' (ErrImagePull). Detail: Error: ImagePullBackOff`

`documents_scanned` was 3 in both reports: the pod plus the two nodes (`len(pods) + len(nodes)`). Neither node produced `KT007`.

Raw files: [`results/good.json`](results/good.json), [`results/bad.json`](results/bad.json), and the matching `*-pod.json` and `*.exit` files.

## INTERPRETATION

The live path and the fixture path use the same analyzer. On this cluster it matched the kubelet: a missing tag is `KT003`, a running pause container is not. The parenthetical reason is the container waiting reason (`ErrImagePull`). The `Detail:` text is the latest pull event, which already said `ImagePullBackOff`. Those two strings disagree by one kubelet step, and the rule still fired because both reasons are in the image-pull set.

## LESSON

A live `ImagePull` failure is visible to a read-only list of pods and events, without logs. The tag is the whole fault. The report is only as current as the pod status and the events that have not expired.

## LIMITATIONS

- One cluster, one registry, one pod. No private registry, no `imagePullSecrets`, no `KT001`–`KT002` or probe rules in this run.
- The bad container was still `ErrImagePull` when the tool ran. The run did not wait for the container reason to become `ImagePullBackOff`.
- `--fail-on high` was set, so a future MEDIUM-only finding would still exit 0. This run had no MEDIUM findings either.

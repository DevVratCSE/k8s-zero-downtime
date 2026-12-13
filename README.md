# k8s-zero-downtime

Zero-downtime deploys and one-command rollback on Kubernetes, using Helm,
GitHub Actions and Argo CD (GitOps). It also compares this with the classic
"atomic symlink release" deploy on a single Linux server.

Everything runs on a laptop: a 3-node [kind](https://kind.sigs.k8s.io/) cluster, a small
FastAPI service called **release-probe**, and a k6 load test that **fails if a
single request fails during a rollout**.

[![ci](https://github.com/DevVratCSE/k8s-zero-downtime/actions/workflows/ci.yml/badge.svg)](https://github.com/DevVratCSE/k8s-zero-downtime/actions/workflows/ci.yml)

---

## The problem

"Rolling update" does not mean "zero downtime" by default. A Deployment with
default settings can still drop requests during a rollout:

- pods get traffic **before** the app is listening (no readiness probe),
- pods get **SIGTERM while the ingress still routes to them** (endpoint
  removal is eventually consistent),
- in-flight requests are **cut off** (short grace period, or the app ignores
  SIGTERM because a shell is PID 1),
- capacity **drops** during the rollout (`maxUnavailable > 0`),
- a **bad release** is rolled out everywhere, and rollback is a scramble.

This repository fixes each of these explicitly, and then measures the result
under load instead of assuming it.

## How it works

```mermaid
flowchart LR
    dev([git tag v1.2.0]) --> rel[GitHub Actions<br/>release.yml]
    pr([pull request]) --> ci[GitHub Actions<br/>ci.yml<br/>ruff, pytest, hadolint,<br/>helm lint, kubeconform, trivy]
    rel -->|build + push<br/>1.2.0, 1.2, sha-abc1234| ghcr[(GHCR<br/>release-probe image)]
    rel -->|PR: bump appVersion<br/>+ image.tag| git[(Git main<br/>charts/release-probe)]
    git -->|watch + sync<br/>prune, selfHeal| argo[Argo CD]

    subgraph kind["kind cluster (1 control-plane + 2 workers)"]
        argo --> deploy[Deployment<br/>maxSurge 1, maxUnavailable 0]
        helm[make deploy / make rollback<br/>helm upgrade / rollback] --> deploy
        ing[ingress-nginx] --> svc[Service] --> p1[pod v1] & p2[pod v1] & p3[pod v2]
        deploy -.-> p1 & p2 & p3
    end

    ghcr -.->|pull| p3
    k6[k6 in Docker<br/>constant 50 req/s<br/>http_req_failed == 0] --> ing
```

What happens to a pod being replaced:

```mermaid
sequenceDiagram
    participant K as kubelet
    participant E as Endpoints / ingress-nginx
    participant P as release-probe pod
    Note over K,P: new pod is Ready (readiness /readyz + minReadySeconds)
    K->>P: preStop: sleep 5
    K->>E: pod marked Terminating, removed from endpoints
    E-->>E: stop routing new requests to P (takes ~1-3 s)
    Note over P: still serving whatever arrives
    K->>P: SIGTERM (after preStop returns)
    P->>P: /readyz -> 503, keep serving for DRAIN_SECONDS (5)
    P->>P: stop accepting, finish in-flight (<= 15 s)
    P-->>K: exit 0 (well before terminationGracePeriodSeconds = 30)
```

| Problem | Fix in this repo | Where |
|---|---|---|
| Traffic before the app is ready | `readinessProbe` on `/readyz`, `startupProbe`, `minReadySeconds: 5` | [`deployment.yaml`](charts/release-probe/templates/deployment.yaml) |
| SIGTERM while still routed | `preStop: sleep 5` + app drains on SIGTERM | [`server.py`](app/release_probe/server.py) |
| In-flight requests cut | graceful uvicorn shutdown, budget 5 + 5 + 15 < 30 s | [`values.yaml`](charts/release-probe/values.yaml) |
| Signals not delivered | exec-form `ENTRYPOINT`, Python is PID 1 | [`Dockerfile`](Dockerfile) |
| Capacity drops | `maxUnavailable: 0`, `maxSurge: 1` | [`values.yaml`](charts/release-probe/values.yaml) |
| Node drains | PodDisruptionBudget + topology spread across nodes | [`pdb.yaml`](charts/release-probe/templates/pdb.yaml) |
| Bad release | never becomes Ready, so the rollout stalls; `make rollback` | [`rollback.sh`](cluster/scripts/rollback.sh) |
| Keep-alive races (502s) | app keep-alive 5 s > nginx upstream keep-alive 4 s | [`ingress-nginx-values.yaml`](cluster/ingress-nginx-values.yaml) |

## Repository layout

```
app/                    FastAPI service "release-probe" + pytest suite
Dockerfile              multi-stage, slim, non-root, read-only-rootfs friendly
charts/release-probe/   Helm chart (Deployment, Service, Ingress, HPA, PDB, ServiceMonitor)
cluster/                kind config, add-on values, make up/deploy/rollback/loadtest/down scripts
gitops/                 Argo CD Application (automated sync + selfHeal)
k6/rollout.js           constant-rate load test, threshold http_req_failed == 0
.github/workflows/      ci.yml (lint, test, scan) and release.yml (GHCR + chart bump PR)
docs/                   symlink deploy vs Kubernetes comparison + example script
hack/check_yaml.py      offline YAML sanity check (no helm needed)
```

## The service: release-probe

| Endpoint | Purpose |
|---|---|
| `GET /healthz` | Liveness. Always 200 while the process can serve, **including while draining**. |
| `GET /readyz` | Readiness. 200 when ready; 503 `draining` after SIGTERM, 503 `starting` during `STARTUP_DELAY_SECONDS`, 503 `forced-unready` if `FORCE_UNREADY=true`. |
| `GET /version` | `APP_VERSION`, `BUILD_SHA` and pod hostname, so you can see which version answered. |
| `GET /work?iterations=N` | Light CPU work (chained SHA-256, N ≤ 200000) for load tests. |
| `GET /metrics` | Prometheus metrics: request count/latency by path and status, in-flight, draining, build info. |

Configuration is by environment variable: `APP_VERSION`, `BUILD_SHA`, `PORT`,
`DRAIN_SECONDS` (5), `GRACEFUL_TIMEOUT_SECONDS` (20), `STARTUP_DELAY_SECONDS`
(0), `FORCE_UNREADY` (false), `LOG_LEVEL`, `ACCESS_LOG`.

## Prerequisites

| Tool | Needed for |
|---|---|
| [Docker](https://docs.docker.com/get-docker/) (running) | building images, kind nodes, k6 |
| [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation) | local cluster |
| [kubectl](https://kubernetes.io/docs/tasks/tools/) | everything cluster-side |
| [Helm](https://helm.sh/docs/intro/install/) 3.x | chart install, add-ons, rollback |
| [uv](https://docs.astral.sh/uv/) | local Python venv for tests (optional) |
| [k6](https://grafana.com/docs/k6/latest/set-up/install-k6/) | optional: `make loadtest` runs k6 in Docker, so a local install is not required |

Budget roughly 4 GB RAM for the cluster (about 6 GB with `PROMETHEUS=1`).
Port 80 on `127.0.0.1` must be free (ingress).

## Quick start

```bash
make venv test                 # unit + drain tests, no cluster needed

make up                        # kind (3 nodes) + ingress-nginx + Argo CD
make deploy VERSION=v1         # build, kind-load, helm upgrade --install, wait
curl -s http://localhost/version
make status                    # deployment, ReplicaSets, pods, helm history
```

Optional: `make up PROMETHEUS=1` also installs kube-prometheus-stack, and
`make deploy` then enables the chart's ServiceMonitor automatically.

## Demo walkthrough

**1. Deploy v1.**

```bash
make deploy VERSION=v1
```

**2. Roll out v2 under load.** `make loadtest` starts k6 (50 req/s for 90 s),
triggers the rollout 15 s in, and fails if even one request fails:

```bash
make loadtest ROLLOUT_VERSION=v2
```

Or drive it by hand in two terminals:

```bash
# terminal 1                          # terminal 2
make loadtest ROLLOUT=none            make deploy VERSION=v2
```

In a third terminal you can watch pods being replaced one by one:
`kubectl -n release-probe get pods -w`. The k6 summary includes a
`versions_seen` counter tagged by version, so you can see v1 and v2 both
answering during the handover.

**3. Ship a broken release.** `FORCE_UNREADY=true` builds a version whose
readiness probe never passes:

```bash
make deploy VERSION=v3-broken FORCE_UNREADY=true   # times out after 180 s
kubectl -n release-probe get pods                  # 1 new pod 0/1 Ready, 3 old pods serving
curl -s http://localhost/version                   # still v2
```

Because `maxUnavailable: 0`, no old pod is removed until a new one is Ready,
so the bad release never receives traffic and capacity never drops.

**4. Roll back with one command.**

```bash
make rollback                  # helm rollback to the previous revision, wait for rollout
make rollback REVISION=1       # or to a specific revision (see `make status`)
```

`helm rollback` writes a new revision with the old manifests, so the
Deployment goes back through a normal, probe-gated rolling update. Run
`make loadtest ROLLOUT=none` during the rollback to check it is also lossless.

**5. Clean up.** `make down`.

### GitOps mode (Argo CD)

`make deploy` uses Helm directly, which keeps the demo fast. The same chart can
be run the GitOps way:

```bash
make gitops        # applies gitops/application.yaml
kubectl -n argocd port-forward svc/argocd-server 8081:80   # UI on http://localhost:8081
```

Argo CD deploys `charts/release-probe` from `main` of this repository into the
`release-probe-gitops` namespace (separate from the Helm-managed one, so the
two never fight). With `selfHeal: true`, a manual `kubectl edit` is reverted.

- **Deploy**: push a tag `vX.Y.Z`. [`release.yml`](.github/workflows/release.yml)
  builds and pushes `ghcr.io/<owner>/release-probe:X.Y.Z` (also `X.Y` and
  `sha-<short>`), then opens a PR that sets `appVersion` and `image.tag` to
  `X.Y.Z`. Merging the PR is the deploy.
- **Rollback**: revert that PR. (Argo CD's own `argocd app rollback` needs
  auto-sync off, otherwise Git wins again on the next sync.)

The GHCR image must be public, or add an `imagePullSecret`, for the cluster
to pull it. PRs opened with the default `GITHUB_TOKEN` do not trigger CI; see
the note at the top of `release.yml`.

## CI/CD

| Workflow | Trigger | Jobs |
|---|---|---|
| [`ci.yml`](.github/workflows/ci.yml) | push to main, PRs | ruff + pytest; shellcheck; hadolint; `helm lint --strict`, `helm template` (default / dev / all features) + rollout-safety assertions + kubeconform (with a CRD schema catalog for ServiceMonitor and Application); image build, container smoke test (SIGTERM must exit 0), Trivy scan for fixable HIGH/CRITICAL |
| [`release.yml`](.github/workflows/release.yml) | tag `v*.*.*` | multi-arch build + push to GHCR with semver and SHA tags, provenance and SBOM; PR bumping the chart's `appVersion` and `image.tag` |

## Results

Each scenario was run twice with the same outcome (an earlier pass had a stray CPU-heavy container running and gave 0 / 0 / 0 / 38); the numbers below are from the clean run on an Apple M1 (8 GB) laptop: kind 1 control-plane + 2 workers
(Kubernetes 1.37) inside a 4 CPU / 4 GB Colima VM, 3 replicas, ingress-nginx, k6 1.0 at a
constant 50 req/s for 90 s (mostly `/work`, some `/version`). The rollout starts 15 s in.
"Failed" counts non-2xx responses, resets and timeouts (k6 timeout 5 s).

| Scenario | Rate / duration | Requests | Failed | p95 latency | Notes |
|---|---|---|---|---|---|
| v1 → v2 rolling update | 50/s, 90 s | 4,501 | **0** | 6.8 ms | 1,556 responses from v1, 2,945 from v2 |
| `rollout restart` | 50/s, 90 s | 4,501 | **0** | 6.5 ms | every pod replaced |
| broken v3 → rollback to v2 | 50/s, 90 s | 4,500 | **0** | 5.9 ms | v3 pod never became Ready, 0 responses from v3; `make rollback` back to v2 |
| control: preStop 0, drain 0 | 50/s, 90 s | 4,501 | **37** (0.82%) | 7.1 ms | `rollout restart` with the shutdown delays removed; all 37 were timeouts |

The control row is the point of the project: same cluster, same load, same rollout, only
`lifecycle.preStopSleepSeconds` and `app.drainSeconds` set to 0. Without the delay, pods
exit while ingress-nginx still has them as endpoints, and requests sent to them hang.

A note on measuring this on a laptop: the first attempt built the v2 image and ran
`kind load` *inside* the load-test window and reported 968 failed requests, every one of
them during the build and image load, none after `helm upgrade` started. The build (on a
VM that also had a stray CPU-heavy container running at the time) was starving the cluster
of CPU. `make loadtest` now builds and loads the image before k6 starts
(`deploy.sh BUILD_ONLY=1`), and only the rollout itself (`SKIP_BUILD=1`) runs under load.

k6 JSON summaries are written to `results/` (not committed).

These runs use `make deploy` (Helm). The GitOps path (Argo CD + the GHCR image from
`release.yml`) is wired up but was not part of these measurements.

## Design trade-offs

- **Helm for the demo path, Argo CD for GitOps.** Helm gives a one-command
  rollback (`helm rollback`) that works without a Git remote, which keeps the
  demo self-contained. Argo CD is the production-style path, where Git is the
  source of truth and rollback is `git revert`. Running both against the same
  namespace would make them fight, so they use different namespaces.
- **`maxSurge: 1, maxUnavailable: 0`** is the safest strategy, but the slowest,
  and it needs spare capacity for one extra pod. Large Deployments usually
  raise `maxSurge` (e.g. 25%) to roll faster.
- **preStop sleep is a heuristic.** Endpoint propagation has no upper bound;
  5 s covers a quiet kind cluster. Busy clusters may need more. The app-side
  drain is a second layer for clients that check `/readyz` themselves.
- **Liveness never fails while draining.** Otherwise kubelet would restart a
  pod that is shutting down on purpose.
- **No CPU limit, memory limit only.** CPU throttling during a rollout causes
  probe timeouts, which look like failures. Memory limits stay because OOM is
  the safer failure.
- **Readiness does not check dependencies.** This service has none; in a real
  service, failing readiness because a shared database is slow takes every pod
  out at once.
- **Rolling update, not canary.** A release that passes readiness but is wrong
  still reaches 100%. Canary analysis (Argo Rollouts) is on the roadmap.
- **ingress-nginx** is used because it is simple on kind. The Kubernetes
  project has retired ingress-nginx, so moving to Gateway API is on the roadmap.
- **Pinned add-on versions** (`cluster/scripts/lib.sh`) are pinned to be
  reproducible. Check for newer releases before relying on them.

See [`docs/symlink-vs-kubernetes.md`](docs/symlink-vs-kubernetes.md) for the
comparison with a single-host atomic symlink deploy, and
[`docs/examples/atomic-deploy.sh`](docs/examples/atomic-deploy.sh) for a
generic implementation of that pattern.

## Roadmap

- [ ] Record real numbers in **Results** (rolling update, restart, rollback, and a "no preStop, no drain" control run to show the difference).
- [ ] Canary releases with Argo Rollouts + Prometheus analysis (automatic abort on error rate).
- [ ] Replace ingress-nginx with a Gateway API implementation.
- [ ] Grafana dashboard JSON for release-probe metrics, provisioned with kube-prometheus-stack.
- [ ] Sign images with cosign and verify signatures at admission.
- [ ] Pin GitHub Actions by commit SHA; add Dependabot / Renovate.
- [ ] `values.schema.json` for the chart.
- [ ] Spin up a kind cluster in CI and run the k6 rollout test on every PR.
- [ ] Vagrant/Docker based lab that runs `docs/examples/atomic-deploy.sh` under the same k6 test, for an apples-to-apples comparison.

## License

[MIT](LICENSE) © 2026 Dev Vrat

# Atomic symlink deploys vs Kubernetes rolling updates

Many teams ship to a single Linux server (or a few) with the "releases +
`current` symlink" pattern. It is simple and it works well. This document puts
it next to a Kubernetes rolling update, as configured in this repository, and
compares what each one guarantees, how each one fails, and what each costs.

A generic version of the symlink deploy is in
[`examples/atomic-deploy.sh`](examples/atomic-deploy.sh).

---

## 1. How each one works

### Atomic symlink deploy (one host)

```
/srv/app/
├── releases/
│   ├── 20260110T101500Z/
│   └── 20260112T093000Z/   <- new release, fully prepared before the switch
├── shared/                 <- .env, uploads, logs (survive deploys)
└── current -> releases/20260112T093000Z
```

1. **Prepare**: unpack the artifact into a new `releases/<timestamp>/`, link
   `shared/` state, install dependencies. Production is untouched.
2. **Switch**: create a temporary symlink and `rename(2)` it over `current`
   (`ln -s … tmp && mv -T tmp current`). The rename is atomic, so nothing ever
   sees a missing or half-written `current`. (`ln -sfn` alone is *not* atomic:
   it unlinks, then links.)
3. **Reload**: tell the process manager to pick up the new code *gracefully*
   (e.g. a master process that starts new workers from `current` and lets old
   workers finish their requests). This step decides whether the deploy is
   zero-downtime, not the symlink.
4. **Verify**: poll a health endpoint. If it fails, repoint `current` to the
   previous release and reload again.
5. **Rollback** at any later time = repoint `current` + reload. Seconds.

### Kubernetes rolling update (this repo)

1. **Prepare**: build an immutable image (`release-probe:v2`), push it.
2. **Declare**: `helm upgrade` (or merge a GitOps PR) changes the Deployment's
   pod template. The Deployment controller creates a new ReplicaSet.
3. **Surge**: with `maxSurge: 1, maxUnavailable: 0` it starts **one** new pod.
   It only counts once its **readiness probe** passes and it has stayed ready
   for `minReadySeconds`.
4. **Shift**: only then is an old pod terminated. Its shutdown is choreographed:
   `preStop: sleep 5` (endpoints and ingress controller drop the pod) →
   SIGTERM → app reports `/readyz = 503` and keeps serving for `DRAIN_SECONDS`
   → uvicorn stops accepting and finishes in-flight requests →
   `terminationGracePeriodSeconds` caps the whole thing.
5. Repeat until all pods are new. If new pods never become ready, the rollout
   **stalls** with every old pod still serving, and after
   `progressDeadlineSeconds` it is marked failed.
6. **Rollback** = `helm rollback` / `kubectl rollout undo` / `git revert`.
   This is just another rolling update, back to the previous ReplicaSet.

---

## 2. Side by side

| | Atomic symlink (single host) | Kubernetes rolling update |
|---|---|---|
| Unit of release | Directory on disk | Immutable container image + manifest |
| Switch mechanism | `rename(2)` of one symlink, then process reload | Controller replaces pods one by one |
| Switch granularity | All traffic at once (per host) | Gradual, one pod at a time |
| Old and new code run together? | Briefly, during graceful reload | Yes, for the whole rollout: v1 and v2 must be compatible |
| What gates the switch | Your script (health check *after* switch) | Readiness probe *before* traffic is sent |
| Bad release that fails health | Already live until the script notices and repoints | Never receives traffic; rollout stalls; old pods keep serving |
| Bad release that passes health but is wrong | Live for everyone on that host | Live for a growing share of pods until someone acts |
| Rollback speed | Seconds (repoint + reload), code still on disk | Tens of seconds (new pods must start + pass readiness) |
| Rollback target | Any release dir still on disk | Any revision in `revisionHistoryLimit` / Helm history / Git |
| Concurrent deploys | Need a lock (`flock`) | API server serializes; last write wins, rollout restarts |
| Host failure during deploy | Host is down, period | Scheduler places pods on other nodes |
| Capacity during deploy | Same host, temporarily runs 2x workers | Needs headroom for `maxSurge` pods |
| Config / secrets | Files in `shared/` | ConfigMaps / Secrets (changes need a rollout to apply) |
| Audit trail | Whatever your script logs | Helm history, ReplicaSet history, Git log (GitOps) |
| Moving parts | bash, a process manager, a reverse proxy | Cluster, CNI, ingress controller, registry, CI/CD, (Argo CD) |
| Skill/ops cost | Low | Significantly higher |

---

## 3. What each one guarantees

**Symlink deploy guarantees**

- `current` always points to a complete release. Readers never see a partial
  directory or a missing link (atomic rename on the same filesystem).
- The previous release is still on disk, so rollback needs no build or download.
- Nothing more. Zero downtime depends entirely on the reload being graceful.

**Kubernetes rolling update guarantees (with this chart's settings)**

- Available capacity never drops below `replicas` during a rollout
  (`maxUnavailable: 0`).
- A pod receives Service traffic only after its readiness probe passes.
- A pod is removed from endpoints **before** it stops accepting connections,
  *if* the preStop delay is longer than the time endpoint changes take to
  reach kube-proxy and the ingress controller (usually a few seconds, not
  guaranteed: this is eventual consistency, hence the explicit sleep).
- In-flight requests get up to the termination grace period to finish.
- Voluntary disruptions (node drain, cluster upgrade) leave at least
  `replicas - 1` pods running (PodDisruptionBudget).

Neither approach guarantees that **v2 is correct**. Both only guarantee that the
switch itself does not drop requests.

---

## 4. Failure modes

### Symlink deploy

| Failure | What happens | Mitigation |
|---|---|---|
| Using `ln -sfn` instead of rename | Tiny window where `current` does not exist; requests or cron jobs can 404/crash | Temp link + `mv -T` (as in the example) |
| Process caches resolved path | Long-running process keeps running old code from the old path forever | Reload/restart is mandatory; some runtimes (PHP opcache, Python imports) need special handling |
| Hard restart instead of graceful reload | Connections reset during restart: downtime | Use a master/worker server with graceful reload, or two instances behind a proxy |
| Health check runs after switch | Bad release serves real traffic until the check fails | Pre-switch smoke test on a side port; keep checks short |
| Non-backward-compatible DB migration | Rollback repoints code, but schema has moved on | Expand/contract migrations; never drop in the same release |
| Disk fills with releases | Deploy fails during unpack | Prune old releases (`KEEP_RELEASES`) |
| Two deploys at once | Interleaved switches, wrong `current` | `flock` |
| Host dies | Full outage | Needs a second host + load balancer, at which point you are building orchestration |

### Kubernetes rolling update

| Failure | What happens | Mitigation (in this repo) |
|---|---|---|
| No readiness probe | Pods get traffic before the app listens: connection refused | `/readyz` probe |
| Readiness probe == liveness probe | Draining pod fails liveness, gets killed early, or overload causes restart loops | Separate `/healthz` (stays 200 while draining) and `/readyz` |
| No preStop delay | Pod gets SIGTERM while ingress/kube-proxy still route to it: 502s and resets | `preStop: sleep 5` + app-side drain |
| Grace period too short | SIGKILL cuts in-flight requests | Budget: preStop 5 + drain 5 + graceful 15 < 30 |
| App ignores SIGTERM / shell as PID 1 | Signal never reaches the app; killed after grace period | Exec-form `ENTRYPOINT`, explicit signal handling |
| Keep-alive mismatch | Proxy reuses a connection the app just closed: sporadic 502 | App keep-alive (5s) > proxy upstream keep-alive (4s) |
| `maxUnavailable > 0` and few replicas | Capacity drops during rollout; latency spikes | `maxUnavailable: 0` |
| No resource headroom for surge | Surge pod stays Pending; rollout stalls | Requests sized small; cluster headroom; `progressDeadlineSeconds` |
| Bad image (crash or never ready) | New pods never ready; rollout stalls, old pods keep serving | Visible stall + `make rollback` (try `FORCE_UNREADY=true`) |
| Bad release that passes readiness | Rolls out to 100% | Canary/analysis (Argo Rollouts) - see roadmap |
| GitOps self-heal vs manual fix | `kubectl edit` hotfix is reverted by Argo CD | Fix in Git (`git revert`), or pause auto-sync deliberately |
| All pods on one node | Node drain takes everything down | topologySpreadConstraints + PDB |

---

## 5. Trade-offs: when to pick which

**Pick the symlink deploy when**

- You run one or two servers and do not need automatic failover.
- Rollback speed matters more than anything (it is near instant).
- The team does not operate Kubernetes and the service does not justify it.
- The runtime supports graceful reloads well (e.g. a pre-fork server).

**Pick Kubernetes rolling updates when**

- You already run several replicas and want host failures handled for you.
- You want the "do not send traffic until ready" gate enforced by the platform
  rather than by a script.
- You want a declarative, reviewable history of what ran when (Helm history,
  GitOps).
- You will build on it: autoscaling, canaries, per-PR environments.

**Either way**

- Make database migrations backward compatible (expand → deploy → contract).
- Make health checks cheap and honest: readiness must reflect "can serve",
  not "dependencies are perfect".
- Measure it. In this repo, `make loadtest` runs constant load through a
  rollout and fails on a single error; a symlink setup deserves the same test.

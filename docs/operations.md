# Operations

Running the server after it is deployed: what expires when, what to back up, what makes it fall
over, and what to be careful about when upgrading.

---

## 1. Retention and disk

| Signal | Kept | Where set | Also capped by |
|---|---|---|---|
| Metrics | **30d** | `compose.lgtm.yml` → `--storage.tsdb.retention.time` | `--storage.tsdb.retention.size=25GB` |
| Logs | **336h** (14d) | `lgtm/loki/loki-config.yaml` → `limits_config.retention_period` | `ingestion_rate_mb: 16`, burst 32 |
| Traces | **168h** (7d) | `lgtm/tempo/tempo-config.yaml` → `overrides.defaults.compaction.block_retention` | |
| Errors | **30d** | `.env.glitchtip` → `GLITCHTIP_RETENTION_DAYS` | |

Whichever of time and size hits first wins for Prometheus. Loki's retention needs
`compactor.retention_enabled: true`, which is set — without it `retention_period` is inert and
the disk grows forever.

GlitchTip's 30 days is matched to Prometheus deliberately rather than left at its 90-day default:
an error you cannot pull up the metrics, logs and trace for is an error you cannot investigate,
and those expire at 30d / 14d / 7d.

### The windows that must stay wider than the agent's buffers

> [!IMPORTANT]
> The agent buffers all three signals to disk through an outage and replays them **with their
> original timestamps**. A server that rejects that replay as too old is worse than no buffer,
> because it looks like it worked — the agent reports success and the gap is permanent.
>
> **The agent's buffer is the authoritative number.** It is the one that says how long an outage
> can run; each server-side window follows it, and must be at least as wide.

| Signal | Agent holds | Server accepts | Margin |
|---|---|---|---|
| metrics | 8h WAL (`max_keepalive_time`) | `out_of_order_time_window: 8h` (`prometheus.yml`) | exactly equal |
| logs | 8h WAL (`max_segment_age`), 20 retries ≈ 1h per batch | `reject_old_samples_max_age: 168h` (`loki-config.yaml`) | 21× |
| traces | 10 000 batches on disk | any timestamp — Tempo has no window | unbounded |

> [!WARNING]
> **Logs are only safe for about an hour.** The agent tries each batch of logs 20 times, which takes
> about an hour, and then drops it. The 8-hour buffer does not change that, so an outage longer than
> about an hour loses logs. Metrics and traces are not dropped this early.

Shortening either server-side value without shortening the agent's buffer is how you get a
silent hole. `make verify-resilience` is the regression test.

> **Why the metrics window is `8h` and not narrower** — this is the row that hides. A single
> agent replays *in order* into a head whose max time is the moment it went down, so it barely
> touches the out-of-order path — a narrow window is almost never the thing being tested. What the
> window actually protects is a **second** agent's replay landing against the first agent's live
> writes, which is the multi-app case, and multi-app is the premise of this stack rather than an
> edge case. With two app hosts and a 2h window, an outage longer than two hours on one of them is
> a permanent gap that nothing reports.
>
> Prometheus is the side that gives, rather than the agent, because widening is close to free: the
> out-of-order head holds only samples actually received out of order, so it costs head memory
> during the replay it exists for and nothing in steady state. Shortening the agent's WAL to match
> a narrower window is the other defensible choice, at the cost of replay depth.
>
> `make verify-resilience` (`make demo-up SECOND_AGENT=1` first) runs a second, independent agent
> alongside the first. Its outage is a network disconnect from the server, not a container
> stop — Alloy pulls metrics from the app, so a stopped agent would not be scraping and would have
> nothing to replay — and it is timed short (90s by default) because the first agent's live writes
> never stop, so the head has already moved past agent 2's buffered timestamps the moment it
> reconnects. That is what a single agent, however long its own outage runs, structurally cannot
> produce. One side effect worth knowing if you go looking: two agents sharing one Docker host also
> cross-collect each other's container logs (Alloy's log discovery has no per-agent network filter,
> unlike its metrics scrape) — harmless for the checks, which query by full `app`+`service` label,
> but expected noise if you're inspecting log volume in the demo.

### When disk gets tight

```bash
docker system df -v | grep observability
```

`prometheus_data` and `tempo_data` are the two that grow. Lower `retention.size` before lowering
`retention.time` — a size cap deletes oldest-first and takes effect immediately, while a time
change waits for the next compaction.

## 2. Backup and restore

Dashboards are files in git, so the irreplaceable state is smaller than it looks: `grafana.db`
(the admin account, users, annotations, alert state) and GlitchTip's Postgres. Those two are the
default set.

```bash
make backup                                   # the irreplaceable set
make backup ARGS="--all --keep 7"             # ...plus the three TSDBs, keeping the newest 7
make restore DIR=backups/<stamp>              # dry run: prints what it would replace
make restore DIR=backups/<stamp> ARGS=--yes   # and now for real
```

Each volume is copied the way its storage engine allows, which is **not one method**:

| | How | Why not a live tar |
|---|---|---|
| `grafana_data` | stop → tar → start | `grafana.db` is SQLite; a sequential tar of the file and its `-wal` sidecar can capture a pair that disagree, which restores as a *corrupt* database rather than an old one. Grafana is a query UI, so the few seconds cost no ingest. |
| `glitchtip_pg_data` | `pg_dump -Fc` | Tarring a live `PGDATA` without `pg_backup_start` is the textbook way to produce something that will not replay. |
| the three TSDBs | tar, live, opt-in behind `--all` | All three replay a WAL on start and write blocks temp-then-rename, so a live tar is a power cut, which they are built to survive. Not in the default set: they are retention-bounded and 25 GB-capped, and a routine backup should not be tens of gigabytes. |

`restore.sh` refuses a backup whose `SHA256SUMS` is missing or does not match. No password passes
through either script — the GlitchTip dump runs as the container's own `$POSTGRES_USER` over a
local socket.

> [!WARNING]
> **`backups/` is gitignored, and a backup on the same disk is not a backup.** Copy it off the
> box.

### Verifying a restore

Two things that look like failures and are not:

- **`grafana.db` can never hash equal to its backup.** Grafana writes to it on boot, so a
  correct restore still produces a different file. The identity marker is the `user` table's
  per-install random salt — regenerated by a fresh install, untouched by a restart.
- **GlitchTip's event count climbs on its own** if anything is still reporting errors. Measured
  at 643 → 646 in 16 seconds under the demo load generator. An exact count assertion only means
  something with the reporters stopped.

So check identity, not equality. Against a genuinely destroyed volume — `docker volume rm
observability_grafana_data`, recreated empty by compose — a correct `restore.sh` leaves the
Grafana install fingerprint matching the backup's rather than the fresh one's, and GlitchTip's
event count back at the backup's, plus whatever has arrived since.

## 3. Cardinality

Cardinality is the failure mode that kills a Prometheus, and it arrives gradually. What to watch:

```promql
topk(10, count by (__name__)({__name__=~".+"}))          # which metrics have the most series
sum(scrape_samples_scraped) by (job)                     # which target is growing
prometheus_tsdb_head_series                              # the headline number
```

The rules that keep it bounded, from `docs/labels.md`:

- **Never a label**: user id, request id, trace id, full URL, raw SQL, timestamp, email. Route
  *templates* (`/items/{item_id}`), never resolved paths.
- **cAdvisor is the usual offender.** `id` is dropped from its series because a container id is
  unbounded over time, and a `--disable_metrics` list turns off the per-NUMA-node, per-TCP-state
  and per-process families. Both are already configured in `agent/compose.agent.yml`.
- The trade-off of the `id` labeldrop: while a recreated container briefly coexists with its
  predecessor, the two collapse onto one series and Prometheus rejects that write with
  `duplicate sample for timestamp`. It resolves within a scrape or two. Remove the rule if you
  would rather have the cardinality than the gap.

## 4. Tempo's recent traces live in memory

`lgtm/tempo/tempo-config.yaml` runs `processors: [service-graphs, span-metrics]`. Tempo 3.0
supports exactly three — those two and `host-info` — so the `local-blocks` processor this
section used to warn about no longer exists to be re-enabled.

The pressure it described did not go away, it moved. 3.0 replaced the ingester with a
**live-store** that holds recent traces in memory by design, bounded by
`live_store.max_live_traces_bytes` (**250 MB** default) rather than by a processor list. On 2.x
the equivalent risk was opt-in and measured at **12 GB+** of growth from `local-blocks`; now it
is on by default and capped. §10 sets tempo's `mem_limit`, which is what turns exceeding that
cap into a restart instead of a box-wide OOM.

If you need TraceQL metrics queries — the thing `local-blocks` used to enable — 3.0 serves them
from the live-store for recent data. Budget the memory first, and set
`live_store.max_live_traces_bytes` explicitly rather than leaving it at the default.

## 5. Pinned images

Every image is pinned to a tag. Three are additionally pinned to a **digest**, because their tags
float:

| Image | Digest | |
|---|---|---|
| `glitchtip/glitchtip:6` | `sha256:95e0e2d6…` | The one that matters. `:6` is a whole minor series, and `glitchtip-migrate` runs Django migrations on every `up` — so an unattended bump rewrites the schema of the database holding every error ever reported, and migrations do not run backwards. |
| `traefik:v3.5` | `sha256:16acb89c…` | Patch-level drift, but it is the edge: a moved tag takes every route down at once. |
| `valkey/valkey:8-alpine` | `sha256:a0381758…` | Patch-level. GlitchTip's queue. |

```bash
./scripts/resolve-digests.sh            # what the tags resolve to now
./scripts/resolve-digests.sh --check    # exit 1 if a pin has drifted; never edits anything
```

`--check` is the one worth running in CI. It reports; re-pinning stays a deliberate act,
especially for GlitchTip, where it is a decision to run migrations.

**`postgres:16-alpine` (GlitchTip) and `postgres:18-alpine` (demo) are deliberately left
floating.** They move only within a major version, the demo one is disposable, and pinning
GlitchTip's database would introduce a second upgrade schedule that has to be kept compatible
with the application's by hand. That is a worse failure mode than a patch-level Postgres bump.

The digest pinned is always the multi-arch **index**, not a platform manifest — see
`scripts/resolve-digests.sh`'s header for why the obvious ways to resolve one are both wrong.

### Upgrading

1. `make backup` first. For GlitchTip this is not optional — migrations do not run backwards.
2. Change the tag *and* the digest together. A tag with a stale digest is a lie in the file.
3. `make verify-config`, then `make lgtm-up --build`.
4. Watch for `level=error` on a clean boot. Zero is the standard the stack holds itself to.

## 6. Project-name asymmetry between the two stacks

`compose.lgtm.yml:1` declares `name: observability`. `compose.glitchtip.yml` deliberately does
not — see its header comment.

Deployed as its own standalone service (its own Dokploy/Coolify entry), `compose.glitchtip.yml`'s
project name comes from whatever the platform names that service, since there is no `name:` to
fall back on. Set it explicitly on the platform side rather than leaving it to a default.

> [!WARNING]
> **Do not "fix" this by adding `name:` to `compose.glitchtip.yml`.** Locally, `make glitchtip-up`
> sets `COMPOSE_PROJECT_NAME=observability` on the command line specifically so GlitchTip's
> containers join the LGTM stack's `obs` network — the only thing that makes `glitchtip-web:8000`
> reachable from an app on the same box. A `name:` in the file would fight that: on an overlay of
> multiple compose files, the last file's `name` wins, so it would silently start a second,
> disconnected project instead of joining the first. The file has to take its project name from
> whatever deploys it, which is precisely why it has none of its own.

## 7. The `$` trap

Compose interpolates values it reads from `--env-file`. So in **`.env.lgtm`**:

- `$$` collapses to a single `$` — measured: `GF_ADMIN_PASSWORD=ab$$cd` reaches the container as
  `ab$cd`.
- `$NAME` expands to that variable's value — measured: `xy$HOME` arrives as `xy/Users/ai`.

Two consequences:

- **Avoid `$` in `GF_ADMIN_PASSWORD` entirely.** The admin user is created exactly once, so the
  first failed login is also the point at which fixing it means destroying `grafana_data`.
- **Every `$` in a bcrypt hash in `INGEST_USERS` must be doubled.** `scripts/add-ingest-user.sh`
  prints it doubled already, and `scripts/verify-ingest.sh` proves the round trip — a
  mis-escaped hash produces a 401 indistinguishable from a wrong password.

**`.env.glitchtip` is the opposite.** It is handed to containers via `env_file:` and is *not*
interpolated, so a `$` there is literal. Two files, two rules — which is why they are two files.

**Dokploy's environment UI is literal too.** Dokploy escapes each `$` before Compose reads it, so
what you type is what the container gets. Write `INGEST_USERS` there with a **single** `$`.
Confirmed on Dokploy v0.30.10.

> [!WARNING]
> **A doubled `$$` in Dokploy locks every agent out.** The hash reaches Traefik as `$$2y$$…`, which
> no password matches, so every push gets a 401 and the agents drop their data. Older Dokploy
> versions needed the doubling, so an upgrade breaks a working value at the next deploy. To check, on
> the server:
>
> ```bash
> docker inspect <ingest-gateway-container> | grep basicauth.users    # one $ before 2y, not two
> ```

## 8. Health and first response

```bash
curl -sf localhost:9090/-/healthy      # prometheus
curl -sf localhost:3100/ready          # loki
curl -sf localhost:3200/ready          # tempo
curl -sf localhost:3000/api/health     # grafana
```

Loki and Tempo have no container healthcheck: their images are distroless — `grafana/loki:3.7.1`
ships only `/usr/bin/loki` — so there is no shell, no wget and no curl to run one with. Readiness
is checked from the host instead.

`ingest-gateway` has none on purpose. Traefik does not send traffic to a container with a healthcheck
until its first check passes, so one would make every restart of the gateway lose more data.

> [!NOTE]
> **After a restart, a `503` from Loki or Tempo is not yet a problem.** Both answer
> `Ingester not ready: waiting for 15s after being ready` until the ingester has joined the ring
> and settled. Measured at 35s on a plain `docker restart`; observed at several minutes on a full
> stack restart against volumes holding a fortnight of data, with Tempo ready long before Loki.

Poll rather than assuming a number, and only start looking for a cause once it has been
minutes *and* the ring is not `ACTIVE`:

```bash
until curl -sf localhost:3100/ready >/dev/null; do sleep 3; done
curl -s localhost:3100/ring | grep -o ACTIVE     # what the ingester thinks it is
```

Note that Loki keeps serving `/loki/api/v1/labels` and `/metrics` throughout, so "Loki is up" and
"Loki is ready" are genuinely different questions.

| Symptom | First thing to check |
|---|---|
| Every app stops at the same moment | `ingest-gateway`. If the ingest paths answer 404 it is not running, and agents are dropping their data. Start it before anything else. |
| One signal stops for every app | That signal's backend. Its ingest path answers 502 while it is away, and agents send the data again later. |
| One app's metrics stop, logs continue | That app's ingest credential, and its `expose:` — see `onboard-app.md`. |
| Everything from one host stops | The clock on that host. Loki rejects future-dated samples outright. |
| `duplicate sample for timestamp` | A container on two networks, scraped twice. Set `OBS_DOCKER_NETWORK` on that agent. |
| Logs arrive with a seventh stream label | `discover_service_name` re-enabled somewhere. It must stay `[]`. |
| Grafana graphs blank after a rename | `make verify-dashboards` — it names the panel. |

Traefik's access log is JSON and names the ingest user on every request, so push volume is
attributable per app and a 401 tells you which credential.

### What each alert means

Alerts arrive on Telegram, except the last two rows, which come from outside services.
[`deploy-server.md` §8](./deploy-server.md#8-alerts) sets all of them up. The **Stack health**
dashboard in Grafana draws the same numbers the rules read.

| Alert | It means | First thing to do |
|---|---|---|
| **Prometheus down** | Grafana could not query Prometheus for 5 minutes. The other rules are blind until it is back. | `docker ps -a`, then its container's log. |
| **Stack component down** | Prometheus could not scrape the named component for 5 minutes. | `docker ps -a`, then that container's log. If it names `ingest-gateway`, hurry: agents are dropping all their data. |
| **Stack component restarting** | It restarted more than once in 24 hours. Two deploys in a day also cause this and are harmless. | If you did not deploy, suspect memory: §10 shows how to count the kills. |
| **Server disk space low** | Less than 15% of a disk has been free for 10 minutes. | "When disk gets tight" in §1. |
| **Server memory low** | Less than 10% of the server's memory has been available for 10 minutes. | `docker stats` to find what grew, then §10. |
| **Stack writes failing** | Loki or Tempo could not write to its storage in the last 15 minutes. Apps see no error, but data already accepted may be lost. | `df -h`, then that container's log. |
| **The heartbeat stopped** | The VPS, Grafana or Prometheus is down, or the server cannot reach the internet. | Check that the VPS answers, then `docker ps -a`. If Telegram also says Prometheus is down, start there. |
| **The uptime check failed** | The site cannot be reached from outside. If the heartbeat is fine, the stack itself is running. | The proxy's log, then the certificate and DNS. |

A few things that look odd and are normal:

- **A recovery message arrives about 5 minutes late**, and an alert that is still firing is sent
  again every 4 hours.
- **"Stack component restarting" stays on for up to a day**, until the restarts are more than 24
  hours old.
- **"Stack heartbeat" is always firing in Grafana.** That is its job. It is a problem only when it
  stops.

Before planned work longer than 5 minutes, add a silence in Grafana under Alerting → Silences. For
longer than about 10 minutes, also pause the check at the heartbeat service.

What planned work costs depends on what you stop:

- **Prometheus, Loki or Tempo:** nothing that your apps send, if it is back within about an hour (§1).
  Agents keep their data and send it again.
- **`ingest-gateway`:** all three signals, for as long as it is away. Recreating it takes about a
  second or two. A deploy does that when its image, its settings or `INGEST_USERS` changed, which
  includes adding an app's credential.

## 9. Out of scope

Listed so their absence reads as a decision rather than an oversight:

- Alerts about your apps, such as error rate or latency. The rules in §8 cover the stack only.
- Collecting the logs of the stack itself or of the agent. Read them with `docker compose logs`.
- Pyroscope profiling.
- Mimir, or any multi-tenancy. Basic auth does not enforce label integrity — a credential for one
  app can write another app's labels. The upgrade path when that stops being acceptable is a
  per-credential Traefik `headers` middleware injecting `X-Scope-OrgID`, plus `auth_enabled` on
  Loki and Prometheus → Mimir. Routing on the native upstream paths (§5 of
  [`deploy-server.md`](./deploy-server.md)) is what keeps that swap to a change of backend.
- Community dashboard vendoring.
- HA. Single node, filesystem storage. §2 is the answer, and it is a real one only if the backups
  leave the box.

## 10. Memory limits

Every service carries a `mem_limit`. Without one, any single component can take the whole box: a
wide Loki query, Tempo's backend worker, GlitchTip's Celery workers, or Prometheus on a cardinality
spike. The limit changes what that failure costs — an OOMKilled Prometheus replays its WAL and
loses a bounded amount; an OOMKilled box loses everything on it, including the agent buffers on any
app host that shares it. A limit converts the second failure into the first.

| Service | `mem_limit` | Why |
|---|---|---|
| prometheus | `1g` | The one most likely to grow: cardinality, plus the 8h out-of-order head (§1). |
| loki | `512m` | |
| tempo | `512m` | The live-store holds recent traces in memory, capped at 250 MB by default (§4) — this limit is what turns exceeding that into a restart instead of a box-wide OOM. Measured at ~165 MiB under the demo's load on Tempo 3.0. |
| grafana | `768m` | Query-time aggregation on a wide dashboard is the spike case, and it is not a theoretical one — see "When this was wrong" below, twice. Measured idle at ~246 MiB on Grafana 13.2 with the alert rules running, which leaves about 520 MiB for that spike. |
| ingest-gateway | `128m` | Passes every push on to its backend. Measured at ~20 MiB, both idle and under the demo's load. |
| node-exporter | `64m` | The VPS's own disk, memory and load. Measured at ~8 MiB. |
| traefik | `128m` | Reverse proxy plus JSON access logging. Watch it if request volume grows a lot. |
| glitchtip-postgres | `512m` | |
| glitchtip-valkey | `128m` | Queue and cache; small working set. |
| glitchtip-web / -worker / -migrate | `512m` each | Uniform, via the `x-glitchtip-app` anchor. `CELERY_WORKER_AUTOSCALE` is already capped at `1,3` for the same reason — the worker isn't meant to want more than this. `-migrate` is one-shot and exits before its limit matters. |
| alloy (agent) | `256m` | Runs on the app host, not this one. |
| cadvisor | `128m` | |
| postgres-exporter | `64m` | |
| demo-db / demo-api / demo-loadgen | `256m` / `128m` / `96m` | Local only. `demo-loadgen` measured at 73% of a `64m` limit within minutes of `demo-up`, so it got the extra margin. |

**Budget check**, against §1 of `docs/deploy-server.md` ("4 GB works for a handful of apps"): LGTM
alone — prometheus + loki + tempo + grafana + ingest-gateway + node-exporter — totals 2.94 GB,
leaving headroom for the OS and the Docker daemon; `EDGE=1` adds traefik's 128m on top. GlitchTip,
deployed as its own service, totals about 1.66 GB steady-state (web + worker + postgres + valkey;
migrate is transient and exits before its limit is concurrent with the others) — comfortably less
than the LGTM box, which fits it being the smaller of the two stacks.

> [!IMPORTANT]
> **On a platform host, the platform comes out of the same 4 GB.** The budget above counts only
> this repo's containers — right for shape **A** of `docs/deploy-server.md` §4, wrong for shape
> **B**. Measured on a Dokploy host: the `dokploy` container alone holds **~930 MB** — larger
> than any container in this repo — plus its Postgres (~90 MB), Redis (~5 MB), and Traefik
> (~45 MB), and any other app deployed on the box. Run `docker stats` **before** sizing anything
> here, and treat the two stacks as fitting in what is left, not in 4 GB.

These are starting points, not measurements. Watch `docker stats` under real traffic. Setting a
limit is also what makes `container_spec_memory_limit_bytes` non-zero — it reports zero for every
container while nothing sets one — so a "memory as % of limit" panel is worth building only once
these are in place. A container that gets OOMKilled routinely is the signal to raise its limit,
not evidence the limit was wrong to set.

### When this was wrong

Grafana shipped at `256m` against an idle of ~178 MiB, measured before it ran any alert rules. That
is 70% of its own limit before serving anything. Rendering a dashboard closed the remaining 78 MiB,
and the cgroup OOM killer took it **22 times in 14 days**, always while someone was browsing.

The symptom did not look like memory. Because Traefik's Docker provider keeps the router on the
container's labels, each kill deregistered the route, so the browser saw an intermittent **404**
on paths that plainly exist (`/api/ds/query`, `/api/login/ping`, static assets), then **502** as
the container came back, then **504** while it warmed up. Three status codes, one cause.

It was raised to `512m`, and that was still too small: **20 kills in 47 days** (Sep 3 – Oct 19),
every one `CONSTRAINT_MEMCG` at ~503 MiB anon-rss. That is rarer, but it is the same failure,
so it is now `768m`. On a 4 GB platform host, give the box swap too. Without it, an overbooked
host thrashes and freezes for minutes before any cgroup limit fires, and that shows up as gaps in
every signal, not as an OOM kill.

Two things to know if this recurs:

- **`docker inspect` lied.** `.State.OOMKilled` read `false` for all 22 kills. Trust
  `journalctl -k | grep -i oom` instead — `constraint=CONSTRAINT_MEMCG` there means the container
  hit its own limit, `CONSTRAINT_NONE` means the host ran out and the victim may be innocent.
- **`process_resident_memory_bytes` reads above the limit and that is normal.** It counts
  `anon-rss + file-rss`, and the cgroup reclaims file-backed pages before it OOMs. Do not read
  RSS > `mem_limit` as proof the limit is not being enforced. Compare `anon-rss` from the kill
  message, or `docker stats`, which reports against the cap.

Counting the kills is the one-liner worth keeping:

```sh
journalctl -k --since '14 days ago' | grep -c 'Killed process.*grafana'
```

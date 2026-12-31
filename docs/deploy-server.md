# Deploying the server

One VPS serves every app. This is the half that receives; [`onboard-app.md`](./onboard-app.md)
is the half that sends.

The whole deployed shape is `compose.lgtm.yml` on its own — nothing published, each service building a
small image with its config baked in, routing driven by container labels. Everything below is
either filling in `.env.lgtm` or deciding which of two edge shapes you are in.

---

## 1. What the box needs

| | |
|---|---|
| RAM | 4 GB works for a handful of apps. Prometheus and Tempo's metrics-generator are the two that grow. `docs/operations.md` §10 has the per-service `mem_limit` breakdown this budget assumes. |
| Disk | 60 GB. The TSDBs are capped (§4) but GlitchTip's Postgres and the Docker images are not counted in that cap. |
| Ports | `80` and `443` reachable from the internet. `80` is not optional — ACME's HTTP-01 challenge uses it, and the redirect to HTTPS keeps it in play. |
| Software | Docker Engine with the Compose plugin. Nothing else — no Python, no Go, no Grafana packages. |
| Clock | `chrony` or `systemd-timesyncd`, running. See §6; this is the failure that looks like a different failure. |

Nothing in the stack needs root beyond Docker itself, and no service runs as `user: "0"`.

### Bound the log files before anything else

> [!WARNING]
> Docker's default `json-file` driver has **no `max-size` and no `max-file`** — a container log
> grows until the disk is full. Every compose file here sets a 10 MB × 3 bound per service, but
> that only covers services this repo declares.

Set the daemon default too, so anything added later inherits one:

```json
// /etc/docker/daemon.json
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
```

```bash
sudo systemctl restart docker      # existing containers keep their old setting until recreated
```

This matters more here than on a typical box. Every stack container carries `obs.logs: "false"`, so
the agent does not ship these logs — nothing reads them and nothing truncates them, and they
accumulate unobserved on the same disk as `prometheus_data`, `loki_data`, `tempo_data` and
GlitchTip's Postgres. Traefik with `--accesslog.format=json` is the fastest writer of the set.

## 2. DNS

Three A records, all pointing at the VPS:

```
grafana.<domain>    A    <vps-ip>
ingest.<domain>     A    <vps-ip>
errors.<domain>     A    <vps-ip>     # only if you run GlitchTip
```

> [!WARNING]
> They must resolve **before** the first `up`. Traefik requests a certificate per hostname on
> startup, and Let's Encrypt counts **5 failed validations per hostname per hour** against you on
> the production CA — so a stack brought up against DNS that has not propagated locks itself out
> of certificates for the rest of the hour.

`ingest.<domain>` is the only one apps ever talk to. It exposes exactly three paths, each
authenticated; everything else on that host 404s (§5).

## 3. Configure

```bash
git clone https://github.com/atick-faisal/observability-stack.git && cd observability-stack
cp .env.lgtm.example .env.lgtm
```

`.env.lgtm.example` documents every variable inline. Four matter on a first deploy:

| Variable | |
|---|---|
| `OBS_DOMAIN` | The bare domain. The three hostnames are derived from it. |
| `GF_ADMIN_PASSWORD` | Read **once**, when Grafana first creates the admin user. Editing it later does nothing. |
| `GF_SERVER_ROOT_URL` | Set to `https://grafana.<domain>`. Share and alert links are built from it, so a wrong value produces links to `localhost`. |
| `ACME_EMAIL` | Only read by `compose.edge.yml`. Let's Encrypt rejects an address whose domain is not a real TLD. |

> [!CAUTION]
> **Do not put a `$` in `GF_ADMIN_PASSWORD`.** Compose interpolates values it reads from
> `--env-file`, so `$$` collapses to one `$` and `$NAME` expands to that variable's value.
> Measured: `GF_ADMIN_PASSWORD=ab$$cd` reaches Grafana as `ab$cd`. What you type is not what
> gets set, and because the admin user is created exactly once, the first login failure is also
> the point at which fixing it means destroying `grafana_data`. The same trap applies to
> `INGEST_USERS`, where the script below handles it for you. Dokploy's environment UI is
> different: it passes a `$` through unchanged. [`operations.md` §7](./operations.md#7-the-trap) has
> the rule for each place. Keep generated secrets alphanumeric and it never matters.

The three alert settings can stay blank until §8.

Then mint one ingest credential per app+env:

```bash
./scripts/add-ingest-user.sh myapp-production
```

It prints both halves — what goes in the app host's `.env.agent`, and the bcrypt hash to append
to `INGEST_USERS` here, in two forms: `$$`-doubled for `.env.lgtm`, and with a single `$` for
Dokploy's environment UI. Using the wrong one gives a 401 on every push. It edits neither file:
`.env.lgtm` may already hold other credentials, and a script that rewrites a secrets file is a
script that can lose one.

> [!WARNING]
> **Replace the default `INGEST_USERS` value before this is reachable.** It ships as `demo:demo`,
> which is what the local demo pushes with.

## 4. Which edge

Two shapes, and picking the wrong one costs you a fight over `:443`.

**A — nothing else on the box owns `:80`/`:443`.** Use ours:

```bash
docker compose --env-file .env.lgtm -f compose.lgtm.yml -f compose.edge.yml up -d --build
```

**B — the host already runs a proxy** (Dokploy, Coolify, an existing Traefik). Deploy
`compose.lgtm.yml` alone and point it at that proxy's network:

```bash
# in .env.lgtm, or the platform's environment UI
OBS_EDGE_NETWORK=dokploy-network
OBS_EDGE_EXTERNAL=true
```

```bash
docker compose --env-file .env.lgtm -f compose.lgtm.yml up -d --build
```

The `traefik.*` labels are inert without a Traefik reading them, and Traefik ignores containers
that are not on its own network — so one set of labels serves both shapes and there is no second
compose file to keep in sync.

> [!WARNING]
> **What shape B shares.** Everything else on that edge network can push metrics, logs and traces
> through the ingest gateway *without a login*, because the proxy in front of it is what checks the
> login. It cannot query or administer Prometheus, Loki or Tempo: those are only on the private `obs`
> network. This stack assumes a single-owner box. On a shared host, anyone on that network can write
> false data.
>
> The gateway finds its backends by name, and it is on both networks. Make sure no other container on
> the edge network is called `prometheus`, `loki` or `tempo`, or it could send data to the wrong one.

A second ACME client contending for `:443` buys nothing, which is why B is not simply "run ours
anyway". On a single box the isolation argument is imaginary — the box dying takes both.

Check what a deploy will actually render, without needing that network to exist locally:

```bash
make verify-config
```

## 5. Verify the deploy

```bash
curl -sI https://grafana.<domain> | head -1                  # 200, and a Let's Encrypt chain
curl -sI -o /dev/null -w '%{http_code}\n' https://ingest.<domain>/api/v1/write   # 401
```

A `401` there is the point of the whole edge. Then, from an app host with a real credential,
`scripts/verify-ingest.sh` asserts the full matrix: a wrong credential gets 401, a right one
reaches the backend, and every path that is not one of the three ingest paths 404s — including
`/api/v1/query`, `/-/quit` and `/api/v1/admin/tsdb/delete_series`.

The three ingest paths are the native upstream ones, unrewritten:

| Path | Backend | |
|---|---|---|
| `/api/v1/write` | Prometheus | remote-write |
| `/loki/api/v1/push` | Loki | |
| `/v1/traces` | Tempo | OTLP/**HTTP**, not gRPC — gRPC through Traefik needs h2c passthrough and end-to-end HTTP/2 |

All three go through one small container, `ingest-gateway`, which passes each request on to its
backend. Its labels hold the login and the rate limit. What a path answers tells you which part is
away:

| Answer | Meaning | What agents do |
|---|---|---|
| `502` | The gateway is up, but that backend is stopped or being redeployed | Keep the data and send it again later |
| `404` | The gateway itself is away | Treat it as final and **drop the data** |

> [!WARNING]
> **Recreating the gateway causes a short gap.** All three paths are away until the new container is
> up, and whatever arrives during a `404` is lost. In eight local tests this took between 0.3 and 1.7
> seconds, and two of the eight included a `404`. A deploy recreates the gateway only when its image,
> its settings or `INGEST_USERS` changed, so **adding an app's credential causes this gap too**.

A rate limit of 100 req/s average, 200 burst, per client IP sits in front of all three. It is a
blast-radius guard, not a quota: an agent in a retry loop is indistinguishable from an attack,
and the cost of being wrong is dropped samples the agent's WAL replays anyway.

## 6. Check the clock

```bash
timedatectl status | grep -E 'System clock synchronized|NTP service'
```

Both must say `yes`/`active`. This is worth its own step because skew does not fail loudly:

- Loki rejects samples too far in the future outright, so an app host running fast simply stops
  having logs — with a 400 in the agent's log and nothing at all in Grafana.
- A host running slow interleaves its lines wrongly against every other host's, and the log view
  looks fine. You only find it by noticing a response logged before its request.

The agent's disk buffers make this worse rather than better, because they replay with the
original timestamps: a skewed host's backlog arrives skewed. Fix the clock before backfilling.

## 7. Error tracking, optionally

GlitchTip is five more containers and a second Postgres, so it is opt-in and separate. Its
settings live in `.env.glitchtip`, which is only ever GlitchTip's — nothing in it is shared with
`.env.lgtm`, so it can be handed over or rotated on its own.

```bash
cp .env.glitchtip.example .env.glitchtip     # SECRET_KEY, POSTGRES_PASSWORD, ALLOWED_HOSTS
```

Keep the deployed values in `.env.glitchtip.production` rather than in `.env.glitchtip`. The
Makefile reads the latter and it holds the local values; the `.production` file is read by nothing
and exists to be pasted into the platform's environment UI and to record what was pasted. Both are
gitignored. The same convention applies to `.env.lgtm` and `agent/.env.agent`.

**`.env.glitchtip.production` is the whole environment.** Nothing is supplied by `.env.lgtm`, including the
four values that describe *where* GlitchTip runs — `OBS_DOMAIN`, `GLITCHTIP_DOMAIN`,
`OBS_EDGE_NETWORK` and `OBS_EDGE_EXTERNAL`. They are duplicated between the two files because two
independently deployed services means two environments, and each has to say where it runs.

```
OBS_DOMAIN=example.com
GLITCHTIP_DOMAIN=https://errors.example.com
OBS_EDGE_NETWORK=dokploy-network
OBS_EDGE_EXTERNAL=true
```

> [!IMPORTANT]
> **Do not skip them.** Every one has a default that is right locally and wrong on a VPS, and none
> of them fails the render. Rendered with them unset you get ``Host(`errors.localhost`)``, an
> `observability_edge` bridge the platform's Traefik is not on, and `http://localhost:8001` as the
> base of every DSN GlitchTip issues — a deploy that comes up healthy and is unreachable.

`GLITCHTIP_DOMAIN` is what DSNs and outbound links are generated from, and its scheme decides
whether session cookies get the `Secure` flag. Its host must be `errors.${OBS_DOMAIN}`, which is
what the Traefik label routes and what `ALLOWED_HOSTS` has to list.

**On an existing platform.** Dokploy and Coolify deploy one compose file per service, so add a
second service pointing at `compose.glitchtip.yml` and paste `.env.glitchtip` into its environment.
It renders and routes on its own — `make verify-config` checks both deployed shapes, including
this one, and is worth running before you push.

> [!NOTE]
> **A separate service is a separate Compose project, so `obs` is project-local.**
> `glitchtip-web:8000` is *not* reachable from the LGTM project's containers — apps report over
> `https://errors.<domain>` instead, which is what an app on any other host does anyway. Nothing
> in the stack depends on the in-network path.

**On the same box, one project.** `make glitchtip-up` is the local shape: it passes
`COMPOSE_PROJECT_NAME=observability`, so `glitchtip-web` joins the same `obs` network as everything
else and an app here can report to `http://<key>@glitchtip-web:8000/1` without leaving the host.
The project name is set on the command line rather than as `name:` in `compose.glitchtip.yml`,
because that file has to take its name from whatever deploys it.

Leave `ENABLE_USER_REGISTRATION=true` for the first signup, which becomes the first
organisation's owner, then set it false and bring it up again. Invite everyone else. With it
false from the start there is no way in short of `manage.py createsuperuser` on the box.

> [!WARNING]
> Set a real `EMAIL_URL` before anyone depends on this. The default `consolemail://` prints mail
> to the container's stdout, and password-reset links are mail — with no transport, the only
> account recovery is a shell on the box. It is also the one value here you did not generate, so
> it is where the `$$` rule from §3 actually bites — as does percent-encoding a `#` or `@`, since
> it is a URL.

Verify:

```bash
curl -sI https://errors.<domain> | head -1        # 200, Let's Encrypt chain
curl -s  https://errors.<domain>/_health/         # ok
```

Then register, create an organisation and a project, and point an app at the DSN it hands you.
`scripts/verify-errors.sh` asserts the whole path end to end — an unhandled exception in the demo
becoming an issue tagged with the same `app`/`env`/`host` the dashboards filter by — but it reads
through `docker compose exec` and `localhost:8001`, so it only checks a **local** GlitchTip. For
a deployed one, run it on the VPS or check the UI.

## 8. Alerts

The stack watches itself, but until this section is done nobody is told when it breaks: the rules
run and the messages go nowhere. Three outside pieces are needed, because no single one sees
every failure:

| | Tells you about |
|---|---|
| **Telegram** | Anything Grafana can still see: a component down or restarting, low disk or memory, failing writes |
| **Heartbeat** | The whole VPS, Grafana or Prometheus being dead. A dead server cannot send a message, so an outside service raises the alarm when the pings stop |
| **Uptime check** | A broken proxy or a bad certificate. The heartbeat misses these, because outgoing pings still work |

[`operations.md` §8](./operations.md#what-each-alert-means) says what each alert means and what to
do about it.

### Telegram

1. Message [@BotFather](https://t.me/BotFather), send `/newbot` and follow the prompts. It gives you
   the token.
2. Send the new bot any message, because a bot cannot start a conversation. To use a group instead,
   add the bot to it and send `/start@<your_bot>` there. By default a bot in a group does not see
   ordinary messages.
3. Read the chat ID, which is the number in `"chat":{"id":…}`:

   ```bash
   curl -s "https://api.telegram.org/bot<token>/getUpdates"
   ```

   A group's ID is negative; keep the minus sign. An empty `result` means the bot has seen no
   message in the last 24 hours, so repeat step 2.
4. Check the pair before deploying it. A wrong token or ID does not stop Grafana from starting. It
   only logs an error when it fails to send:

   ```bash
   curl -s "https://api.telegram.org/bot<token>/sendMessage" -d chat_id=<chat-id> -d text=test
   ```

> [!NOTE]
> When Telegram upgrades a group to a supergroup, the group gets a new chat ID. If alerts stop
> after a change to the group, repeat step 3.

### Heartbeat

Use any service that alerts when pings stop. With [healthchecks.io](https://healthchecks.io):

1. Create a check with a **period of 5 minutes** and a **grace time of 10 minutes**. Pings arrive
   five to six minutes apart, so a shorter grace time risks false alarms.
2. Choose how it notifies you. This must not depend on this server.
3. Copy the ping URL. Treat it as a secret: anyone who has it can fake a ping.

You are told about 15 minutes after the last ping.

### Deploy the three values

Set them in `.env.lgtm`, or in the platform's environment UI, and deploy again:

```
TELEGRAM_BOT_TOKEN=
TELEGRAM_CHAT_ID=
HEARTBEAT_URL=
```

The check at the heartbeat service should turn green within a few minutes.

### Uptime check

Nothing to configure here: point any hosted uptime service at these two addresses. Neither needs a
login.

| Address | Healthy answer |
|---|---|
| `https://grafana.<domain>/api/health` | 200 |
| `https://errors.<domain>/_health/` | 200, only if you run GlitchTip |

> [!IMPORTANT]
> **Check that the plan you pick also reports certificate problems.** Not all of them do.
> UptimeRobot, for example, had it only in its paid plans in December 2026.

### Prove it

> [!WARNING]
> **Do not stop `ingest-gateway` to test an alert.** Every push goes through it. While it is stopped,
> agents get a 404 and drop their metrics, logs and traces instead of keeping them for later.

Stopping Prometheus, Loki or Tempo is safe for a short time: agents keep their data and send it again
([§5](#5-verify-the-deploy)). The two containers below are still the better choice, because no agent
sends data to them.

**Telegram.** Stop node-exporter, which reports the server's own disk and memory:

```bash
docker ps --format '{{.Names}}' | grep node-exporter   # the platform chooses the name
docker stop <node-exporter-container>                  # "node-exporter is down" arrives after about 6 minutes
docker start <node-exporter-container>                 # its recovery arrives after about 5 more
```

**Heartbeat.** Stop Grafana, which sends the pings. Its dashboards are unavailable until you start it
again:

```bash
docker ps --format '{{.Names}}' | grep grafana
docker stop <grafana-container>                        # the heartbeat service reports it after about 15 minutes
docker start <grafana-container>                       # start it once that has arrived
```

The uptime check should report Grafana as down too.

## 9. After the first deploy

- [`operations.md`](./operations.md) — retention, backups, cardinality, upgrades, alerts.
- [`onboard-app.md`](./onboard-app.md) — pointing the first app at `ingest.<domain>`.

Back up before you need to: `make backup` covers the two things that cannot be rebuilt from git,
`grafana.db` and GlitchTip's database. Dashboards are files in this repo, so the irreplaceable
state is smaller than it looks.

---
slug: stack-alerting
title: Alerting and stack self-monitoring
status: in-progress
created: 2026-12-29
---

# Alerting and stack self-monitoring

## Summary

The stack collects metrics, logs and traces for other apps, but it never tells anyone when something
is wrong, including when the stack itself is broken. Grafana was killed for running out of memory 42
times over two periods, and nothing in the stack reported it. This feature makes the stack watch its
own health, sends an alert when it is unhealthy, and makes sure someone is told when the whole VPS
is down. It delivers the last Success Criterion in `docs/goal.md`: "The stack reports on its own
health and sends an alert when it is unhealthy."

## Tech Stack / Approach

This section follows the choices recorded under Resolved.

**What exists today**

- `lgtm/prometheus/prometheus.yml` already scrapes Prometheus, Grafana, Loki and Tempo. No dashboard
  or alert uses those series.
- `lgtm/grafana/provisioning/alerting/empty.yaml` is an empty stub. `lgtm/grafana/Dockerfile` already
  copies `provisioning/` into the image, and `compose.lgtm.local.yml` mounts it locally, so alert
  files need no new plumbing.
- Host disk and memory for the VPS come only from the demo app's agent. If the demo stops, they stop.

**What gets built**

1. **Host metrics that belong to the stack.** Add a node_exporter container to `compose.lgtm.yml`,
   with a `mem_limit`, the shared logging bounds and no published port. Add its scrape job beside the
   existing four.
2. **Alert rules as files in git**, replacing `empty.yaml`. They use the fixed datasource uid
   `prometheus`. The starting set is small:
   - a stack component is down (`up == 0`)
   - a component keeps restarting (`process_start_time_seconds` changes repeatedly), which is how the
     Grafana memory kills would have shown up
   - disk space on the host is low, since Loki and Tempo are limited by age and not by size
   - available memory on the host is low
   - Loki or Tempo is failing writes, with the exact metric confirmed against the running stack
3. **A heartbeat rule** that always fires and pings an external service. It queries Prometheus, so
   the pings stop if Prometheus, Grafana or the VPS dies. The external service then raises the alarm.
4. **Two contact points**: Telegram for real alerts, and a webhook that only the heartbeat rule uses.
   The bot token, chat ID and heartbeat URL come from `.env.lgtm`, and `.env.lgtm.example` documents
   them.
5. **One small hand-written dashboard** for the stack's own health, under
   `lgtm/grafana/dashboards/Infrastructure/`. `scripts/verify-dashboards.sh` must pass on it.
6. **`scripts/verify-alerts.sh` and `make verify-alerts`**, modelled on `scripts/verify-dashboards.sh`.
   - The quick part checks that every rule loads and evaluates without error. It joins the `demo`
     recipe in `justfile` and the `demo` job in `.github/workflows/ci.yml`.
   - The slow part stops Loki, then checks that the alert fires, is delivered to a local test
     receiver, and resolves. It joins `.github/workflows/nightly.yml`, beside `verify-resilience`.
7. **Docs.** Update `docs/operations.md` (§9 still lists this work as out of scope, §10 needs the new
   memory budget), `docs/deploy-server.md` for the external service setup, and `docs/labels.md`.

**Facts that shape the design**

- **A blank destination stops Grafana from starting.** Tested on Grafana 13.2.4: a webhook contact
  point with an empty URL makes Grafana exit with "required field 'url' is not specified". A fresh
  clone has no destination set, so Compose must supply a harmless placeholder. Otherwise this feature
  breaks the "fresh clone reaches a running demo with one env file" criterion.
- **The heartbeat pattern works.** In the same test, an always-firing rule kept pinging a local
  receiver at a steady interval. That rule used a constant; the real one will query Prometheus, so
  the "Prometheus is dead" case still needs its own test.
- **Two `$` escapes apply.** Compose expands `$` in env values, and Grafana expands it again in
  provisioning files. Rule templates need `$$`, as in
  `lgtm/grafana/provisioning/datasources/datasources.yaml`.
- **Memory is tight.** Container limits plus Dokploy already add up to more than the 4 GB on the VPS.
  Grafana's idle memory must be measured again once it evaluates rules.

**The old stash (`stash@{0}`, 2026-08-12)** is not needed for this plan:

- Its scrape jobs for Grafana, Loki and Tempo are already on `main`.
- Its Traefik target only works with this repo's own Traefik. On the VPS, Dokploy runs Traefik, so the
  target would always read as down and would alert forever. The outside check in Q3 covers the edge.
- It re-enables log collection for the stack's own containers. `main` later decided against that, and
  `lgtm/prometheus/prometheus.yml` records why.

## Open Questions

## Resolved

### Q1: What should the first version alert on?

- [x] Stack health only (recommended) — it is exactly what the goal asks for, and it proves delivery
      with a small set of rules before more are added
- [ ] Stack health plus per-app error rate and latency — more useful day to day, but thresholds need
      tuning for each app and a low-traffic app will raise false alarms
- [ ] All of that plus "an app went silent" — catches an app that stops reporting, but a stopped
      container simply disappears from the metrics, and replayed data after an outage may cause false
      alarms

### Q2: What evaluates the alert rules?

- [x] Grafana's built-in alerting, guarded by the heartbeat (recommended) — no new container, and
      files in git like the dashboards. If Grafana dies, the heartbeat stops and you are still told
- [ ] Prometheus rules plus Alertmanager — keeps alerting while Grafana is down, but adds a service, a
      config file and a volume on a box with little spare memory

### Q3: What notices when the whole VPS is down?

- [x] A hosted heartbeat plus a hosted uptime check (recommended) — the heartbeat catches a dead VPS,
      Grafana or Prometheus. The uptime check on the Grafana and GlitchTip hosts catches a broken
      proxy or an expired certificate, which a heartbeat cannot see. Needs a third-party account
- [ ] A hosted heartbeat only — one less thing to set up, but a broken proxy goes unnoticed because
      outgoing pings still work
- [ ] A scheduled GitHub Actions check — no new account, but runs are often late, and GitHub disables
      schedules in public repos after 60 days without activity
- [ ] A second machine that you run — no third party, but it is another server to pay for and maintain

### Q4: Where should alerts be sent?

- [x] Telegram (recommended) — reaches your phone, is free, and needs only a bot token and a chat ID
- [ ] Email — familiar, and an SMTP account could also fix GlitchTip's mail, which only prints to the
      log by default. Needs an SMTP provider, and is easier to miss
- [ ] Slack — one webhook URL, the best fit if you already work in Slack
- [ ] Generic webhook — works with services such as ntfy or Discord bridges, but the message format may
      need adapting

### Q5: Where should the VPS's own disk and memory metrics come from?

- [x] A node_exporter container in `compose.lgtm.yml` (recommended) — the lightest option, at about
      11 MB in a short local test. It needs no config file, and Prometheus scrapes it directly, so
      `up == 0` shows when it dies. Adds one image to keep updated
- [ ] A small Grafana Alloy in `compose.lgtm.yml`, with its own short config — the same tool the agent
      uses, it can set `env` and `host`, and it could collect logs later. It used about 61 MB in the
      same test, needs a config file and image, and pushes its data, so its death needs an `absent()`
      rule
- [ ] Keep using the demo app's agent — nothing to add, but the disk alert goes blind whenever the demo
      is stopped or removed
- [ ] A second full agent for the stack — reuses `agent/`, but its fixed port 12345 clashes with the
      demo's agent on the same VPS, and it uses more memory

### Q6: How should the stack's own metrics meet the label contract?

`docs/labels.md` expects `app`, `service`, `env` and `host` on every series. The stack's own scrape
jobs set only `app` and `service`, because `prometheus.yml` is a fixed file baked into the image and
cannot read `env` and `host` from the environment.

- [x] Document an exception in `docs/labels.md` (recommended) — there is only one server, so the two
      labels would tell nothing apart. The new dashboard and rules do not filter on them
- [ ] Generate `prometheus.yml` when the container starts — meets the contract fully, but adds a
      startup script and a template to a config that is a plain file today
- [ ] Hard-code `env: production` and a host name — trivial, but wrong on every local run

## Out of Scope

- High availability for alerting. `docs/goal.md` rules it out: single node only.
- Mimir, multi-tenancy, or routing alerts to different people.
- Copying in community dashboards or rule packs.
- Collecting the stack's own logs. `main` already decided to keep `obs.logs: "false"` on the server.
- Scraping Traefik, or GlitchTip's web, worker, Postgres and Valkey containers. The outside uptime
  check covers whether both sites are reachable.
- Changing `agent/`. It must keep running unmodified in any app repo.
- Scheduling backups or alerting on old ones. This is a real gap, but a separate piece of work.

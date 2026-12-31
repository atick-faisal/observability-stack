---
slug: ingest-outages
title: No data loss when a backend stops or is redeployed
status: in-progress
created: 2026-12-31
---

# No data loss when a backend stops or is redeployed

## Summary

Agents push metrics, logs and traces to three public paths on the `ingest.` host. Traefik learns those
paths from labels on the Prometheus, Loki and Tempo containers, so when one of them stops, its path
disappears and agents get a 404. They treat a 404 as permanent and drop the data, even though they
could have kept it on disk and sent it later. Prometheus makes this worse: it also holds the shared
login and rate limit, so replacing it breaks all three paths at once.

On the live server, 209 batches of demo logs were dropped in about 5 minutes with Loki stopped, and
one deploy lost a few seconds of all three signals. This feature makes the ingest paths answer "try
again later" while a backend is away. It closes the gap between the deployed stack and a Success
Criterion in `docs/goal.md`: "A 15-minute server outage leaves no gap in any signal".

## Tech Stack / Approach

This section follows the choices recorded under Resolved.

**What was tested for this plan (2026-12-31)**

Short local tests with throwaway containers: Alloy v1.20.1, Traefik 3.6 and nginx 1. The agent used
the three exporter blocks from `agent/config.alloy` unchanged.

1. **What agents do with each answer.** A fake server returned one status code for about 25 seconds,
   then started accepting data.

   | Answer | Metrics | Logs | Traces |
   |---|---|---|---|
   | 404 | dropped | dropped | dropped |
   | 429 | retried, nothing lost | retried, nothing lost | retried, nothing lost |
   | 500 | retried, nothing lost | retried, nothing lost | **dropped** |
   | 502 | retried, nothing lost | retried, nothing lost | retried, nothing lost |
   | 503 | retried, nothing lost | retried, nothing lost | retried, nothing lost |

   So 502 and 503 are both safe for all three signals, and 500 is not. The existing claim that
   rate-limited data is sent again later is also correct.
2. **A small proxy in front of a backend.** Traefik and nginx both answered 502 as soon as the backend
   was stopped or removed. Both reached it again after it came back on a different IP address.
3. **A low-priority fallback route.** It answered 503 while the backend was stopped or being
   recreated, and never 404. One request waited more than 3 seconds as the backend stopped.
4. **A healthcheck makes the outage longer.** Traefik ignores a container until its first healthcheck
   passes. With a 15-second check interval, a recreated container's route stayed 404 for about 14
   seconds after it was back. Prometheus uses a 30-second interval, so each deploy that recreates it
   probably costs up to about 30 seconds of every signal.

**What gets built**

1. **An ingest gateway** in `compose.lgtm.yml`: one small Traefik container with a config file,
   called `ingest-gateway` here. It takes over the three public paths and forwards them to
   `prometheus:9090`, `loki:3100` and `tempo:4318`.
   - It carries the ingest router labels, the login and the rate limit that now sit on Prometheus.
     They stay as Traefik labels, so `INGEST_USERS` keeps its format and the rate limit still counts
     each agent's own IP address.
   - It uses the same pinned Traefik image as `compose.edge.yml`.
   - It is built like the other services: a small image under `lgtm/` with its config copied in, a
     `mem_limit`, the shared logging bounds and `obs.logs: "false"`.
   - It has no container healthcheck, because of test 4.
   - Every other path on the `ingest.` host must still answer 404. `scripts/verify-ingest.sh` already
     checks this.
2. **Backends leave the shared `edge` network.** Prometheus, Loki and Tempo lose their Traefik labels
   and stay on `obs` only, as `node-exporter` does today.
   - Other containers on the Dokploy network can then no longer reach their query and admin APIs, which
     is the exposure described in `docs/deploy-server.md` §4.
   - It is not closed completely: those containers can still push to the gateway without a login.
   - Grafana keeps its own route and is not changed.
3. **Monitoring for the gateway.** Prometheus scrapes it as a fifth stack component in
   `lgtm/prometheus/prometheus.yml`. The existing "Stack component down" and "Stack component
   restarting" rules select by `app="observability"`, so they should cover it without a new rule.
4. **An outage test that goes through Traefik**, built on `make demo-up EDGE=1`, which already sends
   the demo agent through the public path. It covers the cases the current test misses:
   - only Loki stopped
   - only Prometheus stopped, with logs and traces still flowing
   - Prometheus recreated, as a deploy does it

   In each case, no ingest path may answer 404 or 500, and Alloy's own counters for dropped data must
   not move. The test must be seen to fail on today's setup before the fix goes in.

   It runs weekly in `.github/workflows/nightly.yml`. The existing 15-minute test,
   `scripts/verify-resilience.sh`, moves onto the Traefik path in the same workflow.
5. **Docs.**
   - `docs/deploy-server.md` §8 "Prove it": correct the claim that stopping Loki is safe, and the
     Prometheus step after it. That step keeps Prometheus stopped for about 15 minutes, which today
     loses all three signals for that long. **This warning should ship first**, as a
     docs-only merge before the fix.
   - `docs/deploy-server.md` §4 and §5: the shared network warning and the ingest path table.
   - `docs/operations.md`: §8 for the new component and for planned work, §10 for the memory budget.
   - State the log limit wherever the docs promise no gaps: `README.md`, `agent/README.md` and
     `docs/operations.md`. See Out of Scope.
   - The comments in `compose.lgtm.yml` that describe where the login is defined.
6. **One deploy.** The gateway arrives and the old labels go in the same merge. Expect to lose a few
   seconds of every signal once, as today's deploys do. The gateway's routers and middlewares get new
   names, so that they cannot clash with the old containers' labels while Compose swaps them.

**Risks to handle in the tasks**

- **The switch happens in one step on the live server.** Check right after the deploy that all three
  paths answer 401 without a login, and that data is arriving. If not, reverting the merge brings the
  old routes back.
- **The gateway becomes the one container that must not go away.** While it is recreated, all three
  paths answer 404 again. That should happen only when its image, its settings or `INGEST_USERS`
  changes, so adding an app credential still causes a gap of a few seconds. The docs must say so. The
  fallback design has the same weakness, because it would hold the login.
- **Memory is tight.** The LGTM limits already total 2.81 GB, and Dokploy takes about 1 GB of the 4 GB.
- **Names on the shared network.** The gateway sits on both networks. If another container on the
  Dokploy network is also called `prometheus`, `loki` or `tempo`, the gateway could reach the wrong
  one. Check the server before the first deploy.
- **`just verify` does not go through Traefik**, so it passes whether or not the fix works. Run the new
  test by hand before each merge, because merging to `main` deploys.
- **Dokploy's own Traefik was not tested.** Its version and settings are not in this repo, so check
  them on the server first.

## Open Questions

## Resolved

### Q1: How should the ingest paths survive a stopped backend?

- [x] An ingest gateway that all pushes pass through (recommended) — simple to reason about: one
      container owns the paths and answers 502 by itself when a backend is away. It also takes
      Prometheus, Loki and Tempo off the shared network. Costs one extra hop for every push
- [ ] A fallback service that only answers 503 — your original idea, and it passed the test. Normal
      traffic skips it, but the paths are then defined in two places and depend on route priorities,
      and the backends stay on the shared network. It would hold the login, so losing it still breaks
      all three paths
- [ ] Repeat the login and rate limit on all three backends — no new container, and Prometheus stops
      affecting the other two. Each path still answers 404 when its own backend stops, so it does not
      fix the problem
- [ ] A config file on the server's own Traefik — nothing extra to run, but it lives outside this repo,
      is not deployed from git, and needs a second version for `compose.edge.yml`

### Q2: What should the gateway run on?

This applies only if Q1 is the gateway.

- [x] Traefik with a small config file (recommended) — the repo already pins this image, and its
      defaults worked in the test. The production Traefik uses about 45 MB
- [ ] nginx — much lighter, at about 11 MB in the same test. It is a new image to keep updated, and two
      defaults would lose data if missed: it rejects bodies over 1 MB, and it remembers a backend's old
      IP address unless told otherwise

### Q3: How should this reach production without losing data on the way?

- [ ] Two deploys (recommended) — the first adds the gateway beside today's routes, with its own names
      and a higher priority, and does not touch the backends. The second removes the old labels once
      the gateway is seen working. No gap expected, but it needs two merges
- [x] One deploy — less work, but the old routes go away while the gateway starts. Expect to lose
      roughly the few seconds of every signal that today's deploys already lose

### Q4: Where should the new outage test run?

- [x] A short new test in the weekly run, and move the existing 15-minute test onto the Traefik path
      (recommended) — the short test covers single backends and redeploys, and the long one then proves
      the goal the way the stack is really deployed. Problems on `main` can go unseen for up to a week
      unless the test is run by hand
- [ ] Only move the existing 15-minute test onto the Traefik path — no new script, but it stops
      everything together, so it misses single backends and redeploys
- [ ] The first option, plus the short test in `just verify` and on every push — catches a mistake
      before it deploys, but every run takes a few minutes longer and needs ports 80 and 443 free

## Out of Scope

- **Keeping logs through outages longer than about an hour.** Agents retry a log batch 20 times, about
  an hour in total, and then drop it, although their disk buffer is sized for 8 hours. This already
  applies to any outage, including the whole VPS being down. Fixing it means changing
  `agent/config.alloy` and updating every app that copied it, so it is separate work. The docs will
  state the limit.
- High availability, including a second copy of the gateway. `docs/goal.md` rules it out: single node
  only.
- Grafana's and GlitchTip's own routes, which disappear in the same way. No agent pushes to Grafana.
  Errors sent straight to GlitchTip while it is down are a separate problem.
- Changing how the agent works. Only its README is corrected. The fix is on the server, so
  it also protects apps that already copied the agent.
- Recovering the data that was already dropped.

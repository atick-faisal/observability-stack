# Observability Stack

## Problem

Observability gets rebuilt for every FastAPI project and ends up welded to that one app: hardcoded
scrape targets, app-specific labels in dashboards, shared env files. Nothing carries over to the
next project.

## Success Criteria

- A new FastAPI + Postgres app is onboarded in four steps: copy `agent/`, add Docker labels,
  `uv add obstack`, call `setup_observability()`. No edits to agent config or dashboards.
- Metrics, logs and traces all carry the same `app`, `service`, `env` and `host` labels
  (`make verify-signals`).
- Every panel on every dashboard returns data from the demo app (`make verify-dashboards`).
- A 15-minute server outage leaves no gap in any signal (`make verify-resilience`).
- From outside, only the Grafana and GlitchTip hosts and three authenticated ingest paths are
  reachable (`make verify-ingest` covers the ingest side).
- A fresh clone reaches a running demo with one env file and `make demo-up`.
- The stack reports on its own health and sends an alert when it is unhealthy.

## Non-Goals

- High availability. Single node, filesystem storage; backups are the answer.
- Multi-tenancy or Mimir. One owner runs every app that pushes here.
- Continuous profiling (Pyroscope).
- Vendoring community dashboards.
- Python frameworks other than FastAPI. Background workers without a FastAPI app stay in scope.

## Constraints

- The server fits one VPS with 4 GB RAM and 60 GB disk, needing only Docker and Compose.
- The LGTM stack and GlitchTip deploy as separate services, each with its own env file.
- `agent/` runs unmodified in any app repo.
- `docs/labels.md` is the label contract. It wins over any other document.
- `obstack` is a public PyPI package: Python 3.11+, FastAPI 0.115+.

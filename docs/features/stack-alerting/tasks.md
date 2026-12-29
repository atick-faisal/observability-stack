# Alerting and stack self-monitoring — Tasks

| ID | Description | Complexity | Suggested Model | Status | Notes |
| --- | --- | --- | --- | --- | --- |
| STACK-ALERTING-01 | Add node_exporter to `compose.lgtm.yml` with its Prometheus scrape job. Document the `env`/`host` exception in `docs/labels.md` and the new memory budget in `docs/operations.md` §10 | small | sonnet | done | Pin the image version. No published port |
| STACK-ALERTING-02 | Add the stack health dashboard under `lgtm/grafana/dashboards/Infrastructure/`, passing `make verify-dashboards` | small | sonnet | pending | Depends on -01 |
| STACK-ALERTING-03 | Add the five stack health alert rules as provisioned files, replacing `empty.yaml`. Add `scripts/verify-alerts.sh` and `make verify-alerts` to check that every rule evaluates without error, wired into `just demo` and the CI `demo` job | moderate | sonnet | pending | Depends on -01. Confirm the failed-write metrics against the running stack |
| STACK-ALERTING-04 | Add the Telegram and heartbeat contact points, the notification policy and the heartbeat rule. Read secrets from `.env.lgtm`, document them in `.env.lgtm.example`, and default to placeholders so a fresh clone still starts | moderate | opus | pending | Depends on -03. A blank URL stops Grafana from starting. Check that a numeric Telegram chat ID survives provisioning |
| STACK-ALERTING-05 | Add the slow failure test and run it in `nightly.yml`. Stopping Loki must fire, deliver to a local test receiver, and resolve. Stopping Prometheus must stop the heartbeat | moderate | opus | pending | Depends on -04. Never use `docker compose down -v` |
| STACK-ALERTING-06 | Write the operator docs: Telegram, heartbeat and uptime check setup in `docs/deploy-server.md`, and what each alert means in `docs/operations.md`, whose §9 is out of date. Measure Grafana's idle memory again and update §10 | small | sonnet | pending | Depends on -04. The outside accounts and the live VPS test need the owner |

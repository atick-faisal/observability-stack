# Working in Observability Stack

## Verification

**After implementing anything, run `just verify`.** It is the single entrypoint
that runs every check CI runs.

Do not report work as done until `just verify` exits zero. If a check fails for
a reason unrelated to your change, say so explicitly rather than removing the
check.

Run `just` with no arguments to see every recipe. The ones you will need most:

| Command | Purpose |
| --- | --- |
| `just verify` | Full verification. The entrypoint. |
| `just verify-fast` | Everything except the demo stack. For the inner loop. |
| `just sdk` | SDK types, lint and tests on Python 3.11 and 3.13. |
| `just demo` | Start the demo, assert signals, dashboards and alert rules, stop it. |
| `make help` | Running, backing up and operating the stack. |

## Things that will trip you up

- `just verify` needs `.env.lgtm` and `.env.glitchtip` (copy the `.example` files and fill in the
  blanks), a running Docker daemon, and port 8000 free.
- Pre-commit only sees tracked files. `git add` new files before trusting a green run.
- There is no root Python project. `sdk/obstack`, `demo/app` and `demo/loadgen` each have their own.
  In the SDK, run `uv sync --all-extras` first or pyright reports false import errors.
- `docs/index.md`, `docs/agent.md` and `docs/sdk.md` are generated. Edit `README.md`,
  `agent/README.md` and `sdk/obstack/README.md` instead.
- `agent/` is copied as-is into other repos. Demo-specific settings go in `compose.demo.yml`.
- `make demo-up` loads `agent/.env.agent` automatically. A VPS URL in it turns the demo into a
  production pusher. Use `make demo-up REMOTE=1` for that.
- Never run `docker compose down -v`. It deletes Grafana's database. Use `make demo-down`.
- Scripts must run on macOS too: no `timeout`, BSD `date`, bash 3.2.

## Planning

Work here is planned before it is built.

- `docs/goal.md` is the north star: Problem, Success Criteria, Non-Goals,
  Constraints. Read it first. It is immutable — changing it is a conversation,
  not a routine edit.
- `docs/features/` holds one directory per feature, named for its slug:
  `plan.md` (whose `## Resolved` section is settled law), `tasks.md` (the
  checklist and its task IDs), `decisions.md` (ADRs), and `pitfalls.md`
  (footguns hit along the way). These are agent state, not published docs.
- `/feature-plan` starts a new feature. `/implement` builds one task from an
  existing one. `/task-plan`, `/write-adr`, `/log-pitfall` and
  `/resolve-pitfall` are on-demand. None of them run on their own — a human
  types them.
- Every commit names its task in the subject, e.g.
  `✨ feat(api): add refresh endpoint (AUTH-ROTATION-04)`. A commit that
  genuinely belongs to no task says `[no-task]` instead.

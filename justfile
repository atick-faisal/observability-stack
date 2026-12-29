default:
    @just --list --unsorted

# Run every check CI runs and list all failures at the end. THE entrypoint after implementing a feature.
verify: (_all "precommit" "sdk" "compose" "docs" "demo")

# The same, minus the demo stack. For the inner loop; not a substitute for `verify`.
verify-fast: (_all "precommit" "sdk" "compose" "docs")

# Every pre-commit hook on every tracked file: ruff, pyright, shellcheck, actionlint, gitleaks, licence headers, lockfiles.
precommit:
    uv sync --directory sdk/obstack --all-extras --locked
    uvx pre-commit run --all-files

# SDK type-check, lint and tests on both Python versions CI's matrix covers.
sdk: (_sdk "3.11") (_sdk "3.13")

# Render every compose file combination: the deployed shapes, then the local and demo overlays.
compose:
    #!/usr/bin/env bash
    set -euo pipefail
    make verify-config
    render() { # <label> <env assignments> <compose flags>; $2 and $3 are unquoted to word-split
        env $2 docker compose $3 config --quiet && echo "$1 OK"
    }
    render "lgtm-up" "" "$(make print-SERVER_FILES)"
    render "demo-up" "$(make print-DEMO_ENV)" "$(make print-DEMO_FILES)"
    render "demo-up EDGE=1" "$(make EDGE=1 print-DEMO_ENV)" "$(make EDGE=1 print-DEMO_FILES)"
    render "demo-up SECOND_AGENT=1" "$(make print-DEMO_ENV)" "$(make SECOND_AGENT=1 print-DEMO_FILES)"
    render "demo-up EDGE=1 SECOND_AGENT=1" "$(make EDGE=1 print-DEMO_ENV)" "$(make EDGE=1 SECOND_AGENT=1 print-DEMO_FILES)"
    render "glitchtip-up" "" "$(make print-GT_FILES)"

# Build the docs site; any broken link fails.
docs:
    make docs-build

# Bring the demo stack up, assert every signal, dashboard panel and alert rule, tear it down. Left running on failure, to inspect.
demo:
    #!/usr/bin/env bash
    set -euo pipefail
    make demo-up
    for port in 3100 3200; do # Loki, Tempo
        curl -sf -o /dev/null --retry 100 --retry-delay 3 --retry-all-errors "http://localhost:$port/ready"
    done
    sleep 90 # /ready is not "first scrape has landed"; same margin as ci.yml
    make verify-signals
    make verify-dashboards
    make verify-alerts
    make demo-down

[working-directory: 'sdk/obstack']
_sdk py:
    uv run --isolated --all-extras --locked --python {{ py }} pyright --pythonversion {{ py }}
    uv run --isolated --all-extras --locked --python {{ py }} ruff check .
    uv run --isolated --all-extras --locked --python {{ py }} pytest

# Not plain dependencies: those stop at the first failure and hide the rest.
_all +checks:
    #!/usr/bin/env bash
    set -uo pipefail
    failed=""
    for check in {{ checks }}; do
        printf '\n==> %s\n' "$check"
        "{{ just_executable() }}" "$check" || failed="$failed $check"
    done
    if [ -n "$failed" ]; then
        printf '\nFAILED:%s\n' "$failed"
        exit 1
    fi
    printf '\nAll checks passed.\n'

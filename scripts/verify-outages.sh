#!/usr/bin/env bash
#
# Asserts that agents lose nothing when one backend stops or is redeployed, on the
# path a deployed agent really uses: through Traefik.
#
#   make demo-up EDGE=1 && ./scripts/verify-outages.sh
#
# Exit code is the number of failed checks, so it works in CI. Takes about a
# minute and a half. The cases share one stack, so they cannot run at the same time.
#
# verify-resilience.sh asks whether the agent can buffer a long outage. This asks
# whether the server lets it. An agent keeps its data and tries again after a 502 or
# 503, but takes a 404 as final and drops the batch. A 500 drops traces. So what
# matters is what an ingest path answers while its backend is away.
#
# Two sources, because either one alone can miss a loss:
#   - Traefik's access log: every answer given on an ingest path, to the agent or to
#     the probes below, which cover the seconds when the agent is backing off.
#   - Alloy's own counters for data it gave up on.

set -uo pipefail

if [[ -z "${OBS_DOMAIN:-}" && -f .env.lgtm ]]; then
	OBS_DOMAIN=$(sed -n 's/^OBS_DOMAIN=//p' .env.lgtm | tail -1)
fi
HOST="ingest.${OBS_DOMAIN:-localhost}"
EDGE_ADDR="${EDGE_ADDR:-127.0.0.1}"
USER="${OBS_INGEST_USER:-demo}"
PASS="${OBS_INGEST_PASSWORD:-demo}"
ALLOY_URL="${ALLOY_URL:-http://localhost:12345}"
COMPOSE_PROJECT="${COMPOSE_PROJECT_NAME:-observability}"

# Long enough for several pushes of every signal, and it has to be longer than
# SETTLE_SECONDS. More only makes the agent back off for longer, and so the recovery slower.
OUTAGE_SECONDS="${OUTAGE_SECONDS:-20}"
RECOVERY_TIMEOUT="${RECOVERY_TIMEOUT:-120}"
# Traefik applies container changes at most every 2s, so for a moment after a change
# it still answers from the old routes.
SETTLE_SECONDS=5

METRICS=/api/v1/write
LOGS=/loki/api/v1/push
TRACES=/v1/traces

failed=0
step=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
info() { printf '        %s\n' "$1"; }

fail() {
	printf '  \033[31mFAIL\033[0m  %s\n' "$1"
	failed=$((failed + 1))
}

check() {
	step=$((step + 1))
	printf '\n%d. %s\n' "$step" "$1"
}

finish() {
	printf '\n'
	if [[ "$failed" -eq 0 ]]; then
		printf '\033[32mno ingest path turned data away\033[0m\n'
	else
		printf '\033[31m%d check(s) failed\033[0m\n' "$failed"
	fi
	exit "$failed"
}

# By project label, so it works on whichever compose files started the stack.
stack() { docker compose -p "$COMPOSE_PROJECT" "$@" >/dev/null 2>&1; }

container_for() {
	docker ps -q \
		--filter "label=com.docker.compose.project=$COMPOSE_PROJECT" \
		--filter "label=com.docker.compose.service=$1" | head -1
}

# ── what the ingest paths answered ────────────────────────────────────────────

# "<start time> <path> <status>" per request to the ingest host, from docker logs
# with the given arguments.
answers() {
	docker logs "$@" "$TRAEFIK" 2>/dev/null | jq -Rr --arg host "$HOST" '
		fromjson? | objects | select(.RequestHost == $host) |
		"\(.StartUTC) \(.RequestPath) \(.DownstreamStatus)"'
}

# The newest request so far. Taken from the log rather than from `date`, because
# Docker Desktop's clock can drift from the Mac's.
mark() { answers --tail 100 | sort | tail -1 | cut -d' ' -f1; }

answers_since() { answers --since "$1" | awk -v since="$1" '$1 > since'; }

# "404 x12, 502 x3" for one path.
summary() {
	answers_since "$2" | awk -v path="$1" '$2 == path { print $3 }' | sort | uniq -c |
		awk '{ printf "%s%s x%s", sep, $2, $1; sep = ", " }'
}

# Only the agent gets a 2xx: the probes send nothing a backend accepts.
delivered_since() {
	answers_since "$2" | awk -v path="$1" '$2 == path && $3 ~ /^2/ { ok = 1 } END { exit !ok }'
}

wait_delivered() {
	local since="$1" limit="$2" path start
	start=$(date +%s)
	for path in "$METRICS" "$LOGS" "$TRACES"; do
		until delivered_since "$path" "$since"; do
			[[ $(($(date +%s) - start)) -lt "$limit" ]] || {
				fail "$path accepted nothing from the agent within ${limit}s ($(summary "$path" "$since"))"
				return 1
			}
			sleep 2
		done
	done
	waited=$(($(date +%s) - start))
}

# An empty body, so a working backend answers 400 or 415.
probe() {
	while :; do
		curl -sk -o /dev/null --max-time 5 --resolve "$HOST:443:$EDGE_ADDR" \
			-u "$USER:$PASS" -X POST -d '' "https://$HOST$1"
		sleep 1
	done
}

# ── what the agent gave up on ─────────────────────────────────────────────────

# One line per signal, "<signal> <total>". Retries are not in here; these only move
# when data is discarded.
dropped() {
	curl -s --max-time 10 "$ALLOY_URL/metrics" | awk '
		/^prometheus_remote_storage_(samples|histograms|exemplars|metadata)_(failed|dropped)_total\{/ { metrics += $NF }
		/^loki_write_dropped_entries_total\{/ { logs += $NF }
		/^otelcol_exporter_(send|enqueue)_failed_spans_total\{/ { traces += $NF }
		END { printf "metrics %d\nlogs %d\ntraces %d\n", metrics, logs, traces }'
}

# ── 1. preconditions ──────────────────────────────────────────────────────────

check "the agent is delivering every signal through Traefik"

for svc in traefik alloy prometheus loki tempo; do
	[[ -n "$(container_for "$svc")" ]] || {
		fail "$svc is not running — run: make demo-up EDGE=1"
		finish
	}
done
TRAEFIK=$(container_for traefik)

# A counter renamed by an Alloy upgrade would read as "nothing dropped". The one for
# traces cannot be checked here: it only exists after the first failure.
for counter in prometheus_remote_storage_samples_failed_total loki_write_dropped_entries_total; do
	curl -s --max-time 10 "$ALLOY_URL/metrics" | grep "^$counter{" >/dev/null || {
		fail "Alloy has no $counter — has it been renamed?"
		finish
	}
done

wait_delivered "$(mark)" 60 || {
	info "401 means OBS_INGEST_USER and OBS_INGEST_PASSWORD (demo/demo unless set) are not in INGEST_USERS"
	finish
}
pass "metrics, logs and traces are all accepted"

probes=""
cleanup() {
	# shellcheck disable=SC2086 # one PID per word
	kill $probes 2>/dev/null
	stack start prometheus loki
}
trap cleanup EXIT
for path in "$METRICS" "$LOGS" "$TRACES"; do
	probe "$path" &
	probes="$probes $!"
	disown # or bash reports each one as "Terminated" at the end
done

# ── 2-4. the outages ──────────────────────────────────────────────────────────

# The answers that make an agent discard what it sent, as a regex. It retries metrics and logs
# after a 500, and Loki gives one to any push that arrives while it is shutting down.
fatal_answers() {
	if [[ "$1" == "$TRACES" ]]; then echo "404|500"; else echo "404"; fi
}

# Waits for every signal to get through again, then judges everything since $1.
# $2 is what `dropped` said before the outage. $3 is a signal whose drops are only
# reported.
judge() {
	local since="$1" before="$2" known="${3:-}" after path fatal bad signal was now
	sleep "$SETTLE_SECONDS"
	wait_delivered "$(mark)" "$RECOVERY_TIMEOUT" &&
		pass "every signal is accepted again after $((waited + SETTLE_SECONDS))s"

	for path in "$METRICS" "$LOGS" "$TRACES"; do
		fatal=$(fatal_answers "$path")
		bad=$(answers_since "$since" | awk -v path="$path" -v fatal="$fatal" '$2 == path && $3 ~ "^(" fatal ")$"' | wc -l | tr -d ' ')
		if [[ "$bad" -eq 0 ]]; then
			pass "$path never answered ${fatal/|/ or } ($(summary "$path" "$since"))"
		else
			fail "$path answered ${fatal/|/ or } to $bad requests ($(summary "$path" "$since"))"
		fi
	done

	after=$(dropped)
	while read -r signal was; do
		now=$(printf '%s\n' "$after" | awk -v s="$signal" '$1 == s { print $2 }')
		if [[ "$now" -eq "$was" ]]; then
			pass "the agent dropped no $signal"
		elif [[ "$signal" == "$known" ]]; then
			info "known problem, not a failure: the agent dropped $signal, its counters went from $was to $now"
		else
			fail "the agent dropped $signal: its counters went from $was to $now"
		fi
	done <<<"$before"
}

# stop_only <service> <path that must keep working>...
stop_only() {
	local svc="$1" since settled before path
	shift
	before=$(dropped)
	since=$(mark)
	stack stop "$svc" || fail "could not stop $svc"
	sleep "$SETTLE_SECONDS"
	settled=$(mark)
	sleep "$((OUTAGE_SECONDS - SETTLE_SECONDS))"
	for path in "$@"; do
		delivered_since "$path" "$settled" &&
			pass "$path kept accepting data while $svc was stopped" ||
			fail "$path accepted nothing while $svc was stopped ($(summary "$path" "$settled"))"
	done
	stack start "$svc" || fail "could not start $svc"
	judge "$since" "$before"
}

check "only Loki is stopped, for ${OUTAGE_SECONDS}s"
stop_only loki "$METRICS" "$TRACES"

check "only Prometheus is stopped, for ${OUTAGE_SECONDS}s"
stop_only prometheus "$LOGS" "$TRACES"

check "Prometheus is recreated, as a deploy does it"
before=$(dropped)
since=$(mark)
# The same files `make demo-up EDGE=1` uses, or Compose would create a different one.
# shellcheck disable=SC2046 # word splitting intended
env $(make -s --no-print-directory EDGE=1 print-DEMO_ENV) \
	docker compose $(make -s --no-print-directory EDGE=1 print-DEMO_FILES) \
	up -d --no-deps --force-recreate prometheus >/dev/null 2>&1 ||
	fail "could not recreate Prometheus"
# Recreating any container loses one scrape of cAdvisor's metrics, whatever the ingest
# path does. agent/config.alloy drops the `id` label, so the old and new container share
# their series, and Prometheus rejects that batch with a 400 (duplicate sample). It
# arrives 10 to 20s later, so it may or may not be counted here.
judge "$since" "$before" metrics

finish

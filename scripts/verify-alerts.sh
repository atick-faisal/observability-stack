#!/usr/bin/env bash
#
# Asserts that every provisioned alert rule loaded, evaluates cleanly and still
# has data behind it. Run it a minute or so after the stack is up:
#
#   make demo-up && ./scripts/verify-alerts.sh
#   OUTAGE=1 ./scripts/verify-alerts.sh    # also break the stack; about 25 minutes
#
# Exit code is the number of failed checks, so it works in CI.
#
# It does not ask whether a rule is firing. A firing rule is a working rule, and
# "restarting" is expected to fire on a laptop where the demo comes and goes. The
# heartbeat is the exception: it has to fire, and reach only its own contact point.
#
# OUTAGE=1 adds checks 5-7. They stop Loki and then Prometheus, and assert that the
# alerts and the silence each reach a receiver this script starts. The receiver is
# added to the real contact points, so the rules, the routing and the timings are the
# deployed ones, which is why it is slow. Any real destinations in .env.lgtm get the
# same messages. Whether Telegram itself accepts one still needs real credentials.
#
# The reason this exists: a broken alert rule looks exactly like a healthy stack.
# Most rules here hold their last state on an error and stay quiet on no data, so
# Grafana itself reports `health: ok` for a query that does not even parse.

set -uo pipefail

PROM_URL="${PROM_URL:-http://localhost:9090}"
GRAFANA_URL="${GRAFANA_URL:-http://localhost:3000}"
ALERT_DIR="${ALERT_DIR:-lgtm/grafana/provisioning/alerting}"
# Rules evaluate once a minute, so a stack that just started has some still to run.
EVAL_TIMEOUT="${EVAL_TIMEOUT:-90}"
HEARTBEAT_UID=stack-heartbeat

COMPOSE_PROJECT="${COMPOSE_PROJECT_NAME:-observability}"
RECEIVER="$COMPOSE_PROJECT-alert-receiver"
# Up to a minute to notice, `for: 5m`, then group_wait. A resolve waits for Grafana's
# default 5m group_interval instead. Measured at 365s and 298s.
ALERT_TIMEOUT="${ALERT_TIMEOUT:-600}"
# Pings are five to six minutes apart (notifications.yaml). Check 5 proves they stay
# within this, which is what lets check 6 call the same length of silence a stop.
PING_GAP_MAX="${PING_GAP_MAX:-420}"

failed=0
step=0

pass() { printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
skip() { printf '  \033[33mWARN\033[0m  %s\n' "$1"; }

fail() {
	printf '  \033[31mFAIL\033[0m  %s\n' "$1"
	failed=$((failed + 1))
}

check() {
	step=$((step + 1))
	printf '\n%d. %s\n' "$step" "$1"
}

GF_USER="${GF_ADMIN_USER:-}"
GF_PASS="${GF_ADMIN_PASSWORD:-}"
if [[ -z "$GF_USER" && -f .env.lgtm ]]; then
	GF_USER=$(sed -n 's/^GF_ADMIN_USER=//p' .env.lgtm | tail -1)
	GF_PASS=$(sed -n 's/^GF_ADMIN_PASSWORD=//p' .env.lgtm | tail -1)
fi
GF_USER="${GF_USER:-admin}"

grafana() { curl -s --max-time 10 -u "$GF_USER:$GF_PASS" "$GRAFANA_URL$1" "${@:2}"; }

# Rules are the only list items in these files that open with a uid. Contact points
# open with a type.
UIDS=$(find "$ALERT_DIR" -name '*.yaml' -exec sed -n 's/^ *- uid: *//p' {} + | sort)
[[ -n "$UIDS" ]] || {
	printf 'no alert rules under %s\n' "$ALERT_DIR"
	exit 1
}

# ── 1. Grafana accepted them ──────────────────────────────────────────────────
check "Grafana loaded every rule in the files"
provisioned=$(grafana /api/v1/provisioning/alert-rules)
if ! printf '%s' "$provisioned" | jq -e 'type == "array"' >/dev/null 2>&1; then
	fail "cannot list alert rules as '$GF_USER' at $GRAFANA_URL — is it up, and is GF_ADMIN_PASSWORD right?"
	exit "$failed"
fi
for uid in $UIDS; do
	if printf '%s' "$provisioned" | jq -e --arg uid "$uid" 'any(.[]; .uid == $uid)' >/dev/null; then
		pass "$uid"
	else
		fail "$uid is not in Grafana — check: docker compose logs grafana"
	fi
done

# ── 2. every series they read exists ──────────────────────────────────────────
# Selector by selector rather than the whole expression: "writes failing" joins
# Loki and Tempo with `or`, so one renamed metric would hide behind the other.
check "every metric the rules read exists in Prometheus"
for uid in $UIDS; do
	selectors=$(printf '%s' "$provisioned" |
		jq -r --arg uid "$uid" '.[] | select(.uid == $uid) | .data[].model.expr // empty' |
		grep -oE '[a-zA-Z_:][a-zA-Z0-9_:]*\{[^}]*\}' | sort -u)
	[[ -n "$selectors" ]] || fail "$uid — no metric found in its query"
	while IFS= read -r selector; do
		[[ -n "$selector" ]] || continue
		n=$(curl -sG --max-time 15 "$PROM_URL/api/v1/query" \
			--data-urlencode "query=$selector" | jq -r '.data.result // [] | length')
		[[ "${n:-0}" -gt 0 ]] &&
			pass "$uid — ${selector%%\{*} → $n series" ||
			fail "$uid — no data: $selector"
	done <<<"$selectors"
done

# ── 3. they evaluate, and their messages render ───────────────────────────────
check "every rule evaluates without error"
deadline=$(($(date +%s) + EVAL_TIMEOUT))
while :; do
	rules=$(grafana /api/prometheus/grafana/api/v1/rules | jq -c '[.data.groups[]?.rules[]]' 2>/dev/null)
	# Grafana reports the zero time for a rule that has not run yet.
	pending=$(printf '%s' "${rules:-[]}" | jq -r '.[] | select(.lastEvaluation | startswith("0001-")) | .uid')
	[[ -n "$rules" && -z "$pending" ]] && break
	[[ $(date +%s) -lt $deadline ]] || break
	sleep 3
done

for uid in $UIDS; do
	rule=$(printf '%s' "${rules:-[]}" | jq -c --arg uid "$uid" '.[] | select(.uid == $uid)')
	if [[ -z "$rule" ]]; then
		fail "$uid — not scheduled"
		continue
	fi
	if printf '%s\n' "$pending" | grep -qx "$uid"; then
		fail "$uid — not evaluated within ${EVAL_TIMEOUT}s"
		continue
	fi

	# The instance state, not just `.health`: "Normal (Error, KeepLast)" and
	# "Normal (NoData)" both come with `health: ok`.
	bad=$(printf '%s' "$rule" | jq -r '
		[(select(.health != "ok") | .lastError // .health),
		 (.alerts[]? | .state | select(test("Error|NoData")))] | unique | join("; ")')
	if [[ -n "$bad" ]]; then
		fail "$uid — $bad"
		continue
	fi

	# A template that fails is sent as its own source; one that reads a missing
	# label or value leaves a marker in the text.
	unrendered=$(printf '%s' "$rule" | jq -r '
		[.alerts[]?.annotations[]? | select(test("\\{\\{|\\[no value\\]|%!"))] | first // empty')
	if [[ -n "$unrendered" ]]; then
		fail "$uid — message does not render: $unrendered"
		continue
	fi

	state=$(printf '%s' "$rule" | jq -r .state)
	if [[ "$uid" == "$HEARTBEAT_UID" ]]; then
		[[ "$state" == firing ]] &&
			pass "$uid → firing, as it always should" ||
			fail "$uid is $state — it must always fire, or the outside service raises an alarm"
		continue
	fi
	pass "$uid → $state"
	[[ "$state" != firing ]] || printf '%s' "$rule" |
		jq -r '.alerts[] | select(.state | startswith("Alerting")) | .annotations | .summary + ". " + .description' |
		while IFS= read -r line; do skip "  firing: $line"; done
done

# ── 4. they go to the right place ─────────────────────────────────────────────
check "alerts go to Telegram, and the heartbeat only to its own contact point"
root=$(grafana /api/v1/provisioning/policies | jq -r '.receiver // empty' 2>/dev/null)
[[ "$root" == Telegram ]] &&
	pass "default → Telegram" ||
	fail "default contact point is '${root:-unknown}', not Telegram"

# Where Grafana's alertmanager really sent it, not what the policy file says. It
# hears about an alert a moment after the rule fires.
deadline=$(($(date +%s) + 30))
while :; do
	sent_to=$(grafana /api/alertmanager/grafana/api/v2/alerts |
		jq -r --arg uid "$HEARTBEAT_UID" '
			[.[] | select(.labels.__alert_rule_uid__ == $uid) | .receivers[].name] | unique | join(", ")' 2>/dev/null)
	[[ -z "$sent_to" && $(date +%s) -lt $deadline ]] || break
	sleep 3
done
[[ "$sent_to" == Heartbeat ]] &&
	pass "$HEARTBEAT_UID → Heartbeat" ||
	fail "$HEARTBEAT_UID goes to '${sent_to:-nowhere}', not only to Heartbeat"

finish() {
	printf '\n'
	if [[ "$failed" -eq 0 ]]; then
		printf '\033[32m%s\033[0m\n' "$1"
	else
		printf '\033[31m%d check(s) failed\033[0m\n' "$failed"
	fi
	exit "$failed"
}

# Nothing is broken on purpose while something is already broken.
[[ -n "${OUTAGE:-}" && "$failed" -eq 0 ]] ||
	finish "every alert rule loads, has data, evaluates and is routed"

# ── the slow part ─────────────────────────────────────────────────────────────
CONTACT_POINTS=/api/v1/provisioning/contact-points

# By project label, so it works on whichever compose files started the stack.
stack() { docker compose -p "$COMPOSE_PROJECT" "$@" >/dev/null 2>&1; }

detach_receiver() {
	grafana "$CONTACT_POINTS/verify-Telegram" -X DELETE >/dev/null
	grafana "$CONTACT_POINTS/verify-Heartbeat" -X DELETE >/dev/null
	docker rm -f "$RECEIVER" >/dev/null 2>&1
}

# Everything here also has to be undone when the script is interrupted.
cleanup() {
	stack start prometheus loki
	if [[ "$failed" -gt 0 ]]; then
		printf '\nwhat the receiver got:\n'
		docker logs "$RECEIVER" 2>&1 | tail -20
	fi
	detach_receiver
}

# Adds the receiver beside the real destination of a contact point. Copying
# disableResolveMessage matters: on the heartbeat, a "resolved" would be a ping.
attach_receiver() {
	grafana "$CONTACT_POINTS" |
		jq --arg name "$1" --arg url "http://$RECEIVER:8080/$1" '
			map(select(.name == $name))[0] |
			{uid: ("verify-" + $name), name, type: "webhook", settings: {url: $url}, disableResolveMessage}' |
		grafana "$CONTACT_POINTS" -f -X POST -H 'Content-Type: application/json' -d @- >/dev/null
}

# Every message so far, as one array of {at, to, body}.
received() { docker logs "$RECEIVER" 2>/dev/null | jq -s "$@"; }

pings() { received 'map(select(.to == "/Heartbeat")) | length'; }

more_pings_than() { [[ "$(pings)" -gt "$1" ]]; }

# $1 is firing or resolved.
loki_alert() {
	received -e --arg status "$1" '
		any(.[] | select(.to == "/Telegram") | .body.alerts[];
			.status == $status and .labels.alertname == "Stack component down" and .labels.service == "loki")' >/dev/null
}

# Which "<name> is down" messages were sent since $1, as one line.
reported_down_since() {
	received -r --argjson since "$1" '
		[.[] | select(.to == "/Telegram" and .at >= $since) | .body.alerts[] |
			select(.status == "firing") | .annotations.summary | select(endswith(" is down"))] |
		unique | join(", ")'
}

any_down_since() { [[ -n "$(reported_down_since "$1")" ]]; }

# wait_for <seconds> <command...>, leaving how long it took in $waited.
wait_for() {
	local limit="$1" start
	shift
	start=$(date +%s)
	until "$@"; do
		waited=$(($(date +%s) - start))
		[[ "$waited" -lt "$limit" ]] || return 1
		sleep 5
	done
	waited=$(($(date +%s) - start))
}

# ── 5. a real failure is delivered, and so is its end ─────────────────────────
check "stopping Loki is reported, and so is its recovery (about 15 minutes)"
detach_receiver # left behind if an earlier run was killed
trap cleanup EXIT
docker run -d --name "$RECEIVER" --network "${COMPOSE_PROJECT}_obs" python:3.13-slim python -c '
import http.server, json, time

class Receiver(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(200)
        self.end_headers()
        print(json.dumps({"at": int(time.time()), "to": self.path, "body": body}), flush=True)

    def log_message(self, *args):
        pass

http.server.HTTPServer(("", 8080), Receiver).serve_forever()
' >/dev/null || {
	fail "cannot start the receiver container"
	finish
}
for name in Telegram Heartbeat; do
	attach_receiver "$name" || {
		fail "cannot add the receiver to the $name contact point"
		finish
	}
done

wait_for "$PING_GAP_MAX" more_pings_than 0 &&
	pass "the heartbeat reaches the receiver" ||
	fail "no heartbeat within ${PING_GAP_MAX}s"

stack stop loki
if wait_for "$ALERT_TIMEOUT" loki_alert firing; then
	pass "\"loki is down\" delivered ${waited}s after it stopped"
else
	fail "no alert about Loki within ${ALERT_TIMEOUT}s"
fi

stack start loki
if wait_for "$ALERT_TIMEOUT" loki_alert resolved; then
	pass "its recovery delivered ${waited}s after it started"
else
	fail "no recovery message about Loki within ${ALERT_TIMEOUT}s"
fi

# Up to now, not up to the last ping, so one that stopped part way is caught too.
gap=$(received 'map(select(.to == "/Heartbeat").at) + [now | floor] | [.[1:], .[:-1]] | transpose | map(.[0] - .[1]) | max // 9999')
[[ "$gap" -le "$PING_GAP_MAX" ]] &&
	pass "the heartbeat kept going meanwhile, never more than ${gap}s apart" ||
	fail "the heartbeat paused for ${gap}s with Prometheus up"

# ── 6. the heartbeat stops with Prometheus, and only Prometheus is blamed ─────
check "stopping Prometheus stops the heartbeat and is reported by name (about 10 minutes)"
# Straight after a ping, so that the next one falls due well inside the wait.
before=$(pings)
wait_for "$PING_GAP_MAX" more_pings_than "$before" || fail "no heartbeat to stop"
before=$(pings)
stopped=$(date +%s)
stack stop prometheus
if wait_for "$PING_GAP_MAX" more_pings_than "$before"; then
	fail "a heartbeat arrived ${waited}s after Prometheus stopped"
else
	pass "no heartbeat for ${waited}s"
fi

# Every query fails now, so a rule covering several components can blame them all.
wait_for "$ALERT_TIMEOUT" any_down_since "$stopped"
blamed=$(reported_down_since "$stopped")
[[ "$blamed" == "Prometheus is down" ]] &&
	pass "\"Prometheus is down\" delivered, and no other component blamed" ||
	fail "with only Prometheus stopped, the messages said: ${blamed:-nothing}"

# ── 7. and comes back with it ─────────────────────────────────────────────────
# Also the control for check 6: a receiver that had died would be silent too.
check "the heartbeat resumes with Prometheus"
stack start prometheus
wait_for "$PING_GAP_MAX" more_pings_than "$before" &&
	pass "first heartbeat ${waited}s after it started" ||
	fail "no heartbeat within ${PING_GAP_MAX}s of Prometheus starting"

finish "every alert rule evaluates, and a real failure is delivered"

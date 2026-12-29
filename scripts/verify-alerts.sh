#!/usr/bin/env bash
#
# Asserts that every provisioned alert rule loaded, evaluates cleanly and still
# has data behind it. Run it a minute or so after the stack is up:
#
#   make demo-up && ./scripts/verify-alerts.sh
#
# Exit code is the number of failed checks, so it works in CI.
#
# It does not ask whether a rule is firing. A firing rule is a working rule, and
# "restarting" is expected to fire on a laptop where the demo comes and goes. The
# heartbeat is the exception: it has to fire, and reach only its own contact point.
#
# It does not prove that a message is delivered: that needs real credentials.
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

grafana() { curl -s --max-time 10 -u "$GF_USER:$GF_PASS" "$GRAFANA_URL$1"; }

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

printf '\n'
if [[ "$failed" -eq 0 ]]; then
	printf '\033[32mevery alert rule loads, has data, evaluates and is routed\033[0m\n'
else
	printf '\033[31m%d check(s) failed\033[0m\n' "$failed"
fi
exit "$failed"

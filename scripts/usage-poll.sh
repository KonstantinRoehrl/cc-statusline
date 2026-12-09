#!/usr/bin/env bash
# Account usage poll, started detached by every statusline.sh run: asks the `claude` CLI for the
# account's rate-limit windows and saves them as one more snapshot, account-usage.limits.json. Owns
# when a poll is due (the interval has passed since the last attempt and no cached reading is fresher
# than the interval), its timeout and its state files. Best-effort: every failure is silent.
# Usage: usage-poll.sh <cache-dir>
exec 2>/dev/null

# $1 value  $2 default -> the value read in base 10, or the default unless it is all digits
number() {
	case "$1" in '' | *[!0-9]*) printf '%d' "$2" ;; *) printf '%d' "$((10#$1))" ;; esac
}

INTERVAL="$(number "${CC_STATUSLINE_USAGE_INTERVAL:-}" 60)" # seconds; 0 turns polling off
TIMEOUT="$(number "${CC_STATUSLINE_USAGE_TIMEOUT:-}" 30)"   # seconds before claude is killed
MAX_BACKOFF=900
STATE=.usage-poll.state # "<last attempt epoch> <consecutive failures>"
LOCK=.usage-poll.lock
RESULT=account-usage.limits.json
REQUEST='{"type":"control_request","request_id":"u1","request":{"subtype":"get_usage"}}'

TO_SNAPSHOT='
	def epoch:
		capture("^(?<t>[0-9-]+T[0-9:]+)(?<f>[.][0-9]+)?(Z|(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2}))$")
		| (.t + "Z" | fromdateiso8601) + ("0" + (.f // "") | tonumber)
		  - (if .s == null then 0
		     else ((.h | tonumber) * 60 + (.m | tonumber)) * (if .s == "-" then -60 else 60 end) end)
		| round;
	# A window without a reset time has not started, which is only credible while it is unused, and
	# limits_merge believes it only in a snapshot whose `source` is "account".
	def window:
		objects | select(.utilization | type == "number")
		| (if .resets_at != null then .resets_at | strings | epoch
		   elif .utilization == 0 then null
		   else empty end) as $r
		| {used_percentage: (.utilization | floor), resets_at: $r};
	[ inputs | fromjson? | objects | select(.type == "control_response") ] | first
	| .response.response | objects | select(.rate_limits_available == true) | .rate_limits | objects
	| . as $limits
	| [ ("five_hour", "seven_day") as $k | {key: $k, value: ($limits[$k] | window)} ] | from_entries
	| select(length > 0) | . + {received_at: $now, source: "account"}'

[ "$INTERVAL" -gt 0 ] || exit 0
mkdir -p "$1" && cd "$1" || exit 0

# Sets FAILURES. The wait doubles with each failure, up to MAX_BACKOFF, and is never below INTERVAL.
due() {
	local last="" now pause
	FAILURES=""
	[ -f "$STATE" ] && read -r last FAILURES <"$STATE"
	last="$(number "$last" 0)"
	FAILURES="$(number "$FAILURES" 0)"
	pause=$((INTERVAL << (FAILURES < 10 ? FAILURES : 10)))
	[ "$pause" -le "$MAX_BACKOFF" ] || pause=$MAX_BACKOFF
	[ "$pause" -ge "$INTERVAL" ] || pause=$INTERVAL
	now="$(date +%s)"
	# An attempt dated in the future (clock set back, damaged file) says nothing about the wait.
	[ "$last" -gt "$now" ] || [ $((now - last)) -ge "$pause" ]
}

# Succeeds when some snapshot holds a reading received less than INTERVAL seconds ago. A stamp of 0
# (age unknown), a missing one or one in the future never counts, so a clock set back cannot stop polling.
fresh_reading() {
	local now newest
	now="$(date +%s)"
	newest="$(awk 1 ./*.limits.json | jq -nRr --argjson now "$now" '[inputs | fromjson? | objects | .received_at | numbers | select(. <= $now) | floor] | max // 0')" || return 1
	[ "$newest" -gt 0 ] && [ $((now - newest)) -lt "$INTERVAL" ]
}

CHILD="" TMP=""
cleanup() {
	[ -z "$CHILD" ] || kill -9 "$CHILD"
	[ -z "$TMP" ] || rm -f "$TMP"
	rmdir "$LOCK"
}

# Writes claude's answer to TMP; fails when claude fails or has to be killed.
ask_claude() {
	local status=0 beat=0
	# Polling is off in the child, so nothing it runs can start another poll.
	printf '%s\n' "$REQUEST" |
		CC_STATUSLINE_USAGE_INTERVAL=0 claude -p --safe-mode --no-session-persistence \
			--input-format stream-json --output-format stream-json --verbose >"$TMP" &
	CHILD=$!
	SECONDS=0
	while kill -0 "$CHILD"; do
		if [ "$SECONDS" -gt "$TIMEOUT" ]; then
			status=1
			kill "$CHILD"
			sleep 1
			kill -9 "$CHILD"
			break
		fi
		# Keeps a live poll's lock from looking abandoned, and its temp file from being pruned as
		# one an interrupted run left behind, however long TIMEOUT is.
		if [ "$SECONDS" -ne "$beat" ]; then
			touch -c "$LOCK" "$TMP"
			beat=$SECONDS
		fi
		sleep 0.2
	done
	wait "$CHILD" || status=1
	CHILD=""
	return "$status"
}

# Succeeds once the result file holds at least one window from a fresh answer.
poll() {
	local snapshot
	TMP="$(mktemp .limits.XXXXXX)" || return 1
	ask_claude || return 1
	snapshot="$(jq -nRc --argjson now "$(date +%s)" "$TO_SNAPSHOT" <"$TMP")" || return 1
	[ -n "$snapshot" ] && printf '%s\n' "$snapshot" >"$TMP" && mv -f "$TMP" "$RESULT"
}

due || exit 0
! fresh_reading || exit 0
# A poll that died without releasing the lock must not stop polling for good.
find "$LOCK" -prune -mmin +2 -exec rmdir {} \;
mkdir "$LOCK" || exit 0
trap cleanup EXIT
trap 'exit 0' HUP INT TERM
{ due && ! fresh_reading; } || exit 0 # another run may have polled, or stamped a reading, between the first check and the lock
STARTED="$(date +%s)"
printf '%s %s\n' "$STARTED" "$FAILURES" >"$STATE" || exit 0
if poll; then FAILURES=0; else FAILURES=$((FAILURES + 1)); fi
printf '%s %s\n' "$STARTED" "$FAILURES" >"$STATE"
exit 0

#!/usr/bin/env bash
# End-to-end smoke tests for scripts/statusline.sh.
# Every case pipes a crafted payload into the script inside a throwaway HOME and cache directory
# and asserts on the rendered output. Plain bash 3.2+ and jq; exits non-zero if any assertion fails.

set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/statusline.sh"
# shellcheck source=scripts/statusline-lib.sh
. "$REPO_ROOT/scripts/statusline-lib.sh" # color constants, so assertions match the script's escapes

SANDBOX="$(mktemp -d)"
trap 'chmod -R u+rwx "$SANDBOX" 2>/dev/null; rm -rf "$SANDBOX"' EXIT
PASSES=0
FAILURES=0

# Script runs get an `mv` that refuses /dev/null, the snapshot target when there is no session_id: a
# regression that reaches the move must not replace the device file when the suite runs as root.
GUARD_BIN="$SANDBOX/bin"
mkdir "$GUARD_BIN"
printf '%s\n' '#!/bin/sh' 'for last; do :; done' '[ "$last" = /dev/null ] && exit 1' 'exec /bin/mv "$@"' >"$GUARD_BIN/mv"
chmod +x "$GUARD_BIN/mv"
# No case may reach the real CLI for account usage.
printf '%s\n' '#!/bin/sh' 'exit 1' >"$GUARD_BIN/claude"
chmod +x "$GUARD_BIN/claude"

BEL=$'\a'

# --- assertions -------------------------------------------------------------
pass() { PASSES=$((PASSES + 1)); }
fail() { # $1 message
	FAILURES=$((FAILURES + 1))
	printf 'FAIL: %s\n' "$1" >&2
}
assert_eq() { # $1 name  $2 expected  $3 actual
	if [ "$2" = "$3" ]; then pass; else fail "$1: expected [$2], got [$3]"; fi
}
assert_contains() { # $1 name  $2 haystack  $3 needle
	case "$2" in *"$3"*) pass ;; *) fail "$1: [$2] does not contain [$3]" ;; esac
}
assert_not_contains() { # $1 name  $2 haystack  $3 needle
	case "$2" in *"$3"*) fail "$1: [$2] unexpectedly contains [$3]" ;; *) pass ;; esac
}
assert_empty_stderr() { # $1 name
	if [ -z "$ERR" ]; then pass; else fail "$1: stderr was not empty: [$ERR]"; fi
}

# --- fixtures ---------------------------------------------------------------
BASE_PAYLOAD='{"model":{"display_name":"Claude"},"session_id":"sess-base","workspace":{"current_dir":"/nonexistent/proj"},"cost":{"total_lines_added":3,"total_lines_removed":1},"context_window":{"used_percentage":23,"total_input_tokens":80000,"context_window_size":200000,"total_output_tokens":300,"current_usage":{"input_tokens":10,"cache_creation_input_tokens":10,"cache_read_input_tokens":80}}}'

now() { date +%s; }

utf8_locale() { # an installed UTF-8 locale, en_US first, or nothing: bash warns when told to use a missing one
	local all
	all="$(locale -a 2>/dev/null | grep -iE '\.utf-?8$')"
	{ grep '^en_US' <<<"$all" || printf '%s\n' "$all"; } | head -n 1
}

payload() { # $1 optional JSON object deep-merged over BASE_PAYLOAD
	local overlay="${1:-}"
	[ -n "$overlay" ] || overlay='{}'
	jq -cn --argjson base "$BASE_PAYLOAD" --argjson overlay "$overlay" '$base * $overlay'
}

fresh_sandbox() { # per-case HOME and cache directory
	CASE_DIR="$(mktemp -d "$SANDBOX/case.XXXXXX")"
	HOME_DIR="$CASE_DIR/home"
	CACHE="$CASE_DIR/cache"
	mkdir -p "$HOME_DIR/.claude" "$CACHE" "$CASE_DIR/bin"
}

windows_json() { # $1 five_hour pct  $2 five_hour resets_at  [$3 seven_day pct  $4 seven_day resets_at] -> rate-limit windows
	jq -cn --argjson fp "$1" --argjson fr "$2" --arg wp "${3:-}" --arg wr "${4:-}" \
		'{five_hour: {used_percentage: $fp, resets_at: $fr}}
		 + (if $wp == "" then {} else {seven_day: {used_percentage: ($wp | tonumber), resets_at: ($wr | tonumber)}} end)'
}

write_snapshot() { # $1 file stem, then the windows_json arguments -> a cache file another session would have written
	local stem="$1"
	shift
	windows_json "$@" >"$CACHE/$stem.limits.json"
}

limits_payload() { # windows_json arguments -> BASE_PAYLOAD with those rate_limits
	local windows
	windows="$(windows_json "$@")"
	payload "$(jq -cn --argjson w "$windows" '{rate_limits: $w}')"
}

write_stamped_snapshot() { # $1 file stem  $2 received_at  $3 api_ms, then the windows_json arguments -> a cache file in the current format
	local stem="$1" at="$2" api="$3"
	shift 3
	windows_json "$@" | jq -c --argjson at "$at" --argjson api "$api" '. + {api_ms: $api, received_at: $at}' >"$CACHE/$stem.limits.json"
}

api_payload() { # $1 api_ms, then the windows_json arguments -> limits_payload with that cost.total_api_duration_ms
	local api="$1"
	shift
	limits_payload "$@" | jq -c --argjson api "$api" '.cost.total_api_duration_ms = $api'
}

snapshot_field() { # $1 file stem  $2 jq filter
	jq -r "$2" "$CACHE/$1.limits.json" 2>/dev/null
}

assert_stamped_since() { # $1 name  $2 file stem  $3 epoch the received_at must not precede
	local at
	at="$(snapshot_field "$2" '.received_at // 0')"
	if [ "${at:-0}" -ge "$3" ]; then pass; else fail "$1: received_at [$at] is older than $3"; fi
}

run_sl() { # $1 payload -> sets OUT (stdout), ERR (stderr)
	local err_file="$CASE_DIR/stderr"
	# Polling is off unless POLL_INTERVAL is set; set but empty leaves the script its default interval.
	OUT="$(printf '%s' "$1" | env -u CLAUDE_CONFIG_DIR -u COLUMNS -u CC_STATUSLINE_MARGIN ${FIT_COLUMNS:+COLUMNS=$FIT_COLUMNS} ${FIT_MARGIN:+CC_STATUSLINE_MARGIN=$FIT_MARGIN} ${FIT_LC_ALL:+LC_ALL=$FIT_LC_ALL} PATH="$CASE_DIR/bin:$GUARD_BIN:$PATH" HOME="$HOME_DIR" CC_STATUSLINE_CACHE_DIR="$CACHE" \
		CC_STATUSLINE_USAGE_INTERVAL="${POLL_INTERVAL-0}" CC_STATUSLINE_USAGE_TIMEOUT="${POLL_TIMEOUT:-30}" "$SCRIPT" 2>"$err_file")"
	ERR="$(cat "$err_file")"
}

strip_ansi() { sed -e "s/${ESC}\[[0-9;]*m//g" -e "s/${ESC}\]8;;[^${BEL}]*${BEL}//g"; }
plain_line() { printf '%s\n' "$OUT" | strip_ansi | sed -n "${1}p"; } # $1 line number, ANSI removed
raw_line() { printf '%s\n' "$OUT" | sed -n "${1}p"; }                 # $1 line number, escapes kept

col_of() { # $1 line number  $2 label -> character offset (not bytes) where the label starts
	plain_line "$1" | jq -Rr --arg label "$2" 'split($label) | if length > 1 then .[0] | length else -1 end'
}

assert_four_lines() { # $1 name
	assert_eq "$1: line count" 4 "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')"
}

assert_aligned() { # $1 name -> the right column starts at one offset on all four lines
	local dir rolling week tokens
	dir="$(col_of 1 dir)"; rolling="$(col_of 2 rolling)"; week="$(col_of 3 week)"; tokens="$(col_of 4 tokens)"
	if [ "$dir" -gt 0 ] && [ "$dir" = "$rolling" ] && [ "$rolling" = "$week" ] && [ "$week" = "$tokens" ]; then
		pass
	else
		fail "$1: right column offsets differ (dir=$dir rolling=$rolling week=$week tokens=$tokens)"
	fi
}

# --- cases: baseline --------------------------------------------------------
case_baseline_minimal_payload() {
	run_sl '{"model":{"display_name":"Claude"}}'
	assert_four_lines "minimal payload"
	assert_empty_stderr "minimal payload"
	assert_contains "minimal payload rolling" "$(plain_line 2)" "n/a"
	assert_aligned "minimal payload"
}

case_baseline_full_payload() {
	local reset
	reset=$(($(now) + 3600))
	run_sl "$(limits_payload 30 "$reset" 50 "$((reset + 86400))")"
	assert_four_lines "full payload"
	assert_empty_stderr "full payload"
	assert_contains "full payload rolling" "$(plain_line 2)" " 30%"
	assert_contains "full payload week" "$(plain_line 3)" " 50%"
	assert_aligned "full payload"
}

# --- cases: shared rate-limit snapshots -------------------------------------
case_limits_later_reading_wins() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-a $((t - 60)) 1 26 "$reset"
	write_stamped_snapshot sess-b $((t - 30)) 1 7 "$reset"
	run_sl "$(payload)"
	assert_contains "same window: later reading wins" "$(plain_line 2)" "  7%"
	assert_empty_stderr "later reading"
	assert_aligned "later reading"
}

case_limits_same_second_higher_wins() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-a $((t - 30)) 1 26 "$reset"
	write_stamped_snapshot sess-b $((t - 30)) 1 7 "$reset"
	run_sl "$(payload)"
	assert_contains "same second: higher wins, first file" "$(plain_line 2)" " 26%"
	write_stamped_snapshot sess-a $((t - 30)) 1 7 "$reset"
	write_stamped_snapshot sess-b $((t - 30)) 1 26 "$reset"
	run_sl "$(payload)"
	assert_contains "same second: higher wins, second file" "$(plain_line 2)" " 26%"
}

case_limits_usage_reset_beats_stale_snapshots() {
	local t reset week
	t=$(now)
	reset=$((t + 3600))
	week=$((t + 86400))
	write_snapshot sess-unstamped 100 "$reset" 100 "$week"
	write_stamped_snapshot sess-stamped $((t - 600)) 1 100 "$reset" 100 "$week"
	run_sl "$(api_payload 5000 52 "$reset" 52 "$week")"
	assert_contains "rolling shows the post-reset reading" "$(plain_line 2)" " 52%"
	assert_contains "weekly shows the post-reset reading" "$(plain_line 3)" " 52%"
	assert_empty_stderr "usage reset"
	assert_aligned "usage reset"
}

case_limits_unchanged_session_keeps_its_stamp() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-base $((t - 600)) 5000 7 "$reset"
	write_stamped_snapshot sess-other $((t - 300)) 1 26 "$reset"
	run_sl "$(api_payload 5000 7 "$reset")"
	assert_contains "idle session shows another session's newer reading" "$(plain_line 2)" " 26%"
	assert_eq "unchanged reading keeps received_at" "$((t - 600))" "$(snapshot_field sess-base .received_at)"
}

case_limits_new_reading_refreshes_the_stamp() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-base $((t - 600)) 5000 7 "$reset"
	write_stamped_snapshot sess-other $((t - 300)) 1 26 "$reset"
	run_sl "$(api_payload 6000 7 "$reset")"
	assert_contains "new API response with the same numbers is a new reading" "$(plain_line 2)" "  7%"
	assert_stamped_since "changed api_ms" sess-base "$t"
	assert_eq "snapshot api_ms" 6000 "$(snapshot_field sess-base .api_ms)"
	write_stamped_snapshot sess-base $((t - 600)) 6000 7 "$reset"
	run_sl "$(api_payload 6000 9 "$reset")"
	assert_contains "changed window numbers are a new reading" "$(plain_line 2)" "  9%"
	assert_stamped_since "changed windows" sess-base "$t"
}

case_limits_first_snapshot_is_stamped_now() {
	local t
	t=$(now)
	run_sl "$(api_payload 1234 12 "$((t + 3600))")"
	assert_stamped_since "first snapshot" sess-base "$t"
	assert_eq "first snapshot api_ms" 1234 "$(snapshot_field sess-base .api_ms)"
}

case_limits_old_format_snapshot_is_not_fresh_until_it_changes() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_snapshot sess-base 100 "$reset"
	write_stamped_snapshot sess-other $((t - 300)) 1 52 "$reset"
	run_sl "$(api_payload 5000 100 "$reset")"
	assert_contains "old-format snapshot with the same windows is not fresh" "$(plain_line 2)" " 52%"
	assert_eq "old format, same windows" 0 "$(snapshot_field sess-base .received_at)"
	write_snapshot sess-base 100 "$reset"
	run_sl "$(api_payload 5000 53 "$reset")"
	assert_contains "old-format snapshot with different windows is fresh" "$(plain_line 2)" " 53%"
	assert_stamped_since "old format, different windows" sess-base "$t"
}

case_limits_dropped_lapsed_window_is_not_a_new_reading() {
	local t week
	t=$(now)
	week=$((t + 86400))
	write_stamped_snapshot sess-base $((t - 600)) 5000 90 "$((t - 100))" 7 "$week"
	write_stamped_snapshot sess-other $((t - 300)) 1 40 "$((t + 3600))" 26 "$week"
	run_sl "$(api_payload 5000 90 "$((t - 100))" 7 "$week" | jq -c 'del(.rate_limits.five_hour)')"
	assert_contains "idle session still shows the newer weekly reading" "$(plain_line 3)" " 26%"
	assert_eq "dropped lapsed window keeps received_at" "$((t - 600))" "$(snapshot_field sess-base .received_at)"
	assert_eq "dropped lapsed window stays in the snapshot" 90 "$(snapshot_field sess-base .five_hour.used_percentage)"
	assert_empty_stderr "dropped lapsed window"
}

case_limits_lone_session_shows_its_dropped_window_as_reset() {
	local t week weekly_only run
	t=$(now)
	week=$((t + 86400))
	write_stamped_snapshot sess-base $((t - 600)) 5000 90 "$((t - 100))" 7 "$week"
	weekly_only="$(api_payload 6000 90 "$((t - 100))" 9 "$week" | jq -c 'del(.rate_limits.five_hour)')"
	for run in first second; do
		run_sl "$weekly_only"
		assert_contains "$run run: dropped rolling shows 0%" "$(plain_line 2)" "  0%"
		assert_contains "$run run: dropped rolling reset cell" "$(plain_line 2)" "--:--"
		assert_not_contains "$run run: dropped rolling is not n/a" "$(plain_line 2)" "n/a"
		assert_contains "$run run: weekly stays live" "$(plain_line 3)" "  9%"
		assert_empty_stderr "$run run: lone dropped window"
		assert_aligned "$run run: lone dropped window"
	done
}

case_limits_new_window_replaces_the_lapsed_one() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-base $((t - 600)) 5000 90 "$((t - 100))"
	run_sl "$(api_payload 6000 12 "$reset")"
	assert_eq "snapshot holds the payload's new window" "12 $reset" \
		"$(snapshot_field sess-base '"\(.five_hour.used_percentage) \(.five_hour.resets_at)"')"
}

case_limits_dropped_live_window_is_not_kept() {
	local t week
	t=$(now)
	week=$((t + 86400))
	write_stamped_snapshot sess-base $((t - 600)) 5000 90 "$((t + 3600))" 7 "$week"
	run_sl "$(api_payload 5000 90 "$((t + 3600))" 7 "$week" | jq -c 'del(.rate_limits.five_hour)')"
	assert_eq "dropped live window leaves the snapshot" null "$(snapshot_field sess-base .five_hour)"
	assert_stamped_since "dropped live window" sess-base "$t"
}

case_limits_run_without_rate_limits_keeps_the_snapshot() {
	local t week saved
	t=$(now)
	week=$((t + 86400))
	write_stamped_snapshot sess-base $((t - 600)) 5000 90 "$((t - 100))" 7 "$week"
	saved="$(cat "$CACHE/sess-base.limits.json")"
	run_sl "$(payload)"
	assert_eq "snapshot is untouched" "$saved" "$(cat "$CACHE/sess-base.limits.json")"
	assert_contains "weekly still comes from the snapshot" "$(plain_line 3)" "  7%"
	assert_empty_stderr "run without rate limits"
}

case_limits_session_without_an_api_response_is_not_fresh() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-other $((t - 300)) 1 26 "$reset"
	run_sl "$(api_payload 0 90 "$reset")"
	assert_contains "new session: carried-over limits lose" "$(plain_line 2)" " 26%"
	assert_eq "new session: received_at" 0 "$(snapshot_field sess-base .received_at)"
	write_stamped_snapshot sess-base $((t - 600)) 5000 7 "$reset"
	run_sl "$(api_payload 0 90 "$reset")"
	assert_contains "previous snapshot: carried-over limits lose" "$(plain_line 2)" " 26%"
	assert_eq "previous snapshot: received_at" 0 "$(snapshot_field sess-base .received_at)"
	run_sl "$(api_payload 0 90 "$reset" | jq -c 'del(.session_id)')"
	assert_contains "no session_id: carried-over limits lose" "$(plain_line 2)" " 26%"
	assert_empty_stderr "no API response yet"
}

case_limits_payload_without_api_time_is_stamped_now() {
	local t
	t=$(now)
	run_sl "$(limits_payload 12 "$((t + 3600))")"
	assert_stamped_since "payload without total_api_duration_ms" sess-base "$t"
}

case_limits_payload_without_session_id_counts_as_received_now() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-other $((t - 60)) 1 100 "$reset"
	run_sl "$(limits_payload 52 "$reset" | jq -c 'del(.session_id)')"
	assert_contains "no session_id: payload is the newest reading" "$(plain_line 2)" " 52%"
	assert_eq "no session_id: nothing is written" "sess-other.limits.json" "$(ls -A "$CACHE")"
	assert_empty_stderr "no session_id"
}

case_limits_corrupt_own_snapshot_is_replaced() {
	local t damaged utf8
	t=$(now)
	utf8="$(utf8_locale)" # BSD tr rejects invalid UTF-8 only under a UTF-8 locale
	for damaged in '{"five_hour":' '{"five_hour":\0\0' '{"five_hour":\0377\0376'; do
		printf '%b' "$damaged" >"$CACHE/sess-base.limits.json"
		LC_ALL="$utf8" run_sl "$(api_payload 5000 12 "$((t + 3600))")"
		assert_contains "corrupt own snapshot $damaged" "$(plain_line 2)" " 12%"
		assert_stamped_since "corrupt own snapshot $damaged" sess-base "$t"
		assert_empty_stderr "corrupt own snapshot $damaged"
	done
}

case_limits_writes_session_snapshot() {
	local reset
	reset=$(($(now) + 3600))
	run_sl "$(limits_payload 12 "$reset" 40 "$((reset + 86400))")"
	assert_eq "snapshot five_hour pct" 12 "$(jq -r '.five_hour.used_percentage' "$CACHE/sess-base.limits.json")"
	assert_eq "snapshot seven_day pct" 40 "$(jq -r '.seven_day.used_percentage' "$CACHE/sess-base.limits.json")"
}

case_limits_newer_window_wins() {
	local t
	t=$(now)
	write_snapshot sess-new 5 "$((t + 9000))"
	run_sl "$(limits_payload 80 "$((t + 1000))")"
	assert_contains "newer window beats higher percentage" "$(plain_line 2)" "  5%"
	assert_not_contains "newer window beats higher percentage" "$(plain_line 2)" "80%"
}

case_limits_lapsed_window() {
	local t
	t=$(now)
	write_snapshot sess-old 99 "$((t - 100))" 90 "$((t - 100))"
	run_sl "$(payload)"
	assert_contains "lapsed rolling shows 0%" "$(plain_line 2)" "  0%"
	assert_contains "lapsed rolling reset cell" "$(plain_line 2)" "--:--"
	assert_not_contains "lapsed rolling is not n/a" "$(plain_line 2)" "n/a"
	assert_not_contains "lapsed rolling has no burn warning" "$(plain_line 2)" "⚡"
	assert_contains "lapsed weekly shows 0%" "$(plain_line 3)" "  0%"
	assert_contains "lapsed weekly reset cell" "$(plain_line 3)" "--- --:--"
	assert_not_contains "lapsed weekly has no burn warning" "$(plain_line 3)" "⚡"
	assert_aligned "lapsed"
}

case_limits_absent_window() {
	run_sl "$(payload)"
	assert_contains "absent rolling" "$(plain_line 2)" "n/a"
	assert_contains "absent weekly" "$(plain_line 3)" "n/a"
}

case_limits_payload_beats_lapsed_cache() {
	local t
	t=$(now)
	write_snapshot sess-old 99 "$((t - 100))"
	run_sl "$(limits_payload 33 "$((t + 3600))")"
	assert_contains "live payload window wins over lapsed cache" "$(plain_line 2)" " 33%"
}

case_limits_corrupt_cache_file() {
	local t reset clean
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-base $((t - 600)) 5000 7 "$reset"
	write_stamped_snapshot sess-usable $((t - 300)) 1 26 "$reset" # must sort directly after sess-truncated
	run_sl "$(api_payload 5000 7 "$reset")"
	clean="$OUT"
	assert_contains "healthy snapshot beats the idle payload" "$(plain_line 2)" " 26%"
	printf '{"five_hour":{"used_perc' >"$CACHE/sess-truncated.limits.json"
	printf '5\n"text"\n[]\n{"five_hour":3}\n' >"$CACHE/sess-wrong-shape.limits.json"
	run_sl "$(api_payload 5000 7 "$reset")"
	assert_eq "corrupt files leave output unchanged" "$clean" "$OUT"
	assert_empty_stderr "corrupt files"
}

case_limits_unusable_cache_dir() {
	local reset good
	reset=$(($(now) + 3600))
	run_sl "$(limits_payload 7 "$reset")"
	good="$OUT"
	: >"$CASE_DIR/not-a-dir"
	CACHE="$CASE_DIR/not-a-dir/cache"
	run_sl "$(limits_payload 7 "$reset")"
	assert_eq "unwritable cache dir degrades to the payload alone" "$good" "$OUT"
	assert_empty_stderr "unwritable cache dir"
}

case_limits_missing_claude_dir() {
	rmdir "$HOME_DIR/.claude"
	run_sl "$(limits_payload 7 "$(($(now) + 3600))")"
	assert_four_lines "missing ~/.claude"
	assert_empty_stderr "missing ~/.claude (debug payload write)"
}

case_limits_float_percentage_is_floored() {
	local reset
	reset=$(($(now) + 3600))
	write_snapshot sess-a 23 "$reset"
	run_sl "$(limits_payload 23.5 "$reset")"
	assert_contains "float percentage floors to match the cached integer" "$(plain_line 2)" " 23%"
	assert_not_contains "float percentage floors to match the cached integer" "$(plain_line 2)" "24%"
}

case_limits_prunes_old_snapshots() {
	local reset
	reset=$(($(now) + 3600))
	write_snapshot sess-stale 50 "$reset"
	touch -t 202001010000 "$CACHE/sess-stale.limits.json"
	run_sl "$(limits_payload 7 "$reset")"
	[ ! -e "$CACHE/sess-stale.limits.json" ] && pass || fail "snapshot older than 8 days was not pruned"
}

age_snapshot() { # $1 file  $2 age in seconds -> backdates the file's mtime (BSD and GNU date)
	local stamp t=$(($(now) - $2))
	stamp="$(date -r "$t" +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$t" +%Y%m%d%H%M.%S)"
	touch -t "$stamp" "$1"
}

case_limits_prune_boundary_is_eight_days() {
	local reset
	reset=$(($(now) + 3600))
	write_snapshot sess-old 50 "$reset"
	write_snapshot sess-recent 50 "$reset"
	age_snapshot "$CACHE/sess-old.limits.json" $((8 * 86400 + 3600))
	age_snapshot "$CACHE/sess-recent.limits.json" $((8 * 86400 - 3600))
	run_sl "$(limits_payload 7 "$reset")"
	[ ! -e "$CACHE/sess-old.limits.json" ] && pass || fail "snapshot 8 days and 1 hour old was not pruned"
	[ -e "$CACHE/sess-recent.limits.json" ] && pass || fail "snapshot 7 days and 23 hours old was pruned"
}

# --- cases: prompt-cache countdown ------------------------------------------
cache_payload() { # $1 seconds until expiry  [$2 ttl, omitted when empty] -> BASE_PAYLOAD with a warm prompt_cache
	payload "$(jq -cn --argjson exp "$(($(now) + $1))" --arg ttl "${2:-}" \
		'{prompt_cache: ({warm: true, caching_observed: true, expires_at: $exp} + (if $ttl == "" then {} else {ttl: $ttl} end))}')"
}

case_countdown_dim_when_plenty_left() {
	run_sl "$(cache_payload 3090 1h)"
	assert_contains "52m left" "$(plain_line 3)" "◷52m"
	assert_contains "52m left is dim" "$(raw_line 3)" "${C_LABEL}◷52m"
	assert_empty_stderr "52m left"
	assert_aligned "52m left"
}

case_countdown_red_when_close_to_eviction() {
	run_sl "$(cache_payload 300 1h)"
	assert_contains "5m left of 1h" "$(raw_line 3)" "${C_RED}◷5m"
	run_sl "$(cache_payload 50 5m)"
	assert_contains "50s left of 5m" "$(raw_line 3)" "${C_RED}◷<1m"
	assert_aligned "50s left"
}

case_countdown_long_ttl_keeps_the_grid_aligned() {
	run_sl "$(cache_payload 72000 24h)"
	assert_contains "20h left, 24h ttl" "$(plain_line 3)" "◷20h"
	assert_empty_stderr "20h left"
	assert_aligned "20h left"
}

case_countdown_unknown_ttl_turns_red_at_one_minute() {
	run_sl "$(cache_payload 90)"
	assert_contains "90s left, no ttl" "$(raw_line 3)" "${C_LABEL}◷2m"
	run_sl "$(cache_payload 45)"
	assert_contains "45s left, no ttl" "$(raw_line 3)" "${C_RED}◷<1m"
}

case_countdown_hidden_without_a_warm_cache() {
	local t variant
	t=$(now)
	for variant in \
		'{}' \
		'{"prompt_cache":null}' \
		'{"prompt_cache":{"warm":false,"caching_observed":true,"ttl":"1h","expires_at":9999999999}}' \
		'{"prompt_cache":{"warm":true,"caching_observed":true,"ttl":"1h","expires_at":null}}' \
		"$(jq -cn --argjson t "$t" '{prompt_cache: {warm: true, caching_observed: false, ttl: "1h", expires_at: ($t + 3000)}}')"; do
		run_sl "$(payload "$variant")"
		assert_not_contains "no countdown for $variant" "$(plain_line 3)" "◷"
		assert_empty_stderr "no countdown for $variant"
		assert_aligned "no countdown for $variant"
	done
}

# --- cases: PR segment ------------------------------------------------------
pr_payload() { # $1 pr object JSON -> BASE_PAYLOAD with that pr
	payload "$(jq -cn --argjson pr "$1" '{pr: $pr}')"
}

case_pr_review_states() {
	run_sl "$(pr_payload '{"number":42,"review_state":"approved"}')"
	assert_contains "approved" "$(plain_line 1)" " #42 ✓"
	assert_contains "approved is green" "$(raw_line 1)" "${C_GREEN}✓"
	run_sl "$(pr_payload '{"number":42,"review_state":"changes_requested"}')"
	assert_contains "changes requested" "$(plain_line 1)" " #42 ✗"
	assert_contains "changes requested is red" "$(raw_line 1)" "${C_RED}✗"
	run_sl "$(pr_payload '{"number":42,"review_state":"pending"}')"
	assert_contains "pending" "$(plain_line 1)" " #42 …"
	assert_contains "pending is dim" "$(raw_line 1)" "${C_LABEL}…"
	run_sl "$(pr_payload '{"number":42,"review_state":"draft"}')"
	assert_contains "draft" "$(plain_line 1)" " #42 ◌"
	assert_contains "draft is dim" "$(raw_line 1)" "${C_LABEL}◌"
	assert_aligned "draft"
}

case_pr_without_review_state() {
	local line
	run_sl "$(pr_payload '{"number":42}')"
	line="$(plain_line 1)"
	assert_contains "number only" "$line" " #42"
	case "$line" in *" #42") pass ;; *) fail "number only: [$line] should end right after the number" ;; esac
	assert_aligned "number only"
}

case_pr_gitlab_merge_request() {
	run_sl "$(pr_payload '{"number":7,"kind":"mr","review_state":"approved"}')"
	assert_contains "merge request" "$(plain_line 1)" " !7 ✓"
}

case_pr_absent() {
	run_sl "$(payload)"
	assert_not_contains "no pr key" "$(plain_line 1)" " #"
	run_sl "$(payload '{"pr":null}')"
	assert_not_contains "pr null" "$(plain_line 1)" " #"
	assert_empty_stderr "pr null"
}

case_pr_survives_branch_truncation() {
	local long_dir
	long_dir="/nonexistent/$(printf 'a%.0s' $(seq 1 60))"
	run_sl "$(payload "$(jq -cn --arg d "$long_dir" '{workspace: {current_dir: $d}, pr: {number: 42, review_state: "approved"}}')")"
	assert_contains "long folder is truncated" "$(plain_line 1)" "…"
	assert_contains "pr survives truncation" "$(plain_line 1)" " #42 ✓"
	assert_aligned "long folder with pr"
}

# --- cases: context meter ---------------------------------------------------
ctx_payload() { # $1 JSON object deep-merged over BASE_PAYLOAD's context_window
	payload "$(jq -cn --argjson c "$1" '{context_window: $c}')"
}

case_ctx_is_a_share_of_the_full_window() {
	run_sl "$(ctx_payload '{"total_input_tokens":90857,"context_window_size":1000000,"used_percentage":23}')"
	assert_contains "full window share" "$(plain_line 2)" "  9% /1M"
	assert_not_contains "used_percentage is ignored" "$(plain_line 2)" "23%"
	assert_contains "window label is muted" "$(raw_line 2)" "${C_LABEL}/1M"
	assert_empty_stderr "full window share"
	assert_aligned "full window share"
}

case_ctx_window_labels() {
	local pair
	for pair in '200000 /200k' '262144 /262k' '1000000 /1M' '1048576 /1M' '1500000 /1.5M' '2000000 /2M'; do
		run_sl "$(ctx_payload "{\"context_window_size\":${pair% *}}")"
		assert_contains "label for ${pair% *}" "$(plain_line 2)" "% ${pair#* } "
		assert_aligned "label for ${pair% *}"
	done
}

case_ctx_colour_follows_the_full_window() {
	run_sl "$(ctx_payload '{"total_input_tokens":80000,"context_window_size":1000000,"used_percentage":90}')"
	assert_contains "8% of the full window is green" "$(raw_line 2)" "$(gradient_worse 8 40 65)  8%"
	run_sl "$(ctx_payload '{"total_input_tokens":140000,"context_window_size":200000,"used_percentage":10}')"
	assert_contains "70% of the full window is red" "$(raw_line 2)" "$(gradient_worse 70 40 65) 70%"
}

case_ctx_unavailable_without_token_counts() {
	local variant
	for variant in '{"total_input_tokens":0}' '{"total_input_tokens":null}' '{"context_window_size":0}' '{"context_window_size":null}'; do
		run_sl "$(ctx_payload "$variant")"
		assert_contains "ctx n/a for $variant" "$(plain_line 2)" "ctx     n/a"
		assert_empty_stderr "ctx n/a for $variant"
		assert_aligned "ctx n/a for $variant"
	done
}

# --- cases: PR link and session markers -------------------------------------
case_pr_url_is_a_link() {
	run_sl "$(pr_payload '{"number":42,"url":"https://github.com/o/r/pull/42","review_state":"approved"}')"
	assert_contains "PR number links to its URL" "$(raw_line 1)" "${ESC}]8;;https://github.com/o/r/pull/42${BEL}#42${ESC}]8;;${BEL}"
	assert_contains "linked PR reads as before" "$(plain_line 1)" " #42 ✓"
	assert_empty_stderr "linked PR"
	assert_aligned "linked PR"
}

case_pr_url_that_is_not_safe_is_not_linked() {
	local variant
	for variant in '{"number":42}' '{"number":42,"url":null}' '{"number":42,"url":7}' \
		'{"number":42,"url":"file:///etc/passwd"}' '{"number":42,"url":"javascript:alert(1)"}' \
		'{"number":42,"url":"https://x.test/\u001b]0;t"}' '{"number":42,"url":"https://x.test/\u0007"}' \
		'{"number":42,"url":"https://x.test/\n"}' '{"number":42,"url":"https://x.test/\u009b"}'; do
		run_sl "$(pr_payload "$variant")"
		assert_not_contains "no link for $variant" "$(raw_line 1)" "]8;;"
		assert_contains "plain number for $variant" "$(plain_line 1)" " #42"
		assert_empty_stderr "no link for $variant"
	done
}

case_fast_mode_marker() {
	local base variant
	run_sl "$(payload)"
	base="$(col_of 1 dir)"
	run_sl "$(payload '{"fast_mode":true,"effort":{"level":"high"},"model":{"display_name":"Opus 5.5"}}')"
	assert_contains "fast mode marker" "$(plain_line 1)" "Opus 5.5 (high) »"
	assert_eq "fast mode keeps the right column" "$base" "$(col_of 1 dir)"
	assert_aligned "fast mode"
	run_sl "$(payload '{"fast_mode":true,"effort":{"level":"medium"},"model":{"display_name":"A very long model name"}}')"
	assert_contains "long name is cut, marker kept" "$(plain_line 1)" "A very long model n »"
	assert_eq "long name keeps the right column" "$base" "$(col_of 1 dir)"
	assert_empty_stderr "fast mode"
	for variant in '{}' '{"fast_mode":false}' '{"fast_mode":null}' '{"fast_mode":"true"}'; do
		run_sl "$(payload "$variant")"
		assert_not_contains "no fast marker for $variant" "$(plain_line 1)" "»"
	done
}

case_worktree_marker() {
	local base variant
	run_sl "$(payload)"
	base="$(col_of 1 dir)"
	run_sl "$(payload '{"workspace":{"git_worktree":"feature-xyz"}}')"
	assert_contains "worktree marker" "$(plain_line 1)" "dir     ⑂ proj"
	assert_not_contains "worktree name is not shown" "$(plain_line 1)" "feature-xyz"
	assert_eq "worktree keeps the right column" "$base" "$(col_of 1 dir)"
	assert_empty_stderr "worktree"
	assert_aligned "worktree"
	for variant in '{}' '{"workspace":{"git_worktree":""}}' '{"workspace":{"git_worktree":null}}'; do
		run_sl "$(payload "$variant")"
		assert_not_contains "no worktree marker for $variant" "$(plain_line 1)" "⑂"
	done
}

case_worktree_marker_survives_truncation() {
	local long_dir
	long_dir="/nonexistent/$(printf 'a%.0s' $(seq 1 60))"
	run_sl "$(payload "$(jq -cn --arg d "$long_dir" '{workspace: {current_dir: $d, git_worktree: "w"}, pr: {number: 42}}')")"
	assert_contains "marker, cut folder and PR" "$(plain_line 1)" "dir     ⑂ $(printf 'a%.0s' $(seq 1 37))… #42"
	assert_aligned "long folder in a worktree"
}

# --- cases: cost estimate ---------------------------------------------------
case_cost_estimate_follows_the_tokens() {
	run_sl "$(payload '{"cost":{"total_cost_usd":1.4161}}')"
	assert_contains "cost after tokens" "$(plain_line 4)" 'tokens  80.0k in · 300 out · ~$1.42'
	assert_empty_stderr "cost"
	assert_aligned "cost"
	run_sl "$(payload '{"cost":{"total_cost_usd":0}}')"
	assert_contains "zero cost" "$(plain_line 4)" '~$0.00'
	run_sl "$(payload '{"cost":{"total_cost_usd":1.4161},"context_window":{"total_input_tokens":null}}')"
	assert_contains "cost beside missing tokens" "$(plain_line 4)" 'tokens  n/a · ~$1.42'
}

case_cost_absent_leaves_the_row_alone() {
	local variant line
	for variant in '{}' '{"cost":{"total_cost_usd":null}}' '{"cost":{"total_cost_usd":"1.4"}}'; do
		run_sl "$(payload "$variant")"
		line="$(plain_line 4)"
		case "$line" in *"300 out") pass ;; *) fail "no cost for $variant: [$line]" ;; esac
		assert_empty_stderr "no cost for $variant"
	done
}

comma_locale() { locale -a 2>/dev/null | grep -iE '^(de_DE|de_AT|fr_FR)\.utf-?8$' | head -n 1; }

case_cost_ignores_a_comma_decimal_locale() {
	local loc
	loc="$(comma_locale)"
	if [ -z "$loc" ]; then
		echo "SKIP: no comma-decimal locale installed"
		return 0
	fi
	LC_ALL="$loc" run_sl "$(payload '{"cost":{"total_cost_usd":1.4161}}')"
	assert_contains "cost under $loc" "$(plain_line 4)" '~$1.42'
	assert_empty_stderr "cost under $loc"
}

# --- cases: expired prompt cache --------------------------------------------
expired_payload() { # [$1 JSON object merged over an expired prompt_cache]
	local overlay="${1:-}"
	[ -n "$overlay" ] || overlay='{}'
	payload "$(jq -cn --argjson exp "$(($(now) - 300))" --argjson o "$overlay" \
		'{prompt_cache: ({warm: false, caching_observed: true, ttl: "1h", expires_at: $exp} + $o)}')"
}

case_cold_cache_is_marked() {
	local variant warm_col
	run_sl "$(cache_payload 3000 1h)"
	warm_col="$(col_of 3 week)"
	for variant in '{"warm":false}' '{"warm":true}'; do
		run_sl "$(expired_payload "$variant")"
		assert_contains "cold marker $variant" "$(raw_line 3)" "${C_RED}◷cold"
		assert_contains "dimmed dots $variant" "$(raw_line 3)" "${C_LABEL}●●●●●●●●${C_TRACK}"
		assert_contains "dimmed percentage $variant" "$(raw_line 3)" "${C_LABEL} 80%"
		assert_eq "cold keeps the right column $variant" "$warm_col" "$(col_of 3 week)"
		assert_empty_stderr "cold $variant"
		assert_aligned "cold $variant"
	done
}

case_cold_marker_needs_evidence() {
	local variant
	for variant in "$(payload)" "$(payload '{"prompt_cache":null}')" \
		"$(expired_payload '{"caching_observed":false}')" "$(expired_payload '{"expires_at":null}')" \
		"$(expired_payload '{"expires_at":"soon"}')" \
		"$(expired_payload | jq -c '.context_window.current_usage = null')"; do
		run_sl "$variant"
		assert_not_contains "no cold marker" "$(plain_line 3)" "cold"
		assert_empty_stderr "no cold marker"
		assert_aligned "no cold marker"
	done
}

# --- cases: account usage poll ----------------------------------------------
run_polling_sl() { POLL_INTERVAL=60 run_sl "$1"; }

stub_claude() { # $1 shell body of a fake claude, run after it records the call; stdin holds the request
	printf '%s\n' '#!/bin/sh' "echo call >>'$CASE_DIR/calls'" "$1" >"$CASE_DIR/bin/claude"
	chmod +x "$CASE_DIR/bin/claude"
}

stub_claude_held() { # a fake claude that stays silent until $CASE_DIR/release exists, for 20 s at most, then leaves $CASE_DIR/ended
	stub_claude "cat >/dev/null; for _ in \$(seq 1 200); do [ -f '$CASE_DIR/release' ] && break; sleep 0.1; done; : >'$CASE_DIR/ended'"
}

usage_response() { # $1 five_hour pct  $2 its resets_at as JSON  $3 week pct  $4 its resets_at as JSON  [$5 rate_limits_available] -> claude's answer
	jq -cn --argjson fp "$1" --argjson fr "$2" --argjson wp "$3" --argjson wr "$4" --argjson ok "${5:-true}" \
		'{type: "control_response", response: {subtype: "success", request_id: "u1", response: {rate_limits_available: $ok,
		  rate_limits: {five_hour: {utilization: $fp, resets_at: $fr}, seven_day: {utilization: $wp, resets_at: $wr}}}}}'
}

stub_usage() { # the usage_response arguments -> a fake claude giving that answer
	usage_response "$@" >"$CASE_DIR/response"
	stub_claude "cat >/dev/null; cat '$CASE_DIR/response'"
}

iso() { # $1 epoch -> JSON timestamp in the poll's format, 200 ms short of that second
	jq -cn --argjson t "$1" '(($t - 1) | todate | rtrimstr("Z")) + ".800000+00:00"'
}

calls() { if [ -f "$CASE_DIR/calls" ]; then wc -l <"$CASE_DIR/calls" | tr -d ' '; else echo 0; fi; }

wait_for_poll() { # blocks until the fake claude has been called and the poll has released its lock
	for _ in $(seq 1 100); do
		[ -f "$CASE_DIR/calls" ] && [ ! -d "$CACHE/.usage-poll.lock" ] && return 0
		sleep 0.1
	done
	fail "poll did not run to completion"
}

failure_count() { cut -d' ' -f2 "$CACHE/.usage-poll.state" 2>/dev/null; }

case_poll_result_beats_an_idle_payload() {
	local t reset week idle
	t=$(now)
	reset=$((t + 3600))
	week=$((t + 86400))
	write_stamped_snapshot sess-base $((t - 600)) 5000 90 "$reset" 80 "$week"
	write_stamped_snapshot account-usage $((t - 3600)) 0 99 "$reset" 99 "$week" # a stale poll result
	stub_usage 12 "$(iso "$reset")" 34 "$(iso "$week")"
	idle="$(api_payload 5000 90 "$reset" 80 "$week")"
	run_polling_sl "$idle"
	wait_for_poll
	run_polling_sl "$idle"
	assert_contains "rolling shows the polled usage" "$(plain_line 2)" " 12%"
	assert_contains "weekly shows the polled usage" "$(plain_line 3)" " 34%"
	assert_eq "poll reset time is rounded to the second" "$reset" "$(snapshot_field account-usage .five_hour.resets_at)"
	assert_stamped_since "poll result" account-usage "$t"
	assert_eq "the fresh poll result and the interval both stop a second poll" 1 "$(calls)"
	assert_empty_stderr "poll result"
	assert_aligned "poll result"
}

case_poll_newer_response_beats_the_poll() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot account-usage $((t - 60)) 0 12 "$reset"
	run_sl "$(api_payload 6000 41 "$reset")"
	assert_contains "a newer response wins" "$(plain_line 2)" " 41%"
}

case_poll_reset_jitter_is_the_same_window() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-other $((t - 300)) 1 90 "$reset"
	write_stamped_snapshot account-usage $((t - 30)) 0 12 "$((reset - 30))"
	run_sl "$(payload)"
	assert_contains "reset times 30 s apart are one window" "$(plain_line 2)" " 12%"
	write_stamped_snapshot account-usage $((t - 30)) 0 12 "$((reset - 90))"
	run_sl "$(payload)"
	assert_contains "reset times 90 s apart are two windows" "$(plain_line 2)" " 90%"
}

case_poll_unused_window_supersedes_older_readings() {
	local t reset week idle
	t=$(now)
	reset=$((t + 3600))
	week=$((t + 86400))
	write_stamped_snapshot sess-base $((t - 600)) 5000 90 "$reset" 80 "$week"
	stub_usage 0 null 34 "$(iso "$week")"
	idle="$(api_payload 5000 90 "$reset" 80 "$week")"
	run_polling_sl "$idle"
	wait_for_poll
	run_polling_sl "$idle"
	assert_contains "unused window shows 0%" "$(plain_line 2)" "  0%"
	assert_contains "unused window has no reset time" "$(plain_line 2)" "--:--"
	assert_contains "the other window is shown" "$(plain_line 3)" " 34%"
	assert_empty_stderr "unused window"
}

case_poll_unused_window_keeps_same_second_readings() {
	local t at
	t=$(now)
	stub_usage 0 null 34 "$(iso "$((t + 86400))")"
	run_polling_sl "$(payload)"
	wait_for_poll
	at="$(snapshot_field account-usage .received_at)"
	write_stamped_snapshot sess-other "$at" 1 26 "$((t + 3600))"
	run_sl "$(payload)"
	assert_contains "a reading from the same second is kept" "$(plain_line 2)" " 26%"
	assert_empty_stderr "same second as an unused window"
}

case_poll_unused_window_yields_to_a_later_reading() {
	local t
	t=$(now)
	stub_usage 0 null 34 "$(iso "$((t + 86400))")"
	run_polling_sl "$(payload)"
	wait_for_poll
	sleep 1 # the session's response must be received in a later second than the poll's answer
	run_sl "$(api_payload 6000 41 "$((t + 3600))")"
	assert_contains "a reading received after the unused window wins" "$(plain_line 2)" " 41%"
	assert_empty_stderr "reading after an unused window"
}

case_limits_unused_shape_is_believed_from_the_poll_only() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot account-usage $((t - 600)) 0 12 "$reset"
	run_sl "$(limits_payload 0 null)"
	assert_contains "payload of that shape hides nothing" "$(plain_line 2)" " 12%"
	assert_empty_stderr "unused shape in the payload"
	write_stamped_snapshot sess-other $((t - 10)) 1 0 null
	run_sl "$(payload)"
	assert_contains "session snapshot of that shape hides nothing" "$(plain_line 2)" " 12%"
	assert_empty_stderr "unused shape in a session snapshot"
	rm "$CACHE/account-usage.limits.json"
	run_sl "$(limits_payload 0 null)"
	assert_contains "alone it is no data" "$(plain_line 2)" "n/a"
	assert_aligned "unused shape alone"
}

case_poll_converts_timezone_offsets() {
	local expected
	expected="$(jq -n '"2099-12-05T13:00:00Z" | fromdateiso8601')"
	stub_usage 5 '"2099-12-05T14:59:59.800081+02:00"' 6 '"2099-12-05T13:00:00Z"'
	TZ=Europe/Vienna run_polling_sl "$(payload)"
	wait_for_poll
	assert_eq "offset and fraction" "$expected" "$(snapshot_field account-usage .five_hour.resets_at)"
	assert_eq "Z without a fraction" "$expected" "$(snapshot_field account-usage .seven_day.resets_at)"
}

case_poll_invocation() {
	local arg
	stub_claude "cat >'$CASE_DIR/request'; pwd -P >'$CASE_DIR/cwd'; echo \"\$CC_STATUSLINE_USAGE_INTERVAL\" >'$CASE_DIR/child-interval'; echo \"\$*\" >'$CASE_DIR/args'"
	run_polling_sl "$(payload)"
	wait_for_poll
	assert_contains "asks for usage" "$(cat "$CASE_DIR/request")" '"subtype":"get_usage"'
	assert_eq "runs in the cache directory" "$(cd "$CACHE" && pwd -P)" "$(cat "$CASE_DIR/cwd")"
	assert_eq "the child cannot poll again" 0 "$(cat "$CASE_DIR/child-interval")"
	for arg in -p --safe-mode --no-session-persistence '--input-format stream-json' '--output-format stream-json' --verbose; do
		assert_contains "argument $arg" " $(cat "$CASE_DIR/args") " " $arg "
	done
}

case_poll_waits_for_the_interval() {
	printf '%s 0\n' "$(now)" >"$CACHE/.usage-poll.state"
	stub_usage 12 null 34 null
	run_polling_sl "$(payload)"
	sleep 1
	assert_eq "recent attempt: source not called" 0 "$(calls)"
}

case_poll_default_interval_is_a_minute() {
	stub_claude 'cat >/dev/null'
	printf '%s 0\n' "$(($(now) - 55))" >"$CACHE/.usage-poll.state"
	POLL_INTERVAL='' run_sl "$(payload)"
	sleep 1
	assert_eq "default interval: not due after 55 s" 0 "$(calls)"
	printf '%s 0\n' "$(($(now) - 60))" >"$CACHE/.usage-poll.state"
	POLL_INTERVAL='' run_sl "$(payload)"
	wait_for_poll
	assert_eq "default interval: due after a minute" 1 "$(calls)"
}

case_poll_success_resets_the_backoff() {
	printf '%s 4\n' "$(($(now) - 1000))" >"$CACHE/.usage-poll.state"
	stub_usage 12 "$(iso "$(($(now) + 3600))")" 34 "$(iso "$(($(now) + 86400))")"
	run_polling_sl "$(payload)"
	wait_for_poll
	assert_eq "success resets the failure count" 0 "$(failure_count)"
}

case_poll_backs_off_after_failures() {
	stub_claude 'exit 1'
	printf '%s 3\n' "$(($(now) - 100))" >"$CACHE/.usage-poll.state"
	run_polling_sl "$(payload)"
	sleep 1
	assert_eq "backing off: source not called" 0 "$(calls)"
	printf '%s 9\n' "$(($(now) - 901))" >"$CACHE/.usage-poll.state"
	run_polling_sl "$(payload)"
	wait_for_poll
	assert_eq "wait is capped at 15 minutes" 10 "$(failure_count)"
}

case_poll_failures_leave_the_payload() {
	local body live reset usable unavailable
	reset="$(iso "$(($(now) + 3600))")"
	usable="$(usage_response 12 "$reset" 34 "$reset")"
	unavailable="$(usage_response 12 "$reset" 34 "$reset" false)"
	for body in 'exit 1' 'cat >/dev/null; echo garbage' \
		"cat >/dev/null; echo '$unavailable'" "cat >/dev/null; echo '$usable'; exit 1"; do
		fresh_sandbox
		stub_claude "$body"
		live="$(api_payload 0 41 "$(($(now) + 3600))")"
		run_polling_sl "$live"
		wait_for_poll
		run_polling_sl "$live"
		assert_contains "payload stays after: $body" "$(plain_line 2)" " 41%"
		assert_empty_stderr "failing source: $body"
		[ ! -e "$CACHE/account-usage.limits.json" ] && pass || fail "a failed poll wrote a result: $body"
		assert_eq "failure is counted: $body" 1 "$(failure_count)"
	done
}

case_poll_is_not_waited_for() {
	stub_claude_held
	POLL_TIMEOUT=600 run_polling_sl "$(payload)"
	[ ! -e "$CASE_DIR/ended" ] && pass || fail "the statusline waited for the poll"
	: >"$CASE_DIR/release"
	wait_for_poll
}

case_poll_hung_source_is_killed() {
	# Leaves a marker only if it is still alive 5 s in, well past the 1 s timeout.
	stub_claude "cat >/dev/null; for _ in \$(seq 1 50); do sleep 0.1; done; : >'$CASE_DIR/survived'"
	POLL_TIMEOUT=1 run_polling_sl "$(payload)"
	wait_for_poll
	assert_eq "hung source counts as a failure" 1 "$(failure_count)"
	[ ! -e "$CASE_DIR/survived" ] && pass || fail "the hung source was not killed"
}

case_poll_survives_a_cancelled_statusline_run() {
	local group
	stub_usage 12 "$(iso "$(($(now) + 3600))")" 34 "$(iso "$(($(now) + 86400))")"
	stub_claude "cat >/dev/null; sleep 1; cat '$CASE_DIR/response'"
	set -m # the run gets a process group of its own, which is what gets killed on cancellation
	run_polling_sl "$(payload)" &
	group=$!
	set +m
	wait "$group"
	for _ in $(seq 1 50); do
		[ -f "$CASE_DIR/calls" ] && break
		sleep 0.1
	done
	kill -TERM -- "-$group" 2>/dev/null
	wait_for_poll
	[ -e "$CACHE/account-usage.limits.json" ] && pass || fail "cancelling the statusline run killed the poll"
}

case_poll_concurrent_runs_start_one() {
	local shared
	stub_claude 'cat >/dev/null; sleep 1'
	shared="$(payload)"
	for _ in 1 2 3 4 5; do
		(run_polling_sl "$shared") &
	done
	wait
	wait_for_poll
	sleep 1
	assert_eq "one poll for five runs" 1 "$(calls)"
}

case_poll_lock() {
	stub_claude 'cat >/dev/null'
	mkdir "$CACHE/.usage-poll.lock"
	run_polling_sl "$(payload)"
	sleep 1
	assert_eq "a fresh lock is respected" 0 "$(calls)"
	age_snapshot "$CACHE/.usage-poll.lock" 600
	run_polling_sl "$(payload)"
	wait_for_poll
	assert_eq "a stale lock expires" 1 "$(calls)"
}

case_poll_long_running_keeps_its_lock() {
	local _
	stub_claude_held
	POLL_TIMEOUT=600 run_polling_sl "$(payload)"
	for _ in $(seq 1 50); do
		[ -f "$CASE_DIR/calls" ] && break
		sleep 0.1
	done
	age_snapshot "$CACHE/.usage-poll.lock" 600 # as if the poll had been running that long
	for _ in $(seq 1 30); do
		[ -z "$(find "$CACHE/.usage-poll.lock" -prune -mmin +2)" ] && break
		sleep 0.1
	done
	rm "$CACHE/.usage-poll.state" # and the interval had passed
	POLL_TIMEOUT=600 run_polling_sl "$(payload)"
	sleep 1
	assert_eq "no second poll beside a live one" 1 "$(calls)"
	: >"$CASE_DIR/release"
	wait_for_poll
}

case_poll_future_attempt_is_due() {
	printf '%s 3\n' "$(($(now) + 86400))" >"$CACHE/.usage-poll.state"
	stub_usage 12 "$(iso "$(($(now) + 3600))")" 34 "$(iso "$(($(now) + 86400))")"
	run_polling_sl "$(payload)"
	wait_for_poll
	assert_eq "an attempt dated in the future does not stop polling" 0 "$(failure_count)"
}

case_poll_can_be_turned_off() {
	stub_usage 12 null 34 null
	run_sl "$(payload)"
	sleep 1
	assert_eq "interval 0 never calls the source" 0 "$(calls)"
}

# --- cases: cache temp files ------------------------------------------------
case_limits_terminated_run_leaves_no_temp_file() {
	local pid
	printf '%s\n' '#!/bin/sh' ": >'$CASE_DIR/mv-started'" 'sleep 30' >"$CASE_DIR/bin/mv"
	chmod +x "$CASE_DIR/bin/mv"
	limits_payload 30 "$(($(now) + 3600))" >"$CASE_DIR/payload"
	{
		set -m
		env -u CLAUDE_CONFIG_DIR PATH="$CASE_DIR/bin:$GUARD_BIN:$PATH" HOME="$HOME_DIR" CC_STATUSLINE_CACHE_DIR="$CACHE" \
			CC_STATUSLINE_USAGE_INTERVAL=0 "$SCRIPT" <"$CASE_DIR/payload" >/dev/null 2>"$CASE_DIR/stderr" &
		pid=$!
		set +m
	} 2>/dev/null
	for _ in $(seq 1 100); do
		[ -e "$CASE_DIR/mv-started" ] && break
		sleep 0.1
	done
	[ -e "$CASE_DIR/mv-started" ] && pass || fail "the run never reached the move"
	kill -TERM -- "-$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
	assert_eq "a terminated run leaves nothing in the cache" "" "$(ls -A "$CACHE")"
	assert_eq "a terminated run prints nothing on stderr" "" "$(cat "$CASE_DIR/stderr")"
}

case_limits_prunes_stale_temp_files_only() {
	local reset
	reset=$(($(now) + 3600))
	: >"$CACHE/.limits.stale0"
	: >"$CACHE/.limits.fresh0"
	write_snapshot sess-week 50 "$reset"
	age_snapshot "$CACHE/.limits.stale0" 660
	age_snapshot "$CACHE/.limits.fresh0" 540
	age_snapshot "$CACHE/sess-week.limits.json" $((7 * 86400))
	run_sl "$(limits_payload 7 "$reset")"
	[ ! -e "$CACHE/.limits.stale0" ] && pass || fail "a temp file 11 minutes old was kept"
	[ -e "$CACHE/.limits.fresh0" ] && pass || fail "a temp file 9 minutes old was pruned"
	[ -e "$CACHE/sess-week.limits.json" ] && pass || fail "a snapshot 7 days old was pruned"
}

case_poll_temp_file_survives_the_prune_while_the_poll_lives() {
	local f tmp=""
	stub_claude_held
	POLL_TIMEOUT=600 run_polling_sl "$(payload)"
	for _ in $(seq 1 50); do
		[ -f "$CASE_DIR/calls" ] && break
		sleep 0.1
	done
	for f in "$CACHE"/.limits.*; do
		[ -e "$f" ] && tmp="${f##*/}"
		break
	done
	if [ -z "$tmp" ]; then
		fail "the poll has no temp file while claude runs"
		: >"$CASE_DIR/release"
		return
	fi
	age_snapshot "$CACHE/$tmp" 1200
	sleep 2 # one beat of the poll's heartbeat
	run_sl "$(limits_payload 7 "$(($(now) + 3600))")"
	[ -e "$CACHE/$tmp" ] && pass || fail "a live poll's temp file was pruned"
	: >"$CASE_DIR/release"
	wait_for_poll
}

# --- cases: poll gate -------------------------------------------------------
case_poll_gate_session_payload_replaces_the_poll() {
	local reset
	reset=$(($(now) + 3600))
	stub_usage 12 "$(iso "$reset")" 34 "$(iso "$reset")"
	run_polling_sl "$(api_payload 5000 41 "$reset")"
	sleep 1
	assert_eq "a payload with fresh usage needs no poll" 0 "$(calls)"
	assert_contains "the payload's usage is shown" "$(plain_line 2)" " 41%"
	assert_empty_stderr "payload-first usage"
}

case_poll_gate_a_fresh_reading_suppresses_the_poll() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-other $((t - 20)) 5000 41 "$reset"
	stub_usage 12 "$(iso "$reset")" 34 "$(iso "$reset")"
	run_polling_sl "$(payload)"
	sleep 1
	assert_eq "a reading 20 s old suppresses the poll" 0 "$(calls)"
	assert_eq "a suppressed poll records no attempt" "" "$(cat "$CACHE/.usage-poll.state" 2>/dev/null)"
}

case_poll_gate_stale_readings_do_not_suppress_the_poll() {
	local t reset seed
	for seed in aged zero future unstamped; do
		fresh_sandbox
		t=$(now)
		reset=$((t + 3600))
		case "$seed" in
		aged) write_stamped_snapshot sess-other $((t - 90)) 5000 41 "$reset" ;;
		zero) write_stamped_snapshot sess-other 0 5000 41 "$reset" ;;
		future) write_stamped_snapshot sess-other $((t + 3600)) 5000 41 "$reset" ;;
		unstamped) write_snapshot sess-other 41 "$reset" ;;
		esac
		stub_usage 12 "$(iso "$reset")" 34 "$(iso "$reset")"
		run_polling_sl "$(payload)"
		wait_for_poll
		assert_eq "a $seed reading does not suppress the poll" 1 "$(calls)"
	done
}

case_poll_gate_a_fresh_poll_result_suppresses_the_next_attempt() {
	local t
	t=$(now)
	stub_usage 12 "$(iso "$((t + 3600))")" 34 "$(iso "$((t + 86400))")"
	run_polling_sl "$(payload)"
	wait_for_poll
	assert_eq "the first run polls" 1 "$(calls)"
	rm "$CACHE/.usage-poll.state" # as if the interval had passed
	run_polling_sl "$(payload)"
	sleep 1
	assert_eq "the poll result just written counts as a fresh reading" 1 "$(calls)"
}

case_poll_gate_follows_the_interval() {
	local t reset
	t=$(now)
	reset=$((t + 3600))
	write_stamped_snapshot sess-other $((t - 90)) 5000 41 "$reset"
	stub_usage 12 "$(iso "$reset")" 34 "$(iso "$reset")"
	POLL_INTERVAL=120 run_sl "$(payload)"
	sleep 1
	assert_eq "a reading 90 s old is fresh at a 120 s interval" 0 "$(calls)"
	run_polling_sl "$(payload)"
	wait_for_poll
	assert_eq "the same reading is stale at a 60 s interval" 1 "$(calls)"
}

# --- cases: terminal width --------------------------------------------------
assert_le() { # $1 name  $2 maximum  $3 actual
	if [ "$3" -le "$2" ]; then pass; else fail "$1: expected at most $2, got $3"; fi
}
assert_matches() { # $1 name  $2 text  $3 extended regular expression
	if printf '%s' "$2" | grep -Eq "$3"; then pass; else fail "$1: [$2] does not match [$3]"; fi
}
assert_ladder() { # $1 name  $2 line  $3 ERE dropped later  $4 ERE dropped earlier -> the later item may only be gone once the earlier one is
	if printf '%s' "$2" | grep -Eq "$3" || ! printf '%s' "$2" | grep -Eq "$4"; then pass; else fail "$1: [$2] lost $3 while still showing $4"; fi
}

widest() { # widest line of OUT in visible characters
	printf '%s\n' "$OUT" | strip_ansi | jq -Rs 'split("\n") | map(length) | max'
}

fit_payload() { # [$1 rolling pct  $2 weekly pct] -> every cell filled; the default percentages raise both early-exhaustion warnings
	local t repo
	t=$(now)
	repo="$CASE_DIR/a-rather-long-project-folder"
	printf '%s\n' '#!/bin/sh' 'echo feat/a-very-long-branch-name-for-the-width-tests' >"$CASE_DIR/bin/git" # the statusline asks git for the branch
	chmod +x "$CASE_DIR/bin/git"
	limits_payload "${1:-95}" "$((t + 1800))" "${2:-80}" "$((t + 3 * 86400))" | jq -c --argjson exp "$((t + 240))" --arg cwd "$repo" '
		.model.display_name = "Claude Fable" | .effort = {level: "xhigh"} | .fast_mode = true
		| .workspace.current_dir = $cwd | .pr = {number: 1234, review_state: "approved"}
		| .cost.total_cost_usd = 12.34 | .cost.total_api_duration_ms = 5000
			| .cost.total_lines_added = 30 | .cost.total_lines_removed = 10
		| .prompt_cache = {warm: true, expires_at: $exp, ttl: "5m"}'
}

dots_in_line() { plain_line "$1" | grep -o '●' | wc -l | tr -d ' '; } # $1 line number

case_fit_unfitted_layouts_are_identical() {
	local payload cols unfitted
	payload="$(fit_payload)"
	run_sl "$payload"
	assert_four_lines "COLUMNS unset"
	assert_empty_stderr "COLUMNS unset"
	unfitted="$(printf '%s' "$OUT" | tr '0-9' '#')"
	for cols in 200 abc 0 -5; do
		FIT_COLUMNS="$cols" run_sl "$payload"
		assert_eq "COLUMNS=$cols leaves the layout alone" "$unfitted" "$(printf '%s' "$OUT" | tr '0-9' '#')"
	done
}

case_fit_80_columns_fits_and_keeps_the_essentials() {
	FIT_COLUMNS=80 run_sl "$(fit_payload)"
	assert_four_lines "80 columns"
	assert_empty_stderr "80 columns"
	assert_le "80 columns: widest line" 76 "$(widest)"
	assert_contains "80 columns: ctx" "$(plain_line 2)" "ctx"
	assert_contains "80 columns: rolling" "$(plain_line 2)" "rolling"
	assert_contains "80 columns: cache" "$(plain_line 3)" "cache"
	assert_contains "80 columns: PR number kept" "$(plain_line 1)" "#1234"
	assert_aligned "80 columns"
}

case_fit_margin_can_be_changed() {
	FIT_COLUMNS=80 FIT_MARGIN=0 run_sl "$(fit_payload)"
	assert_le "margin 0: widest line" 80 "$(widest)"
	if [ "$(widest)" -ge 77 ]; then pass; else fail "margin 0 did not use the extra columns: widest line is $(widest)"; fi
	FIT_COLUMNS=80 FIT_MARGIN=10 run_sl "$(fit_payload)"
	assert_le "margin 10: widest line" 70 "$(widest)"
	assert_empty_stderr "margin 10"
}

case_fit_reductions_follow_the_ladder() {
	local cols payload
	payload="$(fit_payload)"
	for cols in 120 100 90 84 80 76 72 68 66; do
		FIT_COLUMNS="$cols" run_sl "$payload"
		assert_empty_stderr "$cols columns"
		assert_le "$cols columns: widest line" "$((cols - 4))" "$(widest)"
		assert_ladder "$cols columns, rolling line" "$(plain_line 2)" '↻' '⚡'
		assert_ladder "$cols columns, week line" "$(plain_line 3)" '% [A-Z][a-z]{2} [0-9]{2}:[0-9]{2}' '⚡'
		assert_ladder "$cols columns, line 4" "$(plain_line 4)" 'tokens' '~\$'
	done
}

case_fit_only_the_overflowing_line_gives_way() {
	FIT_COLUMNS=80 run_sl "$(fit_payload 30 50)"
	assert_le "calm meters, long branch: widest line" 76 "$(widest)"
	assert_contains "the PR number is kept" "$(plain_line 1)" "#1234"
	assert_contains "rolling keeps its reset clock" "$(plain_line 2)" "↻"
	assert_matches "week keeps its reset clock" "$(plain_line 3)" '% [A-Z][a-z]{2} [0-9]{2}:[0-9]{2}'
	assert_contains "the cost is kept" "$(plain_line 4)" "~\$12.34"
	assert_contains "the tokens are kept" "$(plain_line 4)" "tokens"
}

case_fit_bars_shrink_only_after_everything_else() {
	FIT_COLUMNS=66 run_sl "$(fit_payload)"
	assert_eq "66 columns keep the 10-dot bars" 20 "$(dots_in_line 2)"
	FIT_COLUMNS=62 run_sl "$(fit_payload)"
	assert_four_lines "62 columns"
	assert_le "62 columns: widest line" 58 "$(widest)"
	assert_eq "62 columns shrink the bars to 5 dots" 10 "$(dots_in_line 2)"
	assert_aligned "62 columns"
	assert_empty_stderr "62 columns"
}

case_fit_pr_link_takes_no_room() {
	local base linked plain
	base="$(fit_payload)"
	FIT_COLUMNS=80 run_sl "$base"
	plain="$(printf '%s\n' "$OUT" | strip_ansi)"
	FIT_COLUMNS=80 run_sl "$(printf '%s' "$base" | jq -c '.pr.url = "https://example.com/pull/1234"')"
	linked="$(printf '%s\n' "$OUT" | strip_ansi)"
	assert_contains "the PR link is in the output" "$OUT" "${ESC}]8;;https://example.com/pull/1234${BEL}"
	assert_eq "a PR link leaves the visible layout as it was" "$plain" "$linked"
}

line_widths() { printf '%s\n' "$OUT" | strip_ansi | jq -Rs 'split("\n") | map(length) | join(" ")'; } # visible characters of every OUT line

case_fit_width_is_the_same_in_every_locale() {
	local cols payload utf8 c_widths utf8_widths c_dots utf8_dots
	payload="$(fit_payload)"
	utf8="$(utf8_locale)"
	for cols in 60 70 76 80; do
		FIT_LC_ALL=C FIT_COLUMNS="$cols" run_sl "$payload"
		assert_empty_stderr "C locale, $cols columns"
		assert_le "C locale, $cols columns: widest line" "$((cols - 4))" "$(widest)"
		c_widths="$(line_widths)"
		c_dots="$(dots_in_line 2)"
		[ -n "$utf8" ] || continue
		FIT_LC_ALL="$utf8" FIT_COLUMNS="$cols" run_sl "$payload"
		assert_empty_stderr "$utf8, $cols columns"
		utf8_widths="$(line_widths)"
		utf8_dots="$(dots_in_line 2)"
		assert_eq "$cols columns: line widths under C and $utf8" "$utf8_widths" "$c_widths"
		assert_eq "$cols columns: meter dots under C and $utf8" "$utf8_dots" "$c_dots"
	done
	[ -n "$utf8" ] || echo "SKIP: no UTF-8 locale installed, so the C locale was not compared against one"
}

# --- cases: stacked layout --------------------------------------------------
row_count() { printf '%s\n' "$OUT" | wc -l | tr -d ' '; }

case_fit_40_columns_stacks_six_rows() {
	FIT_COLUMNS=40 run_sl "$(fit_payload)"
	assert_empty_stderr "40 columns"
	assert_eq "40 columns: row count" 6 "$(row_count)"
	assert_le "40 columns: widest row" 36 "$(widest)"
	assert_matches "row 1 is ctx" "$(plain_line 1)" '^ctx '
	assert_matches "row 2 is cache" "$(plain_line 2)" '^cache '
	assert_matches "row 3 is rolling" "$(plain_line 3)" '^rolling '
	assert_matches "row 4 is week" "$(plain_line 4)" '^week '
	assert_contains "row 5 names the model" "$(plain_line 5)" "Claude"
	assert_contains "row 6 shows the lines" "$(plain_line 6)" "+30 -10"
}

case_fit_stacked_rows_without_data_keep_their_place() {
	FIT_COLUMNS=40 run_sl '{"model":{"display_name":"Claude"}}'
	assert_empty_stderr "stacked, no data"
	assert_eq "stacked, no data: row count" 6 "$(row_count)"
	assert_matches "ctx without data" "$(plain_line 1)" '^ctx +n/a'
	assert_matches "cache without data" "$(plain_line 2)" '^cache +n/a'
	assert_matches "rolling without data" "$(plain_line 3)" '^rolling +n/a'
	assert_matches "week without data" "$(plain_line 4)" '^week +n/a'
	assert_contains "activity row" "$(plain_line 6)" "+0 -0"
}

case_fit_stacked_rows_start_from_their_full_content() {
	FIT_COLUMNS=50 run_sl "$(fit_payload)"
	assert_eq "50 columns: row count" 6 "$(row_count)"
	assert_le "50 columns: widest row" 46 "$(widest)"
	assert_contains "rolling keeps its clock" "$(plain_line 3)" "↻"
	assert_contains "rolling keeps its warning" "$(plain_line 3)" "⚡"
	assert_contains "week keeps its warning" "$(plain_line 4)" "⚡"
}

case_fit_stacked_meters_degrade_row_by_row() {
	FIT_COLUMNS=30 run_sl "$(fit_payload)"
	assert_eq "30 columns: row count" 6 "$(row_count)"
	assert_le "30 columns: widest row" 26 "$(widest)"
	assert_eq "30 columns keep the 10-dot bar" 10 "$(dots_in_line 1)"
	assert_not_contains "30 columns drop the rolling clock" "$(plain_line 3)" "↻"
	assert_contains "6th row keeps the lines" "$(plain_line 6)" "+30 -10"
	FIT_COLUMNS=24 run_sl "$(fit_payload)"
	assert_le "24 columns: widest row" 20 "$(widest)"
	assert_eq "24 columns shrink the bar to 5 dots" 5 "$(dots_in_line 3)"
	FIT_COLUMNS=20 run_sl "$(fit_payload)"
	assert_le "20 columns: widest row" 16 "$(widest)"
	assert_eq "20 columns drop the bar" 0 "$(dots_in_line 3)"
	assert_matches "20 columns keep label and percentage" "$(plain_line 3)" '^rolling +95%'
	assert_matches "week stays at 20 columns" "$(plain_line 4)" '^week +80%'
	assert_empty_stderr "20 columns"
}

case_fit_stacked_long_names_still_fit() {
	local payload
	payload="$(fit_payload | jq -c '.model.display_name = "A-very-long-model-display-name-for-the-narrow-test"
		| .workspace.current_dir = "/nonexistent/an-extremely-long-folder-name-that-cannot-possibly-fit-in-the-row"')"
	FIT_COLUMNS=40 run_sl "$payload"
	assert_empty_stderr "long names"
	assert_eq "long names: row count" 6 "$(row_count)"
	assert_le "long names: widest row" 36 "$(widest)"
	assert_matches "the identity row ends in an ellipsis" "$(plain_line 5)" '…$'
}

# --- cases: runner ----------------------------------------------------------
for case_fn in $(compgen -A function | grep '^case_'); do
	fresh_sandbox
	"$case_fn"
done

printf '%d passed, %d failed\n' "$PASSES" "$FAILURES"
[ "$FAILURES" -eq 0 ]

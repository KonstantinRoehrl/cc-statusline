#!/usr/bin/env bash
# Claude Code statusline — 4-line dashboard, strict two-column grid.
# Reads the statusline JSON payload on stdin and prints four ANSI-colored lines:
#   left column        right column
#   1) model + effort  | folder · git branch
#   2) ctx meter        | rolling (5h) meter + reset clock
#   3) cache meter       | weekly meter + reset
#   4) lines +/- (session) | tokens in/out · session cost estimate
#
# ASCII/Unicode-block visualizers, no emojis. Color = health (green good, orange
# watch, red bad); for cache-hit the scale inverts since higher is better.
# All date/percentage math is done via jq/bash arithmetic.

JSON="$(cat)"
NOW="$(date +%s)"
# Keep the last raw payload for debugging / discovering new fields. Nothing reads it back; the
# group (not a bare `2>/dev/null` on the command) silences the shell's own "No such file" error.
{ printf '%s' "$JSON" >"$HOME/.claude/statusline-last-payload.json"; } 2>/dev/null || true
# Per-session rate-limit snapshots shared between concurrently running sessions (see limits_merge).
CACHE_DIR="${CC_STATUSLINE_CACHE_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/statusline-cache}"
# Snapshots older than 8 days (the weekly window is 7) can no longer matter. A temp file belongs to
# a write that takes milliseconds, or to the usage poll, whose heartbeat keeps its own fresh.
LIMITS_SNAPSHOT_MAX_MIN=11520
LIMITS_TMP_MAX_MIN=10

# --- jq helper -------------------------------------------------------------
j() { printf '%s' "$JSON" | jq -r "$1" 2>/dev/null; }

# --- shared library (colors, gradient engine, meter primitives) ------------
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# shellcheck source=scripts/statusline-lib.sh
. "$LIB_DIR/statusline-lib.sh"

# Claude Code builds `rate_limits` from this session's own last API response, so an idle session
# shows frozen numbers while other sessions keep spending. Each run therefore saves its snapshot to
# the cache dir and merges everyone's, including the one the account usage poll writes there: the
# newest window wins and, within it, the latest received reading, because usage can be reset without
# `resets_at` changing. File age cannot stand in for `received_at`: idle sessions rewrite their
# snapshot on every run. Best-effort throughout: any failure degrades to the payload.
PAYLOAD_RECEIVED_AT="$NOW" # stands when no stamp can be computed

# `received_at` is now when the windows or the session's total API time differ from its previous
# snapshot, and otherwise stays. It is 0 (age unknown) while that total is exactly 0, as any limits
# are then carried over from before the session's first API response, and for unchanged windows of
# an unstamped snapshot. Claude Code drops a lapsed window from the payload; keeping it from the
# previous snapshot stops the drop from counting as a new reading and still shows it as reset.
limits_save() {
     local sid file=/dev/null at snapshot
     sid="$(j '.session_id // empty')"
     sid="${sid//[^A-Za-z0-9_-]/_}"
     [ -n "$sid" ] && file="$CACHE_DIR/$sid.limits.json"
     # NUL bytes are stripped because bash 4.4+ warns about them in a command substitution; in the C
     # locale, because BSD `tr` otherwise rejects invalid UTF-8 on stderr.
     read -r at snapshot <<<"$(printf '%s' "$JSON" | jq -r --argjson now "$NOW" --arg prev "$(cat "$file" 2>/dev/null | LC_ALL=C tr -d '\000')" '
          (.cost.total_api_duration_ms? // null) as $api
          | ([ $prev | fromjson? | select(type == "object") ] | first) as $old
          | (.rate_limits // {}) | {five_hour, seven_day}
          | with_entries(select(.value | type == "object"))
          | map_values({used_percentage, resets_at})
          | select(length > 0)
          | (($old // {}) | {five_hour, seven_day}
             | with_entries(select((.value | objects | .resets_at | numbers) <= $now))) + .
          | (if $api == 0 then 0
             elif $old == null or ($old | del(.api_ms, .received_at)) != . then $now
             elif ($old.received_at | type) != "number" then 0
             elif $old.api_ms != $api then $now
             else $old.received_at end) as $at
          | "\($at) \(. + {api_ms: $api, received_at: $at} | tojson)"' 2>/dev/null)"
     [ -n "$snapshot" ] || return 0
     PAYLOAD_RECEIVED_AT="$at"
     [ -n "$sid" ] || return 0
     {
          mkdir -p "$CACHE_DIR" || return 0
          # The traps come first, so a signal right after mktemp cannot leak the file. The exit codes
          # are the conventional 128 + signal number; exiting runs the EXIT trap.
          LIMITS_TMP=""
          trap 'rm -f "$LIMITS_TMP"' EXIT
          trap 'exit 129' HUP
          trap 'exit 130' INT
          trap 'exit 143' TERM
          LIMITS_TMP="$(mktemp "$CACHE_DIR/.limits.XXXXXX")" || { trap - EXIT HUP INT TERM; return 0; }
          if printf '%s\n' "$snapshot" >"$LIMITS_TMP"; then mv -f "$LIMITS_TMP" "$file"; else rm -f "$LIMITS_TMP"; fi
          trap - EXIT HUP INT TERM
     } 2>/dev/null
     return 0
}

limits_prune() {
     find "$CACHE_DIR" -maxdepth 1 -type f -name '*.limits.json' -mmin +"$LIMITS_SNAPSHOT_MAX_MIN" -delete 2>/dev/null
     find "$CACHE_DIR" -maxdepth 1 -type f -name '.limits.*' -mmin +"$LIMITS_TMP_MAX_MIN" -delete 2>/dev/null
     return 0
}

# Refreshes the account usage snapshot for a later run, only when no cached reading is fresh; this one
# does not wait. The poll gets its own
# process group, so that Claude Code cancelling a statusline run does not kill it. The group's redirect
# is needed too: under `set -m` the forked child can complain about setpgid before its own applies.
limits_poll() {
     { set -m; "$LIB_DIR/usage-poll.sh" "$CACHE_DIR" </dev/null >/dev/null 2>&1 & set +m; } 2>/dev/null
}

# Merge all snapshots plus this payload; prints "<state> <pct> <resets_at>" for five_hour, then for
# seven_day. State is `ok`; `lapsed` (snapshots exist but no window is running: 0 %, reset time
# unknown); or `absent` (no data anywhere). Sources disagree on a window's reset time by some
# seconds. An unused window has none yet; that shape counts only from the account poll, where it
# voids every reading received before it. `awk 1` terminates every file with a newline so a
# truncated file cannot swallow its neighbour's line; unparsable lines are skipped.
limits_merge() {
     awk 1 "$CACHE_DIR"/*.limits.json 2>/dev/null |
          jq -nRr --argjson now "$NOW" --argjson at "$PAYLOAD_RECEIVED_AT" --arg cur "$JSON" '
               def entries($k): [ .[] | ((.received_at | numbers) // 0) as $at | (.source == "account") as $polled
                    | .[$k]? | select(type == "object")
                    | select((.used_percentage | type) == "number"
                         and ((.resets_at | type) == "number" or ($polled and .used_percentage == 0 and .resets_at == null)))
                    | {p: (.used_percentage | floor), r: (.resets_at | if . == null then . else floor end), at: $at} ];
               def merged($k):
                    entries($k) as $all
                    | if ($all | length) == 0 then "absent 0 0"
                      else ([ $all[] | select(.r == null) | .at ] | max) as $unused
                           | ($all | map(select(.r != null and .r > $now and ($unused == null or .at >= $unused)))) as $live
                           | if ($live | length) == 0 then "lapsed 0 0"
                             else ($live | max_by(.r) | .r) as $r
                                  | "ok \($live | map(select($r - .r < 60)) | max_by([.at, .p]) | .p) \($r)"
                             end
                      end;
               [ inputs | fromjson? | select(type == "object") ]
                    + [ ($cur | fromjson? | .rate_limits? | select(type == "object") | .received_at = $at) ]
               | "\(merged("five_hour")) \(merged("seven_day"))"' 2>/dev/null
}

# Wall-clock reset formatter: epoch seconds -> local HH:MM (e.g. 10:50).
fmt_clock() { # $1 epoch seconds
     local epoch=${1:-0}
     [ "$epoch" -le 0 ] && { printf '%s' '--:--'; return; }
     # GNU date (Linux) takes `-d @epoch`; BSD/macOS date takes `-r epoch`.
     date -d "@$epoch" '+%H:%M' 2>/dev/null || date -r "$epoch" '+%H:%M' 2>/dev/null || printf '%s' '--:--'
}

# Weekday + wall-clock reset formatter: epoch seconds -> "Sat 18:00".
fmt_weekday_clock() { # $1 epoch seconds
     local epoch=${1:-0}
     [ "$epoch" -le 0 ] && { printf -- '--- --:--'; return; }
     # GNU date (Linux) takes `-d @epoch`; BSD/macOS date takes `-r epoch`.
     date -d "@$epoch" '+%a %H:%M' 2>/dev/null || date -r "$epoch" '+%a %H:%M' 2>/dev/null || printf -- '--- --:--'
}

# Rolling-window burn-rate warning: projects the wall-clock time the window's usage would hit 100%
# at the current pace, and prints a warning glyph only when that projection is earlier than the
# window's actual scheduled reset. Silent otherwise (missing data, a window too fresh to
# extrapolate from, on-pace, or already at/past 100%). Serves both the 5h and 7-day windows via the
# window length ($3) and reset formatter ($4).
burn_rate_warning() { # $1 pct(0-100)  $2 resets_at(epoch)  $3 window_len(sec)  $4 formatter-fn
     local pct=$1 resets_at=$2 window_len=$3 fmt=$4 now window_start elapsed remaining time_to_cap projected
     [ -z "$pct" ] && return
     [ -z "$resets_at" ] && return
     now=$(date +%s)
     window_start=$((resets_at - window_len))
     elapsed=$((now - window_start))
     [ "$elapsed" -lt 300 ] && return          # window too fresh to extrapolate
     [ "$pct" -lt 1 ] && return
     remaining=$((100 - pct))
     [ "$remaining" -le 0 ] && return           # already at/over cap
     time_to_cap=$((remaining * elapsed / pct))
     projected=$((now + time_to_cap))
     [ "$projected" -ge "$resets_at" ] && return  # on pace: silent
     printf '%s⚡%s%s' "$C_RED" "$("$fmt" "$projected")" "$RESET"
}

# --- gather fields ---------------------------------------------------------
MODEL="$(j '.model.display_name // "Claude"')"
EFFORT="$(j '.effort.level // empty')"

CWD="$(j '.workspace.current_dir // .cwd // empty')"
BRANCH=""
if [ -n "$CWD" ]; then
     BRANCH="$(git -C "$CWD" branch --show-current 2>/dev/null)"
fi
FOLDER="${CWD##*/}"
if [ -n "$BRANCH" ]; then
     DIRBRANCH="${FOLDER} · ${BRANCH}"
else
     DIRBRANCH="${FOLDER}"
fi
WT_MARK="" DIR_MAX=40
if [ -n "$(j '.workspace.git_worktree | strings')" ]; then WT_MARK="⑂ " DIR_MAX=38; fi
if [ "${#DIRBRANCH}" -gt "$DIR_MAX" ]; then DIRBRANCH="${DIRBRANCH:0:DIR_MAX-1}…"; fi
DIRBRANCH="${WT_MARK}${DIRBRANCH}"

# PR segment ("#42 ✓"), appended after the truncated folder · branch so it is never cut off.
# Claude Code sends `pr` only while an open PR exists; `kind: "mr"` marks a GitLab merge request.
PR_SEG=""
read -r PR_REF PR_STATE <<<"$(j '.pr | select(type == "object" and (.number | type) == "number")
     | "\(if .kind == "mr" then "!" else "#" end)\(.number | floor) \(.review_state // "-")"')"
if [ -n "$PR_REF" ]; then
     case "$PR_STATE" in
             approved) PR_MARK="${C_GREEN}✓" ;;
             changes_requested) PR_MARK="${C_RED}✗" ;;
             pending) PR_MARK="${C_LABEL}…" ;;
             draft) PR_MARK="${C_LABEL}◌" ;;
             *) PR_MARK="" ;;
     esac
     # The URL goes inside a terminal escape sequence, so one holding any control character is dropped.
     PR_URL="$(j '.pr.url | strings | select((startswith("http://") or startswith("https://"))
          and all(explode[]; . > 31 and (. < 127 or . > 159)))')"
     [ -n "$PR_URL" ] && PR_REF="${ESC}]8;;${PR_URL}"$'\a'"${PR_REF}${ESC}]8;;"$'\a'
     PR_SEG=" ${C_VAL}${PR_REF}${PR_MARK:+ }${PR_MARK}${RESET}"
fi

# Share of the model's full window; `used_percentage` is not read.
read -r CTX_PCT CTX_WINDOW <<<"$(j '(.context_window.total_input_tokens | numbers | select(. > 0)) as $t
     | (.context_window.context_window_size | numbers | select(. > 0)) as $w
     | "\($t * 100 / $w | floor) \($w | floor)"')"

CACHE_PCT="$(j '
 (.context_window.current_usage) as $u
 | select($u != null)
 | (($u.cache_read_input_tokens // 0)) as $r
 | (($u.input_tokens // 0) + ($u.cache_creation_input_tokens // 0) + $r) as $den
 | select($den > 0)
 | ($r * 100 / $den) | floor')"

# Set once the cache's expiry has passed, whatever `warm` still says.
CACHE_COLD="$(j '.prompt_cache | objects | select(.caching_observed != false)
     | .expires_at | numbers | select(. <= '"$NOW"') | "cold"')"

limits_save
limits_prune
limits_poll
read -r FH_STATE FH_PCT FH_RESETS_AT WK_STATE WK_PCT WK_RESETS_AT <<<"$(limits_merge)"
[ "${FH_STATE:-absent}" = absent ] && FH_PCT=""
[ "${WK_STATE:-absent}" = absent ] && WK_PCT=""

LINES_ADDED="$(j '.cost.total_lines_added // 0')"
LINES_REMOVED="$(j '.cost.total_lines_removed // 0')"
TOTAL_IN="$(j '.context_window.total_input_tokens // empty')"
TOTAL_OUT="$(j '.context_window.total_output_tokens // empty')"
COST="$(j '.cost.total_cost_usd | numbers')"

LBLW=8
GUT="   "
METER_W=15 # mseg: 10-dot bar + space + 4-wide percentage
COL_W=21   # visible width of every left-column value: a meter plus room for " /200k" or " ◷NNm"

# Spaces completing a left-column value that already shows $1 visible characters.
col_pad() { printf '%*s' "$((COL_W > $1 ? COL_W - $1 : 0))" ''; }

# Prompt-cache cell " ◷<text>", padded to COL_W - METER_W visible chars.
cache_cell() { # $1 color  $2 text
     printf ' %s◷%s%s%s' "$1" "$2" "$RESET" "$(col_pad "$((METER_W + 2 + ${#2}))")"
}

# " ◷cold" in red once the cache has expired, the countdown " ◷NNm" while it is warm, nothing
# otherwise. The countdown turns red once 20% of the TTL is left (60 s when the TTL is not 5m/1h).
cache_countdown() {
     local expires ttl ttl_s left txt color
     if [ -n "$CACHE_COLD" ]; then
          cache_cell "$C_RED" cold
          return 0
     fi
     expires="$(j '(.prompt_cache // empty) | select(type == "object" and .warm == true and .caching_observed != false)
             | (.expires_at // empty) | select(type == "number") | floor')"
     [ -n "$expires" ] || return 0
     left=$((expires - NOW))
     [ "$left" -gt 0 ] || return 0
     ttl="$(j '.prompt_cache.ttl // empty')"
     case "$ttl" in 5m) ttl_s=300 ;; 1h) ttl_s=3600 ;; *) ttl_s=0 ;; esac
     # Whole minutes up to 99m, then whole hours, keeping the text within three characters.
     if [ "$left" -lt 60 ]; then
             txt='<1m'
     elif [ "$left" -le $((99 * 60)) ]; then
             txt="$(((left + 59) / 60))m"
     else
             txt="$(((left + 3599) / 3600))h"
     fi
     color="$C_LABEL"
     if [ "$ttl_s" -gt 0 ]; then
             [ $((left * 5)) -le "$ttl_s" ] && color="$C_RED"
     else
             [ "$left" -le 60 ] && color="$C_RED"
     fi
     cache_cell "$color" "$txt"
}

# Colored 4-wide right-justified percentage, e.g. " 62%".
pct4() { printf '%s%3d%%%s' "$2" "$1" "$RESET"; }

# Metric cell: "<label:8><10-dot bar> <pct4>" — 23 visible chars.
mseg() { # $1 label  $2 pct  $3 color
     printf '%s%-*s%s%s %s' \
             "$C_LABEL" "$LBLW" "$1" "$RESET" "$(bar "$2" 10 "$3")" "$(pct4 "$2" "$3")"
}
# Missing-metric cell of equal width: label(8) + "n/a" padded across the left-column value width.
mseg_na() { # $1 label
     printf '%s%-*s%s%s%-*s%s' \
             "$C_LABEL" "$LBLW" "$1" "$RESET" "$C_NA" "$COL_W" 'n/a' "$RESET"
}

# Line 1: identity (model | folder · branch); model padded to the left-column value width.
MODELSTR="$MODEL"
[ -n "$EFFORT" ] && MODELSTR="$MODEL ($EFFORT)"
FAST_MARK="" FAST_W=0
if [ "$(j '.fast_mode == true')" = true ]; then FAST_MARK=" »" FAST_W=2; fi
[ "${#MODELSTR}" -gt "$((COL_W - FAST_W))" ] && MODELSTR="${MODELSTR:0:COL_W-FAST_W}"
# Padded by character count: `printf` field widths count bytes, and "»" is two.
line1="$(printf '%s%-*s%s%s%s%s%s%s' "$C_LABEL" "$LBLW" 'model' "$RESET" "$C_CYAN" "$MODELSTR" "$FAST_MARK" "$(col_pad "$((${#MODELSTR} + FAST_W))")" "$RESET")"
line1="${line1}${GUT}$(printf '%s%-*s%s%s%s%s' "$C_LABEL" "$LBLW" 'dir' "$RESET" "$C_VAL" "$DIRBRANCH" "$RESET")${PR_SEG}"

# Left column: ctx (row A) + cache (row B).
if [ -n "$CTX_PCT" ]; then
     CTX_LABEL="/$(fmt_window "$CTX_WINDOW")"
     left_a="$(mseg 'ctx' "$CTX_PCT" "$(gradient_worse "$CTX_PCT" 40 65)") ${C_LABEL}${CTX_LABEL}${RESET}$(col_pad "$((METER_W + 1 + ${#CTX_LABEL}))")"
else
     left_a="$(mseg_na 'ctx')"
fi
if [ -n "$CACHE_PCT" ]; then
     if [ -n "$CACHE_COLD" ]; then cc="$C_LABEL"; else cc="$(gradient_better "$CACHE_PCT" 70 40)"; fi
     COUNTDOWN="$(cache_countdown)"
     left_b="$(mseg 'cache' "$CACHE_PCT" "$cc")${COUNTDOWN:-$(col_pad "$METER_W")}"
else
     left_b="$(mseg_na 'cache')"
fi

# Right column: rolling 5h (row A) + weekly (row B).
# Rolling shows a wall-clock reset time (e.g. 10:50) behind a "↻" glyph, since a
# session-length countdown is less useful than knowing when the window reopens.
if [ -n "$FH_PCT" ]; then
     fc="$(gradient_worse "$FH_PCT" 60 85)"
     rc="$C_CYAN"; [ "$FH_PCT" -gt 85 ] && rc="$C_RED"
     BURN_WARN="$(burn_rate_warning "$FH_PCT" "$FH_RESETS_AT" 18000 fmt_clock)"
     right_a="$(mseg 'rolling' "$FH_PCT" "$fc") ${rc}↻$(fmt_clock "${FH_RESETS_AT:-0}")${RESET}${BURN_WARN:+ }${BURN_WARN}"
else
     right_a="$(mseg_na 'rolling')"
fi
if [ -n "$WK_PCT" ]; then
     wc="$(gradient_worse "$WK_PCT" 60 85)"
     rc="$C_CYAN"; [ "$WK_PCT" -gt 85 ] && rc="$C_RED"
     WK_BURN="$(burn_rate_warning "$WK_PCT" "$WK_RESETS_AT" 604800 fmt_weekday_clock)"
     right_b="$(mseg 'week' "$WK_PCT" "$wc") ${rc}$(fmt_weekday_clock "${WK_RESETS_AT:-0}")${RESET}${WK_BURN:+ }${WK_BURN}"
else
     right_b="$(mseg_na 'week')"
fi

line2="${left_a}${GUT}${right_a}"
line3="${left_b}${GUT}${right_b}"

# Line 4: session diff size (+added/-removed) + current-context input and latest-response output
# tokens (right column).
# Left-column value is padded to COL_W visible chars, matching the meter rows, so the
# right-column GUT lands in the same place as the dir/rolling/week rows above it.
LINES_PLAIN="+${LINES_ADDED} -${LINES_REMOVED}"
LINES_PAD=$((COL_W - ${#LINES_PLAIN}))
[ "$LINES_PAD" -lt 0 ] && LINES_PAD=0
LINES_VAL="$(printf '%s+%s%s %s-%s%s%*s' "$C_GREEN" "$LINES_ADDED" "$RESET" "$C_RED" "$LINES_REMOVED" "$RESET" "$LINES_PAD" '')"
line4="$(printf '%s%-*s%s%s' "$C_LABEL" "$LBLW" 'lines' "$RESET" "$LINES_VAL")"
if [ -n "$TOTAL_IN" ] && [ -n "$TOTAL_OUT" ]; then
	TOKENS_VAL="$(printf '%s%s in · %s out%s' "$C_VAL" "$(fmt_k "$TOTAL_IN")" "$(fmt_k "$TOTAL_OUT")" "$RESET")"
	line4="${line4}${GUT}$(printf '%s%-*s%s%s' "$C_LABEL" "$LBLW" 'tokens' "$RESET" "$TOKENS_VAL")"
else
	line4="${line4}${GUT}$(printf '%s%-*s%s%s%s' "$C_LABEL" "$LBLW" 'tokens' "$RESET" "$C_NA" 'n/a')${RESET}"
fi

# Formatted under the C locale: a comma-decimal locale rejects jq's number.
if [ -n "$COST" ]; then
     COST="$(LC_ALL=C; printf '%.2f' "$COST" 2>/dev/null)" && line4="${line4}${C_VAL} · ~\$${COST}${RESET}"
fi

printf '%s\n%s\n%s\n%s\n' "$line1" "$line2" "$line3" "$line4"

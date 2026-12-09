#!/usr/bin/env bash
# Claude Code statusline — 4-line dashboard, strict two-column grid.
# Reads the statusline JSON payload on stdin and prints four ANSI-colored lines, reduced step by
# step to fit the terminal's width when COLUMNS says how wide it is (see fit_grid):
#   left column        right column
#   1) model + effort  | folder · git branch
#   2) ctx meter        | rolling (5h) meter + reset clock
#   3) cache meter       | weekly meter + reset
#   4) lines +/- (session) | tokens in/out · session cost estimate
# When even the narrowest grid does not fit, six one-column rows are printed instead: ctx, cache,
# rolling, week, identity, activity (see render_stacked).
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
# Width fitting (see fit_grid): columns kept free beside the terminal's width, the meter dots and the
# folder-and-branch characters of the full grid and of its narrowest.
FIT_MARGIN_DEFAULT=4
BAR_W_DEFAULT=10 BAR_W_NARROW=5
DIR_TEXT_DEFAULT=40 DIR_TEXT_WORKTREE=38 DIR_TEXT_MIN=12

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
# does not wait. The poll gets its own process group, so that Claude Code cancelling a statusline run
# does not kill it. The group's redirect is needed too: under `set -m` the forked child can complain
# about setpgid before its own applies.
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
# Everything that starts a process (jq, the branch lookup, the clock formatters, the cache countdown
# and the burn-rate warnings) runs here, once. render_grid below only assembles these values.
MODEL="$(j '.model.display_name // "Claude"')"
EFFORT="$(j '.effort.level // empty')"
MODEL_TXT="$MODEL"
[ -n "$EFFORT" ] && MODEL_TXT="$MODEL ($EFFORT)"
FAST_MARK="" FAST_W=0
if [ "$(j '.fast_mode == true')" = true ]; then FAST_MARK=" »" FAST_W=2; fi

CWD="$(j '.workspace.current_dir // .cwd // empty')"
BRANCH=""
if [ -n "$CWD" ]; then
     BRANCH="$(git -C "$CWD" branch --show-current 2>/dev/null)"
fi
FOLDER="${CWD##*/}"
if [ -n "$BRANCH" ]; then
     DIR_FULL="${FOLDER} · ${BRANCH}"
else
     DIR_FULL="${FOLDER}"
fi
WT_MARK="" DIR_TEXT_MAX=$DIR_TEXT_DEFAULT
if [ -n "$(j '.workspace.git_worktree | strings')" ]; then WT_MARK="⑂ " DIR_TEXT_MAX=$DIR_TEXT_WORKTREE; fi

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

# " ◷cold" in red once the cache has expired, the countdown " ◷NNm" while it is warm, nothing
# otherwise. The countdown turns red once 20% of the TTL is left (60 s when the TTL is not 5m/1h).
# Sets CACHE_TXT and CACHE_TXT_COLOR.
cache_countdown() {
     local expires ttl ttl_s left
     CACHE_TXT="" CACHE_TXT_COLOR=""
     if [ -n "$CACHE_COLD" ]; then
          CACHE_TXT=cold CACHE_TXT_COLOR="$C_RED"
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
             CACHE_TXT='<1m'
     elif [ "$left" -le $((99 * 60)) ]; then
             CACHE_TXT="$(((left + 59) / 60))m"
     else
             CACHE_TXT="$(((left + 3599) / 3600))h"
     fi
     CACHE_TXT_COLOR="$C_LABEL"
     if [ "$ttl_s" -gt 0 ]; then
             [ $((left * 5)) -le "$ttl_s" ] && CACHE_TXT_COLOR="$C_RED"
     else
             [ "$left" -le 60 ] && CACHE_TXT_COLOR="$C_RED"
     fi
     return 0
}

CTX_COLOR="" CTX_LABEL=""
if [ -n "$CTX_PCT" ]; then
     CTX_COLOR="$(gradient_worse "$CTX_PCT" 40 65)"
     CTX_LABEL="/$(fmt_window "$CTX_WINDOW")"
fi
CACHE_COLOR="" CACHE_TXT="" CACHE_TXT_COLOR=""
if [ -n "$CACHE_PCT" ]; then
     if [ -n "$CACHE_COLD" ]; then CACHE_COLOR="$C_LABEL"; else CACHE_COLOR="$(gradient_better "$CACHE_PCT" 70 40)"; fi
     cache_countdown
fi

# Rolling shows a wall-clock reset time (e.g. 10:50) behind a "↻" glyph, since a
# session-length countdown is less useful than knowing when the window reopens.
FH_COLOR="" FH_RESET_COLOR="" FH_CLOCK="" FH_WARN=""
if [ -n "$FH_PCT" ]; then
     FH_COLOR="$(gradient_worse "$FH_PCT" 60 85)"
     FH_RESET_COLOR="$C_CYAN"; [ "$FH_PCT" -gt 85 ] && FH_RESET_COLOR="$C_RED"
     FH_WARN="$(burn_rate_warning "$FH_PCT" "$FH_RESETS_AT" 18000 fmt_clock)"
     FH_CLOCK="$(fmt_clock "${FH_RESETS_AT:-0}")"
fi
WK_COLOR="" WK_RESET_COLOR="" WK_CLOCK="" WK_WARN=""
if [ -n "$WK_PCT" ]; then
     WK_COLOR="$(gradient_worse "$WK_PCT" 60 85)"
     WK_RESET_COLOR="$C_CYAN"; [ "$WK_PCT" -gt 85 ] && WK_RESET_COLOR="$C_RED"
     WK_WARN="$(burn_rate_warning "$WK_PCT" "$WK_RESETS_AT" 604800 fmt_weekday_clock)"
     WK_CLOCK="$(fmt_weekday_clock "${WK_RESETS_AT:-0}")"
fi

# Input tokens of the current context and output tokens of the latest response.
if [ -n "$TOTAL_IN" ] && [ -n "$TOTAL_OUT" ]; then
     TOKENS_VAL="$(printf '%s%s in · %s out%s' "$C_VAL" "$(fmt_k "$TOTAL_IN")" "$(fmt_k "$TOTAL_OUT")" "$RESET")"
else
     TOKENS_VAL="${C_NA}n/a${RESET}"
fi

# Formatted under the C locale: a comma-decimal locale rejects jq's number.
COST_TXT=""
if [ -n "$COST" ]; then
     COST="$(LC_ALL=C; printf '%.2f' "$COST" 2>/dev/null)" && COST_TXT=" · ~\$${COST}"
fi

# --- rendering --------------------------------------------------------------
# The width-fitting ladder: one entry per knob fit_grid turns down, in the order it does, each as
# "<knob> <line>:<variable>...". An entry runs while an over-budget grid line (1-4) shows what it
# removes: <variable> is set, or empty on the entry for content that is always there. A new segment
# declares its knob and step here, and render_grid honours the knob. fit_grid ends the ladder with two
# steps that flip no knob: the folder and branch text is truncated, then the meter dots shrink. The
# one-column layout reduces within each row instead, in stack_meter, stack_identity and stack_activity.
FIT_STEPS=(
     'SHOW_WARN 2:FH_WARN 3:WK_WARN'
     'SHOW_WK_CLOCK 3:WK_CLOCK'
     'SHOW_FH_CLOCK 2:FH_CLOCK'
     'SHOW_COST 4:COST_TXT'
     'SHOW_TOKENS 4:'
)
for fit_step in "${FIT_STEPS[@]}"; do printf -v "${fit_step%% *}" 1; done
BAR_W=$BAR_W_DEFAULT

# Spaces completing a left-column value that already shows $1 visible characters.
col_pad() { printf '%*s' "$((COL_W > $1 ? COL_W - $1 : 0))" ''; }

# Prompt-cache cell " ◷<text>", padded to COL_W - METER_W visible chars.
cache_cell() { # $1 color  $2 text
     printf ' %s◷%s%s%s' "$1" "$2" "$RESET" "$(col_pad "$((METER_W + 2 + ${#2}))")"
}

# Colored 4-wide right-justified percentage, e.g. " 62%".
pct4() { printf '%s%3d%%%s' "$2" "$1" "$RESET"; }

# Metric cell: "<label:8><BAR_W-dot bar> <pct4>".
mseg() { # $1 label  $2 pct  $3 color
     printf '%s%-*s%s%s %s' \
             "$C_LABEL" "$LBLW" "$1" "$RESET" "$(bar "$2" "$BAR_W" "$3")" "$(pct4 "$2" "$3")"
}
# Missing-metric cell of equal width: label(8) + "n/a" padded across the left-column value width.
mseg_na() { # $1 label
     printf '%s%-*s%s%s%-*s%s' \
             "$C_LABEL" "$LBLW" "$1" "$RESET" "$C_NA" "$COL_W" 'n/a' "$RESET"
}

# Sets line1..line4 from the values gathered above and the knobs; starts no process but the
# subshells of its own helpers.
render_grid() {
     local model_txt="$MODEL_TXT" dir_txt="$DIR_FULL" left_a left_b right_a right_b lines_plain lines_pad lines_val
     METER_W=$((BAR_W + 5)) # mseg: bar + space + 4-wide percentage
     COL_W=$((METER_W + 6)) # visible width of every left-column value: a meter plus room for " /200k" or " ◷NNm"

     # Line 1: identity (model | folder · branch); model padded to the left-column value width.
     [ "${#model_txt}" -gt "$((COL_W - FAST_W))" ] && model_txt="${model_txt:0:COL_W-FAST_W}"
     if [ "${#dir_txt}" -gt "$DIR_TEXT_MAX" ]; then dir_txt="${dir_txt:0:DIR_TEXT_MAX-1}…"; fi
     dir_txt="${WT_MARK}${dir_txt}"
     # Padded by character count: `printf` field widths count bytes, and "»" is two.
     line1="$(printf '%s%-*s%s%s%s%s%s%s' "$C_LABEL" "$LBLW" 'model' "$RESET" "$C_CYAN" "$model_txt" "$FAST_MARK" "$(col_pad "$((${#model_txt} + FAST_W))")" "$RESET")"
     line1="${line1}${GUT}$(printf '%s%-*s%s%s%s%s' "$C_LABEL" "$LBLW" 'dir' "$RESET" "$C_VAL" "$dir_txt" "$RESET")${PR_SEG}"

     # Left column: ctx (row A) + cache (row B).
     if [ -n "$CTX_PCT" ]; then
          left_a="$(mseg 'ctx' "$CTX_PCT" "$CTX_COLOR") ${C_LABEL}${CTX_LABEL}${RESET}$(col_pad "$((METER_W + 1 + ${#CTX_LABEL}))")"
     else
          left_a="$(mseg_na 'ctx')"
     fi
     if [ -n "$CACHE_PCT" ]; then
          left_b="$(mseg 'cache' "$CACHE_PCT" "$CACHE_COLOR")"
          if [ -n "$CACHE_TXT" ]; then left_b="${left_b}$(cache_cell "$CACHE_TXT_COLOR" "$CACHE_TXT")"; else left_b="${left_b}$(col_pad "$METER_W")"; fi
     else
          left_b="$(mseg_na 'cache')"
     fi

     # Right column: rolling 5h (row A) + weekly (row B).
     if [ -n "$FH_PCT" ]; then
          right_a="$(mseg 'rolling' "$FH_PCT" "$FH_COLOR")"
          [ "$SHOW_FH_CLOCK" = 1 ] && right_a="${right_a} ${FH_RESET_COLOR}↻${FH_CLOCK}${RESET}"
          [ "$SHOW_WARN" = 1 ] && [ -n "$FH_WARN" ] && right_a="${right_a} ${FH_WARN}"
     else
          right_a="$(mseg_na 'rolling')"
     fi
     if [ -n "$WK_PCT" ]; then
          right_b="$(mseg 'week' "$WK_PCT" "$WK_COLOR")"
          [ "$SHOW_WK_CLOCK" = 1 ] && right_b="${right_b} ${WK_RESET_COLOR}${WK_CLOCK}${RESET}"
          [ "$SHOW_WARN" = 1 ] && [ -n "$WK_WARN" ] && right_b="${right_b} ${WK_WARN}"
     else
          right_b="$(mseg_na 'week')"
     fi
     line2="${left_a}${GUT}${right_a}"
     line3="${left_b}${GUT}${right_b}"

     # Line 4: session diff size (+added/-removed), then tokens and the session cost estimate (right
     # column). The left-column value is padded to COL_W visible chars, matching the meter rows, so the
     # right-column GUT lands where it does on the rows above; unpadded when nothing follows it.
     lines_plain="+${LINES_ADDED} -${LINES_REMOVED}"
     lines_pad=0
     [ "$SHOW_TOKENS" = 1 ] && lines_pad=$((COL_W - ${#lines_plain}))
     [ "$lines_pad" -lt 0 ] && lines_pad=0
     lines_val="$(printf '%s+%s%s %s-%s%s%*s' "$C_GREEN" "$LINES_ADDED" "$RESET" "$C_RED" "$LINES_REMOVED" "$RESET" "$lines_pad" '')"
     line4="$(printf '%s%-*s%s%s' "$C_LABEL" "$LBLW" 'lines' "$RESET" "$lines_val")"
     [ "$SHOW_TOKENS" = 1 ] && line4="${line4}${GUT}$(printf '%s%-*s%s%s' "$C_LABEL" "$LBLW" 'tokens' "$RESET" "$TOKENS_VAL")"
     [ "$SHOW_COST" = 1 ] && [ -n "$COST_TXT" ] && line4="${line4}${C_VAL}${COST_TXT}${RESET}"
     return 0
}

# --- width fitting ---------------------------------------------------------
# Prints the number of columns a line may use, or nothing when the grid is left as it is: COLUMNS is
# unset, not a number or zero, or the margin leaves nothing.
fit_budget() {
     local margin="${CC_STATUSLINE_MARGIN:-$FIT_MARGIN_DEFAULT}" columns="${COLUMNS-}"
     case "$columns" in '' | *[!0-9]*) return 0 ;; esac
     case "$margin" in *[!0-9]*) margin=$FIT_MARGIN_DEFAULT ;; esac
     columns=$((10#$columns))
     [ "$columns" -gt "$((10#$margin))" ] && printf '%d' "$((columns - 10#$margin))"
     return 0
}

# Prints the number of visible characters of $1: colour and OSC 8 link sequences count nothing and
# every code point one, whatever the locale (in the C locale `${#var}` counts bytes, so the UTF-8
# continuation bytes are dropped first).
visible_width() ( # $1 text; a subshell, so the locale it sets is never restored
     LC_ALL=C
     text="$1" plain=""
     while [[ "$text" == *"$ESC"* ]]; do
          plain="${plain}${text%%"$ESC"*}"
          text="${text#*"$ESC"}"
          case "$text" in
               '['*) text="${text#*m}" ;;
               ']'*) text="${text#*$'\a'}" ;;
          esac
     done
     plain="${plain}${text}"
     plain="${plain//[$'\200'-$'\277']/}"
     printf '%d' "${#plain}"
)

# Renders the grid and records each line's visible width in LINE_W.
render_measured() {
     render_grid
     LINE_W=("$(visible_width "$line1")" "$(visible_width "$line2")" "$(visible_width "$line3")" "$(visible_width "$line4")")
}

line_over() { [ "${LINE_W[$2 - 1]}" -gt "$1" ]; } # $1 budget  $2 line number
grid_over() { line_over "$1" 1 || line_over "$1" 2 || line_over "$1" 3 || line_over "$1" 4; } # $1 budget

# Whether a ladder entry's "<line>:<variable>" pairs ($2...) name an over-budget line (budget $1) that
# shows what the entry removes.
fit_step_applies() { # $1 budget  $2... pairs
     local budget=$1 pair variable
     shift
     for pair in "$@"; do
          line_over "$budget" "${pair%%:*}" || continue
          variable=${pair#*:}
          [ -z "$variable" ] && return 0
          [ -n "${!variable}" ] && return 0
     done
     return 1
}

# Takes the grid down to $1 columns, one reduction at a time, re-rendering after each: the FIT_STEPS
# ladder, then the folder and branch text, then the meter dots. A step runs only while a line over the
# budget shows what it removes, so a long branch costs the meters nothing.
# Returns 1 when a line is still over the budget at the narrowest grid; line1..line4 stay rendered.
fit_grid() { # $1 budget
     local budget=$1 shown n step knob pairs
     render_measured
     for step in "${FIT_STEPS[@]}"; do
          read -r knob pairs <<<"$step"
          # shellcheck disable=SC2086 # the pairs are the words to split
          if fit_step_applies "$budget" $pairs; then
               printf -v "$knob" 0
               render_measured
          fi
     done
     while line_over "$budget" 1; do
          shown=${#DIR_FULL}
          [ "$shown" -gt "$DIR_TEXT_MAX" ] && shown=$DIR_TEXT_MAX
          [ "$shown" -gt "$DIR_TEXT_MIN" ] || break
          n=$((shown - (LINE_W[0] - budget)))
          [ "$n" -lt "$DIR_TEXT_MIN" ] && n=$DIR_TEXT_MIN
          DIR_TEXT_MAX=$n
          render_measured
     done
     if grid_over "$budget"; then
          BAR_W=$BAR_W_NARROW
          render_measured
     fi
     ! grid_over "$budget"
}

# --- stacked layout ---------------------------------------------------------
# Prints $1 cut to $2 visible characters, the last being "…". Colour sequences are kept whole and an
# open link is closed, so the cut leaves no escape sequence unterminated; the caller resets the colour.
cut_visible() ( # $1 text  $2 width; a subshell, so the locale it sets is never restored
     LC_ALL=C
     text="$1" keep=$(($2 - 1)) seen=0 link=0 out="" i=0
     while [ "$i" -lt "${#text}" ]; do
          char="${text:i:1}"
          case "$char" in
               "$ESC")
                    rest="${text:i+1}"
                    case "$rest" in
                         '['*) after="${rest#*m}" ;;
                         ']'*)
                              after="${rest#*$'\a'}"
                              case "$rest" in ']8;;'$'\a'*) link=0 ;; ']8;;'*) link=1 ;; esac
                              ;;
                         *) after="$rest" ;;
                    esac
                    out="${out}${text:i:${#text}-i-${#after}}"
                    i=$((${#text} - ${#after}))
                    ;;
               [$'\200'-$'\277']) out="${out}${char}" i=$((i + 1)) ;;
               *)
                    [ "$seen" -ge "$keep" ] && break
                    out="${out}${char}" seen=$((seen + 1)) i=$((i + 1))
                    ;;
          esac
     done
     [ "$link" = 1 ] && out="${out}${ESC}]8;;"$'\a'
     printf '%s…' "$out"
)

# Meter row "<label> <bar> <pct>" and its trailing cells, reduced as $1 says: 1 drops the warning, 2 the
# trailing cell, 3 shrinks the bar, 4 drops it. A meter without data keeps its row, unpadded.
stack_meter() { # $1 level  $2 label  $3 pct  $4 color  $5 trailing cell  $6 warning
     local level=$1 BAR_W=$BAR_W_DEFAULT COL_W=0
     if [ -z "$3" ]; then ROW="$(mseg_na "$2")"; return 0; fi
     [ "$level" -ge 3 ] && BAR_W=$BAR_W_NARROW
     if [ "$level" -ge 4 ]; then
          ROW="$(printf '%s%-*s%s' "$C_LABEL" "$LBLW" "$2" "$RESET")$(pct4 "$3" "$4")"
          return 0
     fi
     ROW="$(mseg "$2" "$3" "$4")"
     [ "$level" -lt 2 ] && ROW="${ROW}${5}"
     [ "$level" -lt 1 ] && [ -n "$6" ] && ROW="${ROW} ${6}"
     return 0
}

# Sets ROW to the identity row from its parts; folder and branch are left out when empty.
stack_identity_row() { # $1 model  $2 fast mark  $3 folder  $4 branch  $5 PR segment
     ROW="${C_CYAN}${1}${2}${RESET}"
     [ -n "$3" ] && ROW="${ROW}${C_LABEL} · ${C_VAL}${WT_MARK}${3}${RESET}"
     [ -n "$4" ] && ROW="${ROW}${C_LABEL} · ${C_VAL}${4}${RESET}"
     ROW="${ROW}${5}"
}

# Identity row, reduced as $1 says: 1 drops the PR segment, 2 the branch, 3 the effort and the fast
# marker, 4 truncates the folder (never below DIR_TEXT_MIN), 5 truncates the model name.
stack_identity() { # $1 level  $2 budget
     local level=$1 model="$MODEL_TXT" mark="$FAST_MARK" folder="$FOLDER" branch="$BRANCH" pr="$PR_SEG" keep width
     [ "$level" -ge 1 ] && pr=""
     [ "$level" -ge 2 ] && branch=""
     [ "$level" -ge 3 ] && model="$MODEL" mark=""
     stack_identity_row "$model" "$mark" "$folder" "$branch" "$pr"
     if [ "$level" -ge 4 ]; then
          width="$(visible_width "$folder")"
          keep=$((width - $(visible_width "$ROW") + $2))
          [ "$keep" -lt "$DIR_TEXT_MIN" ] && keep=$DIR_TEXT_MIN
          [ "$keep" -lt "$width" ] && folder="$(cut_visible "$folder" "$keep")"
          stack_identity_row "$model" "$mark" "$folder" "$branch" "$pr"
     fi
     if [ "$level" -ge 5 ]; then
          width="$(visible_width "$model")"
          keep=$((width - $(visible_width "$ROW") + $2))
          [ "$keep" -lt 1 ] && keep=1
          [ "$keep" -lt "$width" ] && model="$(cut_visible "$model" "$keep")"
          stack_identity_row "$model" "$mark" "$folder" "$branch" "$pr"
     fi
}

# Activity row: the session's lines, then the tokens and the cost when known; 1 drops the cost, 2 the tokens.
stack_activity() { # $1 level
     ROW="${C_GREEN}+${LINES_ADDED}${RESET} ${C_RED}-${LINES_REMOVED}${RESET}"
     if [ "$1" -lt 2 ] && [ -n "$TOTAL_IN" ] && [ -n "$TOTAL_OUT" ]; then
          ROW="${ROW}${C_VAL} · $(fmt_k "$TOTAL_IN") in · $(fmt_k "$TOTAL_OUT") out${RESET}"
     fi
     [ "$1" -lt 1 ] && [ -n "$COST_TXT" ] && ROW="${ROW}${C_VAL}${COST_TXT}${RESET}"
     return 0
}

# Sets ROW from the builder at the first reduction level up to $2 whose row fits $1 columns, cutting
# what the deepest level leaves over. A builder is called as `builder LEVEL ARGS...`.
stack_row() { # $1 budget  $2 deepest level  $3 builder  $4... its arguments
     local budget=$1 deepest=$2 builder=$3 level=0 width
     shift 3
     "$builder" "$level" "$@"
     width="$(visible_width "$ROW")"
     while [ "$width" -gt "$budget" ] && [ "$level" -lt "$deepest" ]; do
          level=$((level + 1))
          "$builder" "$level" "$@"
          width="$(visible_width "$ROW")"
     done
     [ "$width" -gt "$budget" ] && ROW="$(cut_visible "$ROW" "$budget")${RESET}"
     return 0
}

# Sets row1..row6 for one column: ctx, cache, rolling, week, identity, activity. Each row starts from
# its full content and reduces only itself.
render_stacked() { # $1 budget
     local budget=$1 cache_cell=""
     [ -n "$CACHE_TXT" ] && cache_cell=" ${CACHE_TXT_COLOR}◷${CACHE_TXT}${RESET}"
     stack_row "$budget" 4 stack_meter ctx "$CTX_PCT" "$CTX_COLOR" " ${C_LABEL}${CTX_LABEL}${RESET}"
     row1="$ROW"
     stack_row "$budget" 4 stack_meter cache "$CACHE_PCT" "$CACHE_COLOR" "$cache_cell"
     row2="$ROW"
     stack_row "$budget" 4 stack_meter rolling "$FH_PCT" "$FH_COLOR" " ${FH_RESET_COLOR}↻${FH_CLOCK}${RESET}" "$FH_WARN"
     row3="$ROW"
     stack_row "$budget" 4 stack_meter week "$WK_PCT" "$WK_COLOR" " ${WK_RESET_COLOR}${WK_CLOCK}${RESET}" "$WK_WARN"
     row4="$ROW"
     stack_row "$budget" 5 stack_identity "$budget"
     row5="$ROW"
     stack_row "$budget" 2 stack_activity
     row6="$ROW"
}

FIT_BUDGET="$(fit_budget)"
STACKED=""
if [ -z "$FIT_BUDGET" ]; then
     render_grid
elif ! fit_grid "$FIT_BUDGET"; then
     render_stacked "$FIT_BUDGET"
     STACKED=1
fi

if [ -n "$STACKED" ]; then
     printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$row1" "$row2" "$row3" "$row4" "$row5" "$row6"
else
     printf '%s\n%s\n%s\n%s\n' "$line1" "$line2" "$line3" "$line4"
fi

# cc-statusline

An ANSI dashboard statusline (4 lines, or 6 rows on a narrow terminal) for [Claude Code](https://claude.com/claude-code):

```
model   Sonnet 5 (high)         dir     Programming #42 ✓
ctx     ●●●●●●●●●●   9% /1M     rolling ●●●●●●●●●●  62% ↻10:37
cache   ●●●●●●●●●●  85% ◷50m    week    ●●●●●●●●●●  30% Mon 09:37
lines   +214 -58                tokens  90.8k in · 12.1k out · ~$1.42
```

| Row | Left column | Right column |
|---|---|---|
| 1 | model + effort level, then `»` in fast mode | folder (`⑂` before it in a linked git worktree) · git branch, then the open PR: `#42 ✓` approved, `✗` changes requested, `…` pending, `◌` draft (`!7` for a GitLab merge request); nothing when there is no open PR. The PR number is a clickable link in terminals that support OSC 8 links (Terminal.app shows plain text) |
| 2 | context meter, the share of the model's full context window (named beside it, e.g. `/1M`), not of the auto-compact window | rolling 5h rate-limit meter + reset clock |
| 3 | prompt-cache hit-rate meter + `◷50m` time until the cache goes cold (red in its last 20% of the TTL; whole hours, e.g. `◷20h`, past 99 minutes); once the cache has expired, a dimmed meter with `◷cold` in red | weekly rate-limit meter + weekday-clock reset (⚡ early-exhaustion warning when projected to hit 100% before reset) |
| 4 | session line diff (+added/-removed) | input tokens in the current context · output tokens of the latest response · estimated session cost (`~$1.42`, a list-price estimate, not a subscription bill) |

Meters are dotted bars, gradient-colored by health (green → amber → red as
usage climbs; the cache-hit meter inverts the scale since higher is better).
No emojis. Everything comes from the JSON payload Claude Code feeds the
statusline command on stdin, except that the rolling and weekly meters fall back to
account usage the statusline asks the `claude` CLI for when no session has reported
any lately (see [How it works](#how-it-works)).

## Requirements

- `jq` 1.7+ on `PATH` (`brew install jq` on macOS, `apt install jq` on Linux).
- A 24-bit true-color terminal (iTerm2, Kitty, Alacritty, VS Code's integrated
  terminal, and most modern terminals all qualify) — the gradients use
  `\033[38;2;R;G;Bm` escapes, not the 256-color palette.
- The reset clocks work on macOS and Linux with no setup: they try GNU `date -d @<epoch>` first and fall
  back to BSD `date -r <epoch>`.

## Install

```
claude plugin marketplace add KonstantinRoehrl/cc-statusline
claude plugin install cc-statusline@cc-statusline
```

Claude Code plugins cannot set the `statusLine` key in your personal
`settings.json` automatically — it's a user-level preference, not something a
plugin can inject. After installing, add this to `~/.claude/settings.json`
yourself (merge it in, don't overwrite the rest of the file):

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.claude/plugins/marketplaces/cc-statusline/scripts/statusline.sh",
    "padding": 0,
    "refreshInterval": 30
  }
}
```

Point at the **marketplace clone** path, not the versioned plugin cache path
(`~/.claude/plugins/cache/cc-statusline/cc-statusline/<version>/...`) and not
`${CLAUDE_PLUGIN_ROOT}` — that variable is only substituted inside a plugin's
own manifest-defined commands (hooks, MCP servers), not in your personal
`statusLine.command`, and even there it re-resolves to a version-pinned
directory that changes (and gets garbage-collected ~14 days later) on every
update. The marketplace clone path stays fixed forever; `claude plugin
marketplace update` (which `autoUpdate: true` on the marketplace entry
triggers automatically) `git pull`s new commits into that same directory in
place, so the statusline picks up changes without you touching
`settings.json` again. Start a new session (or run `/statusline`) to pick up
the initial change.

## Narrow terminals

When Claude Code tells the statusline how wide the terminal is (the `COLUMNS` environment variable), the
grid is reduced until every line fits in `COLUMNS` minus a margin of 4 columns, the advice of Claude Code's
documentation, which assumes the `"padding": 0` of the snippet above. Set `CC_STATUSLINE_MARGIN` to a
number of columns to change the margin, and add the value of a non-zero `statusLine.padding` to it. With
a terminal wide enough, with `COLUMNS` missing or not a number, or with a margin that leaves no room, the
grid is printed as shown above.

Reductions happen one at a time, in this order, and a step runs only while a line that is too wide shows
what the step removes, so a long branch name costs the meters nothing:

1. the `⚡` early-exhaustion warnings
2. the weekly reset clock, then the rolling reset clock
3. the session cost, then the tokens cell
4. the folder and branch text, down to at least 12 characters (the PR number and its marker stay)
5. the meter bars, from 10 to 5 dots

When the grid still does not fit after that, the statusline stacks into one column of 6 rows: ctx, cache,
rolling, week, then an identity row (model, folder, branch, PR) and an activity row (lines, tokens, cost).
A meter without data keeps its row and shows `n/a`. Each row starts from its full content and reduces only
itself, so a wide row never costs a narrow one anything:

- a meter row loses its warning, then its reset clock (or the `/200k` or countdown cell), then its bar
  shrinks to 5 dots, then the bar goes, leaving the label and the percentage
- the identity row loses the PR, the branch, then the effort and the fast marker, then the folder is
  truncated (down to at least 12 characters), and last the model name
- the activity row loses the cost, then the tokens
- a row that is still too wide is cut with a trailing `…`

The weekly meter stays in every layout. Below about 20 columns the output is best effort.

Width counts visible characters: colour and link escapes take none, and the count is the same in a UTF-8
and in the C locale. `⚡` is drawn two cells wide by many terminals; the margin and the warnings going
first absorb that.

## Agent panel rows

The plugin ships a small Claude Code mod that restyles the rows of Claude Code's built-in agent panel,
for subagents and teammates, in the format the original subagent status line used: the model the agent
runs on (with its effort level when known), its context-window usage, its task description, and its
token count. Each agent appears once, in the panel.

```
Opus-4.8 (high) · ctx 42% · Trivial subagent for statusline test · 420.0k tok
— · researcher · 0 tok
```

Installing the plugin is the whole setup: there is nothing to add to `settings.json`. The mod is early
access in Claude Code and was written against **Claude Code v2.1.327**. Details:

- `tok` is the agent's token count as Claude Code reports it: its latest request's input plus all its
  output. `ctx NN%` is that over the agent's context window, and appears whenever the window is known.
- The effort shown is the level set for the agent, else the one its last request carried; with neither,
  the row has no parentheses.
- A teammate running in a terminal pane of its own has no model Claude Code can report, so its row shows
  `—` in place of the model.
- Per-subagent cache-hit rate is not shown, as before.

If `subagentStatusLine` is set in `~/.claude/settings.json`, a command that prints a row takes precedence
over the mod's row. If it still points at the `scripts/subagent-statusline.sh` that v1.0.0 removed,
delete that key: the mod draws the row either way, but Claude Code keeps running the missing command.

## How it works

Claude Code invokes the configured `statusLine` command on an interval,
piping a JSON payload (model, effort, workspace, context-window usage,
rate-limit usage, session cost) to stdin. `scripts/statusline.sh` reads that
payload with `jq`, computes percentages and reset times, and prints four
ANSI-colored lines (six rows when the terminal is too narrow for the grid, see
[Narrow terminals](#narrow-terminals)). The last raw payload is cached at
`~/.claude/statusline-last-payload.json` for debugging or discovering new
fields Claude Code starts sending.

Claude Code builds the rate-limit numbers from each session's own last API response, so a session
that is idle would show frozen usage while other sessions keep spending. To keep the rolling and weekly
meters current, every run also saves its limits to
`${CLAUDE_CONFIG_DIR:-~/.claude}/statusline-cache/<session-id>.limits.json` (override the directory
with `CC_STATUSLINE_CACHE_DIR`) and shows, across all sessions and the account usage poll below, the
newest window (reset times less than a minute apart count as the same window) and, within it, the
most recently received reading (readings received in the same second resolve to the higher one), so a
usage reset shows as soon as any of them receives a post-reset reading. Between two busy sessions the
meter can dip briefly when a slower request reports late. While a window has reset and nothing has
used the new one yet, the meter shows 0% with `--:--` (`--- --:--` for the weekly meter) as reset time
until fresh data arrives. Snapshots older than 8 days are deleted, and so is a temp file an
interrupted run leaves behind once it is 10 minutes old;
if the directory is unusable the statusline silently falls back to its own session's numbers.
`~/.claude/statusline-last-payload.json` is a debugging aid only: nothing reads it back.

The meters use what the sessions send. Only when no cached reading, from any session or from the poll,
is under 60 s old (for example while a script runs headless Claude sessions that report nothing) does
the statusline ask the `claude` CLI for account usage in the background (`scripts/usage-poll.sh`,
saved as `account-usage.limits.json` in the same directory). The statusline never waits for it. It
causes no model turn, and the plugin handles no credentials. A poll stamps its result when it
finishes, so the worst age of a reading is about the interval plus the statusline's `refreshInterval`
(about 90 s with the snippet's 30). A run whose payload has no `session_id` is never saved and so
never suppresses polling. Each call takes about 2.8 s of wall time and 2.7 s of CPU time; at the 60 s
interval that CPU time comes to roughly 4.5% of one CPU core in the worst case, with no session
reporting, and falls towards zero while sessions stream. Set `CC_STATUSLINE_USAGE_INTERVAL` to change
the interval in seconds, or to `0` to turn polling off; it is both the age under which a reading counts
as fresh and the minimum gap between attempts. A `claude` call is stopped after 30 s
(`CC_STATUSLINE_USAGE_TIMEOUT`). Failures back off up to 15 minutes, and the meters fall back to the
sessions' own readings. The request is not a documented Claude Code interface; it was verified on
Claude Code 2.1.337.

## Development

```bash
for f in scripts/statusline.sh scripts/statusline-lib.sh scripts/usage-poll.sh tests/smoke.sh; do bash -n "$f"; done  # bash -n only parses its first file argument
shellcheck -S warning scripts/statusline.sh scripts/statusline-lib.sh scripts/usage-poll.sh tests/smoke.sh
bash tests/smoke.sh   # end-to-end cases for statusline.sh, each in a throwaway HOME and cache directory
HOME="$(mktemp -d)" claude plugin validate .   # manifest and agent row mod checks
HOME="$(mktemp -d)" claude plugin test .       # hooks/*.test.ts(x); needs Claude Code on PATH
```

Type-checking the mod with tsc needs the type definitions Claude Code writes to .claude-plugin/types/ when a session loads the mod from a folder (claude --plugin-dir .); that folder is gitignored and CI does not run tsc.

## Releases

Every push to `main` is tagged `cc-statusline--v<semver>` with an
auto-generated GitHub Release and `CHANGELOG.md` entry — see
`.github/workflows/bump-version.yml`. This release trail is for
changelog/version visibility only; it is not what keeps your installed
statusline script current. That happens independently, via the
marketplace-clone auto-pull described under Install above (`autoUpdate:
true` + `claude plugin marketplace update`), regardless of the `version`
field.

## License

MIT — see [LICENSE](LICENSE).

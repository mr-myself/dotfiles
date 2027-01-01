#!/usr/bin/env bash
# Tests for the step runner and the turn guards: run-step, run-gates,
# run-reviews, stop-guard, on-po-message, await-po done, and the parent-mode
# helpers' file protocol. Everything runs through `squad gen-helpers` with the
# agent helpers replaced by stubs, so no tmux server, agent or worktree is
# needed.
#
#   ./test-step-runner.sh
#
# What these pin down is the invariant the whole change exists for: a Manager
# turn cannot end with a step in flight, and a step cannot be launched without
# being waited for. Measured before the change: 34 such stalls, 53 hours.

set -uo pipefail

SQUAD="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/squad"
[[ -f "$SQUAD" ]] || { echo "cannot find squad next to this script" >&2; exit 1; }

PASS=0
FAIL=0
ok() { printf '  ok   %s\n' "$1"; PASS=$((PASS + 1)); }
no() { printf '  FAIL %s\n' "$1"; printf '       %s\n' "${2:-}"; FAIL=$((FAIL + 1)); }
check_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "want [$2] got [$3]"; fi; }
check_ne() { if [[ "$2" != "$3" ]]; then ok "$1"; else no "$1" "both were [$2]"; fi; }
check_contains() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1" "missing [$3] in [${2:0:300}]"; fi; }
check_absent() { if [[ "$2" != *"$3"* ]]; then ok "$1"; else no "$1" "unexpected [$3]"; fi; }
check_file() { if [[ -f "$2" ]]; then ok "$1"; else no "$1" "no such file: $2"; fi; }
check_nofile() { if [[ ! -e "$2" ]]; then ok "$1"; else no "$1" "file exists: $2"; fi; }

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/squad-step-test.XXXXXX")" || exit 1
[[ -n "$ROOT" && -d "$ROOT" ]] || exit 1
trap 'rm -rf "${ROOT:?}"' EXIT

# A private state root, so parent-mode tests never touch ~/.local/state/squad.
export SQUAD_STATE_ROOT="$ROOT/state"
mkdir -p "$SQUAD_STATE_ROOT/runs" "$ROOT/bin"

# tmux stub: logs and answers nothing, so squad-pane resolves no pane and every
# window-name update degrades to a warning, exactly as on a machine without the
# window. terminal-notifier stub: logs its arguments.
cat > "$ROOT/bin/tmux" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${TMUX_STUB_LOG:-/dev/null}"
exit 0
STUB
cat > "$ROOT/bin/terminal-notifier" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${NOTIFY_STUB_LOG:-/dev/null}"
exit 0
STUB
chmod +x "$ROOT/bin/tmux" "$ROOT/bin/terminal-notifier"
export TMUX_STUB_LOG="$ROOT/tmux.log"
export NOTIFY_STUB_LOG="$ROOT/notify.log"
export PATH="$ROOT/bin:$PATH"

REPO="$ROOT/repo"
mkdir -p "$REPO" && git -C "$REPO" init -q && git -C "$REPO" config user.email t@t && git -C "$REPO" config user.name t
printf 'a\n' > "$REPO/a.rb" && git -C "$REPO" add a.rb && git -C "$REPO" commit -q -m init
printf 'b\n' >> "$REPO/a.rb"
GEN="$SQUAD_STATE_ROOT/runs/run-1"
SQUAD_GEN_RUN_ID=run-1 SQUAD_GEN_CODER_SESSION_ID=cccccccc-0000-0000-0000-000000000001 \
  SQUAD_GEN_WORKDIR="$REPO" SQUAD_GEN_REPO_ROOT="$REPO" \
  "$SQUAD" gen-helpers "$GEN" > "$ROOT/gen.out" 2>&1
check_eq "gen-helpers succeeds" "0" "$?"
printf 'RUN_ID=run-1\nRUN_STATUS=running\n' > "$GEN/state.env"

# ================================================================ generated ==
echo "the generated step surface"
for f in run-step run-gates run-reviews stop-guard on-po-message launch-child wait-child tell-child; do
  if [[ -x "$GEN/$f" ]]; then ok "$f is generated and executable"; else no "$f is generated and executable"; fi
done
check_file "manager-settings.json is generated" "$GEN/manager-settings.json"
check_eq "manager-settings.json is valid JSON with both hooks" "2" \
  "$(jq -r '[.hooks.Stop[0].hooks[0].command, .hooks.UserPromptSubmit[0].hooks[0].command] | length' "$GEN/manager-settings.json" 2>/dev/null)"
check_eq "the Stop hook points at the generated stop-guard" "$GEN/stop-guard" \
  "$(jq -r '.hooks.Stop[0].hooks[0].command' "$GEN/manager-settings.json")"
check_eq "the UserPromptSubmit hook points at on-po-message" "$GEN/on-po-message" \
  "$(jq -r '.hooks.UserPromptSubmit[0].hooks[0].command' "$GEN/manager-settings.json")"
check_eq "opening the question dialog raises the badge" "AskUserQuestion:$GEN/on-ask-po" \
  "$(jq -r '.hooks.PreToolUse[0] | "\(.matcher):\(.hooks[0].command)"' "$GEN/manager-settings.json")"
check_eq "answering the question dialog lowers it" "AskUserQuestion:$GEN/on-po-message" \
  "$(jq -r '.hooks.PostToolUse[0] | "\(.matcher):\(.hooks[0].command)"' "$GEN/manager-settings.json")"
rm -f "$GEN/awaiting-po.env"
printf '{"tool_name":"AskUserQuestion"}' | "$GEN/on-ask-po"
check_file "on-ask-po marks the run as awaiting PO" "$GEN/awaiting-po.env"
check_contains "...with a generic reason" "$(cat "$GEN/awaiting-po.env")" "PO"
printf 'AWAITING_PO=1\nAWAITING_PO_REASON=specific\n' > "$GEN/awaiting-po.env"
printf '{}' | "$GEN/on-ask-po"
check_contains "on-ask-po keeps a reason the Manager already gave" "$(cat "$GEN/awaiting-po.env")" "specific"
rm -f "$GEN/awaiting-po.env"
# The core prompt is small and the phase procedures live in guide/*.md, read
# when a phase begins. Invariants may sit in either; size is pinned separately.
CORE="$(cat "$GEN/manager-prompt.md")"
PROMPT="$(cat "$GEN/manager-prompt.md" "$GEN"/guide/*.md)"
core_bytes="$(wc -c < "$GEN/manager-prompt.md" | tr -d ' ')"
if (( core_bytes < 12000 )); then ok "the core prompt stays small ($core_bytes bytes)"; else no "the core prompt stays small" "$core_bytes bytes"; fi
for g in plan implement review fix report parent; do check_file "guide/$g.md is generated" "$GEN/guide/$g.md"; done
check_contains "the core prompt points at the guides" "$CORE" "guide/review.md"
check_contains "the core keeps the turn-ending rules" "$CORE" "## Ending a turn"
check_contains "the core keeps lens independence" "$CORE" "LENS INDEPENDENCE IS ABSOLUTE"
check_contains "the prompt launches through run-step" "$PROMPT" "'$GEN/run-step' coder initial"
check_contains "the prompt runs the gates through run-step" "$PROMPT" "'$GEN/run-step' gates"
check_contains "the prompt runs both lenses in one call" "$PROMPT" "'$GEN/run-step' reviews both"
check_contains "the prompt explains the turn guard" "$PROMPT" "## Ending a turn"
check_contains "the prompt tells the Manager to mark done" "$PROMPT" "await-po' done"
check_absent "the prompt no longer asks the Coder to run the whole gate" "$PROMPT" \
  "run RuboCop and Brakeman and the project's"
check_absent "the prompt no longer demands the conventions be restated" "$PROMPT" \
  "Every Coder task file MUST restate"
check_contains "the prompt states the confirmation round rule" "$PROMPT" \
  "A pass reached in a DELTA round is PROVISIONAL"
check_contains "at the cap the first line is the unfixed must_fix count" "$PROMPT" \
  "The FIRST line of your message is the count"
check_contains "at the cap the first option is to fix" "$PROMPT" \
  "The question's FIRST option is to fix them"
check_contains "ending with must_fix outstanding must say so in the label" "$PROMPT" \
  "say so in its label"
check_contains "the report leads with the state" "$(cat "$GEN/guide/report.md")" "Lead with what PO must know or decide"
check_absent "the prompt contains no raw send-to/run-wait incantation" "$PROMPT" \
  "'$GEN/run-wait' '"
check_contains "the launch sets the Bash tool timeout past the wait timeout" "$(cat "$SQUAD")" \
  'BASH_MAX_TIMEOUT_MS="$(( (WAIT_TIMEOUT_SECONDS + 300) * 1000 ))"'
check_contains "the launch binds the session settings" "$(cat "$SQUAD")" \
  '--settings "$SQUAD_DIR/manager-settings.json"'
check_contains "the resume helper binds the session settings too" "$(cat "$GEN/run-manager-resume")" \
  "manager-settings.json"
check_contains "run-review asks codex for the configured reasoning effort" "$(cat "$GEN/run-review")" \
  'model_reasoning_effort=\"$REVIEW_REASONING\"'
check_contains "the reasoning effort defaults to high" "$(cat "$GEN/run-review")" "REVIEW_REASONING=high"
check_contains "the Manager is pinned to a model instead of inheriting one" "$(cat "$SQUAD")" '--model "$MANAGER_MODEL"'
check_contains "the Manager model defaults to opus" "$(cat "$SQUAD")" 'MANAGER_MODEL="${SQUAD_MANAGER_MODEL:-opus}"'
check_contains "the resume helper carries the recorded Manager model" "$(cat "$GEN/run-manager-resume")" "MANAGER_MODEL=opus"
check_contains "the Coder model is unset by default" "$(cat "$GEN/run-coder")" "CODER_MODEL=''"
GEN_M="$SQUAD_STATE_ROOT/runs/run-model"
SQUAD_CODER_MODEL=claude-sonnet-5 SQUAD_GEN_RUN_ID=run-model "$SQUAD" gen-helpers "$GEN_M" >/dev/null 2>&1
check_contains "SQUAD_CODER_MODEL reaches the Coder launch" "$(cat "$GEN_M/run-coder")" "CODER_MODEL=claude-sonnet-5"
echo ""

# ============================================================== stop-guard ==
echo "stop-guard (a turn may end only after a hand-over)"
guard() { printf '%s' "$1" | "$GEN/stop-guard"; }
INPUT_PLAIN='{"session_id":"s","hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"Coder is working; I will check back later."}'

rm -f "$GEN/awaiting-po.env" "$GEN/run-done.env" "$GEN/step-inflight" "$GEN/stop-guard.count"
out="$(guard "$INPUT_PLAIN")"
check_eq "a silent stop is blocked" "block" "$(jq -r '.decision' <<< "$out" 2>/dev/null)"
check_contains "the block names the three ways out" "$out" "await-po mark"
check_contains "...including done" "$out" "await-po done"
check_eq "the reminder counter starts at 1" "1" "$(cat "$GEN/stop-guard.count")"
guard "$INPUT_PLAIN" >/dev/null
guard "$INPUT_PLAIN" >/dev/null
check_eq "three reminders are counted" "3" "$(cat "$GEN/stop-guard.count")"
out="$(guard "$INPUT_PLAIN")"
check_eq "the fourth silent stop is allowed (safety valve)" "" "$out"
check_nofile "the counter is reset by the safety valve" "$GEN/stop-guard.count"

printf 'coder initial\n2026-01-01 00:00:00\n' > "$GEN/step-inflight"
out="$(guard "$INPUT_PLAIN")"
check_eq "a stop with a step in flight is blocked" "block" "$(jq -r '.decision' <<< "$out")"
check_contains "the block says how to re-attach" "$out" "run-step wait coder"
guard "$INPUT_PLAIN" >/dev/null; guard "$INPUT_PLAIN" >/dev/null
out="$(guard "$INPUT_PLAIN")"
check_eq "even an in-flight block gives way after the reminder limit (never a hang)" "" "$out"
rm -f "$GEN/step-inflight"

printf 'AWAITING_PO=1\nAWAITING_PO_REASON=plan\\ approval\n' > "$GEN/awaiting-po.env"
printf '2\n' > "$GEN/stop-guard.count"
out="$(guard "$INPUT_PLAIN")"
check_eq "a stop while awaiting PO is allowed" "" "$out"
check_eq "the last message is saved for the record" "Coder is working; I will check back later." \
  "$(head -n 1 "$GEN/last-report.md")"
check_nofile "a hand-over resets the reminder counter" "$GEN/stop-guard.count"
rm -f "$GEN/awaiting-po.env"

printf 'RUN_DONE=1\n' > "$GEN/run-done.env"
out="$(guard "$INPUT_PLAIN")"
check_eq "a stop after done is allowed" "" "$out"
rm -f "$GEN/run-done.env"

# awaiting PO takes precedence over an in-flight step? No: the step comes first,
# because a step launched and abandoned is the failure this guards against.
printf 'gates\nnow\n' > "$GEN/step-inflight"
printf 'AWAITING_PO=1\n' > "$GEN/awaiting-po.env"
out="$(guard "$INPUT_PLAIN")"
check_eq "an in-flight step blocks even while awaiting PO" "block" "$(jq -r '.decision' <<< "$out")"
rm -f "$GEN/step-inflight" "$GEN/awaiting-po.env"
echo ""

# =========================================================== on-po-message ==
echo "on-po-message (PO spoke: badge down, done retired, counter reset)"
printf 'AWAITING_PO=1\n' > "$GEN/awaiting-po.env"
printf 'RUN_DONE=1\n' > "$GEN/run-done.env"
printf '2\n' > "$GEN/stop-guard.count"
out="$(printf '{"user_prompt":"おわった？"}' | "$GEN/on-po-message")"
check_eq "on-po-message exits 0" "0" "$?"
check_eq "on-po-message prints nothing (the prompt is untouched)" "" "$out"
check_nofile "the awaiting marker is cleared" "$GEN/awaiting-po.env"
check_nofile "the done marker is retired" "$GEN/run-done.env"
check_nofile "the reminder counter is reset" "$GEN/stop-guard.count"
echo ""

# ============================================================ await-po done ==
echo "await-po done (completion is a signal, not silence)"
printf 'squad test title\n' > "$GEN/title.txt"
: > "$NOTIFY_STUB_LOG"
printf 'AWAITING_PO=1\n' > "$GEN/awaiting-po.env"
out="$("$GEN/await-po" done 'all green, 3 files' 2>/dev/null)"
check_file "done writes the done marker" "$GEN/run-done.env"
check_contains "the done marker carries the summary" "$(cat "$GEN/run-done.env")" "RUN_DONE_REASON="
check_nofile "done lowers the awaiting marker" "$GEN/awaiting-po.env"
check_contains "done notifies the desktop with a completion title" "$(cat "$NOTIFY_STUB_LOG")" "squad: 完了"
check_contains "the window name shows the done badge" "$("$GEN/window-name" display 'テスト')" "[ok] "
"$GEN/await-po" mark 'a question' >/dev/null 2>&1
check_contains "an awaiting mark outranks the done badge" "$("$GEN/window-name" display 'テスト')" "[?] "
"$GEN/await-po" clear >/dev/null 2>&1
rm -f "$GEN/run-done.env"
check_contains "status reports done" "$("$GEN/await-po" done 'x' >/dev/null 2>&1; "$GEN/await-po" status 2>/dev/null)" "done: YES"
rm -f "$GEN/run-done.env"
echo ""

# ================================================================= run-step ==
echo "run-step (launch and wait are one call)"
# Stubs for the two primitives. send-to records what it was asked to send and
# writes the status file the real helper would have written; run-wait records
# that it was called.
cat > "$GEN/send-to" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(dirname "$0")/send-to.log"
if [[ "$1" == "--status-file" ]]; then printf '0\n' > "$2"; fi
exit 0
STUB
cat > "$GEN/run-wait" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(dirname "$0")/run-wait.log"
exit 0
STUB
chmod +x "$GEN/send-to" "$GEN/run-wait"

rm -f "$GEN/advisor-task.txt"
out="$("$GEN/run-step" advisor 2>&1)"; rc=$?
check_eq "run-step refuses to launch without a task file" "2" "$rc"
check_contains "...and says which file" "$out" "advisor-task.txt"

printf 'plan please\n' > "$GEN/advisor-task.txt"
printf '{"summary":"the plan"}\n' > "$GEN/advisor-result.txt"
out="$("$GEN/run-step" advisor 2>&1)"; rc=$?
check_eq "run-step advisor exits with the step status" "0" "$rc"
check_contains "run-step launched the Advisor helper" "$(tail -n 1 "$GEN/send-to.log")" "advisor $GEN/run-advisor"
check_contains "run-step waited on the plan event" "$(tail -n 1 "$GEN/run-wait.log")" "squad-run-1-plan"
check_contains "run-step prints the status line" "$out" "=== Advisor planning: status 0"
check_contains "run-step prints the result" "$out" '{"summary":"the plan"}'
check_nofile "the in-flight marker is removed after the wait" "$GEN/step-inflight"

printf 'implement\n' > "$GEN/coder-task.txt"
printf '{"summary":"done"}\n' > "$GEN/coder-result.txt"
"$GEN/run-step" coder initial >/dev/null 2>&1
check_contains "coder initial uses the recorded Coder session" "$(tail -n 1 "$GEN/send-to.log")" \
  "cccccccc-0000-0000-0000-000000000001 $GEN/coder-schema.json initial"
"$GEN/run-step" coder fix >/dev/null 2>&1
fix_line="$(tail -n 1 "$GEN/send-to.log")"
check_contains "coder fix starts a FRESH session by default" "$fix_line" "coder-schema.json initial"
check_absent "...not the implementation session" "$fix_line" "cccccccc-0000-0000-0000-000000000001"
check_eq "the fresh session id is recorded" "$(sed -n 's/.*coder-status.txt squad-run-1-coder \([0-9a-f-]*\) .*/\1/p' <<< "$fix_line")" \
  "$(cat "$GEN/coder-session.txt")"

# screenshots the Coder reports come back absolute and land in screens/
mkdir -p "$REPO/test-results" && printf 'png' > "$REPO/test-results/after.png" && printf 'png' > "$REPO/test-results/before.png"
printf '{"summary":"ui","screenshots":["test-results/after.png"],"remaining_issues":["see test-results/before.png"]}\n' > "$GEN/coder-result.txt"
out="$("$GEN/run-step" coder initial 2>&1)"
check_contains "a relative screenshot path is shown absolute" "$out" "imgcat $REPO/test-results/after.png"
check_contains "an image mentioned anywhere in the report is picked up too" "$out" "imgcat $REPO/test-results/before.png"
check_file "the Coder's screenshot is copied for the correctness lens" "$GEN/screens/coder-01-after.png"
check_contains "the Coder system prompt demands absolute paths" "$(cat "$GEN/run-coder")" "is an ABSOLUTE path; never a relative one"
check_contains "the coder schema has a screenshots field" "$(cat "$GEN/coder-schema.json")" '"screenshots"'
check_contains "the core prompt forbids relative paths to PO" "$CORE" "Every path you show PO is ABSOLUTE"
rm -rf "$GEN/screens"

# resume mode, generated with SQUAD_CODER_FIX_SESSION=resume
GEN_R="$SQUAD_STATE_ROOT/runs/run-resume"
SQUAD_CODER_FIX_SESSION=resume SQUAD_GEN_RUN_ID=run-resume \
  SQUAD_GEN_CODER_SESSION_ID=cccccccc-0000-0000-0000-000000000002 "$SQUAD" gen-helpers "$GEN_R" >/dev/null 2>&1
cp "$GEN/send-to" "$GEN/run-wait" "$GEN_R/"
printf 'fix\n' > "$GEN_R/coder-task.txt"
"$GEN_R/run-step" coder fix >/dev/null 2>&1
check_contains "SQUAD_CODER_FIX_SESSION=resume continues the implementation session" \
  "$(tail -n 1 "$GEN_R/send-to.log")" "cccccccc-0000-0000-0000-000000000002 $GEN_R/coder-schema.json resume"
out="$(SQUAD_CODER_FIX_SESSION=bogus SQUAD_GEN_RUN_ID=x "$SQUAD" gen-helpers "$ROOT/gen-bogus" 2>&1)"
check_ne "an unknown SQUAD_CODER_FIX_SESSION is refused" "0" "$?"

# wait: re-attach
printf 'coder fix\n2026-01-01 00:00:00\n' > "$GEN/step-inflight"
out="$("$GEN/run-step" wait coder 2>&1)"
check_contains "run-step wait re-attaches to the recorded step" "$out" "re-attaching to coder fix"
check_nofile "...and clears the marker" "$GEN/step-inflight"

# a timed-out wait keeps the step in flight; `wait` discards the stale 124
cat > "$GEN/run-wait" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(dirname "$0")/run-wait.log"
[[ -s "$2" ]] || printf '124\n' > "$2"
exit 0
STUB
chmod +x "$GEN/run-wait"
cat > "$GEN/send-to" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(dirname "$0")/send-to.log"
if [[ "$1" == "--status-file" ]]; then rm -f "$2"; fi
exit 0
STUB
chmod +x "$GEN/send-to"
out="$("$GEN/run-step" coder fix 2>&1)"; rc=$?
check_eq "a timed-out step returns 124" "124" "$rc"
check_file "a timed-out step stays in flight" "$GEN/step-inflight"
check_contains "...and says how to re-attach" "$out" "run-step wait coder"
printf '0\n' > "$GEN/coder-status.txt.next"
cat > "$GEN/run-wait" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(dirname "$0")/run-wait.log"
printf 'status-on-entry=%s\n' "$(cat "$2" 2>/dev/null)" >> "$(dirname "$0")/run-wait.log"
printf '0\n' > "$2"
exit 0
STUB
chmod +x "$GEN/run-wait"
out="$("$GEN/run-step" wait coder 2>&1)"; rc=$?
check_eq "re-attaching after a timeout waits again and gets the real status" "0" "$rc"
check_contains "the stale 124 was discarded before waiting" "$(cat "$GEN/run-wait.log")" "status-on-entry="
check_nofile "...and the marker comes down on completion" "$GEN/step-inflight"
cat > "$GEN/send-to" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(dirname "$0")/send-to.log"
if [[ "$1" == "--status-file" ]]; then printf '0\n' > "$2"; fi
exit 0
STUB
cat > "$GEN/run-wait" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(dirname "$0")/run-wait.log"
exit 0
STUB
chmod +x "$GEN/send-to" "$GEN/run-wait"

# gates: a failing gate prints its tail, a passing one a single line
printf 'RuboCop skipped: not a Ruby project.\n' > "$GEN/rubocop-result.txt"; printf '0\n' > "$GEN/rubocop-status.txt"
printf 'Brakeman skipped: no command.\n' > "$GEN/brakeman-result.txt"; printf '0\n' > "$GEN/brakeman-status.txt"
seq 1 200 > "$GEN/extra-gate-result.txt"; printf '1\n' > "$GEN/extra-gate-status.txt"
cat > "$GEN/send-to" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$(dirname "$0")/send-to.log"
if [[ "$1" == "--status-file" ]]; then printf '1\n' > "$2"; fi
exit 0
STUB
chmod +x "$GEN/send-to"
out="$("$GEN/run-step" gates 2>&1)"; rc=$?
check_eq "run-step gates exits with the aggregate status" "1" "$rc"
check_contains "a passing gate is one line" "$out" "- RuboCop: status 0 - RuboCop skipped: not a Ruby project."
check_contains "a failing gate prints its tail" "$out" "- Extra gate: status 1 - FAILED. Last 80 lines"
check_absent "...only its tail" "$out" $'\n    100\n'
check_contains "...which ends at the last line" "$out" "    200"

# reviews: result printing and the next-step reminder
printf '{"verdict":"pass"}\n' > "$GEN/review-correctness-result.txt"; printf '0\n' > "$GEN/review-correctness-status.txt"
printf '{"verdict":"must_fix"}\n' > "$GEN/review-security-result.txt"; printf '0\n' > "$GEN/review-security-status.txt"
rm -f "$GEN/review-correctness-task.txt"
out="$("$GEN/run-step" reviews both 2>&1)"; rc=$?
check_eq "reviews both refuses without both task files" "2" "$rc"
printf 'c\n' > "$GEN/review-correctness-task.txt"; printf 's\n' > "$GEN/review-security-task.txt"
out="$("$GEN/run-step" reviews both 2>&1)"
check_contains "reviews launched run-reviews with both lenses" "$(tail -n 1 "$GEN/send-to.log")" "advisor $GEN/run-reviews both"
check_contains "reviews prints the correctness result" "$out" '{"verdict":"pass"}'
check_contains "reviews prints the security result" "$out" '{"verdict":"must_fix"}'
check_contains "reviews merges the two lens results itself" "$out" "=== aggregate: status"

# run-step merge: the deterministic tail on its own
rm -f "$GEN/review-security-result.txt" "$GEN/review-result.txt" "$GEN/review-baseline.txt"
out="$("$GEN/run-step" merge 2>&1)"; rc=$?
check_eq "merge refuses when a lens result is missing" "3" "$rc"
check_contains "...and says which lens and what to do" "$out" "security: missing"
check_contains "...naming write-lens-result" "$out" "write-lens-result"
GOOD='{"verdict":"pass","summary":"ok","must_fix":[],"should_fix":[],"test_gaps":[]}'
printf '%s\n' "$GOOD" > "$GEN/review-correctness-result.txt"; printf '0\n' > "$GEN/review-correctness-status.txt"
printf '%s\n' "$GOOD" > "$GEN/review-security-result.txt"; printf '0\n' > "$GEN/review-security-status.txt"
printf '2\n' > "$GEN/review-round.txt"
out="$("$GEN/run-step" merge 2>&1)"; rc=$?
check_eq "merge returns the aggregate status" "0" "$rc"
check_eq "merge writes the aggregate the GUI reads" "pass" "$(jq -r .verdict "$GEN/review-result.txt")"
check_contains "merge captures the baseline for the round" "$(cat "$GEN/review-baseline.txt")" "round=2"
check_contains "merge prints the verdict" "$out" "verdict pass"
echo ""

# ============================================================== run-screens ==
echo "run-screens (evidence for the lens and PO; never a gate)"
SC="$ROOT/screens-repo"
mkdir -p "$SC/bin" && git -C "$SC" init -q && git -C "$SC" config user.email t@t && git -C "$SC" config user.name t
printf 'x\n' > "$SC/lib.rb" && git -C "$SC" add lib.rb && git -C "$SC" commit -q -m init
cat > "$SC/bin/verify" <<'STUB'
#!/usr/bin/env bash
# args: screens ; writes one PNG-named file where squad says
[[ "$1" == "screens" ]] || exit 2
mkdir -p "$SQUAD_SCREENS_DIR"
printf 'png' > "$SQUAD_SCREENS_DIR/home.png"
echo "took 1 screenshot"
STUB
chmod +x "$SC/bin/verify"
GEN_S="$SQUAD_STATE_ROOT/runs/run-screens"
SQUAD_GEN_RUN_ID=run-screens SQUAD_GEN_WORKDIR="$SC" SQUAD_GEN_REPO_ROOT="$SC" "$SQUAD" gen-helpers "$GEN_S" >/dev/null 2>&1
check_eq "gen-helpers writes an empty screens command by default" "" "$(cat "$GEN_S/screens-command.txt")"
screens() { (cd "$SC" && "$GEN_S/run-screens" "$GEN_S/screens-command.txt" "$GEN_S/screens-result.txt" "$GEN_S/screens-status.txt" ev-screens "$GEN_S/screens" >/dev/null 2>&1); }
printf 'y\n' >> "$SC/lib.rb"
screens
check_eq "no command: skipped with status 0" "0" "$(cat "$GEN_S/screens-status.txt")"
check_contains "...and says so" "$(cat "$GEN_S/screens-result.txt")" "no screenshot command"
printf 'bin/verify screens\n' > "$GEN_S/screens-command.txt"
screens
check_eq "a change with no UI file: skipped with status 0" "0" "$(cat "$GEN_S/screens-status.txt")"
check_contains "...and says so" "$(cat "$GEN_S/screens-result.txt")" "no changed UI file"
printf 'body{}\n' > "$SC/app.css"
screens
check_eq "a UI change with a command: runs it" "0" "$(cat "$GEN_S/screens-status.txt")"
check_file "...and the PNG lands where squad said" "$GEN_S/screens/home.png"
check_contains "...and the result lists the images" "$(cat "$GEN_S/screens-result.txt")" "screens/home.png"
printf 'exit 7\n' > "$SC/bin/verify"
screens
check_eq "a failing screenshot command reports its status" "7" "$(cat "$GEN_S/screens-status.txt")"
check_contains "the correctness lens attaches the PNGs" "$(cat "$GEN_S/run-review")" 'IMAGE_ARGS+=(-i "$png")'
check_contains "...but the security lens does not" "$(cat "$GEN_S/run-review")" 'if [[ "$LENS" == "correctness" ]]; then'
# -i is variadic: the prompt must come before the image flags or it is eaten as a path
prompt_line="$(grep -n -F '"$(cat "$TASK_FILE")" \' "$GEN_S/run-review" | head -1 | cut -d: -f1)"
images_line="$(grep -n -F '  "$@" |' "$GEN_S/run-review" | head -1 | cut -d: -f1)"
if [[ -n "$prompt_line" && -n "$images_line" && "$prompt_line" -lt "$images_line" ]]; then
  ok "the review prompt precedes the variadic image flags"
else
  no "the review prompt precedes the variadic image flags" "prompt at [$prompt_line], images at [$images_line]"
fi
check_contains "the prompt has a screens step" "$(cat "$GEN/manager-prompt.md" "$GEN"/guide/*.md)" "run-step' screens"
check_contains "the prompt teaches copy as an operator writes it" "$(cat "$GEN"/guide/implement.md)" "1泊, not 1夜"
echo ""

# ================================================================ run-gates ==
echo "run-gates (one pane command, three gates in order)"
for g in rubocop brakeman extra-gate; do
  cat > "$GEN/run-$g" <<STUB
#!/usr/bin/env bash
# args: command result status event title
printf '%s start %s\n' "$g" "\$(date +%s)" >> "$GEN/gates.log"
sleep 1
printf '%s end %s\n' "$g" "\$(date +%s)" >> "$GEN/gates.log"
printf 'stub %s ran\n' "$g" > "\$2"
printf '%s\n' "\${GATE_STATUS_$(tr - _ <<< "$g"):-0}" > "\$3"
STUB
  chmod +x "$GEN/run-$g"
done
: > "$GEN/gates.log"
t0=$(date +%s)
GATE_STATUS_extra_gate=3 "$GEN/run-gates" "$GEN/gates-status.txt" squad-run-1-gates > "$ROOT/gates.out" 2>&1
rc=$?
t1=$(date +%s)
check_eq "run-gates exits with the first failing gate's status" "3" "$rc"
check_eq "run-gates writes the aggregate status file" "3" "$(cat "$GEN/gates-status.txt")"
rub_end=$(awk '$1=="rubocop" && $2=="end" {print $3}' "$GEN/gates.log")
bra_start=$(awk '$1=="brakeman" && $2=="start" {print $3}' "$GEN/gates.log")
ext_start=$(awk '$1=="extra-gate" && $2=="start" {print $3}' "$GEN/gates.log")
bra_end=$(awk '$1=="brakeman" && $2=="end" {print $3}' "$GEN/gates.log")
if (( bra_start >= rub_end && ext_start >= bra_end )); then ok "the gates run strictly one after another (no scanner reads a tree being rewritten)"; else no "gate ordering" "$(cat "$GEN/gates.log")"; fi
if (( t1 - t0 >= 3 )); then ok "three one-second gates took $((t1 - t0))s (serial by design)"; else no "gates were overlapped" "took $((t1 - t0))s"; fi
check_contains "run-gates signals its own event" "$(cat "$TMUX_STUB_LOG")" "wait-for -S squad-run-1-gates"
check_contains "run-gates prefixes each gate's output" "$(cat "$ROOT/gates.out")" "[gates] extra-gate: 3"
echo ""

# ============================================================== run-reviews ==
echo "run-reviews (lenses in parallel, independent files)"
cat > "$GEN/run-review" <<STUB
#!/usr/bin/env bash
# args: task result status event schema title lens
printf '%s start %s\n' "\$7" "\$(date +%s)" >> "$GEN/reviews.log"
sleep 1
printf '{"verdict":"pass","summary":"%s","must_fix":[],"should_fix":[],"test_gaps":[]}\n' "\$7" > "\$2"
printf '0\n' > "\$3"
STUB
chmod +x "$GEN/run-review"
: > "$GEN/reviews.log"
t0=$(date +%s)
"$GEN/run-reviews" both "$GEN/reviews-status.txt" squad-run-1-reviews > "$ROOT/reviews.out" 2>&1
rc=$?
t1=$(date +%s)
check_eq "run-reviews exits 0 when both lenses pass" "0" "$rc"
check_eq "both lenses ran" "2" "$(wc -l < "$GEN/reviews.log" | tr -d ' ')"
if (( t1 - t0 <= 2 )); then ok "the two lenses overlapped"; else no "the two lenses overlapped" "took $((t1 - t0))s"; fi
check_eq "each lens wrote its own result" "security" "$(jq -r .summary "$GEN/review-security-result.txt")"
"$GEN/run-reviews" security "$GEN/reviews-status.txt" squad-run-1-reviews >/dev/null 2>&1
check_eq "a single lens can be selected" "3" "$(wc -l < "$GEN/reviews.log" | tr -d ' ')"
echo ""

# =============================================================== parent mode ==
echo "parent mode (a child reports through files; the parent is held until it answers)"
PARENT="$SQUAD_STATE_ROOT/runs/parent-1"
SQUAD_GEN_RUN_ID=parent-1 "$SQUAD" gen-helpers "$PARENT" >/dev/null 2>&1
printf 'RUN_ID=parent-1\nRUN_STATUS=running\n' > "$PARENT/state.env"
CHILD="$SQUAD_STATE_ROOT/runs/child-1"
SQUAD_GEN_RUN_ID=child-1 SQUAD_GEN_PARENT_RUN_ID=parent-1 "$SQUAD" gen-helpers "$CHILD" >/dev/null 2>&1
printf 'RUN_ID=child-1\nRUN_STATUS=running\nPARENT_RUN_ID=parent-1\n' > "$CHILD/state.env"
check_contains "the child's stop-guard knows its parent" "$(cat "$CHILD/stop-guard")" "PARENT_DIR=$PARENT"
check_eq "a run without a parent has an empty PARENT_DIR" "PARENT_DIR=''" "$(grep '^PARENT_DIR=' "$GEN/stop-guard")"

printf 'AWAITING_PO=1\nAWAITING_PO_REASON=which\\ API\n' > "$CHILD/awaiting-po.env"
printf '%s' '{"stop_hook_active":false,"last_assistant_message":"親へ: APIはどちらを使いますか？"}' | "$CHILD/stop-guard" >/dev/null
check_file "the child's hand-over creates a pending file in the parent" "$PARENT/children/child-1.pending"
check_contains "the pending file says what kind" "$(cat "$PARENT/children/child-1.pending")" "KIND=awaiting"
check_eq "the pending file carries the reason (unquoted when sourced)" "which API" \
  "$( ( . "$PARENT/children/child-1.pending"; printf '%s' "$REASON" ) )"
check_eq "the child's full report reaches the parent" "親へ: APIはどちらを使いますか？" \
  "$(head -n 1 "$PARENT/children/child-1.last-report.md")"

printf 'NAME=lane\n' > "$PARENT/children/child-1.launched"
out="$(printf '%s' '{"stop_hook_active":false,"last_assistant_message":"x"}' | "$PARENT/stop-guard")"
check_eq "the parent cannot end its turn while a child waits" "block" "$(jq -r .decision <<< "$out")"
check_contains "the block names the child and tell-child" "$out" "tell-child"
check_contains "...and the child's id" "$out" "child-1 (which API)"
printf 'AWAITING_PO=1\n' > "$PARENT/awaiting-po.env"
out="$(printf '%s' '{"stop_hook_active":false,"last_assistant_message":"x"}' | "$PARENT/stop-guard")"
check_eq "...unless the parent is itself waiting for PO" "" "$out"
rm -f "$PARENT/awaiting-po.env"

out="$("$PARENT/wait-child" child-1 5 2>&1)"; rc=$?
check_eq "wait-child returns at once when the child is pending" "0" "$rc"
check_contains "wait-child prints the child's report" "$out" "APIはどちら"
check_contains "wait-child says how to answer" "$out" "tell-child child-1"

rm -f "$PARENT/children/child-1.pending"
printf 'RUN_ID=child-1\nRUN_STATUS=closed\n' > "$CHILD/state.env"
out="$("$PARENT/wait-child" child-1 5 2>&1)"; rc=$?
check_eq "wait-child reports a closed child with status 3" "3" "$rc"
check_file "a closed child counts as finished for the parent" "$PARENT/children/child-1.finished"
rm -f "$PARENT/children/child-1.finished"
printf 'RUN_ID=child-1\nRUN_STATUS=running\n' > "$CHILD/state.env"
out="$("$PARENT/wait-child" child-1 2 2>&1)"; rc=$?
check_eq "wait-child times out with 124" "124" "$rc"

# a child that is still working (no pending file) also holds the parent
rm -f "$PARENT/children/child-1.pending" "$PARENT/stop-guard.count"
out="$(printf '%s' '{"stop_hook_active":false,"last_assistant_message":"x"}' | "$PARENT/stop-guard")"
check_eq "the parent cannot end its turn while a child is still working" "block" "$(jq -r .decision <<< "$out")"
check_contains "...and is told to wait-child" "$out" "wait-child"

# done propagates as KIND=done, and is acknowledged with ack-child
rm -f "$CHILD/awaiting-po.env"
printf 'RUN_DONE=1\nRUN_DONE_REASON=all\\ green\n' > "$CHILD/run-done.env"
printf '%s' '{"stop_hook_active":false,"last_assistant_message":"finished"}' | "$CHILD/stop-guard" >/dev/null
check_contains "a child's done is reported as done" "$(cat "$PARENT/children/child-1.pending")" "KIND=done"
rm -f "$PARENT/stop-guard.count"
out="$(printf '%s' '{"stop_hook_active":false,"last_assistant_message":"x"}' | "$PARENT/stop-guard")"
check_contains "an unacknowledged completion holds the parent and names ack-child" "$out" "ack-child"
out="$("$PARENT/wait-child" child-1 5 2>&1)"
check_contains "wait-child points at ack-child for a finished child" "$out" "ack-child child-1"
"$PARENT/ack-child" child-1 >/dev/null
check_file "ack-child records the child as finished" "$PARENT/children/child-1.finished"
check_nofile "ack-child consumes the pending completion" "$PARENT/children/child-1.pending"
rm -f "$PARENT/stop-guard.count"
out="$(printf '%s' '{"stop_hook_active":false,"last_assistant_message":"x"}' | "$PARENT/stop-guard")"
check_eq "with every child finished the parent may end its turn (silent-stop rule aside)" "block" "$(jq -r .decision <<< "$out")"
check_absent "...and the reason is no longer about children" "$out" "child"
rm -f "$PARENT/children/child-1.finished"
printf 'RUN_DONE=1\nRUN_DONE_REASON=all\\ green\n' > "$CHILD/run-done.env"
printf '%s' '{"stop_hook_active":false,"last_assistant_message":"finished"}' | "$CHILD/stop-guard" >/dev/null

# tell-child: the pane cannot be resolved under the tmux stub, so it must fail
# closed rather than send into the void.
out="$("$PARENT/tell-child" child-1 'use the v2 API' 2>&1)"; rc=$?
check_ne "tell-child refuses when the child's Manager pane cannot be resolved" "0" "$rc"
check_file "...and leaves the pending file in place" "$PARENT/children/child-1.pending"
out="$("$PARENT/tell-child" no-such-child 'hello' 2>&1)"; rc=$?
check_eq "tell-child rejects an unknown run" "2" "$rc"
echo ""

# ======================================================= confirmation round ==
echo "classify-diff (a delta pass is followed by a full confirmation round)"
CD="$ROOT/cd"; mkdir -p "$CD"
classify() { "$GEN/classify-diff" "$REPO" "$CD/scope" "$CD/round" 5 "$CD/baseline" "$CD/delta" "$CD/changed" >/dev/null 2>&1; }
classify
check_eq "round 1 is full" "full" "$(sed -n 's/^review_mode=//p' "$CD/scope")"
check_eq "round 1 is not a confirmation round" "no" "$(sed -n 's/^confirmation_round=//p' "$CD/scope")"
"$GEN/capture-review-baseline" "$REPO" "$CD/baseline" 1 >/dev/null 2>&1
printf '{"verdict":"must_fix","summary":"","must_fix":["x"],"should_fix":[],"test_gaps":[]}\n' > "$GEN/review-result.txt"
# the classifier reads review-result.txt beside the scope file
cp "$GEN/review-result.txt" "$CD/review-result.txt"
printf 'c\n' >> "$REPO/a.rb"
classify
check_eq "round 2 after a must_fix is a delta round" "delta" "$(sed -n 's/^review_mode=//p' "$CD/scope")"
"$GEN/capture-review-baseline" "$REPO" "$CD/baseline" 2 >/dev/null 2>&1
printf '{"verdict":"pass","summary":"","must_fix":[],"should_fix":[],"test_gaps":[]}\n' > "$CD/review-result.txt"
classify
check_eq "a delta pass makes the next round a confirmation round" "yes" "$(sed -n 's/^confirmation_round=//p' "$CD/scope")"
check_eq "...which reads the full diff" "full" "$(sed -n 's/^review_mode=//p' "$CD/scope")"
check_contains "...and says why" "$(sed -n 's/^review_scope_reason=//p' "$CD/scope")" "confirmation round"
"$GEN/capture-review-baseline" "$REPO" "$CD/baseline" 3 >/dev/null 2>&1
classify
check_eq "a pass at FULL scope does not trigger another confirmation" "no" "$(sed -n 's/^confirmation_round=//p' "$CD/scope")"
# write-lens-result refuses a carry while review-scope.txt says confirmation_round=yes
WL="$ROOT/wl"; mkdir -p "$WL"
printf 'confirmation_round=yes\n' > "$WL/review-scope.txt"
printf '{"verdict":"pass","summary":"ok","must_fix":[],"should_fix":[],"test_gaps":[]}\n' > "$WL/review-correctness-result.txt"
printf '0\n' > "$WL/review-correctness-status.txt"
out="$("$GEN/write-lens-result" correctness carried "$WL/review-correctness-result.txt" "$WL/review-correctness-status.txt" 3 2 2>&1)"; rc=$?
check_eq "a carry is refused in a confirmation round" "4" "$rc"
check_contains "...and says so" "$out" "confirmation round"
printf 'confirmation_round=no\n' > "$WL/review-scope.txt"
"$GEN/write-lens-result" correctness carried "$WL/review-correctness-result.txt" "$WL/review-correctness-status.txt" 3 2 >/dev/null 2>&1
check_eq "the same carry is accepted outside a confirmation round" "0" "$?"
echo ""

printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]

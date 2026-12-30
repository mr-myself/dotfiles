#!/usr/bin/env bash
# Integration tests for the step runner against a REAL tmux server: run-step
# sending into tagged panes, run-gates and run-reviews running their helpers in
# parallel inside those panes, run-wait collecting the result, and launch-child
# registering a child run in a new window.
#
#   ./test-step-integration.sh
#
# Like test-run-wait.sh it runs its own server on a private socket (`tmux -L`)
# and kills only that one. Every generated helper calls plain `tmux`, so a
# wrapper first on PATH adds the socket; the agent helpers (run-coder,
# run-review, the three gates) are replaced by stubs that behave like the real
# ones at the file level: clear status, do work, write result, write status,
# signal the event.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQUAD="$HERE/squad"
[[ -f "$SQUAD" ]] || { echo "cannot find squad next to this script" >&2; exit 1; }
REAL_TMUX="$(command -v tmux)"
[[ -n "$REAL_TMUX" ]] || { echo "tmux is required" >&2; exit 1; }

PASS=0
FAIL=0
ok() { printf '  ok   %s\n' "$1"; PASS=$((PASS + 1)); }
no() { printf '  FAIL %s\n' "$1"; printf '       %s\n' "${2:-}"; FAIL=$((FAIL + 1)); }
check_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else no "$1" "want [$2] got [$3]"; fi; }
check_contains() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else no "$1" "missing [$3] in [${2:0:400}]"; fi; }

SOCK="squad-step-itest-$$"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/squad-step-itest.XXXXXX")" || exit 1
cleanup() {
  "$REAL_TMUX" -L "$SOCK" kill-server 2>/dev/null
  rm -rf "${WORK:?}"
}
trap cleanup EXIT

# tmux wrapper: every helper's plain `tmux` reaches the private server.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/tmux" <<WRAP
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCK" "\$@"
WRAP
chmod +x "$WORK/bin/tmux"
export PATH="$WORK/bin:$PATH"

export SQUAD_STATE_ROOT="$WORK/state"
mkdir -p "$SQUAD_STATE_ROOT/runs"
RUN="$SQUAD_STATE_ROOT/runs/itest"
SQUAD_GEN_RUN_ID=itest SQUAD_WAIT_TIMEOUT_SECONDS=60 "$SQUAD" gen-helpers "$RUN" >/dev/null 2>&1 || {
  echo "gen-helpers failed" >&2; exit 1
}
printf 'RUN_ID=itest\nRUN_STATUS=running\n' > "$RUN/state.env"
printf 'itest title\n' > "$RUN/title.txt"

# A session with three plain shells, tagged exactly as tag_all_panes does.
tmux new-session -d -s s -x 120 -y 40 "bash --norc --noprofile" || { echo "cannot start tmux" >&2; exit 1; }
MANAGER="$(tmux list-panes -F '#{pane_id}' | head -1)"
CODER="$(tmux split-window -h -d -t "$MANAGER" -P -F '#{pane_id}' "bash --norc --noprofile")"
ADVISOR="$(tmux split-window -v -d -t "$CODER" -P -F '#{pane_id}' "bash --norc --noprofile")"
for pair in "$MANAGER manager" "$CODER coder" "$ADVISOR advisor"; do
  set -- $pair
  tmux set-option -p -t "$1" @squad_run_id itest
  tmux set-option -p -t "$1" @squad_role "$2"
done
sleep 1

echo "run-step against a real tmux server"
check_eq "squad-pane resolves the coder pane" "$CODER" "$("$RUN/squad-pane" coder)"

# Stub agent helpers. Same argument positions and the same file protocol as the
# real ones; the work is a one-second sleep.
stub_gate() {
  local name="$1" status="$2"
  cat > "$RUN/run-$name" <<STUB
#!/usr/bin/env bash
# args: command result status event title
printf '%s start %s\n' "$name" "\$(date +%s)" >> "$RUN/timeline.log"
rm -f "\$3"
sleep 1
printf 'stub $name output\n' > "\$2"
printf '%s\n' "$status" > "\$3"
printf '%s end %s\n' "$name" "\$(date +%s)" >> "$RUN/timeline.log"
tmux wait-for -S "\$4"
STUB
  chmod +x "$RUN/run-$name"
}
stub_gate rubocop 0
stub_gate brakeman 0
stub_gate extra-gate 0

cat > "$RUN/run-coder" <<STUB
#!/usr/bin/env bash
# args: task result status event session schema mode title
rm -f "\$3"
sleep 1
printf '{"summary":"coded by %s in %s mode"}\n' "\$5" "\$7" > "\$2"
printf '0\n' > "\$3"
tmux wait-for -S "\$4"
STUB
chmod +x "$RUN/run-coder"

cat > "$RUN/run-review" <<STUB
#!/usr/bin/env bash
# args: task result status event schema title lens
printf '%s start %s\n' "\$7" "\$(date +%s)" >> "$RUN/timeline.log"
rm -f "\$3"
sleep 1
printf '{"verdict":"pass","summary":"%s lens","must_fix":[],"should_fix":[],"test_gaps":[]}\n' "\$7" > "\$2"
printf '0\n' > "\$3"
printf '%s end %s\n' "\$7" "\$(date +%s)" >> "$RUN/timeline.log"
tmux wait-for -S "\$4"
STUB
chmod +x "$RUN/run-review"

# --- coder ---------------------------------------------------------------------
printf 'implement it\n' > "$RUN/coder-task.txt"
t0=$(date +%s)
out="$("$RUN/run-step" coder initial 2>&1)"; rc=$?
t1=$(date +%s)
check_eq "run-step coder returns the step status" "0" "$rc"
check_contains "run-step coder prints the Coder's result" "$out" '"summary":"coded by'
check_contains "the initial round uses the recorded session in initial mode" "$out" "in initial mode"
if (( t1 - t0 >= 1 && t1 - t0 <= 6 )); then ok "run-step returned shortly after the Coder finished ($((t1 - t0))s)"; else no "run-step timing" "$((t1 - t0))s"; fi
[[ -e "$RUN/step-inflight" ]] && no "the in-flight marker is cleared" "still present" || ok "the in-flight marker is cleared"

out="$("$RUN/run-step" coder fix 2>&1)"
check_contains "a fix round runs a fresh session in initial mode" "$out" "in initial mode"
check_eq "the fresh session id is recorded" "$(sed -n 's/.*coded by \([0-9a-f-]*\) in.*/\1/p' <<< "$out" | head -1)" "$(cat "$RUN/coder-session.txt")"

# --- gates -----------------------------------------------------------------------
: > "$RUN/timeline.log"
t0=$(date +%s)
out="$("$RUN/run-step" gates 2>&1)"; rc=$?
t1=$(date +%s)
check_eq "run-step gates passes when every gate passes" "0" "$rc"
check_contains "gates print one line per passing gate" "$out" "- Brakeman: status 0"
rub_end=$(awk '$1=="rubocop" && $2=="end" {print $3}' "$RUN/timeline.log")
bra_start=$(awk '$1=="brakeman" && $2=="start" {print $3}' "$RUN/timeline.log")
ext_start=$(awk '$1=="extra-gate" && $2=="start" {print $3}' "$RUN/timeline.log")
bra_end=$(awk '$1=="brakeman" && $2=="end" {print $3}' "$RUN/timeline.log")
if [[ -n "$rub_end" && -n "$bra_start" && -n "$ext_start" ]] && (( bra_start >= rub_end && ext_start >= bra_end )); then
  ok "the gates ran strictly in order: RuboCop, Brakeman, extra gate"
else
  no "gate ordering" "$(cat "$RUN/timeline.log")"
fi
if (( t1 - t0 >= 3 && t1 - t0 <= 8 )); then ok "three one-second gates took $((t1 - t0))s in one Manager call"; else no "gate timing" "$((t1 - t0))s"; fi
check_eq "the aggregate status file is written" "0" "$(cat "$RUN/gates-status.txt")"

stub_gate extra-gate 7
out="$("$RUN/run-step" gates 2>&1)"; rc=$?
check_eq "a failing gate fails the aggregate with its own status" "7" "$rc"
check_contains "the failing gate's output is shown" "$out" "stub extra-gate output"
stub_gate extra-gate 0

# --- reviews -------------------------------------------------------------------------
printf 'correctness task\n' > "$RUN/review-correctness-task.txt"
printf 'security task\n' > "$RUN/review-security-task.txt"
: > "$RUN/timeline.log"
t0=$(date +%s)
out="$("$RUN/run-step" reviews both 2>&1)"; rc=$?
t1=$(date +%s)
check_eq "run-step reviews both passes when both lenses pass" "0" "$rc"
check_contains "both results are printed: correctness" "$out" '"summary":"correctness lens"'
check_contains "both results are printed: security" "$out" '"summary":"security lens"'
c_start=$(awk '$1=="correctness" && $2=="start" {print $3}' "$RUN/timeline.log")
s_start=$(awk '$1=="security" && $2=="start" {print $3}' "$RUN/timeline.log")
if [[ -n "$c_start" && -n "$s_start" ]] && (( s_start - c_start <= 1 && c_start - s_start <= 1 )); then
  ok "the two lenses started together"
else
  no "lens parallelism" "$(cat "$RUN/timeline.log")"
fi
"$RUN/merge-reviews" "$RUN/review-correctness-result.txt" "$RUN/review-correctness-status.txt" \
  "$RUN/review-security-result.txt" "$RUN/review-security-status.txt" \
  "$RUN/review-result.txt" "$RUN/review-status.txt" >/dev/null 2>&1
check_eq "merge-reviews accepts the two parallel results" "pass" "$(jq -r .verdict "$RUN/review-result.txt")"

# --- a pane that is gone -----------------------------------------------------------
tmux set-option -p -t "$ADVISOR" @squad_role retired
out="$("$RUN/run-step" reviews security 2>&1)"; rc=$?
check_eq "run-step fails closed when the role cannot be resolved" "1" "$rc"
check_contains "...and says that nothing was sent" "$out" "nothing was sent"
tmux set-option -p -t "$ADVISOR" @squad_role advisor
echo ""

# --- parent mode: launch-child registers a child -----------------------------------------
echo "launch-child against a real tmux server"
# A stand-in for `squad`: registers a run that names its parent, then idles,
# exactly as a real child would from the parent's point of view.
cat > "$WORK/bin/fake-squad" <<STUB
#!/usr/bin/env bash
id="child-\$\$"
mkdir -p "$SQUAD_STATE_ROOT/runs/\$id"
printf 'RUN_ID=%s\nRUN_STATUS=running\nPARENT_RUN_ID=%s\nTASK=%s\n' "\$id" "\$SQUAD_PARENT_RUN_ID" "\$1" > "$SQUAD_STATE_ROOT/runs/\$id/state.env"
cp "$RUN/squad-pane" "$SQUAD_STATE_ROOT/runs/\$id/squad-pane"
sed -i '' "s/^SQUAD_RUN_ID=.*/SQUAD_RUN_ID=\$id/" "$SQUAD_STATE_ROOT/runs/\$id/squad-pane"
tmux set-option -p -t "\$TMUX_PANE" @squad_run_id "\$id"
tmux set-option -p -t "\$TMUX_PANE" @squad_role manager
IFS= read -r line
printf '%s' "\$line" > "$SQUAD_STATE_ROOT/runs/\$id/received.txt"
sleep 300
STUB
chmod +x "$WORK/bin/fake-squad"
sed -i '' "s#^SQUAD_BIN=.*#SQUAD_BIN=$WORK/bin/fake-squad#" "$RUN/launch-child"

windows_before="$(tmux list-windows -F '#{window_id}' | wc -l | tr -d ' ')"
out="$("$RUN/launch-child" 'lane-a' 'do the lane A work' 2>&1)"; rc=$?
check_eq "launch-child succeeds" "0" "$rc"
CHILD_ID="$(sed -n 's/^child run id: \([^ ]*\) .*/\1/p' <<< "$out")"
check_contains "launch-child reports the child's run id" "$CHILD_ID" "child-"
check_eq "launch-child opened a new window" "$((windows_before + 1))" "$(tmux list-windows -F '#{window_id}' | wc -l | tr -d ' ')"
check_contains "the child knows its parent" "$(cat "$SQUAD_STATE_ROOT/runs/$CHILD_ID/state.env")" "PARENT_RUN_ID=itest"
check_contains "the child received its task" "$(cat "$SQUAD_STATE_ROOT/runs/$CHILD_ID/state.env")" "do the lane A work"
[[ -f "$RUN/children/$CHILD_ID.launched" ]] && ok "the parent records the launch" || no "launch record" "missing"

sleep 1
out="$("$RUN/tell-child" "$CHILD_ID" 'use the v2 API' 2>&1)"; rc=$?
check_eq "tell-child delivers into the child's Manager pane" "0" "$rc"
sleep 2
check_contains "the child's Manager received the text" "$(cat "$SQUAD_STATE_ROOT/runs/$CHILD_ID/received.txt" 2>/dev/null)" "use the v2 API"
echo ""

printf 'passed %d, failed %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]

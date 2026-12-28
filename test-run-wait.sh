#!/usr/bin/env bash
# Runtime tests for the generated `run-wait`: what it actually does while an
# agent works, as opposed to what it generates.
#
#   ./test-run-wait.sh
#
# WHY THIS IS A SEPARATE SUITE. test-squad-wiring.sh puts a tmux STUB first on
# PATH precisely so that a generation step which tried to launch something would
# be caught. That makes it the wrong place for these: the waiting loop can only
# be judged against a real tmux server, with real `wait-for` channels and real
# pane options.
#
# It therefore runs its own server on a private socket (`tmux -L`), and kills
# only that one. The PO's live squads share neither the socket nor the event
# names, so nothing here can touch them.
#
# THE COST ASSERTION AT THE END IS THE POINT OF THIS FILE. This loop used to
# spawn a `sleep` plus a `squad-pane` (itself a shell and a `tmux list-panes
# -a`) every single second, per waiting agent, per open squad — the largest
# single contributor to a sustained ~107 processes/second on the PO's machine,
# every one of them inspected by Gatekeeper and an endpoint security agent. The
# machine took a watchdog panic under that load. Restoring a per-tick
# subprocess would re-create it, so it is pinned here.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQUAD="$HERE/squad"
[[ -f "$SQUAD" ]] || { echo "cannot find squad next to this script" >&2; exit 1; }

PASS=0
FAIL=0
ok() { printf '  ok   %s\n' "$1"; PASS=$((PASS + 1)); }
no() { printf '  FAIL %s\n' "$1"; printf '       %s\n' "${2:-}"; FAIL=$((FAIL + 1)); }

SOCK="squad-run-wait-test-$$"
WORK="$(mktemp -d)"
cleanup() {
  # Only ever our own private server.
  tmux -L "$SOCK" kill-server 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

GEN="$WORK/gen"
"$SQUAD" gen-helpers "$GEN" >/dev/null 2>&1 || {
  echo "gen-helpers failed" >&2
  exit 1
}

tmux -L "$SOCK" new-session -d -s s -x 80 -y 24 || {
  echo "cannot start a private tmux server" >&2
  exit 1
}
PANE="$(tmux -L "$SOCK" list-panes -F '#{pane_id}' | head -1)"
tmux -L "$SOCK" set-option -p -t "$PANE" @squad_run_id testrun
tmux -L "$SOCK" set-option -p -t "$PANE" @squad_role coder

# Re-point the generated helpers at this run directory and this private server.
RUN="$WORK/run"
mkdir -p "$RUN"
sed -e "s#^SQUAD_DIR=.*#SQUAD_DIR=$RUN#" "$GEN/run-wait" \
  | sed -e "s#\btmux wait-for#tmux -L $SOCK wait-for#g" > "$RUN/run-wait"
sed -e "s#^SQUAD_RUN_ID=.*#SQUAD_RUN_ID=testrun#" "$GEN/squad-pane" \
  | sed -e "s#  tmux list-panes#  tmux -L $SOCK list-panes#" > "$RUN/squad-pane"
chmod +x "$RUN/run-wait" "$RUN/squad-pane"

wait_for() { "$RUN/run-wait" "$@"; }

# --- Completion -------------------------------------------------------------

# The agent may finish before the wait is ever called. Nothing is armed yet on
# that path, so there is nothing to release.
printf '0\n' > "$RUN/st1"
out="$(wait_for ev1 "$RUN/st1" coder 30 'fast' 2>&1)"
[[ "$out" == *"fast finished (status 0)"* ]] &&
  ok "the fast path returns the status at once" ||
  no "fast path" "$out"

# The real sequence: status file written, then the event signalled.
: > "$RUN/st2"
(
  sleep 3
  printf '0\n' > "$RUN/st2"
  tmux -L "$SOCK" wait-for -S ev2 2>/dev/null
) &
helper=$!
t0=$(date +%s)
out="$(wait_for ev2 "$RUN/st2" coder 30 'mid' 2>&1)"
t1=$(date +%s)
wait "$helper" 2>/dev/null
[[ "$out" == *"mid finished (status 0)"* ]] &&
  ok "a step finishing mid-wait is reported with its real status" ||
  no "completion mid-wait" "$out"

# HANDOFF LATENCY IS THE TICK INTERVAL, not the tmux event: the loop polls for
# the status file, and the waiter exiting is itself only noticed by a poll. Any
# change that lengthens the tick slows every round of every squad, so the
# one-second interval is pinned here rather than left to drift.
d=$((t1 - t0))
((d >= 3 && d <= 5)) &&
  ok "a 3s step is noticed within a second of finishing (${d}s)" ||
  no "handoff latency" "${d}s for a 3s step, expected 3-5s"

# --- Giving up ----------------------------------------------------------------

: > "$RUN/st3"
t0=$(date +%s)
wait_for ev3 "$RUN/st3" coder 5 'slow' >/dev/null 2>&1
t1=$(date +%s)
d=$((t1 - t0))
[[ "$(cat "$RUN/st3")" == "124" ]] &&
  ok "a step that never finishes records 124" ||
  no "timeout status" "$(cat "$RUN/st3")"
((d >= 5 && d <= 8)) &&
  ok "the timeout fires at its deadline, not early (${d}s for 5s)" ||
  no "timeout timing" "${d}s for a 5s timeout"

# A pane that vanishes out from under a running step. `elapsed` starts at zero
# so the very first iteration resolves the role: an unresolvable role must be
# reported at once, not after a whole pane-check interval.
: > "$RUN/st4"
tmux -L "$SOCK" set-option -p -t "$PANE" @squad_role manager
t0=$(date +%s)
wait_for ev4 "$RUN/st4" coder 60 'gone' >/dev/null 2>&1
t1=$(date +%s)
d=$((t1 - t0))
tmux -L "$SOCK" set-option -p -t "$PANE" @squad_role coder
[[ "$(cat "$RUN/st4")" == "125" ]] &&
  ok "a vanished pane records 125" ||
  no "pane-gone status" "$(cat "$RUN/st4")"
((d <= 3)) &&
  ok "a vanished pane is reported immediately (${d}s)" ||
  no "pane-gone latency" "${d}s, expected ~0s"

# A pane that disappears only AFTER the agent finished must still report the
# real status: the work is done, and 125 over a real status would report a
# completed step as a failure.
printf '0\n' > "$RUN/st5"
tmux -L "$SOCK" set-option -p -t "$PANE" @squad_role manager
out="$(wait_for ev5 "$RUN/st5" coder 30 'late' 2>&1)"
tmux -L "$SOCK" set-option -p -t "$PANE" @squad_role coder
[[ "$out" == *"late finished (status 0)"* ]] &&
  ok "a pane lost after completion still reports the real status" ||
  no "pane lost after completion" "$out"

# A role that is not a role at all fails closed, without arming anything.
: > "$RUN/st6"
wait_for ev6 "$RUN/st6" "%3" 30 'bad' >/dev/null 2>&1
[[ "$(cat "$RUN/st6")" == "125" ]] &&
  ok "a pane id passed as a role fails closed with 125" ||
  no "invalid role" "$(cat "$RUN/st6")"

# --- Cost ---------------------------------------------------------------------

# WAITING MUST BE FREE. Sampled at 20Hz, which cannot miss a one-second `sleep`;
# short helpers may be undercounted, which only makes this assertion kinder to a
# regression, not harsher.
: > "$RUN/st7"
wait_for ev7 "$RUN/st7" coder 30 'cost' >/dev/null 2>&1 &
waiter=$!
spawned="$(
  python3 - "$waiter" <<'PY'
import subprocess, sys, time
root = int(sys.argv[1])
seen = set()
end = time.time() + 20
def descendants():
    out = subprocess.run(["ps", "-A", "-o", "pid=,ppid="],
                         capture_output=True, text=True).stdout
    kids = {}
    for line in out.splitlines():
        f = line.split()
        if len(f) == 2:
            kids.setdefault(int(f[1]), []).append(int(f[0]))
    acc, stack = [], [root]
    while stack:
        for c in kids.get(stack.pop(), []):
            acc.append(c)
            stack.append(c)
    return acc
while time.time() < end:
    seen.update(descendants())
    time.sleep(0.05)
print(len(seen))
PY
)"
kill "$waiter" 2>/dev/null
wait "$waiter" 2>/dev/null

# Expected over 20s: the one long-lived `tmux wait-for` client, plus two
# role resolutions (t=0 and t=10). Before this was fixed the same window cost
# about 30. The ceiling is deliberately well under that and well over the
# expected handful, so it catches a reintroduced per-tick spawn without
# tripping on scheduling jitter.
((spawned <= 8)) &&
  ok "waiting spawns almost nothing: $spawned processes in 20s (was ~30)" ||
  no "per-tick subprocess churn is back" "$spawned processes in 20s, ceiling 8"

printf '\npassed %d, failed %d\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]

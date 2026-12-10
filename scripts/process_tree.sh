#!/usr/bin/env bash
# Process-tree helpers for the CI watchdogs (sourced by ci_apple.sh and ci_diagnostics.sh). They act only on one
# started process and its descendants, never on processes found by name, so a stalled test of this run cannot
# take down (or sample) another job's or another test's processes on the same machine. Works with bash 3.2 (macOS).

# tree_pids PID: PID and every descendant, parents first (one per line). Nothing if PID is gone.
tree_pids() {
  local pid="$1" child
  kill -0 "$pid" 2>/dev/null || return 0
  echo "$pid"
  for child in $(pgrep -P "$pid" 2>/dev/null); do tree_pids "$child"; done
}

# stop_tree PID [GRACE]: TERM the whole tree, wait up to GRACE seconds (default 5), then KILL whatever of it is left.
# The tree is collected before any signal, so children that are reparented when their parent exits are still
# stopped; it is collected again before KILL to include processes started during the grace period.
stop_tree() {
  local pid="$1" grace="${2:-5}" pids p waited=0
  pids=$(tree_pids "$pid")
  [ -n "$pids" ] || return 0
  for p in $pids; do kill -TERM "$p" 2>/dev/null || true; done
  while [ "$waited" -lt "$grace" ]; do
    local alive=""
    for p in $pids; do kill -0 "$p" 2>/dev/null && alive=1; done
    [ -n "$alive" ] || return 0
    sleep 1; waited=$((waited + 1))
  done
  for p in $pids; do pids="$pids $(tree_pids "$p")"; done
  for p in $pids; do kill -KILL "$p" 2>/dev/null || true; done
}

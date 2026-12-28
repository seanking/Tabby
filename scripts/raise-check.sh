#!/bin/bash
# Checks whether switching with Tabby brings only the chosen window forward,
# from a running Tabby build of this branch (which logs one "raise:" line per
# switch under the "Raise" category).
#
#   scripts/raise-check.sh [immediate|afterActive|none] [switches]
#
#   immediate    Accessibility-raise right after SkyLight fronts the app (1.0–1.7)
#   afterActive  wait until the app is active, then raise
#   none         SkyLight only, no Accessibility raise
#   switches     how many switches to collect (default 6)
#
# While it waits, use Tabby to switch to a window of an app that has several
# windows sitting behind another app's window, and repeat. It sets a hidden
# diagnostic default (read live, no relaunch needed) and restores it on exit.
# Only counts and status codes are printed; no window titles are logged.
#
# BUNDLE=dev.seanking.Tabby.dev scripts/raise-check.sh   # Debug build
set -euo pipefail

STRATEGY=${1:-immediate}
SWITCHES=${2:-6}
BUNDLE=${BUNDLE:-dev.seanking.Tabby}

case "$STRATEGY" in
  immediate) defaults delete "$BUNDLE" debugRaiseStrategy 2>/dev/null || true ;;
  afterActive|none) defaults write "$BUNDLE" debugRaiseStrategy -string "$STRATEGY" ;;
  *) echo "strategy must be immediate, afterActive or none" >&2; exit 2 ;;
esac
trap 'defaults delete "$BUNDLE" debugRaiseStrategy 2>/dev/null || true' EXIT

echo "Strategy: $STRATEGY, bundle $BUNDLE." >&2
echo "Switch with Tabby to a window whose app has other windows behind another app, $SWITCHES times…" >&2

log stream --style compact \
  --predicate "subsystem == \"$BUNDLE\" AND category == \"Raise\"" 2>/dev/null |
  grep --line-buffered -E 'raise: ' |
  head -n "$SWITCHES" |
  awk -v strategy="$STRATEGY" '
    {
      sub(/.*raise: /, "")
      print; fflush()
      n++
      if (match($0, /after [0-9]+/)) { a = substr($0, RSTART + 6, RLENGTH - 6) + 0; if (a > 0) bad++ }
      if ($0 ~ /target in front true/) front++
    }
    END {
      if (!n) { print "no switches captured"; exit 1 }
      printf "\n== %s: %d switches, target in front %d, extra windows pulled forward in %d\n", strategy, n, front, bad
    }'

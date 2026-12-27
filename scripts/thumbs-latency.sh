#!/bin/bash
# Measures how long the Thumbnails-style switcher takes to fill on THIS
# machine, from a running Tabby build of this branch (which logs a
# per-switch timeline under the "Performance" category).
#
#   scripts/thumbs-latency.sh [activation|present] [concurrency] [switches]
#
#   activation  capture thumbnails from ⌘Tab (the new default)
#   present     capture only once the HUD appears (the old behavior)
#   concurrency captures in flight at once (default 4)
#   switches    how many ⌘Tab sessions to collect (default 8)
#
# While it waits, hold ⌘Tab until the HUD shows (Appearance → Style must be
# Thumbnails), release, and repeat. It sets two hidden diagnostic defaults
# (read live, no relaunch needed) and restores them when it exits. Only
# timings and counts are printed; no window titles are logged.
#
# BUNDLE=dev.seanking.Tabby.dev scripts/thumbs-latency.sh   # Debug build
set -euo pipefail

MODE=${1:-activation}
CONCURRENCY=${2:-4}
SWITCHES=${3:-8}
BUNDLE=${BUNDLE:-dev.seanking.Tabby}

case "$MODE" in
  activation) defaults delete "$BUNDLE" debugThumbnailsCaptureOnPresent 2>/dev/null || true ;;
  present)    defaults write "$BUNDLE" debugThumbnailsCaptureOnPresent -bool YES ;;
  *) echo "mode must be activation or present" >&2; exit 2 ;;
esac
if [ "$CONCURRENCY" = 4 ]; then
  defaults delete "$BUNDLE" debugThumbnailCaptureConcurrency 2>/dev/null || true
else
  defaults write "$BUNDLE" debugThumbnailCaptureConcurrency -int "$CONCURRENCY"
fi
restore() {
  defaults delete "$BUNDLE" debugThumbnailsCaptureOnPresent 2>/dev/null || true
  defaults delete "$BUNDLE" debugThumbnailCaptureConcurrency 2>/dev/null || true
}
trap restore EXIT

echo "Mode: $MODE, $CONCURRENCY concurrent, bundle $BUNDLE." >&2
echo "Now hold ⌘Tab until the thumbnails HUD shows, release, and repeat $SWITCHES times…" >&2

# One "thumbnails:" line per session once its captures finish.
log stream --style compact \
  --predicate "subsystem == \"$BUNDLE\" AND category == \"Performance\"" 2>/dev/null |
  grep --line-buffered -E 'thumbnails: thumbnails, ' |
  grep --line-buffered -F '{' |
  head -n "$SWITCHES" |
  awk -v mode="$MODE" -v conc="$CONCURRENCY" '
    function ms(name,   r) { if (match($0, name " [0-9]+ms")) { r = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", r); return r + 0 } return -1 }
    function med(a, n,   i, j, t) { for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (a[j] < a[i]) { t = a[i]; a[i] = a[j]; a[j] = t } return (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
    {
      shown = ms("shown"); done = ms("thumbnailsDone"); first = ms("firstThumbnail")
      if (shown < 0 || done < 0) next
      n++
      match($0, /windows:/); w = substr($0, 1, RSTART); sub(/.*thumbnails, /, "", w); win[n] = w + 0
      filled[n] = 0; if (match($0, /\[[0-9]+\//)) { f = substr($0, RSTART + 1, RLENGTH - 2); filled[n] = f + 0 }
      frac[n] = win[n] ? filled[n] / win[n] * 100 : 0
      wait[n] = done > shown ? done - shown : 0
      s[n] = shown; d[n] = done; fi[n] = first
      printf "switch %d: %d windows, %d filled at open, shown %dms, first thumbnail %dms, all %dms, placeholders after open %dms\n", n, win[n], filled[n], shown, first, done, wait[n]
      fflush()
    }
    END {
      if (!n) { print "no complete sessions captured"; exit 1 }
      printf "\n== %s, %d concurrent, %d switches (medians)\n", mode, conc, n
      printf "filled at open: %.0f%%   shown: %dms   all thumbnails: %dms   placeholders after open: %dms\n", med(frac, n), med(s, n), med(d, n), med(wait, n)
    }'

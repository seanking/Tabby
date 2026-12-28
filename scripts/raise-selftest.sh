#!/bin/bash
# Measures, without any clicking, whether switching to one window brings the
# rest of its app's windows forward, for each raise strategy
# (WindowManager.RaiseStrategy: legacyUnhide, immediate, unhideOnly, control;
# keys / keysHold press a real ⌘Tab for whichever Tabby is running instead).
# Aborts if the screen is locked or someone starts using the Mac.
#
#   scripts/raise-selftest.sh [trials] [strategies]
#   TARGET=Preview scripts/raise-selftest.sh   # TextEdit (default), Preview or Script Editor
#
# Uses the Debug build (Tabby-Dev, which must already have Accessibility
# permission): opens three throwaway documents in TARGET, launches Tabby-Dev
# in its Debug-only self-test mode (no event tap, no menu item), which covers
# them with a separate helper app's window (scripts/raise-cover, built here;
# the helper is made the active app before each switch), switches to one of TARGET's windows and
# counts TARGET's other windows that came above the cover, then quits. Cleans up afterwards (quitting TARGET
# if it wasn't already running, else closing just those documents).
# Windows will move on screen for a few seconds per trial.
set -euo pipefail

TRIALS=${1:-5}
STRATEGIES=${2:-legacyUnhide,immediate}
TARGET=${TARGET:-TextEdit}
APP=${APP:-$(ls -d ~/Library/Developer/Xcode/DerivedData/Tabby-*/Build/Products/Debug/Tabby-Dev.app | head -1)}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/tabby-raise.XXXXXX")
OUT="$WORK/result.txt"
COVER="$WORK/raise-cover"
swiftc -O "$(dirname "$0")/raise-cover/main.swift" -o "$COVER"
mkdir -p "$WORK/docs"
case "$TARGET" in
  TextEdit) EXT=txt ;;
  Preview) EXT=png ;;
  "Script Editor") EXT=applescript ;;
  *) echo "TARGET must be TextEdit, Preview or Script Editor" >&2; exit 2 ;;
esac
for i in 1 2 3; do
  f="$WORK/docs/raise-test-$i.$EXT"
  case "$EXT" in
    png) sips -s format png -z 240 $((240 + i * 40)) /System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns --out "$f" >/dev/null ;;
    *) echo "-- Tabby raise self-test $i" > "$f" ;;
  esac
done

WAS_RUNNING=$(pgrep -xq "$TARGET" && echo yes || echo no)
cleanup() {
  pkill -f "$COVER" 2>/dev/null || true
  if [ "$WAS_RUNNING" = no ]; then
    osascript -e "tell application \"$TARGET\" to quit saving no" >/dev/null 2>&1 || true
  else
    for i in 1 2 3; do
      osascript -e "tell application \"$TARGET\" to close (every window whose name contains \"raise-test-$i\") saving no" >/dev/null 2>&1 || true
    done
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# One at a time, so apps like Preview don't group them into one window.
for f in "$WORK"/docs/raise-test-*; do open -a "$TARGET" "$f"; sleep 1.2; done

open -W -n "$APP" --args -raiseSelfTest "$OUT" -raiseSelfTestTrials "$TRIALS" -raiseSelfTestStrategies "$STRATEGIES" -raiseSelfTestTarget "$TARGET" -raiseSelfTestCover "$COVER"
cat "$OUT"

#!/bin/bash
# Benchmarks Tabby's five most common user flows on a Release build using
# generated window data (see scripts/bench/main.swift). Never touches the
# live window list, real apps, accounts, preferences files or permissions,
# and never puts a window on screen.
#
#   scripts/bench.sh            # 10 runs per flow
#   RUNS=3 scripts/bench.sh     # quicker
#
# For each flow, each run is a fresh process reporting the median ms per
# operation; the table shows the median across runs and the spread
# (max |run - median| / median). Spread > 10% is flagged as NOISY.
set -euo pipefail
cd "$(dirname "$0")/.."

RUNS=${RUNS:-10}
OUT=build/bench
DD=build/bench-dd
mkdir -p "$OUT"

echo "== Release build (xcodebuild, signing disabled)" >&2
xcodebuild -project Tabby.xcodeproj -scheme Tabby -configuration Release \
  -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO build -quiet >&2

echo "== Bench harness (app sources, Release flags: -O -wmo)" >&2
SOURCES=$(ls Tabby/*.swift | grep -v '/TabbyApp.swift$')
xcrun swiftc -O -wmo -D TABBY_BENCH -swift-version 5 \
  -target "$(uname -m)-apple-macos26.0" -module-name Tabby \
  $SOURCES scripts/bench/main.swift -o "$OUT/tabby-bench" 2>&1 | grep -v warning >&2 || true
[ -x "$OUT/tabby-bench" ] || { echo "harness build failed" >&2; exit 1; }

FLOWS="hud_open hud_navigate filter_type thumbs_navigate menu_open"
RAW="$OUT/raw.txt"
: > "$RAW"
for flow in $FLOWS; do
  for ((i = 1; i <= RUNS; i++)); do
    "$OUT/tabby-bench" "$flow" >> "$RAW"
  done
done

echo
printf "%-16s %12s %12s %12s %8s\n" flow median_ms min_ms max_ms spread
awk '
  { v[$1] = v[$1] " " $2; order[$1] = order[$1] ? order[$1] : ++n; names[n] = $1 }
  END {
    noisy = 0
    for (k = 1; k <= n; k++) {
      f = names[k]; c = split(substr(v[f], 2), a, " ")
      for (i = 1; i <= c; i++) for (j = i + 1; j <= c; j++) if (a[j] + 0 < a[i] + 0) { t = a[i]; a[i] = a[j]; a[j] = t }
      med = (c % 2) ? a[(c + 1) / 2] : (a[c / 2] + a[c / 2 + 1]) / 2
      dlo = (med - a[1]) / med; dhi = (a[c] - med) / med; s = dlo > dhi ? dlo : dhi
      flag = s > 0.10 ? "  NOISY" : ""; if (s > 0.10) noisy = 1
      printf "%-16s %12.3f %12.3f %12.3f %7.1f%%%s\n", f, med, a[1], a[c], s * 100, flag
    }
    exit noisy
  }' "$RAW" | tee "$OUT/summary.txt"

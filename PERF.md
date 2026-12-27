# Tabby performance pass (branch `perf/auto`)

## Method

`scripts/bench.sh` builds the app in Release (`xcodebuild -configuration Release`,
signing disabled). It then compiles the app's own sources with the same Release
flags (`-O -wmo`) plus `-D TABBY_BENCH` into a headless harness
(`scripts/bench/main.swift`). The harness drives the real `SwitcherRootView`
(SwiftUI, in an offscreen `NSHostingView`), the real `SwitcherController` filter
path and the real menu builders, using **150 generated windows across 40
generated apps** (deterministic seed, mixed-length titles with em-dash segments,
accents and CJK). It never reads the live window list, real apps, accounts,
preference files or permissions, and it never puts a window on screen. Each
iteration does the same layout + `fittingSize` pass that
`centerOnActiveScreen` does.

Each flow runs as 10 fresh processes. Each process reports its median ms per
operation. The table shows the median across the 10 runs, and the spread is
max |run − median| / median.

### The five flows (from the code)

| Flow | What happens in the app | Bench op |
| --- | --- | --- |
| `hud_open` | ⌘Tab held → `activate()` snapshot → HUD (list style, the default) laid out | one session: load list + layout |
| `hud_navigate` | Tab / arrows while the list HUD is up (`advance`) | one selection move + layout |
| `filter_type` | ⌘F, then typing / Delete in the filter (`insertFilterText`/`deleteFilterCharacter`) | one keystroke + layout |
| `thumbs_navigate` | Tab while the Thumbnails-style HUD is up | one selection move + layout |
| `menu_open` | Opening the menu-bar item (`menuNeedsUpdate` → `dockMenuGroups` + `populateStatusMenu`). The Dock menu is the same code. | one menu rebuild |

**Not measurable automatically → SKIPPED:** `WindowManager.listWindows()`
(Accessibility IPC to other apps), ScreenCaptureKit thumbnail capture and
`activate(_:)` (SkyLight/AX) all need real windows of real apps, plus
Accessibility and Screen Recording grants. Generated data can't stand in for
them, and I didn't guess at their numbers.

## Baseline (commit 375668b, 10 runs/flow)

```
flow                median_ms       min_ms       max_ms   spread
hud_open             1177.940     1168.529     1185.749     0.8%
hud_navigate          387.045      384.901      394.551     1.9%
filter_type           113.140      110.590      120.057     6.1%
thumbs_navigate         3.625        3.559        3.728     2.9%
menu_open               1.624        1.589        1.700     4.7%
```

Tests at baseline: 143 tests in 14 suites passed (`xcodebuild test`).

## Ranked backlog (noticeability × frequency)

### 1. List HUD measures every label once per row: O(n²) text layout per render
- **Evidence:** In `SwitcherView.listColumn`, `nameWidth: nameColumnWidth` sits
  inside the `ForEach`. `nameColumnWidth` is a computed property that runs
  `NSString.size(withAttributes:)` over *all* of `allWindows`, so one body
  evaluation does (n+1)·n text measurements. `sample` of `hud_navigate`: 1603
  of 1637 main-thread samples are in the row closure, 1307 + 268 of them in
  `nameColumnWidth.getter` (CoreText shaping, plus `switcherDisplayName`).
  Scaling is quadratic: hud_open is 147 ms at 50 windows, 512 ms at 100 and
  4813 ms at 300.
- **Frequency:** every ⌘Tab that shows the list (the default style), every
  Tab/arrow press and every filter keystroke.
- **Target:** hud_navigate ≤ 20 ms and hud_open ≤ 150 ms at 150 windows.
- **Status:** **DONE** (921b110). hud_navigate 387.045 → 5.898 ms (−98.5%), hud_open 1177.940 → 33.824 ms (−97.1%). Both targets met.

### 2. Filter keystroke re-measures all 150 labels even though they can't change
- **Evidence:** the width is measured against `allWindows`, which is fixed for
  the whole session (the docs say so: "Measured against the full, unfiltered
  list so filtering can't change the HUD's width"). Each keystroke changes
  `filterText`, `filterCursor`, `windows` and `selectedIndex`, and each change
  re-runs the body and the full measurement. Even after #1 that leaves one full
  CoreText pass over 150 labels per keystroke.
- **Frequency:** every filter keystroke and every navigation step.
- **Target:** filter_type ≤ 15 ms.
- **Status:** **DONE**, target met by #1's fix (921b110) with no separate change: filter_type 113.140 → 4.036 ms (≤ 15 ms target). A per-session width cache would only save about 2.5 ms more per keystroke. I left it out as unneeded state (safer option).

### 3. Dock / menu-bar menu sort recomputes display names inside the comparator
- **Evidence:** `dockMenuGroups` calls `switcherDisplayName` twice per
  comparison, O(n log n) calls in total. A `sample` at 5000 windows (300 ms per
  open): 1944 samples in the sort, 767 of them in `switcherDisplayName`
  (`components(separatedBy:)`).
- **Frequency:** every time the menu-bar item or the Dock menu opens.
- **Target:** menu_open ≤ 1.15 ms (−30%).
- **Status:** **DONE** (cb7c08a). menu_open 1.581 → 1.022 ms (−35.4%). Target met.

### 4. `switcherDisplayName` splits titles with Foundation `components(separatedBy:)`
- **Evidence:** this is the label for every row, tile and menu item. The profile
  shows `components(separatedBy:)` → `_StringCompareOptionsIterable._range`
  under every caller: 202/268 samples of the width pass, 21/64 of the
  `WindowTile.body` samples, and 751/767 of the display-name time in the menu
  sort. Only the last em-dash segment is ever used.
- **Frequency:** per row or tile render, and per menu item.
- **Target:** thumbs_navigate ≤ 3.35 ms (−7.5%, beyond its 2.9% noise).
- **Status:** **DONE** (b3a4037). thumbs_navigate 3.530 → 3.277 ms (−7.2%). Target met. Also menu_open −39.7%, hud_navigate −8.4%, filter_type −8.7%.

### 5. Thumbnails HUD re-evaluates every tile's body on each selection move
- **Evidence:** a `sample` of `thumbs_navigate` at 600 windows: 64 of the 394
  layout samples are in `WindowTile.body.getter` for tiles whose inputs didn't
  change. Only two tiles (old and new selection) change per move.
- **Frequency:** every Tab in the Thumbnails style (not the default).
- **Target:** thumbs_navigate ≤ 2.9 ms (−20%).
- **Status:** **DONE** (d24522b), first attempt. thumbs_navigate 3.277 → 1.707 ms (−47.9%). Target met.

## Results log

| # | Commit | Change | Primary flow before → after (median ms) | Spread | Other flows | Tests |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 921b110 | name column measured once per render | hud_navigate 387.045 → 5.898; hud_open 1177.940 → 33.824; filter_type 113.140 → 4.036 | 5.8% / 7.6% / 25.8%\* | all faster | 143/143 |
| 2 | (none) | met by #1 | filter_type 113.140 → 4.036 | | | 143/143 |
| 3 | cb7c08a | menu sort keys precomputed | menu_open 1.581 → 1.022 | 1.5% | ≤ +1.7% (paths not touched) | 143/143 |
| 4 | b3a4037 | last em-dash found without Foundation split | thumbs_navigate 3.530 → 3.277 | 1.5% | all faster | 143/143 |
| 5 | d24522b | Equatable thumbnail tiles | thumbs_navigate 3.277 → 1.707 | 2.4% | all within ±1% | 143/143 |

\* One outlier run (5.08 ms against a 4.04 ms median). The 96% gain is far
beyond that noise, and the next three full runs of the flow had a spread of
2.3–11.3%.

## Final summary

Final `scripts/bench.sh` (10 runs/flow, 150 generated windows) at d24522b:

```
flow                median_ms       min_ms       max_ms   spread
hud_open               32.921       32.641       33.481     1.7%
hud_navigate            5.415        5.359        5.491     1.4%
filter_type             3.617        3.533        3.778     4.4%
thumbs_navigate         1.707        1.665        1.730     2.4%
menu_open               0.609        0.592        0.622     2.7%
```

| Flow | Baseline | Final | Change |
| --- | --- | --- | --- |
| hud_open | 1177.940 | 32.921 | −97.2% (35.8× faster) |
| hud_navigate | 387.045 | 5.415 | −98.6% (71.5×) |
| filter_type | 113.140 | 3.617 | −96.8% (31.3×) |
| thumbs_navigate | 3.625 | 1.707 | −52.9% |
| menu_open | 1.624 | 0.609 | −62.5% |

All 5 backlog items are DONE. None were REJECTED. The flows listed above as
not measurable automatically (AX window enumeration, ScreenCaptureKit
capture, window activation) are SKIPPED. Tests: 143 tests in 14 suites pass.
No tests were changed and no features were removed. No cached or stale data
was introduced: every render still measures the current list.

The biggest finding is #1. With the default list style, each Tab press
re-shaped every window title once per row, so a 150-window HUD took about
0.4 s per keystroke and about 1.2 s to open. At 300 windows it took about 4.8 s
to open.

Decisions logged:
- The benchmark compiles the app sources directly with `swiftc` (Release flags)
  instead of adding an Xcode target. This avoids editing `project.pbxproj`,
  which has your uncommitted local `DEVELOPMENT_TEAM` change. That change is
  left uncommitted and untouched.
- `TABBY_BENCH` entry points in `SwitcherController.swift` are compiled only
  into the harness, never into the app.
- The benchmark uses 150 windows instead of 300 so that 10 runs of the
  quadratic baseline finish in about 5 minutes.

## Follow-up: slow Thumbnails-style open (153c8cd)

**Finding.** Rendering is not the slow part. The harness's new flows put a
Thumbnails-style open at about 34 ms for 150 windows (warm and cold) and about
2.6 ms of main-thread work per delivered capture. The thumbnails grid shows
every window's snapshot as soon as it opens, but captures only started
*after* the HUD was presented, which is after the 0.4 s activation delay. So
the grid opened on placeholder icons and filled in 4 captures at a time. How
long that takes depends on the ScreenCaptureKit enumeration and the number of
windows, which is why it was only slow *sometimes*.

**Fix.** In the Thumbnails style, the capture refresh now starts at ⌘Tab
(`activate()`) and overlaps the activation delay. Presenting the HUD keeps
that refresh instead of restarting it, and a quick switch that never shows
the HUD cancels it. The list style is unchanged.

**Metrics.** Each switch now logs a timeline of offsets from activation:
listed, snapshot, presented, shown, visible, contentReady, firstThumbnail and
thumbnailsDone, plus captured/requested counts. `Activate` and `Present`
signpost intervals sit alongside the existing thumbnail signposts. To read
the log:

```
log stream --level info --predicate 'subsystem BEGINSWITH "dev.seanking.Tabby" AND category == "Performance"'
```

Lines look like `HUD visible: thumbnails, 24 windows: listed 9ms, snapshot
12ms, presented 403ms, shown 410ms, visible 425ms, contentReady 60ms,
firstThumbnail 95ms`. With this change, `firstThumbnail` should land
*before* `presented`.

**Measured (7f297e8).** The new `thumbs_session` harness flow runs the
controller's real activate → activation delay (0.4 s default) → present →
capture path. The window list and ScreenCaptureKit are swapped for bench-only
stand-ins with fixed latencies, and each session starts with an empty
thumbnail cache (like the first switch after launch, or newly opened windows).
The panel is laid out but never put on screen. "Before" is the
`SwitcherController.swift` from 82303c7, built with the same harness hooks
and everything else identical.

| windows / enumeration ms / capture ms | Before: tiles filled when HUD appears | Before: placeholder time after HUD appears | After: tiles filled | After: placeholder time |
| --- | --- | --- | --- | --- |
| 20 / 80 / 30 | 0/20 | 157 ms | **20/20** | **0 ms** |
| 40 / 80 / 30 | 0/40 | 308 ms | **40/40** | **0 ms** |
| 40 / 300 / 30 | 0/40 | 306 ms | 12/40 | 193 ms |
| 40 / 80 / 60 | 0/40 | 617 ms | 20/40 | 252 ms |
| 100 / 80 / 30 | 0/100 | 771 ms | 40/100 | 444 ms |
| 150 / 300 / 60 | 0/150 | 2294 ms | 4/150 | 2178 ms |

Repeatability at 40/80/30, 10 process runs each: before was 307.0–311.9 ms of
placeholders after the HUD appeared, after was 0.0 ms in every run.

**Caveats.**
- The latencies are assumptions. This environment has no Accessibility or
  Screen Recording grant, so real ScreenCaptureKit timings couldn't be taken.
  The `Performance` log lines report the real values on a real machine.
- The fix gains at most the activation delay. With many windows or slow
  captures (the last rows of the table), the 4-at-a-time capture limit
  dominates and the grid still fills after the HUD appears. Raising that limit
  is the obvious next step. It wasn't done here because the harness's
  simulated captures parallelize perfectly, so it would show a gain no matter
  how the real ScreenCaptureKit behaves. Compare `thumbnailsDone` against the
  window count in the logs first.
- The five original benchmark flows were unaffected (3-run check at
  7f297e8: 35.9 / 5.8 / 3.9 / 1.8 / 0.66 ms, under a system load average
  of about 40 from unrelated processes). Tests: 146/146 pass.

## Round 2 (branch `perf/round2`, after v1.7)

Items 1, 3, 4, 5 and 6 from the follow-up review. Each has its own commit with
its numbers. The harness flows are in `scripts/bench/main.swift` and run
directly: `build/bench/tabby-bench <flow> …`. Medians are over 10 interleaved
before/after runs unless noted.

| # | Change | Metric | Before | After |
| --- | --- | --- | --- | --- |
| 1 | Keyboard event tap on its own thread (b683ef8) | wait for a key press arriving during 50 ms of main-thread work | 43.721 ms | **0.013 ms** |
| 1 | …plus key-up unsubscribed and `NSEvent` built only while filtering | tap handling per ordinary key press | 2407 ns (2 events) | **19 ns (1 event)** |
| 3 | One batched AX read per window (4c14fd7) | Accessibility round-trips per window per listing (counted from code) | 2–4 | **1** |
| 4 | Dock badges read off the main thread (efc789a) | `activate()` main-thread block, 30 ms stand-in Dock walk | 35.145 ms | **0.100 ms** |
| 5 | HUD views built only from mid-delay (cf7c053) | quick ⌘Tab main-thread CPU, 40 windows, list | 22.778 ms | **1.502 ms** |
| 5 | | held ⌘Tab main-thread CPU until shown, 150 windows, list | 411.086 ms | **103.815 ms** |
| 5 | | presenting (layout + order front), 150 windows, list | 5.259 ms | 0.518 ms (not slowed) |
| 6 | Full window list skipped when no app is hidden (70f2841) | real `listWindows()` on this machine, no hidden apps (5 runs) | 5.3–6.5 ms | **1.6–2.4 ms** |
| 6 | | the same with 1 hidden app | 6.3 ms | 6.0 ms (unchanged, as expected) |

**Finding behind #5.** In the list style, each presented session's thumbnail
refresh keeps filling the snapshot cache after the switch ends. Every
delivery re-rendered the hidden list, and each render measured every title.
At 150 windows that was about 70–130 off-screen renders and about 400 ms of
main-thread CPU during the next ⌘Tab hold.

**What's simulated or not measured:**
- **#1:** the live tap needs Accessibility access, so it wasn't exercised.
  The wait was measured on the run loop the tap's events are delivered on.
- **#3:** counted from the code, not timed, because it needs Accessibility.
- **#4:** uses a 30 ms stand-in for the Dock walk. The real gain equals the
  real walk's duration, which the new `badges` timeline milestone shows.

**Regression check:** `scripts/bench.sh` gave 36.1 / 5.9 / 4.2 / 1.9 /
0.65 ms, against 35.9 / 5.8 / 3.9 / 1.8 / 0.66 ms at v1.7.

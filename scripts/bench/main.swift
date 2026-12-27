// Benchmark harness for Tabby's most common user flows. Compiled by
// scripts/bench.sh together with the app's own sources (Release flags:
// -O, whole-module, -D TABBY_BENCH) so it exercises the real SwiftUI views,
// controller and menu code — but on a generated, deterministic window list,
// never the live window list, real apps, accounts or permissions.
//
// Usage: tabby-bench <flow> [windowCount]
// Prints: "<flow> <median ms per op> <ops>"
import AppKit
import SwiftUI

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write("usage: tabby-bench <flow> [windows]\n".data(using: .utf8)!)
    exit(2)
}
let flow = args[1]
let windowCount = args.count >= 3 ? Int(args[2]) ?? 150 : 150

// MARK: - Deterministic test data

struct LCG {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }
    mutating func pick<T>(_ items: [T]) -> T { items[Int(next() % UInt64(items.count))] }
}

let appNames = [
    "Safari", "Xcode", "Mail", "Notes", "Terminal", "Finder", "Messages", "Calendar",
    "Preview", "Music", "Slack", "Visual Studio Code", "Google Chrome", "Figma", "Pages",
    "Numbers", "Keynote", "Reminders", "Photos", "System Settings", "Activity Monitor",
    "TextEdit", "Firefox", "Zoom", "Discord", "Spotify", "Obsidian", "Arc", "Cursor",
    "Linear", "Notion", "1Password", "Things", "Fantastical", "Bear", "iTerm2", "Tower",
    "Sketch", "Affinity Designer", "Café Façade Éditeur",
]
let words = [
    "project", "report", "draft", "inbox", "release", "notes", "meeting", "design",
    "budget", "roadmap", "feature", "bugfix", "review", "summary", "weekly", "plan",
    "résumé", "naïve", "über", "日本語", "ドキュメント", "kanban", "sprint", "invoice",
]

func generateWindows(_ count: Int, seed: UInt64) -> [WindowInfo] {
    var rng = LCG(state: seed)
    var result: [WindowInfo] = []
    for i in 0..<count {
        let appIndex = Int(rng.next() % UInt64(appNames.count))
        let segments = 1 + Int(rng.next() % 3)
        var parts: [String] = []
        for _ in 0..<segments {
            let len = 1 + Int(rng.next() % 6)
            parts.append((0..<len).map { _ in rng.pick(words) }.joined(separator: " ") + " \(rng.next() % 1000)")
        }
        result.append(WindowInfo(
            id: CGWindowID(1000 + i),
            pid: pid_t(500 + appIndex),
            ownerName: appNames[appIndex],
            title: parts.joined(separator: " — "),
            bounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
            isHidden: i % 17 == 0,
            isMinimized: i % 23 == 0
        ))
    }
    return result
}

func solidImage(_ size: CGSize, hue: CGFloat) -> NSImage {
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor(hue: hue, saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
    NSRect(origin: .zero, size: size).fill()
    image.unlockFocus()
    return image
}

/// A capture as `WindowManager.thumbnail` returns it: a CGImage at 2x the
/// capped box, wrapped at the window's own point size.
func captureLikeImage(_ window: WindowInfo, box: CGSize, hue: CGFloat) -> NSImage {
    let fit = min(box.width / window.bounds.width, box.height / window.bounds.height, 1)
    let w = max(Int(window.bounds.width * fit * 2), 1), h = max(Int(window.bounds.height * fit * 2), 1)
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    ctx.setFillColor(NSColor(hue: hue, saturation: 0.6, brightness: 0.8, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    return NSImage(cgImage: ctx.makeImage()!, size: window.bounds.size)
}

// MARK: - Timing

@inline(__always) func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

func median(_ values: [Double]) -> Double {
    let s = values.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

func report(_ samples: [Double]) {
    print(String(format: "%@ %.4f %d", flow, median(samples), samples.count))
}

// MARK: - Host

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

let screen = CGRect(x: 0, y: 0, width: 1512, height: 945)
let style: SwitcherStyle = flow.hasPrefix("thumbs") ? .thumbnails : .list
// Registration domain only: nothing is written to any preferences file.
UserDefaults.standard.register(defaults: [
    SettingsKey.switcherStyle: style.rawValue,
    SettingsKey.showAppName: true,
    SettingsKey.uiScale: SettingsKey.defaultScale,
])

let windows = generateWindows(windowCount, seed: 42)
let pids = Set(windows.map(\.pid))
let icons = Dictionary(uniqueKeysWithValues: pids.map { pid in
    (pid, solidImage(CGSize(width: 64, height: 64), hue: CGFloat(pid % 40) / 40))
})

@MainActor func makeHost(_ controller: SwitcherController) -> NSHostingView<SwitcherRootView> {
    let hosting = NSHostingView(rootView: SwitcherRootView(controller: controller))
    // Offscreen, never ordered front: nothing appears on screen.
    let window = NSWindow(contentRect: screen, styleMask: [.borderless], backing: .buffered, defer: true)
    window.contentView = hosting
    return hosting
}

/// Same measure-then-fit pass `centerOnActiveScreen` does after each change.
@MainActor func layoutPass(_ hosting: NSView) {
    hosting.layoutSubtreeIfNeeded()
    _ = hosting.fittingSize
}

@MainActor func run() {
    switch flow {
    case "hud_open":
        // One Cmd+Tab session: snapshot loaded, HUD laid out, session ended.
        let controller = SwitcherController()
        let hosting = makeHost(controller)
        var samples: [Double] = []
        for i in 0..<10 {
            let t0 = now()
            controller.benchBegin(windows, icons: icons, thumbnails: [:], screen: screen)
            layoutPass(hosting)
            let t1 = now()
            controller.benchEnd()
            layoutPass(hosting)
            if i >= 2 { samples.append(Double(t1 - t0) / 1e6) }
        }
        report(samples)

    case "hud_navigate", "thumbs_navigate":
        // Holding Cmd and pressing Tab repeatedly through the list.
        let thumbs: [CGWindowID: NSImage]
        if style == .thumbnails {
            let tile = switcherTileSize(scale: SettingsKey.defaultScale, screenSize: screen.size)
            thumbs = Dictionary(uniqueKeysWithValues: windows.map { w in
                (w.id, solidImage(tile, hue: CGFloat(w.id % 97) / 97))
            })
        } else {
            thumbs = [:]
        }
        let controller = SwitcherController()
        let hosting = makeHost(controller)
        controller.benchBegin(windows, icons: icons, thumbnails: thumbs, screen: screen)
        layoutPass(hosting)
        var samples: [Double] = []
        for i in 0..<(style == .thumbnails ? 102 : 14) {
            let t0 = now()
            controller.benchAdvance()
            layoutPass(hosting)
            let t1 = now()
            if i >= 2 { samples.append(Double(t1 - t0) / 1e6) }
        }
        report(samples)

    case "filter_type":
        // ⌘F, then typing a query and deleting it, per keystroke.
        let controller = SwitcherController()
        let hosting = makeHost(controller)
        controller.benchBegin(windows, icons: icons, thumbnails: [:], screen: screen)
        controller.benchActivateFilter()
        layoutPass(hosting)
        let query = Array("project 4")
        var samples: [Double] = []
        for round in 0..<2 {
            for ch in query {
                let t0 = now()
                controller.benchType(String(ch))
                layoutPass(hosting)
                let t1 = now()
                if round > 0 { samples.append(Double(t1 - t0) / 1e6) }
            }
            for _ in query {
                let t0 = now()
                controller.benchBackspace()
                layoutPass(hosting)
                let t1 = now()
                if round > 0 { samples.append(Double(t1 - t0) / 1e6) }
            }
        }
        report(samples)

    case "thumbs_open", "thumbs_open_cold":
        // One Cmd+Tab session in the Thumbnails style, with every window's
        // last snapshot seeded from the cache (as `activate()` does). The cold
        // variant builds a fresh hosting view each time, like the first
        // switch after launch.
        let tile = switcherTileSize(scale: SettingsKey.defaultScale, screenSize: screen.size)
        let thumbs = Dictionary(uniqueKeysWithValues: windows.map { w in
            (w.id, captureLikeImage(w, box: tile, hue: CGFloat(w.id % 97) / 97))
        })
        let cold = flow == "thumbs_open_cold"
        var controller = SwitcherController()
        var hosting = makeHost(controller)
        var samples: [Double] = []
        for i in 0..<12 {
            if cold { controller = SwitcherController(); hosting = makeHost(controller) }
            let t0 = now()
            controller.benchBegin(windows, icons: icons, thumbnails: thumbs, screen: screen)
            layoutPass(hosting)
            hosting.display()
            let t1 = now()
            controller.benchEnd()
            layoutPass(hosting)
            if i >= 2 { samples.append(Double(t1 - t0) / 1e6) }
        }
        report(samples)

    case "thumbs_fill":
        // Thumbnails HUD open with no snapshots yet; captures arrive one at a
        // time, each a main-actor update + layout (loadThumbnails' delivery).
        let tile = switcherTileSize(scale: SettingsKey.defaultScale, screenSize: screen.size)
        let thumbs = windows.map { w in (w.id, captureLikeImage(w, box: tile, hue: CGFloat(w.id % 97) / 97)) }
        let controller = SwitcherController()
        let hosting = makeHost(controller)
        var samples: [Double] = []
        for round in 0..<3 {
            controller.benchBegin(windows, icons: icons, thumbnails: [:], screen: screen)
            layoutPass(hosting)
            for (id, image) in thumbs {
                let t0 = now()
                controller.benchDeliver(id, image)
                layoutPass(hosting)
                hosting.display()
                let t1 = now()
                if round > 0 { samples.append(Double(t1 - t0) / 1e6) }
            }
            controller.benchEnd()
            layoutPass(hosting)
        }
        report(samples)

    case "thumbs_session":
        // A full Thumbnails-style ⌘Tab held past the activation delay,
        // through the controller's real activate → delay → present → capture
        // path. Window list and ScreenCaptureKit are replaced by
        // `benchWindowSource` with fixed latencies (args: windows,
        // content-enumeration ms, per-capture ms). Each session starts with
        // an empty thumbnail cache (fresh controller), like the first switch
        // after launch or a set of newly opened windows.
        // Prints: filled-at-open count, ms from HUD shown until the grid is
        // full (0 if already full), and ms from ⌘Tab until full.
        let contentMS = args.count >= 4 ? Int(args[3]) ?? 80 : 80
        let captureMS = args.count >= 5 ? Int(args[4]) ?? 30 : 30
        let tile = switcherTileSize(scale: SettingsKey.defaultScale, screenSize: screen.size)
        let images = Dictionary(uniqueKeysWithValues: windows.map { w in
            (w.id, captureLikeImage(w, box: tile, hue: CGFloat(w.id % 97) / 97))
        })
        benchWindowSource = BenchWindowSource(
            windows: windows,
            contentDelay: .milliseconds(contentMS),
            captureDelay: .milliseconds(captureMS),
            image: { images[$0.id]! }
        )
        func spin(until done: () -> Bool, limit: Double = 10) {
            let deadline = Date().addingTimeInterval(limit)
            while !done(), Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.0005))
            }
        }
        var filledAtOpen: [Double] = [], afterOpen: [Double] = [], total: [Double] = []
        for _ in 0..<6 {
            let controller = SwitcherController()
            let t0 = now()
            controller.benchActivate()
            spin { controller.benchIsPresented }
            let shown = now()
            let atOpen = controller.benchThumbnailCount
            spin { controller.benchThumbnailCount == windows.count }
            let full = now()
            controller.benchCancel()
            spin(until: { false }, limit: 0.05)
            filledAtOpen.append(Double(atOpen))
            afterOpen.append(Double(full - shown) / 1e6)
            total.append(Double(full - t0) / 1e6)
        }
        print(String(format: "%@ filled_at_open %.0f/%d  shown_to_full_ms %.1f  cmdtab_to_full_ms %.1f",
                     flow, median(filledAtOpen), windows.count, median(afterOpen), median(total)))

    case "list_windows_real":
        // Times the real WindowManager.listWindows() against this machine's
        // window server. Prints only timings and counts, never window data.
        // Without Accessibility access the per-app AX queries fail at once, so
        // this isolates the CoreGraphics / NSWorkspace part of the listing.
        let manager = WindowManager()
        var samples: [Double] = []
        var count = 0
        let iterations = ProcessInfo.processInfo.environment["BENCH_LONG"] != nil ? 3000 : 53
        for i in 0..<iterations {
            let t0 = now()
            count = manager.listWindows().count
            let t1 = now()
            if i >= 3 { samples.append(Double(t1 - t0) / 1e6) }
        }
        let hiddenApps = NSWorkspace.shared.runningApplications.filter(\.isHidden).count
        print(String(format: "%@ %.4f %d  (windows listed %d, hidden apps %d)", flow, median(samples), samples.count, count, hiddenApps))

    case "quick_switch":
        // A quick ⌘Tab (released before the HUD appears) through the real
        // controller, after one earlier presented session so the hidden panel
        // exists, as it does in normal use. Window list and Dock badges come
        // from `benchWindowSource` (args: windows, style list|thumbnails,
        // stand-in Dock badge walk ms). Prints the median time activate()
        // blocks the main thread and the main thread's CPU time over the
        // following 30 ms (where any layout of the hidden HUD lands).
        let quickStyle = args.count >= 4 ? args[3] : "list"
        let badgeMS = args.count >= 5 ? Double(args[4]) ?? 0 : 0
        UserDefaults.standard.register(defaults: [SettingsKey.switcherStyle: quickStyle])
        benchWindowSource = BenchWindowSource(
            windows: windows,
            contentDelay: .milliseconds(5),
            captureDelay: .milliseconds(5),
            image: { _ in NSImage(size: NSSize(width: 1, height: 1)) },
            badgeDelay: badgeMS / 1000
        )
        func spinFor(_ seconds: Double) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) }
        }
        func cpu() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        let controller = SwitcherController()
        controller.benchActivate()
        let deadline = Date().addingTimeInterval(5)
        while !controller.benchIsPresented, Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) }
        controller.benchCancel()
        spinFor(0.1)
        var blocked: [Double] = [], mainCPU: [Double] = []
        for i in 0..<13 {
            let c0 = cpu(), t0 = now()
            controller.benchActivate()
            let t1 = now()
            spinFor(0.03)
            let c1 = cpu()
            controller.benchCancel()
            spinFor(0.05)
            if i >= 3 {
                blocked.append(Double(t1 - t0) / 1e6)
                mainCPU.append(Double(c1 - c0) / 1e6)
            }
        }
        print(String(format: "%@ activate_blocks_ms %.3f  main_cpu_ms %.3f  (%d windows, %@, badge walk %.0f ms)",
                     flow, median(blocked), median(mainCPU), windows.count, quickStyle, badgeMS))

    case "hold_open":
        // ⌘Tab held past the activation delay (0.4 s default), through the
        // real controller: prints the median time presenting took (layout +
        // order front, the `presented`→`shown` milestones) and the main
        // thread's CPU time from ⌘Tab until the HUD was shown. Args: windows,
        // style list|thumbnails.
        let holdStyle = args.count >= 4 ? args[3] : "list"
        UserDefaults.standard.register(defaults: [SettingsKey.switcherStyle: holdStyle])
        if let d = ProcessInfo.processInfo.environment["BENCH_DELAY"], let v = Double(d) {
            UserDefaults.standard.register(defaults: [SettingsKey.activationDelay: v])
        }
        benchWindowSource = BenchWindowSource(
            windows: windows,
            contentDelay: .milliseconds(5),
            captureDelay: .milliseconds(5),
            image: { _ in NSImage(size: NSSize(width: 1, height: 1)) }
        )
        func cpuNow() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        func runUntil(_ done: () -> Bool) {
            let end = Date().addingTimeInterval(5)
            while !done(), Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) }
        }
        let controller = SwitcherController()
        var present: [Double] = [], cpuToShown: [Double] = [], renders: [Double] = []
        let holdIterations = ProcessInfo.processInfo.environment["BENCH_LONG"] != nil ? 200 : 9
        for i in 0..<holdIterations {
            let c0 = cpuNow()
            benchListBodyCount = 0
            controller.benchActivate()
            runUntil { controller.benchIsPresented }
            let c1 = cpuNow()
            if i >= 1, let ms = controller.benchPresentMS {
                present.append(ms)
                cpuToShown.append(Double(c1 - c0) / 1e6)
                renders.append(Double(benchListBodyCount))
            }
            controller.benchCancel()
            let end = Date().addingTimeInterval(0.1)
            while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) }
        }
        print(String(format: "%@ present_ms %.3f  main_cpu_to_shown_ms %.3f  list_renders %.0f  (%d windows, %@)",
                     flow, median(present), median(cpuToShown), median(renders), windows.count, holdStyle))

    case "tap_cost":
        // Per-event cost of the keyboard tap's handler for ordinary typing
        // while the switcher is idle (every key press on the Mac goes through
        // it). Prints median ns per key press (all events it subscribes to).
        let tap = EventTapManager()
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false)!
        let perPress = EventTapManager.benchEventsPerKeyPress
        var samples: [Double] = []
        for round in 0..<12 {
            let t0 = now()
            for _ in 0..<2000 {
                _ = tap.benchHandle(.keyDown, down)
                if perPress > 1 { _ = tap.benchHandle(.keyUp, up) }
            }
            let t1 = now()
            if round >= 2 { samples.append(Double(t1 - t0) / 2000) }
        }
        print(String(format: "%@ ns_per_key_press %.0f  events_per_key_press %d", flow, median(samples), perPress))

    case "tap_wait":
        // How long a key press waits to be handled when it arrives while
        // Tabby's main thread is busy (50 ms of work, e.g. listing windows or
        // a layout pass). The press is scheduled onto the run loop the tap's
        // events are delivered on (the tap's own mach-port source uses the
        // same run loop), 5 ms into the busy period.
        let tap = EventTapManager()
        let loop = tap.benchTapRunLoop()
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        var waits: [Double] = []
        for _ in 0..<12 {
            let handledAt = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
            handledAt.pointee = 0
            let scheduledAt = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
            let poster = Thread {
                Thread.sleep(forTimeInterval: 0.005)
                scheduledAt.pointee = now()
                CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) {
                    _ = tap.benchHandle(.keyDown, down)
                    handledAt.pointee = now()
                }
                CFRunLoopWakeUp(loop)
            }
            let busyStart = now()
            poster.start()
            while now() - busyStart < 50_000_000 {}   // main thread busy for 50 ms
            let end = Date().addingTimeInterval(1)
            while handledAt.pointee == 0, Date() < end {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001))
            }
            waits.append(Double(handledAt.pointee - scheduledAt.pointee) / 1e6)
            handledAt.deallocate(); scheduledAt.deallocate()
            Thread.sleep(forTimeInterval: 0.02)
        }
        print(String(format: "%@ key_press_wait_ms %.3f  (max %.3f)", flow, median(waits), waits.max() ?? 0))

    case "menu_open":
        // Opening the menu-bar item (rebuilt on every open) with the window list.
        let menu = NSMenu()
        let icon = solidImage(CGSize(width: 16, height: 16), hue: 0.5)
        var samples: [Double] = []
        for i in 0..<103 {
            let t0 = now()
            populateStatusMenu(
                menu,
                groups: dockMenuGroups(for: windows),
                showWindows: true,
                target: nil,
                icon: { _ in icon }
            )
            let t1 = now()
            if i >= 3 { samples.append(Double(t1 - t0) / 1e6) }
        }
        report(samples)

    default:
        FileHandle.standardError.write("unknown flow \(flow)\n".data(using: .utf8)!)
        exit(2)
    }
}

MainActor.assumeIsolated { run() }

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

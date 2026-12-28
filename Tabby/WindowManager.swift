import AppKit
import ApplicationServices
import CoreGraphics
import OSLog
import ScreenCaptureKit

/// Signposts for the thumbnail pipeline (shareable-content enumeration, each
/// window capture, and the switcher's refresh as a whole), so where the time
/// goes before tiles fill in can be inspected in Instruments' os_signpost
/// track. Shared by `WindowManager` and `SwitcherController`.
let thumbnailSignposter = OSSignposter(
    subsystem: Bundle.main.bundleIdentifier ?? "Tabby",
    category: "Thumbnails"
)

#if TABBY_BENCH
/// Bench-only stand-in for the live window list and ScreenCaptureKit
/// (compiled only into `scripts/bench`'s harness): generated windows, and
/// captures that take a fixed time, so the controller's real session timing
/// can be measured without real windows or Screen Recording access.
struct BenchWindowSource {
    var windows: [WindowInfo]
    var contentDelay: Duration
    var captureDelay: Duration
    var image: (WindowInfo) -> NSImage
    /// How long the stand-in Dock badge walk blocks (the real one is
    /// synchronous Accessibility IPC to the Dock).
    var badgeDelay: TimeInterval = 0
}
nonisolated(unsafe) var benchWindowSource: BenchWindowSource?
#endif

/// Enumerates on-screen windows across every app and can raise/focus one of
/// them by combining the CoreGraphics window list (for ordering, bounds and
/// thumbnails) with the Accessibility API (for actually focusing a specific
/// window rather than just activating an app).
final class WindowManager: Sendable {
    private let selfPID = ProcessInfo.processInfo.processIdentifier

    /// Returns on-screen, layer-0 windows in front-to-back order, which
    /// approximates most-recently-used order — the same list Windows 11's
    /// Alt+Tab shows (individual windows, not grouped by app).
    func listWindows() -> [WindowInfo] {
        #if TABBY_BENCH
        if let source = benchWindowSource { return source.windows }
        #endif
        // The on-screen list excludes hidden apps (their windows aren't on
        // screen), so query the full window list too and append any windows
        // that belong to a hidden app, flagged so the UI can gray them out.
        let onScreen = copyWindows(options: [.optionOnScreenOnly, .excludeDesktopElements])
        let visibleIDs = Set(onScreen.map(\.id))

        let hiddenPIDs = Set(
            NSWorkspace.shared.runningApplications
                .filter(\.isHidden)
                .map(\.processIdentifier)
        )

        // The full list (every window on every space, ~10x the on-screen one)
        // is only needed to find hidden apps' windows, so skip it when no app
        // is hidden — the common case.
        let hidden = (hiddenPIDs.isEmpty ? [] : copyWindows(options: [.excludeDesktopElements]))
            .filter { hiddenPIDs.contains($0.pid) && !visibleIDs.contains($0.id) }
            .map { window -> WindowInfo in
                var window = window
                window.isHidden = true
                return window
            }

        let visibleAndHidden0 = onScreen + hidden

        // Both passes below need each relevant app's AX window map: this pass
        // to verify/fill in the CG-based windows, and `minimizedWindows` to
        // find windows CoreGraphics doesn't list at all. Fetching it once per
        // pid here — instead of once per pass, as before — halves the
        // Accessibility IPC round-trips `listWindows()` makes per activation.
        let regularPIDs = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map(\.processIdentifier)
        let pids = Set(visibleAndHidden0.map(\.pid)).union(regularPIDs).subtracting([selfPID])
        let axByPID = Dictionary(uniqueKeysWithValues: pids.map {
            ($0, axWindowsByID(for: $0, timeout: Self.listingAXTimeout))
        })

        // Each window's subrole, title and minimized state, fetched in one
        // Accessibility round-trip per window (on first use) and shared by
        // both passes, instead of one call per attribute per pass.
        let attributes = AXWindowAttributeCache()

        let visibleAndHidden = standardWindows(visibleAndHidden0, axByPID: axByPID, attributes: attributes)

        // Minimized windows aren't reliably present in the CoreGraphics list, so
        // gather them from the Accessibility tree and append them (grayed out).
        let minimized = minimizedWindows(
            excluding: Set(visibleAndHidden.map(\.id)),
            axByPID: axByPID,
            attributes: attributes
        )

        return visibleAndHidden + minimized
    }

    /// Collects minimized standard windows straight from each regular app's
    /// Accessibility tree (`AXMinimized`), since CoreGraphics doesn't reliably
    /// list minimized windows. Skips ids already present in the CG-based list.
    private func minimizedWindows(
        excluding existingIDs: Set<CGWindowID>,
        axByPID: [pid_t: [CGWindowID: AXUIElement]],
        attributes: AXWindowAttributeCache
    ) -> [WindowInfo] {
        var result: [WindowInfo] = []

        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let pid = app.processIdentifier
            guard pid != selfPID else { continue }

            for (windowID, axWindow) in axByPID[pid] ?? [:] {
                // Don't require AXStandardWindow here: on current macOS minimized
                // windows misreport their subrole as AXDialog (the same quirk
                // hidden apps have), so that check would wrongly drop every
                // minimized window. AXMinimized is a sufficient signal on its own —
                // only real windows minimize to the Dock.
                guard !existingIDs.contains(windowID) else { continue }
                let windowAttributes = attributes.attributes(of: axWindow, id: windowID)
                guard windowAttributes.isMinimized else { continue }

                result.append(WindowInfo(
                    id: windowID,
                    pid: pid,
                    ownerName: app.localizedName ?? "",
                    title: windowAttributes.title ?? "",
                    bounds: .zero,
                    isHidden: app.isHidden,
                    isMinimized: true
                ))
            }
        }
        return result
    }

    private func copyWindows(options: CGWindowListOption) -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: AnyObject]] else {
            return []
        }

        var result: [WindowInfo] = []
        for entry in list {
            guard
                let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != selfPID,
                let ownerName = entry[kCGWindowOwnerName as String] as? String,
                let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                let boundsDict = entry[kCGWindowBounds as String] as? [String: CGFloat]
            else { continue }

            let bounds = CGRect(
                x: boundsDict["X"] ?? 0,
                y: boundsDict["Y"] ?? 0,
                width: boundsDict["Width"] ?? 0,
                height: boundsDict["Height"] ?? 0
            )

            // Filter out menu-bar extras, tooltips, and other tiny helper windows.
            guard bounds.width > 60, bounds.height > 60 else { continue }
            guard ownerName != "Dock", ownerName != "Window Server" else { continue }

            let title = (entry[kCGWindowName as String] as? String) ?? ""
            result.append(WindowInfo(id: windowID, pid: pid, ownerName: ownerName, title: title, bounds: bounds))
        }
        return result
    }

    /// Filters the CG window list down to real, user-facing windows and fills in
    /// missing titles, both using the app's Accessibility windows.
    ///
    /// Apps like Mail expose extra layer-0 helper/panel windows that pass the
    /// size filter; we drop any window that doesn't match a standard window
    /// (`AXStandardWindow`) in the app's AX tree. If an app exposes no AX windows
    /// at all (can't verify), its windows are kept as-is. `axByPID` is the
    /// shared per-pid AX window map `listWindows()` already built.
    private func standardWindows(
        _ windows: [WindowInfo],
        axByPID: [pid_t: [CGWindowID: AXUIElement]],
        attributes: AXWindowAttributeCache
    ) -> [WindowInfo] {
        return windows.compactMap { window -> WindowInfo? in
            let axWindows = axByPID[window.pid] ?? [:]

            // Can't verify without AX windows — keep the CG window untouched.
            guard !axWindows.isEmpty else { return window }

            // Map each CG window to its *exact* AX window (frames can be
            // identical, e.g. two maximized Safari windows, so we can't match by
            // frame). Windows with no AX element are helper/panel surfaces.
            guard let axWindow = axWindows[window.id] else { return nil }

            let windowAttributes = attributes.attributes(of: axWindow, id: window.id)
            let subrole = windowAttributes.subrole
            let axTitle = windowAttributes.title ?? ""
            let effectiveTitle = window.title.isEmpty ? axTitle : window.title

            if window.isHidden {
                // Hidden apps (⌘H) misreport subroles (real windows come back as
                // AXDialog), so don't require AXStandardWindow. But still drop
                // obvious non-windows: AXUnknown surfaces and untitled helper
                // windows (e.g. the transparent/shadow windows Electron/Tauri
                // apps like cmux expose), which would otherwise appear as extra,
                // blank rows.
                if subrole == "AXUnknown" { return nil }
                if subrole != (kAXStandardWindowSubrole as String), effectiveTitle.isEmpty {
                    return nil
                }
            } else if let subrole, subrole != (kAXStandardWindowSubrole as String) {
                // Visible app: require a standard window to drop helper/panels
                // (but with no subrole info at all, don't over-filter).
                return nil
            }

            guard window.title.isEmpty, !axTitle.isEmpty else { return window }
            let title = axTitle

            return WindowInfo(
                id: window.id,
                pid: window.pid,
                ownerName: window.ownerName,
                title: title,
                bounds: window.bounds,
                isHidden: window.isHidden
            )
        }
    }

    /// Builds a precise `CGWindowID -> AXUIElement` map for an app's windows via
    /// the private `_AXUIElementGetWindow`, which returns the CoreGraphics window
    /// id backing an AX element. This is the only reliable way to pair a CG
    /// window with its AX window when frames are ambiguous.
    ///
    /// `timeout` (seconds) caps how long each Accessibility call to this app
    /// (and to the window elements returned) may block; nil keeps the system
    /// default, which is several seconds.
    private func axWindowsByID(for pid: pid_t, timeout: Float? = nil) -> [CGWindowID: AXUIElement] {
        let appElement = AXUIElementCreateApplication(pid)
        if let timeout { AXUIElementSetMessagingTimeout(appElement, timeout) }
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement]
        else { return [:] }

        var map: [CGWindowID: AXUIElement] = [:]
        for axWindow in axWindows {
            var windowID: CGWindowID = 0
            if _AXUIElementGetWindow(axWindow, &windowID) == .success, windowID != 0 {
                if let timeout { AXUIElementSetMessagingTimeout(axWindow, timeout) }
                map[windowID] = axWindow
            }
        }
        return map
    }

    /// Longest any one Accessibility call may block while building the
    /// switcher's window list (seconds). Every ⌘Tab queries every running app
    /// synchronously before the HUD can appear, so with the system default
    /// (several seconds per call) one busy or hung app stalled the whole
    /// switcher. A timed-out app degrades gracefully: its CoreGraphics windows
    /// are kept unverified (see `standardWindows`), it just can't contribute
    /// minimized windows or AX-only titles this time. Raising and minimizing
    /// a window keep the default, so a slow app can still be switched to.
    static let listingAXTimeout: Float = 0.5


    func icon(for pid: pid_t) -> NSImage? {
        #if TABBY_BENCH
        if benchWindowSource != nil { return nil }
        #endif
        return NSRunningApplication(processIdentifier: pid)?.icon
    }

    /// Hides the app owning the given pid (equivalent to the app receiving ⌘H).
    func hide(pid: pid_t) {
        NSRunningApplication(processIdentifier: pid)?.hide()
    }

    /// Requests a graceful quit of the app owning the given pid (⌘Q). The app
    /// may prompt (e.g. for unsaved changes) before actually terminating.
    func quit(pid: pid_t) {
        NSRunningApplication(processIdentifier: pid)?.terminate()
    }

    /// Minimizes a single window (⌘M) by setting its Accessibility minimized
    /// attribute, located by its exact CoreGraphics window id.
    func minimize(_ window: WindowInfo) {
        guard let axWindow = axWindowsByID(for: window.pid)[window.id] else { return }
        AXUIElementSetAttributeValue(axWindow, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
    }

    /// Reads the notification badge labels (e.g. "3", "99+") that the Dock
    /// displays on app icons. There's no public API to read another app's badge
    /// directly, so we walk the Dock's Accessibility tree and read each app
    /// tile's `AXStatusLabel`. Returns a map of Dock item (app) name to badge.
    func notificationBadges() -> [String: String] {
        #if TABBY_BENCH
        if let source = benchWindowSource {
            if source.badgeDelay > 0 { Thread.sleep(forTimeInterval: source.badgeDelay) }
            return [:]
        }
        #endif
        guard let dockPID = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.apple.dock")
            .first?.processIdentifier
        else { return [:] }

        let dock = AXUIElementCreateApplication(dockPID)
        guard let dockChildren = axChildren(of: dock) else { return [:] }

        var badges: [String: String] = [:]
        for list in dockChildren where axString(list, kAXRoleAttribute as String) == (kAXListRole as String) {
            for item in axChildren(of: list) ?? [] {
                guard
                    let name = axString(item, kAXTitleAttribute as String),
                    let badge = axString(item, "AXStatusLabel"),
                    Self.isBadgeCount(badge)
                else { continue }
                badges[name] = badge
            }
        }
        return badges
    }

    /// Whether a Dock tile's status label is an actual notification count
    /// ("3", "99+") rather than other text a tile can transiently expose (e.g. a
    /// date), which we don't want to render as a badge. Pure and internal so it
    /// can be unit-tested.
    static func isBadgeCount(_ label: String) -> Bool {
        let digits = label.hasSuffix("+") ? label.dropLast() : Substring(label)
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }

    private func axChildren(of element: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? [AXUIElement]
    }

    private func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    /// Enumerates ScreenCaptureKit's current shareable content once, so a
    /// batch of `thumbnail(for:in:maxSize:)` calls (one per window in the
    /// switcher) can share a single enumeration instead of each repeating
    /// this relatively expensive, WindowServer-wide call on its own.
    func currentShareableContent() async -> SCShareableContent? {
        #if TABBY_BENCH
        if let source = benchWindowSource {
            try? await Task.sleep(for: source.contentDelay)
            return nil
        }
        #endif
        let state = thumbnailSignposter.beginInterval("ShareableContent")
        defer { thumbnailSignposter.endInterval("ShareableContent", state) }
        return try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    /// Captures a live snapshot of a single window for the switcher HUD via
    /// ScreenCaptureKit (the modern replacement for the deprecated
    /// `CGWindowListCreateImage`). Requires Screen Recording access and macOS 14+;
    /// returns nil (so the UI falls back to the app icon) without it or if the
    /// window can't be captured (e.g. it's minimized/off-screen). `content` is
    /// the shared enumeration from `currentShareableContent()`. `maxSize`
    /// (points) caps the capture to only as many pixels as a box that size
    /// needs — every caller shows the image no larger than some fixed box
    /// (a thumbnail tile or the preview card), so capturing at the window's
    /// full native resolution would be needless compositing and memory for
    /// pixels nothing on screen ever uses. The image's point size stays the
    /// window's own, so its aspect ratio is unaffected either way.
    func thumbnail(for window: WindowInfo, in content: SCShareableContent?, maxSize: CGSize) async -> NSImage? {
        guard #available(macOS 14.0, *) else { return nil }
        #if TABBY_BENCH
        if let source = benchWindowSource {
            do { try await Task.sleep(for: source.captureDelay) } catch { return nil }
            return source.image(window)
        }
        #endif
        guard let scWindow = content?.windows.first(where: { $0.windowID == window.id }) else {
            return nil
        }
        do {
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            // Capture at 2x the window's point size for a crisp preview on
            // Retina displays, while keeping the image a reasonable size.
            let scale = 2.0
            var captureSize = scWindow.frame.size
            if captureSize.width > 0, captureSize.height > 0 {
                // Shrink to fit the box (never enlarge), keeping the aspect ratio.
                let fit = min(maxSize.width / captureSize.width, maxSize.height / captureSize.height, 1)
                captureSize = CGSize(width: captureSize.width * fit, height: captureSize.height * fit)
            }
            config.width = max(Int(captureSize.width * scale), 1)
            config.height = max(Int(captureSize.height * scale), 1)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true

            let state = thumbnailSignposter.beginInterval("Capture", "window \(window.id)")
            defer { thumbnailSignposter.endInterval("Capture", state) }
            let cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            return NSImage(cgImage: cgImage, size: NSSize(width: scWindow.frame.width, height: scWindow.frame.height))
        } catch {
            return nil
        }
    }

    /// Activates the window's owning app and raises/focuses that specific
    /// window, found by its exact CoreGraphics window id via the AX map.
    func activate(_ window: WindowInfo) {
        let app = NSRunningApplication(processIdentifier: window.pid)
        // A hidden app (⌘H) won't show its windows on activate alone — unhide
        // first so the raised window actually becomes visible. No-op otherwise.
        app?.unhide()

        let axWindow = axWindowsByID(for: window.pid)[window.id]
        // Restore the window if it was minimized before bringing it forward.
        if let axWindow {
            AXUIElementSetAttributeValue(axWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        let strategy = RaiseStrategy.current
        let strayBefore = Self.strayWindowsInFront(of: window.pid, target: window.id)
        let wasActive = app?.isActive ?? false

        // Public activation is app-wide and tends to pull every one of the
        // app's windows above other apps. SkyLight can front the process with
        // only this window on top, so prefer it when it's available.
        let front = SkyLight.bringToFront(pid: window.pid, windowID: window.id)
        if front.fronted {
            var raise = RaiseReport(strategy: strategy, wasActive: wasActive, strayBefore: strayBefore, keyEvents: front.keyEvents)
            switch strategy {
            case .immediate:
                if let axWindow { raise.raiseError = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString) }
                raise.log(after: window)
            case .afterActive:
                Self.raiseWhenActive(axWindow, app: app, report: raise, window: window)
            case .none:
                raise.log(after: window)
            }
            return
        }

        Self.raiseLog.log("raise: SkyLight unavailable, public activation")
        guard let axWindow else { return }
        AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(axWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axWindow, kAXFocusedAttribute as CFString, kCFBooleanTrue)

        app?.activate()
    }

    // MARK: - Raise diagnostics

    /// How `activate(_:)` raises the chosen window after SkyLight fronts its
    /// app. Diagnostics only, not shown in Settings (`defaults write
    /// <bundle> debugRaiseStrategy <name>`, see `scripts/raise-check.sh`).
    enum RaiseStrategy: String {
        /// Accessibility-raise the window right away (the behavior since 1.0).
        case immediate
        /// Wait (up to `activationWait`) until the app reports itself active,
        /// then raise. An app that's asked to raise a window while still
        /// inactive may activate itself, which brings all its windows forward.
        case afterActive
        /// Don't Accessibility-raise at all; rely on SkyLight alone.
        case none

        static var current: RaiseStrategy {
            UserDefaults.standard.string(forKey: SettingsKey.debugRaiseStrategy)
                .flatMap(RaiseStrategy.init(rawValue:)) ?? .immediate
        }
    }

    static let raiseLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Tabby", category: "Raise")
    /// Longest `.afterActive` waits for the app to become active.
    static let activationWait: Duration = .milliseconds(300)
    /// When the stacking is sampled after a switch: long enough for the app
    /// to finish reordering its windows.
    static let settleDelay: Duration = .milliseconds(350)

    /// What one switch did, logged (counts and status codes only, no titles)
    /// once the target app's windows have settled.
    struct RaiseReport {
        var strategy: RaiseStrategy
        var wasActive: Bool
        var strayBefore: Int
        var keyEvents: [Int32]
        var raiseError: AXError?
        var waitedMS: Int?

        func log(after window: WindowInfo) {
            let report = self
            Task { @MainActor in
                try? await Task.sleep(for: WindowManager.settleDelay)
                let after = WindowManager.strayWindowsInFront(of: window.pid, target: window.id)
                let targetFront = WindowManager.isFrontmostOfOtherApps(window.id, pid: window.pid)
                let raise = report.raiseError.map { "\($0.rawValue)" } ?? "skipped"
                let wait = report.waitedMS.map { " waited \($0)ms," } ?? ""
                WindowManager.raiseLog.log("raise: \(report.strategy.rawValue, privacy: .public),\(wait, privacy: .public) wasActive \(report.wasActive), keyEvents \(report.keyEvents, privacy: .public), axRaise \(raise, privacy: .public), target in front \(targetFront), other windows of app in front: before \(report.strayBefore) after \(after)")
            }
        }
    }

    private static func raiseWhenActive(_ axWindow: AXUIElement?, app: NSRunningApplication?, report: RaiseReport, window: WindowInfo) {
        let start = ContinuousClock.now
        Task { @MainActor in
            var report = report
            while !(app?.isActive ?? true), ContinuousClock.now - start < activationWait {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let waited = ContinuousClock.now - start
            report.waitedMS = Int(waited.components.seconds * 1000 + waited.components.attoseconds / 1_000_000_000_000_000)
            if let axWindow { report.raiseError = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString) }
            report.log(after: window)
        }
    }

    /// Layer-0 on-screen windows, front to back, as (owner pid, window id).
    private static func stackingOrder() -> [(pid: pid_t, id: CGWindowID)] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let id = info[kCGWindowNumber as String] as? CGWindowID
            else { return nil }
            return (pid, id)
        }
    }

    static func strayWindowsInFront(of pid: pid_t, target: CGWindowID) -> Int {
        strayWindowsInFront(order: stackingOrder(), pid: pid, target: target, ignoring: ProcessInfo.processInfo.processIdentifier)
    }

    static func isFrontmostOfOtherApps(_ target: CGWindowID, pid: pid_t) -> Bool {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        return stackingOrder().first { $0.pid != selfPID }?.id == target
    }

    /// How many of `pid`'s windows, other than `target`, sit above the
    /// frontmost window of any other app (ignoring `ignoring`, i.e. Tabby).
    /// After switching to `target`, anything above zero means the switch
    /// pulled more than the one window forward. Pure so it can be tested.
    static func strayWindowsInFront(order: [(pid: pid_t, id: CGWindowID)], pid: pid_t, target: CGWindowID, ignoring: pid_t) -> Int {
        var count = 0
        for entry in order where entry.pid != ignoring {
            guard entry.pid == pid else { break }
            if entry.id != target { count += 1 }
        }
        return count
    }
}

/// The Accessibility attributes `listWindows()` reads from each window.
struct AXWindowAttributes: Equatable {
    var subrole: String?
    var title: String?
    var isMinimized: Bool

    /// The attributes requested, in order, from
    /// `AXUIElementCopyMultipleAttributeValues`.
    static let names = [
        kAXSubroleAttribute as String,
        kAXTitleAttribute as String,
        kAXMinimizedAttribute as String,
    ]

    /// Parses that call's result. An attribute the window doesn't have comes
    /// back as an `AXValue` wrapping an error, which (like a failed single
    /// read) means nil / false. Pure so it can be unit-tested.
    init(values: [AnyObject]) {
        func value(_ index: Int) -> AnyObject? { index < values.count ? values[index] : nil }
        subrole = value(0) as? String
        title = value(1) as? String
        isMinimized = (value(2) as? Bool) ?? false
    }

    init(subrole: String?, title: String?, isMinimized: Bool) {
        self.subrole = subrole
        self.title = title
        self.isMinimized = isMinimized
    }
}

/// Memoizes each window's `AXWindowAttributes` for one `listWindows()` pass,
/// so each window costs at most one Accessibility round-trip, fetched only
/// for windows a pass actually inspects.
final class AXWindowAttributeCache {
    private var cache: [CGWindowID: AXWindowAttributes] = [:]

    func attributes(of element: AXUIElement, id: CGWindowID) -> AXWindowAttributes {
        if let cached = cache[id] { return cached }
        var values: CFArray?
        let fetched: AXWindowAttributes
        if AXUIElementCopyMultipleAttributeValues(
            element,
            AXWindowAttributes.names as CFArray,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        ) == .success, let array = values as? [AnyObject] {
            fetched = AXWindowAttributes(values: array)
        } else {
            fetched = AXWindowAttributes(subrole: nil, title: nil, isMinimized: false)
        }
        cache[id] = fetched
        return fetched
    }
}

/// Private SkyLight (WindowServer) calls for bringing a single window to the
/// front — the same technique AltTab uses, since no public API can activate an
/// app without also reordering its other windows. Symbols are resolved at
/// runtime so that if Apple removes or renames them, `bringToFront` returns
/// false and `activate(_:)` falls back to public activation.
enum SkyLight {
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias SetFrontProcessWithOptionsFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, UInt32) -> CGError
    private typealias PostEventRecordToFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError

    /// `_SLPSSetFrontProcessWithOptions` mode that fronts just the given
    /// window, as if the user had clicked it (as opposed to all windows, 0x100).
    private static let userGeneratedMode: UInt32 = 0x200

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static func symbol<T>(_ name: String, in handle: UnsafeMutableRawPointer?, as type: T.Type) -> T? {
        guard let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    // `GetProcessForPID` is a deprecated (but still functional) HIServices
    // call; looking it up dynamically avoids the deprecation warning. The
    // bit pattern -2 is Darwin's RTLD_DEFAULT, which Swift doesn't import.
    private static let getProcessForPID = symbol("GetProcessForPID", in: UnsafeMutableRawPointer(bitPattern: -2), as: GetProcessForPIDFn.self)
    private static let setFrontProcessWithOptions = symbol("_SLPSSetFrontProcessWithOptions", in: handle, as: SetFrontProcessWithOptionsFn.self)
    private static let postEventRecordTo = symbol("SLPSPostEventRecordTo", in: handle, as: PostEventRecordToFn.self)

    /// Whether every private symbol `bringToFront` needs resolved on this macOS.
    static var isAvailable: Bool {
        getProcessForPID != nil && setFrontProcessWithOptions != nil && postEventRecordTo != nil
    }

    /// The outcome of `bringToFront`: whether the process was fronted, and
    /// the status of each key-window event record posted (0 is success).
    struct FrontResult {
        var fronted: Bool
        var keyEvents: [Int32] = []
    }

    /// Makes `pid` the frontmost process with only `windowID` brought forward,
    /// then makes that window key. `fronted` is false if the private symbols
    /// are unavailable or the process can't be found.
    static func bringToFront(pid: pid_t, windowID: CGWindowID) -> FrontResult {
        guard let getProcessForPID, let setFrontProcessWithOptions, let postEventRecordTo else { return FrontResult(fronted: false) }

        var psn = ProcessSerialNumber()
        guard getProcessForPID(pid, &psn) == noErr else { return FrontResult(fronted: false) }
        guard setFrontProcessWithOptions(&psn, windowID, userGeneratedMode) == .success else { return FrontResult(fronted: false) }

        // Make the window key by posting the two synthetic WindowServer event
        // records (0x01, then 0x02) that a click on the window would produce.
        var result = FrontResult(fronted: true)
        for kind: UInt8 in [0x01, 0x02] {
            var bytes = keyWindowEventRecord(kind: kind, windowID: windowID)
            result.keyEvents.append(postEventRecordTo(&psn, &bytes).rawValue)
        }
        return result
    }

    /// Builds one of the event records `bringToFront` posts to make a window
    /// key. The 0xF8-byte layout is undocumented and mirrors AltTab's.
    static func keyWindowEventRecord(kind: UInt8, windowID: CGWindowID) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0xF8)
        bytes[0x04] = 0xF8
        bytes[0x08] = kind
        bytes[0x3A] = 0x10
        for offset in 0x20..<0x30 { bytes[offset] = 0xFF }
        withUnsafeBytes(of: windowID.littleEndian) { idBytes in
            for (index, byte) in idBytes.enumerated() { bytes[0x3C + index] = byte }
        }
        return bytes
    }
}

/// Returns the CoreGraphics window id backing an Accessibility element. This is
/// a private, undocumented AppKit symbol (the same one AltTab and similar window
/// switchers rely on) — there is no public API that maps an `AXUIElement` to a
/// `CGWindowID`. Only used to pair windows we already enumerate; if Apple ever
/// removes it, `axWindowsByID(for:)` simply returns an empty map and windows
/// fall back to their unfiltered CoreGraphics info.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ identifier: UnsafeMutablePointer<CGWindowID>) -> AXError

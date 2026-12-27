import AppKit
import Combine
import OSLog
import ScreenCaptureKit
import SwiftUI

/// Owns the whole Cmd+Tab replacement flow: listens for the hotkey via
/// EventTapManager, snapshots the window list via WindowManager, and drives
/// the SwitcherPanel/SwitcherView HUD while Cmd is held down.
@MainActor
final class SwitcherController: ObservableObject {
    @Published private(set) var windows: [WindowInfo] = []
    @Published private(set) var selectedIndex: Int = 0
    @Published private(set) var thumbnails: [CGWindowID: NSImage] = [:]
    @Published private(set) var icons: [pid_t: NSImage] = [:]
    /// Notification badge labels (e.g. "3") keyed by app pid, read from the Dock.
    @Published private(set) var badges: [pid_t: String] = [:]

    /// Called when the user presses ⌘, while the HUD is up, so the owner
    /// (AppDelegate) can open the Settings window.
    var onOpenSettings: (() -> Void)?
    /// Window whose large preview is shown after the user dwells on it. Nil until
    /// the dwell delay elapses without the selection changing.
    @Published private(set) var previewWindowID: CGWindowID?
    /// Size and placement of the floating preview card, or nil while it's hidden.
    @Published private(set) var previewCard: PreviewCardLayout?

    /// Whether the filter field is showing (toggled on by Cmd+F).
    @Published private(set) var filterActive = false
    /// The current filter query typed by the user.
    @Published private(set) var filterText = ""
    /// The caret's position in `filterText`, as a character offset (0 is
    /// before the first character, `filterText.count` is after the last).
    @Published private(set) var filterCursor = 0

    /// Whether the next `selectedIndex` change should scroll the selected row
    /// into view. Suppressed for pointer hover so a long list doesn't scroll out
    /// from under the cursor (which would cascade into another hover); keyboard
    /// navigation re-enables it. Not `@Published`: the view only reads it inside
    /// its `selectedIndex` change handler, so it must not trigger its own update.
    private(set) var autoScrollOnSelect = true

    /// The full, unfiltered window list captured at activation. `windows` holds
    /// the currently displayed (possibly filtered) subset. Exposed so the view
    /// can size the list to the full set, keeping the HUD's width fixed while
    /// filtering narrows the visible rows.
    @Published private(set) var allWindows: [WindowInfo] = []

    /// Visible frame of the display the HUD is shown on, so the view caps its
    /// height and name column to that display rather than `NSScreen.main` (the
    /// key window's screen, which may be a different, larger display). Set
    /// before each layout pass in `centerOnActiveScreen(_:)`; nil until the HUD
    /// first appears.
    @Published private(set) var screenFrame: CGRect?

    /// Last successful window snapshot per window id, kept across Cmd+Tab
    /// invocations. Lets hidden/minimized windows — which can't be captured live —
    /// show their most recent on-screen image instead of just an icon. Pruned to
    /// the current window list on each activation to bound memory.
    private var thumbnailCache: [CGWindowID: NSImage] = [:]

    private let eventTap = EventTapManager()
    private let windowManager = WindowManager()
    private var panel: SwitcherPanel?
    /// Separate panel holding the preview card beside the HUD, so showing a
    /// preview never resizes or moves the switcher itself.
    private var previewPanel: SwitcherPanel?
    /// The selected row's frame within the HUD (top-left origin), reported by
    /// the view so the preview card can point at it.
    private var selectedRowFrame: CGRect?
    private var thumbnailTask: Task<Void, Never>?
    /// ScreenCaptureKit enumeration started as soon as Cmd+Tab activates, so
    /// it runs during the activation delay instead of after the HUD appears.
    /// Consumed (and cleared) by `loadThumbnails()`; dropped unused on a quick
    /// switch that never shows the HUD.
    private var shareableContentTask: Task<SCShareableContent?, Never>?

    /// Pending timer that reveals the HUD if Cmd is still held after the delay.
    private var presentationTask: Task<Void, Never>?
    /// Whether the HUD is currently on screen (vs. an in-flight quick switch).
    private var isPanelPresented = false

    /// Whether the HUD's views are built at all. Off while idle and during a
    /// session's first half of the activation delay, so neither a quick switch
    /// (released before the HUD appears) nor snapshot deliveries landing after
    /// a session ends lay out an off-screen list or grid; turned on halfway
    /// through the delay (so a held ⌘Tab still opens already laid out) or when
    /// the HUD is presented, whichever comes first.
    @Published private(set) var isHUDContentLoaded = false
    /// Pending timer that builds the HUD's views halfway through the delay.
    private var prewarmTask: Task<Void, Never>?

    /// Mouse-down monitors installed while the HUD is on screen, so clicking
    /// anywhere outside it (another app's window, or one of our own) dismisses
    /// the switcher. Removed when the presentation ends.
    private var clickMonitors: [Any] = []

    /// How long the first Cmd+Tab waits before showing the HUD, from Settings.
    /// Releasing Cmd within this window just switches to the next window — like
    /// the system switcher — while holding Cmd past it reveals the full list.
    private var activationDelay: TimeInterval {
        UserDefaults.standard.object(forKey: SettingsKey.activationDelay) as? Double ?? SettingsKey.defaultActivationDelay
    }

    /// The event tap's session this switch belongs to, so ending it can't
    /// reset a newer session the tap (on its own thread) has already begun.
    private var tapGeneration: Int?

    /// Fires the dwell preview if the selection is held long enough.
    private var dwellTask: Task<Void, Never>?

    /// Timing milestones of the current session (see `SwitchTimeline`),
    /// logged under the "Performance" category. Nil while idle.
    private var timeline: SwitchTimeline?
    /// When the current session's ⌘Tab was handled; timeline offsets are
    /// measured from here.
    private var activatedAt = ContinuousClock.now
    /// Bumped on every activation so a thumbnail refresh from an earlier
    /// session can't record milestones into a later session's timeline.
    private var sessionID = 0
    /// Whether the running thumbnail refresh was started at activation,
    /// before the HUD was shown (Thumbnails style), so a quick switch that
    /// never shows the HUD can cancel it instead of capturing for nothing.
    private var thumbnailRefreshIsSpeculative = false
    /// Watches the HUD panel's occlusion state to record when it is
    /// actually on screen, not just ordered front.
    private var occlusionObserver: NSObjectProtocol?

    /// Decides whether a hover callback reflects a real pointer move. Seeded
    /// when the HUD appears so a panel that opens (or reflows) under a resting
    /// cursor can't hijack the selection.
    private var pointerGate = PointerGate()

    /// Whether the window preview is enabled (Settings → Window preview).
    private var previewEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKey.showWindowPreview) as? Bool ?? SettingsKey.defaultShowWindowPreview
    }

    /// How long the user must dwell on a selection (Cmd held, no movement)
    /// before its preview appears, from Settings.
    private var previewDwell: TimeInterval {
        UserDefaults.standard.object(forKey: SettingsKey.previewDwell) as? Double ?? SettingsKey.defaultPreviewDwell
    }

    /// The Preview "Size" setting's scale for the snapshot's maximum box.
    private var previewScale: Double {
        UserDefaults.standard.object(forKey: SettingsKey.previewScale) as? Double ?? SettingsKey.defaultPreviewScale
    }

    /// Which display the HUD appears on (Settings → Switcher → Show on).
    private var switcherDisplay: SwitcherDisplay {
        UserDefaults.standard.string(forKey: SettingsKey.switcherDisplay).flatMap(SwitcherDisplay.init(rawValue:)) ?? .active
    }

    /// How the HUD lays out the windows (Settings → Appearance → Style). The
    /// thumbnails strip already shows every window's snapshot, so the floating
    /// preview card is only used with the list.
    private var switcherStyle: SwitcherStyle {
        UserDefaults.standard.string(forKey: SettingsKey.switcherStyle).flatMap(SwitcherStyle.init(rawValue:)) ?? .list
    }

    /// The Appearance "Size" scale, used to size thumbnail captures to the tiles.
    private var uiScale: Double {
        UserDefaults.standard.object(forKey: SettingsKey.uiScale) as? Double ?? SettingsKey.defaultScale
    }

    /// Diagnostics (hidden defaults; see `SettingsKey.debugCaptureOnPresent`).
    private var captureOnPresentOnly: Bool {
        UserDefaults.standard.bool(forKey: SettingsKey.debugCaptureOnPresent)
    }

    /// Captures kept in flight at once (hidden default, clamped to 1...16).
    private var captureConcurrency: Int {
        let value = UserDefaults.standard.integer(forKey: SettingsKey.debugCaptureConcurrency)
        return value > 0 ? min(value, 16) : SettingsKey.defaultCaptureConcurrency
    }

    /// Whether to tick the trackpad as the selection moves (Settings → Feedback).
    private var hapticFeedbackEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKey.hapticFeedback) as? Bool ?? SettingsKey.defaultHapticFeedback
    }

    /// Whether to show Dock notification badges on icons (Settings → Appearance).
    private var showBadgesEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKey.showBadges) as? Bool ?? true
    }

    func start() {
        eventTap.onActivate = { [weak self] generation in
            self?.tapGeneration = generation
            self?.activate()
        }
        eventTap.onAdvance = { [weak self] reverse in self?.advance(reverse: reverse) }
        eventTap.onCommandReleased = { [weak self] in self?.commit() }
        eventTap.onSelect = { [weak self] in self?.commit() }
        eventTap.onEscape = { [weak self] in self?.cancel() }
        eventTap.onHideSelected = { [weak self] in self?.hideSelected() }
        eventTap.onQuitSelected = { [weak self] in self?.quitSelected() }
        eventTap.onMinimizeSelected = { [weak self] in self?.minimizeSelected() }
        eventTap.onTogglePreview = { [weak self] in self?.togglePreview() }
        eventTap.onOpenSettings = { [weak self] in self?.openSettings() }
        eventTap.onFilterActivate = { [weak self] in self?.activateFilter() }
        eventTap.onFilterInput = { [weak self] text in self?.insertFilterText(text) }
        eventTap.onFilterBackspace = { [weak self] in self?.deleteFilterCharacter() }
        eventTap.onFilterMoveCursor = { [weak self] forward in self?.moveFilterCursor(forward: forward) }
        eventTap.start()
    }

    func stop() {
        eventTap.stop()
    }

    private func activate() {
        // Kick off the thumbnail enumeration before anything else so it
        // overlaps both the AX work in `listWindows()` and the activation
        // delay, and captures can start the moment the HUD appears.
        let manager = windowManager
        shareableContentTask = Task.detached(priority: .userInitiated) {
            await manager.currentShareableContent()
        }

        // Reading the Dock's badge labels is synchronous Accessibility IPC to
        // the Dock; run it off the main thread, alongside the window listing,
        // instead of inline before the HUD can be prepared. Skipped entirely
        // when badges aren't shown.
        let badgeTask: Task<[String: String], Never>? = showBadgesEnabled
            ? Task.detached(priority: .userInitiated) { manager.notificationBadges() }
            : nil

        let start = ContinuousClock.now
        let activateInterval = thumbnailSignposter.beginInterval("Activate")
        defer { thumbnailSignposter.endInterval("Activate", activateInterval) }
        let list = windowManager.listWindows()
        let listedAt = ContinuousClock.now
        guard list.count > 1 else { return }

        sessionID &+= 1
        activatedAt = start
        timeline = SwitchTimeline(style: switcherStyle.rawValue, windowCount: list.count)
        if switcherStyle == .thumbnails {
            timeline?.note = "\(captureOnPresentOnly ? "capture on present" : "capture at activation"), \(captureConcurrency) concurrent"
        }
        timeline?.record(.listed, at: listedAt - start)

        allWindows = list
        filterActive = false
        filterText = ""
        filterCursor = 0
        windows = list
        icons = Dictionary(uniqueKeysWithValues: Set(list.map(\.pid)).compactMap { pid in
            windowManager.icon(for: pid).map { (pid, $0) }
        })
        // Filled in once the Dock walk started above finishes — normally well
        // within the activation delay.
        badges = [:]
        if let badgeTask {
            let session = sessionID
            Task { [weak self] in
                let badgesByName = await badgeTask.value
                guard let self, session == self.sessionID else { return }
                self.badges = self.badgesByPID(for: list, badgesByName: badgesByName)
                self.markTimeline(.badges)
            }
        }

        // Drop cache entries for windows that no longer exist, then seed the
        // visible thumbnails from the cache so hidden/minimized windows show
        // their last snapshot right away. Live captures refresh these below.
        let ids = Set(list.map(\.id))
        thumbnailCache = thumbnailCache.filter { ids.contains($0.key) }
        thumbnails = thumbnailCache

        selectedIndex = 1 // land on the next-most-recent window, like the system switcher
        markTimeline(.snapshot)

        // The thumbnails grid shows every window's snapshot the moment it
        // appears, so start capturing now, during the activation delay,
        // instead of only once the HUD is up. A quick switch that never shows
        // the HUD cancels this (see `endPresentation()`). The list only ever
        // shows one snapshot, after a dwell, so it keeps capturing on present.
        if switcherStyle == .thumbnails, !captureOnPresentOnly {
            loadThumbnails()
            thumbnailRefreshIsSpeculative = true
        }

        // Don't show the HUD yet: a quick Cmd+Tab (Cmd released before the
        // delay) should just switch to the next window. Only reveal the list if
        // Cmd is still held once the timer fires.
        schedulePresentation()
        schedulePrewarm()
    }

    /// Builds the hidden HUD's views halfway through the activation delay, so
    /// they're laid out by the time it appears, without paying for it on a
    /// quick switch that's released before then.
    private func schedulePrewarm() {
        prewarmTask?.cancel()
        prewarmTask = Task { [weak self, delay = activationDelay] in
            try? await Task.sleep(for: .seconds(delay / 2))
            guard !Task.isCancelled else { return }
            self?.loadHUDContent()
        }
    }

    private func loadHUDContent() {
        guard !isHUDContentLoaded else { return }
        isHUDContentLoaded = true
    }

    /// Opens the switcher from outside the Cmd+Tab hotkey flow (the menu bar's
    /// "Open Tabby"). Takes the same window snapshot as a Cmd+Tab, then reveals
    /// the HUD immediately — no activation delay — and latches the event-tap
    /// session so arrow keys navigate and Return/Esc or a click dismiss, since
    /// there's no held Cmd to release. No-op when there aren't at least two
    /// windows to switch between.
    func openFromMenu() {
        activate()
        guard !windows.isEmpty else { return }
        presentPanel()
        tapGeneration = eventTap.beginLatchedSession()
    }

    /// ⌘, while switching: dismiss the HUD and hand off to the owner to open
    /// Settings. Cancelling first tears down the session cleanly so the next
    /// Cmd+Tab starts fresh.
    private func openSettings() {
        cancel()
        onOpenSettings?()
    }

    /// Starts the delay after which the HUD appears if the user keeps holding
    /// Cmd. Cancelled if Cmd is released (quick switch) or the switch ends.
    private func schedulePresentation() {
        presentationTask?.cancel()
        presentationTask = Task { [weak self, delay = activationDelay] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.presentPanel()
        }
    }

    /// Reveals the HUD now, cancelling the pending delay. No-op if already shown
    /// or if the switch was cancelled/committed in the meantime.
    private func presentPanel() {
        presentationTask?.cancel()
        presentationTask = nil
        guard !isPanelPresented, !windows.isEmpty else { return }
        isPanelPresented = true
        prewarmTask?.cancel()
        prewarmTask = nil
        loadHUDContent()
        // Remember where the pointer is resting as the HUD opens, so the row it
        // happens to land under doesn't become the selection.
        pointerGate.seed(at: NSEvent.mouseLocation)
        markTimeline(.presented)
        let presentInterval = thumbnailSignposter.beginInterval("Present")
        showPanel()
        thumbnailSignposter.endInterval("Present", presentInterval)
        markTimeline(.shown)
        if timeline?.filledAtShown == nil {
            timeline?.filledAtShown = windows.filter { thumbnails[$0.id] != nil }.count
        }
        installClickMonitors()
        // Always capture snapshots so the "P" preview hotkey works even when the
        // automatic dwell preview is turned off. A refresh already started at
        // activation (Thumbnails style) is kept rather than restarted.
        if thumbnailRefreshIsSpeculative {
            thumbnailRefreshIsSpeculative = false
        } else {
            loadThumbnails()
        }
        // Start the dwell timer for the initial selection so simply holding Cmd
        // on the default window eventually reveals its preview.
        scheduleDwellPreview()
    }

    /// (Re)starts the dwell timer for the current selection, hiding any preview
    /// that was showing. If the same selection is held for `previewDwell` seconds
    /// (Cmd still down), the selected window's large preview appears.
    private func scheduleDwellPreview() {
        dwellTask?.cancel()
        if previewWindowID != nil {
            previewWindowID = nil
            updatePreviewCard()
        }
        guard isPanelPresented, previewEnabled, switcherStyle == .list else { return }
        dwellTask = Task { [weak self, dwell = previewDwell] in
            try? await Task.sleep(for: .seconds(dwell))
            guard !Task.isCancelled else { return }
            self?.showDwellPreview()
        }
    }

    private func showDwellPreview() {
        guard isPanelPresented, windows.indices.contains(selectedIndex) else { return }
        previewWindowID = windows[selectedIndex].id
        updatePreviewCard()
    }

    /// Pressing "P" while switching shows the preview immediately (skipping the
    /// dwell) or hides it if already showing. Works regardless of the automatic
    /// preview setting — that setting only governs the dwell, not this hotkey.
    private func togglePreview() {
        guard isPanelPresented, switcherStyle == .list else { return }
        dwellTask?.cancel()
        if previewWindowID != nil {
            previewWindowID = nil
            updatePreviewCard()
        } else {
            showDwellPreview()
        }
    }

    /// The view reports the selected row's frame whenever it changes (a new
    /// selection, or the list scrolling), so a showing card keeps pointing at it.
    func selectedRowFrameChanged(_ frame: CGRect?) {
        selectedRowFrame = frame
        if previewWindowID != nil { updatePreviewCard() }
    }

    /// Clicking the preview card switches to the window it shows.
    func choosePreviewed() {
        guard let id = previewWindowID, let index = windows.firstIndex(where: { $0.id == id }) else { return }
        choose(index: index)
    }

    /// Shows, moves, or hides the preview card to match `previewWindowID`. The
    /// card waits for the window's snapshot, then sits beside the HUD pointing
    /// at the selected row; the HUD itself is never touched.
    private func updatePreviewCard() {
        guard
            let id = previewWindowID,
            let image = thumbnails[id],
            windows.contains(where: { $0.id == id }),
            let panel, panel.isVisible,
            let visible = (panel.screen ?? NSScreen.main)?.visibleFrame
        else {
            hidePreviewCard()
            return
        }

        // Row frames are top-left based within the HUD; screen space is
        // bottom-left based.
        let hud = panel.frame
        let anchorY = selectedRowFrame.map { hud.maxY - $0.midY } ?? hud.midY
        let layout = previewCardLayout(
            imageSize: image.size,
            maxImageSize: switcherPreviewSize(scale: previewScale, screenSize: visible.size),
            hudFrame: hud,
            anchorY: anchorY,
            visibleFrame: visible
        )
        guard layout != previewCard || previewPanel?.isVisible != true else { return }
        previewCard = layout

        let card = previewPanel ?? makePreviewPanel()
        previewPanel = card
        let isAppearing = !card.isVisible
        card.contentViewController?.view.layoutSubtreeIfNeeded()
        card.setFrame(layout.frame, display: true)
        if isAppearing {
            // Fade in rather than pop, so it reads as a peek at the window.
            card.alphaValue = 0
            card.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                card.animator().alphaValue = 1
            }
        }
        // Re-derive the shadow from the notched outline once SwiftUI has drawn it.
        Task { @MainActor in card.invalidateShadow() }
    }

    private func hidePreviewCard() {
        previewPanel?.orderOut(nil)
        previewCard = nil
    }

    private func makePreviewPanel() -> SwitcherPanel {
        let panel = SwitcherPanel()
        let hosting = NSHostingController(rootView: PreviewCardView(controller: self))
        // The card is sized from `previewCard`; don't let the hosting controller
        // resize the panel on its own.
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        return panel
    }

    // MARK: - Filter

    /// Cmd+F: reveal the HUD immediately (skipping the activation delay) and turn
    /// on the filter. Any dwell preview is dismissed so the list is unobstructed
    /// while typing.
    private func activateFilter() {
        presentPanel()
        guard !filterActive else { return }
        dwellTask?.cancel()
        if previewWindowID != nil {
            previewWindowID = nil
            updatePreviewCard()
        }
        filterActive = true
        resizePanelKeepingLeftEdge()
    }

    /// Clicking the filter bar: start filtering exactly as Cmd+F does, so the
    /// event tap routes typed keys into the query.
    func beginFilterFromClick() {
        eventTap.beginFiltering()
        activateFilter()
    }

    /// Inserts typed text into the filter query at the caret, advances the
    /// caret past it, and re-applies the filter.
    private func insertFilterText(_ text: String) {
        guard filterActive else { return }
        let index = filterText.index(filterText.startIndex, offsetBy: filterCursor)
        filterText.insert(contentsOf: text, at: index)
        filterCursor += text.count
        applyFilter()
    }

    /// Removes the character before the caret (Delete/Backspace). No-op with
    /// the caret at the start of the query.
    private func deleteFilterCharacter() {
        guard filterActive, filterCursor > 0 else { return }
        let index = filterText.index(filterText.startIndex, offsetBy: filterCursor - 1)
        filterText.remove(at: index)
        filterCursor -= 1
        applyFilter()
    }

    /// Moves the caret one character left or right, stopping at either end.
    /// Only the caret changes, so the list isn't re-filtered.
    private func moveFilterCursor(forward: Bool) {
        guard filterActive else { return }
        filterCursor = min(max(filterCursor + (forward ? 1 : -1), 0), filterText.count)
    }

    /// Empties the filter query (the filter bar's clear button) and restores the
    /// full list. The filter stays active so the user can keep typing.
    func clearFilter() {
        guard !filterText.isEmpty else { return }
        filterText = ""
        filterCursor = 0
        applyFilter()
    }

    /// Recomputes the displayed list from the full snapshot and the current
    /// query, keeping the selection on the first match, then re-fits the panel.
    private func applyFilter() {
        windows = Self.filter(allWindows, query: filterText)
        autoScrollOnSelect = true
        selectedIndex = 0
        resizePanelKeepingLeftEdge()
    }

    /// Filters `windows` to those whose app name or window title contains
    /// `query` (case- and diacritic-insensitive). An empty query matches all.
    /// Pure and nonisolated so it can be unit-tested off the main actor.
    nonisolated static func filter(_ windows: [WindowInfo], query: String) -> [WindowInfo] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return windows }
        return windows.filter { window in
            window.ownerName.localizedCaseInsensitiveContains(trimmed) ||
            window.title.localizedCaseInsensitiveContains(trimmed)
        }
    }

    /// Maps the Dock's badge labels (keyed by app name) onto the pids present
    /// in the window list, using each running app's localized name.
    private func badgesByPID(for windows: [WindowInfo], badgesByName: [String: String]) -> [pid_t: String] {
        guard !badgesByName.isEmpty else { return [:] }

        return Dictionary(uniqueKeysWithValues: Set(windows.map(\.pid)).compactMap { pid -> (pid_t, String)? in
            guard
                let name = NSRunningApplication(processIdentifier: pid)?.localizedName,
                let badge = badgesByName[name]
            else { return nil }
            return (pid, badge)
        })
    }

    // MARK: - Mouse

    /// Moves the selection to the row the pointer is hovering over, restarting
    /// the dwell timer just like a keyboard move. Ignored until the HUD is on
    /// screen so stray pointer motion can't hijack an in-flight quick switch,
    /// and until the pointer has genuinely moved: the row that merely happens to
    /// sit under a resting cursor must not steal the keyboard's selection.
    func hover(index: Int) {
        guard isPanelPresented, windows.indices.contains(index) else { return }
        // Checked before the index comparison so the gate keeps following the
        // pointer even while it moves within the already-selected row.
        guard pointerGate.consume(NSEvent.mouseLocation) else { return }
        guard index != selectedIndex else { return }
        // Don't auto-scroll toward the cursor — that would move the row and
        // trigger another hover in a loop.
        autoScrollOnSelect = false
        selectedIndex = index
        performHaptic()
        scheduleDwellPreview()
    }

    /// Clicking a row commits to that window immediately — the mouse equivalent
    /// of releasing Cmd on the highlighted row.
    func choose(index: Int) {
        guard windows.indices.contains(index) else { return }
        selectedIndex = index
        commit()
    }

    private func advance(reverse: Bool) {
        guard !windows.isEmpty else { return }
        // A second Tab (or arrow key) means the user wants to browse: reveal the
        // HUD immediately rather than waiting out the delay.
        presentPanel()
        autoScrollOnSelect = true
        selectedIndex = Self.nextIndex(from: selectedIndex, reverse: reverse, count: windows.count)
        performHaptic()
        // Moving the selection restarts the dwell timer and hides any preview.
        scheduleDwellPreview()
    }

    /// Ticks the trackpad as the selection steps to another window, giving each
    /// move a physical detent. `.levelChange` is the pattern macOS uses for
    /// discrete value stepping. A no-op without a Force Touch trackpad, or when
    /// the user has turned it off in Settings.
    private func performHaptic() {
        guard hapticFeedbackEnabled else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    /// Computes the next selection index, wrapping around at both ends. Pure and
    /// nonisolated so it can be unit-tested without the main actor.
    nonisolated static func nextIndex(from index: Int, reverse: Bool, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return (index + (reverse ? -1 : 1) + count) % count
    }

    /// ⌘H while switching: hide the selected window's app and gray out all of
    /// its rows in place (the app stays in the list).
    private func hideSelected() {
        guard windows.indices.contains(selectedIndex) else { return }
        presentPanel()
        let pid = windows[selectedIndex].pid
        windowManager.hide(pid: pid)
        windows = Self.markingHidden(pid: pid, in: windows)
    }

    /// ⌘Q while switching: quit the selected window's app and drop all of its
    /// windows from the list, keeping the selection valid.
    private func quitSelected() {
        guard windows.indices.contains(selectedIndex) else { return }
        presentPanel()
        let pid = windows[selectedIndex].pid
        windowManager.quit(pid: pid)

        let result = Self.removingApp(pid: pid, from: windows, selectedIndex: selectedIndex)
        guard result.windows.count > 1 else {
            cancel()
            return
        }

        windows = result.windows
        selectedIndex = result.selectedIndex
        // The selection moved and the HUD is about to re-center, so drop any
        // preview rather than leave it pointing at a quit app's window.
        dwellTask?.cancel()
        previewWindowID = nil
        hidePreviewCard()
        resizePanelToFit()
    }

    /// ⌘M while switching: minimize the selected window and gray it out in place
    /// (it stays in the list, like a hidden app, and can be restored by
    /// selecting it).
    private func minimizeSelected() {
        guard windows.indices.contains(selectedIndex) else { return }
        presentPanel()
        let window = windows[selectedIndex]
        windowManager.minimize(window)
        windows = Self.markingMinimized(id: window.id, in: windows)
    }

    // MARK: - Pure list transformations (unit-tested)

    /// Marks every window belonging to `pid` as hidden, leaving the list order
    /// and count unchanged.
    nonisolated static func markingHidden(pid: pid_t, in windows: [WindowInfo]) -> [WindowInfo] {
        windows.map { window in
            guard window.pid == pid else { return window }
            var window = window
            window.isHidden = true
            return window
        }
    }

    /// Marks the single window with `id` as minimized.
    nonisolated static func markingMinimized(id: CGWindowID, in windows: [WindowInfo]) -> [WindowInfo] {
        windows.map { window in
            guard window.id == id else { return window }
            var window = window
            window.isMinimized = true
            return window
        }
    }

    /// Removes every window belonging to `pid` and returns the trimmed list
    /// alongside a selection index clamped to remain in range.
    nonisolated static func removingApp(
        pid: pid_t,
        from windows: [WindowInfo],
        selectedIndex: Int
    ) -> (windows: [WindowInfo], selectedIndex: Int) {
        let remaining = windows.filter { $0.pid != pid }
        let clamped = remaining.isEmpty ? 0 : min(max(selectedIndex, 0), remaining.count - 1)
        return (remaining, clamped)
    }

    private func commit() {
        endPresentation()
        if windows.indices.contains(selectedIndex) {
            windowManager.activate(windows[selectedIndex])
        }
        windows = []
    }

    private func cancel() {
        endPresentation()
        windows = []
    }

    /// Tears down any pending timer and hides the HUD, returning to idle. Safe
    /// whether or not the HUD was ever shown (quick switch vs. browsed).
    private func endPresentation() {
        presentationTask?.cancel()
        presentationTask = nil
        shareableContentTask = nil
        // A refresh started at activation for a HUD that never appeared (a
        // quick switch) is no longer wanted.
        if thumbnailRefreshIsSpeculative {
            thumbnailRefreshIsSpeculative = false
            thumbnailTask?.cancel()
            thumbnailTask = nil
        }
        if let timeline, !isPanelPresented {
            Self.performanceLog.notice("quick switch: \(timeline.summary, privacy: .public)")
        }
        // The timeline itself is kept until the next activation so a refresh
        // still finishing after the switch can log its thumbnail milestones.
        dwellTask?.cancel()
        dwellTask = nil
        previewWindowID = nil
        hidePreviewCard()
        selectedRowFrame = nil
        filterActive = false
        filterText = ""
        filterCursor = 0
        allWindows = []
        isPanelPresented = false
        prewarmTask?.cancel()
        prewarmTask = nil
        if isHUDContentLoaded { isHUDContentLoaded = false }
        pointerGate.reset()
        // Clear the tap's session flags too, so a switch that ends here (rather
        // than via a Return/Esc/Cmd-release keystroke the tap sees) can't leave
        // stale filter/latch state to block the next session's commit.
        eventTap.endSession(generation: tapGeneration)
        removeClickMonitors()
        hidePanel()
    }

    /// Starts watching for clicks outside the HUD. A click in another app's
    /// window reaches only the global monitor; a click in one of Tabby's own
    /// windows (e.g. Settings) reaches the local one. Either cancels the switch
    /// without activating the selection, and the click is passed through so the
    /// clicked window comes forward as usual.
    private func installClickMonitors() {
        removeClickMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }) {
            clickMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated {
                if let self, event.window !== self.panel, event.window !== self.previewPanel {
                    self.cancel()
                }
            }
            return event
        }) {
            clickMonitors.append(local)
        }
    }

    private func removeClickMonitors() {
        clickMonitors.forEach(NSEvent.removeMonitor)
        clickMonitors = []
    }

    private func loadThumbnails() {
        thumbnailTask?.cancel()
        let snapshot = windows
        let manager = windowManager
        // Before the HUD is shown (a refresh started at activation), size for
        // the display it's about to appear on, as `centerOnActiveScreen` will.
        let targetFrame = isPanelPresented ? screenFrame : switcherDisplay.screen()?.visibleFrame
        let screen = (targetFrame ?? screenFrame ?? NSScreen.main?.visibleFrame ?? .zero).size
        let session = sessionID
        let concurrency = captureConcurrency
        // Cap the capture to the largest size its image could ever be shown
        // at: the grid's tile box for the thumbnails strip, or the dwell
        // preview card's box for the list (only the selected window's image
        // is ever shown there, one at a time). Capturing at the window's full
        // native resolution regardless — as this used to for the list — composites
        // and allocates a bitmap far bigger than anything on screen uses, for
        // every window in the list, not just the one that gets previewed.
        // For the grid that's the box tiles are actually drawn in, which shrinks
        // below the "Size" box once many windows have to fit on screen.
        let maxSize: CGSize = switcherStyle == .thumbnails
            ? switcherThumbnailGrid(windowCount: allWindows.count, scale: uiScale, screenSize: screen).boxSize
            : switcherPreviewSize(scale: previewScale, screenSize: screen)
        // Use the enumeration `activate()` already started; fall back to a
        // fresh one if there isn't one (e.g. a second refresh).
        let prefetched = shareableContentTask
        shareableContentTask = nil
        thumbnailTask = Task.detached(priority: .userInitiated) { [weak self] in
            let refresh = thumbnailSignposter.beginInterval("Refresh", "\(snapshot.count) windows")
            defer { thumbnailSignposter.endInterval("Refresh", refresh) }
            var deliveredFirst = false

            // Enumerate shareable content once per refresh rather than once
            // per window — the per-window call used to repeat this
            // WindowServer-wide enumeration itself, which got slower the more
            // windows/apps were open and compounded under the concurrency below.
            let content: SCShareableContent?
            if let prefetched {
                content = await prefetched.value
            } else {
                content = await manager.currentShareableContent()
            }
            thumbnailSignposter.emitEvent("ContentReady")
            await MainActor.run { [weak self] in self?.markTimeline(.contentReady, session: session) }
            var captured = 0
            defer {
                let count = captured
                if !Task.isCancelled {
                    Task { @MainActor [weak self] in
                        self?.finishThumbnailTimeline(captured: count, requested: snapshot.count, session: session)
                    }
                }
            }
            await withTaskGroup(of: (CGWindowID, NSImage?).self) { group in
                // Keep a few captures in flight at once so a strip full of
                // tiles fills in quickly, without flooding ScreenCaptureKit.
                var pending = snapshot.makeIterator()
                func enqueueNext() {
                    guard let window = pending.next() else { return }
                    group.addTask { (window.id, await manager.thumbnail(for: window, in: content, maxSize: maxSize)) }
                }
                for _ in 0..<concurrency { enqueueNext() }

                while let (id, image) = await group.next() {
                    if Task.isCancelled {
                        group.cancelAll()
                        return
                    }
                    enqueueNext()
                    guard let image else { continue }
                    captured += 1
                    if !deliveredFirst {
                        deliveredFirst = true
                        thumbnailSignposter.emitEvent("FirstThumbnail")
                    }
                    await MainActor.run { [weak self] in
                        self?.markTimeline(.firstThumbnail, session: session)
                        self?.thumbnails[id] = image
                        // Remember this snapshot so the window can still show a
                        // preview later when it's hidden/minimized and can't be
                        // captured live.
                        self?.thumbnailCache[id] = image
                        // If this window's preview was requested (e.g. "P" was
                        // pressed before its snapshot finished), show it now.
                        if self?.previewWindowID == id {
                            self?.updatePreviewCard()
                        }
                    }
                }
            }
        }
    }

    private func showPanel() {
        let panel = panel ?? makePanel()
        self.panel = panel
        centerOnActiveScreen(panel)
        #if !TABBY_BENCH
        panel.orderFrontRegardless()
        #endif
    }

    /// Re-fits the panel to its content after the window list shrinks (e.g. an
    /// app was quit). Deferred so SwiftUI applies the updated list before we
    /// measure the new fitting size.
    private func resizePanelToFit() {
        guard let panel else { return }
        Task { @MainActor in
            self.centerOnActiveScreen(panel)
        }
    }

    /// Re-fits the panel when the filter bar appears or the filtered list
    /// changes, without moving the existing list: the panel's top-left corner
    /// stays pinned so only the bottom edge moves. Animated so it eases open
    /// rather than the whole HUD jumping.
    private func resizePanelKeepingLeftEdge() {
        guard let panel else { return }
        Task { @MainActor in
            guard let contentView = panel.contentViewController?.view else { return }
            contentView.layoutSubtreeIfNeeded()
            let size = contentView.fittingSize

            // AppKit frames are bottom-left based; pin the top-left corner so the
            // list stays anchored and only the bottom edge moves.
            let current = panel.frame
            let newFrame = NSRect(
                x: current.minX,
                y: current.maxY - size.height,
                width: size.width,
                height: size.height
            )
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(newFrame, display: true)
            }
            panel.invalidateShadow()
        }
    }

    private func hidePanel() {
        panel?.orderOut(nil)
    }

    private func makePanel() -> SwitcherPanel {
        let panel = SwitcherPanel()
        let hosting = NSHostingController(rootView: SwitcherRootView(controller: self))
        panel.contentViewController = hosting
        // Record when the HUD is really on screen (WindowServer reports it
        // visible), which can trail `orderFrontRegardless()` by a frame or more.
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: panel,
            queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel, panel.occlusionState.contains(.visible),
                      self.timeline?.offset(.visible) == nil
                else { return }
                self.markTimeline(.visible)
                if let timeline = self.timeline {
                    Self.performanceLog.notice("HUD visible: \(timeline.summary, privacy: .public)")
                }
            }
        }
        return panel
    }

    // MARK: - Metrics

    static let performanceLog = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Tabby",
        category: "Performance"
    )

    /// Records a milestone for the current session (first occurrence wins).
    /// `session` guards marks coming from a thumbnail refresh, which may
    /// outlive the session that started it.
    private func markTimeline(_ mark: SwitchTimeline.Mark, session: Int? = nil) {
        if let session, session != sessionID { return }
        timeline?.record(mark, at: ContinuousClock.now - activatedAt)
    }

    /// Records the end of a thumbnail refresh and logs the full timeline.
    private func finishThumbnailTimeline(captured: Int, requested: Int, session: Int) {
        guard session == sessionID, timeline != nil else { return }
        markTimeline(.thumbnailsDone)
        timeline?.captured = captured
        timeline?.requested = requested
        if let timeline {
            Self.performanceLog.notice("thumbnails: \(timeline.summary, privacy: .public)")
        }
    }

    private func centerOnActiveScreen(_ panel: SwitcherPanel) {
        guard let contentView = panel.contentViewController?.view,
              let frame = switcherDisplay.screen()?.visibleFrame
        else { return }

        // Pick the target display before measuring, so the view's size caps
        // reflect the display the HUD is about to land on. The hosting view
        // applies the published change synchronously on the layout pass below.
        if screenFrame != frame {
            screenFrame = frame
        }
        contentView.layoutSubtreeIfNeeded()
        let contentSize = contentView.fittingSize
        panel.setContentSize(contentSize)

        let origin = NSPoint(
            x: frame.midX - contentSize.width / 2,
            y: frame.midY - contentSize.height / 2
        )
        panel.setFrameOrigin(origin)

        // Recompute the native window shadow for the new (rounded) content size,
        // otherwise it can render stale or squared off.
        panel.invalidateShadow()
    }
}

/// Milestones of one ⌘Tab session, as offsets from the moment it activated,
/// so where the time goes before the HUD and its thumbnails appear can be
/// read straight from the log (`log stream --predicate 'category ==
/// "Performance"'`) without Instruments. A plain value type so recording and
/// formatting can be unit-tested.
struct SwitchTimeline: Equatable, Sendable {
    enum Mark: String, CaseIterable, Sendable {
        /// `listWindows()` returned.
        case listed
        /// Icons and cached thumbnails were loaded (activation done).
        case snapshot
        /// The Dock's notification badges arrived (read off the main thread).
        case badges
        /// The HUD was asked to appear (activation delay elapsed, or Tab).
        case presented
        /// The HUD was laid out and ordered front.
        case shown
        /// WindowServer reported the HUD visible on screen.
        case visible
        /// ScreenCaptureKit's shareable content was ready to capture from.
        case contentReady
        /// The first live thumbnail was delivered to the HUD.
        case firstThumbnail
        /// Every window's capture finished (or failed).
        case thumbnailsDone
    }

    let style: String
    let windowCount: Int
    private(set) var offsets: [Mark: Duration] = [:]
    var captured: Int?
    var requested: Int?
    /// Windows that already had a snapshot (cached or freshly captured) at
    /// the moment the HUD was shown: what the user sees on open.
    var filledAtShown: Int?
    /// Free-form context for the log line (e.g. the capture mode).
    var note: String?

    init(style: String, windowCount: Int) {
        self.style = style
        self.windowCount = windowCount
    }

    /// Keeps the first time a milestone is reached; later repeats are ignored.
    mutating func record(_ mark: Mark, at offset: Duration) {
        if offsets[mark] == nil { offsets[mark] = offset }
    }

    func offset(_ mark: Mark) -> Duration? { offsets[mark] }

    /// One log line, e.g. "thumbnails, 12 windows: listed 8ms, snapshot 10ms,
    /// presented 402ms, …, thumbnailsDone 610ms (11/12 captured)". Milestones
    /// not reached are left out.
    var summary: String {
        let marks = Mark.allCases.compactMap { mark -> String? in
            guard let offset = offsets[mark] else { return nil }
            let ms = Double(offset.components.seconds) * 1000 + Double(offset.components.attoseconds) / 1e15
            return "\(mark.rawValue) \(Int(ms.rounded()))ms"
        }
        var line = "\(style), \(windowCount) windows: " + (marks.isEmpty ? "no milestones" : marks.joined(separator: ", "))
        if let captured, let requested {
            line += " (\(captured)/\(requested) captured)"
        }
        if let filledAtShown {
            line += " [\(filledAtShown)/\(windowCount) filled at open]"
        }
        if let note {
            line += " {\(note)}"
        }
        return line
    }
}

/// Tells a deliberate pointer move apart from the hover callbacks the list
/// generates underneath a cursor that hasn't moved at all — the HUD opening
/// over the pointer, a keyboard move scrolling a row under it, or a preview
/// growing the panel. Anchored to the pointer's screen position when the HUD
/// appears and re-anchored on every move it accepts.
///
/// A plain value type with no AppKit dependency, so the whole gate (not just
/// its arithmetic) can be unit-tested by feeding it positions.
struct PointerGate {
    /// Screen position of the pointer the last time a move was accepted, or nil
    /// before the HUD has seeded one.
    private(set) var anchor: CGPoint?

    /// How far the pointer must travel to count as moved. Absorbs the sub-pixel
    /// jitter reported for a resting pointer while staying well under a row's
    /// height, so even a small nudge points at a row deliberately.
    static let tolerance: CGFloat = 1

    /// Anchors the gate to where the pointer is resting as the HUD opens. Until
    /// it moves from here, hover is ignored.
    mutating func seed(at location: CGPoint) {
        anchor = location
    }

    /// Forgets the anchor when the switcher closes.
    mutating func reset() {
        anchor = nil
    }

    /// Whether `location` is a real move, re-anchoring there when it is. An
    /// unseeded gate accepts the first position it sees.
    mutating func consume(_ location: CGPoint) -> Bool {
        guard let anchor else {
            self.anchor = location
            return true
        }
        guard hypot(location.x - anchor.x, location.y - anchor.y) > Self.tolerance else { return false }
        self.anchor = location
        return true
    }
}

#if TABBY_BENCH
/// Benchmark-only entry points (compiled only into `scripts/bench.sh`'s
/// harness via `-D TABBY_BENCH`, never into the app). They drive the same
/// state changes a real session makes — activation snapshot, selection
/// moves, filter typing — with generated windows instead of the live
/// window list, so no real windows, apps or permissions are involved.
extension SwitcherController {
    /// Mirrors `activate()`'s state setup with a generated window list.
    func benchBegin(_ list: [WindowInfo], icons: [pid_t: NSImage], thumbnails: [CGWindowID: NSImage], screen: CGRect) {
        screenFrame = screen
        allWindows = list
        filterActive = false
        filterText = ""
        filterCursor = 0
        windows = list
        self.icons = icons
        badges = [:]
        self.thumbnails = thumbnails
        selectedIndex = 1
        // These flows measure a HUD that's on screen.
        isHUDContentLoaded = true
    }

    /// The selection change `advance(reverse:)` makes on each Tab/arrow.
    func benchAdvance() {
        autoScrollOnSelect = true
        selectedIndex = Self.nextIndex(from: selectedIndex, reverse: false, count: windows.count)
    }

    /// ⌘F followed by typed characters / Delete, through the real filter path.
    func benchActivateFilter() { filterActive = true }
    func benchType(_ text: String) { insertFilterText(text) }
    func benchBackspace() { deleteFilterCharacter() }

    /// Mirrors one thumbnail delivery from `loadThumbnails()`.
    func benchDeliver(_ id: CGWindowID, _ image: NSImage) {
        thumbnails[id] = image
    }

    /// A whole real session: `activate()` (window list and captures come from
    /// `benchWindowSource`), the activation-delay timer, then `cancel()`.
    /// The panel is laid out but never ordered on screen in bench builds.
    func benchActivate() { activate() }
    var benchIsPresented: Bool { isPanelPresented }
    var benchThumbnailCount: Int { thumbnails.count }
    func benchCancel() { cancel() }
    /// ms between the `presented` and `shown` milestones of this session:
    /// how long laying out and ordering the HUD front took when it opened.
    var benchPresentMS: Double? {
        guard let a = timeline?.offset(.presented), let b = timeline?.offset(.shown) else { return nil }
        let d = b - a
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Mirrors `commit()`/`endPresentation()` clearing the list.
    func benchEnd() {
        isHUDContentLoaded = false
        windows = []
        allWindows = []
        thumbnails = [:]
        filterActive = false
        filterText = ""
        filterCursor = 0
    }
}
#endif

import Carbon.HIToolbox
import Cocoa
import os

/// The event tap's per-session state. Each Cmd+Tab that starts a session gets
/// a new `generation`, so the controller can end the session it started
/// without clobbering a newer one the tap has already begun (the tap runs on
/// its own thread, ahead of the main thread). A plain value type so the
/// transitions can be unit-tested.
struct TapSession: Equatable {
    private(set) var isSwitcherActive = false
    private(set) var isFiltering = false
    private(set) var isLatched = false
    private(set) var generation = 0

    /// Applies a keyDown decision; an `.activate` starts a new generation.
    mutating func apply(_ decision: EventTapManager.KeyDecision) {
        if decision.action == .activate { generation &+= 1 }
        isSwitcherActive = decision.isSwitcherActive
        isFiltering = decision.isFiltering
        isLatched = decision.isLatched
    }

    /// Cmd was released: returns true if that commits the selection (an
    /// active session that isn't filtering or latched), ending the session.
    mutating func commandReleased() -> Bool {
        guard isSwitcherActive, !isFiltering, !isLatched else { return false }
        isSwitcherActive = false
        return true
    }

    /// Starts a latched session without a Cmd+Tab (the menu bar's "Open
    /// Tabby") and returns its generation.
    mutating func beginLatched() -> Int {
        generation &+= 1
        isSwitcherActive = true
        isFiltering = false
        isLatched = true
        return generation
    }

    mutating func beginFiltering() {
        guard isSwitcherActive else { return }
        isFiltering = true
    }

    /// Ends the session if it's still `generation` (nil ends any session).
    mutating func end(generation: Int?) {
        if let generation, generation != self.generation { return }
        isSwitcherActive = false
        isFiltering = false
        isLatched = false
    }
}

/// Installs a global CGEventTap to detect and swallow Cmd+Tab / Cmd+Shift+Tab
/// before the system's own app switcher sees them, and to notice when Cmd is
/// released so the switcher can commit its selection. Requires Accessibility
/// access (Permissions.isAccessibilityTrusted).
///
/// The tap runs on its own high-priority thread rather than the main run
/// loop: it sees every key press and modifier change on the Mac, and an
/// active tap holds each event until its callback returns, so on the main
/// thread every keystroke system-wide waited whenever Tabby's main thread was
/// busy (listing windows, laying out the HUD). Session state is guarded by a
/// lock; actions are still delivered to the main queue in order.
final class EventTapManager: @unchecked Sendable {
    /// Called with the new session's generation (pass it back to
    /// `endSession(generation:)`).
    var onActivate: ((_ generation: Int) -> Void)?
    var onAdvance: ((_ reverse: Bool) -> Void)?
    var onCommandReleased: (() -> Void)?
    /// Fired when the user explicitly confirms the current selection with
    /// Return/Enter (as opposed to committing by releasing Cmd).
    var onSelect: (() -> Void)?
    var onEscape: (() -> Void)?
    var onHideSelected: (() -> Void)?
    var onQuitSelected: (() -> Void)?
    var onMinimizeSelected: (() -> Void)?
    /// Fired when the user presses "P" while switching to show/hide the preview.
    var onTogglePreview: (() -> Void)?
    /// Fired when the user presses Cmd+, while switching, to open Settings.
    var onOpenSettings: (() -> Void)?
    /// Fired when the user presses Cmd+F while switching to reveal the filter.
    var onFilterActivate: (() -> Void)?
    /// Fired for each character typed into the filter (already the resolved,
    /// modifier-applied string, e.g. "a").
    var onFilterInput: ((_ text: String) -> Void)?
    /// Fired when Delete/Backspace is pressed while filtering.
    var onFilterBackspace: (() -> Void)?
    /// Fired when Left/Right is pressed while filtering, to move the caret
    /// one character back (`forward == false`) or forward.
    var onFilterMoveCursor: ((_ forward: Bool) -> Void)?

    /// Session flags: whether a switch is in progress; whether the filter is
    /// active (releasing Cmd then no longer commits — the filter owns
    /// dismissal); whether arrow-browsing has latched the HUD open (likewise;
    /// Cmd+Tab itself doesn't latch, so hold-and-release is unaffected).
    private let session = OSAllocatedUnfairLock(initialState: TapSession())

    var isSwitcherActive: Bool { session.withLock { $0.isSwitcherActive } }
    var isFiltering: Bool { session.withLock { $0.isFiltering } }
    var isLatched: Bool { session.withLock { $0.isLatched } }

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    /// The tap thread's run loop, once it's running.
    private var tapRunLoop: CFRunLoop?

    func start() {
        guard eventTap == nil else { return }

        // Key-up isn't subscribed: nothing acts on it, and every subscribed
        // event type is a round-trip through Tabby for every key on the Mac.
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, refcon in
                guard let refcon else { return Unmanaged.passRetained(event) }
                let manager = Unmanaged<EventTapManager>.fromOpaque(refcon).takeUnretainedValue()
                return manager.handle(proxy: proxy, type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            NSLog("Tabby: failed to create event tap — check Accessibility permission")
            return
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        let loop = startTapThread()
        CFRunLoopAddSource(loop, source, .commonModes)
        CFRunLoopWakeUp(loop)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    /// Starts the dedicated thread the tap's events are delivered on and
    /// returns its run loop (once it's running).
    private func startTapThread() -> CFRunLoop {
        if let tapRunLoop { return tapRunLoop }
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var loop: CFRunLoop?
        let thread = Thread {
            loop = CFRunLoopGetCurrent()
            // A run loop with no sources returns immediately; keep a port in
            // it so it waits for the tap's source to be added.
            let keepAlive = NSMachPort()
            RunLoop.current.add(keepAlive, forMode: .common)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "Tabby event tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        tapRunLoop = loop
        return loop!
    }

    /// Forces the tap into an active, latched session — used when the switcher is
    /// opened by something other than Cmd+Tab (the menu bar's "Open Tabby"). With
    /// no Cmd held to release, the session must latch so arrow keys navigate and
    /// the user dismisses explicitly with Return/Esc (or a click) rather than by
    /// releasing Cmd.
    @discardableResult
    func beginLatchedSession() -> Int {
        session.withLock { $0.beginLatched() }
    }

    /// Turns on filtering for the live session, as Cmd+F would — used when the
    /// user clicks the switcher's filter bar. Typed keys then build the query
    /// and releasing Cmd no longer commits. No-op outside a session.
    func beginFiltering() {
        session.withLock { $0.beginFiltering() }
    }

    /// Clears all in-session state so the next Cmd+Tab starts clean. Called by
    /// the controller whenever a switch ends, covering exits the tap doesn't
    /// observe as a keystroke (e.g. quitting the last window of a filtered app,
    /// which dismisses the HUD from the controller rather than via Return/Esc).
    ///
    /// `generation` is the session being ended (from `onActivate` or
    /// `beginLatchedSession()`); if the tap has since started a newer one,
    /// that one is left alone. Nil ends whatever session is active.
    func endSession(generation: Int? = nil) {
        session.withLock { $0.end(generation: generation) }
    }

    func stop() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let runLoopSource, let tapRunLoop {
            CFRunLoopRemoveSource(tapRunLoop, runLoopSource, .commonModes)
        }
        if let tapRunLoop { CFRunLoopStop(tapRunLoop) }
        eventTap = nil
        runLoopSource = nil
        tapRunLoop = nil
        session.withLock { $0.end(generation: nil) }
    }

    private func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passRetained(event)
        }

        if type == .flagsChanged {
            // Once filtering or arrow-browsing has begun, releasing Cmd keeps
            // the list on screen — the user dismisses explicitly with Return
            // or Esc rather than by letting go of Cmd.
            if !event.flags.contains(.maskCommand), session.withLock({ $0.commandReleased() }) {
                // Committing raises/focuses a window via synchronous AX calls;
                // it runs on the main queue (see `dispatch`).
                DispatchQueue.main.async { [weak self] in self?.onCommandReleased?() }
            }
            return Unmanaged.passRetained(event)
        }

        if type == .keyDown {
            let flags = event.flags
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            // Decide and update the session in one step, so the next event
            // (possibly already queued on this thread) sees the new state.
            let (decision, generation) = session.withLock { state -> (KeyDecision, Int) in
                let decision = Self.decideKeyDown(
                    keyCode: keyCode,
                    command: flags.contains(.maskCommand),
                    shift: flags.contains(.maskShift),
                    isSwitcherActive: state.isSwitcherActive,
                    isFiltering: state.isFiltering,
                    isLatched: state.isLatched,
                    // Only the filter reads the typed characters, so don't
                    // build an NSEvent for every other key press on the Mac.
                    characters: state.isSwitcherActive && state.isFiltering
                        ? NSEvent(cgEvent: event)?.characters
                        : nil
                )
                state.apply(decision)
                return (decision, state.generation)
            }

            // Run the action on the main queue (see `dispatch`). The session
            // state above was updated synchronously, so the next event still
            // decodes against fresh state.
            dispatch(decision.action, generation: generation)

            // Swallowed keys (return nil) don't reach the app behind the HUD nor
            // the system's own Cmd+Tab switcher.
            return decision.swallow ? nil : Unmanaged.passRetained(event)
        }

        return Unmanaged.passRetained(event)
    }

    /// Routes a decoded action to its callback on the main queue. The
    /// switcher work behind these callbacks (enumerating windows, reading the
    /// Dock and every app's Accessibility tree, raising a window) is slow,
    /// synchronous cross-process IPC. Running it in the tap callback would
    /// keep it busy long enough for macOS to hit the event-tap timeout and
    /// disable the tap — which leaks the in-flight Cmd+Tab (and any that
    /// follow until re-enable) straight to the system's own switcher. The
    /// callbacks run on the main actor, and the main queue is FIFO, so this
    /// preserves ordering across events.
    private func dispatch(_ action: KeyDecision.Action, generation: Int) {
        guard action != .none else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch action {
            case .none: break
            case .activate: onActivate?(generation)
            case .advance(let reverse): onAdvance?(reverse)
            case .select: onSelect?()
            case .escape: onEscape?()
            case .openSettings: onOpenSettings?()
            case .hideSelected: onHideSelected?()
            case .quitSelected: onQuitSelected?()
            case .minimizeSelected: onMinimizeSelected?()
            case .togglePreview: onTogglePreview?()
            case .filterActivate: onFilterActivate?()
            case .filterInput(let text): onFilterInput?(text)
            case .filterBackspace: onFilterBackspace?()
            case .filterMoveCursor(let forward): onFilterMoveCursor?(forward)
            }
        }
    }

    /// The result of interpreting a keyDown while the switcher may be active:
    /// which callback to fire, whether to swallow the event, and the resulting
    /// active state. Pure and separated from `CGEvent` so it can be unit-tested.
    struct KeyDecision: Equatable {
        enum Action: Equatable {
            case none
            case activate
            case advance(reverse: Bool)
            case select
            case escape
            case openSettings
            case hideSelected
            case quitSelected
            case minimizeSelected
            case togglePreview
            case filterActivate
            case filterInput(String)
            case filterBackspace
            case filterMoveCursor(forward: Bool)
        }

        var action: Action
        var swallow: Bool
        var isSwitcherActive: Bool
        /// Whether the filter remains active after this key. Defaults to false so
        /// call sites (and tests) that predate the filter stay unchanged.
        var isFiltering: Bool
        /// Whether arrow-browsing has latched the HUD open, so releasing Cmd no
        /// longer commits. Defaults to false to keep older call sites unchanged.
        var isLatched: Bool

        init(
            action: Action,
            swallow: Bool,
            isSwitcherActive: Bool,
            isFiltering: Bool = false,
            isLatched: Bool = false
        ) {
            self.action = action
            self.swallow = swallow
            self.isSwitcherActive = isSwitcherActive
            self.isFiltering = isFiltering
            self.isLatched = isLatched
        }
    }

    /// Maps a keyDown (keycode + Cmd/Shift state + current active state) to the
    /// switcher action, mirroring the routing the live event tap performs:
    ///
    /// - Cmd+Tab activates (or, if already switching, advances — Shift reverses),
    ///   always swallowed so the system switcher never fires.
    /// - While switching: Esc cancels, Return/Enter commits, the arrow keys
    ///   advance/retreat, "P" toggles the preview, and Cmd+H/Q/M act on the
    ///   selected window — all swallowed. Everything else passes through.
    /// - Cmd+F opens the filter. Once filtering, printable keys build the query,
    ///   Delete removes the character before the caret, the left/right arrows
    ///   move the caret, the up/down arrows still navigate, and every key is
    ///   swallowed so nothing leaks to the app behind the HUD. The "P" preview
    ///   shortcut steps aside so that letter can be typed instead.
    /// - Pressing any arrow key latches the HUD open (`isLatched`) so releasing
    ///   Cmd no longer commits; Cmd+Tab deliberately does not, preserving the
    ///   classic hold-and-release quick switch. Other in-switcher keys carry the
    ///   latched state forward unchanged.
    static func decideKeyDown(
        keyCode: Int,
        command: Bool,
        shift: Bool,
        isSwitcherActive: Bool,
        isFiltering: Bool = false,
        isLatched: Bool = false,
        characters: String? = nil
    ) -> KeyDecision {
        if command, keyCode == kVK_Tab {
            // Advancing within a live session carries the current filter/latch
            // state forward. Starting a *fresh* switch must not: a new session
            // begins unfiltered and unlatched, so stale flags from a prior
            // session can't linger and swallow this session's Cmd-release commit.
            guard isSwitcherActive else {
                return KeyDecision(action: .activate, swallow: true, isSwitcherActive: true)
            }
            return KeyDecision(action: .advance(reverse: shift), swallow: true, isSwitcherActive: true, isFiltering: isFiltering, isLatched: isLatched)
        }

        // Only Cmd+Tab is intercepted when the switcher isn't open.
        guard isSwitcherActive else {
            return KeyDecision(action: .none, swallow: false, isSwitcherActive: false)
        }

        // Cmd+, opens Settings and dismisses the HUD — the switcher is Tabby's
        // main surface, so its settings shortcut works even while it's showing.
        if command, keyCode == kVK_ANSI_Comma {
            return KeyDecision(action: .openSettings, swallow: true, isSwitcherActive: false)
        }

        // Cmd+F reveals the filter; a repeat while filtering is a no-op (but is
        // still swallowed so it never types an "f").
        if command, keyCode == kVK_ANSI_F {
            return KeyDecision(
                action: isFiltering ? .none : .filterActivate,
                swallow: true,
                isSwitcherActive: true,
                isFiltering: true,
                isLatched: isLatched
            )
        }

        switch keyCode {
        case kVK_Escape:
            return KeyDecision(action: .escape, swallow: true, isSwitcherActive: false)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            return KeyDecision(action: .select, swallow: true, isSwitcherActive: false)
        case kVK_DownArrow:
            return KeyDecision(action: .advance(reverse: false), swallow: true, isSwitcherActive: true, isFiltering: isFiltering, isLatched: true)
        case kVK_UpArrow:
            return KeyDecision(action: .advance(reverse: true), swallow: true, isSwitcherActive: true, isFiltering: isFiltering, isLatched: true)
        default:
            break
        }

        // While filtering, left/right move the caret within the query, like in
        // a text field, instead of changing the selection.
        if isFiltering {
            switch keyCode {
            case kVK_RightArrow:
                return KeyDecision(action: .filterMoveCursor(forward: true), swallow: true, isSwitcherActive: true, isFiltering: true, isLatched: isLatched)
            case kVK_LeftArrow:
                return KeyDecision(action: .filterMoveCursor(forward: false), swallow: true, isSwitcherActive: true, isFiltering: true, isLatched: isLatched)
            default:
                break
            }
        }

        // Left/right arrows and the "P" preview toggle only navigate outside the
        // filter, where they aren't needed for editing the query.
        if !isFiltering {
            switch keyCode {
            case kVK_RightArrow:
                return KeyDecision(action: .advance(reverse: false), swallow: true, isSwitcherActive: true, isLatched: true)
            case kVK_LeftArrow:
                return KeyDecision(action: .advance(reverse: true), swallow: true, isSwitcherActive: true, isLatched: true)
            case kVK_ANSI_P:
                return KeyDecision(action: .togglePreview, swallow: true, isSwitcherActive: true, isLatched: isLatched)
            default:
                break
            }
        }

        if command {
            switch keyCode {
            case kVK_ANSI_H:
                return KeyDecision(action: .hideSelected, swallow: true, isSwitcherActive: true, isFiltering: isFiltering, isLatched: isLatched)
            case kVK_ANSI_Q:
                return KeyDecision(action: .quitSelected, swallow: true, isSwitcherActive: true, isFiltering: isFiltering, isLatched: isLatched)
            case kVK_ANSI_M:
                return KeyDecision(action: .minimizeSelected, swallow: true, isSwitcherActive: true, isFiltering: isFiltering, isLatched: isLatched)
            default:
                break
            }
        }

        // Filter text entry: Delete edits, printable keys extend the query, and
        // anything else is swallowed so it can't reach the app underneath.
        if isFiltering {
            if keyCode == kVK_Delete {
                return KeyDecision(action: .filterBackspace, swallow: true, isSwitcherActive: true, isFiltering: true, isLatched: isLatched)
            }
            if !command, let characters, isPrintable(characters) {
                return KeyDecision(action: .filterInput(characters), swallow: true, isSwitcherActive: true, isFiltering: true, isLatched: isLatched)
            }
            return KeyDecision(action: .none, swallow: true, isSwitcherActive: true, isFiltering: true, isLatched: isLatched)
        }

        return KeyDecision(action: .none, swallow: false, isSwitcherActive: true, isLatched: isLatched)
    }

    /// Whether a resolved key string is ordinary text to append to the filter
    /// (letters, digits, space, punctuation) rather than a control character.
    /// AppKit reports arrows, F-keys, Home/End, etc. as Private Use Area code
    /// points (`NSUpArrowFunctionKey` = U+F700 … U+F8FF); those aren't text.
    private static func isPrintable(_ text: String) -> Bool {
        guard let scalar = text.unicodeScalars.first else { return false }
        if (0xF700...0xF8FF).contains(scalar.value) { return false }
        return scalar.value >= 0x20 && scalar.value != 0x7F
    }

    deinit {
        stop()
    }
}

#if TABBY_BENCH
extension EventTapManager {
    /// The run loop the tap's events are delivered on (its own thread's;
    /// started here without a tap, which needs Accessibility access).
    func benchTapRunLoop() -> CFRunLoop { startTapThread() }
    /// Feeds one event through the tap's handler; true if swallowed.
    func benchHandle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        handle(proxy: OpaquePointer(bitPattern: 1)!, type: type, event: event) == nil
    }
    /// How many event types the tap's mask subscribes to per key press.
    static var benchEventsPerKeyPress: Int { 1 }
}
#endif

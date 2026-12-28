import AppKit
import SwiftUI

/// Keys for user-configurable preferences, stored in `UserDefaults` via
/// `@AppStorage`. Keep these in one place so the settings UI and the switcher
/// read the same values.
enum SettingsKey {
    static let showAppName = "showAppName"
    static let showBadges = "showBadges"
    static let showWindowPreview = "showWindowPreview"
    static let previewDwell = "previewDwell"
    static let previewScale = "previewScale"
    static let activationDelay = "activationDelay"
    static let uiScale = "uiScale"
    static let iconReaction = "iconReaction"
    static let hapticFeedback = "hapticFeedback"
    static let showDockIcon = "showDockIcon"
    static let appearanceMode = "appearanceMode"
    static let showMenuBarWindows = "showMenuBarWindows"
    static let alwaysShowFilter = "alwaysShowFilter"
    static let switcherDisplay = "switcherDisplay"
    static let switcherStyle = "switcherStyle"
    /// Diagnostics only, not shown in Settings (set with `defaults write`, see
    /// `scripts/thumbs-latency.sh`): start Thumbnails-style captures when the
    /// HUD appears, as before 153c8cd, so the two timings can be compared on a
    /// real machine from the same build.
    static let debugCaptureOnPresent = "debugThumbnailsCaptureOnPresent"
    /// Diagnostics only: how many window captures run at once (default 4).
    static let debugCaptureConcurrency = "debugThumbnailCaptureConcurrency"
    static let defaultCaptureConcurrency = 4
    /// Diagnostics only: how a switch raises the chosen window, one of
    /// `WindowManager.RaiseStrategy` (see `scripts/raise-check.sh`).
    static let debugRaiseStrategy = "debugRaiseStrategy"

    /// Whether the switcher's filter bar is always shown, rather than only after
    /// Cmd+F. Shared so the settings UI and the switcher agree when unset.
    static let defaultAlwaysShowFilter = true

    /// Whether Tabby shows an icon in the Dock while running. Clicking it opens
    /// the switcher. Shared so the settings UI and `AppDelegate` agree when unset.
    static let defaultShowDockIcon = true

    /// Whether the menu bar item's menu lists open windows grouped by app, like
    /// the Dock menu. Shared so the settings UI and `AppDelegate` agree when unset.
    static let defaultShowMenuBarWindows = true

    /// Whether the window preview is shown by default. Shared so the settings UI
    /// and the switcher agree when no value has been stored yet.
    static let defaultShowWindowPreview = false

    /// Default dwell (seconds) before the window preview appears. Shared so the
    /// settings UI and the switcher agree when no value has been stored yet.
    static let defaultPreviewDwell = 1.0

    /// Default delay (seconds) before the switcher HUD appears on the first
    /// Cmd+Tab. Releasing Cmd within this window is a quick switch. Shared so the
    /// settings UI and the switcher agree when no value has been stored yet.
    static let defaultActivationDelay = 0.4

    /// Whether the switcher ticks the trackpad as the selection steps between
    /// windows. On by default; a silent no-op on hardware without a Force Touch
    /// trackpad. Shared so the settings UI and the switcher agree when unset.
    static let defaultHapticFeedback = true

    /// Multiplier applied to the switcher's text and badges. 1.0 renders at the
    /// baseline sizes below; the Appearance "Size" control scales it up or down.
    static let defaultScale = 1.0

    /// Allowed range for `uiScale` (80%–200%), shared by the slider and any
    /// clamping so a stored value can't push the HUD to an unusable size.
    static let scaleRange = 0.8...2.0

    /// Baseline point size for the switcher's window-name labels at 100% scale.
    /// Matches the system body text size the switcher used before scaling.
    static let baseFontSize = 13.0

    /// Baseline point size for the notification-count badges at 100% scale.
    /// Badges scale with the "Size" control so they stay pinned to the icon's
    /// corner like the Dock at any size.
    static let baseBadgeSize = 7.0

    /// Baseline app-icon side length (points) at 100% scale.
    static let baseIconSize = 26.0

    /// Multiplier applied to the window preview card shown beside the list. 1.0
    /// renders at the baseline size below; the Preview "Size" control grows it.
    static let defaultPreviewScale = 1.0

    /// Allowed range for `previewScale` (100%–300%), shared by the slider and
    /// `switcherPreviewSize(scale:screenSize:)`'s clamping so a stored value
    /// can't grow the preview past what the HUD can show.
    static let previewScaleRange = 1.0...3.0

    /// Baseline box (points) the window snapshot is fitted into at 100% scale.
    /// 16:10, so a typical window snapshot nearly fills it.
    static let basePreviewWidth = 320.0
    static let basePreviewHeight = 200.0

    /// Baseline box (points) each window's snapshot is fitted into in the
    /// thumbnails switcher style at 100% scale. Grows with the "Size" control.
    static let baseTileWidth = 200.0
    static let baseTileHeight = 125.0

    /// Baseline side length (points) of the app icon pinned to a thumbnail's
    /// lower corner at 100% scale.
    static let baseTileIconSize = 36.0
}

/// How the switcher HUD lays out the windows. Stored by raw value in
/// `UserDefaults` via `@AppStorage`, so the settings picker, the HUD's root
/// view, and `SwitcherController` agree on the current choice.
enum SwitcherStyle: String, CaseIterable, Identifiable {
    /// A vertical list of rows (icon + name), with an optional preview card.
    case list
    /// A horizontal strip of window snapshots with the name underneath.
    case thumbnails

    var id: String { rawValue }

    /// Human-readable name for the settings picker.
    var label: String {
        switch self {
        case .list: return "List"
        case .thumbnails: return "Thumbnails"
        }
    }
}

/// Whether Tabby follows the system's light/dark setting or forces one. Stored
/// by raw value in `UserDefaults` via `@AppStorage`, so the settings picker and
/// `AppDelegate.applyAppearance()` agree on the current choice.
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    /// Human-readable name for the settings picker.
    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// The app-wide appearance for this mode; nil follows the system.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Which display the switcher HUD appears on. Stored by raw value in
/// `UserDefaults` via `@AppStorage`, so the settings picker and
/// `SwitcherController` agree on the current choice.
enum SwitcherDisplay: String, CaseIterable, Identifiable {
    /// The display under the pointer — wherever the user is working.
    case active
    /// The primary display (the one with the menu bar in Displays settings).
    case primary

    var id: String { rawValue }

    /// Human-readable name for the settings picker.
    var label: String {
        switch self {
        case .active: return "Active"
        case .primary: return "Primary"
        }
    }

    /// The screen to show the switcher on for this choice, falling back to the
    /// key window's screen if no screen matches.
    @MainActor
    func screen() -> NSScreen? {
        switch self {
        case .active:
            return NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        case .primary:
            // The first screen is always the primary display (origin at 0,0);
            // `NSScreen.main` is instead the screen with the key window.
            return NSScreen.screens.first ?? NSScreen.main
        }
    }
}

/// A bit of whimsy: how the selected app icon reacts as you land on it while
/// switching. Stored by raw value in `UserDefaults` via `@AppStorage`, so the
/// settings picker and the switcher row agree on the current choice.
enum IconReaction: String, CaseIterable, Identifiable {
    /// No animation — the icon simply highlights when selected.
    case none
    /// A quick hop up and settle, Dock-bounce style.
    case bounce
    /// A brief side-to-side rotation shimmy.
    case wiggle
    /// A cartoon squash-and-stretch pop as the icon lands.
    case squashStretch

    var id: String { rawValue }

    /// Human-readable name for the settings picker.
    var label: String {
        switch self {
        case .none: return "None"
        case .bounce: return "Bounce"
        case .wiggle: return "Wiggle"
        case .squashStretch: return "Squash & Stretch"
        }
    }
}

/// Builds the Tabby preferences window's content as a native AppKit toolbar tab
/// controller — the standard macOS System Settings look, with large centered
/// toolbar items and a window that resizes to fit each tab. Each tab hosts one
/// SwiftUI pane. A plain SwiftUI `TabView` can't produce this appearance inside
/// a manually-created `NSWindow`, so we drop down to `NSTabViewController` in
/// `.toolbar` mode and wrap each pane in an `NSHostingController`. `AppDelegate`
/// owns the window so it can be opened, activated, and fronted on demand — the
/// SwiftUI `Settings` scene can't be opened imperatively (macOS refuses the old
/// `showSettingsWindow:` selector and `SettingsLink` won't front an accessory
/// app's window).
@MainActor
func makeSettingsTabController() -> NSTabViewController {
    let controller = NSTabViewController()
    controller.tabStyle = .toolbar

    func tab(_ title: String, symbol: String, _ view: some View) -> NSTabViewItem {
        // Constrain the width so the grouped Form doesn't stretch; the height is
        // left to the pane so the window sizes to each tab's content.
        let item = NSTabViewItem(viewController: NSHostingController(rootView: view.frame(width: 460)))
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }

    controller.addTabViewItem(tab("General", symbol: "gearshape", GeneralSettingsPane()))
    controller.addTabViewItem(tab("Appearance", symbol: "paintbrush", PreviewSettingsPane()))
    controller.addTabViewItem(tab("Permissions", symbol: "lock.shield", PermissionsSettingsPane()))
    return controller
}

/// First-launch onboarding. Explains the two macOS permissions Tabby relies on
/// and why, and lets the user grant them before using the switcher. Shown once
/// (see `AppDelegate`); afterwards the same controls live in Settings →
/// Permissions. Status is polled while visible so the buttons update the moment
/// the user flips a switch in System Settings.
struct WelcomeView: View {
    /// Called when the user dismisses the welcome window.
    var onDone: () -> Void

    @State private var accessibilityGranted = Permissions.isAccessibilityTrusted(prompt: false)
    @State private var screenRecordingGranted = Permissions.isScreenRecordingGranted()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Welcome to Tabby")
                    .font(.largeTitle.bold())
                Text("Tabby replaces ⌘Tab with a window switcher. It needs a couple of macOS permissions to work — you can grant them now or later from Settings.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 0) {
                WelcomePermissionRow(
                    title: "Accessibility",
                    detail: "Required to intercept ⌘Tab and raise the window you pick.",
                    granted: accessibilityGranted,
                    grant: grantAccessibility,
                    openSettings: Permissions.openAccessibilitySettings
                )
                Divider()
                WelcomePermissionRow(
                    title: "Screen Recording",
                    detail: "Optional — used only for live window previews. The switcher works without it.",
                    granted: screenRecordingGranted,
                    grant: grantScreenRecording,
                    openSettings: Permissions.openScreenRecordingSettings
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )

            HStack {
                if !accessibilityGranted {
                    Text("Tabby will start switching as soon as Accessibility is granted.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(accessibilityGranted ? "Get Started" : "Continue", action: onDone)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
        .task { await pollStatus() }
    }

    private func grantAccessibility() {
        _ = Permissions.isAccessibilityTrusted(prompt: true)
        Permissions.openAccessibilitySettings()
    }

    private func grantScreenRecording() {
        Permissions.requestScreenRecording()
        Permissions.openScreenRecordingSettings()
    }

    /// Refresh the granted flags about once a second while the window is on
    /// screen so the UI reflects changes made in System Settings without a
    /// restart.
    private func pollStatus() async {
        while !Task.isCancelled {
            accessibilityGranted = Permissions.isAccessibilityTrusted(prompt: false)
            screenRecordingGranted = Permissions.isScreenRecordingGranted()
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// A single permission row for the welcome window. Unlike `PermissionRow`, this
/// uses a plain `HStack` (not `LabeledContent`) so it lays out correctly outside
/// a grouped `Form`: the title/detail take the flexible left column and the
/// status badge plus action button keep their natural width on the right.
private struct WelcomePermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let grant: () -> Void
    let openSettings: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            if granted {
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.green)
                    .fixedSize()
                Button("Open Settings…", action: openSettings)
                    .fixedSize()
            } else {
                Button("Grant…", action: grant)
                    .fixedSize()
            }
        }
        .padding(.vertical, 8)
    }
}

/// The macOS privacy permissions Tabby depends on, each with its current state
/// and a button to grant it. Status is polled while the pane is visible so it
/// updates as soon as the user flips the switch in System Settings.
private struct PermissionsSettingsPane: View {
    @State private var accessibilityGranted = Permissions.isAccessibilityTrusted(prompt: false)
    @State private var screenRecordingGranted = Permissions.isScreenRecordingGranted()

    var body: some View {
        Form {
            Section {
                PermissionRow(
                    title: "Accessibility",
                    detail: "Required to intercept ⌘Tab and raise windows.",
                    granted: accessibilityGranted,
                    grant: grantAccessibility,
                    openSettings: Permissions.openAccessibilitySettings
                )
                PermissionRow(
                    title: "Screen Recording",
                    detail: "Needed for live window previews. Optional.",
                    granted: screenRecordingGranted,
                    grant: grantScreenRecording,
                    openSettings: Permissions.openScreenRecordingSettings
                )
            } header: {
                Text("Permissions")
            }
        }
        .formStyle(.grouped)
        .task { await pollStatus() }
    }

    private func grantAccessibility() {
        // Surface the system prompt (also registers the app in the list), then
        // take the user to the relevant Settings pane.
        _ = Permissions.isAccessibilityTrusted(prompt: true)
        Permissions.openAccessibilitySettings()
    }

    private func grantScreenRecording() {
        Permissions.requestScreenRecording()
        Permissions.openScreenRecordingSettings()
    }

    /// Refresh the granted flags about once a second while the pane is on screen
    /// so the UI reflects changes made in System Settings without a restart.
    private func pollStatus() async {
        while !Task.isCancelled {
            accessibilityGranted = Permissions.isAccessibilityTrusted(prompt: false)
            screenRecordingGranted = Permissions.isScreenRecordingGranted()
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// A single permission row: title and description on the left; on the right a
/// status badge plus a button that links out to the System Settings pane where
/// the permission can be enabled or disabled.
private struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool
    let grant: () -> Void
    let openSettings: () -> Void

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                if granted {
                    Label("Granted", systemImage: "checkmark.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.green)
                    // Already granted: just link out so the user can turn it off.
                    Button("Open Settings…", action: openSettings)
                } else {
                    Label("Not granted", systemImage: "exclamationmark.circle.fill")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(.secondary)
                    // Not granted: prompt and then link out to enable it.
                    Button("Grant…", action: grant)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// General options: launch behavior and switcher activation.
private struct GeneralSettingsPane: View {
    @AppStorage(SettingsKey.activationDelay) private var activationDelay = SettingsKey.defaultActivationDelay
    @AppStorage(SettingsKey.hapticFeedback) private var hapticFeedback = SettingsKey.defaultHapticFeedback
    @AppStorage(SettingsKey.showDockIcon) private var showDockIcon = SettingsKey.defaultShowDockIcon
    @AppStorage(SettingsKey.showMenuBarWindows) private var showMenuBarWindows = SettingsKey.defaultShowMenuBarWindows
    @AppStorage(SettingsKey.switcherDisplay) private var switcherDisplay: SwitcherDisplay = .active
    @StateObject private var launchAtLogin = LaunchAtLogin()

    var body: some View {
        Form {
            Section("Startup") {
                Toggle("Launch at login", isOn: Binding(
                    get: { launchAtLogin.isEnabled },
                    set: { launchAtLogin.setEnabled($0) }
                ))
            }

            Section {
                Toggle("Show icon in Dock", isOn: $showDockIcon)
                    .onChange(of: showDockIcon) {
                        AppDelegate.applyDockIconVisibility()
                    }
            } header: {
                Text("Dock")
            } footer: {
                Text("Show Tabby in the Dock while it's running. Click the Dock icon to open the switcher.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("List apps in menu bar menu", isOn: $showMenuBarWindows)
            } header: {
                Text("Menu Bar")
            } footer: {
                Text("Show your open apps in Tabby's menu bar menu. Each app's submenu lists its windows; pick one to switch to it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent("Show after") {
                    numericField(value: $activationDelay, range: 0...5, step: 0.1, unit: "seconds", formatter: Self.delayFormatter)
                }

                Picker("Show on", selection: $switcherDisplay) {
                    ForEach(SwitcherDisplay.allCases) { display in
                        Text(display.label).tag(display)
                    }
                }
            } header: {
                Text("Switcher")
            } footer: {
                Text("How long to hold ⌘ before the switcher appears. A quick ⌘Tab within this delay just switches to the previous window. The switcher appears on the display under the pointer, or always on the primary display.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Trackpad haptics while switching", isOn: $hapticFeedback)
            } header: {
                Text("Feedback")
            } footer: {
                Text("Tick the trackpad as the selection moves between windows. Requires a Force Touch trackpad; has no effect on other hardware.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// Formats and validates the activation-delay field: seconds clamped to a
    /// sane range so an out-of-bounds entry can't leave the HUD unreachable.
    private static let delayFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimum = 0.0
        formatter.maximum = 5.0
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        return formatter
    }()
}

/// Switcher appearance and window-preview options: text/badge scaling plus
/// whether to show the preview and how long to dwell.
private struct PreviewSettingsPane: View {
    @AppStorage(SettingsKey.appearanceMode) private var appearanceMode: AppearanceMode = .system
    @AppStorage(SettingsKey.switcherStyle) private var switcherStyle: SwitcherStyle = .list
    @AppStorage(SettingsKey.showAppName) private var showAppName = true
    @AppStorage(SettingsKey.showBadges) private var showBadges = true
    @AppStorage(SettingsKey.uiScale) private var scale = SettingsKey.defaultScale
    @AppStorage(SettingsKey.iconReaction) private var iconReaction: IconReaction = .none
    @AppStorage(SettingsKey.alwaysShowFilter) private var alwaysShowFilter = SettingsKey.defaultAlwaysShowFilter
    @AppStorage(SettingsKey.showWindowPreview) private var showWindowPreview = SettingsKey.defaultShowWindowPreview
    @AppStorage(SettingsKey.previewDwell) private var previewDwell = SettingsKey.defaultPreviewDwell
    @AppStorage(SettingsKey.previewScale) private var previewScale = SettingsKey.defaultPreviewScale

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearanceMode) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: appearanceMode) {
                    AppDelegate.applyAppearance()
                }

                Picker("Style", selection: $switcherStyle) {
                    ForEach(SwitcherStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                Toggle("Show app name", isOn: $showAppName)
                Toggle("Show badges on icons", isOn: $showBadges)
                Toggle("Always show filter", isOn: $alwaysShowFilter)

                LabeledContent("Size") {
                    HStack(spacing: 8) {
                        Slider(value: $scale, in: SettingsKey.scaleRange, step: 0.1)
                            .frame(width: 140)
                        Text(scale.formatted(.percent.precision(.fractionLength(0))))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(width: 44, alignment: .trailing)
                    }
                }

                Picker("Icon reaction", selection: $iconReaction) {
                    ForEach(IconReaction.allCases) { reaction in
                        Text(reaction.label).tag(reaction)
                    }
                }
            }

            // The thumbnails grid is itself a set of previews, so the preview
            // card (and its settings) only apply to the list style.
            if switcherStyle == .list {
                Section {
                    Toggle("Show window preview", isOn: $showWindowPreview)

                    if showWindowPreview {
                        LabeledContent("Show after") {
                            HStack(spacing: 6) {
                                TextField("", value: $previewDwell, formatter: Self.dwellFormatter)
                                    .textFieldStyle(.roundedBorder)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 60)
                                Text("seconds")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    // Always available: the toggle only governs the automatic
                    // dwell preview, and pressing P shows the preview regardless.
                    LabeledContent("Size") {
                        HStack(spacing: 8) {
                            Slider(value: $previewScale, in: SettingsKey.previewScaleRange, step: 0.25)
                                .frame(width: 140)
                            Text(previewScale.formatted(.percent.precision(.fractionLength(0))))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .frame(width: 44, alignment: .trailing)
                        }
                    }
                } header: {
                    Text("Preview")
                } footer: {
                    Text("Hold ⌘ on a window to preview it after the delay, or press P while switching. The preview appears in a card beside the switcher; click it to switch to that window.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Formats and validates the dwell text field: one/two-decimal seconds,
    /// clamped to a sane range so an out-of-bounds entry can't break the delay.
    private static let dwellFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimum = 0.1
        formatter.maximum = 10.0
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        return formatter
    }()
}

/// A hand-editable numeric control: a text field for typing an exact value, a
/// trailing unit label, and a stepper for nudging it — all sharing the same
/// clamped range so neither input can go out of bounds. Shared by the settings
/// panes that expose a numeric preference.
private func numericField(
    value: Binding<Double>,
    range: ClosedRange<Double>,
    step: Double,
    unit: String,
    formatter: NumberFormatter
) -> some View {
    HStack(spacing: 6) {
        TextField("", value: value, formatter: formatter)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: 50)
        Text(unit)
            .foregroundStyle(.secondary)
        Stepper("", value: value, in: range, step: step)
            .labelsHidden()
    }
}

// Canvas preview only. The real window uses the native AppKit toolbar tabs built
// by `makeSettingsTabController()`; this SwiftUI `TabView` just lets the panes be
// iterated on in the Xcode preview canvas.
#Preview {
    TabView {
        GeneralSettingsPane()
            .tabItem { Label("General", systemImage: "gearshape") }
        PreviewSettingsPane()
            .tabItem { Label("Appearance", systemImage: "paintbrush") }
        PermissionsSettingsPane()
            .tabItem { Label("Permissions", systemImage: "lock.shield") }
    }
    .frame(width: 480, height: 400)
}

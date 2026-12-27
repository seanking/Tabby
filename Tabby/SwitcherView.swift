import SwiftUI

/// The HUD panel's root: shows the list or the thumbnails strip per the
/// Appearance "Style" setting. Reading the setting here (rather than when the
/// panel is built) lets the style change between sessions without rebuilding
/// the panel.
struct SwitcherRootView: View {
    @ObservedObject var controller: SwitcherController
    @AppStorage(SettingsKey.switcherStyle) private var style: SwitcherStyle = .list

    var body: some View {
        // Nothing is built while the HUD is idle or a quick switch is in
        // flight (see `SwitcherController.isHUDContentLoaded`).
        if controller.isHUDContentLoaded {
            switch style {
            case .list: SwitcherView(controller: controller)
            case .thumbnails: ThumbnailSwitcherView(controller: controller)
            }
        }
    }
}

#if TABBY_BENCH
/// Bench-only: list-view body evaluations (each measures every title).
nonisolated(unsafe) var benchListBodyCount = 0
#endif

struct SwitcherView: View {
    @ObservedObject var controller: SwitcherController
    @AppStorage(SettingsKey.showAppName) private var showAppName = true
    @AppStorage(SettingsKey.uiScale) private var scale = SettingsKey.defaultScale
    @AppStorage(SettingsKey.alwaysShowFilter) private var alwaysShowFilter = SettingsKey.defaultAlwaysShowFilter

    /// Name-label point size and app-icon side length at the current scale, so
    /// the "Size" control grows the text and icons together. `fontSize` also
    /// drives row-height and name-column measurement below.
    private var fontSize: CGFloat { SettingsKey.baseFontSize * scale }
    private var iconSize: CGFloat { SettingsKey.baseIconSize * scale }

    private let spacing: CGFloat = 4
    private let scrollSpace = "switcherScroll"

    /// Y positions of the content's top and bottom edges within the scroll
    /// viewport (0...maxColumnHeight). Used to decide whether rows extend past
    /// the visible area in each direction, so we can show scroll chevrons.
    @State private var topEdgeY: CGFloat = 0
    @State private var bottomEdgeY: CGFloat = 0

    var body: some View {
        // The window preview isn't drawn here: it floats in its own card panel
        // beside the HUD (see `PreviewCardView`), so the switcher never changes
        // shape when it appears.
        listColumn
            .switcherHUDChrome()
    }

    /// The window list itself: the filter field (always, or only while active,
    /// per the "Always show filter" setting) above a scrolling column of rows.
    private var listColumn: some View {
        // Measured once per render and shared by every row: it walks the whole
        // list's labels, so evaluating it per row made each render O(n²).
        let nameWidth = nameColumnWidth
        return VStack(spacing: 0) {
            if alwaysShowFilter || controller.filterActive {
                SwitcherFilterBar(controller: controller, width: rowContentWidth(nameWidth: nameWidth))
            }
            ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: spacing) {
                    ForEach(Array(controller.windows.enumerated()), id: \.element.id) { index, window in
                        WindowRow(
                            window: window,
                            icon: controller.icons[window.pid],
                            badge: controller.badges[window.pid],
                            isSelected: index == controller.selectedIndex,
                            iconSize: iconSize,
                            nameWidth: nameWidth
                        )
                        // Point the selection at whatever row the cursor is
                        // over, and commit to it on click. Continuous hover
                        // (rather than enter/exit) so the controller sees every
                        // pointer position and can tell a deliberate move —
                        // including one inside the row the cursor already rests
                        // in — from the HUD opening or reflowing underneath a
                        // still cursor.
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            if case .active = phase { controller.hover(index: index) }
                        }
                        .onTapGesture {
                            controller.choose(index: index)
                        }
                        // Report where the selected row is, so the preview
                        // card's notch can point at it (and follow it as the
                        // list scrolls).
                        .background {
                            if index == controller.selectedIndex {
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: SelectedRowFrameKey.self,
                                        value: geo.frame(in: .global)
                                    )
                                }
                            }
                        }
                        .id(window.id)
                    }
                }
                .padding(12)
                .overlay(alignment: .top) {
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: TopEdgeKey.self,
                            value: geo.frame(in: .named(scrollSpace)).minY
                        )
                    }
                    .frame(height: 0)
                }
                .overlay(alignment: .bottom) {
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: BottomEdgeKey.self,
                            value: geo.frame(in: .named(scrollSpace)).minY
                        )
                    }
                    .frame(height: 0)
                }
            }
            .coordinateSpace(name: scrollSpace)
            .frame(height: maxColumnHeight)
            .onPreferenceChange(TopEdgeKey.self) { topEdgeY = $0 }
            .onPreferenceChange(BottomEdgeKey.self) { bottomEdgeY = $0 }
            .onPreferenceChange(SelectedRowFrameKey.self) { controller.selectedRowFrameChanged($0) }
            .overlay(alignment: .top) {
                if canScrollUp { scrollChevron(up: true) }
            }
            .overlay(alignment: .bottom) {
                if canScrollDown { scrollChevron(up: false) }
            }
            .onChange(of: controller.selectedIndex) { _, newValue in
                guard controller.autoScrollOnSelect else { return }
                guard controller.windows.indices.contains(newValue) else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(controller.windows[newValue].id, anchor: .center)
                }
            }
            .onChange(of: controller.previewWindowID) { _, newValue in
                guard let id = newValue else { return }
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            }
        }
    }

    /// Whether rows extend above the visible area (something scrolled off the top):
    /// the content's top edge sits above the viewport's top (y = 0).
    private var canScrollUp: Bool {
        topEdgeY < -1
    }

    /// Whether rows extend below the visible area (something scrolled off the
    /// bottom): the content's bottom edge sits below the viewport's bottom.
    private var canScrollDown: Bool {
        bottomEdgeY - maxColumnHeight > 1
    }

    /// A chevron fading in at the top or bottom edge to signal more rows in that
    /// direction. Non-interactive so it doesn't block the list.
    private func scrollChevron(up: Bool) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color(nsColor: .windowBackgroundColor).opacity(0.95), .clear],
                startPoint: up ? .top : .bottom,
                endPoint: up ? .bottom : .top
            )
            Image(systemName: up ? "chevron.compact.up" : "chevron.compact.down")
                .font(.system(size: 22, weight: .heavy))
                .foregroundStyle(.secondary)
                .frame(maxHeight: .infinity, alignment: up ? .top : .bottom)
                .padding(up ? .top : .bottom, 2)
        }
        .frame(height: 26)
        .allowsHitTesting(false)
    }

    /// Visible frame of the display the HUD is shown on, which the size caps
    /// below are measured against. Falls back to `NSScreen.main` before the
    /// controller has placed the HUD on a display.
    private var displayFrame: CGRect? {
        controller.screenFrame ?? NSScreen.main?.visibleFrame
    }

    private var maxColumnHeight: CGFloat {
        let screenHeight = displayFrame?.height ?? 900
        // A row is as tall as the larger of the icon and the (possibly enlarged)
        // name text, so the panel reserves enough height for big font sizes.
        let rowHeight = max(iconSize, (fontSize * 1.35).rounded(.up)) + 8
        let naturalHeight = CGFloat(controller.windows.count) * (rowHeight + spacing) + spacing + 24
        return min(naturalHeight, screenHeight * 0.85)
    }

    /// Width of a row's content (icon + gap + name column + row padding). The
    /// filter field is sized to this so it lines up with the rows.
    private func rowContentWidth(nameWidth: CGFloat) -> CGFloat {
        iconSize + 8 + nameWidth + 16
    }

    /// Width of the name column, sized to the longest label so nothing is
    /// truncated, but capped at half the screen width for extreme titles.
    /// Measured against the full, unfiltered list so filtering can't change the
    /// HUD's width — narrowing the rows must never resize the panel horizontally.
    private var nameColumnWidth: CGFloat {
        #if TABBY_BENCH
        benchListBodyCount += 1
        #endif
        let font = NSFont.systemFont(ofSize: fontSize)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]

        let widest = controller.allWindows.reduce(CGFloat(0)) { widest, window in
            let name = switcherDisplayName(for: window, showAppName: showAppName)
            let width = (name as NSString).size(withAttributes: attributes).width
            return max(widest, width)
        }

        let screenWidth = displayFrame?.width ?? 1200
        // +2 guards against sub-pixel rounding that would clip the last glyph.
        return min(max(widest.rounded(.up) + 2, 80), screenWidth * 0.5)
    }
}

/// The largest box the window snapshot may fill at the Preview "Size" scale;
/// the preview card fits the snapshot inside it at the window's own aspect
/// ratio. 100% is the baseline box and larger scales grow both dimensions
/// together. Capped to a fraction of the screen so an extreme scale can't
/// cover the display. A free function so the layout math can be tested without
/// building a view.
func switcherPreviewSize(scale: Double, screenSize: CGSize) -> CGSize {
    let range = SettingsKey.previewScaleRange
    let clamped = min(max(scale, range.lowerBound), range.upperBound)
    return CGSize(
        width: min(SettingsKey.basePreviewWidth * clamped, screenSize.width * 0.6),
        height: min(SettingsKey.basePreviewHeight * clamped, screenSize.height * 0.8)
    )
}

/// Builds a window's row label: "AppName — Window Title", reducing multi-segment
/// titles (e.g. Safari's "Profile — Page") to their last em-dash segment,
/// dropping a title that merely repeats the app name, and respecting the
/// "Show app name" setting. Shared so the layout can measure the
/// same string the row renders.
func switcherDisplayName(for window: WindowInfo, showAppName: Bool) -> String {
    let app = window.ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
    // Only the last em-dash segment is used, so find that one separator
    // instead of splitting the whole title with a Foundation search.
    let lastSegment = rawTitle.lastIndex(of: "—").map { rawTitle[rawTitle.index(after: $0)...] } ?? rawTitle[...]
    let title = lastSegment.trimmingCharacters(in: .whitespacesAndNewlines)

    guard showAppName else {
        return title.isEmpty ? app : title
    }

    // A title that just repeats the app name (e.g. Reminders' "Reminders")
    // adds nothing, so show the app name alone.
    if title.caseInsensitiveCompare(app) == .orderedSame {
        return app
    }

    switch (app.isEmpty, title.isEmpty) {
    case (false, false): return "\(app) — \(title)"
    case (false, true): return app
    case (true, false): return title
    case (true, true): return ""
    }
}

private struct WindowRow: View {
    let window: WindowInfo
    let icon: NSImage?
    let badge: String?
    let isSelected: Bool
    let iconSize: CGFloat
    let nameWidth: CGFloat

    @AppStorage(SettingsKey.showAppName) private var showAppName = true
    @AppStorage(SettingsKey.showBadges) private var showBadges = true
    @AppStorage(SettingsKey.uiScale) private var scale = SettingsKey.defaultScale

    /// Name-label and badge point sizes derived from the single "Size" scale, so
    /// one control grows the text, icons, and badges together.
    private var fontSize: CGFloat { SettingsKey.baseFontSize * scale }
    private var badgeSize: CGFloat { SettingsKey.baseBadgeSize * scale }

    private var displayName: String {
        switcherDisplayName(for: window, showAppName: showAppName)
    }

    /// Hidden apps are shown grayed out. Minimized windows are shown normally.
    private var isDimmed: Bool {
        window.isHidden
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                } else {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                }
            }
            .frame(width: iconSize, height: iconSize)
            .saturation(isDimmed ? 0 : 1)
            .opacity(isDimmed ? 0.5 : 1)
            .overlay(alignment: .topTrailing) {
                if showBadges, let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: badgeSize, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3 * scale)
                        .padding(.vertical, 0.5 * scale)
                        .background(Capsule().fill(.red))
                        .fixedSize()
                        // Center the badge on the icon's top-right corner, Dock-
                        // style, so it straddles the corner at any size and
                        // number width instead of floating beyond it.
                        .alignmentGuide(.top) { $0[VerticalAlignment.center] }
                        .alignmentGuide(.trailing) { $0[HorizontalAlignment.center] }
                }
            }
            // Whimsy: play the chosen reaction on the icon (and its badge) each
            // time this row becomes the selection.
            .iconReaction(isSelected: isSelected)

            Text(displayName)
                .font(.system(size: fontSize))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(Color.primary)
                .frame(width: nameWidth, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.35) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 1.5)
        )
    }
}

extension View {
    /// Plays the Appearance "Icon reaction" animation on an app icon (and its
    /// badge) each time its window becomes the selection, including the window
    /// selected as the switcher opens. Shared by the list's rows and the
    /// thumbnails' tiles.
    func iconReaction(isSelected: Bool) -> some View {
        modifier(IconReactionModifier(isSelected: isSelected))
    }
}

private struct IconReactionModifier: ViewModifier {
    let isSelected: Bool

    @AppStorage(SettingsKey.iconReaction) private var iconReaction: IconReaction = .none

    /// Bumped each time this icon's window becomes the selection, driving the
    /// reaction animation. A counter rather than a Bool so re-selecting the same
    /// window replays the animation and deselection never triggers one.
    @State private var reactionTrigger = 0

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: IconReactionValues(), trigger: reactionTrigger) { view, value in
                view
                    .scaleEffect(x: value.scaleX, y: value.scaleY, anchor: .bottom)
                    .rotationEffect(.degrees(value.rotation))
                    .offset(y: value.offsetY)
            } keyframes: { _ in
                reactionKeyframes(for: iconReaction)
            }
            .onChange(of: isSelected) { _, selected in
                if selected { fireReaction() }
            }
            .onAppear {
                // The initially selected window reacts as the switcher opens.
                if isSelected { fireReaction() }
            }
    }

    /// Replays the icon reaction, unless the user has turned reactions off.
    private func fireReaction() {
        guard iconReaction != .none else { return }
        reactionTrigger += 1
    }

    /// The keyframe timeline for a given reaction style. Every style shares the
    /// same four tracks so the timeline's type is fixed; each track animates only
    /// when its style is active and otherwise holds at rest. `.none` is never
    /// actually triggered (`fireReaction()` skips it), so all tracks stay at rest.
    @KeyframesBuilder<IconReactionValues>
    private func reactionKeyframes(for reaction: IconReaction) -> some Keyframes<IconReactionValues> {
        KeyframeTrack(\.offsetY) {
            if reaction == .bounce {
                SpringKeyframe(-9, duration: 0.18, spring: .snappy)
                SpringKeyframe(0, duration: 0.5, spring: .bouncy)
            } else {
                LinearKeyframe(0, duration: 0.01)
            }
        }
        KeyframeTrack(\.rotation) {
            if reaction == .wiggle {
                CubicKeyframe(-12, duration: 0.09)
                CubicKeyframe(12, duration: 0.12)
                CubicKeyframe(-8, duration: 0.12)
                CubicKeyframe(6, duration: 0.12)
                CubicKeyframe(0, duration: 0.1)
            } else {
                LinearKeyframe(0, duration: 0.01)
            }
        }
        KeyframeTrack(\.scaleY) {
            if reaction == .squashStretch {
                CubicKeyframe(0.7, duration: 0.12)
                CubicKeyframe(1.15, duration: 0.16)
                SpringKeyframe(1.0, duration: 0.34, spring: .bouncy)
            } else {
                LinearKeyframe(1.0, duration: 0.01)
            }
        }
        KeyframeTrack(\.scaleX) {
            if reaction == .squashStretch {
                CubicKeyframe(1.25, duration: 0.12)
                CubicKeyframe(0.9, duration: 0.16)
                SpringKeyframe(1.0, duration: 0.34, spring: .bouncy)
            } else {
                LinearKeyframe(1.0, duration: 0.01)
            }
        }
    }
}

/// The transform applied to a reacting icon. Not itself `Animatable` — the
/// keyframe tracks animate its individual `Animatable` properties (`CGFloat`
/// scale/offset and `Double` rotation), so each reaction style touches only the
/// tracks it cares about and leaves the rest at their resting values.
private struct IconReactionValues {
    var scaleX: CGFloat = 1
    var scaleY: CGFloat = 1
    var rotation: Double = 0
    var offsetY: CGFloat = 0
}

/// The filter field pinned above the windows, shared by both switcher styles.
/// Input is fed in through the event tap once Cmd+F starts filtering (the panel
/// can't take key focus), so this only mirrors the current query rather than
/// being an editable field. The trailing X clears the query while keeping the
/// filter active.
struct SwitcherFilterBar: View {
    @ObservedObject var controller: SwitcherController
    /// The field's width, matched to the content below it so a long query
    /// truncates instead of widening the HUD.
    let width: CGFloat

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            if controller.filterActive {
                query
            } else {
                Text(placeholder)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if !controller.filterText.isEmpty {
                Button {
                    controller.clearFilter()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear filter")
            }
        }
        .font(.body)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(width: width, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.08))
        )
        // Accent focus ring while filtering, like a focused macOS text field, so
        // it's obvious that typing now goes into the filter.
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: 2)
                .opacity(controller.filterActive ? 1 : 0)
        )
        .animation(.easeOut(duration: 0.15), value: controller.filterActive)
        // Clicking anywhere in the bar (other than the clear button) starts
        // filtering, as Cmd+F does.
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture {
            controller.beginFilterFromClick()
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
    }

    /// The query split at the caret, with the caret drawn between the halves
    /// (or before the placeholder when empty). The text before the caret wins
    /// any space squeeze and truncates at its head, so the caret stays visible.
    private var query: some View {
        let text = controller.filterText
        let split = text.index(text.startIndex, offsetBy: min(controller.filterCursor, text.count))
        return HStack(spacing: 0) {
            Text(text[..<split])
                .foregroundStyle(Color.black)
                .lineLimit(1)
                .truncationMode(.head)
                .layoutPriority(1)
            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 1.5, height: 15)
            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(text[split...])
                    .foregroundStyle(Color.black)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    /// Placeholder for an empty query. Typing only reaches the filter after a
    /// click or Cmd+F, so the always-visible bar hints at both until then, and
    /// prompts for input once the filter has focus.
    private var placeholder: String {
        controller.filterActive ? "Type to filter…" : "Click or ⌘F to filter"
    }
}

extension View {
    /// The HUD's rounded, translucent backdrop and hairline border, shared by
    /// both switcher styles. Fixed-size so the panel fits its content exactly.
    func switcherHUDChrome() -> some View {
        background(
            VisualEffectBackground(
                material: .underWindowBackground,
                blendingMode: .behindWindow,
                cornerRadius: 20
            )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .fixedSize()
    }
}

/// A transparent, Dock-like backdrop. Uses `NSVisualEffectView` with
/// `behindWindow` blending so it blurs the desktop and windows *behind* the
/// panel (SwiftUI materials and `glassEffect` only composite an opaque slab in
/// a borderless panel). Corners are rounded at the layer level so the material
/// clips cleanly; for other outlines (the preview card's notch), pass a
/// `maskImage` instead.
struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    var cornerRadius: CGFloat = 0
    var maskImage: NSImage? = nil

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = false
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        view.maskImage = maskImage
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.layer?.cornerRadius = cornerRadius
        nsView.maskImage = maskImage
    }
}

/// The selected row's frame in the HUD's coordinates (top-left origin), or nil
/// when the selected row isn't laid out (e.g. the list is empty).
private struct SelectedRowFrameKey: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = value ?? nextValue()
    }
}

/// Y position of the switcher content's top edge within the scroll viewport.
private struct TopEdgeKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Y position of the switcher content's bottom edge within the scroll viewport.
private struct BottomEdgeKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

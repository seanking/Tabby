// Helper for scripts/raise-selftest.sh: a plain app with one window that
// stands in for "the app you're switching away from". It covers the rect given
// as arguments (x y width height, CoreGraphics top-left coordinates) and, on
// each "dev.seanking.Tabby.selftest.cover" distributed notification, orders
// its window front (the self-test then makes it the active app). Quits on "…cover.quit".
import AppKit

let args = CommandLine.arguments.dropFirst().compactMap(Double.init)
guard args.count == 4 else { fputs("usage: raise-cover x y width height\n", stderr); exit(2) }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
let window = NSWindow(
    contentRect: NSRect(x: args[0], y: primaryHeight - args[1] - args[3], width: args[2], height: args[3]),
    styleMask: [.titled], backing: .buffered, defer: false)
window.title = "Tabby raise self-test cover"
window.backgroundColor = .systemGray
@MainActor func front() {
    // Background apps can't take activation themselves (macOS 14+); the
    // self-test fronts this process with SkyLight right after posting.
    window.makeKeyAndOrderFront(nil)
    window.orderFrontRegardless()
}
let center = DistributedNotificationCenter.default()
center.addObserver(forName: .init("dev.seanking.Tabby.selftest.cover"), object: nil, queue: .main) { _ in MainActor.assumeIsolated { front() } }
center.addObserver(forName: .init("dev.seanking.Tabby.selftest.cover.quit"), object: nil, queue: .main) { _ in MainActor.assumeIsolated { app.terminate(nil) } }
MainActor.assumeIsolated { front() }
app.run()

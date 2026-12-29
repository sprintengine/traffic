import SwiftUI

/// The app's icon, which can be dragged into a list in System Settings.
struct AppToDrag: View {
    let size: CGFloat

    var body: some View {
        let app = Bundle.main.bundleURL
        Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: size, height: size)
            .onDrag { NSItemProvider(object: app as NSURL) }
            .accessibilityLabel("Traffic")
    }
}

/// Opens Full Disk Access with a small panel that stays on top of System Settings, because
/// System Settings covers the window that the icon would otherwise be dragged from.
@MainActor
final class AccessPanel {
    static let shared = AccessPanel()
    private var panel: NSPanel?
    private var following: Task<Void, Never>?

    func open() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
        let panel = panel ?? make()
        self.panel = panel
        following?.cancel()
        following = Task { [weak self] in
            var last: NSRect?, missing = 0
            // System Settings can take a few seconds to open. After that, the panel leaves when it does.
            while !Task.isCancelled, missing < (last == nil ? 40 : 4) {
                if let settings = Self.settingsWindow() {
                    missing = 0
                    if settings != last { panel.setFrameOrigin(Self.place(panel.frame.size, under: settings)) }
                    if last == nil { panel.orderFrontRegardless() }
                    last = settings
                } else {
                    missing += 1
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            if !Task.isCancelled { self?.panel?.orderOut(nil) }
        }
    }

    private func make() -> NSPanel {
        let content = NSHostingView(rootView: HStack(spacing: 14) {
            AppToDrag(size: 56)
            VStack(alignment: .leading, spacing: 3) {
                Text("Drag Traffic into the list above").font(.headline)
                Text("If it's already there, just switch it on.").foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 14).padding(.horizontal, 18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .fixedSize())
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: content.fittingSize), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentView = content
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }

    /// Below the window, or over its lower edge when there is no room on the screen.
    private static func place(_ size: NSSize, under window: NSRect) -> NSPoint {
        let screen = NSScreen.screens.first { $0.frame.intersects(window) }?.visibleFrame ?? window
        return NSPoint(x: min(max(window.midX - size.width / 2, screen.minX), screen.maxX - size.width),
                       y: max(window.minY - size.height - 10, screen.minY + 10))
    }

    /// Where the System Settings window is, measured from the bottom of the main screen.
    private static func settingsWindow() -> NSRect? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let top = NSScreen.screens.first?.frame.maxY else { return nil }
        for window in list where window[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier && window[kCGWindowLayer as String] as? Int == 0 {
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bounds), r.height > 200 else { continue }
            return NSRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height)
        }
        return nil
    }
}

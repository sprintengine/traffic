import SwiftUI
import TrafficCore

extension Kind {
    var color: Color {
        switch self {
        case .web: .pair(0x257de0, 0x338ced)
        case .live: .pair(0xf47230, 0xe76624)
        case .ssh: .pair(0x00b894, 0x00a888)
        case .messages: .pair(0xf2a600, 0xd28e05)
        case .database: .pair(0xee7fac, 0xe24d8b)
        case .screen: .pair(0x008a17, 0x0aac23)
        case .discovery: .pair(0x6a4ce2, 0x9887ef)
        case .vpn: .pair(0xec4647, 0xeb6263)
        case .other: .pair(0x9a9a9a, 0x7d7d7d)
        }
    }
}

extension Color {
    static func pair(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
}

extension Color {
    static let ground = pair(0xf0f0f4, 0x0a0a0b)
    static let card = pair(0xffffff, 0x171719)
    static let cardUnderPointer = pair(0xf8f8fb, 0x1d1d20)
    static let shade = Color(nsColor: NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return dark ? NSColor(white: 0, alpha: 0.55) : NSColor(srgbRed: 0.06, green: 0.08, blue: 0.09, alpha: 0.13)
    })
    /// The edge of a card catches light at the top and falls into shade at the bottom.
    static let lipTop = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.2) : NSColor(white: 0, alpha: 0.05)
    })
    static let lipBottom = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.06) : NSColor(white: 0, alpha: 0.17)
    })
}

extension View {
    /// Puts the view on a card that stands above the page.
    func raised(_ fill: Color = .card) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return padding(18).frame(maxWidth: .infinity, alignment: .topLeading)
            // The shadows belong to the plain shape, so new numbers on the card don't redraw them.
            .background {
                shape.fill(fill)
                    .shadow(color: .shade, radius: 1, y: 1)
                    .shadow(color: .shade, radius: 12, y: 8)
            }
            .overlay { shape.strokeBorder(LinearGradient(colors: [.lipTop, .lipBottom], startPoint: .top, endPoint: .bottom)).allowsHitTesting(false) }
            .contentShape(shape)
    }
}

func size(_ bytes: Int64) -> String {
    if bytes < 1000 { return "\(bytes) B" }
    var value = Double(bytes), unit = 0
    let units = ["B", "KB", "MB", "GB", "TB"]
    while value >= 999.5, unit < units.count - 1 { value /= 1000; unit += 1 }
    return String(format: value < 9.95 ? "%.1f %@" : "%.0f %@", value, units[unit])
}

func speed(_ bytes: Int64) -> String { size(bytes) + "/s" }

func percent(_ share: Double) -> String { String(format: share < 0.0995 ? "%.1f%%" : "%.0f%%", share * 100) }

func degrees(_ celsius: Double) -> String { String(format: "%.0f °C", celsius) }

/// In turns per minute, to the nearest ten, when the top speed is known. Otherwise as a share of it.
func fanSpeed(_ share: Double, top: Double?) -> String {
    top.map { "\((Int((share * $0 / 10).rounded()) * 10).formatted()) RPM" } ?? String(format: "%.0f%%", share * 100)
}

extension Machine {
    /// A PC only tells about its graphics card.
    var temperatureName: String { system == .windows ? "GPU temperature" : "Temperature" }
    var fanName: String { system == .windows ? "GPU fan" : "Fan" }
}

/// Memory is counted in powers of 1024, so that a 16 GB Mac says 16 GB.
func memory(_ bytes: Int64) -> String {
    let mb = Double(bytes) / 1_048_576
    return mb < 1000 ? String(format: "%.0f MB", mb) : String(format: "%.1f GB", mb / 1024)
}

/// A machine's size, such as 16 GB.
func wholeSize(_ bytes: Int64) -> String { String(format: "%.0f GB", Double(bytes) / 1_073_741_824) }

/// A bar split by kind. Its length is this item's share of the largest one.
struct KindBar: View {
    let parts: [(kind: Kind, bytes: Int64)]
    let share: Double

    var body: some View {
        GeometryReader { g in
            let total = max(1, parts.reduce(0) { $0 + $1.bytes })
            let shown = parts.filter { $0.bytes > 0 }
            let width = max(4, g.size.width * share) - CGFloat(max(0, shown.count - 1)) * 2
            HStack(spacing: 2) {
                ForEach(shown, id: \.kind) { part in
                    Rectangle().fill(part.kind.color)
                        .frame(width: max(1, width * Double(part.bytes) / Double(total)))
                        .help("\(part.kind.title): \(size(part.bytes))")
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 6)
    }
}

@MainActor enum Icons {
    private static var cache: [String: NSImage?] = [:]
    /// Nothing for an app that is only installed on another machine.
    static func icon(_ path: String) -> NSImage? {
        if let icon = cache[path] { return icon }
        // Opening a file on an external drive would make macOS show a permission pop-up.
        let external = URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix("/Volumes/")
        let icon = !external && FileManager.default.fileExists(atPath: path) ? NSWorkspace.shared.icon(forFile: path) : nil
        // A small copy, because the full icon holds every size up to 1024 pixels.
        let small = icon.map { full in
            NSImage(size: NSSize(width: 40, height: 40), flipped: false) { full.draw(in: $0); return true }
        }
        cache[path] = small
        return small
    }
}

struct AppIcon: View {
    let app: AppInfo
    let side: CGFloat

    var body: some View {
        if let path = app.bundlePath, let icon = Icons.icon(path) {
            Image(nsImage: icon).resizable().frame(width: side, height: side)
        } else {
            Image(systemName: symbol).font(.system(size: side * 0.6)).foregroundStyle(.secondary).frame(width: side, height: side)
        }
    }

    private var symbol: String {
        if app.isWhole { return "desktopcomputer" }
        if app.name == "macOS" { return "apple.logo" }
        return app.bundlePath == nil ? "terminal" : "app"
    }
}

/// Download and upload side by side, in columns that line up.
struct Amounts: View {
    let bytes: Bytes
    var format: (Int64) -> String = size
    var width: CGFloat = 70

    var body: some View {
        HStack(spacing: 4) {
            Text("↓ " + format(bytes.down)).frame(width: width, alignment: .trailing)
            Text("↑ " + format(bytes.up)).frame(width: width, alignment: .trailing)
        }
        .monospacedDigit()
        .accessibilityElement()
        .accessibilityLabel("\(format(bytes.down)) down, \(format(bytes.up)) up")
    }
}

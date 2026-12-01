import SwiftUI
import AppKit

/// All colours come from macOS system colours, so the app follows
/// the Mac's Light / Dark setting automatically.
enum Theme {
    /// App accent: macOS system green.
    static let accent = Color(nsColor: .systemGreen)
    /// MOVE mode warning colour: macOS system orange.
    static let move = Color(nsColor: .systemOrange)

    static let sidebar = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .underPageBackgroundColor
            : NSColor(white: 0.925, alpha: 1)
    })
    static let content = Color(nsColor: .windowBackgroundColor)
    static let card = Color.primary.opacity(0.045)
    static let cardHover = Color.primary.opacity(0.08)
    static let cardStroke = Color.primary.opacity(0.09)
}

extension Int64 {
    /// "64.2 GB" style text.
    var bytesText: String { Self.byteFormatter.string(fromByteCount: self) }

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false // "0 KB", not "Zero KB"
        return f
    }()
}

extension Double {
    /// "2 min 10 sec" style text for a number of seconds.
    var durationText: String {
        let secs = Swift.max(1, Int(self.rounded()))
        return Duration.seconds(secs).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }
}

/// Small round icon button used on cards (eject, pause, remove…).
struct CircleIconButton: View {
    let symbol: String
    let help: String
    var tint: Color = .secondary
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.primary.opacity(hover ? 0.16 : 0.09)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hover = $0 }
    }
}

/// Thin rounded progress / capacity bar.
struct SlimBar: View {
    let value: Double
    let color: Color
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule()
                    .fill(color)
                    .frame(width: Swift.max(value > 0 ? height : 0, geo.size.width * Swift.min(Swift.max(value, 0), 1)))
            }
        }
        .frame(height: height)
        .animation(.linear(duration: 0.12), value: value)
    }
}

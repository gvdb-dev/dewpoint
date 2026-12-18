import AppKit
import ArchiveCore
import SwiftUI

// The app's look, shared by the menu bar panel and every window: coloured icon tiles,
// soft rounded cards, coloured status dots and pills.

/// The colours of the tiles, one for each kind of thing.
enum Palette {
    static let photos = Color(red: 0.93, green: 0.38, blue: 0.47)
    static let drive = Color(red: 0.26, green: 0.56, blue: 0.96)
    static let folder = Color(red: 0.25, green: 0.69, blue: 0.72)
    static let destination = Color(red: 0.20, green: 0.36, blue: 0.62)
    static let schedule = Color(red: 0.37, green: 0.36, blue: 0.86)
    static let reminders = Color(red: 0.96, green: 0.31, blue: 0.29)
    static let lowDisk = Color(red: 0.55, green: 0.57, blue: 0.61)
    static let login = Color(red: 0.22, green: 0.73, blue: 0.40)
    static let warning = Color(red: 1.0, green: 0.58, blue: 0.0)
    static let done = Color(red: 0.20, green: 0.74, blue: 0.38)
    /// Pro's gradient, orange to pink.
    static let pro = LinearGradient(colors: [Color(red: 1.0, green: 0.62, blue: 0.20), Color(red: 0.95, green: 0.33, blue: 0.55)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing)
}

/// A coloured rounded square with a white symbol, as in System Settings. Decorative: the row
/// it sits in carries the words.
struct IconTile: View {
    let symbol: String
    let fill: AnyShapeStyle
    var size: CGFloat = 26

    init(_ symbol: String, color: Color, size: CGFloat = 26) {
        self.symbol = symbol
        self.fill = AnyShapeStyle(color.gradient)
        self.size = size
    }

    init(_ symbol: String, fill: some ShapeStyle, size: CGFloat = 26) {
        self.symbol = symbol
        self.fill = AnyShapeStyle(fill)
        self.size = size
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.12), radius: 0.5, y: 0.5)
            .frame(width: size, height: size)
            .background(fill, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .accessibilityHidden(true)
    }

    /// The tile of a source, by its scope: Photos, iCloud Drive or a folder.
    static func source(_ scope: String, size: CGFloat = 26) -> IconTile {
        if scope == "photos" { return IconTile("photo.fill", color: Palette.photos, size: size) }
        if scope == "drive" { return IconTile("icloud.fill", color: Palette.drive, size: size) }
        return IconTile("folder.fill", color: Palette.folder, size: size)
    }

    static func destination(active: Bool = true, size: CGFloat = 26) -> IconTile {
        IconTile("externaldrive.fill", color: active ? Palette.destination : .gray, size: size)
    }

    static func pro(size: CGFloat = 26) -> IconTile {
        IconTile("sparkles", fill: Palette.pro, size: size)
    }
}

/// The app's own icon, at a size. Decorative.
struct AppIcon: View {
    var size: CGFloat = 26

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A soft rounded card behind grouped content.
struct CardBackground: ViewModifier {
    var padding: CGFloat? = 12
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .padding(padding.map { EdgeInsets(top: $0, leading: $0, bottom: $0, trailing: $0) } ?? EdgeInsets())
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: shape)
            // With Increase Contrast, the card has an edge as well as a tint.
            .overlay {
                if contrast == .increased { shape.strokeBorder(.secondary, lineWidth: 1) }
            }
    }
}

extension View {
    /// On a soft rounded card; `padding: nil` for rows that pad themselves.
    func card(padding: CGFloat? = 12) -> some View {
        modifier(CardBackground(padding: padding))
    }
}

/// A titled group of rows on a card, with a note under it, as in System Settings.
struct SettingsGroup<Content: View>: View {
    var title: String?
    var footer: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 0) { content }
                .card(padding: nil)
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// One row on a card: its tile, a title and a caption under it, and its control on the right.
struct TileRow<Trailing: View>: View {
    let tile: IconTile
    let title: String
    var subtitle: String?
    @ViewBuilder var trailing: Trailing

    init(_ title: String, subtitle: String? = nil, tile: IconTile, @ViewBuilder trailing: () -> Trailing) {
        self.tile = tile
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 11) {
            tile
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .rowPadding()
    }
}

extension TileRow where Trailing == EmptyView {
    init(_ title: String, subtitle: String? = nil, tile: IconTile) {
        self.init(title, subtitle: subtitle, tile: tile) { EmptyView() }
    }
}

extension View {
    /// The inner margins of a row on a card.
    func rowPadding() -> some View {
        padding(.horizontal, 12).padding(.vertical, 9)
    }

    /// Notes, buttons and messages that belong to the row above, lined up with its title.
    func underRow(tile: CGFloat = 26) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 12 + tile + 11)
            .padding(.trailing, 12)
            .padding(.bottom, 10)
    }
}

/// The hairline between rows on a card, starting where the text starts.
struct RowDivider: View {
    var tile: CGFloat = 26

    var body: some View {
        Divider().padding(.leading, 12 + tile + 11).padding(.trailing, 12)
    }
}

/// A switch on the right of a row; its label is read by VoiceOver, not shown.
struct RowSwitch: View {
    let label: String
    let isOn: Binding<Bool>

    init(_ label: String, isOn: Binding<Bool>) {
        self.label = label
        self.isOn = isOn
    }

    var body: some View {
        Toggle(label, isOn: isOn)
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
    }
}

/// The whole app's state in a word, coloured.
struct StatePill: View {
    let state: OverallState
    /// Shows a chevron, when tapping the pill opens the problems.
    var opens = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 4) {
            Label(word, systemImage: symbol)
            if opens { Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)) }
        }
        .font(.system(size: 11.5, weight: .semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(tint.opacity(0.14), in: Capsule())
        .overlay { if contrast == .increased { Capsule().strokeBorder(tint, lineWidth: 1) } }
    }

    private var word: String {
        switch state {
        case .notSetUp: return "Not set up"
        case .caughtUp: return "All copied"
        case .copying: return "Copying"
        case .waiting: return "Waiting"
        case .needsAttention: return "Needs a look"
        }
    }

    private var symbol: String {
        switch state {
        case .notSetUp: return "drop"
        case .caughtUp: return "checkmark.circle.fill"
        case .copying: return "arrow.triangle.2.circlepath"
        case .waiting: return "moon.zzz.fill"
        case .needsAttention: return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch state {
        case .notSetUp, .waiting: return .secondary
        case .caughtUp: return .green
        case .copying: return .accentColor
        case .needsAttention: return .orange
        }
    }
}

/// A line of text with a symbol, for warnings and notes.
struct NoteLine: View {
    let symbol: String
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .font(.caption)
        .foregroundStyle(tint == .secondary ? .secondary : .primary)
    }
}

/// The green tick of something complete.
struct DoneTick: View {
    var size: CGFloat = 16

    var body: some View {
        Image(systemName: "checkmark.seal.fill")
            .font(.system(size: size))
            .foregroundStyle(.white, Palette.done)
    }
}

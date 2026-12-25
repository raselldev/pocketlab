import SwiftUI
import UIKit

/// Design tokens from `design/pocket-server.pen`. Dark values are derived; the design covers light only.
enum Theme {
    static let ground = dynamic(0xE3E8EC, 0x0E151B)
    static let surface = dynamic(0xFFFFFF, 0x1A242D)
    static let well = dynamic(0xD3DAE0, 0x2A3640)
    static let ink = dynamic(0x13202B, 0xEEF3F6)
    static let secondaryInk = dynamic(0x4A5966, 0xA3B1BD)
    static let line = dynamic(0xD5DCE2, 0x2C3843)

    // Status colors, readable on `surface` and `ground`.
    static let ok = dynamic(0x0A7A55, 0x3FBF8F)
    static let redirect = dynamic(0x1F5FC4, 0x7FB0FF)
    static let warn = dynamic(0xA85A00, 0xF0A24A)
    static let hot = dynamic(0xB83A0A, 0xFF8A5C)
    static let error = dynamic(0xC0262D, 0xFF7B7B)

    // The large server-state field. Same in light and dark; always carries white text.
    static let running = fixed(0x0B5F46)
    static let runningHot = fixed(0xB83A0A)
    static let failed = fixed(0x9E1C22)
    static let stopped = fixed(0x52606C)
    static let onState = Color.white
    static let onStateSecondary = Color.white.opacity(0.82)
    static let stateWell = Color.black.opacity(0.19)
    /// Text on the white buttons inside the state field.
    static let stateButtonInk = fixed(0x13202B)

    static let panelRadius: CGFloat = 16
    static let cardRadius: CGFloat = 12
    static let controlRadius: CGFloat = 10
    /// Keeps lines readable on iPad and in landscape.
    static let maxContentWidth: CGFloat = 640

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? uiColor(dark) : uiColor(light) })
    }

    private static func fixed(_ hex: UInt32) -> Color { Color(uiColor(hex)) }

    nonisolated private static func uiColor(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1)
    }
}

// MARK: - Shared pieces

/// Large title with an optional trailing note, fixed above scrolling content.
struct ScreenHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.largeTitle.bold())
                .foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryInk)
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .frame(maxWidth: Theme.maxContentWidth)
    }
}

extension View {
    /// White card with the standard corner radius.
    func card() -> some View {
        background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }

    /// Hairline under a row, except the last one.
    func rowDivider(_ visible: Bool) -> some View {
        overlay(alignment: .bottom) {
            if visible { Rectangle().fill(Theme.line).frame(height: 1) }
        }
    }
}

/// Copies text and briefly tells the label that it did.
struct CopyButton<Label: View>: View {
    let text: String
    @ViewBuilder var label: (_ copied: Bool) -> Label
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = text
            UIAccessibility.post(notification: .announcement, argument: "Copied")
            copied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                copied = false
            }
        } label: {
            label(copied)
        }
        .buttonStyle(.plain)
    }
}

/// A terminal command on a dark strip; tapping copies it.
struct CommandStrip: View {
    let command: String

    var body: some View {
        CopyButton(text: command) { copied in
            HStack {
                Text(command)
                    .font(.system(.subheadline, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            .foregroundStyle(Theme.surface)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .background(Theme.ink, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Copy command: \(command)")
    }
}

/// Full-width filled button.
struct FilledButtonStyle: ButtonStyle {
    var background = Theme.ink
    var foreground = Theme.surface
    var minHeight: CGFloat = 50

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background(background, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// A value above its caption, used on the state field and the project card.
struct Stat: View {
    let value: String
    let caption: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.body.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Theme.onState)
            Text(caption)
                .font(.footnote)
                .foregroundStyle(Theme.onStateSecondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

func fileSize(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowsNonnumericFormatting = false // "0 KB" rather than "Zero KB"
    return formatter.string(fromByteCount: Int64(clamping: bytes))
}

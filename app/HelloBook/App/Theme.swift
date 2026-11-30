import SwiftUI

/// "Graphite" — dark only (artifact 002).
enum Theme {
    static let background = Color(hex: 0x161616)
    static let card = Color(hex: 0x1F1F1F)
    static let input = Color(hex: 0x262626)
    static let sheet = Color(hex: 0x1C1C1C)
    static let text = Color(hex: 0xE4E1DC)
    static let secondary = Color(hex: 0xA8A49E)
    static let dim = Color(hex: 0x85817B)
    static let accent = Color(hex: 0x7FC4B8)
    static let onAccent = Color(hex: 0x161616)
    static let accentTint = Color(hex: 0x1F2B29)
    static let accentTint2 = Color(hex: 0x22332F)

    static let readingDefault: CGFloat = 21
    static let readingRange: ClosedRange<CGFloat> = 18...28
    static let lineHeight: CGFloat = 1.6
    static let sideMargin: CGFloat = 24
    static let maxColumn: CGFloat = 680          // iPad / Mac reading column

    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom("Lexend", size: size).weight(weight)
    }
    static func cover(_ size: CGFloat) -> Font { .custom("Literata", size: size).weight(.semibold) }

    /// Reading font (Lexend Light) for the text view.
    static func readingFont(_ size: CGFloat, weight: CGFloat = 300) -> PlatformFont {
        let base = PlatformFont(name: "Lexend", size: size) ?? PlatformFont.systemFont(ofSize: size)
        #if os(iOS)
        let axes = [UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [0x77676874: weight]]
        return UIFont(descriptor: base.fontDescriptor.addingAttributes(axes), size: size)
        #else
        let axes = [NSFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [0x77676874: weight]]
        return NSFont(descriptor: base.fontDescriptor.addingAttributes(axes), size: size) ?? base
        #endif
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
}

// MARK: - Glass (iOS 26 / macOS 26 "Liquid Glass"; frosted material before that)
extension View {
    /// Glass background in a shape. `tint` = a coloured (prominent) glass.
    @ViewBuilder func glass<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = true) -> some View {
        if #available(iOS 26, macOS 26, *) {
            let g: Glass = tint.map { Glass.regular.tint($0) } ?? .regular
            self.glassEffect(interactive ? g.interactive() : g, in: shape)
        } else {
            self.background {
                if let tint { shape.fill(tint) } else { shape.fill(.ultraThinMaterial) }
            }
            .overlay(shape.stroke(Color.white.opacity(tint == nil ? 0.10 : 0.18), lineWidth: 0.6))
            .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
        }
    }
}

/// Soft teal gradient used for the AI sparkle.
extension Theme {
    static let aiGradient = LinearGradient(colors: [Color(hex: 0x9BE3D6), Color(hex: 0x5FB8C9)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
}

// MARK: - Night reading
/// At night: a warm filter that takes most of the blue out of everything (text, pictures, buttons) and the
/// reader's "extra dim" black on top. Draws nothing in the daytime.
struct NightReading: ViewModifier {
    @EnvironmentObject var model: AppModel
    func body(content: Content) -> some View {
        content
            .overlay {
                if model.nightActive {
                    ZStack {
                        Color(red: 1.0, green: 0.82, blue: 0.56).blendMode(.multiply)
                        Color.black.opacity(model.nightDim)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.5), value: model.nightActive)
    }
}

extension View {
    func nightReading() -> some View { modifier(NightReading()) }
}

extension Theme {
    /// Reading dot / spoken word at night: warm gold instead of teal (teal is the bluest thing on screen).
    static let nightAccent = Color(hex: 0xE8C27A)
}

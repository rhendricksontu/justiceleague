import SwiftUI

// The Hearth: warm and homey. Cream linen background, walnut ink, ember red for
// action and a deep sage accent, with an elegant serif display face.
enum Theme {
    static let background   = Color(hex: 0xF6F0E6) // cream linen
    static let surface      = Color(hex: 0xFFFDF9) // warm white cards
    static let surfaceHi    = Color(hex: 0xEFE6D8) // subtle raised panel
    static let line         = Color(hex: 0xE2D6C4) // hairline borders

    static let ink          = Color(hex: 0x2B1E16) // walnut, headings
    static let action       = Color(hex: 0xB5462B) // ember, primary action
    static let accent       = Color(hex: 0x4F7A5A) // deep sage, links and highlights
    static let gold         = Color(hex: 0xC89B3C) // brass
    static let accentDeep   = Color(hex: 0x6B4E3D) // dark oak

    static let textPrimary  = Color(hex: 0x2B1E16)
    static let textDim      = Color(hex: 0x7A6A5C)
    static let tan          = Color(hex: 0x8A7560) // secondary labels
    static let onPrimary    = Color(hex: 0xFFFFFF) // text on ember buttons
    static let onAccent     = Color(hex: 0xFFFFFF) // text on sage buttons

    // Display face: the system serif (New York), bold.
    static func stencil(_ size: CGFloat) -> Font {
        .system(size: size * 0.86, weight: .bold, design: .serif)
    }
    static func block(_ size: CGFloat) -> Font { stencil(size) }
    static func label(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .default)
    }
}

// Section header / title. Same API as Justice League's so shared screens don't
// care which app they're in. Outlined (default) headers sit on the cream background
// with thin ember rules either side; `solid` headers sit on white cards, plain.
// `slanted` is accepted for API parity and ignored (serif titles stay upright).
struct StencilTitle: View {
    let text: String
    var size: CGFloat = 30
    var solid: Bool = false
    var slanted: Bool = true
    init(_ text: String, size: CGFloat = 30, solid: Bool = false, slanted: Bool = true) {
        self.text = text; self.size = size; self.solid = solid; self.slanted = slanted
    }

    var body: some View {
        if solid {
            label
        } else {
            HStack(spacing: size * 0.4) {
                rule
                label
                rule
            }
        }
    }

    private var label: some View {
        Text(text.titleCased)
            .font(Theme.stencil(size))
            .foregroundStyle(Theme.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    private var rule: some View {
        Capsule().fill(Theme.action.opacity(0.8))
            .frame(width: size * 0.9, height: max(1.5, size * 0.06))
    }
}

// The brand lockup used on login / splash / profile.
struct AppWordmark: View {
    var size: CGFloat = 40
    var tagline: String = "KEEPERS OF THE HOME"
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: size * 0.22) {
                Image(systemName: "flame.fill")
                    .font(.system(size: size * 0.8))
                    .foregroundStyle(LinearGradient(colors: [Theme.gold, Theme.action],
                                                    startPoint: .top, endPoint: .bottom))
                Text("The Hearth")
                    .font(.system(size: size, weight: .bold, design: .serif))
                    .foregroundStyle(Theme.ink)
            }
            HStack(spacing: 8) {
                Capsule().fill(Theme.action).frame(width: 24, height: 2)
                Text(tagline)
                    .font(Theme.label(11, weight: .semibold)).tracking(2.2)
                    .foregroundStyle(Theme.accentDeep)
                Capsule().fill(Theme.action).frame(width: 24, height: 2)
            }
        }
    }
}

private extension String {
    // Shared screens pass some titles in all caps for the Justice League style;
    // serif titles read better in title case.
    var titleCased: String {
        guard self == uppercased(), contains(where: \.isLetter) else { return self }
        return lowercased().split(separator: " ", omittingEmptySubsequences: false)
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

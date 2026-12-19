import SwiftUI

// The Hearth: soft and earthy. Rose-linen background, plum-mauve throughout and cherry
// red for warnings, errors and anything missed, with an elegant serif display face.
enum Theme {
    static let background   = Color(hex: 0xF4EEEC) // rose linen
    static let surface      = Color(hex: 0xFFFBFA) // warm white cards
    static let surfaceHi    = Color(hex: 0xEADFDC) // subtle raised panel
    static let line         = Color(hex: 0xE0D3CF) // hairline borders

    static let ink          = Color(hex: 0x2E2328) // deep plum-brown, headings
    static let action       = Color(hex: 0x9B5F72) // mauve, buttons
    static let accent       = Color(hex: 0x9B5F72) // mauve, links, tabs, chips
    static let highlight    = Color(hex: 0x9B5F72) // mauve (non-tappable accents)
    static let warning      = Color(hex: 0xD2042D) // cherry red: errors, deletes, missed
    static let gold         = Color(hex: 0xC8A98B) // soft clay gold
    static let accentDeep   = Color(hex: 0x6B4F58) // mulberry brown
    static let redLetter    = Color(hex: 0x8A0303) // blood red, words of Jesus

    static let textPrimary  = Color(hex: 0x2E2328)
    static let textDim      = Color(hex: 0x857479)
    static let tan          = Color(hex: 0x8F7C80) // secondary labels
    static let onPrimary    = Color(hex: 0xFFFFFF) // text on mauve buttons
    static let onAccent     = Color(hex: 0xFFFFFF) // text on mauve buttons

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
        Capsule().fill(Theme.highlight.opacity(0.8))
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
                Capsule().fill(Theme.highlight).frame(width: 24, height: 2)
                Text(tagline)
                    .font(Theme.label(11, weight: .semibold)).tracking(2.2)
                    .foregroundStyle(Theme.accentDeep)
                Capsule().fill(Theme.highlight).frame(width: 24, height: 2)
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

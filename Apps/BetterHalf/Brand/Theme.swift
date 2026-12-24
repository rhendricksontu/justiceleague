import SwiftUI

// Better Half: soft and earthy. Rose-linen background, plum-mauve throughout and cherry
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
// care which app they're in. Better Half titles are always a plain serif label;
// `solid` and `slanted` are accepted for API parity and ignored.
struct StencilTitle: View {
    let text: String
    var size: CGFloat = 30
    var solid: Bool = false
    var slanted: Bool = true
    init(_ text: String, size: CGFloat = 30, solid: Bool = false, slanted: Bool = true) {
        self.text = text; self.size = size; self.solid = solid; self.slanted = slanted
    }

    // Plain serif title (no rules on either side).
    var body: some View { label }

    private var label: some View {
        Text(text.titleCased)
            .font(Theme.stencil(size))
            .foregroundStyle(Theme.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
}

// The brand lockup used on login / splash / profile.
struct AppWordmark: View {
    var size: CGFloat = 40
    var tagline: String = ""   // accepted for API parity; Better Half's lockup is just the name
    var body: some View {
        // The icon's mark stacked above the name, like the app icon over its label.
        // The mark leads; the name sits quietly beneath it.
        VStack(spacing: size * 0.05) {
            Text("½")   // the "better half"
                .font(.system(size: size * 1.9, weight: .regular, design: .serif))
                .foregroundStyle(Theme.action)
                .accessibilityHidden(true)
            Text("Better Half")
                .font(.system(size: size * 0.6, weight: .medium, design: .serif))
                .tracking(size * 0.02)
                .foregroundStyle(Theme.accentDeep)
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

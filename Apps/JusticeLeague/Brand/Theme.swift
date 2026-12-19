import SwiftUI

// G.I. Joe (1983) inspired LIGHT theme. Pulls straight from the classic logo:
// bold italic condensed wordmark in near-black ink, a cyan star, the red/white/cyan
// tricolor block, and Joe red for action. Set on a light "field ops" sand background.
enum Theme {
    static let background   = Color(hex: 0xECE7DA) // light sand field
    static let surface      = Color(hex: 0xFFFFFF) // white cards
    static let surfaceHi    = Color(hex: 0xF1ECDF) // subtle raised panel
    static let line         = Color(hex: 0xD6CFBE) // hairline borders

    static let ink          = Color(hex: 0x17181C) // logo/heading near-black
    static let action       = Color(hex: 0xD2042D) // cherry red — primary action
    static let accent       = Color(hex: 0x009FCB) // Joe star blue
    static let gold         = Color(hex: 0xC1912E) // medals only
    static let accentDeep   = Color(hex: 0x4E5C2A) // military green accent
    static let highlight    = Color(hex: 0x009FCB) // same as accent (non-tappable accents)
    static let warning      = Color(hex: 0xD2042D) // same as action (errors, deletes, missed)
    static let redLetter    = Color(hex: 0xD2042D) // cherry red, words of Jesus (same as action)

    static let textPrimary  = Color(hex: 0x17181C)
    static let textDim      = Color(hex: 0x6F6A5C)
    static let tan          = Color(hex: 0x7C6F4E) // khaki secondary labels
    static let onPrimary    = Color(hex: 0xFFFFFF) // text/spinner on red buttons
    static let onAccent     = Color.black              // text on accent (Joe blue) buttons

    // Blocked display face (Anton, OFL) — the G.I. Joe logo lettering. Used for
    // every header, title and button label across the app.
    static func stencil(_ size: CGFloat) -> Font {
        .custom("Anton-Regular", size: size)
    }
    static func block(_ size: CGFloat) -> Font { stencil(size) }
    static func label(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

// Section header / title in the logo style. Default is the wordmark treatment
// (white fill, black outline) for titles on the sand background; `solid: true`
// renders plain black for headers sitting on white cards.
struct StencilTitle: View {
    let text: String
    var size: CGFloat = 30
    var solid: Bool = false
    var slanted: Bool = true
    init(_ text: String, size: CGFloat = 30, solid: Bool = false, slanted: Bool = true) {
        self.text = text; self.size = size; self.solid = solid; self.slanted = slanted
    }
    var body: some View {
        // Red flanking lines only on outlined headers (nav titles / sand background);
        // headers on white cards (solid) are slanted but without the lines.
        if solid {
            // White-card headers are upright & undecorated, matching the sign-in card.
            label
        } else {
            HStack(spacing: size * 0.35) {
                headerBar
                label.modifier(Skew(k: slanted ? 0.18 : 0))
                headerBar
            }
        }
    }

    // Outlined headers get a cyan star between words (wordmark style); white-card
    // headers (solid) render plain text with no stars.
    @ViewBuilder private var label: some View {
        let tracking = size * 0.10
        if solid {
            Text(text.uppercased())
                .font(Theme.block(size)).tracking(tracking).foregroundStyle(Theme.ink)
        } else {
            let words = text.uppercased().split(separator: " ").map(String.init)
            HStack(spacing: 0) {
                ForEach(Array(words.enumerated()), id: \.offset) { i, w in
                    if i > 0 { TitleStar(size: size * 0.82) }
                    wordView(w, tracking: tracking)
                        .padding(.leading, i > 0 ? size * 0.10 : 0)
                }
            }
        }
    }

    @ViewBuilder private func wordView(_ text: String, tracking: CGFloat) -> some View {
        if solid {
            Text(text).font(Theme.block(size)).tracking(tracking).foregroundStyle(Theme.ink)
        } else {
            OutlinedText(text: text, font: Theme.block(size),
                         width: max(1, size * 0.05), tracking: tracking)
        }
    }

    private var headerBar: some View {
        Rectangle().fill(Theme.action)
            .frame(width: size * 1.3, height: max(2, size * 0.09))
    }
}

// The red / white / cyan tricolor block from the logo.
struct TricolorBar: View {
    var width: CGFloat = 34
    var height: CGFloat = 8
    var body: some View {
        VStack(spacing: 2) {
            Capsule().fill(Theme.action)
            Capsule().fill(Color.white).overlay(Capsule().strokeBorder(Theme.line, lineWidth: 0.5))
            Capsule().fill(Theme.accent)
        }
        .frame(width: width, height: height)
    }
}

// A sharp 5-point star (miter joins keep the points crisp).
struct StarShape: Shape {
    var pointsCount: Int = 5
    var innerRatio: CGFloat = 0.40
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2
        let inner = outer * innerRatio
        let step = CGFloat.pi / CGFloat(pointsCount)
        var angle = -CGFloat.pi / 2 // first point straight up
        for i in 0 ..< pointsCount * 2 {
            let r = i.isMultiple(of: 2) ? outer : inner
            let p = CGPoint(x: c.x + cos(angle) * r, y: c.y + sin(angle) * r)
            i == 0 ? path.move(to: p) : path.addLine(to: p)
            angle += step
        }
        path.closeSubpath()
        return path
    }
}

// Cyan star with a solid black outline, matching the logo.
struct TitleStar: View {
    var size: CGFloat
    var body: some View {
        ZStack {
            StarShape().fill(Theme.accent)
            StarShape().stroke(.black, style: StrokeStyle(lineWidth: size * 0.09, lineJoin: .miter))
        }
        .frame(width: size, height: size)
    }
}

// The big brand lockup used on login / splash: "JUSTICE ★ LEAGUE".
struct AppWordmark: View {
    var size: CGFloat = 40
    var tagline: String = "REAL AMERICAN MEN"
    var body: some View {
        VStack(spacing: 8) {
            // Star gaps equal the intra-word letter spacing. "JUSTICE" already
            // carries a trailing tracking unit; "LEAGUE" has no leading one, so we
            // add matching leading padding before it.
            HStack(spacing: 0) {
                OutlinedText(text: "JUSTICE", font: Theme.block(size),
                             width: size * 0.05, tracking: size * 0.10)
                TitleStar(size: size * 0.92)
                OutlinedText(text: "LEAGUE", font: Theme.block(size),
                             width: size * 0.05, tracking: size * 0.10)
                    .padding(.leading, size * 0.10)
            }
            .modifier(Skew(k: 0.18))
            HStack(spacing: 8) {
                Rectangle().fill(Theme.action).frame(width: 28, height: 3)
                Text(tagline)
                    .font(Theme.label(11, weight: .heavy)).tracking(2).foregroundStyle(.black)
                    .modifier(Skew(k: 0.16))
                Rectangle().fill(Theme.action).frame(width: 28, height: 3)
            }
        }
    }
}

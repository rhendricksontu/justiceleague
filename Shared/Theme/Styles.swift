import SwiftUI

// A leading/trailing bar item without the iOS 26 "Liquid Glass" chip behind it,
// so the icon sits directly on the nav background. No-op styling on iOS < 26.
@ToolbarContentBuilder
func BareToolbarItem<Content: View>(_ placement: ToolbarItemPlacement,
                                    @ViewBuilder content: () -> Content) -> some ToolbarContent {
    if #available(iOS 26.0, *) {
        ToolbarItem(placement: placement) { content() }
            .sharedBackgroundVisibility(.hidden)
    } else {
        ToolbarItem(placement: placement) { content() }
    }
}

// A toolbar icon that reads as "raised" on the bare bar: black glyph + soft shadow.
struct BarIcon: View {
    let systemName: String
    init(_ systemName: String) { self.systemName = systemName }
    var body: some View {
        Image(systemName: systemName)
            .foregroundStyle(.black)
            .shadow(color: Theme.ink.opacity(0.28), radius: 2, x: 0, y: 1)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red:   Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue:  Double(hex & 0xFF) / 255
        )
    }
}

// White text with a black outline (Text has no native stroke, so we layer
// offset black copies behind a white fill).
struct OutlinedText: View {
    let text: String
    let font: Font
    var fill: Color = .white
    var stroke: Color = .black
    var width: CGFloat = 2
    var tracking: CGFloat = 0

    private var offsets: [CGSize] {
        let w = width
        return [
            CGSize(width:  w, height: 0), CGSize(width: -w, height: 0),
            CGSize(width: 0, height:  w), CGSize(width: 0, height: -w),
            CGSize(width:  w, height:  w), CGSize(width: -w, height: -w),
            CGSize(width:  w, height: -w), CGSize(width: -w, height:  w),
        ]
    }

    var body: some View {
        ZStack {
            ForEach(Array(offsets.enumerated()), id: \.offset) { _, o in
                Text(text).font(font).tracking(tracking).foregroundStyle(stroke).offset(o)
            }
            Text(text).font(font).tracking(tracking).foregroundStyle(fill)
        }
    }
}

// Horizontal shear to slant the upright block face like the italic logo.
// Top of the glyphs shifts right relative to the baseline.
struct Skew: GeometryEffect {
    var k: CGFloat = 0.2
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(a: 1, b: 0, c: -k, d: 1, tx: k * size.height, ty: 0))
    }
}

// White card with a hairline border and soft shadow on the light field. Pass a
// `background` to tint the card (e.g. green/red for a won/lost pick 'em).
struct FieldPanel<Content: View>: View {
    var background: Color = Theme.surface
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line, lineWidth: 1)
            )
            .shadow(color: Theme.ink.opacity(0.06), radius: 8, x: 0, y: 3)
    }
}

// Primary action button in the brand accent and display face.
struct ActionButtonStyle: ButtonStyle {
    var tint: Color = Theme.accent
    var fg: Color = Theme.onAccent
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.stencil(19))
            .tracking(0.5)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(tint.opacity(configuration.isPressed ? 0.8 : 1))
            .foregroundStyle(fg)
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

extension View {
    func brandBackground() -> some View {
        self.background(Theme.background.ignoresSafeArea())
    }
}

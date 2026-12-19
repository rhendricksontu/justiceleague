import SwiftUI

extension View {
    // iMessage-style bottom sheet: full height, grabber, swipe to close.
    func flyUpSheet() -> some View {
        self.presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
    }
}

// A simple wrapping row (chips flow to the next line when they run out of width).
struct FlowRow<Item: Identifiable, Content: View>: View {
    let items: [Item]
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        FlowLayout(spacing: 8, lineSpacing: 8) {
            ForEach(items) { content($0) }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                x = 0; y += lineHeight + lineSpacing; lineHeight = 0
            }
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                x = 0; y += lineHeight + lineSpacing; lineHeight = 0
            }
            sub.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
                      proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

// The small bar at the top of a sheet. Dragging the sheet down still closes it, and
// tapping the bar closes it too (iOS's own grab handle only changes the sheet's height).
struct SheetGrabber: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Capsule()
            .fill(Theme.line)
            .frame(width: 40, height: 5)
            .frame(width: 120, height: 28)     // a generous target around the small bar
            .contentShape(Rectangle())
            .onTapGesture { dismiss() }
            .accessibilityElement()
            .accessibilityLabel("Close")
            .accessibilityAddTraits(.isButton)
    }
}

// Small bold caption above a form field.
func fieldLabel(_ t: String) -> some View {
    Text(t).font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(.black)
}

extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }

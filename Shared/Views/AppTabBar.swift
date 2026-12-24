import SwiftUI
import Combine

// Custom bottom tab bar. iOS's tab bar shows at most 5 tabs on iPhone (a 6th
// collapses into "More"), so the app hides the system bar and draws this one.
// All tabs sit side by side when they fit; if they don't (e.g. large accessibility
// text), the bar scrolls sideways instead of hiding any.
struct AppTabItem: Identifiable {
    let tag: Int
    let title: String
    let icon: String
    var badge: Int = 0
    var id: Int { tag }
}

struct AppTabBar: View {
    let items: [AppTabItem]
    @Binding var selection: Int

    var body: some View {
        ViewThatFits(in: .horizontal) {
            // Fits: equal-width tabs across the bar.
            HStack(spacing: 2) {
                ForEach(items) { item in tabButton(item).frame(maxWidth: .infinity) }
            }
            // Doesn't fit: natural widths, scrollable.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(items) { item in tabButton(item).frame(minWidth: 64) }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(5)
        .modifier(TabBarBackground())
        .padding(.horizontal, 14)
        .padding(.bottom, 2)
    }

    // An SF Symbol name, or "asset:Name" for a custom template image in the app's
    // asset catalog (e.g. Better Half's praying hands).
    @ViewBuilder private func tabIcon(_ icon: String) -> some View {
        if icon.hasPrefix("asset:") {
            Image(String(icon.dropFirst(6))).renderingMode(.template)
                .resizable().scaledToFit().frame(width: 28, height: 27)
        } else {
            Image(systemName: icon).font(.system(size: 21, weight: .semibold))
        }
    }

    private func tabButton(_ item: AppTabItem) -> some View {
        let isOn = item.tag == selection
        return Button {
            if selection != item.tag { selection = item.tag }
        } label: {
            VStack(spacing: 3) {
                tabIcon(item.icon)
                    .frame(height: 26)
                    .overlay(alignment: .topTrailing) {
                        if item.badge > 0 { badge(item.badge).offset(x: 12, y: -5) }
                    }
                Text(item.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(isOn ? Theme.accent : Theme.ink)
            .padding(.vertical, 7)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .background {
                if isOn { Capsule().fill(Theme.ink.opacity(0.08)) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.badge > 0 ? "\(item.title), \(item.badge) new" : item.title)
        .accessibilityAddTraits(isOn ? [.isSelected, .isButton] : .isButton)
    }

    private func badge(_ n: Int) -> some View {
        Text(n > 99 ? "99+" : "\(n)")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(Capsule().fill(Theme.action))
            .fixedSize()
    }
}

// Liquid Glass capsule on iOS 26+, frosted material before that.
private struct TabBarBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.line.opacity(0.6), lineWidth: 0.5))
                .shadow(color: Theme.ink.opacity(0.12), radius: 10, x: 0, y: 4)
        }
    }
}

// True while the software keyboard is on screen, so the tab bar can step aside
// (like the system tab bar) instead of riding up between a text field and the keys.
@MainActor
final class KeyboardWatcher: ObservableObject {
    @Published private(set) var isVisible = false
    private var bag = Set<AnyCancellable>()

    init() {
        let nc = NotificationCenter.default
        nc.publisher(for: UIResponder.keyboardWillShowNotification)
            .sink { [weak self] _ in self?.isVisible = true }
            .store(in: &bag)
        nc.publisher(for: UIResponder.keyboardWillHideNotification)
            .sink { [weak self] _ in self?.isVisible = false }
            .store(in: &bag)
    }
}

import SwiftUI

// Opens sheets from the whole screen, on behalf of a panel inside its scrolling content.
//
// A plain `.sheet` attached to something inside a ScrollView that is itself in a sheet
// gets torn down and rebuilt by iOS whenever the environment changes: the keyboard
// moving the layout, switching apps and coming back, and so on. The rebuilt sheet starts
// blank, so a half-filled form lost everything typed. Attached to the screen, it doesn't.
//
//   ScrollView { Panel() }.hostsSheets()          // the screen, once
//   ...inside Panel: .screenSheet(item: $editor) { ... }   // instead of .sheet
//
// Use `screenSheet` for any sheet attached inside scrolling content.
@MainActor
@Observable
final class SheetHost {
    struct Sheet: Identifiable {
        let id = UUID()
        let owner: UUID
        let content: () -> AnyView
        let closed: () -> Void
    }
    var sheet: Sheet? {
        didSet { if let old = oldValue, old.id != sheet?.id { old.closed() } }
    }
    func close(owner: UUID) { if sheet?.owner == owner { sheet = nil } }
}

private struct HostsSheets: ViewModifier {
    @State private var host = SheetHost()
    func body(content: Content) -> some View {
        content
            .environment(host)
            // What opens this way can open its own the same way.
            .sheet(item: $host.sheet) { AnyView($0.content().modifier(HostsSheets())) }
    }
}

private struct ScreenSheet<Item: Identifiable, Body: View>: ViewModifier {
    @Binding var item: Item?
    @ViewBuilder let sheet: (Item) -> Body
    @Environment(SheetHost.self) private var host
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content.onChange(of: item?.id, initial: true) { _, _ in
            guard let shown = item else { host.close(owner: owner); return }
            let sheet = sheet
            host.sheet = .init(owner: owner, content: { AnyView(sheet(shown)) }, closed: {
                // Leave it alone if the panel has already moved on to another item.
                if item?.id == shown.id { item = nil }
            })
        }
    }
}

private struct Shown: Identifiable { let id = 0 }

extension View {
    /// Lets panels inside this screen open sheets from it with `screenSheet`.
    func hostsSheets() -> some View { modifier(HostsSheets()) }

    func screenSheet<Item: Identifiable, Body: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Body) -> some View {
        modifier(ScreenSheet(item: item, sheet: content))
    }

    func screenSheet<Body: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Body) -> some View {
        modifier(ScreenSheet(item: Binding<Shown?>(get: { isPresented.wrappedValue ? Shown() : nil },
                                                   set: { isPresented.wrappedValue = $0 != nil }),
                             sheet: { _ in content() }))
    }
}

import SwiftUI

// The daily prayer gate: a member can't use The Hearth on a given day until she
// has shared that day's prayer request (the women's version of the men's rule
// that trivia stays locked until the day's memo is filed).
@MainActor @Observable
final class PrayerGateModel {
    enum State { case checking, open, locked }
    var state: State = .checking
    private(set) var day = CalFmt.dayKey(Date())

    // Fail open: if the check can't reach the server, don't lock anyone out.
    func check(memberId: UUID?) async {
        guard let memberId else { state = .open; return }
        let today = CalFmt.dayKey(Date())
        if today != day { day = today }
        do {
            let mine = try await MemoService.myMemo(memberId: memberId, day: today)
            state = mine == nil ? .locked : .open
        } catch {
            if state == .checking { state = .open }
        }
    }
}

struct PrayerGateView: View {
    let day: String
    var onShared: () -> Void

    @Environment(AppState.self) private var app
    @State private var text = ""
    @State private var working = false
    @State private var errorText: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 18) {
                        AppWordmark().padding(.top, 8)
                        VStack(spacing: 8) {
                            Text("Before You Come In")
                                .font(Theme.stencil(26)).foregroundStyle(Theme.ink)
                            Text("Share today's prayer request so the ladies can lift you up. The rest of The Hearth opens once it's shared.")
                                .font(Theme.label(15, weight: .regular)).foregroundStyle(Theme.textDim)
                                .multilineTextAlignment(.center)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            fieldLabel(Copy.memoPrompt)
                            TextEditor(text: $text)
                                .focused($focused)
                                .frame(minHeight: 160)
                                .padding(10)
                                .scrollContentBackground(.hidden)
                                .background(Theme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
                                .foregroundStyle(.black)
                                .font(Theme.label(16, weight: .regular))
                            if let e = errorText {
                                Text(e).font(Theme.label(13)).foregroundStyle(Theme.warning)
                            }
                            Button { submit() } label: {
                                if working { ProgressView().tint(.white) } else { Text(Copy.saveMemo) }
                            }
                            .buttonStyle(ActionButtonStyle())
                            .disabled(working || text.trimmed.isEmpty)
                        }
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Profile stays reachable (sign out, delete account).
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
            }
        }
    }

    private func submit() {
        guard let me = app.currentMember else { return }
        working = true; errorText = nil
        Task {
            do {
                try await MemoService.submit(memberId: me.id, day: day, body: text.trimmed)
                onShared()
            } catch {
                errorText = "Couldn't share your \(Copy.memoNoun). Try again."
                working = false
            }
        }
    }
}

// Covers the whole app (tab bar included) until today's request is shared.
struct PrayerGateModifier: ViewModifier {
    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var gate = PrayerGateModel()
    var recheck: Int   // bumps (e.g. on tab change) to re-run the check

    func body(content: Content) -> some View {
        content
            .overlay {
                switch gate.state {
                case .checking:
                    Theme.background.ignoresSafeArea()
                        .overlay { ProgressView().tint(Theme.accent) }
                case .locked:
                    PrayerGateView(day: gate.day) {
                        withAnimation(.easeOut(duration: 0.25)) { gate.state = .open }
                    }
                    .transition(.opacity)
                case .open:
                    EmptyView()
                }
            }
            .task(id: "\(recheck)|\(app.currentMember?.id.uuidString ?? "")") {
                await gate.check(memberId: app.currentMember?.id)
            }
            // A new day (or a request deleted elsewhere) locks it again on return.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await gate.check(memberId: app.currentMember?.id) }
            }
    }
}

import SwiftUI
import Supabase

@MainActor
@Observable
final class MemoModel {
    var day = Date.triviaDayString()
    var memos: [ArmyMemo] = []
    var members: [Member] = []
    var loading = false

    var isToday: Bool { day == Date.triviaDayString() }

    // "Friday, October 2, 2026" for the day navigator header.
    var displayDate: String {
        guard let d = Self.dayParser.date(from: day) else { return day }
        let out = DateFormatter(); out.timeZone = Config.timeZone; out.dateFormat = "EEEE, MMMM d, yyyy"
        return out.string(from: d)
    }

    // Move the viewed day by ±1, but never into the future (today is the latest).
    func shiftDay(by days: Int) {
        guard let d = Self.dayParser.date(from: day) else { return }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = Config.timeZone
        guard let nd = cal.date(byAdding: .day, value: days, to: d) else { return }
        let newDay = Self.dayParser.string(from: nd)
        if newDay > Date.triviaDayString() { return }
        day = newDay
    }

    private static var dayParser: DateFormatter {
        let f = DateFormatter()
        f.timeZone = Config.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    func myMemo(_ memberId: UUID?) -> ArmyMemo? {
        guard let memberId else { return nil }
        return memos.first { $0.memberId == memberId }
    }

    // Active members who haven't filed today's memo yet, name-sorted.
    func notFiled() -> [Member] {
        let filed = Set(memos.map(\.memberId))
        return members.filter { !filed.contains($0.id) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func load() async {
        loading = memos.isEmpty
        async let memosReq = MemoService.memos(on: day)
        async let membersReq = GroupService.allMembers()
        let m = (try? await memosReq) ?? memos
        let mem = (try? await membersReq) ?? members.map { $0 }
        memos = m
        members = mem.filter(\.isActive)
        loading = false
    }
}

struct MemoView: View {
    @Environment(AppState.self) private var app
    @State private var model = MemoModel()
    @State private var showNotFiled = false
    @State private var showBible = false
    @State private var viewingMemo: ArmyMemo?
    @State private var composing = false

    private var meId: UUID? { app.currentMember?.id }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        dateNav
                        if model.loading {
                            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 40)
                        } else {
                            yourMemoSection
                            Divider().overlay(Theme.line).padding(.vertical, 2)
                            HStack {
                                sectionLabel(Copy.memosSection)
                                Spacer()
                                let total = model.members.count
                                if total > 0 {
                                    let filed = total - model.notFiled().count
                                    Button { showNotFiled = true } label: {
                                        Text("\(filed)/\(total) \(Copy.memoFiledSuffix)")
                                            .font(Theme.label(11, weight: .bold)).tracking(0.5)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 8).padding(.vertical, 3)
                                            .background(filed < total ? Theme.action : Avatars.badgeGreen)
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            let others = model.memos.filter { $0.memberId != meId }
                            ForEach(others) { memoCard($0) }
                        }
                    }
                    .padding(20)
                }
                .refreshable { await model.load() }
            }
            .reservesTabBar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle(Copy.memosTitle, size: 20) }
                // Quick access to Scripture next to the prayer requests (same as the Bible tab).
                BareToolbarItem(.topBarTrailing) {
                    Button { showBible = true } label: { BarIcon("book.fill") }
                        .accessibilityLabel("Open the Bible")
                }
            }
            .sheet(isPresented: $showBible) { BibleBrowserView().flyUpSheet() }
            .task { await model.load() }
            #if DEBUG
            .task {
                if ProcessInfo.processInfo.environment["OPEN_MY_MEMO"] != nil {
                    try? await Task.sleep(for: .milliseconds(900))
                    viewingMemo = model.memos.first { $0.memberId == meId } ?? model.memos.first
                }
            }
            #endif
            .sheet(isPresented: $composing) {
                if let me = app.currentMember {
                    ArmyMemoComposerSheet(day: model.day, editor: me,
                                          onSubmitted: { Task { await model.load() } })
                        .flyUpSheet()
                }
            }
            .sheet(isPresented: $showNotFiled) {
                NotFiledSheet(members: model.notFiled()).flyUpSheet()
            }
            .sheet(item: $viewingMemo) { memo in
                // Memo + its comment thread. Own memo also gets Edit/Delete inside.
                MemoDetailView(memo: memo,
                               editor: memo.memberId == meId ? app.currentMember : nil,
                               onMemoChanged: { Task { await model.load() } })
                    .flyUpSheet()
            }
        }
    }

    // Day navigator — left always goes back; right returns toward today and is hidden
    // once you're on today (the latest day).
    private var dateNav: some View {
        HStack(spacing: 14) {
            Button { go(-1) } label: {
                Image(systemName: "chevron.left").font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.accent)
            }
            Text(model.displayDate).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
            Button { go(1) } label: {
                Image(systemName: "chevron.right").font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.accent)
            }
            .opacity(model.isToday ? 0 : 1)
            .disabled(model.isToday)
        }
        .frame(maxWidth: .infinity)
    }

    private func go(_ days: Int) {
        model.shiftDay(by: days)
        Task { await model.load() }
    }

    @ViewBuilder private var yourMemoSection: some View {
        if let mine = model.myMemo(meId) {
            VStack(alignment: .leading, spacing: 8) {
                sectionLabel(Copy.yourMemoSection)
                Button { viewingMemo = mine } label: {
                    FieldPanel(background: Theme.accent.opacity(0.10)) {
                        HStack(spacing: 12) {
                            LabeledAvatar(avatarId: mine.avatar, size: 34, nameSize: 10, memberId: mine.memberId)
                            Text(mine.name).font(Theme.label(15, weight: .bold)).foregroundStyle(.black)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.textDim)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        #if !JUSTICE_LEAGUE
        // Better Half has no trivia, so today's request is shared right from the board.
        // (Justice League memos are filed through the trivia gate instead.)
        if model.myMemo(meId) == nil, model.isToday, app.currentMember != nil {
            Button { composing = true } label: {
                Text("Share Prayer Request")
            }
            .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
        }
        #endif
    }

    private func memoCard(_ memo: ArmyMemo) -> some View {
        Button { viewingMemo = memo } label: {
            FieldPanel {
                HStack(spacing: 10) {
                    AvatarBadge(avatar: Avatars.find(memo.avatar), size: 34, memberId: memo.memberId)
                    Text(memo.name).font(Theme.label(15, weight: .bold)).foregroundStyle(.black)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.textDim)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(Theme.label(12, weight: .bold)).tracking(1.5)
            .foregroundStyle(Theme.textDim)
    }
}

// The single League Memo modal: read-only when viewing someone else's memo (editor == nil),
// editable with Save / Delete when it's your own (or filing a new one).
struct ArmyMemoComposerSheet: View {
    let day: String
    var memo: ArmyMemo?           // existing memo being viewed/edited (nil = filing new)
    var editor: Member?           // the current member when editable; nil = read-only view
    var gateMessage: String?      // shown at top when this is a required gate (answer / post)
    var onSubmitted: () -> Void = {}
    var onDeleted: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var working = false
    @State private var errorText: String?
    enum Field: Hashable { case body }
    @FocusState private var focus: Field?

    private var isEditable: Bool { editor != nil }

    init(day: String, memo: ArmyMemo? = nil, editor: Member? = nil, gateMessage: String? = nil,
         onSubmitted: @escaping () -> Void = {}, onDeleted: @escaping () -> Void = {}) {
        self.day = day
        self.memo = memo
        self.editor = editor
        self.gateMessage = gateMessage
        self.onSubmitted = onSubmitted
        self.onDeleted = onDeleted
        _text = State(initialValue: memo?.body ?? "")
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        // Read-only: whose memo this is.
                        if !isEditable, let memo {
                            HStack(spacing: 12) {
                                LabeledAvatar(avatarId: memo.avatar, size: 44, nameSize: 11, memberId: memo.memberId)
                                Text(memo.name).font(Theme.label(18, weight: .bold)).foregroundStyle(.black)
                                Spacer()
                            }
                        }
                        if let gateMessage {
                            Text(gateMessage)
                                .font(Theme.label(14)).foregroundStyle(Theme.warning)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        fieldLabel(Copy.memoPrompt)

                        if isEditable {
                            TextEditor(text: $text)
                                .frame(minHeight: 160)
                                .padding(10)
                                .scrollContentBackground(.hidden)
                                .background(Theme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
                                .foregroundStyle(.black)
                                .font(Theme.label(16, weight: .regular))
                                .focused($focus, equals: .body)
                            if let e = errorText {
                                Text(e).font(Theme.label(13)).foregroundStyle(Theme.warning)
                            }
                            Button { submit() } label: {
                                if working { ProgressView().tint(.black) } else { Text(Copy.saveMemo) }
                            }
                            .buttonStyle(ActionButtonStyle())
                            .disabled(working || text.trimmed.isEmpty)
                            if memo != nil {
                                Button { deleteMemo() } label: { Text(Copy.deleteMemo) }
                                    .buttonStyle(ActionButtonStyle(tint: Theme.warning, fg: Theme.onPrimary))
                                    .disabled(working)
                            }
                        } else {
                            Text(memo?.body ?? "")
                                .font(Theme.label(16, weight: .regular)).foregroundStyle(.black)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(Theme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
                        }
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle(Copy.memoTitle, size: 20) }
            }
            .formKeyboardBar($focus, order: [Field.body])
            .task {   // Filing a new one starts with the keyboard up.
                guard isEditable, memo == nil else { return }
                try? await Task.sleep(for: .milliseconds(450))
                focus = .body
            }
        }
    }

    private func submit() {
        guard let editor else { return }
        working = true
        Task {
            do {
                try await MemoService.submit(memberId: editor.id, day: day, body: text.trimmed)
                onSubmitted(); dismiss()
            } catch {
                errorText = "Couldn't save \(Copy.memoNoun). Try again."; working = false
            }
        }
    }

    private func deleteMemo() {
        guard let editor else { return }
        working = true
        Task {
            do {
                try await MemoService.delete(memberId: editor.id, day: day)
                onDeleted(); dismiss()
            } catch {
                errorText = "Couldn't delete \(Copy.memoNoun). Try again."; working = false
            }
        }
    }
}

// Who still hasn't filed today's memo — opened from the "{filed}/{total} FILED" pill.
struct NotFiledSheet: View {
    let members: [Member]

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 12) {
                        if members.isEmpty {
                            Text(Copy.allMemosFiled)
                                .font(Theme.label(15)).foregroundStyle(.black)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            ForEach(members, id: \.id) { m in
                                HStack(spacing: 12) {
                                    AvatarBadge(avatar: Avatars.find(m.avatar), size: 40, memberId: m.id)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(m.displayName)
                                            .font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                                        if let joe = Avatars.find(m.avatar) {
                                            Text(joe.name).font(Theme.label(12)).foregroundStyle(Theme.textDim)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
                            }
                        }
                    }
                    .padding(20)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle(Copy.missingMemoTitle, size: 20) }
            }
        }
    }
}

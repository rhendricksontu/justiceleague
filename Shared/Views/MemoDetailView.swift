import SwiftUI
import Supabase

// Comments + reactions for one memo. Reloads on any realtime change (small group,
// so a reload-on-change is simpler and plenty fast).
@MainActor
@Observable
final class MemoThreadModel {
    let memoId: UUID
    var comments: [MemoComment] = []
    var reactionMap: [UUID: [MessageReaction]] = [:]   // comment id → reactions
    var memoReactions: [MessageReaction] = []          // reactions on the memo itself
    var loading = true

    private var channel: RealtimeChannelV2?
    private var listenTask: Task<Void, Never>?
    private var db: SupabaseClient { SupabaseManager.client }

    init(memoId: UUID) { self.memoId = memoId }

    func myReaction(_ commentId: UUID, _ memberId: UUID?) -> String? {
        guard let memberId else { return nil }
        return reactionMap[commentId]?.first { $0.memberId == memberId }?.emoji
    }

    func myMemoReaction(_ memberId: UUID?) -> String? {
        guard let memberId else { return nil }
        return memoReactions.first { $0.memberId == memberId }?.emoji
    }

    func load() async {
        // Load each piece independently so a hiccup in one doesn't blank the others.
        if let cs = try? await MemoCommentService.comments(memoId: memoId) {
            comments = cs
            if let rs = try? await MemoCommentService.reactions(commentIds: cs.map(\.id)) {
                reactionMap = Dictionary(grouping: rs, by: \.messageId)
            }
        }
        if let mr = try? await MemoCommentService.memoReactions(memoId: memoId) {
            memoReactions = mr
        }
        loading = false
    }

    func reactMemo(emoji: String, from member: Member) async {
        if myMemoReaction(member.id) == emoji { await removeMemoReaction(from: member); return }
        memoReactions = memoReactions.filter { $0.memberId != member.id }
        memoReactions.append(MessageReaction(messageId: memoId, memberId: member.id, emoji: emoji))
        try? await MemoCommentService.setMemoReaction(memoId: memoId, memberId: member.id, emoji: emoji)
    }

    func removeMemoReaction(from member: Member) async {
        memoReactions = memoReactions.filter { $0.memberId != member.id }
        try? await MemoCommentService.removeMemoReaction(memoId: memoId, memberId: member.id)
    }

    func send(body: String, from member: Member) async {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let id = UUID()
        comments.append(MemoComment(id: id, memoId: memoId, memberId: member.id, body: trimmed,
                                    createdAt: Date(), editedAt: nil,
                                    member: .init(displayName: member.displayName, avatar: member.avatar)))
        do { try await MemoCommentService.send(id: id, memoId: memoId, memberId: member.id, body: trimmed) }
        catch { comments.removeAll { $0.id == id } }
    }

    func delete(_ comment: MemoComment) async {
        comments.removeAll { $0.id == comment.id }
        reactionMap[comment.id] = nil
        try? await MemoCommentService.delete(id: comment.id)
    }

    func react(_ commentId: UUID, emoji: String, from member: Member) async {
        if myReaction(commentId, member.id) == emoji {
            await removeReaction(commentId, from: member); return
        }
        var arr = reactionMap[commentId]?.filter { $0.memberId != member.id } ?? []
        arr.append(MessageReaction(messageId: commentId, memberId: member.id, emoji: emoji))
        reactionMap[commentId] = arr
        try? await MemoCommentService.setReaction(commentId: commentId, memberId: member.id, emoji: emoji)
    }

    func removeReaction(_ commentId: UUID, from member: Member) async {
        reactionMap[commentId] = reactionMap[commentId]?.filter { $0.memberId != member.id }
        try? await MemoCommentService.removeReaction(commentId: commentId, memberId: member.id)
    }

    func subscribe() async {
        let ch = db.channel("memo:\(memoId.uuidString)")
        let cIns = ch.postgresChange(InsertAction.self, schema: "public", table: "memo_comments")
        let cUpd = ch.postgresChange(UpdateAction.self, schema: "public", table: "memo_comments")
        let cDel = ch.postgresChange(DeleteAction.self, schema: "public", table: "memo_comments")
        let rIns = ch.postgresChange(InsertAction.self, schema: "public", table: "memo_comment_reactions")
        let rUpd = ch.postgresChange(UpdateAction.self, schema: "public", table: "memo_comment_reactions")
        let rDel = ch.postgresChange(DeleteAction.self, schema: "public", table: "memo_comment_reactions")
        let mIns = ch.postgresChange(InsertAction.self, schema: "public", table: "memo_reactions")
        let mUpd = ch.postgresChange(UpdateAction.self, schema: "public", table: "memo_reactions")
        let mDel = ch.postgresChange(DeleteAction.self, schema: "public", table: "memo_reactions")
        try? await ch.subscribeWithError()
        channel = ch
        listenTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in cIns { await self?.load() } }
                group.addTask { for await _ in cUpd { await self?.load() } }
                group.addTask { for await _ in cDel { await self?.load() } }
                group.addTask { for await _ in rIns { await self?.load() } }
                group.addTask { for await _ in rUpd { await self?.load() } }
                group.addTask { for await _ in rDel { await self?.load() } }
                group.addTask { for await _ in mIns { await self?.load() } }
                group.addTask { for await _ in mUpd { await self?.load() } }
                group.addTask { for await _ in mDel { await self?.load() } }
            }
        }
    }

    func stop() {
        listenTask?.cancel(); listenTask = nil
        if let channel { Task { await channel.unsubscribe() } }
        channel = nil
    }
}

struct MemoDetailView: View {
    let memo: ArmyMemo
    var editor: Member?              // present when it's the viewer's own memo
    var onMemoChanged: () -> Void = {}

    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var thread: MemoThreadModel
    @State private var draft = ""
    @State private var showEdit = false
    @State private var reactingTo: MemoComment?
    @State private var reactingToMemo = false
    @FocusState private var composerFocused: Bool

    private let tapbacks = ["❤️", "👍", "👎", "🙏", "😂", "‼️"]
    private var meId: UUID? { app.currentMember?.id }

    init(memo: ArmyMemo, editor: Member? = nil, onMemoChanged: @escaping () -> Void = {}) {
        self.memo = memo
        self.editor = editor
        self.onMemoChanged = onMemoChanged
        _thread = State(wrappedValue: MemoThreadModel(memoId: memo.id))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            memoHeader
                            Divider().overlay(Theme.line)
                            Text("COMMENTS").font(Theme.label(12, weight: .bold)).tracking(1.5)
                                .foregroundStyle(Theme.textDim)
                            if thread.loading && thread.comments.isEmpty {
                                ProgressView().tint(Theme.accent).frame(maxWidth: .infinity)
                            } else if thread.comments.isEmpty {
                                Text("No comments yet. Be the first to weigh in.")
                                    .font(Theme.label(14)).foregroundStyle(Theme.textDim)
                            } else {
                                ForEach(thread.comments) { commentRow($0) }
                            }
                        }
                        .padding(20)
                    }
                    composerBar
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle(Copy.memoTitle, size: 20) }
            }
            .task { await thread.load() }
            .task { await thread.subscribe() }
            .onDisappear { thread.stop() }
            .sheet(isPresented: $showEdit) {
                if let editor {
                    ArmyMemoComposerSheet(day: memo.memoDate, memo: memo, editor: editor,
                                          onSubmitted: { onMemoChanged(); dismiss() },
                                          onDeleted: { onMemoChanged(); dismiss() })
                        .flyUpSheet()
                }
            }
        }
    }

    private var memoHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                LabeledAvatar(avatarId: memo.avatar, size: 44, nameSize: 11, memberId: memo.memberId)
                Text(memo.name).font(Theme.label(18, weight: .bold)).foregroundStyle(.black)
                Spacer()
                if editor != nil {
                    Button("Edit") { showEdit = true }
                        .font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.accent)
                }
            }
            Text(memo.body).font(Theme.label(16, weight: .regular)).foregroundStyle(.black)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 12))
                .onLongPressGesture { reactingToMemo = true }
                .popover(isPresented: $reactingToMemo) {
                    tapbackBar(selected: thread.myMemoReaction(meId), onPick: { e in
                        if let me = app.currentMember { Task { await thread.reactMemo(emoji: e, from: me) } }
                        reactingToMemo = false
                    }).presentationCompactAdaptation(.popover)
                }
            if !thread.memoReactions.isEmpty {
                ReactionBadges(reactions: thread.memoReactions, myMemberId: meId)
            }
        }
    }

    private func commentRow(_ c: MemoComment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            AvatarBadge(avatar: Avatars.find(c.avatar), size: 30, memberId: c.memberId)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(c.name).font(Theme.label(13, weight: .bold)).foregroundStyle(.black)
                    Text(timeLabel(c.createdAt)).font(Theme.label(11)).foregroundStyle(Theme.textDim)
                }
                Text(c.body).font(Theme.label(15, weight: .regular)).foregroundStyle(.black)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let rs = thread.reactionMap[c.id], !rs.isEmpty {
                    ReactionBadges(reactions: rs, myMemberId: meId)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onLongPressGesture { reactingTo = c }
        .popover(isPresented: Binding(get: { reactingTo?.id == c.id },
                                      set: { if !$0 { reactingTo = nil } })) {
            tapbackBar(selected: thread.myReaction(c.id, meId),
                       onPick: { e in
                           if let me = app.currentMember { Task { await thread.react(c.id, emoji: e, from: me) } }
                           reactingTo = nil
                       },
                       onDelete: c.memberId == meId ? { Task { await thread.delete(c) }; reactingTo = nil } : nil)
                .presentationCompactAdaptation(.popover)
        }
    }

    // Horizontal tapback bar (iMessage-style), shown on long-press. Reused for memos
    // and comments; an optional trash action appears for your own items.
    private func tapbackBar(selected: String?, onPick: @escaping (String) -> Void,
                            onDelete: (() -> Void)? = nil) -> some View {
        HStack(spacing: 10) {
            ForEach(tapbacks, id: \.self) { e in
                Button { onPick(e) } label: {
                    Text(e).font(.system(size: 26))
                        .padding(6)
                        .background(selected == e ? Theme.accent.opacity(0.25) : .clear)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            if let onDelete {
                Divider().frame(height: 26)
                Button { onDelete() } label: {
                    Image(systemName: "trash").font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.warning).padding(6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var composerBar: some View {
        HStack(spacing: 10) {
            TextField("Add a comment…", text: $draft, axis: .vertical)
                .font(Theme.label(15, weight: .regular))
                .foregroundStyle(.black)
                .lineLimit(1...4)
                .focused($composerFocused)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Theme.surfaceHi)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.line, lineWidth: 1))
            Button {
                guard let me = app.currentMember else { return }
                let body = draft
                draft = ""
                Task { await thread.send(body: body, from: me) }
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                    .foregroundStyle(draft.trimmed.isEmpty ? Theme.textDim : Theme.accent)
            }
            .disabled(draft.trimmed.isEmpty)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Theme.background)
        .overlay(Divider().overlay(Theme.line), alignment: .top)
    }

    private func timeLabel(_ d: Date) -> String {
        let f = DateFormatter(); f.timeZone = Config.timeZone
        if Calendar.current.isDateInToday(d) { f.dateFormat = "h:mm a" }
        else { f.dateFormat = "MMM d, h:mm a" }
        return f.string(from: d)
    }
}

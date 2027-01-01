import SwiftUI
import Supabase
import PhotosUI
import UIKit
import AVKit
import AVFoundation
import CryptoKit
import ImageIO
import ImageIO
import UniformTypeIdentifiers
import QuickLook

// Records a voice message to a temp .m4a file.
@MainActor
@Observable
final class VoiceRecorder {
    var isRecording = false
    private var recorder: AVAudioRecorder?
    private(set) var fileURL: URL?

    var currentTime: TimeInterval { recorder?.currentTime ?? 0 }

    func requestPermissionAndStart() async -> Bool {
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else { return false }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default)
        try? session.setActive(true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
        ]
        guard let rec = try? AVAudioRecorder(url: url, settings: settings) else { return false }
        recorder = rec
        fileURL = url
        rec.record()
        isRecording = true
        return true
    }

    @discardableResult
    func stop() -> Data? {
        recorder?.stop()
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        guard let url = fileURL else { return nil }
        return try? Data(contentsOf: url)
    }

    func cancel() {
        recorder?.stop()
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        if let url = fileURL { try? FileManager.default.removeItem(at: url) }
        fileURL = nil
    }
}

@MainActor
@Observable
final class ChatModel {
    var messages: [ChatMessage] = []
    var reactionMap: [UUID: [MessageReaction]] = [:]
    var typingMembers: [UUID: String] = [:]
    var blocked: Set<UUID> = []
    var currentMemberId: UUID?
    var loading = true
    var loadingOlder = false
    var hasMoreOlder = true
    var connected = true        // drives the "Connecting…" banner
    var uploadProgress: [UUID: Double] = [:]   // per-attachment upload progress (0…1)
    var errorText: String?

    // Attachments awaiting (or retrying) upload, keyed by their temp bubble id.
    private var pendingUploads: [UUID: (att: OutgoingAttachment, caption: String)] = [:]
    // Set once realtime has connected, so we only surface drops (and gap-fill) after
    // a working connection existed — never during the initial connect.
    private var hasConnectedOnce = false

    // Gentle spring used when a single new message lands, so it eases in rather
    // than snapping. Only individual appends are wrapped in this — never the bulk
    // initial load or prepended history.
    static let insertAnimation: Animation = .spring(response: 0.32, dampingFraction: 0.86)

    private let pageSize = 40
    private var roster: [UUID: Member] = [:]
    private var typingSeq: [UUID: Int] = [:]
    private var channel: RealtimeChannelV2?
    private var listenTask: Task<Void, Never>?
    private var db: SupabaseClient { SupabaseManager.client }

    func start() async {
        // Show the last cached page instantly, then refresh from the network.
        if messages.isEmpty {
            let cached = ChatCache.load()
            if !cached.isEmpty { messages = cached; loading = false }
        }
        // The roster, block list, messages, and read receipts are independent,
        // so fetch them concurrently instead of one after another.
        async let roster: Void = loadRoster()
        async let blocked: Void = reloadBlocked()
        async let msgs: Void = load()
        _ = await (roster, blocked, msgs)
        // Reactions are scoped to the loaded messages, so they come after load().
        await reloadReactions()
        await resumeOutbox()
        await subscribe()
    }

    // Restore any sends that never confirmed before the app was last closed, and
    // re-attempt delivery. Already-delivered entries (killed after the insert) are
    // reconciled away instead of re-sent, thanks to the client-generated ids.
    private func resumeOutbox() async {
        let entries = ChatOutbox.all().sorted { $0.createdAt < $1.createdAt }
        for entry in entries {
            if messages.contains(where: { $0.id == entry.id }) { ChatOutbox.remove(entry.id); continue }
            if (try? await GroupService.messageExists(id: entry.id)) == true { ChatOutbox.remove(entry.id); continue }
            guard let member = roster[entry.memberId] else { continue }   // retry next launch
            let sender = ChatMessage.Sender(displayName: member.displayName, avatar: member.avatar)
            if entry.isAttachment {
                guard let data = entry.attachmentDataFile.flatMap(ChatOutbox.attachmentData) else {
                    ChatOutbox.remove(entry.id); continue
                }
                let kind = AttachmentKind(rawValue: entry.attachmentKind ?? "") ?? .file
                let token = entry.id.uuidString
                if kind == .image || kind == .gif, let img = UIImage(data: data) { LocalMediaStore.set(img, for: token) }
                pendingUploads[entry.id] = (
                    OutgoingAttachment(data: data, kind: kind, ext: entry.attachmentExt ?? "bin",
                                       mime: entry.attachmentMime ?? "application/octet-stream",
                                       name: entry.attachmentName, width: entry.attachmentWidth,
                                       height: entry.attachmentHeight),
                    entry.body ?? "")
                appendResumed(ChatMessage(
                    id: entry.id, memberId: entry.memberId, body: entry.body,
                    attachmentPath: LocalMediaStore.scheme + token, attachmentKind: kind,
                    attachmentName: entry.attachmentName, attachmentMime: entry.attachmentMime,
                    attachmentWidth: entry.attachmentWidth, attachmentHeight: entry.attachmentHeight,
                    replyTo: nil, editedAt: nil, createdAt: entry.createdAt,
                    member: sender, kind: "user", meta: nil, sendState: .sending))
                await deliverAttachment(entry.id)
            } else {
                appendResumed(ChatMessage(
                    id: entry.id, memberId: entry.memberId, body: entry.body,
                    attachmentPath: nil, attachmentKind: nil, attachmentName: nil, attachmentMime: nil,
                    attachmentWidth: nil, attachmentHeight: nil, replyTo: entry.replyTo,
                    editedAt: nil, createdAt: entry.createdAt,
                    member: sender, kind: "user", meta: nil, sendState: .sending))
                await deliver(entry.id)
            }
        }
    }

    private func appendResumed(_ temp: ChatMessage) {
        guard !messages.contains(where: { $0.id == temp.id }) else { return }
        messages.append(temp)
        messages.sort { $0.createdAt < $1.createdAt }
    }

    func reloadBlocked() async {
        blocked = Set((try? await GroupService.blockedMembers()) ?? [])
    }

    func block(_ memberId: UUID) async {
        guard let me = currentMemberId else { return }
        try? await GroupService.blockMember(blocker: me, blocked: memberId)
        blocked.insert(memberId)
    }

    func report(_ message: ChatMessage) async {
        guard let me = currentMemberId else { return }
        try? await GroupService.reportMessage(messageId: message.id, reporter: me, reason: "Reported from chat")
    }

    func sendTyping(name: String) {
        guard let id = currentMemberId, let channel else { return }
        Task {
            await channel.broadcast(event: "typing",
                                    message: ["member_id": .string(id.uuidString), "name": .string(name)])
        }
    }

    private func handleTyping(_ payload: [String: AnyJSON]) {
        guard let idStr = payload["member_id"]?.stringValue, let id = UUID(uuidString: idStr),
              let name = payload["name"]?.stringValue, id != currentMemberId else { return }
        typingMembers[id] = name
        let seq = (typingSeq[id] ?? 0) + 1
        typingSeq[id] = seq
        Task {
            try? await Task.sleep(for: .seconds(4))
            if typingSeq[id] == seq { typingMembers[id] = nil }
        }
    }

    func messageByID(_ id: UUID?) -> ChatMessage? {
        guard let id else { return nil }
        return messages.first { $0.id == id }
    }

    // The roster member behind an id (for showing who reacted).
    func member(_ id: UUID) -> Member? { roster[id] }

    // The roster member with a given display name (trivia cards carry the name, not
    // the id, so this lets an "Answered" card show that member's avatar).
    func member(named name: String) -> Member? { roster.values.first { $0.displayName == name } }

    func stop() {
        listenTask?.cancel()
        listenTask = nil
        if let channel { Task { await db.removeChannel(channel) } }
        channel = nil
    }

    private func loadRoster() async {
        let members = (try? await GroupService.allMembers()) ?? []
        roster = Dictionary(uniqueKeysWithValues: members.map { ($0.id, $0) })
    }

    func load() async {
        do {
            let page = try await GroupService.messages(limit: pageSize)
            messages = page
            hasMoreOlder = page.count == pageSize
            errorText = nil
            ChatCache.save(page)
            prefetchMedia(in: page)
        } catch {
            errorText = "Couldn't load the chat."
        }
        loading = false
    }

    // Warm the on-disk media cache for the image/GIF attachments in a set of
    // messages, so scrolling to them is instant.
    private func prefetchMedia(in msgs: [ChatMessage]) {
        var bytePaths: [String] = []
        var posterPaths: [String] = []
        for m in msgs {
            guard let path = m.attachmentPath, !path.hasPrefix(LocalMediaStore.scheme) else { continue }
            switch m.attachmentKind {
            case .image, .gif: bytePaths.append(path)
            case .video:       posterPaths.append(path)
            default:           break
            }
        }
        if !bytePaths.isEmpty { MediaPrefetch.prefetch(bytePaths) }
        if !posterPaths.isEmpty { MediaPrefetch.prefetchPosters(posterPaths) }
    }

    // Load the next page of older messages (triggered by scrolling to the top).
    func loadOlder() async {
        guard hasMoreOlder, !loadingOlder, let oldest = messages.first else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        let older = (try? await GroupService.messages(limit: pageSize, before: oldest.createdAt)) ?? []
        let existing = Set(messages.map(\.id))
        let fresh = older.filter { !existing.contains($0.id) }
        guard !fresh.isEmpty else { hasMoreOlder = false; return }
        messages.insert(contentsOf: fresh, at: 0)
        hasMoreOlder = older.count == pageSize
        prefetchMedia(in: fresh)
        // Merge in reactions for just the newly loaded page.
        let newReactions = (try? await GroupService.reactions(for: fresh.map(\.id))) ?? []
        for (mid, rs) in Dictionary(grouping: newReactions, by: { $0.messageId }) {
            reactionMap[mid] = rs
        }
    }

    // Refresh the currently-loaded window (after a realtime edit/delete) so
    // pagination isn't reset back to only the newest page.
    func reload() async {
        let count = max(pageSize, messages.count)
        if let page = try? await GroupService.messages(limit: count) {
            messages = page
            hasMoreOlder = page.count == count
            ChatCache.save(Array(page.suffix(pageSize)))   // cache just the newest page
        }
        await reloadReactions()
    }

    // Reflects realtime connection changes. The banner only appears after an
    // established connection drops (never during the first connect), and a reconnect
    // triggers a gap-fill for anything that arrived while we were offline.
    private func onRealtimeStatus(connected isUp: Bool) {
        if isUp {
            let reconnected = hasConnectedOnce && !connected
            hasConnectedOnce = true
            withAnimation(.easeInOut(duration: 0.25)) { connected = true }
            if reconnected { Task { await fillGap() } }
        } else if hasConnectedOnce {
            withAnimation(.easeInOut(duration: 0.25)) { connected = false }
        }
    }

    // Merge in any messages we missed during a disconnect, without disturbing the
    // rest of the window (or any in-flight optimistic bubbles).
    private func fillGap() async {
        guard let page = try? await GroupService.messages(limit: pageSize) else { return }
        let existing = Set(messages.map(\.id))
        let missing = page.filter { !existing.contains($0.id) }
        guard !missing.isEmpty else { return }
        withAnimation(Self.insertAnimation) {
            messages.append(contentsOf: missing)
            messages.sort { $0.createdAt < $1.createdAt }
        }
        prefetchMedia(in: missing)
        await reloadReactions()
    }

    private func subscribe() async {
        let channel = db.channel("public:chat")
        self.channel = channel
        let inserts = channel.postgresChange(InsertAction.self, schema: "public", table: "messages")
        let updates = channel.postgresChange(UpdateAction.self, schema: "public", table: "messages")
        let deletes = channel.postgresChange(DeleteAction.self, schema: "public", table: "messages")
        let reactIns = channel.postgresChange(InsertAction.self, schema: "public", table: "message_reactions")
        let reactUpd = channel.postgresChange(UpdateAction.self, schema: "public", table: "message_reactions")
        let reactDel = channel.postgresChange(DeleteAction.self, schema: "public", table: "message_reactions")
        let typing = channel.broadcastStream(event: "typing")
        try? await channel.subscribeWithError()
        hasConnectedOnce = true   // subscribe() resolving means the socket connected
        listenTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                // Watch the realtime socket so we can surface drops and, on reconnect,
                // pull in any messages missed while offline.
                group.addTask {
                    for await status in SupabaseManager.client.realtimeV2.statusChange {
                        let isUp: Bool
                        if case .connected = status { isUp = true } else { isUp = false }
                        await self?.onRealtimeStatus(connected: isUp)
                    }
                }
                group.addTask {
                    for await change in inserts {
                        if let row = try? change.decodeRecord(as: RealtimeMessageRow.self, decoder: JSONDecoder()) {
                            await self?.append(row)
                        }
                    }
                }
                group.addTask {
                    for await change in updates {
                        if let row = try? change.decodeRecord(as: RealtimeMessageRow.self, decoder: JSONDecoder()) {
                            await self?.applyUpdate(row)
                        } else { await self?.reload() }
                    }
                }
                group.addTask {
                    for await change in deletes {
                        if let row = try? change.decodeOldRecord(as: DeletedIDRow.self, decoder: JSONDecoder()) {
                            await self?.applyDelete(row.id)
                        } else { await self?.reload() }
                    }
                }
                group.addTask {
                    for await change in reactIns {
                        if let r = try? change.decodeRecord(as: RealtimeReactionRow.self, decoder: JSONDecoder()) {
                            await self?.applyReaction(r, removed: false)
                        } else { await self?.reloadReactions() }
                    }
                }
                group.addTask {
                    for await change in reactUpd {
                        if let r = try? change.decodeRecord(as: RealtimeReactionRow.self, decoder: JSONDecoder()) {
                            await self?.applyReaction(r, removed: false)
                        } else { await self?.reloadReactions() }
                    }
                }
                group.addTask {
                    for await change in reactDel {
                        if let r = try? change.decodeOldRecord(as: RealtimeReactionRow.self, decoder: JSONDecoder()) {
                            await self?.applyReaction(r, removed: true)
                        } else { await self?.reloadReactions() }
                    }
                }
                group.addTask { for await payload in typing { await self?.handleTyping(payload) } }
            }
        }
    }

    private func append(_ row: RealtimeMessageRow) async {
        guard !messages.contains(where: { $0.id == row.id }) else { return }
        var sender: Member?
        if let mid = row.member_id {
            if roster[mid] == nil { await loadRoster() }
            sender = roster[mid]
        }
        let msg = ChatMessage(
            id: row.id,
            memberId: row.member_id,
            body: row.body,
            attachmentPath: row.attachment_path,
            attachmentKind: row.attachment_kind.flatMap(AttachmentKind.init(rawValue:)),
            attachmentName: row.attachment_name,
            attachmentMime: row.attachment_mime,
            attachmentWidth: row.attachment_width,
            attachmentHeight: row.attachment_height,
            replyTo: row.reply_to,
            editedAt: row.edited_at.flatMap { SupabaseManager.flexibleDate(from: $0) },
            createdAt: SupabaseManager.flexibleDate(from: row.created_at) ?? Date(),
            member: sender.map { .init(displayName: $0.displayName, avatar: $0.avatar) },
            kind: row.kind ?? "user",
            meta: row.meta
        )
        withAnimation(Self.insertAnimation) { messages.append(msg) }
        if let path = msg.attachmentPath, msg.attachmentKind == .image || msg.attachmentKind == .gif {
            MediaPrefetch.prefetch([path])
        }
    }

    // A realtime edit: patch the one message in place instead of refetching the
    // window. Also refreshes meta so a system card whose payload changed (e.g. a
    // revealed-trivia card gaining grades) updates live.
    private func applyUpdate(_ row: RealtimeMessageRow) {
        guard let i = messages.firstIndex(where: { $0.id == row.id }) else { return }
        messages[i].body = row.body
        messages[i].editedAt = row.edited_at.flatMap { SupabaseManager.flexibleDate(from: $0) }
        messages[i].meta = row.meta
    }

    // A realtime delete: drop the one message (and its reactions) locally.
    private func applyDelete(_ id: UUID) {
        messages.removeAll { $0.id == id }
        reactionMap[id] = nil
    }

    // A realtime reaction insert/update/delete: mutate just that message's list.
    // Each member has at most one reaction, so we always clear theirs first, then
    // re-add it unless this is a removal.
    private func applyReaction(_ row: RealtimeReactionRow, removed: Bool) {
        var list = reactionMap[row.message_id] ?? []
        list.removeAll { $0.memberId == row.member_id }
        if !removed, let emoji = row.emoji {
            list.append(MessageReaction(messageId: row.message_id, memberId: row.member_id, emoji: emoji))
        }
        reactionMap[row.message_id] = list.isEmpty ? nil : list
    }

    func reloadReactions() async {
        let all = (try? await GroupService.reactions(for: messages.map(\.id))) ?? []
        reactionMap = Dictionary(grouping: all, by: { $0.messageId })
    }

    // Optimistic send: the bubble appears instantly in a `.sending` state, then the
    // network call confirms it (flip to `.sent`) or marks it `.failed` for one-tap
    // retry — so the chat feels as responsive as iMessage/WhatsApp.
    func send(_ text: String, replyTo: UUID? = nil, from member: Member) {
        let body = text.trimmed
        guard !body.isEmpty else { return }
        let temp = ChatMessage(
            id: UUID(), memberId: member.id, body: body,
            attachmentPath: nil, attachmentKind: nil, attachmentName: nil, attachmentMime: nil,
            attachmentWidth: nil, attachmentHeight: nil,
            replyTo: replyTo, editedAt: nil, createdAt: Date(),
            member: .init(displayName: member.displayName, avatar: member.avatar),
            kind: "user", meta: nil, sendState: .sending)
        ChatOutbox.upsert(OutboxEntry(id: temp.id, memberId: member.id, createdAt: temp.createdAt,
                                      body: body, replyTo: replyTo))
        withAnimation(Self.insertAnimation) { messages.append(temp) }
        Task { await deliver(temp.id) }
    }

    // One-tap retry of a failed bubble — re-uploads an attachment or re-posts text.
    func retry(_ messageId: UUID) {
        guard let i = messages.firstIndex(where: { $0.id == messageId }) else { return }
        messages[i].sendState = .sending
        if pendingUploads[messageId] != nil {
            Task { await deliverAttachment(messageId) }
        } else {
            Task { await deliver(messageId) }
        }
    }

    // Posts a pending optimistic message. Retries once after refreshing the session
    // (the usual failure is a token that went stale while backgrounded). On success
    // the temp row is swapped for the confirmed server row; on failure it's flagged
    // `.failed` and left in place.
    private func deliver(_ tempId: UUID) async {
        guard let temp = messages.first(where: { $0.id == tempId }),
              let memberId = temp.memberId else { return }
        for attempt in 0..<2 {
            do {
                // The client id == the temp id, so the confirmed row replaces the temp
                // in place (no id change, no realtime duplicate).
                let msg = try await GroupService.sendMessage(
                    id: tempId, memberId: memberId, body: temp.body ?? "", replyTo: temp.replyTo)
                if let i = messages.firstIndex(where: { $0.id == tempId }) { messages[i] = msg }
                ChatOutbox.remove(tempId)
                return
            } catch {
                if attempt == 0 { _ = try? await db.auth.session }   // refresh token, then retry
            }
        }
        await finishFailed(tempId, errorText: "Message failed to send.")
    }

    // Shared failure path: if the row actually landed (a lost response, or a
    // duplicate-key on a resend), treat it as delivered; otherwise mark it failed
    // and leave it queued in the outbox for a later retry.
    private func finishFailed(_ tempId: UUID, errorText message: String) async {
        if (try? await GroupService.messageExists(id: tempId)) == true {
            if let i = messages.firstIndex(where: { $0.id == tempId }) { messages[i].sendState = .sent }
            pendingUploads[tempId] = nil
            LocalMediaStore.remove(tempId.uuidString)
            ChatOutbox.remove(tempId)
            return
        }
        if let i = messages.firstIndex(where: { $0.id == tempId }) { messages[i].sendState = .failed }
        errorText = message
    }

    func react(_ message: ChatMessage, emoji: String, from member: Member) async {
        let snapshot = reactionMap[message.id]
        let toggledOff = (snapshot?.first { $0.memberId == member.id }?.emoji == emoji)
        // Apply my tap locally first so the badge updates instantly.
        applyReaction(RealtimeReactionRow(message_id: message.id, member_id: member.id,
                                          emoji: toggledOff ? nil : emoji),
                      removed: toggledOff)
        do {
            if toggledOff {
                try await GroupService.removeReaction(messageId: message.id, memberId: member.id)
            } else {
                try await GroupService.setReaction(messageId: message.id, memberId: member.id, emoji: emoji)
            }
        } catch {
            reactionMap[message.id] = snapshot   // revert the optimistic change
            errorText = "Couldn't react."
        }
    }

    func edit(_ message: ChatMessage, newBody: String) async {
        let trimmed = newBody.trimmed
        guard !trimmed.isEmpty else { return }
        do {
            try await GroupService.editMessage(id: message.id, newBody: trimmed)
            if let i = messages.firstIndex(where: { $0.id == message.id }) {
                messages[i].body = trimmed
                messages[i].editedAt = Date()
            }
        } catch {
            errorText = "Couldn't edit that message."
        }
    }

    // Optimistic attachment send: the bubble (with a local preview for photos/GIFs)
    // appears immediately in a `.sending` state; the upload + insert happen in the
    // background and confirm or fail-with-retry, just like a text message.
    func sendAttachment(_ att: OutgoingAttachment, caption: String, from member: Member) {
        let tempId = UUID()
        let token = tempId.uuidString
        if att.kind == .image || att.kind == .gif, let img = UIImage(data: att.data) {
            LocalMediaStore.set(img, for: token)
        }
        let temp = ChatMessage(
            id: tempId, memberId: member.id, body: caption.trimmed.isEmpty ? nil : caption.trimmed,
            attachmentPath: LocalMediaStore.scheme + token, attachmentKind: att.kind,
            attachmentName: att.name, attachmentMime: att.mime,
            attachmentWidth: att.width, attachmentHeight: att.height,
            replyTo: nil, editedAt: nil, createdAt: Date(),
            member: .init(displayName: member.displayName, avatar: member.avatar),
            kind: "user", meta: nil, sendState: .sending)
        pendingUploads[tempId] = (att, caption)
        let dataFile = ChatOutbox.writeAttachment(att.data, id: tempId, ext: att.ext)
        ChatOutbox.upsert(OutboxEntry(id: tempId, memberId: member.id, createdAt: temp.createdAt,
                                      body: caption.trimmed.isEmpty ? nil : caption.trimmed, replyTo: nil,
                                      attachmentDataFile: dataFile, attachmentKind: att.kind.rawValue,
                                      attachmentExt: att.ext, attachmentMime: att.mime, attachmentName: att.name,
                                      attachmentWidth: att.width, attachmentHeight: att.height))
        withAnimation(Self.insertAnimation) { messages.append(temp) }
        Task { await deliverAttachment(tempId) }
    }

    // Uploads a pending attachment, then swaps the temp bubble for the confirmed
    // server row. Seeds the media cache with the bytes we just uploaded so the
    // confirmed bubble doesn't re-download them.
    private func deliverAttachment(_ tempId: UUID) async {
        guard let (att, caption) = pendingUploads[tempId], let memberId = currentMemberId else { return }
        do {
            let path = try await GroupService.uploadChatFile(
                att.data, memberId: memberId, ext: att.ext, contentType: att.mime,
                onProgress: { [weak self] p in
                    Task { @MainActor in self?.uploadProgress[tempId] = p }
                })
            if att.kind == .image || att.kind == .gif { MediaStore.store(att.data, key: path) }
            let msg = try await GroupService.sendMessage(
                id: tempId, memberId: memberId, body: caption,
                attachmentPath: path, attachmentKind: att.kind,
                attachmentName: att.name, attachmentMime: att.mime,
                attachmentWidth: att.width, attachmentHeight: att.height)
            if let i = messages.firstIndex(where: { $0.id == tempId }) { messages[i] = msg }
            pendingUploads[tempId] = nil
            uploadProgress[tempId] = nil
            LocalMediaStore.remove(tempId.uuidString)
            ChatOutbox.remove(tempId)
        } catch {
            uploadProgress[tempId] = nil
            await finishFailed(tempId, errorText: "Attachment failed to send.")
        }
    }

    func delete(_ msg: ChatMessage) async {
        do {
            try await GroupService.deleteMessage(id: msg.id)
            messages.removeAll { $0.id == msg.id }
        } catch {
            errorText = "Couldn't delete that message."
        }
    }
}

// Caches short-lived signed URLs for chat attachments within a session.
// Memoizes signed URLs for the session (used for video streaming, which we don't
// cache to disk). Media bytes go through MediaStore instead.
@MainActor
final class ChatImageCache {
    static let shared = ChatImageCache()
    private var urls: [String: URL] = [:]
    func url(for path: String) async -> URL? {
        if let u = urls[path] { return u }
        guard let u = try? await GroupService.signedChatURL(path) else { return nil }
        urls[path] = u
        return u
    }
}

// Persistent on-disk cache for chat media bytes, keyed by the (immutable) storage
// path. Downloads once via a signed URL, then serves from disk forever — so
// scrolling back through history and app relaunches never re-fetch or re-sign.
enum MediaStore {
    private static let dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("chat-media", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private static func fileURL(_ key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(digest)
    }

    // Raw bytes for a storage path — from disk if present, else download & persist.
    static func data(for path: String) async -> Data? {
        let file = fileURL(path)
        if let d = try? Data(contentsOf: file) { return d }
        guard let url = try? await GroupService.signedChatURL(path),
              let (d, _) = try? await URLSession.shared.data(from: url) else { return nil }
        try? d.write(to: file, options: .atomic)
        return d
    }

    // Derived blobs (e.g. a video's poster JPEG) cached under a custom key.
    static func cached(key: String) -> Data? { try? Data(contentsOf: fileURL(key)) }
    static func store(_ data: Data, key: String) { try? data.write(to: fileURL(key), options: .atomic) }
}

// Holds the decoded preview of an image/GIF that's still uploading, so the bubble
// can show the real picture instantly (keyed by a "local://<token>" path). Cleared
// once the upload confirms. Thread-safe so views can read it synchronously.
enum LocalMediaStore {
    nonisolated(unsafe) private static var images: [String: UIImage] = [:]
    private static let lock = NSLock()
    static let scheme = "local://"

    static func set(_ image: UIImage, for token: String) {
        lock.lock(); images[token] = image; lock.unlock()
    }
    static func image(forPath path: String) -> UIImage? {
        guard path.hasPrefix(scheme) else { return nil }
        let token = String(path.dropFirst(scheme.count))
        lock.lock(); defer { lock.unlock() }
        return images[token]
    }
    static func remove(_ token: String) { lock.lock(); images[token] = nil; lock.unlock() }
}

// A queued send that hasn't been confirmed by the server yet. Persisted so a
// message composed offline (or mid-send when the app is killed) isn't lost — it's
// restored and retried on next launch.
struct OutboxEntry: Codable {
    let id: UUID              // also the message's client-generated primary key
    let memberId: UUID
    let createdAt: Date
    var body: String?
    var replyTo: UUID?
    // Attachment (nil for a plain text message).
    var attachmentDataFile: String?
    var attachmentKind: String?
    var attachmentExt: String?
    var attachmentMime: String?
    var attachmentName: String?
    var attachmentWidth: Int?
    var attachmentHeight: Int?
    var isAttachment: Bool { attachmentDataFile != nil }
}

// On-disk queue of unconfirmed sends (index JSON + attachment blobs), in Application
// Support so it survives relaunches and isn't purged like a cache would be.
enum ChatOutbox {
    private static let dir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("chat-outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static var indexURL: URL { dir.appendingPathComponent("outbox.json") }
    private static let lock = NSLock()

    private static func read() -> [OutboxEntry] {
        guard let data = try? Data(contentsOf: indexURL) else { return [] }
        return (try? JSONDecoder().decode([OutboxEntry].self, from: data)) ?? []
    }
    private static func write(_ entries: [OutboxEntry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    static func all() -> [OutboxEntry] { lock.lock(); defer { lock.unlock() }; return read() }

    static func upsert(_ entry: OutboxEntry) {
        lock.lock(); defer { lock.unlock() }
        var e = read(); e.removeAll { $0.id == entry.id }; e.append(entry); write(e)
    }

    static func remove(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        var e = read()
        for r in e where r.id == id {
            if let f = r.attachmentDataFile { try? FileManager.default.removeItem(at: dir.appendingPathComponent(f)) }
        }
        e.removeAll { $0.id == id }; write(e)
    }

    static func writeAttachment(_ data: Data, id: UUID, ext: String) -> String {
        let name = "\(id.uuidString).\(ext.isEmpty ? "bin" : ext)"
        try? data.write(to: dir.appendingPathComponent(name), options: .atomic)
        return name
    }
    static func attachmentData(_ name: String) -> Data? { try? Data(contentsOf: dir.appendingPathComponent(name)) }
}

// Warms the media cache for attachments in the loaded window before the user
// scrolls to them, so photos/GIFs are already on disk (instant, no pop-in) by the
// time their row appears. Each path is fetched at most once per session.
// Persistent path → pixel-size cache for photos/GIFs. Legacy messages (sent before
// dimensions were stored on the row) have no size to reserve, so the prefetcher and
// loaders record it here; the bubble then reserves the correct box up front, which
// stops rows from resizing as images decode — the cause of scroll "bounce".
enum ImageDimsCache {
    nonisolated(unsafe) private static var mem: [String: [Int]] = {
        guard let data = try? Data(contentsOf: fileURL),
              let d = try? JSONDecoder().decode([String: [Int]].self, from: data) else { return [:] }
        return d
    }()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var writeScheduled = false
    private static let fileURL: URL = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("image-dims.json")
    }()

    static func size(for path: String) -> CGSize? {
        lock.lock(); defer { lock.unlock() }
        guard let wh = mem[path], wh.count == 2, wh[0] > 0, wh[1] > 0 else { return nil }
        return CGSize(width: wh[0], height: wh[1])
    }

    static func set(_ size: (w: Int, h: Int), for path: String) {
        guard size.w > 0, size.h > 0 else { return }
        lock.lock()
        if mem[path] != nil { lock.unlock(); return }
        mem[path] = [size.w, size.h]
        let schedule = !writeScheduled
        writeScheduled = true
        lock.unlock()
        if schedule {
            // Coalesce writes: flush the whole map at most once every couple seconds.
            Task.detached(priority: .utility) {
                try? await Task.sleep(for: .seconds(2))
                let snap = consumeForFlush()
                if let data = try? JSONEncoder().encode(snap) { try? data.write(to: fileURL, options: .atomic) }
            }
        }
    }

    // Synchronous (non-async) so NSLock is used off the async context.
    private static func consumeForFlush() -> [String: [Int]] {
        lock.lock(); defer { lock.unlock() }
        writeScheduled = false
        return mem
    }
}

enum MediaPrefetch {
    nonisolated(unsafe) private static var requested = Set<String>()
    nonisolated(unsafe) private static var requestedPosters = Set<String>()
    private static let lock = NSLock()

    // Photos/GIFs: warm the raw bytes on disk and record their pixel size, so the
    // bubble can reserve its box before the image finishes decoding.
    static func prefetch(_ paths: [String]) {
        for path in paths {
            lock.lock(); let isNew = requested.insert(path).inserted; lock.unlock()
            guard isNew else { continue }
            Task.detached(priority: .utility) {
                guard let data = await MediaStore.data(for: path) else { return }
                if ImageDimsCache.size(for: path) == nil, let s = ImageMeta.pixelSize(data) {
                    ImageDimsCache.set(s, for: path)
                }
            }
        }
    }

    // Videos: pre-generate the poster frame so the thumbnail is ready on scroll.
    static func prefetchPosters(_ paths: [String]) {
        for path in paths {
            lock.lock(); let isNew = requestedPosters.insert(path).inserted; lock.unlock()
            guard isNew else { continue }
            Task.detached(priority: .utility) { _ = await VideoThumb.cachedPoster(path: path) }
        }
    }
}

// Decodes image data at (roughly) display size off the main thread via ImageIO —
// far cheaper in time and memory than loading a full bitmap for a small bubble.
enum ImageDownsample {
    static func image(from data: Data, maxPixel: CGFloat) -> UIImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        else { return UIImage(data: data) }
        return UIImage(cgImage: cg)
    }
}

// Lets a decoded UIImage cross a task boundary. Safe here: the image is handed
// off once and never mutated afterward.
struct UncheckedSendable<T>: @unchecked Sendable { let value: T }

// Animated GIFs: bytes cached on disk, decoded off-main, decoded result held in a
// memory cache (NSCache auto-evicts under pressure instead of re-downloading).
enum GifLoader {
    nonisolated(unsafe) private static let cache = NSCache<NSString, UIImage>()
    static func load(path: String) async -> UIImage? {
        if let c = cache.object(forKey: path as NSString) { return c }
        guard let data = await MediaStore.data(for: path) else { return nil }
        if ImageDimsCache.size(for: path) == nil, let s = ImageMeta.pixelSize(data) { ImageDimsCache.set(s, for: path) }
        let decoded = await Task.detached { UncheckedSendable(value: GIF.animatedImage(from: data)) }.value.value
        guard let decoded else { return nil }
        cache.setObject(decoded, forKey: path as NSString)
        return decoded
    }
}

// Photos: bytes cached on disk, decoded off-main at the requested display size,
// decoded result held in a memory cache keyed by path + size.
enum PhotoLoader {
    nonisolated(unsafe) private static let cache = NSCache<NSString, UIImage>()
    static func load(path: String, maxPixel: CGFloat = 1024) async -> UIImage? {
        let key = "\(path)@\(Int(maxPixel))" as NSString
        if let c = cache.object(forKey: key) { return c }
        guard let data = await MediaStore.data(for: path) else { return nil }
        if ImageDimsCache.size(for: path) == nil, let s = ImageMeta.pixelSize(data) { ImageDimsCache.set(s, for: path) }
        let img = await Task.detached { UncheckedSendable(value: ImageDownsample.image(from: data, maxPixel: maxPixel)) }.value.value
        guard let img else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }
}

// Persists the latest page of messages so the chat shows instantly on launch
// (then refreshes from the network in the background), the way iMessage does.
enum ChatCache {
    private static let file: URL = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("chat-messages.json")
    }()
    static func save(_ messages: [ChatMessage]) {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(messages) { try? data.write(to: file, options: .atomic) }
    }
    static func load() -> [ChatMessage] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([ChatMessage].self, from: data)) ?? []
    }
}

// True when the bottom sentinel is within ~a screen's reach of the viewport
// bottom, i.e. the newest message is (near) on-screen.
private struct AtBottomKey: PreferenceKey {
    static let defaultValue = true
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() }
}

struct ChatView: View {
    // A single, uniform vertical gap between every bubble — no tighter/looser
    // spacing for grouping or reactions. Sized to host a reaction badge (which
    // floats ~12pt above its bubble) without touching the message above.
    static let bubbleGap: CGFloat = 14

    var onOpenIntel: () -> Void = {}
    var onOpenOps: (UUID?) -> Void = { _ in }
    var onOpenSports: () -> Void = {}
    var onOpenRecipe: (UUID?) -> Void = { _ in }
    var onOpenSignup: (UUID?) -> Void = { _ in }
    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = ChatModel()
    @State private var draft = ""
    // Bumped to force a jump to the newest message (initial load / reopen).
    @State private var bottomPulse = 0
    // Whether the newest message is on-screen. When it isn't, incoming messages
    // don't yank the view down — they bump `unseenCount` and surface a pill instead.
    @State private var atBottom = true
    @State private var unseenCount = 0
    // How far the message stack is dragged left to reveal per-message timestamps.
    @State private var revealOffset: CGFloat = 0
    @State private var pickedItems: [PhotosPickerItem] = []
    @State private var preparingVideo = false
    @State private var tooBig: String?
    @State private var showPhotoPicker = false
    @State private var showCamera = false
    @State private var showFiles = false
    @State private var showGifPicker = false
    @State private var showAttachMenu = false
    @State private var showArchive = false
    @State private var showReportConfirm = false
    @State private var pendingAttach: AttachKind?
    @State private var fullScreenMedia: FullScreenMedia?
    @State private var quickLookURL: URL?
    @State private var reactionTarget: ChatMessage?
    @State private var replyingTo: ChatMessage?
    @State private var editingMessage: ChatMessage?
    @State private var recorder = VoiceRecorder()
    @State private var lastTypingSent = Date.distantPast
    // Plain Bool (not @FocusState) so the custom paste-aware text view can drive
    // first-responder state directly.
    @State private var inputFocused = false
    // An image pasted straight into the text box, staged for sending (iMessage-style)
    // with an inline thumbnail; nil when nothing is pending.
    @State private var pendingImage: UIImage?
    // A private, pre-send full-screen look at the pasted image.
    @State private var pastePreview: PreviewImage?
    // Height of the growable compose field (1…5 lines).
    @State private var inputHeight: CGFloat = 40

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                VStack(spacing: 0) {
                    if !model.connected { connectionBanner }
                    messageList
                    inputBar
                }
                .reservesTabBar()
                if let target = reactionTarget {
                    ReactionOverlay(
                        message: target,
                        isMine: target.memberId == app.currentMember?.id,
                        isSystem: target.isSystem,
                        isAdmin: app.currentMember?.isAdmin == true,
                        myReaction: model.reactionMap[target.id]?.first { $0.memberId == app.currentMember?.id }?.emoji,
                        reactions: model.reactionMap[target.id] ?? [],
                        reactorMember: { model.member($0) },
                        onReact: { emoji in
                            if let m = app.currentMember { Task { await model.react(target, emoji: emoji, from: m) } }
                            reactionTarget = nil
                        },
                        onReply: { startReply(target); reactionTarget = nil },
                        onCopy: { UIPasteboard.general.string = target.text; reactionTarget = nil },
                        onEdit: { startEdit(target); reactionTarget = nil },
                        onDelete: { Task { await model.delete(target) }; reactionTarget = nil },
                        onReport: { Task { await model.report(target) }; reactionTarget = nil; showReportConfirm = true },
                        onBlock: { if let mid = target.memberId { Task { await model.block(mid) } }; reactionTarget = nil },
                        onDismiss: { reactionTarget = nil }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle(Copy.chatTitle, size: 20) }
                BareToolbarItem(.topBarTrailing) {
                    Button { showArchive = true } label: {
                        BarIcon("folder")
                    }
                    .accessibilityLabel("Shared media & links")
                }
            }
            .task { model.currentMemberId = app.currentMember?.id; await model.start(); await markRead(); bottomPulse += 1 }
            // Returning to the Comms tab (which keeps scenePhase == .active) should
            // also land on the newest message, so pulse a jump-to-bottom on appear.
            .onAppear { bottomPulse += 1 }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                // Reopening should land on the newest message, not wherever the
                // scroll happened to be. reload() may not change the last id, so
                // pulse an explicit jump to the bottom.
                Task { await app.onForeground(); await model.reload(); await markRead(); bottomPulse += 1 }
            }
            .onChange(of: draft) { _, v in
                guard !v.trimmed.isEmpty, let m = app.currentMember else { return }
                let now = Date()
                if now.timeIntervalSince(lastTypingSent) > 2 {
                    lastTypingSent = now
                    model.sendTyping(name: m.displayName)
                }
            }
            .onDisappear { model.stop() }
            .sheet(isPresented: $showAttachMenu, onDismiss: firePendingAttach) {
                AttachMenuSheet(
                    onPhoto: { pendingAttach = .photo; showAttachMenu = false },
                    onCamera: { pendingAttach = .camera; showAttachMenu = false },
                    onGif: { pendingAttach = .gif; showAttachMenu = false },
                    onFiles: { pendingAttach = .files; showAttachMenu = false }
                )
                .flyUpSheet()
            }
            .sheet(isPresented: $showGifPicker) {
                GifPickerView { data in
                    showGifPicker = false
                    Task { await sendGif(data) }
                }
                .flyUpSheet()
            }
            .sheet(isPresented: $showArchive) {
                ChatArchiveView(messages: model.messages).flyUpSheet()
            }
            .alert("Too large to send", isPresented: Binding(get: { tooBig != nil }, set: { if !$0 { tooBig = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(tooBig ?? "") }
            .overlay(alignment: .top) {
                if preparingVideo {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Preparing video").font(Theme.label(14, weight: .semibold))
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .alert("Message reported", isPresented: $showReportConfirm) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Thanks. We'll review it within 24 hours and take action if needed.")
            }
            .photosPicker(isPresented: $showPhotoPicker, selection: $pickedItems,
                          maxSelectionCount: 10, matching: .any(of: [.images, .videos]))
            .onChange(of: pickedItems) { _, items in
                guard !items.isEmpty else { return }
                let toSend = items
                pickedItems = []
                Task { for item in toSend { await handlePhotosItem(item) } }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { result in
                    showCamera = false
                    Task { await handleCamera(result) }
                }
                .ignoresSafeArea()
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    Task { await handleFile(url) }
                }
            }
            .fullScreenCover(item: $fullScreenMedia) { media in
                FullScreenMediaView(media: media) { fullScreenMedia = nil }
            }
            .quickLookPreview($quickLookURL)
        }
    }

    // Opens a chat photo, GIF, or video full screen.
    private func openMedia(_ message: ChatMessage) {
        guard let path = message.attachmentPath, let kind = message.attachmentKind else { return }
        fullScreenMedia = FullScreenMedia(path: path, kind: kind)
    }

    private var connectionBanner: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).tint(Theme.textDim)
            Text("Connecting…").font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.textDim)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Theme.surfaceHi)
        .overlay(Rectangle().frame(height: 1).foregroundStyle(Theme.line), alignment: .bottom)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
          GeometryReader { outer in
            ScrollView {
                LazyVStack(spacing: Self.bubbleGap) {
                    if model.loading {
                        ProgressView().tint(Theme.accent).padding(.top, 40)
                    } else if model.messages.isEmpty {
                        emptyState
                    }
                    // Scrolling up to this spinner pulls in the next page of history.
                    if model.hasMoreOlder && !model.messages.isEmpty {
                        ProgressView().tint(Theme.accent)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .onAppear { loadOlder(proxy: proxy) }
                    }
                    ForEach(rows) { row in
                        switch row {
                        case .date(let date):
                            DateSeparator(date: date).padding(.vertical, 8)
                        case .message(let msg, let firstInGroup, let lastInGroup):
                            MessageRow(message: msg,
                                       isMine: msg.memberId == app.currentMember?.id,
                                       firstInGroup: firstInGroup,
                                       lastInGroup: lastInGroup,
                                       repliedMessage: model.messageByID(msg.replyTo),
                                       reactions: model.reactionMap[msg.id] ?? [],
                                       myMemberId: app.currentMember?.id,
                                       onDelete: { Task { await model.delete(msg) } },
                                       onOpenMedia: { openMedia($0) },
                                       onOpenFile: { openFile($0) },
                                       onLongPress: {
                                           UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                           withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { reactionTarget = msg }
                                       },
                                       onTapReply: { scrollTo($0, proxy: proxy) },
                                       reactorMember: { model.member($0) },
                                       memberByName: { model.member(named: $0) },
                                       onOpenIntel: onOpenIntel,
                                       onOpenOps: onOpenOps,
                                       onOpenSports: onOpenSports,
                                       onOpenRecipe: onOpenRecipe,
                                       onOpenSignup: onOpenSignup,
                                       onRetry: { model.retry(msg.id) },
                                       uploadProgress: model.uploadProgress[msg.id])
                            .id(msg.id)
                            // Eases a newly-arrived bubble in (only individual
                            // appends animate; bulk load / history do not).
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        }
                    }
                    if !model.typingMembers.isEmpty {
                        TypingIndicator(names: Array(model.typingMembers.values).sorted())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    }
                    // Bottom sentinel doubles as the "am I at the bottom?" probe:
                    // its position in the scroll's coordinate space tells us whether
                    // the newest message is on-screen.
                    Color.clear.frame(height: 1).id(bottomAnchor)
                        .background(GeometryReader { g in
                            Color.clear.preference(
                                key: AtBottomKey.self,
                                value: g.frame(in: .named("chatScroll")).maxY <= outer.size.height + 120)
                        })
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                // No bottom padding: the LazyVStack's uniform spacing to the bottom
                // sentinel is the only gap below the newest message, so at rest it
                // sits exactly one bubble-gap above the input bar (iMessage-style).
                .offset(x: revealOffset)
            }
            .coordinateSpace(name: "chatScroll")
            .onPreferenceChange(AtBottomKey.self) { atBottom = $0 }
            // Floating "jump to newest" pill when messages arrive while scrolled up.
            .overlay(alignment: .bottom) {
                if unseenCount > 0 {
                    Button {
                        jumpToBottom(proxy, animated: true)
                        withAnimation { unseenCount = 0 }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down")
                            Text(unseenCount == 1 ? "1 New Message" : "\(unseenCount) New Messages")
                        }
                        .font(Theme.label(13, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Theme.accent, in: Capsule())
                        .shadow(color: .black.opacity(0.2), radius: 5, y: 2)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            // Tap anywhere in the message area (not on a bubble/badge) to close the keyboard.
            .simultaneousGesture(TapGesture().onEnded { inputFocused = false })
            // Drag left to peek per-message timestamps (iMessage-style); snaps back.
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { v in
                        guard abs(v.translation.width) > abs(v.translation.height) else { return }
                        revealOffset = max(min(v.translation.width, 0), -MessageRow.timeRevealWidth)
                    }
                    .onEnded { _ in
                        withAnimation(.easeOut(duration: 0.22)) { revealOffset = 0 }
                    }
            )
            .scrollDismissesKeyboard(.immediately)
            // A new newest message: follow it only if the newest was already on-screen
            // (or it's my own send). Otherwise leave the reader where they are and let
            // the "New Messages" pill offer the jump.
            .onChange(of: model.messages.last?.id) {
                let mine = model.messages.last?.memberId == app.currentMember?.id
                if atBottom || mine {
                    jumpToBottom(proxy, animated: true)
                    withAnimation { unseenCount = 0 }
                    Task { await markRead() }
                } else {
                    withAnimation { unseenCount += 1 }
                }
            }
            // Catching up to the bottom clears the pill and marks read.
            .onChange(of: atBottom) { _, atB in
                if atB { withAnimation { unseenCount = 0 }; Task { await markRead() } }
            }
            .onChange(of: model.typingMembers.count) {
                if atBottom { jumpToBottom(proxy, animated: true) }
            }
            .onChange(of: model.loading) { _, isLoading in
                if !isLoading { jumpToBottom(proxy) }
            }
            // Jump straight to the newest message on initial load / reopen / return.
            .onChange(of: bottomPulse) {
                jumpToBottom(proxy)
                withAnimation { unseenCount = 0 }
            }
          }
        }
    }

    // Scroll to the newest message and re-assert a few times, so async-loading
    // images/GIFs that grow their rows afterward can't leave us parked above the
    // real bottom. This is what guarantees "always focused on the latest message".
    private func jumpToBottom(_ proxy: ScrollViewProxy, animated: Bool = false) {
        if animated {
            // A live append into an already-settled list — no re-assert needed.
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
            return
        }
        // Initial load / reopen. Media now reserves its box up front (so rows don't
        // grow after layout), which retires the old 60/200/450ms re-assert cascade;
        // a single deferred assert still catches first-frame settling (avatars, any
        // legacy image without a stored size).
        proxy.scrollTo(bottomAnchor, anchor: .bottom)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            proxy.scrollTo(bottomAnchor, anchor: .bottom)
        }
    }

    private func scrollTo(_ id: UUID, proxy: ScrollViewProxy) {
        withAnimation { proxy.scrollTo(id, anchor: .center) }
    }

    // Loads older history and keeps the previously-top message pinned so the
    // view stays put instead of jumping when the new page is prepended.
    private func loadOlder(proxy: ScrollViewProxy) {
        guard model.hasMoreOlder, !model.loadingOlder, let anchorID = model.messages.first?.id else { return }
        Task {
            await model.loadOlder()
            proxy.scrollTo(anchorID, anchor: .top)
        }
    }

    // Messages interleaved with day/time separators; each flagged for grouping. A
    // separator is inserted at the start, on a new day, or after a gap (iMessage
    // shows a "Monday 1:41 PM" header when the conversation resumes).
    private static let separatorGap: TimeInterval = 4 * 3600
    private var rows: [ChatRowItem] {
        var result: [ChatRowItem] = []
        var lastDay: String?
        var lastDate: Date?
        let msgs = model.messages.filter { m in m.memberId.map { !model.blocked.contains($0) } ?? true }
        for (i, msg) in msgs.enumerated() {
            let day = Self.dayKey(msg.createdAt)
            let bigGap = lastDate.map { msg.createdAt.timeIntervalSince($0) >= Self.separatorGap } ?? true
            if day != lastDay || bigGap { result.append(.date(msg.createdAt)) }
            lastDay = day
            lastDate = msg.createdAt
            let prev = i > 0 ? msgs[i - 1] : nil
            let next = i < msgs.count - 1 ? msgs[i + 1] : nil
            let firstInGroup = prev == nil || prev!.memberId != msg.memberId
                || Self.dayKey(prev!.createdAt) != day
                || msg.createdAt.timeIntervalSince(prev!.createdAt) > 300
            let lastInGroup = next == nil || next!.memberId != msg.memberId
                || Self.dayKey(next!.createdAt) != day
                || next!.createdAt.timeIntervalSince(msg.createdAt) > 300
            result.append(.message(msg, firstInGroup: firstInGroup, lastInGroup: lastInGroup))
        }
        return result
    }

    private static func dayKey(_ date: Date) -> String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private let bottomAnchor = "chat-bottom"

    private func startReply(_ msg: ChatMessage) {
        editingMessage = nil
        replyingTo = msg
        inputFocused = true
    }

    private func startEdit(_ msg: ChatMessage) {
        replyingTo = nil
        editingMessage = msg
        draft = msg.text
        inputFocused = true
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 34)).foregroundStyle(.black)
            Text(Copy.chatEmpty)
                .font(Theme.label(14)).foregroundStyle(.black)
        }
        .frame(maxWidth: .infinity).padding(.top, 60)
    }

    private var inputBar: some View {
        VStack(spacing: 0) {
            if let reply = replyingTo { composeBanner(icon: "arrowshape.turn.up.left.fill",
                                                      title: "Replying to \(reply.senderName)",
                                                      subtitle: reply.preview) { replyingTo = nil } }
            if editingMessage != nil { composeBanner(icon: "pencil", title: "Editing message",
                                                     subtitle: nil) { cancelEdit() } }
            if let img = pendingImage, !recorder.isRecording, editingMessage == nil {
                pendingImageRow(img)
            }
            if recorder.isRecording {
                recordingBar
            } else {
                composeRow
            }
        }
        .background(Theme.surface)
        .overlay(Rectangle().frame(height: 1).foregroundStyle(Theme.line), alignment: .top)
        // Tap the staged thumbnail for a full-screen look before sending.
        .fullScreenCover(item: $pastePreview) { preview in
            ZStack {
                Color.black.ignoresSafeArea()
                Image(uiImage: preview.image).resizable().scaledToFit()
            }
            .overlay(alignment: .topTrailing) {
                Button { pastePreview = nil } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 30)).foregroundStyle(.white).padding()
                }
            }
        }
    }

    // A pasted image staged for sending: thumbnail + a clear button, iMessage-style.
    private func pendingImageRow(_ image: UIImage) -> some View {
        HStack(spacing: 12) {
            Button { pastePreview = PreviewImage(image) } label: {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
            }
            .buttonStyle(.plain)
            Text("Image ready to send").font(Theme.label(14, weight: .semibold)).foregroundStyle(Theme.textDim)
            Spacer()
            Button { withAnimation { pendingImage = nil } } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22)).foregroundStyle(Theme.textDim)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove image")
        }
        .padding(.horizontal, 16).padding(.top, 10)
    }

    private var composeRow: some View {
        HStack(spacing: 10) {
            Button { showAttachMenu = true } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Theme.accent)
            }
            .disabled(editingMessage != nil)

            ComposeTextView(text: $draft, focused: $inputFocused, height: $inputHeight,
                            onPasteImage: { img in
                                guard editingMessage == nil else { return }
                                withAnimation { pendingImage = img }
                            })
                .frame(height: inputHeight)
                .background(Theme.surfaceHi)
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.line))

            if editingMessage != nil || !draft.trimmed.isEmpty || pendingImage != nil {
                Button { sendComposed() } label: {
                    Image(systemName: editingMessage != nil ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(canSend ? Theme.accent : .black)
                }
                .disabled(!canSend)
            } else {
                Button { Task { await recorder.requestPermissionAndStart() } } label: {
                    Image(systemName: "mic.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var canSend: Bool { pendingImage != nil || !draft.trimmed.isEmpty }

    // Sends a staged pasted image (with any typed caption); otherwise the normal
    // text/edit path.
    private func sendComposed() {
        if let img = pendingImage, editingMessage == nil {
            guard let m = app.currentMember else { return }
            let caption = draft; draft = ""; pendingImage = nil
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if let att = AttachmentPrep.image(from: img) {
                model.sendAttachment(att, caption: caption, from: m)
            }
            return
        }
        submit()
    }

    private var recordingBar: some View {
        HStack(spacing: 14) {
            Button { recorder.cancel() } label: {
                Image(systemName: "trash").font(.system(size: 22)).foregroundStyle(Theme.warning)
            }
            Circle().fill(Theme.warning).frame(width: 10, height: 10)
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                Text(timeString(recorder.currentTime))
                    .font(Theme.label(16, weight: .bold)).monospacedDigit().foregroundStyle(.black)
            }
            Text("Recording…").font(Theme.label(13)).foregroundStyle(.black)
            Spacer()
            Button { Task { await sendRecording() } } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 32)).foregroundStyle(Theme.accent)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }

    private func timeString(_ t: TimeInterval) -> String {
        String(format: "%d:%02d", Int(t) / 60, Int(t) % 60)
    }

    private func sendRecording() async {
        guard let data = recorder.stop(), let m = app.currentMember else { recorder.cancel(); return }
        model.sendAttachment(AttachmentPrep.audio(data), caption: "", from: m)
    }

    private func sendGif(_ data: Data) async {
        guard let m = app.currentMember else { return }
        let caption = draft; draft = ""
        model.sendAttachment(AttachmentPrep.gif(data), caption: caption, from: m)
    }

    // Present the chosen picker after the attach sheet finishes dismissing.
    private func firePendingAttach() {
        switch pendingAttach {
        case .photo:  showPhotoPicker = true
        case .camera: showCamera = true
        case .gif:    showGifPicker = true
        case .files:  showFiles = true
        case nil:     break
        }
        pendingAttach = nil
    }

    private func composeBanner(icon: String, title: String, subtitle: String?, onCancel: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Rectangle().fill(Theme.accent).frame(width: 3).clipShape(Capsule())
            Image(systemName: icon).foregroundStyle(Theme.accent).font(.system(size: 14))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
                if let subtitle { Text(subtitle).font(Theme.label(12)).foregroundStyle(.black).lineLimit(1) }
            }
            Spacer()
            Button { onCancel() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.black).font(.system(size: 18))
            }
        }
        .padding(.horizontal, 16).padding(.top, 8)
    }

    private func submit() {
        guard let m = app.currentMember else { return }
        let text = draft; draft = ""
        if let editing = editingMessage {
            editingMessage = nil
            Task { await model.edit(editing, newBody: text) }
        } else {
            let reply = replyingTo
            replyingTo = nil
            // Bubble appears instantly (optimistic); a failed send becomes a
            // tap-to-retry bubble rather than an alert, so nothing is lost.
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.send(text, replyTo: reply?.id, from: m)
        }
    }

    private func cancelEdit() {
        editingMessage = nil
        draft = ""
    }

    // MARK: - Attachment intake

    private func handlePhotosItem(_ item: PhotosPickerItem) async {
        let types = item.supportedContentTypes
        if types.contains(where: { $0.conforms(to: .gif) }) {
            if let data = try? await item.loadTransferable(type: Data.self) {
                await sendAttachment(AttachmentPrep.gif(data))
            }
        } else if types.contains(where: { $0.conforms(to: .movie) }) {
            if let movie = try? await item.loadTransferable(type: MovieFile.self) {
                await sendVideo(movie.url)
                try? FileManager.default.removeItem(at: movie.url)
            }
        } else if let data = try? await item.loadTransferable(type: Data.self) {
            // Downscale/encode off the main thread so the UI doesn't freeze.
            let att = await Task.detached { AttachmentPrep.image(fromData: data) }.value
            await sendAttachment(att)
        }
    }

    private func handleCamera(_ result: CameraResult) async {
        switch result {
        case .photo(let image):
            await sendAttachment(AttachmentPrep.image(from: image))
        case .video(let url):
            await sendVideo(url)
        case .cancelled:
            break
        }
    }

    private func handleFile(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let ext = url.pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        if mime.hasPrefix("video/") { await sendVideo(url); return }
        guard let data = try? Data(contentsOf: url) else { return }
        await sendAttachment(AttachmentPrep.file(data, name: url.lastPathComponent, ext: ext, mime: mime))
    }

    // Videos are shrunk before upload: phone videos are often hundreds of MB, far
    // past what storage accepts, and smaller files play sooner for everyone.
    private func sendVideo(_ url: URL) async {
        withAnimation { preparingVideo = true }
        let out = await VideoPrep.compress(url)
        withAnimation { preparingVideo = false }
        guard let out, let data = try? Data(contentsOf: out) else {
            tooBig = "That video is too long to send. Try trimming it to a shorter clip."
            return
        }
        try? FileManager.default.removeItem(at: out)
        await sendAttachment(AttachmentPrep.video(data, ext: "mp4", mime: "video/mp4"))
    }

    private func sendAttachment(_ att: OutgoingAttachment?) async {
        guard let att, let m = app.currentMember else { return }
        guard att.data.count <= VideoPrep.maxBytes else {
            tooBig = "Files can be up to 45 MB. Try a smaller one."
            return
        }
        let caption = draft; draft = ""
        model.sendAttachment(att, caption: caption, from: m)
    }

    // Download a file attachment to a temp file and preview it with QuickLook.
    private func openFile(_ message: ChatMessage) {
        guard let path = message.attachmentPath else { return }
        Task {
            guard let data = await MediaStore.data(for: path) else { return }   // cached after first open
            let name = message.attachmentName ?? (path as NSString).lastPathComponent
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + name)
            try? data.write(to: temp)
            quickLookURL = temp
        }
    }

    private func markRead() async {
        try? await GroupService.markChatRead()
        app.chatUnread = 0
    }
}

// MARK: - Chat rows

enum ChatRowItem: Identifiable {
    case date(Date)
    case message(ChatMessage, firstInGroup: Bool, lastInGroup: Bool)
    var id: String {
        switch self {
        case .date(let d): return "date-\(d.timeIntervalSince1970)"
        case .message(let m, _, _): return m.id.uuidString
        }
    }
}

struct DateSeparator: View {
    let date: Date
    var body: some View {
        // Bold day + lighter time, e.g. "Monday 1:41 PM" (iMessage-style).
        (Text(dayPart).font(Theme.label(11, weight: .bold))
            + Text(" \(timePart)").font(Theme.label(11, weight: .regular)))
            .foregroundStyle(Theme.textDim)
            .frame(maxWidth: .infinity)
    }

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = Config.timeZone; return c
    }
    private var dayPart: String {
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        let f = DateFormatter(); f.timeZone = Config.timeZone
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: date),
                                      to: cal.startOfDay(for: Date())).day ?? 0
        if days < 7 { f.dateFormat = "EEEE" }                                   // "Monday"
        else if cal.isDate(date, equalTo: Date(), toGranularity: .year) { f.dateFormat = "MMM d" }
        else { f.dateFormat = "MMM d, yyyy" }
        return f.string(from: date)
    }
    private var timePart: String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "h:mm a"
        return f.string(from: date)
    }
}

// A chat bubble with a tail on the sender's side (bottom-trailing for mine,
// bottom-leading for others), like iMessage.
struct BubbleShape: Shape {
    let isMine: Bool
    var radius: CGFloat = 16
    static let tail: CGFloat = 7

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = radius, t = BubbleShape.tail
        let top = rect.minY, bot = rect.maxY
        if isMine {
            let left = rect.minX, right = rect.maxX - t
            p.move(to: CGPoint(x: left + r, y: top))
            p.addLine(to: CGPoint(x: right - r, y: top))
            p.addQuadCurve(to: CGPoint(x: right, y: top + r), control: CGPoint(x: right, y: top))
            p.addLine(to: CGPoint(x: right, y: bot - r))
            p.addQuadCurve(to: CGPoint(x: rect.maxX, y: bot), control: CGPoint(x: right, y: bot))   // tail out
            p.addQuadCurve(to: CGPoint(x: right - r, y: bot), control: CGPoint(x: right, y: bot))   // tail back
            p.addLine(to: CGPoint(x: left + r, y: bot))
            p.addQuadCurve(to: CGPoint(x: left, y: bot - r), control: CGPoint(x: left, y: bot))
            p.addLine(to: CGPoint(x: left, y: top + r))
            p.addQuadCurve(to: CGPoint(x: left + r, y: top), control: CGPoint(x: left, y: top))
        } else {
            let left = rect.minX + t, right = rect.maxX
            p.move(to: CGPoint(x: left + r, y: top))
            p.addLine(to: CGPoint(x: right - r, y: top))
            p.addQuadCurve(to: CGPoint(x: right, y: top + r), control: CGPoint(x: right, y: top))
            p.addLine(to: CGPoint(x: right, y: bot - r))
            p.addQuadCurve(to: CGPoint(x: right - r, y: bot), control: CGPoint(x: right, y: bot))
            p.addLine(to: CGPoint(x: left + r, y: bot))
            p.addQuadCurve(to: CGPoint(x: rect.minX, y: bot), control: CGPoint(x: left, y: bot))    // tail out
            p.addQuadCurve(to: CGPoint(x: left, y: bot - r), control: CGPoint(x: left, y: bot))     // tail back
            p.addLine(to: CGPoint(x: left, y: top + r))
            p.addQuadCurve(to: CGPoint(x: left + r, y: top), control: CGPoint(x: left, y: top))
        }
        p.closeSubpath()
        return p
    }
}

struct MessageRow: View {
    let message: ChatMessage
    let isMine: Bool
    let firstInGroup: Bool
    let lastInGroup: Bool
    let repliedMessage: ChatMessage?
    let reactions: [MessageReaction]
    let myMemberId: UUID?
    let onDelete: () -> Void
    let onOpenMedia: (ChatMessage) -> Void
    let onOpenFile: (ChatMessage) -> Void
    let onLongPress: () -> Void
    let onTapReply: (UUID) -> Void
    let reactorMember: (UUID) -> Member?
    var memberByName: (String) -> Member? = { _ in nil }
    var onOpenIntel: () -> Void = {}
    var onOpenOps: (UUID?) -> Void = { _ in }
    var onOpenSports: () -> Void = {}
    var onOpenRecipe: (UUID?) -> Void = { _ in }
    var onOpenSignup: (UUID?) -> Void = { _ in }
    var onRetry: () -> Void = {}
    var uploadProgress: Double? = nil

    // How far the message list slides left to reveal timestamps (iMessage-style).
    static let timeRevealWidth: CGFloat = 72
    // Max width of a whole text bubble (254pt text + 24pt padding + 7pt tail). The
    // bubble hugs its text and only fills up to this cap once the text wraps, so
    // short single lines shrink to fit while every wrapped bubble is identical.
    static let bubbleMaxWidth: CGFloat = 285

    var body: some View {
        VStack(spacing: 2) {
            content
                // In-flight bubbles fade slightly, snapping to full on confirmation —
                // a subtle "sent" cue without a status label on every message.
                .opacity(message.sendState == .sending ? 0.55 : 1)
                .animation(.easeOut(duration: 0.2), value: message.sendState)
            if isMine && message.sendState == .failed {
                Button(action: onRetry) {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.circle.fill")
                        Text("Not delivered. Tap to retry.")
                    }
                    .font(Theme.label(11, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        // Timestamp parked just off the right edge; revealed when the list is
        // dragged left (the drag offset is applied to the whole message stack).
        .overlay(alignment: .trailing) {
            Text(timeLabel(message.createdAt))
                .font(Theme.label(11, weight: .medium)).foregroundStyle(Theme.textDim)
                .lineLimit(1)
                .frame(width: 56, alignment: .center)
                .offset(x: Self.timeRevealWidth)
        }
    }

    @ViewBuilder
    private var content: some View {
        // Trivia announcements render as a full-width card; everything else is a
        // normal bubble (a reply gets the iMessage quoted-above treatment).
        if message.isSystem {
            reactable(triviaCard
                .contentShape(Rectangle())
                .onTapGesture {
                    switch message.kind {
                    case "trivia_new": onOpenIntel()
                    case "pickem_new", "pickem_missing": onOpenSports()
                    case "event_created", "event_updated", "trip_update": onOpenOps(message.meta?.eventId)
                    case "recipe_new": onOpenRecipe(message.meta?.recipeId)
                    case "signup_new": onOpenSignup(message.meta?.signupId)
                    default: break   // cancelled / answered / revealed aren't navigable
                    }
                }
                .onLongPressGesture { onLongPress() })
        } else if let replied = repliedMessage {
            if isMine { mineReplyLayout(replied) } else { receivedReplyLayout(replied) }
        } else {
            standardLayout
        }
    }

    // MARK: - Trivia announcement card
    private var triviaCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch message.kind {
            case "trivia_new":
                HStack {
                    triviaHeader("target", "NEW TRIVIA")
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.accent)
                }
                Text(message.meta?.prompt ?? message.text)
                    .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                Text("Tap to answer it in the Intel tab.").font(Theme.label(12)).foregroundStyle(Theme.textDim)
            case "clown":
                HStack(spacing: 10) {
                    AvatarBadge(avatar: Avatars.find(message.meta?.avatar), size: 34, forceClown: true)
                    Text("\(message.meta?.name ?? "Someone") is a Clown")
                        .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                }
            case "trivia_answered":
                HStack(spacing: 8) {
                    // The responder's avatar (looked up by name); fall back to the seal
                    // badge if the member can't be resolved.
                    if let name = message.meta?.name, let m = memberByName(name) {
                        AvatarBadge(avatar: Avatars.find(m.avatar), size: 26, memberId: m.id)
                    } else {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.accent)
                    }
                    // Title-cased "Answered" (from the structured name; older rows fall
                    // back to their stored body).
                    Text(message.meta?.name.map { "\($0) Answered" } ?? message.text)
                        .font(Theme.label(15, weight: .semibold)).foregroundStyle(.black)
                }
            case "trivia_revealed":
                triviaHeader("megaphone.fill", "ANSWERS REVEALED")
                if let ans = message.meta?.answer, !ans.isEmpty {
                    (Text("Answer: ").font(Theme.label(15, weight: .bold))
                        + Text(ans).font(Theme.label(15, weight: .regular)))
                        .foregroundStyle(.black)
                }
                let results = message.meta?.results ?? []
                if !results.isEmpty {
                    Divider().overlay(Theme.accentDeep)
                    ForEach(Array(results.enumerated()), id: \.offset) { _, r in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: gradeIcon(r.correct)).foregroundStyle(gradeColor(r.correct))
                                .font(.system(size: 15))
                            (Text("\(r.name): ").font(Theme.label(14, weight: .semibold))
                                + Text(r.answer).font(Theme.label(14, weight: .regular)))
                                .foregroundStyle(.black)
                            Spacer(minLength: 0)
                        }
                    }
                }
            case "event_created", "event_updated":
                HStack {
                    triviaHeader("calendar", message.kind == "event_created" ? "NEW EVENT" : "EVENT UPDATED")
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.accent)
                }
                Text(message.meta?.title ?? message.text)
                    .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                if let when = eventWhen(message.meta) {
                    Label(when, systemImage: "clock").font(Theme.label(13)).foregroundStyle(.black)
                }
                if let rep = recurrenceLabel(message.meta) {
                    Label(rep, systemImage: "repeat").font(Theme.label(13)).foregroundStyle(.black)
                }
                if let loc = message.meta?.location, !loc.isEmpty {
                    Label(loc, systemImage: "mappin.and.ellipse").font(Theme.label(13)).foregroundStyle(.black)
                }
                Text(Copy.calendarCardHint).font(Theme.label(12)).foregroundStyle(Theme.textDim)
            #if !JUSTICE_LEAGUE
            case "recipe_new":
                HStack {
                    triviaHeader("book.closed.fill", "NEW RECIPE")
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.accent)
                }
                HStack(alignment: .center, spacing: 12) {
                    RecipeChatThumb(photoPath: message.meta?.photoPath, category: message.meta?.category, size: 60)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(message.meta?.title ?? message.text)
                            .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                        if let c = message.meta?.category.flatMap(RecipeCategory.init(rawValue:)) {
                            Text(c.title).font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.highlight)
                        }
                        if let n = message.meta?.name {
                            Text("from \(n)").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                        }
                    }
                    Spacer(minLength: 0)
                }
                Text("Tap to view in the Recipe Book.").font(Theme.label(12)).foregroundStyle(Theme.textDim)
            case "signup_new":
                let kind = message.meta?.signupKind.flatMap(SignupKind.init(rawValue:)) ?? .event
                HStack {
                    triviaHeader("list.clipboard.fill", "NEW SIGN-UP")
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.accent)
                }
                HStack(alignment: .center, spacing: 12) {
                    SignupKindTile(kind: kind, size: 60)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(message.meta?.title ?? message.text)
                            .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                        Text([kind.title,
                              [message.meta?.eventDate.flatMap(SignupDate.parse).map(SignupDate.long),
                               SignupTime.range(message.meta?.eventTime, nil)]
                                .compactMap { $0 }.joined(separator: " at ")]
                                .filter { !$0.isEmpty }.joined(separator: ", "))
                            .font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.highlight)
                        if let n = message.meta?.name {
                            Text("from \(n)").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                        }
                    }
                    Spacer(minLength: 0)
                }
                Text("Tap to sign up.").font(Theme.label(12)).foregroundStyle(Theme.textDim)
            #endif
            case "trip_update":
                let items = message.meta?.tripItems ?? []
                let kind = message.meta?.tripKind.flatMap(TripKind.init(rawValue:)) ?? .other
                let action = message.meta?.action
                HStack {
                    triviaHeader("list.bullet.clipboard.fill", action == "updated" ? "PLAN UPDATED" : "PLANS")
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.accent)
                }
                if items.count > 1 {
                    VStack(alignment: .leading, spacing: 8) {
                        if let ev = message.meta?.title {
                            Text(ev).font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                        }
                        ForEach(Array(items.prefix(4).enumerated()), id: \.offset) { _, it in
                            let k = it.kind.flatMap(TripKind.init(rawValue:)) ?? .other
                            HStack(spacing: 10) {
                                ZStack {
                                    Theme.surfaceHi
                                    Image(systemName: k.icon).font(.system(size: 14)).foregroundStyle(Theme.accent)
                                }
                                .frame(width: 30, height: 30)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                                Text(it.title ?? k.title).font(Theme.label(14, weight: .medium)).foregroundStyle(.black).lineLimit(1)
                            }
                        }
                        if items.count > 4 {
                            Text("and \(items.count - 4) more").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                        }
                        if let n = message.meta?.name {
                            Text("Shared by \(n)").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                        }
                    }
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        ZStack {
                            Theme.surfaceHi
                            Image(systemName: kind.icon).font(.system(size: 22)).foregroundStyle(Theme.accent)
                        }
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(message.meta?.itemTitle ?? message.text)
                                .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                            if let ev = message.meta?.title {
                                Text("\(kind.title) for \(ev)").font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.highlight)
                            }
                            if let n = message.meta?.name {
                                Text("\(action == "updated" ? "Updated" : "Added") by \(n)")
                                    .font(Theme.label(13)).foregroundStyle(Theme.textDim)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                Text("Tap to see the plans.").font(Theme.label(12)).foregroundStyle(Theme.textDim)
            case "event_cancelled":
                HStack(spacing: 8) {
                    Image(systemName: "calendar.badge.minus")
                    Text("EVENT CANCELLED").font(Theme.label(12, weight: .bold)).tracking(1.5)
                }
                .foregroundStyle(Theme.warning)
                Text(message.meta?.title ?? message.text)
                    .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                if let when = eventWhen(message.meta) {
                    Label(when, systemImage: "clock").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                }
                if let rep = recurrenceLabel(message.meta) {
                    Label(rep, systemImage: "repeat").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                }
            case "pickem_new":
                HStack(spacing: 8) {
                    if let sp = message.meta?.sport {
                        Text(sp.tag).font(Theme.label(11, weight: .bold)).tracking(1)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.accent).clipShape(Capsule())
                    }
                    Text("NEW PICK 'EM").font(Theme.label(12, weight: .bold)).tracking(1.5).foregroundStyle(Theme.accent)
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.accent)
                }
                HStack(spacing: 8) {
                    Text("\(message.meta?.sideA ?? "") @ \(message.meta?.sideB ?? "")")
                        .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                    if message.meta?.neutralSite == true {
                        Text("NEUTRAL SITE")
                            .font(Theme.label(10, weight: .bold)).tracking(0.5)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.accentDeep).clipShape(Capsule())
                    }
                    Spacer(minLength: 0)
                }
                if let spread = pickemSpread(message.meta) {
                    Text(spread).font(Theme.label(13, weight: .regular)).foregroundStyle(.black)
                }
                if let lock = pickemLockWhen(message.meta) {
                    Text("Locks \(lock)").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                }
                Text("Tap to make your pick in the MWR tab.").font(Theme.label(12)).foregroundStyle(Theme.textDim)
            case "pickem_result":
                HStack(spacing: 8) {
                    if let sp = message.meta?.sport {
                        Text(sp.tag).font(Theme.label(11, weight: .bold)).tracking(1)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.accent).clipShape(Capsule())
                    }
                    Text("PICK 'EM FINAL").font(Theme.label(12, weight: .bold)).tracking(1.5).foregroundStyle(Theme.accent)
                    Spacer()
                    if message.meta?.neutralSite == true {
                        Text("NEUTRAL SITE")
                            .font(Theme.label(10, weight: .bold)).tracking(0.5)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.accentDeep).clipShape(Capsule())
                    }
                }
                if let meta = message.meta, let a = meta.sideA, let b = meta.sideB {
                    VStack(spacing: 6) {
                        pickemFinalRow(name: a, line: pickemLine(meta.spreadA, forA: true),
                                       score: meta.scoreA, win: meta.result == "a")
                        pickemFinalRow(name: b, line: pickemLine(meta.spreadA, forA: false),
                                       score: meta.scoreB, win: meta.result == "b")
                    }
                }
                if let w = message.meta?.winner, !w.isEmpty {
                    (Text("Result: ").font(Theme.label(15, weight: .bold))
                        + Text(w).font(Theme.label(15, weight: .regular)))
                        .foregroundStyle(.black)
                }
                let pickemResults = message.meta?.results ?? []
                if !pickemResults.isEmpty {
                    Divider().overlay(Theme.accentDeep)
                    ForEach(Array(pickemResults.enumerated()), id: \.offset) { _, r in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: gradeIcon(r.correct)).foregroundStyle(gradeColor(r.correct))
                                .font(.system(size: 15))
                            (Text("\(r.name): ").font(Theme.label(14, weight: .semibold))
                                + Text(r.answer).font(Theme.label(14, weight: .regular)))
                                .foregroundStyle(.black)
                            Spacer(minLength: 0)
                        }
                    }
                }
            case "pickem_missing":
                HStack(spacing: 8) {
                    Image(systemName: "trophy.fill").foregroundStyle(Theme.accent)
                    Text("PICK 'EMS").font(Theme.label(12, weight: .bold)).tracking(1.5).foregroundStyle(Theme.accent)
                    Spacer()
                    if let n = message.meta?.count {
                        Text("\(n) Pick 'Em\(n == 1 ? "" : "s")").font(Theme.label(12, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.accent).clipShape(Capsule())
                    }
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.accent)
                }
                Text("Get your picks in.")
                    .font(Theme.label(16, weight: .semibold)).foregroundStyle(.black)
                Text("Tap to make your picks in the MWR tab.").font(Theme.label(12)).foregroundStyle(Theme.textDim)
            default:
                Text(message.text).font(Theme.label(15)).foregroundStyle(.black)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16)
            .strokeBorder((message.kind == "event_cancelled" ? Theme.warning : Theme.accent).opacity(0.5), lineWidth: 1.5))
    }

    // "Fri Jul 20 · 6:00 PM" (single day) or "Fri Jul 20 – Sat Jul 21" (multi-day),
    // in Central time, from the ISO timestamps stored in the card meta.
    private func eventWhen(_ meta: CardMeta?) -> String? {
        guard let sStr = meta?.startsAt, let s = SupabaseManager.flexibleDate(from: sStr) else { return nil }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = Config.timeZone
        let f = DateFormatter(); f.timeZone = Config.timeZone
        if let eStr = meta?.endsAt, let e = SupabaseManager.flexibleDate(from: eStr), !cal.isDate(s, inSameDayAs: e) {
            f.dateFormat = "EEE MMM d"
            return "\(f.string(from: s)) to \(f.string(from: e))"
        }
        f.dateFormat = "EEE MMM d, h:mm a"
        return f.string(from: s)
    }

    private func recurrenceLabel(_ meta: CardMeta?) -> String? {
        guard let rec = meta?.recurrence, let r = Recurrence(rawValue: rec), r != .none else { return nil }
        return r.label   // "Every week", etc.
    }

    // "Chiefs -3.5" (favorite + points) or "Pick 'em (no spread)" from a matchup card.
    private func pickemSpread(_ meta: CardMeta?) -> String? {
        guard let meta, let sp = meta.spreadA, let a = meta.sideA, let b = meta.sideB else { return nil }
        if sp == 0 { return "(Pick)" }   // straight-up — no spread
        let fav = sp < 0 ? a : b
        let pts = abs(sp)
        let ptsStr = pts.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(pts)) : String(pts)
        return "\(fav) (-\(ptsStr))"
    }

    private func pickemLockWhen(_ meta: CardMeta?) -> String? {
        guard let str = meta?.lockAt, let d = SupabaseManager.flexibleDate(from: str) else { return nil }
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "EEE MMM d, h:mm a"
        return f.string(from: d)
    }

    // A team's line from side A's spread: "PK", "-3.5", "+3.5".
    private func pickemLine(_ spreadA: Double?, forA: Bool) -> String {
        guard let sp = spreadA else { return "" }
        let v = forA ? sp : -sp
        if v == 0 { return "(Pick)" }   // straight-up pick 'em — no spread
        let n = v.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(v)) : String(v)
        return "(" + (v > 0 ? "+" : "") + n + ")"
    }

    // One stacked team row on the final card: name · line ...... score. The covering
    // team is shown entirely in green (name, spread, and score).
    private func pickemFinalRow(name: String, line: String, score: Int?, win: Bool) -> some View {
        let color: Color = win ? Avatars.badgeGreen : .black
        return HStack(spacing: 8) {
            Text(name)
                .font(Theme.label(15, weight: win ? .bold : .semibold))
                .foregroundStyle(color)
            Text(line).font(Theme.label(13, weight: .bold))
                .foregroundStyle(win ? Avatars.badgeGreen : Theme.textDim)
            Spacer()
            if let score {
                Text("\(score)").font(Theme.label(15, weight: .heavy)).foregroundStyle(color)
            }
        }
    }

    private func triviaHeader(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(title).font(Theme.label(12, weight: .bold)).tracking(1.5)
        }
        .foregroundStyle(Theme.accent)
    }
    private func gradeIcon(_ c: Bool?) -> String {
        switch c { case .some(true): return "checkmark.circle.fill"; case .some(false): return "xmark.circle.fill"; case .none: return "minus.circle" }
    }
    private func gradeColor(_ c: Bool?) -> Color {
        switch c { case .some(true): return Avatars.badgeGreen; case .some(false): return Theme.warning; case .none: return Theme.textDim }
    }

    private var standardLayout: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if isMine { Spacer(minLength: 40) }
            if !isMine {
                // Fixed-width circle only (no codename), bottom-aligned — so every
                // received bubble shares the same left edge and the avatar lines up
                // with the bottom of its message.
                if lastInGroup {
                    AvatarBadge(avatar: Avatars.find(message.member?.avatar), size: 32, memberId: message.memberId)
                } else {
                    Color.clear.frame(width: 32)
                }
            }
            VStack(alignment: isMine ? .trailing : .leading, spacing: 3) {
                if !isMine && firstInGroup {
                    Text(message.senderName)
                        .font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
                        .padding(.leading, 4)
                }
                bubble
                if lastInGroup && message.isEdited { editedLabel }
            }
            if !isMine { Spacer(minLength: 40) }
        }
    }

    // Reply from someone else: quoted mini-message (small avatar + small bubble,
    // no name) above the reply (avatar + name + bubble). A line behind the two
    // avatars connects them.
    private func receivedReplyLayout(_ replied: ChatMessage) -> some View {
        ZStack(alignment: .topLeading) {
            // Connector runs behind the opaque avatars so it only shows in the gap
            // between them: top padding (24) sits at/under the small avatar's top,
            // bottom padding (32) reaches the large avatar's top.
            Rectangle().fill(Theme.line)
                .frame(width: 2)
                .padding(.leading, 15)     // centered on the 32-wide avatar column
                .padding(.top, 24)
                .padding(.bottom, 32)
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .bottom, spacing: 8) {
                    AvatarBadge(avatar: Avatars.find(replied.member?.avatar), size: 24, memberId: replied.memberId)
                        .frame(width: 32)
                    miniBubble(replied, mine: false)
                    Spacer(minLength: 40)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    AvatarBadge(avatar: Avatars.find(message.member?.avatar), size: 32, memberId: message.memberId)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(message.senderName)
                            .font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
                            .padding(.leading, 4)
                        bubble
                        if message.isEdited { editedLabel }
                    }
                    Spacer(minLength: 40)
                }
            }
        }
    }

    // My reply: quoted mini-message (right-aligned) above my reply bubble.
    // My own reply: the quoted message sits above my reply bubble, both
    // right-aligned (no avatar, like iMessage) so sent messages keep one right edge.
    private func mineReplyLayout(_ replied: ChatMessage) -> some View {
        HStack(spacing: 8) {
            Spacer(minLength: 40)
            VStack(alignment: .trailing, spacing: 5) {
                miniBubble(replied, mine: true)
                bubble
                if message.isEdited { editedLabel }
            }
        }
    }

    private func miniBubble(_ replied: ChatMessage, mine: Bool) -> some View {
        Button { onTapReply(replied.id) } label: {
            Text(replied.preview)
                .font(Theme.label(13)).foregroundStyle(Theme.textDim)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .padding(mine ? .trailing : .leading, BubbleShape.tail)
                .background(BubbleShape(isMine: mine).fill(Theme.surface))
                .overlay(BubbleShape(isMine: mine).stroke(Theme.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var editedLabel: some View {
        Text("Edited")
            .font(Theme.label(10, weight: .regular)).foregroundStyle(Theme.textDim)
            .padding(.horizontal, 4)
    }

    // Attaches the reaction badge to a specific content element (the image, or the
    // text bubble) rather than the whole message column — so an image is treated as
    // its own message and the badge lands on its corner even when a caption makes
    // the column wider.
    @ViewBuilder
    private func reactable(_ content: some View) -> some View {
        content.overlay(alignment: isMine ? .topLeading : .topTrailing) {
            if !reactions.isEmpty {
                ReactionBadges(reactions: reactions, myMemberId: myMemberId)
                    // Floats up ~12pt into the uniform gap above the bubble; its
                    // lower edge sits at the bubble's top padding so it never
                    // covers text and never touches the message above.
                    .offset(x: isMine ? -10 : 10, y: -12)
                    // Tapping the badge opens the same overlay as a long-press, which
                    // now shows who reacted above the picker.
                    .onTapGesture { onLongPress() }
            }
        }
    }

    @ViewBuilder
    private var bubble: some View {
        // Gestures live on each content element (not this container) so a tap on
        // media isn't swallowed by a long-press recognizer on the whole bubble.
        VStack(alignment: isMine ? .trailing : .leading, spacing: 4) {
            if message.hasAttachment {
                // The image/media carries the reaction (it's the primary content).
                reactable(AttachmentBubble(message: message,
                                           uploadProgress: uploadProgress,
                                           onOpenMedia: { onOpenMedia(message) },
                                           onOpenFile: onOpenFile,
                                           onLongPress: onLongPress))
            }
            if message.hasText {
                let link = firstWebLink(in: message.text)
                // When the message is nothing but a link, show only the preview
                // card (skip the raw URL bubble).
                if !(link != nil && isBareLink(message.text)) {
                    let attr = linkifiedText(message.text)
                    // The bubble hugs its text; the width cap lives on the OUTER frame
                    // (around the finished bubble), not on the text — so a short single
                    // line shrinks to fit, while a long message wraps at the cap. The
                    // frame's alignment keeps mine right / received left.
                    let textBubble = Text(attr)
                        .font(Theme.label(16, weight: .regular))
                        .foregroundStyle(isMine ? .black : Theme.textPrimary)
                        .tint(isMine ? .black : Theme.accent)   // color for tappable links
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .padding(isMine ? .trailing : .leading, BubbleShape.tail)
                        .background(BubbleShape(isMine: isMine).fill(isMine ? Theme.accent : Theme.surface))
                        .overlay(BubbleShape(isMine: isMine).stroke(Theme.line, lineWidth: isMine ? 0 : 1))
                        .onLongPressGesture { onLongPress() }
                    // Text-only messages carry the reaction on the bubble (an overlay
                    // pinned to the hugging bubble's corner); an image already has it.
                    Group {
                        if message.hasAttachment { textBubble } else { reactable(textBubble) }
                    }
                    .frame(maxWidth: Self.bubbleMaxWidth, alignment: isMine ? .trailing : .leading)
                }
                if let link {
                    LinkPreviewCard(url: link)
                        .onLongPressGesture { onLongPress() }
                }
            }
        }
    }

    private func timeLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.timeZone = Config.timeZone
        f.dateFormat = "h:mm a"   // time only; the date lives in the section separators
        return f.string(from: date)
    }
}

// Animated "… is typing" bubble.
struct TypingIndicator: View {
    let names: [String]
    @State private var phase = 0

    private var label: String {
        switch names.count {
        case 0: return ""
        case 1: return "\(names[0]) is typing"
        case 2: return "\(names[0]) & \(names[1]) are typing"
        default: return "Several people are typing"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(0..<3) { i in
                    Circle().fill(.black.opacity(phase == i ? 0.9 : 0.3)).frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
            Text(label).font(Theme.label(11)).foregroundStyle(.black)
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(350))
                phase = (phase + 1) % 3
            }
        }
    }
}

// Tapback badges shown on a bubble corner.
struct ReactionBadges: View {
    let reactions: [MessageReaction]
    let myMemberId: UUID?

    private var grouped: [(emoji: String, count: Int)] {
        var counts: [String: Int] = [:]
        for r in reactions { counts[r.emoji, default: 0] += 1 }
        return counts.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    }
    private var mine: Bool { reactions.contains { $0.memberId == myMemberId } }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(grouped.prefix(3), id: \.emoji) { g in
                Text(g.emoji).font(.system(size: 13))
            }
            if reactions.count > 1 {
                Text("\(reactions.count)").font(Theme.label(10, weight: .bold)).foregroundStyle(.black)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(Theme.surface)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(mine ? Theme.accent : Theme.line, lineWidth: mine ? 1.5 : 1))
        .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
    }
}

// MARK: - Long-press reaction + actions overlay

struct ReactionOverlay: View {
    let message: ChatMessage
    let isMine: Bool
    var isSystem: Bool = false
    var isAdmin: Bool = false
    let myReaction: String?
    let reactions: [MessageReaction]
    let reactorMember: (UUID) -> Member?
    let onReact: (String) -> Void
    let onReply: () -> Void
    let onCopy: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onReport: () -> Void
    let onBlock: () -> Void
    let onDismiss: () -> Void

    @State private var showEmojiPicker = false

    private let tapbacks = ["❤️", "👍", "👎", "🙏", "😂", "‼️"]
    private let palette = [
        "❤️","🩶","🔥","🎯","💯","👏","🙌","🤝","💪","🫡","🎉","⭐️","😂","🤣","😅","😊",
        "😎","😍","🥳","😮","😯","🤯","🥶","😤","🤔","🙄","😬","😢","😭","😡","👍","👎",
        "👌","🤙","✊","👊","🙏","🫶","👀","🧠","🏈","🏀","⚾️","⛳️","🍺","🥃","☕️","🇺🇸",
        "✅","❌","‼️","❓","💥","🚀","🫢","🤷","🫠","😴","🤠","🦅","⚡️","🏆","📸","🎬"
    ]

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
                .onTapGesture { onDismiss() }
            VStack(alignment: isMine ? .trailing : .leading, spacing: 14) {
                if showEmojiPicker {
                    emojiPicker
                } else {
                    // Who already reacted (avatar with their emoji above it), centered
                    // over the tapback picker used to add/change a reaction.
                    VStack(alignment: .center, spacing: 12) {
                        if !reactions.isEmpty { reactorsSummary }
                        reactionBar
                    }
                }

                // Message preview
                Text(message.preview.isEmpty ? "Attachment" : message.preview)
                    .font(Theme.label(15)).foregroundStyle(isMine ? .black : Theme.textPrimary)
                    .lineLimit(3)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(isMine ? Theme.accent : Theme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .frame(maxWidth: 300, alignment: isMine ? .trailing : .leading)

                if !showEmojiPicker {
                    // Actions
                    VStack(spacing: 0) {
                        actionRow("Reply", "arrowshape.turn.up.left", action: onReply)
                        if message.hasText {
                            Divider()
                            actionRow("Copy", "doc.on.doc", action: onCopy)
                        }
                        if isMine && message.hasText && !isSystem {
                            Divider()
                            actionRow("Edit", "pencil", action: onEdit)
                        }
                        if isMine && !isSystem {
                            Divider()
                            actionRow("Delete", "trash", role: .destructive, action: onDelete)
                        }
                        // Admins can remove a system card (Ops/Intel announcement) that's
                        // wrong or just noise.
                        if isSystem && isAdmin {
                            Divider()
                            actionRow("Delete", "trash", role: .destructive, action: onDelete)
                        }
                        if !isMine && !isSystem {
                            Divider()
                            actionRow("Report Message", "flag", action: onReport)
                            Divider()
                            actionRow("Block \(message.senderName)", "hand.raised", role: .destructive, action: onBlock)
                        }
                    }
                    .background(Theme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
                    .frame(maxWidth: 260)
                }
            }
            .frame(maxWidth: .infinity, alignment: isMine ? .trailing : .leading)
            .padding(.horizontal, 20)
        }
    }

    // Reactions grouped by emoji (keeping first-seen order) so the same reaction
    // shows one icon over a stack of the people who used it.
    private var groupedReactions: [(emoji: String, members: [UUID])] {
        var order: [String] = []
        var map: [String: [UUID]] = [:]
        for r in reactions {
            if map[r.emoji] == nil { order.append(r.emoji) }
            map[r.emoji, default: []].append(r.memberId)
        }
        return order.map { (emoji: $0, members: map[$0] ?? []) }
    }

    // iMessage-style "who reacted" panel: one emoji per reaction type above the
    // (overlapping) avatars of everyone who used it. Width hugs its contents.
    private var reactorsSummary: some View {
        HStack(spacing: 14) {
            ForEach(groupedReactions, id: \.emoji) { group in
                VStack(spacing: 3) {
                    Text(group.emoji).font(.system(size: 18))
                    HStack(spacing: -12) {   // overlap avatars using the same emoji
                        ForEach(Array(group.members.enumerated()), id: \.offset) { _, mid in
                            AvatarBadge(avatar: Avatars.find(reactorMember(mid)?.avatar), size: 34, memberId: mid)
                                .padding(2)
                                .background(Theme.surface, in: Circle())
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.line))
        .fixedSize()
    }

    // The quick tapbacks plus a "+" to pick any emoji.
    private var reactionBar: some View {
        HStack(spacing: 8) {
            ForEach(tapbacks, id: \.self) { emoji in
                Button { onReact(emoji) } label: {
                    Text(emoji).font(.system(size: 30))
                        .padding(6)
                        .background(myReaction == emoji ? Theme.accent.opacity(0.3) : .clear)
                        .clipShape(Circle())
                }
            }
            Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { showEmojiPicker = true } } label: {
                Image(systemName: "plus").font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 38, height: 38)
                    .background(Theme.surfaceHi).clipShape(Circle())
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(Theme.surface).clipShape(Capsule())
        .overlay(Capsule().strokeBorder(Theme.line))
    }

    // Full emoji grid opened from the "+".
    private var emojiPicker: some View {
        VStack(spacing: 0) {
            HStack {
                Button { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { showEmojiPicker = false } } label: {
                    Image(systemName: "chevron.left").font(.system(size: 15, weight: .bold)).foregroundStyle(.black)
                }
                Spacer()
                Text("REACT").font(Theme.label(12, weight: .bold)).tracking(1.5).foregroundStyle(Theme.textDim)
                Spacer()
                Image(systemName: "chevron.left").opacity(0)   // balance
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 8)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 6)], spacing: 6) {
                    ForEach(palette, id: \.self) { emoji in
                        Button { onReact(emoji) } label: {
                            Text(emoji).font(.system(size: 28))
                                .frame(width: 44, height: 44)
                                .background(myReaction == emoji ? Theme.accent.opacity(0.3) : .clear)
                                .clipShape(Circle())
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
            .frame(height: 240)
        }
        .frame(maxWidth: 320)
        .background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Theme.line))
    }

    private func actionRow(_ title: String, _ icon: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            HStack {
                Text(title).font(Theme.label(16, weight: .medium))
                Spacer()
                Image(systemName: icon)
            }
            .foregroundStyle(role == .destructive ? Theme.warning : .black)
            .padding(.horizontal, 16).padding(.vertical, 13)
        }
    }
}

// MARK: - Attachment rendering

struct AttachmentBubble: View {
    let message: ChatMessage
    var uploadProgress: Double? = nil
    let onOpenMedia: () -> Void
    let onOpenFile: (ChatMessage) -> Void
    let onLongPress: () -> Void

    // Size used to reserve the bubble's box before the media loads. Prefer the size
    // baked into the message (new sends); fall back to the device dims cache, which
    // the prefetcher fills for legacy images ahead of the scroll — so older history
    // reserves its box too and rows don't resize (no scroll bounce).
    private var reserved: CGSize? {
        if let w = message.attachmentWidth, let h = message.attachmentHeight, w > 0, h > 0 {
            return CGSize(width: w, height: h)
        }
        if let path = message.attachmentPath { return ImageDimsCache.size(for: path) }
        return nil
    }

    var body: some View {
        if let path = message.attachmentPath {
            mediaView(path)
                // While an attachment is uploading, show its progress (a determinate
                // ring once bytes start flowing, a spinner until then).
                .overlay {
                    if message.sendState == .sending {
                        if let p = uploadProgress, p > 0 {
                            UploadProgressBadge(progress: p)
                        } else {
                            ProgressView().tint(.white)
                                .padding(12)
                                .background(.black.opacity(0.4), in: Circle())
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private func mediaView(_ path: String) -> some View {
        switch message.attachmentKind {
        case .image: ImageAttachment(path: path, reserved: reserved, onTap: onOpenMedia, onLongPress: onLongPress)
        case .gif:   GifAttachment(path: path, reserved: reserved, onTap: onOpenMedia, onLongPress: onLongPress)
        case .video: VideoAttachment(path: path, onTap: onOpenMedia, onLongPress: onLongPress)
        case .audio:
            AudioAttachment(path: path)
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in onLongPress() })
        case .file, .none:
            FileAttachment(message: message, onOpen: onOpenFile)
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in onLongPress() })
        }
    }
}

// Exact fitted size within the 240×300 bubble box, preserving aspect ratio.
private func fittedMedia(_ size: CGSize) -> CGSize {
    let maxW: CGFloat = 240, maxH: CGFloat = 300
    guard size.width > 0, size.height > 0 else { return CGSize(width: maxW, height: maxH) }
    let scale = min(maxW / size.width, maxH / size.height)
    return CGSize(width: size.width * scale, height: size.height * scale)
}

struct ImageAttachment: View {
    let path: String
    var reserved: CGSize? = nil    // size from the message, to reserve the box early
    let onTap: () -> Void
    let onLongPress: () -> Void
    @State private var image: UIImage?

    var body: some View {
        // Prefer the size baked into the message so the bubble reserves its exact
        // box before the photo loads (no layout jump); fall back to the decoded
        // image's size, or the placeholder's intrinsic size for legacy rows.
        let box = (reserved ?? image?.size).map(fittedMedia)
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                AttachPlaceholder(system: nil)
            }
        }
        .frame(width: box?.width, height: box?.height)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture { onTap() }
        .onLongPressGesture { onLongPress() }
        .task(id: path) {
            // A still-uploading photo shows its local preview; everything else loads
            // (and disk-caches) from storage.
            if let local = LocalMediaStore.image(forPath: path) { image = local }
            else { image = await PhotoLoader.load(path: path, maxPixel: 900) }   // ~240pt bubble @3x
        }
    }
}

struct GifAttachment: View {
    let path: String
    var reserved: CGSize? = nil
    let onTap: () -> Void
    let onLongPress: () -> Void
    @State private var image: UIImage?

    var body: some View {
        let box = reserved.map(fittedMedia)
        Group {
            if let image {
                // Preserve the GIF's aspect ratio but fit it within the bubble,
                // shrinking to the container the same way images do (a fixed
                // frame would overflow instead of shrinking to fit).
                GifImageView(image: image)
                    .aspectRatio(image.size, contentMode: .fit)
                    .frame(maxWidth: 240, maxHeight: 300)
            } else {
                AttachPlaceholder(system: nil).frame(width: box?.width, height: box?.height)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture { onTap() }
        .onLongPressGesture { onLongPress() }
        .task(id: path) {
            if let local = LocalMediaStore.image(forPath: path) { image = local }
            else { image = await GifLoader.load(path: path) }
        }
    }
}

struct VideoAttachment: View {
    let path: String
    let onTap: () -> Void
    let onLongPress: () -> Void
    @State private var poster: UIImage?

    var body: some View {
        ZStack {
            if let poster {
                Image(uiImage: poster).resizable().scaledToFill()
            } else {
                AttachPlaceholder(system: nil)
            }
            Image(systemName: "play.circle.fill")
                .font(.system(size: 44)).foregroundStyle(.white)
                .shadow(radius: 4)
        }
        .frame(width: 240, height: 180)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture { onTap() }
        .onLongPressGesture { onLongPress() }
        .task(id: path) { poster = await VideoThumb.cachedPoster(path: path) }
    }
}

// First-frame poster for a video thumbnail, cached (memory + disk) so we only
// generate it once per video instead of every time the row scrolls into view.
enum VideoThumb {
    nonisolated(unsafe) private static let cache = NSCache<NSString, UIImage>()

    static func cachedPoster(path: String) async -> UIImage? {
        if let c = cache.object(forKey: path as NSString) { return c }
        let key = "poster:\(path)"
        if let data = MediaStore.cached(key: key), let img = UIImage(data: data) {
            cache.setObject(img, forKey: path as NSString); return img
        }
        guard let url = await ChatImageCache.shared.url(for: path),
              let img = await poster(for: url) else { return nil }
        if let jpeg = img.jpegData(compressionQuality: 0.7) { MediaStore.store(jpeg, key: key) }
        cache.setObject(img, forKey: path as NSString)
        return img
    }

    static func poster(for url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        return await withCheckedContinuation { continuation in
            generator.generateCGImageAsynchronously(for: CMTime(seconds: 0.1, preferredTimescale: 600)) { cg, _, _ in
                continuation.resume(returning: cg.map { UIImage(cgImage: $0) })
            }
        }
    }
}

struct AudioAttachment: View {
    let path: String
    @State private var player: AVPlayer?
    @State private var playing = false
    @State private var endObserver: NSObjectProtocol?

    var body: some View {
        HStack(spacing: 10) {
            Button { toggle() } label: {
                Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 30)).foregroundStyle(Theme.accent)
            }
            Image(systemName: "waveform").font(.system(size: 22)).foregroundStyle(.black)
            Text("Voice message").font(Theme.label(13, weight: .medium)).foregroundStyle(.black)
        }
        .padding(12).frame(maxWidth: 240, alignment: .leading)
        .background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
        .task(id: path) {
            if let url = await ChatImageCache.shared.url(for: path) { player = AVPlayer(url: url) }
        }
    }

    private func toggle() {
        guard let player else { return }
        if playing {
            player.pause(); playing = false
        } else {
            player.seek(to: .zero); player.play(); playing = true
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { _ in
                // Delivered on the main queue; hop to the main actor explicitly.
                Task { @MainActor in playing = false }
            }
        }
    }
}

struct FileAttachment: View {
    let message: ChatMessage
    let onOpen: (ChatMessage) -> Void

    var body: some View {
        Button { onOpen(message) } label: {
            HStack(spacing: 10) {
                Image(systemName: iconName).font(.system(size: 26)).foregroundStyle(.black)
                VStack(alignment: .leading, spacing: 2) {
                    Text(message.attachmentName ?? "File")
                        .font(Theme.label(15, weight: .bold)).foregroundStyle(.black)
                        .lineLimit(1).truncationMode(.middle)
                    Text(fileTypeLabel)
                        .font(Theme.label(10, weight: .bold)).foregroundStyle(.black)
                }
                Spacer(minLength: 4)
                Image(systemName: "arrow.down.circle").font(.system(size: 20)).foregroundStyle(Theme.accent)
            }
            .padding(12)
            .frame(maxWidth: 260, alignment: .leading)
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
        }
        .buttonStyle(.plain)
    }

    private var fileTypeLabel: String {
        let ext = (message.attachmentName as NSString?)?.pathExtension ?? ""
        return ext.isEmpty ? "FILE" : ext.uppercased()
    }

    private var iconName: String {
        let mime = message.attachmentMime ?? ""
        if mime.contains("pdf") { return "doc.richtext.fill" }
        if mime.hasPrefix("audio/") { return "waveform" }
        if mime.hasPrefix("text/") { return "doc.text.fill" }
        if mime.contains("zip") || mime.contains("compressed") { return "doc.zipper" }
        return "doc.fill"
    }
}

// A determinate upload-progress ring with a percentage, shown over a media bubble
// while it uploads.
struct UploadProgressBadge: View {
    let progress: Double
    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.3), lineWidth: 3)
            Circle().trim(from: 0, to: progress)
                .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(Int(progress * 100))%")
                .font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
        }
        .frame(width: 46, height: 46)
        .padding(10)
        .background(.black.opacity(0.4), in: Circle())
        .animation(.linear(duration: 0.15), value: progress)
    }
}

struct AttachPlaceholder: View {
    let system: String?
    var body: some View {
        ZStack {
            Theme.surfaceHi
            if let system { Image(systemName: system).font(.title).foregroundStyle(.black) }
            else { ProgressView() }
        }
        .frame(width: 200, height: 150)
    }
}

// UIImageView animates an animated UIImage automatically.
struct GifImageView: UIViewRepresentable {
    let image: UIImage
    var contentMode: UIView.ContentMode = .scaleAspectFill

    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView()
        v.contentMode = contentMode
        v.clipsToBounds = true
        v.image = image
        // Don't let the image's pixel size dictate layout; fill the given frame.
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        v.setContentHuggingPriority(.defaultLow, for: .vertical)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return v
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {
        uiView.image = image
        uiView.contentMode = contentMode
    }

    // Fill whatever size SwiftUI proposes instead of imposing the image's
    // intrinsic size (which would overflow the screen for large GIFs).
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIImageView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? image.size.width,
               height: proposal.height ?? image.size.height)
    }
}

// Full-screen image viewer.
struct ImageViewer: View {
    let url: URL
    let onClose: () -> Void
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            AsyncImage(url: url) { phase in
                if let image = phase.image { image.resizable().scaledToFit() }
                else { ProgressView().tint(.white) }
            }
            VStack {
                HStack {
                    Spacer()
                    Button { onClose() } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 30)).foregroundStyle(.white).padding()
                    }
                }
                Spacer()
            }
        }
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

// MARK: - Full-screen media

struct FullScreenMedia: Identifiable {
    let id = UUID()
    let path: String
    let kind: AttachmentKind
}

// A clipboard image the sender is previewing before pasting.
struct PreviewImage: Identifiable {
    let id = UUID()
    let image: UIImage
    init(_ image: UIImage) { self.image = image }
}

// A UITextView that hands a pasted image to a handler (instead of inserting it),
// so members can paste an image straight into the compose box like iMessage.
final class PasteHandlingTextView: UITextView {
    var onPasteImage: ((UIImage) -> Void)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        // Offer Paste whenever there's an image, even if there's no text to paste.
        if action == #selector(paste(_:)) && UIPasteboard.general.hasImages { return true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        let pb = UIPasteboard.general
        if pb.hasImages, let image = pb.image {
            onPasteImage?(image)   // stage it for sending; don't insert into the text
            return
        }
        super.paste(sender)        // normal text/URL paste
    }
}

// Growable (1…5 line) multiline compose field that accepts pasted images. Kept as a
// UIViewRepresentable so paste can be intercepted — the text/height/focus bindings
// are guarded to avoid the cursor-jump/typing issues a naïve bridge causes.
struct ComposeTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    @Binding var height: CGFloat
    var onPasteImage: (UIImage) -> Void
    private let maxLines = 5

    func makeUIView(context: Context) -> PasteHandlingTextView {
        let tv = PasteHandlingTextView()
        tv.delegate = context.coordinator
        tv.font = .systemFont(ofSize: 17)
        tv.backgroundColor = .clear
        tv.textColor = UIColor(Theme.textPrimary)
        tv.tintColor = UIColor(Theme.accent)
        tv.isScrollEnabled = false
        tv.textContainerInset = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        tv.textContainer.lineFragmentPadding = 0
        tv.onPasteImage = onPasteImage
        return tv
    }

    func updateUIView(_ uiView: PasteHandlingTextView, context: Context) {
        // Only overwrite text when it genuinely differs and no IME composition is in
        // progress — otherwise the cursor jumps and autocorrect breaks.
        if uiView.text != text && uiView.markedTextRange == nil { uiView.text = text }
        uiView.onPasteImage = onPasteImage
        recalcHeight(uiView)
        if focused && !uiView.isFirstResponder {
            DispatchQueue.main.async { uiView.becomeFirstResponder() }
        } else if !focused && uiView.isFirstResponder {
            DispatchQueue.main.async { uiView.resignFirstResponder() }
        }
    }

    // Always take the width on offer. Without this, a text view that doesn't scroll asks
    // to be as wide as its text on one line, which pushed the whole chat off the screen.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteHandlingTextView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 200, height: proposal.height ?? height)
    }

    fileprivate func recalcHeight(_ view: UITextView) {
        let w = view.bounds.width
        guard w > 0 else { return }
        let fit = view.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude)).height
        let lineH = view.font?.lineHeight ?? 22
        let inset = view.textContainerInset.top + view.textContainerInset.bottom
        let maxH = (lineH * CGFloat(maxLines)).rounded(.up) + inset
        let newH = min(fit, maxH)
        view.isScrollEnabled = fit > maxH + 0.5
        if abs(newH - height) > 0.5 {
            DispatchQueue.main.async { height = newH }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        let parent: ComposeTextView
        init(_ parent: ComposeTextView) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            parent.recalcHeight(textView)
        }
        func textViewDidBeginEditing(_ textView: UITextView) { if !parent.focused { parent.focused = true } }
        func textViewDidEndEditing(_ textView: UITextView) { if parent.focused { parent.focused = false } }
    }
}

// Full-screen viewer for a chat photo, GIF, or video. Photos/GIFs pinch-to-zoom;
// videos play with native controls.
struct FullScreenMediaView: View {
    let media: FullScreenMedia
    let onClose: () -> Void

    @State private var url: URL?
    @State private var gifImage: UIImage?
    @State private var fullImage: UIImage?
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Group {
                switch media.kind {
                case .video:
                    if let player {
                        VideoPlayer(player: player).ignoresSafeArea()
                    } else { ProgressView().tint(.white) }
                case .gif:
                    if let gifImage {
                        ZoomableMedia {
                            GifImageView(image: gifImage, contentMode: .scaleAspectFit)
                        }
                    } else { ProgressView().tint(.white) }
                default:
                    if let fullImage {
                        ZoomableMedia {
                            Image(uiImage: fullImage).resizable().scaledToFit()
                        }
                    } else { ProgressView().tint(.white) }
                }
            }
            // Keep the media within the screen so its size can't push the close
            // button off-screen (a GIF's UIImageView reports an oversized width).
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Pinned to the screen corner regardless of the media's size/rotation.
        .overlay(alignment: .topTrailing) {
            Button { onClose() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 30)).foregroundStyle(.white).padding()
            }
        }
        .task {
            switch media.kind {
            case .gif:
                gifImage = await GifLoader.load(path: media.path)
            case .video:
                if let resolved = await ChatImageCache.shared.url(for: media.path) {
                    url = resolved
                    let p = AVPlayer(url: resolved); player = p; p.play()
                }
            default:
                // Full-resolution decode from the cached bytes (reuses the disk copy
                // the bubble already downloaded).
                fullImage = await PhotoLoader.load(path: media.path, maxPixel: 2600)
            }
        }
        // Let this screen rotate with the device; the rest of the app stays portrait.
        .onAppear {
            OrientationGate.allowsAllOrientations = true
            OrientationGate.refresh(forcePortrait: false)
        }
        .onDisappear {
            OrientationGate.allowsAllOrientations = false
            OrientationGate.refresh(forcePortrait: true)
        }
    }
}

// Wraps content with pinch-to-zoom, pan (when zoomed), and double-tap to toggle.
struct ZoomableMedia<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        content
            .scaleEffect(scale)
            .offset(offset)
            .gesture(
                SimultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in scale = min(max(lastScale * value, 1), 4) }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1 { withAnimation(.easeOut(duration: 0.2)) { offset = .zero; lastOffset = .zero } }
                        },
                    DragGesture()
                        .onChanged { value in
                            guard scale > 1 else { return }
                            offset = CGSize(width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height)
                        }
                        .onEnded { _ in lastOffset = offset }
                )
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.2)) {
                    if scale > 1 { scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero }
                    else { scale = 2; lastScale = 2 }
                }
            }
    }
}

// MARK: - Outgoing attachment prep

struct OutgoingAttachment: Sendable {
    let data: Data
    let kind: AttachmentKind
    let ext: String
    let mime: String
    let name: String?
    var width: Int? = nil    // image/gif pixel size, so recipients reserve the box
    var height: Int? = nil
}

// Reads pixel dimensions straight from encoded image data via ImageIO — no full
// decode, so it's cheap to run on every outgoing photo/GIF.
enum ImageMeta {
    static func pixelSize(_ data: Data) -> (w: Int, h: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0
        else { return nil }
        return (w, h)
    }
}

enum AttachmentPrep {
    static func image(fromData data: Data) -> OutgoingAttachment? {
        guard let jpeg = ImagePrep.jpeg(fromData: data) else { return nil }
        let s = ImageMeta.pixelSize(jpeg)
        return OutgoingAttachment(data: jpeg, kind: .image, ext: "jpg", mime: "image/jpeg",
                                  name: nil, width: s?.w, height: s?.h)
    }
    static func image(from image: UIImage) -> OutgoingAttachment? {
        guard let jpeg = ImagePrep.jpeg(from: image) else { return nil }
        let s = ImageMeta.pixelSize(jpeg)
        return OutgoingAttachment(data: jpeg, kind: .image, ext: "jpg", mime: "image/jpeg",
                                  name: nil, width: s?.w, height: s?.h)
    }
    static func gif(_ data: Data) -> OutgoingAttachment {
        let s = ImageMeta.pixelSize(data)
        return OutgoingAttachment(data: data, kind: .gif, ext: "gif", mime: "image/gif",
                                  name: nil, width: s?.w, height: s?.h)
    }
    static func video(_ data: Data, ext: String, mime: String) -> OutgoingAttachment {
        OutgoingAttachment(data: data, kind: .video, ext: ext, mime: mime, name: nil)
    }
    static func audio(_ data: Data) -> OutgoingAttachment {
        OutgoingAttachment(data: data, kind: .audio, ext: "m4a", mime: "audio/m4a", name: nil)
    }
    // Files that are really media still render inline.
    static func file(_ data: Data, name: String, ext: String, mime: String) -> OutgoingAttachment {
        let kind: AttachmentKind
        if mime == "image/gif" { kind = .gif }
        else if mime.hasPrefix("image/") { kind = .image }
        else if mime.hasPrefix("video/") { kind = .video }
        else { kind = .file }
        let safeExt = ext.isEmpty ? "bin" : ext
        let s = (kind == .image || kind == .gif) ? ImageMeta.pixelSize(data) : nil
        return OutgoingAttachment(data: data, kind: kind, ext: safeExt, mime: mime,
                                  name: kind == .file ? name : nil, width: s?.w, height: s?.h)
    }
}

enum VideoPrep {
    // Storage rejects files over 50 MB; leave headroom.
    static let maxBytes = 45 * 1024 * 1024

    // Re-encode to 720p MP4, then to medium quality if that's still too big.
    // Returns nil when even the smaller version is over the limit.
    nonisolated static func compress(_ url: URL) async -> URL? {
        for preset in [AVAssetExportPreset1280x720, AVAssetExportPresetMediumQuality] {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
            guard let session = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: preset) else { continue }
            session.outputURL = out
            session.outputFileType = .mp4
            session.shouldOptimizeForNetworkUse = true
            await session.export()
            guard session.status == .completed,
                  let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) else {
                try? FileManager.default.removeItem(at: out); continue
            }
            if size <= maxBytes { return out }
            try? FileManager.default.removeItem(at: out)
        }
        return nil
    }
}

enum ImagePrep {
    static func jpeg(fromData data: Data, maxDim: CGFloat = 1280, quality: CGFloat = 0.6) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        return jpeg(from: image, maxDim: maxDim, quality: quality)
    }
    static func jpeg(from image: UIImage, maxDim: CGFloat = 1280, quality: CGFloat = 0.6) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1, maxDim / max(size.width, size.height))
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        let scaled = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: newSize)) }
        return scaled.jpegData(compressionQuality: quality)
    }
}

// Decodes GIF data into an animated UIImage.
enum GIF {
    static func animatedImage(from data: Data) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return UIImage(data: data) }
        let count = CGImageSourceGetCount(src)
        guard count > 1 else { return UIImage(data: data) }
        var frames: [UIImage] = []
        var duration = 0.0
        for i in 0..<count {
            guard let cg = CGImageSourceCreateImageAtIndex(src, i, nil) else { continue }
            frames.append(UIImage(cgImage: cg))
            duration += delay(src, i)
        }
        if duration <= 0 { duration = Double(count) * 0.1 }
        return UIImage.animatedImage(with: frames, duration: duration)
    }

    private static func delay(_ src: CGImageSource, _ i: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
              let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] else { return 0.1 }
        let d = (gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            ?? (gif[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
        return d < 0.02 ? 0.1 : d
    }
}

// MARK: - UIKit pickers

enum CameraResult { case photo(UIImage); case video(URL); case cancelled }

struct CameraPicker: UIViewControllerRepresentable {
    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }
    let onResult: (CameraResult) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onResult: onResult) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onResult: (CameraResult) -> Void
        init(onResult: @escaping (CameraResult) -> Void) { self.onResult = onResult }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let url = info[.mediaURL] as? URL { onResult(.video(url)) }
            else if let image = info[.originalImage] as? UIImage { onResult(.photo(image)) }
            else { onResult(.cancelled) }
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onResult(.cancelled) }
    }
}

// MARK: - Attachment menu (fly-up sheet)

enum AttachKind { case photo, camera, gif, files }

struct AttachMenuSheet: View {
    let onPhoto: () -> Void
    let onCamera: () -> Void
    let onGif: () -> Void
    let onFiles: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                VStack(spacing: 12) {
                    row("Photo Library", "photo.on.rectangle.angled", action: onPhoto)
                    if CameraPicker.isAvailable { row("Camera", "camera.fill", action: onCamera) }
                    row("GIF", "sparkles", action: onGif)
                    row("Files", "folder.fill", action: onFiles)
                    Spacer()
                }
                .padding(20)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { StencilTitle("Attach Media", size: 20) } }
        }
    }

    private func row(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 22)).foregroundStyle(Theme.accent).frame(width: 34)
                Text(title).font(Theme.label(17, weight: .bold)).foregroundStyle(.black)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.black)
            }
            .padding(16)
            .background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Giphy GIF search

struct GiphyItem: Identifiable, Decodable {
    let id: String
    let images: Images
    struct Images: Decodable {
        let fixed_width: GImage
        let downsized: GImage?
    }
    struct GImage: Decodable { let url: String }

    var previewURL: URL? { URL(string: images.fixed_width.url) }
    var sendURL: URL? { URL(string: (images.downsized ?? images.fixed_width).url) }
}

enum GiphyService {
    private struct Response: Decodable { let data: [GiphyItem] }

    static func trending() async -> [GiphyItem] {
        await fetch("https://api.giphy.com/v1/gifs/trending?api_key=\(Config.giphyKey)&limit=24&rating=pg-13")
    }
    static func search(_ query: String) async -> [GiphyItem] {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        return await fetch("https://api.giphy.com/v1/gifs/search?api_key=\(Config.giphyKey)&q=\(q)&limit=24&rating=pg-13")
    }
    private static func fetch(_ urlString: String) async -> [GiphyItem] {
        guard let url = URL(string: urlString),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let resp = try? JSONDecoder().decode(Response.self, from: data) else { return [] }
        return resp.data
    }
}

struct GifPickerView: View {
    let onPick: (Data) -> Void
    @State private var query = ""
    @State private var gifs: [GiphyItem] = []
    @State private var loading = false
    @State private var downloadingId: String?
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool

    private let columns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.black)
                        TextField("", text: $query)
                            .foregroundStyle(Theme.textPrimary)
                            .focused($searchFocused)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Theme.surface).clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(Theme.line))
                    .padding(.horizontal, 16).padding(.top, 8)

                    ScrollView {
                        if !Config.giphyConfigured {
                            gifKeyHint
                        } else if loading {
                            ProgressView().tint(Theme.accent).padding(.top, 40)
                        } else if gifs.isEmpty {
                            Text(query.trimmed.isEmpty ? "Search for a GIF." : "No GIFs found.")
                                .font(Theme.label(14)).foregroundStyle(.black).padding(.top, 40)
                        } else {
                            LazyVGrid(columns: columns, spacing: 6) {
                                ForEach(gifs) { gif in
                                    Button { pick(gif) } label: {
                                        RemoteGif(url: gif.previewURL)
                                            .frame(height: 110)
                                            .frame(maxWidth: .infinity)
                                            .clipped()
                                            .overlay { if downloadingId == gif.id { Color.black.opacity(0.4); ProgressView().tint(.white) } }
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                    }
                                    .disabled(downloadingId != nil)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                        Text("Powered by GIPHY").font(Theme.label(10)).foregroundStyle(.black).padding(.top, 8)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle("Attach GIF", size: 20) }
            }
            .task { loading = true; gifs = await GiphyService.trending(); loading = false }
            .onChange(of: query) { _, q in
                searchTask?.cancel()
                searchTask = Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled else { return }
                    loading = true
                    gifs = q.trimmed.isEmpty ? await GiphyService.trending() : await GiphyService.search(q.trimmed)
                    loading = false
                }
            }
        }
    }

    private var gifKeyHint: some View {
        VStack(spacing: 10) {
            Image(systemName: "wand.and.stars").font(.system(size: 34)).foregroundStyle(Theme.accent)
            Text("GIF search needs a free Giphy key")
                .font(Theme.label(15, weight: .bold)).foregroundStyle(.black)
            Text("Add one at developers.giphy.com, then paste it into Config.swift (giphyKey). Until then, send GIFs from Photo Library or Files.")
                .font(Theme.label(13)).foregroundStyle(.black)
                .multilineTextAlignment(.center)
        }
        .padding(30)
    }

    private func pick(_ gif: GiphyItem) {
        guard Config.giphyConfigured, let url = gif.sendURL else { return }
        downloadingId = gif.id
        Task {
            defer { downloadingId = nil }
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            onPick(data)
        }
    }
}

// A remote GIF that downloads and animates in place.
struct RemoteGif: View {
    let url: URL?
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Theme.surfaceHi
            if let image { GifImageView(image: image) }
            else { ProgressView().tint(Theme.accent) }
        }
        .task(id: url) {
            guard let url, let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            image = GIF.animatedImage(from: data)
        }
    }
}

// Lets PhotosPicker deliver a video as a temp file URL.
struct MovieFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "." + ext)
            try? FileManager.default.removeItem(at: temp)
            try FileManager.default.copyItem(at: received.file, to: temp)
            return MovieFile(url: temp)
        }
    }
}

// MARK: - Shared media & links archive

// A link found in a message body.
struct ChatLink: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let message: ChatMessage
}

// Square grid thumbnail for a photo / gif / video in the archive.
struct MediaThumbnail: View {
    let message: ChatMessage
    let onTap: () -> Void
    @State private var image: UIImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)   // square cell that fills its column
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    AttachPlaceholder(system: message.attachmentKind == .video ? "video" : "photo")
                }
            }
            .overlay {
                if message.attachmentKind == .video {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 30)).foregroundStyle(.white).shadow(radius: 3)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .onTapGesture { onTap() }
            .task(id: message.attachmentPath) {
                guard let path = message.attachmentPath else { return }
                switch message.attachmentKind {
                case .image: image = await PhotoLoader.load(path: path, maxPixel: 450)   // small grid cell
                case .gif:   image = await GifLoader.load(path: path)
                case .video: image = await VideoThumb.cachedPoster(path: path)
                default: break
                }
            }
    }
}

struct ChatArchiveView: View {
    let messages: [ChatMessage]
    @State private var fullScreenMedia: FullScreenMedia?
    @State private var quickLookURL: URL?
    // Categories start collapsed; a section's media/previews aren't built (and so
    // aren't fetched) until it's expanded.
    @State private var expanded: Set<String> = []

    // Newest first for easy recall.
    private var ordered: [ChatMessage] { messages.sorted { $0.createdAt > $1.createdAt } }
    private func media(_ kind: AttachmentKind) -> [ChatMessage] {
        ordered.filter { $0.attachmentKind == kind && $0.attachmentPath != nil }
    }
    private var gifs: [ChatMessage] { media(.gif) }
    private var photos: [ChatMessage] { media(.image) }
    private var videos: [ChatMessage] { media(.video) }
    private var files: [ChatMessage] { media(.file) }
    private var links: [ChatLink] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var out: [ChatLink] = []
        var seen = Set<String>()
        for m in ordered {
            let text = m.body ?? ""
            let range = NSRange(text.startIndex..., in: text)
            for match in detector.matches(in: text, range: range) {
                guard let u = match.url, (u.scheme == "http" || u.scheme == "https"),
                      !seen.contains(u.absoluteString) else { continue }
                seen.insert(u.absoluteString)
                out.append(ChatLink(url: u, message: m))
            }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        mediaSection("Attached Images", photos)
                        linksSection
                        mediaSection("Attached Gifs", gifs)
                        mediaSection("Attached Videos", videos)
                        filesSection
                    }
                    // Clear space below the sheet's grabber for the first header.
                    .padding(.horizontal, 20).padding(.top, 32).padding(.bottom, 24)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .fullScreenCover(item: $fullScreenMedia) { media in
                FullScreenMediaView(media: media) { fullScreenMedia = nil }
            }
            .quickLookPreview($quickLookURL)
        }
    }

    private func openMedia(_ message: ChatMessage) {
        guard let path = message.attachmentPath, let kind = message.attachmentKind else { return }
        fullScreenMedia = FullScreenMedia(path: path, kind: kind)
    }

    private func isExpanded(_ title: String) -> Bool { expanded.contains(title) }

    // Tappable header styled like Intel's "View Responses": centered stencil
    // title with an up/down chevron pinned to the trailing edge.
    private func header(_ title: String) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                if expanded.contains(title) { expanded.remove(title) } else { expanded.insert(title) }
            }
        } label: {
            ZStack {
                StencilTitle(title, size: 20)
                    .frame(maxWidth: .infinity)
                HStack {
                    Spacer()
                    Image(systemName: isExpanded(title) ? "chevron.up" : "chevron.down")
                        .font(.system(size: 14, weight: .bold)).foregroundStyle(.black)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func emptyNote() -> some View {
        Text("Nothing here yet").font(Theme.label(13)).foregroundStyle(Theme.textDim)
    }

    // Gifs / photos / videos rendered exactly like the chat, tappable to full screen.
    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

    // Photos / gifs / videos as a fixed 3-column grid of square thumbnails; a tap
    // opens the item full screen (iMessage-style shared-media grid).
    private func mediaSection(_ title: String, _ items: [ChatMessage]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header(title)
            if isExpanded(title) {
                if items.isEmpty { emptyNote() }
                else {
                    LazyVGrid(columns: gridColumns, spacing: 4) {
                        ForEach(items) { m in
                            MediaThumbnail(message: m) { openMedia(m) }
                        }
                    }
                }
            }
        }
    }

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            header("Attached Files")
            if isExpanded("Attached Files") {
                if files.isEmpty { emptyNote() }
                else {
                    ForEach(files) { m in
                        AttachmentBubble(message: m,
                                         onOpenMedia: {},
                                         onOpenFile: { openFile($0) },
                                         onLongPress: {})
                    }
                }
            }
        }
    }

    private var linksSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            header("Linked Pages")
            if isExpanded("Linked Pages") {
                if links.isEmpty { emptyNote() }
                else {
                    ForEach(links) { link in
                        LinkPreviewCard(url: link.url)
                    }
                }
            }
        }
    }

    private func openFile(_ message: ChatMessage) {
        guard let path = message.attachmentPath else { return }
        Task {
            guard let data = await MediaStore.data(for: path) else { return }   // cached after first open
            let name = message.attachmentName ?? (path as NSString).lastPathComponent
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + name)
            try? data.write(to: temp)
            quickLookURL = temp
        }
    }
}


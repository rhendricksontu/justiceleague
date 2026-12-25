import Foundation
import Supabase

// Forwards URLSession upload progress (0…1) for a chat attachment.
final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    init(_ onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend total: Int64) {
        guard total > 0 else { return }
        onProgress(min(1, Double(totalBytesSent) / Double(total)))
    }
}

// Data access shared by every app: the roster, group chat, calendar events,
// moderation and push tokens. RLS on the server is the real gatekeeper; these
// are just typed helpers over Postgrest.
enum GroupService {
    private static var db: SupabaseClient { SupabaseManager.client }

    // MARK: Members (admin)

    static func allMembers() async throws -> [Member] {
        try await db
            .from("members")
            .select()
            .order("display_name", ascending: true)
            .execute().value
    }

    struct NewMember: Encodable {
        let phone: String
        let display_name: String
        let is_admin: Bool
        let is_trivia_master: Bool
        let is_bookie: Bool
        let is_active: Bool
    }

    static func addMember(phone: String, name: String, admin: Bool, master: Bool, bookie: Bool) async throws {
        try await db.from("members").insert(
            NewMember(phone: phone, display_name: name, is_admin: admin,
                      is_trivia_master: master, is_bookie: bookie, is_active: true)
        ).execute()
    }

    struct MemberPatch: Encodable {
        let phone: String
        let display_name: String
        let is_admin: Bool
        let is_trivia_master: Bool
        let is_bookie: Bool
        let is_active: Bool
    }

    static func updateMember(_ m: Member) async throws {
        try await db.from("members").update(
            MemberPatch(phone: m.phone, display_name: m.displayName, is_admin: m.isAdmin,
                        is_trivia_master: m.isTriviaMaster, is_bookie: m.isBookie, is_active: m.isActive)
        ).eq("id", value: m.id).execute()
    }

    static func deleteMember(id: UUID) async throws {
        try await db.from("members").delete().eq("id", value: id).execute()
    }

    // A member updating their own name + phone (via the security-definer RPC).
    static func updateMyProfile(name: String, phone: String) async throws {
        try await db.rpc("update_my_profile",
                         params: ["new_name": name, "new_phone": phone]).execute()
    }

    static func setMyVenmo(_ username: String?) async throws {
        struct P: Encodable {
            let p_venmo: String?
            func encode(to e: Encoder) throws { var c = e.container(keyedBy: K.self); try c.encode(p_venmo, forKey: .p_venmo) }
            enum K: String, CodingKey { case p_venmo }
        }
        try await db.rpc("set_my_venmo", params: P(p_venmo: username)).execute()
    }

    struct AvatarParam: Encodable {
        let new_avatar: String?
        enum CodingKeys: String, CodingKey { case new_avatar }
        // Always send the key (as null when clearing) so the RPC receives an
        // argument; the synthesized encoder would otherwise omit a nil optional.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            if let v = new_avatar { try c.encode(v, forKey: .new_avatar) }
            else { try c.encodeNil(forKey: .new_avatar) }
        }
    }
    static func setMyAvatar(_ id: String?) async throws {
        try await db.rpc("set_my_avatar", params: AvatarParam(new_avatar: id)).execute()
    }

    // MARK: Group chat

    static let chatSelect = "id, member_id, body, attachment_path, attachment_kind, attachment_name, attachment_mime, attachment_width, attachment_height, reply_to, edited_at, created_at, kind, meta, member:members!messages_member_id_fkey(display_name, avatar)"

    // Most recent messages (joined with sender name + avatar), oldest-first for display.
    // Returns messages oldest-first for display. `before` fetches the page of
    // messages older than that timestamp (for scroll-up pagination).
    static func messages(limit: Int = 40, before: Date? = nil) async throws -> [ChatMessage] {
        var query = db.from("messages").select(chatSelect)
        if let before {
            query = query.lt("created_at", value: iso8601(before))
        }
        let rows: [ChatMessage] = try await query
            .order("created_at", ascending: false)
            .limit(limit)
            .execute().value
        return rows.reversed()
    }

    private static func iso8601(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    struct NewChatMessage: Encodable {
        let id: String
        let member_id: UUID
        let body: String?
        let attachment_path: String?
        let attachment_kind: String?
        let attachment_name: String?
        let attachment_mime: String?
        let attachment_width: Int?
        let attachment_height: Int?
        let reply_to: String?
    }

    // Whether a message row already exists (used to reconcile a persisted outbox
    // entry that may have been delivered before the app was killed).
    static func messageExists(id: UUID) async throws -> Bool {
        struct Row: Decodable { let id: UUID }
        let rows: [Row] = try await db.from("messages")
            .select("id").eq("id", value: id).limit(1).execute().value
        return !rows.isEmpty
    }

    @discardableResult
    static func sendMessage(id: UUID = UUID(), memberId: UUID, body: String?,
                            attachmentPath: String? = nil, attachmentKind: AttachmentKind? = nil,
                            attachmentName: String? = nil, attachmentMime: String? = nil,
                            attachmentWidth: Int? = nil, attachmentHeight: Int? = nil,
                            replyTo: UUID? = nil) async throws -> ChatMessage {
        let trimmed = body?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await db
            .from("messages")
            .insert(NewChatMessage(id: id.uuidString,
                                   member_id: memberId,
                                   body: (trimmed?.isEmpty ?? true) ? nil : trimmed,
                                   attachment_path: attachmentPath,
                                   attachment_kind: attachmentKind?.rawValue,
                                   attachment_name: attachmentName,
                                   attachment_mime: attachmentMime,
                                   attachment_width: attachmentWidth,
                                   attachment_height: attachmentHeight,
                                   reply_to: replyTo?.uuidString))
            .select(chatSelect)
            .single()
            .execute().value
    }

    struct EditPatch: Encodable { let body: String; let edited_at: String }

    static func editMessage(id: UUID, newBody: String) async throws {
        let now = ISO8601DateFormatter().string(from: Date())
        try await db.from("messages")
            .update(EditPatch(body: newBody, edited_at: now))
            .eq("id", value: id)
            .execute()
    }

    // MARK: Reactions (tapbacks)

    // Only the reactions for the messages currently loaded, so this doesn't grow
    // unbounded as the group racks up tapbacks over time.
    static func reactions(for messageIds: [UUID]) async throws -> [MessageReaction] {
        guard !messageIds.isEmpty else { return [] }
        return try await db.from("message_reactions")
            .select()
            .in("message_id", values: messageIds.map(\.uuidString))
            .execute().value
    }

    struct NewReaction: Encodable { let message_id: UUID; let member_id: UUID; let emoji: String }

    static func setReaction(messageId: UUID, memberId: UUID, emoji: String) async throws {
        try await db.from("message_reactions")
            .upsert(NewReaction(message_id: messageId, member_id: memberId, emoji: emoji),
                    onConflict: "message_id,member_id")
            .execute()
    }

    static func removeReaction(messageId: UUID, memberId: UUID) async throws {
        try await db.from("message_reactions")
            .delete()
            .eq("message_id", value: messageId)
            .eq("member_id", value: memberId)
            .execute()
    }

    // MARK: Calendar events

    static let eventSelect = "id, created_by, title, description, location, starts_at, ends_at, recurrence, recurrence_until, creator:members!events_created_by_fkey(display_name)"

    static func events() async throws -> [CalEvent] {
        try await fetchAllPages { from, to in
            try await db.from("events").select(eventSelect)
                .order("starts_at", ascending: true).order("id")
                .range(from: from, to: to).execute().value
        }
    }

    // Single event (with creator join) for an incremental realtime update.
    static func event(id: UUID) async throws -> CalEvent? {
        let rows: [CalEvent] = try await db.from("events")
            .select(eventSelect).eq("id", value: id).limit(1).execute().value
        return rows.first
    }

    // Single RSVP (with member-name join) for an incremental realtime update.
    static func rsvp(eventId: UUID, memberId: UUID, occurrence: String) async throws -> EventRSVP? {
        let rows: [EventRSVP] = try await db.from("event_rsvps")
            .select("event_id, member_id, occurrence, status, member:members(display_name)")
            .eq("event_id", value: eventId).eq("member_id", value: memberId)
            .eq("occurrence", value: occurrence).limit(1).execute().value
        return rows.first
    }

    struct NewEvent: Encodable {
        let id: UUID
        let created_by: UUID
        let title: String
        let description: String?
        let location: String?
        let starts_at: Date
        let ends_at: Date
        let recurrence: String
        let recurrence_until: String?
    }

    @discardableResult
    static func createEvent(createdBy: UUID, title: String, description: String?, location: String?,
                            startsAt: Date, endsAt: Date, recurrence: Recurrence,
                            recurrenceUntil: String?) async throws -> UUID {
        // Client-generated id makes creation idempotent: if the connection drops
        // after the write commits, the retry hits the same id and is ignored
        // (no duplicate) rather than failing. Insert-only, so nothing to decode.
        let newId = UUID()
        let payload = NewEvent(id: newId, created_by: createdBy, title: title,
                               description: (description?.isEmpty ?? true) ? nil : description,
                               location: (location?.isEmpty ?? true) ? nil : location,
                               starts_at: startsAt, ends_at: endsAt,
                               recurrence: recurrence.rawValue, recurrence_until: recurrenceUntil)
        var lastError: Error?
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            do {
                try await db.from("events")
                    .upsert(payload, onConflict: "id", ignoreDuplicates: true)
                    .execute()
                return newId
            } catch {
                lastError = error
            }
        }
        throw lastError ?? URLError(.unknown)
    }

    struct EventPatch: Encodable {
        let title: String
        let description: String?
        let location: String?
        let starts_at: Date
        let ends_at: Date
        let recurrence: String
        let recurrence_until: String?

        enum CodingKeys: String, CodingKey {
            case title, description, location, starts_at, ends_at, recurrence, recurrence_until
        }
        // Always send the optional keys (as null when cleared) so an UPDATE
        // actually clears the column instead of leaving the old value in place.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(title, forKey: .title)
            try c.encode(starts_at, forKey: .starts_at)
            try c.encode(ends_at, forKey: .ends_at)
            try c.encode(recurrence, forKey: .recurrence)
            if let description { try c.encode(description, forKey: .description) } else { try c.encodeNil(forKey: .description) }
            if let location { try c.encode(location, forKey: .location) } else { try c.encodeNil(forKey: .location) }
            if let recurrence_until { try c.encode(recurrence_until, forKey: .recurrence_until) } else { try c.encodeNil(forKey: .recurrence_until) }
        }
    }

    static func updateEvent(id: UUID, title: String, description: String?, location: String?,
                            startsAt: Date, endsAt: Date, recurrence: Recurrence,
                            recurrenceUntil: String?) async throws {
        try await db.from("events")
            .update(EventPatch(title: title,
                               description: (description?.isEmpty ?? true) ? nil : description,
                               location: (location?.isEmpty ?? true) ? nil : location,
                               starts_at: startsAt, ends_at: endsAt,
                               recurrence: recurrence.rawValue, recurrence_until: recurrenceUntil))
            .eq("id", value: id).execute()
    }

    static func deleteEvent(id: UUID) async throws {
        // Attachment files live in storage, which a row delete doesn't reach. Remove
        // them first; the rows themselves go with the event.
        await TripService.removeAllFiles(event: id)
        try await db.from("events").delete().eq("id", value: id).execute()
    }

    // Skipped occurrences of recurring events.
    static func eventExceptions() async throws -> [EventException] {
        try await fetchAllPages { from, to in
            try await db.from("event_exceptions").select("event_id, occurrence")
                .order("event_id").order("occurrence")
                .range(from: from, to: to).execute().value
        }
    }

    // Delete a single occurrence (records the exception + clears that date's RSVPs/notes).
    static func deleteEventOccurrence(eventId: UUID, occurrence: String) async throws {
        struct P: Encodable { let p_event: UUID; let p_occurrence: String }
        try await db.rpc("delete_event_occurrence",
                         params: P(p_event: eventId, p_occurrence: occurrence)).execute()
    }

    // Per-occurrence event notes.
    static func eventNotes() async throws -> [EventNote] {
        try await fetchAllPages { from, to in
            try await db.from("event_occurrence_notes").select("event_id, occurrence, body")
                .order("event_id").order("occurrence")
                .range(from: from, to: to).execute().value
        }
    }

    static func setEventNote(eventId: UUID, occurrence: String, body: String) async throws {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try await db.from("event_occurrence_notes").delete()
                .eq("event_id", value: eventId).eq("occurrence", value: occurrence).execute()
        } else {
            struct Row: Encodable { let event_id: UUID; let occurrence: String; let body: String }
            try await db.from("event_occurrence_notes")
                .upsert(Row(event_id: eventId, occurrence: occurrence, body: trimmed),
                        onConflict: "event_id,occurrence").execute()
        }
    }

    static func eventRSVPs() async throws -> [EventRSVP] {
        try await fetchAllPages { from, to in
            try await db.from("event_rsvps")
                .select("event_id, member_id, occurrence, status, member:members(display_name)")
                .order("event_id").order("member_id").order("occurrence")
                .range(from: from, to: to)
                .execute().value
        }
    }

    struct NewRSVP: Encodable { let event_id: UUID; let member_id: UUID; let occurrence: String; let status: String }

    static func setRSVP(eventId: UUID, memberId: UUID, occurrence: String, status: RSVPStatus) async throws {
        try await db.from("event_rsvps")
            .upsert(NewRSVP(event_id: eventId, member_id: memberId, occurrence: occurrence, status: status.rawValue),
                    onConflict: "event_id,member_id,occurrence")
            .execute()
    }

    static func removeRSVP(eventId: UUID, memberId: UUID, occurrence: String) async throws {
        try await db.from("event_rsvps").delete()
            .eq("event_id", value: eventId)
            .eq("member_id", value: memberId)
            .eq("occurrence", value: occurrence)
            .execute()
    }

    // Upload arbitrary data to the private chat-media bucket, returning its storage
    // path. When `onProgress` is supplied, uploads via a signed URL + URLSession so
    // byte-level progress can be reported; falls back to the plain SDK upload if that
    // path errors, so a send never fails just because progress reporting hiccuped.
    static func uploadChatFile(_ data: Data, memberId: UUID, ext: String, contentType: String,
                               onProgress: (@Sendable (Double) -> Void)? = nil) async throws -> String {
        let safeExt = ext.isEmpty ? "bin" : ext
        let path = "\(memberId.uuidString.lowercased())/\(UUID().uuidString).\(safeExt)"
        if let onProgress {
            do {
                try await uploadWithProgress(path: path, data: data, contentType: contentType, onProgress: onProgress)
                return path
            } catch {
                // fall through to the SDK upload (no progress, but reliable)
            }
        }
        try await db.storage.from("chat-media")
            .upload(path, data: data, options: FileOptions(cacheControl: "3600", contentType: contentType, upsert: true))
        return path
    }

    // Multipart PUT to a signed upload URL, replicating the SDK's form format, with
    // a URLSession delegate that forwards upload progress (0…1).
    private static func uploadWithProgress(path: String, data: Data, contentType: String,
                                           onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let signed = try await db.storage.from("chat-media").createSignedUploadURL(path: path)
        let boundary = "JLBoundary\(UUID().uuidString)"
        var body = Data()
        func add(_ s: String) { body.append(Data(s.utf8)) }
        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"cacheControl\"\r\n\r\n3600\r\n")
        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"\"; filename=\"\((path as NSString).lastPathComponent)\"\r\n")
        add("Content-Type: \(contentType)\r\n\r\n")
        body.append(data)
        add("\r\n--\(boundary)--\r\n")

        var req = URLRequest(url: signed.signedURL)
        req.httpMethod = "PUT"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(Config.supabaseAnonKey, forHTTPHeaderField: "apikey")
        req.setValue("false", forHTTPHeaderField: "x-upsert")
        if let token = try? await db.auth.session.accessToken {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (_, response) = try await URLSession.shared.upload(
            for: req, from: body, delegate: UploadProgressDelegate(onProgress))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }

    // A short-lived signed URL for displaying/downloading a chat attachment.
    static func signedChatURL(_ path: String) async throws -> URL {
        try await db.storage.from("chat-media").createSignedURL(path: path, expiresIn: 3600)
    }

    static func deleteMessage(id: UUID) async throws {
        try await db.from("messages").delete().eq("id", value: id).execute()
    }

    static func markChatRead() async throws {
        try await db.rpc("mark_chat_read").execute()
    }

    static func chatUnreadCount() async throws -> Int {
        try await db.rpc("chat_unread_count").execute().value
    }

    // Ops (events) tab badge.
    static func markEventsRead() async throws {
        try await db.rpc("mark_events_read").execute()
    }
    static func eventsUnreadCount() async throws -> Int {
        try await db.rpc("events_unread_count").execute().value
    }

    // MARK: Moderation (block / report)

    struct BlockedRow: Decodable { let blocked_id: UUID }
    static func blockedMembers() async throws -> [UUID] {
        let rows: [BlockedRow] = try await db.from("blocked_members").select("blocked_id").execute().value
        return rows.map(\.blocked_id)
    }
    static func blockMember(blocker: UUID, blocked: UUID) async throws {
        struct Row: Encodable { let blocker_id: UUID; let blocked_id: UUID }
        try await db.from("blocked_members").insert(Row(blocker_id: blocker, blocked_id: blocked)).execute()
    }
    static func unblockMember(blocker: UUID, blocked: UUID) async throws {
        try await db.from("blocked_members").delete()
            .eq("blocker_id", value: blocker).eq("blocked_id", value: blocked).execute()
    }
    static func reportMessage(messageId: UUID, reporter: UUID, reason: String) async throws {
        struct Row: Encodable { let message_id: UUID; let reporter_id: UUID; let reason: String }
        try await db.from("message_reports").insert(Row(message_id: messageId, reporter_id: reporter, reason: reason)).execute()
    }

    // MARK: Push tokens

    struct DeviceTokenParam: Encodable { let p_token: String; let p_platform: String }
    static func registerDeviceToken(_ token: String, platform: String = "ios") async throws {
        try await db.rpc("register_device_token",
                         params: DeviceTokenParam(p_token: token, p_platform: platform)).execute()
    }

    // MARK: Profile photos (Better Half)

    static let profilePhotoBucket = "profile-photos"

    static func uploadProfilePhoto(_ jpeg: Data, memberId: UUID) async throws -> String {
        try await uploadJPEG(jpeg, bucket: profilePhotoBucket, memberId: memberId)
    }

    // Uploads a JPEG to <bucket>/<member_id>/<uuid>.jpg and returns its storage path.
    static func uploadJPEG(_ jpeg: Data, bucket: String, memberId: UUID) async throws -> String {
        let path = "\(memberId.uuidString.lowercased())/\(UUID().uuidString.lowercased()).jpg"
        try await db.storage.from(bucket)
            .upload(path, data: jpeg, options: FileOptions(contentType: "image/jpeg", upsert: false))
        return path
    }

    static func storageData(bucket: String, path: String) async throws -> Data {
        try await db.storage.from(bucket).download(path: path)
    }

    static func removeStorageObject(bucket: String, path: String) async throws {
        _ = try await db.storage.from(bucket).remove(paths: [path])
    }

}

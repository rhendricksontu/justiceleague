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

// All trivia + roster data access. RLS on the server is the real gatekeeper;
// these are just typed helpers over Postgrest.
enum TriviaService {
    private static var db: SupabaseClient { SupabaseManager.client }

    // MARK: Questions

    static func question(on day: String) async throws -> TriviaQuestion? {
        let rows: [TriviaQuestion] = try await db
            .from("trivia_questions")
            .select()
            .eq("question_date", value: day)
            .limit(1)
            .execute().value
        return rows.first
    }

    static func todaysQuestion() async throws -> TriviaQuestion? {
        try await question(on: Date.triviaDayString())
    }

    struct NewQuestion: Encodable {
        let question_date: String
        let prompt: String
        let created_by: UUID
    }
    struct NewAnswerKey: Encodable {
        let question_id: UUID
        let correct_answer: String
    }

    // Master creates today's question + its (hidden) answer key.
    @discardableResult
    static func createQuestion(prompt: String, answer: String, by memberId: UUID,
                               day: String = Date.triviaDayString()) async throws -> TriviaQuestion {
        let inserted: TriviaQuestion = try await db
            .from("trivia_questions")
            .insert(NewQuestion(question_date: day, prompt: prompt, created_by: memberId))
            .select()
            .single()
            .execute().value

        try await db
            .from("trivia_answer_keys")
            .insert(NewAnswerKey(question_id: inserted.id, correct_answer: answer))
            .execute()

        return inserted
    }

    // Master fixes a mistake in the prompt and/or the correct answer.
    static func updateQuestion(questionId: UUID, prompt: String, answer: String) async throws {
        struct PromptPatch: Encodable { let prompt: String }
        try await db
            .from("trivia_questions")
            .update(PromptPatch(prompt: prompt))
            .eq("id", value: questionId)
            .execute()
        try await db
            .from("trivia_answer_keys")
            .upsert(NewAnswerKey(question_id: questionId, correct_answer: answer), onConflict: "question_id")
            .execute()
    }

    struct RevealPatch: Encodable { let revealed = true; let revealed_at: String }

    static func reveal(question: TriviaQuestion) async throws {
        let now = ISO8601DateFormatter().string(from: Date())
        try await db
            .from("trivia_questions")
            .update(RevealPatch(revealed_at: now))
            .eq("id", value: question.id)
            .execute()
    }

    // Undo an accidental reveal — hides answers from members again. Grades are
    // preserved; re-revealing restores everything.
    // Persist the master's grading-lock choice for a question (current day).
    static func setGradingLock(questionId: UUID, locked: Bool) async throws {
        struct LockPatch: Encodable { let grading_locked: Bool }
        try await db
            .from("trivia_questions")
            .update(LockPatch(grading_locked: locked))
            .eq("id", value: questionId)
            .execute()
    }

    // Master-only: wipe the given day's question, answers, and Comms cards so a fresh
    // question can be posted (see the restart_trivia migration).
    static func restartTrivia(day: String) async throws {
        struct DayParam: Encodable { let p_day: String }
        try await db.rpc("restart_trivia", params: DayParam(p_day: day)).execute()
    }

    // Clown avatars.
    static func clownedMemberIds() async throws -> [UUID] {
        struct Row: Decodable { let id: UUID }
        let rows: [Row] = try await db.from("members").select("id").eq("clowned", value: true).execute().value
        return rows.map(\.id)
    }
    static func setMemberClowned(_ memberId: UUID, clowned: Bool) async throws {
        struct P: Encodable { let p_member: UUID; let p_clowned: Bool }
        try await db.rpc("set_member_clowned", params: P(p_member: memberId, p_clowned: clowned)).execute()
    }
    // All-time clown tally, most-clowned first.
    static func clownScores() async throws -> [ClownScore] {
        try await db.from("members")
            .select("id, display_name, avatar, clown_count")
            .gt("clown_count", value: 0)
            .order("clown_count", ascending: false)
            .execute().value
    }

    static func unreveal(question: TriviaQuestion) async throws {
        struct UnrevealPatch: Encodable { let revealed = false }
        try await db
            .from("trivia_questions")
            .update(UnrevealPatch())
            .eq("id", value: question.id)
            .execute()
    }

    // MARK: Answer key (visible to master anytime, everyone after reveal)

    static func answerKey(for questionId: UUID) async throws -> AnswerKey? {
        let rows: [AnswerKey] = try await db
            .from("trivia_answer_keys")
            .select()
            .eq("question_id", value: questionId)
            .limit(1)
            .execute().value
        return rows.first
    }

    // MARK: Responses

    static func myResponse(questionId: UUID, memberId: UUID) async throws -> TriviaResponse? {
        let rows: [TriviaResponse] = try await db
            .from("trivia_responses")
            .select()
            .eq("question_id", value: questionId)
            .eq("member_id", value: memberId)
            .limit(1)
            .execute().value
        return rows.first
    }

    struct NewResponse: Encodable {
        let question_id: UUID
        let member_id: UUID
        let answer: String
    }

    static func submit(questionId: UUID, memberId: UUID, answer: String) async throws {
        try await db
            .from("trivia_responses")
            .upsert(
                NewResponse(question_id: questionId, member_id: memberId, answer: answer),
                onConflict: "question_id,member_id"
            )
            .execute()
    }

    // Responses joined with names. Before reveal RLS returns only your own row;
    // after reveal it returns everyone's.
    static func responses(questionId: UUID) async throws -> [ResponseWithName] {
        try await db
            .from("trivia_responses")
            .select("id, question_id, member_id, answer, is_correct, submitted_at, member:members(display_name, avatar)")
            .eq("question_id", value: questionId)
            .order("submitted_at", ascending: true)
            .execute().value
    }

    struct GradePatch: Encodable { let is_correct: Bool; let graded_at: String }

    static func grade(responseId: UUID, correct: Bool) async throws {
        let now = ISO8601DateFormatter().string(from: Date())
        try await db
            .from("trivia_responses")
            .update(GradePatch(is_correct: correct, graded_at: now))
            .eq("id", value: responseId)
            .execute()
    }

    // Clear a grade back to ungraded (tapping the active grade again).
    static func ungrade(responseId: UUID) async throws {
        struct UngradePatch: Encodable {
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encodeNil(forKey: .is_correct)
                try c.encodeNil(forKey: .graded_at)
            }
            enum CodingKeys: String, CodingKey { case is_correct, graded_at }
        }
        try await db
            .from("trivia_responses")
            .update(UngradePatch())
            .eq("id", value: responseId)
            .execute()
    }

    // Who has answered (names only, no answers) — safe to show before reveal.
    static func participation(questionId: UUID) async throws -> [Participation] {
        try await db
            .rpc("question_participation", params: ["qid": questionId])
            .execute().value
    }

    // MARK: Leaderboards

    static func monthlyScores(monthStart: String) async throws -> [MonthlyScore] {
        try await db
            .from("v_monthly_scores")
            .select()
            .eq("month", value: monthStart)
            .order("correct_count", ascending: false)
            .execute().value
    }

    static func monthlyWinners() async throws -> [MonthlyWinner] {
        try await db
            .from("v_monthly_winners")
            .select()
            .order("month", ascending: false)
            .execute().value
    }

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

    static func createEvent(createdBy: UUID, title: String, description: String?, location: String?,
                            startsAt: Date, endsAt: Date, recurrence: Recurrence,
                            recurrenceUntil: String?) async throws {
        // Client-generated id makes creation idempotent: if the connection drops
        // after the write commits, the retry hits the same id and is ignored
        // (no duplicate) rather than failing. Insert-only, so nothing to decode.
        let payload = NewEvent(id: UUID(), created_by: createdBy, title: title,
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
                return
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

    // Intel (trivia) tab badge.
    static func markTriviaRead() async throws {
        try await db.rpc("mark_trivia_read").execute()
    }
    static func triviaUnreadCount() async throws -> Int {
        try await db.rpc("trivia_unread_count").execute().value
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
}

// Formatting helpers used by the leaderboard views.
enum MonthFmt {
    static func startOfCurrentMonth() -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Config.timeZone
        let comps = cal.dateComponents([.year, .month], from: Date())
        let start = cal.date(from: comps)!
        return SupabaseManager.dayFormatter.string(from: start)
    }

    static func label(_ date: Date) -> String {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "LLLL yyyy"
        return f.string(from: date)
    }
}

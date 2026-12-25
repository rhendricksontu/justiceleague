import Foundation

struct Member: Codable, Identifiable, Hashable {
    let id: UUID
    var phone: String
    var displayName: String
    var isAdmin: Bool
    var isTriviaMaster: Bool
    var isBookie: Bool
    var isActive: Bool
    var avatar: String?
    var venmo: String?       // Venmo username (no @), for settling shared costs

    enum CodingKeys: String, CodingKey {
        case id, phone, avatar, venmo
        case displayName = "display_name"
        case isAdmin = "is_admin"
        case isTriviaMaster = "is_trivia_master"
        case isBookie = "is_bookie"
        case isActive = "is_active"
    }

    init(id: UUID, phone: String, displayName: String, isAdmin: Bool,
         isTriviaMaster: Bool, isBookie: Bool, isActive: Bool, avatar: String?, venmo: String? = nil) {
        self.venmo = venmo
        self.id = id; self.phone = phone; self.displayName = displayName
        self.isAdmin = isAdmin; self.isTriviaMaster = isTriviaMaster
        self.isBookie = isBookie; self.isActive = isActive; self.avatar = avatar
    }

    // Custom decode so a payload without `is_bookie` (e.g. the login function
    // before it was updated) still decodes — the flag defaults to false rather
    // than throwing and failing sign-in entirely.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        phone = try c.decode(String.self, forKey: .phone)
        displayName = try c.decode(String.self, forKey: .displayName)
        isAdmin = try c.decode(Bool.self, forKey: .isAdmin)
        isTriviaMaster = try c.decode(Bool.self, forKey: .isTriviaMaster)
        isBookie = try c.decodeIfPresent(Bool.self, forKey: .isBookie) ?? false
        isActive = try c.decode(Bool.self, forKey: .isActive)
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar)
        venmo = try c.decodeIfPresent(String.self, forKey: .venmo)
    }
}

struct TriviaQuestion: Codable, Identifiable, Hashable {
    let id: UUID
    var questionDate: Date
    var prompt: String
    var createdBy: UUID?   // nil once the author's account is deleted
    var revealed: Bool
    var revealedAt: Date?
    var gradingLocked: Bool?   // persisted lock override (current day only)

    enum CodingKeys: String, CodingKey {
        case id, prompt, revealed
        case questionDate = "question_date"
        case createdBy = "created_by"
        case revealedAt = "revealed_at"
        case gradingLocked = "grading_locked"
    }
}

struct AnswerKey: Codable {
    let questionId: UUID
    let correctAnswer: String
    enum CodingKeys: String, CodingKey {
        case questionId = "question_id"
        case correctAnswer = "correct_answer"
    }
}

struct TriviaResponse: Codable, Identifiable, Hashable {
    let id: UUID
    let questionId: UUID
    let memberId: UUID
    var answer: String
    var isCorrect: Bool?
    var submittedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, answer
        case questionId = "question_id"
        case memberId = "member_id"
        case isCorrect = "is_correct"
        case submittedAt = "submitted_at"
    }
}

// A response joined with the responder's display name (for the reveal + grading list).
struct ResponseWithName: Codable, Identifiable, Hashable {
    let id: UUID
    let questionId: UUID
    let memberId: UUID
    var answer: String
    var isCorrect: Bool?
    var submittedAt: Date
    var member: MemberName?

    struct MemberName: Codable, Hashable {
        let displayName: String
        let avatar: String?
        enum CodingKeys: String, CodingKey {
            case displayName = "display_name"
            case avatar
        }
    }

    var name: String { member?.displayName ?? "Unknown" }
    var avatar: String? { member?.avatar }

    enum CodingKeys: String, CodingKey {
        case id, answer, member
        case questionId = "question_id"
        case memberId = "member_id"
        case isCorrect = "is_correct"
        case submittedAt = "submitted_at"
    }
}

struct Participation: Codable, Identifiable, Hashable {
    let memberId: UUID
    let displayName: String
    let hasAnswered: Bool
    var id: UUID { memberId }

    enum CodingKeys: String, CodingKey {
        case memberId = "member_id"
        case displayName = "display_name"
        case hasAnswered = "has_answered"
    }
}

// A member's daily Army Memo — "what I've got going on today". One per member per day.
struct ArmyMemo: Codable, Identifiable, Hashable {
    let id: UUID
    let memberId: UUID
    let memoDate: String
    var body: String
    var createdAt: Date?
    var member: MemberName?

    struct MemberName: Codable, Hashable {
        let displayName: String
        let avatar: String?
        enum CodingKeys: String, CodingKey { case displayName = "display_name", avatar }
    }

    var name: String { member?.displayName ?? Copy.memberFallbackName }
    var avatar: String? { member?.avatar }

    enum CodingKeys: String, CodingKey {
        case id, body, member
        case memberId = "member_id"
        case memoDate = "memo_date"
        case createdAt = "created_at"
    }
}

// A comment on a League Memo. Reactions reuse MessageReaction (keyed by comment id).
struct MemoComment: Codable, Identifiable, Hashable {
    let id: UUID
    let memoId: UUID
    let memberId: UUID
    var body: String
    var createdAt: Date
    var editedAt: Date?
    var member: MemberName?

    struct MemberName: Codable, Hashable {
        let displayName: String
        let avatar: String?
        enum CodingKeys: String, CodingKey { case displayName = "display_name", avatar }
    }

    var name: String { member?.displayName ?? Copy.memberFallbackName }
    var avatar: String? { member?.avatar }

    enum CodingKeys: String, CodingKey {
        case id, body, member
        case memoId = "memo_id"
        case memberId = "member_id"
        case createdAt = "created_at"
        case editedAt = "edited_at"
    }
}

// A group-chat message, joined with the sender's name + avatar.
enum AttachmentKind: String, Codable, Hashable {
    case image, gif, video, audio, file
}

// Structured payload for a Trivia or Ops announcement posted into Comms.
struct CardMeta: Codable, Hashable {
    // Trivia
    var questionId: UUID?
    var prompt: String?
    var name: String?
    var answer: String?
    var results: [Result]?
    // Events (Ops)
    var eventId: UUID?
    var title: String?
    var startsAt: String?
    var endsAt: String?
    var location: String?
    var recurrence: String?
    // Clown card
    var avatar: String?
    // Pick 'em cards
    var matchupId: UUID?
    var sport: Sport?
    var sideA: String?
    var sideB: String?
    var spreadA: Double?
    var neutralSite: Bool?
    var lockAt: String?
    var scoreA: Int?
    var scoreB: Int?
    var result: String?
    var winner: String?
    var count: Int?          // pick 'ems awaiting a result (missing-picks reminder card)
    // Recipe card (Better Half)
    var recipeId: UUID?
    var category: String?
    var photoPath: String?
    // Sign-up card (Better Half)
    var signupId: UUID?
    var signupKind: String?
    var eventDate: String?
    var eventTime: String?
    // Trip updates (flights, lodging, reservations on an event)
    var tripItemId: UUID?
    var tripKind: String?
    var itemTitle: String?
    var action: String?
    var tripItems: [TripCardItem]?

    struct TripCardItem: Codable, Hashable {
        let id: String?
        let kind: String?
        let title: String?
    }
    struct Result: Codable, Hashable {
        let name: String
        let answer: String
        let correct: Bool?
    }
    enum CodingKeys: String, CodingKey {
        case questionId = "question_id", prompt, name, answer, results
        case eventId = "event_id", title
        case startsAt = "starts_at", endsAt = "ends_at", location, recurrence, avatar
        case matchupId = "matchup_id", sport
        case sideA = "side_a", sideB = "side_b", spreadA = "spread_a"
        case neutralSite = "neutral_site", lockAt = "lock_at"
        case scoreA = "score_a", scoreB = "score_b", result, winner, count
        case recipeId = "recipe_id", category, photoPath = "photo_path"
        case signupId = "signup_id", signupKind = "signup_kind", eventDate = "event_date", eventTime = "event_time"
        case tripItemId = "trip_item_id", tripKind = "trip_kind", itemTitle = "item_title", action, tripItems = "trip_items"
    }
}

// Local delivery state for a message. Server-loaded rows are always `.sent`; only
// an optimistic (just-tapped-send) bubble is `.sending`, flipping to `.sent` on
// confirmation or `.failed` if the send couldn't complete. Not persisted — it's
// excluded from CodingKeys and defaults to `.sent` on decode.
enum SendState: Hashable { case sending, sent, failed }

struct ChatMessage: Codable, Identifiable, Hashable {
    let id: UUID
    let memberId: UUID?          // nil for system/trivia announcement messages
    var body: String?
    var attachmentPath: String?
    var attachmentKind: AttachmentKind?
    var attachmentName: String?
    var attachmentMime: String?
    var attachmentWidth: Int?    // pixel size of an image/gif, so the bubble can
    var attachmentHeight: Int?   // reserve its exact box before the media loads
    var replyTo: UUID?
    var editedAt: Date?
    var createdAt: Date
    var member: Sender?
    var kind: String = "user"    // "user" | "trivia_new" | "trivia_answered" | "trivia_revealed"
    var meta: CardMeta?
    var sendState: SendState = .sent   // local only; see SendState

    var isSystem: Bool { kind != "user" }

    struct Sender: Codable, Hashable {
        let displayName: String
        let avatar: String?
        enum CodingKeys: String, CodingKey {
            case displayName = "display_name"
            case avatar
        }
    }

    var senderName: String { member?.displayName ?? "Unknown" }
    var text: String { body ?? "" }
    var hasText: Bool { !(body ?? "").isEmpty }
    var hasAttachment: Bool { attachmentPath != nil }
    var isEdited: Bool { editedAt != nil }

    // One-line summary for reply previews / notifications.
    var preview: String {
        if hasText { return text }
        switch attachmentKind {
        case .image: return "📷 Photo"
        case .gif:   return "🎬 GIF"
        case .video: return "🎬 Video"
        case .audio: return "🎤 Voice message"
        case .file:  return "📎 \(attachmentName ?? "File")"
        case .none:  return ""
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, body, member, kind, meta
        case memberId = "member_id"
        case attachmentPath = "attachment_path"
        case attachmentKind = "attachment_kind"
        case attachmentName = "attachment_name"
        case attachmentMime = "attachment_mime"
        case attachmentWidth = "attachment_width"
        case attachmentHeight = "attachment_height"
        case replyTo = "reply_to"
        case editedAt = "edited_at"
        case createdAt = "created_at"
    }
}

// Raw shape of a realtime INSERT payload (no joined sender columns).
struct RealtimeMessageRow: Decodable {
    let id: UUID
    let member_id: UUID?
    let body: String?
    let attachment_path: String?
    let attachment_kind: String?
    let attachment_name: String?
    let attachment_mime: String?
    let attachment_width: Int?
    let attachment_height: Int?
    let reply_to: UUID?
    let created_at: String
    let edited_at: String?
    let kind: String?
    let meta: CardMeta?
}

// Just enough of a message_reactions row to apply a realtime delta incrementally
// (on delete, only the primary key columns are guaranteed, so emoji is optional).
struct RealtimeReactionRow: Decodable {
    let message_id: UUID
    let member_id: UUID
    let emoji: String?
}

// Primary key of a deleted row (message or reaction) from a realtime delete.
struct DeletedIDRow: Decodable { let id: UUID }

// Minimal realtime row shapes for incremental calendar updates.
struct RealtimeIDRow: Decodable { let id: UUID }
struct RealtimeRSVPRow: Decodable { let event_id: UUID; let member_id: UUID; let occurrence: String }

// Realtime trivia_questions row — just the day, to tell whether a change affects the
// day currently on screen in Intel.
struct RealtimeTriviaRow: Decodable { let question_date: String }

enum Recurrence: String, Codable, CaseIterable, Hashable {
    case none, daily, weekly, biweekly, monthly
    var label: String {
        switch self {
        case .none: return "Does not repeat"
        case .daily: return "Every day"
        case .weekly: return "Every week"
        case .biweekly: return "Every 2 weeks"
        case .monthly: return "Every month"
        }
    }
    var shortLabel: String {
        switch self {
        case .none: return ""
        case .daily: return "Daily"
        case .weekly: return "Weekly"
        case .biweekly: return "Biweekly"
        case .monthly: return "Monthly"
        }
    }
}

struct CalEvent: Codable, Identifiable, Hashable {
    let id: UUID
    var createdBy: UUID?
    var title: String
    var description: String?
    var location: String?
    var startsAt: Date
    var endsAt: Date
    var recurrence: Recurrence
    var recurrenceUntil: Date?
    var creator: Creator?

    struct Creator: Codable, Hashable {
        let displayName: String
        enum CodingKeys: String, CodingKey { case displayName = "display_name" }
    }
    var creatorName: String { creator?.displayName ?? "Someone" }
    var hasLocation: Bool { !(location ?? "").isEmpty }

    enum CodingKeys: String, CodingKey {
        case id, title, description, location, recurrence, creator
        case createdBy = "created_by"
        case startsAt = "starts_at"
        case endsAt = "ends_at"
        case recurrenceUntil = "recurrence_until"
    }
}

enum RSVPStatus: String, Codable, CaseIterable, Hashable {
    case yes, maybe, no
    var label: String { rawValue.capitalized }
}

struct EventRSVP: Codable, Hashable {
    let eventId: UUID
    let memberId: UUID
    var occurrence: String   // "yyyy-MM-dd"
    var status: RSVPStatus
    var member: NameOnly?

    struct NameOnly: Codable, Hashable {
        let displayName: String
        enum CodingKeys: String, CodingKey { case displayName = "display_name" }
    }

    enum CodingKeys: String, CodingKey {
        case status, occurrence, member
        case eventId = "event_id"
        case memberId = "member_id"
    }
}

// A skipped occurrence of a recurring event (deleted just that date).
struct EventException: Codable, Hashable {
    let eventId: UUID
    let occurrence: String   // "yyyy-MM-dd"
    enum CodingKeys: String, CodingKey {
        case occurrence
        case eventId = "event_id"
    }
}

// Notes for one occurrence of an event (overrides the event's shared description).
struct EventNote: Codable, Hashable {
    let eventId: UUID
    let occurrence: String   // "yyyy-MM-dd"
    var body: String
    enum CodingKeys: String, CodingKey {
        case occurrence, body
        case eventId = "event_id"
    }
}

struct MessageReaction: Codable, Identifiable, Hashable {
    let messageId: UUID
    let memberId: UUID
    var emoji: String
    var id: String { "\(messageId)-\(memberId)" }
    enum CodingKeys: String, CodingKey {
        case emoji
        case messageId = "message_id"
        case memberId = "member_id"
    }
}

struct MonthlyScore: Codable, Identifiable, Hashable {
    let memberId: UUID
    let displayName: String
    let month: Date
    let correctCount: Int
    var id: UUID { memberId }

    enum CodingKeys: String, CodingKey {
        case month
        case memberId = "member_id"
        case displayName = "display_name"
        case correctCount = "correct_count"
    }
}

// All-time clown tally for the Clowning board (fetched straight from members).
struct ClownScore: Codable, Identifiable, Hashable {
    let memberId: UUID
    let displayName: String
    let avatar: String?
    let clownCount: Int
    var id: UUID { memberId }

    enum CodingKeys: String, CodingKey {
        case avatar
        case memberId = "id"
        case displayName = "display_name"
        case clownCount = "clown_count"
    }
}

// MARK: - Sportsbook · Pick 'em

enum Sport: String, Codable, CaseIterable, Hashable, Identifiable {
    case ncaaf = "NCAAF", nfl = "NFL", nba = "NBA", mlb = "MLB", madness = "MADNESS", mcws = "MCWS"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .ncaaf:   return "NCAAF"
        case .nfl:     return "NFL"
        case .nba:     return "NBA"
        case .mlb:     return "MLB"
        case .mcws:    return "MCWS"
        case .madness: return "Madness"
        }
    }
    // Short tag for pills/segments.
    var tag: String { self == .madness ? "MADNESS" : rawValue }
}

// Format a spread cleanly: 3.5 → "3.5", 3.0 → "3".
private func trimNum(_ v: Double) -> String {
    v.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(v)) : String(v)
}

struct PickemMatchup: Codable, Identifiable, Hashable {
    let id: UUID
    var sport: Sport
    var sideA: String
    var sideB: String
    var spreadA: Double      // side A's line: negative means A is favored
    var neutralSite: Bool
    var note: String?
    var lockAt: Date
    var result: String?      // "a" | "b" | "push"; nil until resolved
    var scoreA: Int?
    var scoreB: Int?
    var createdBy: UUID?
    var createdAt: Date
    var resolvedAt: Date?

    var isLocked: Bool { lockAt <= Date() }
    var isResolved: Bool { result != nil }

    // The line as shown next to a side, e.g. "-3.5", "+3.5", or "PK".
    func line(sideA a: Bool) -> String {
        let v = a ? spreadA : -spreadA
        if v == 0 { return "(Pick)" }   // straight-up pick 'em — no spread
        return "(" + (v > 0 ? "+" : "") + trimNum(v) + ")"
    }

    enum CodingKeys: String, CodingKey {
        case id, sport, note, result
        case sideA = "side_a"
        case sideB = "side_b"
        case spreadA = "spread_a"
        case neutralSite = "neutral_site"
        case lockAt = "lock_at"
        case scoreA = "score_a"
        case scoreB = "score_b"
        case createdBy = "created_by"
        case createdAt = "created_at"
        case resolvedAt = "resolved_at"
    }
}

// A pick joined with the picker's name + avatar (shown after a matchup locks).
struct PickemPickRow: Codable, Identifiable, Hashable {
    let matchupId: UUID
    let memberId: UUID
    var side: String        // "a" | "b"
    var member: NameAvatar?

    struct NameAvatar: Codable, Hashable {
        let displayName: String
        let avatar: String?
        enum CodingKeys: String, CodingKey { case displayName = "display_name", avatar }
    }
    var id: String { "\(matchupId)-\(memberId)" }
    var name: String { member?.displayName ?? "Unknown" }
    var avatar: String? { member?.avatar }

    enum CodingKeys: String, CodingKey {
        case side, member
        case matchupId = "matchup_id"
        case memberId = "member_id"
    }
}

// All-time record for one member in one sport (from v_pickem_records).
struct PickemRecord: Codable, Identifiable, Hashable {
    let memberId: UUID
    let displayName: String
    let avatar: String?
    let sport: Sport
    let wins: Int
    let losses: Int
    let pushes: Int
    var id: String { "\(memberId)-\(sport.rawValue)" }

    enum CodingKeys: String, CodingKey {
        case sport, wins, losses, pushes
        case memberId = "member_id"
        case displayName = "display_name"
        case avatar
    }
}

struct MonthlyWinner: Codable, Identifiable, Hashable {
    let month: Date
    let memberId: UUID
    let displayName: String
    let correctCount: Int?   // null for manually recorded (retroactive) champions
    var id: String { "\(month.timeIntervalSince1970)-\(memberId)" }

    enum CodingKeys: String, CodingKey {
        case month
        case memberId = "member_id"
        case displayName = "display_name"
        case correctCount = "correct_count"
    }
}

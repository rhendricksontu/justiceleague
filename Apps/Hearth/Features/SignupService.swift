import Foundation
import Supabase

enum SignupKind: String, CaseIterable, Identifiable, Codable {
    case mealTrain = "meal_train", event, other
    var id: String { rawValue }

    var title: String {
        switch self {
        case .mealTrain: "Meal Train"
        case .event:     "Event"
        case .other:     "Sign-Up"
        }
    }

    // The choice in the editor's kind picker.
    var pickerTitle: String { self == .other ? "Other" : title }

    var icon: String {
        switch self {
        case .mealTrain: "takeoutbag.and.cup.and.straw.fill"
        case .event:     "party.popper.fill"
        case .other:     "list.clipboard.fill"
        }
    }
}

struct SignupMember: Codable, Hashable {
    let displayName: String
    let avatar: String?
    enum CodingKeys: String, CodingKey { case displayName = "display_name", avatar }
}

struct SignupClaim: Codable, Identifiable, Hashable {
    let id: UUID
    let slotId: UUID
    let memberId: UUID
    var note: String?
    var createdAt: Date?
    var member: SignupMember?

    var name: String { member?.displayName ?? Copy.memberFallbackName }
    var avatar: String? { member?.avatar }
    var trimmedNote: String? { note?.trimmed.isEmpty == false ? note?.trimmed : nil }

    enum CodingKeys: String, CodingKey {
        case id, note, member
        case slotId = "slot_id"
        case memberId = "member_id"
        case createdAt = "created_at"
    }
}

struct SignupSlot: Codable, Identifiable, Hashable {
    let id: UUID
    let sheetId: UUID
    var label: String
    var slotDate: String?      // "2027-01-05"
    var capacity: Int
    var position: Int
    var claims: [SignupClaim]

    var date: Date? { slotDate.flatMap(SignupDate.parse) }
    var orderedClaims: [SignupClaim] { claims.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) } }
    var openSpots: Int { max(0, capacity - claims.count) }
    var isFull: Bool { openSpots == 0 }
    func claim(by member: UUID?) -> SignupClaim? { claims.first { $0.memberId == member } }

    enum CodingKeys: String, CodingKey {
        case id, label, capacity, position, claims
        case sheetId = "sheet_id"
        case slotDate = "slot_date"
    }
}

struct SignupSheet: Codable, Identifiable, Hashable {
    let id: UUID
    let memberId: UUID
    var kind: SignupKind
    var title: String
    var details: String?
    var location: String?
    var eventDate: String?     // "2027-01-05"
    var createdAt: Date?
    var member: SignupMember?
    var slots: [SignupSlot]

    var name: String { member?.displayName ?? Copy.memberFallbackName }
    var avatar: String? { member?.avatar }
    var orderedSlots: [SignupSlot] { slots.sorted { $0.position < $1.position } }
    var totalSpots: Int { slots.reduce(0) { $0 + $1.capacity } }
    var filledSpots: Int { slots.reduce(0) { $0 + min($1.capacity, $1.claims.count) } }
    func isSignedUp(_ member: UUID?) -> Bool { slots.contains { $0.claim(by: member) != nil } }

    // Every date on the sheet (the event day, or the meal train's days).
    var dates: [Date] {
        (slots.compactMap(\.date) + [eventDate.flatMap(SignupDate.parse)].compactMap { $0 }).sorted()
    }

    // A sheet is "past" once its last date has gone by. Undated sheets stay open.
    var isPast: Bool {
        guard let last = dates.last else { return false }
        return last < SignupDate.startOfToday
    }

    // "Sat, Jan 9", "Jan 5 to Jan 18", or nil when the sheet has no dates.
    var dateLine: String? {
        let d = dates
        guard let first = d.first, let last = d.last else { return nil }
        if Calendar.current.isDate(first, inSameDayAs: last) { return SignupDate.long(first) }
        return "\(SignupDate.short(first)) to \(SignupDate.short(last))"
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, details, location, member, slots
        case memberId = "member_id"
        case eventDate = "event_date"
        case createdAt = "created_at"
    }
}

// Sign-up dates are plain calendar days (no time or time zone), stored as "yyyy-MM-dd".
enum SignupDate {
    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = format
        return f
    }
    static func parse(_ s: String) -> Date? { formatter("yyyy-MM-dd").date(from: String(s.prefix(10))) }
    static func key(_ d: Date) -> String { formatter("yyyy-MM-dd").string(from: d) }
    static func short(_ d: Date) -> String { formatter("MMM d").string(from: d) }
    static func long(_ d: Date) -> String {
        let sameYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
        return formatter(sameYear ? "EEE, MMM d" : "EEE, MMM d, yyyy").string(from: d)
    }
    static func dayHeader(_ d: Date) -> String {
        if Calendar.current.isDateInToday(d) { return "Today" }
        if Calendar.current.isDateInTomorrow(d) { return "Tomorrow" }
        return formatter("EEEE, MMM d").string(from: d)
    }
    static var startOfToday: Date { Calendar.current.startOfDay(for: Date()) }
}

enum SignupService {
    private static var db: SupabaseClient { SupabaseManager.client }

    private static let member = "member:members!%@_member_id_fkey(display_name, avatar)"
    static let select = "id, member_id, kind, title, details, location, event_date, created_at, "
        + String(format: member, "signup_sheets") + ", "
        + "slots:signup_slots(id, sheet_id, label, slot_date, capacity, position, "
        + "claims:signup_claims(id, slot_id, member_id, note, created_at, "
        + String(format: member, "signup_claims") + "))"

    static func all() async throws -> [SignupSheet] {
        try await db.from("signup_sheets").select(select)
            .order("created_at", ascending: false)
            .execute().value
    }

    static func sheet(_ id: UUID) async throws -> SignupSheet? {
        let rows: [SignupSheet] = try await db.from("signup_sheets").select(select)
            .eq("id", value: id).limit(1).execute().value
        return rows.first
    }

    struct SlotInput: Encodable {
        let id: UUID?
        let label: String
        let slot_date: String?
        let capacity: Int
    }

    private struct SaveParams: Encodable {
        let p_id: UUID?
        let p_kind: String
        let p_title: String
        let p_details: String?
        let p_location: String?
        let p_event_date: String?
        let p_slots: [SlotInput]
    }

    @discardableResult
    static func save(id: UUID?, kind: SignupKind, title: String, details: String?, location: String?,
                     eventDate: String?, slots: [SlotInput]) async throws -> UUID {
        try await db.rpc("save_signup_sheet", params: SaveParams(
            p_id: id, p_kind: kind.rawValue, p_title: title, p_details: details,
            p_location: location, p_event_date: eventDate, p_slots: slots)).execute().value
    }

    static func delete(_ sheet: SignupSheet) async throws {
        try await db.from("signup_sheets").delete().eq("id", value: sheet.id).execute()
    }

    private struct ClaimRow: Encodable { let slot_id: UUID; let member_id: UUID; let note: String? }
    private struct NoteRow: Encodable { let note: String? }

    // Throws SignupError.full when the last spot was just taken by someone else.
    static func claim(slot: UUID, member: UUID, note: String?) async throws {
        do {
            try await db.from("signup_claims").insert(ClaimRow(slot_id: slot, member_id: member, note: note)).execute()
        } catch {
            if "\(error)".contains("slot_full") { throw SignupError.full }
            throw error
        }
    }

    static func updateNote(claim: UUID, note: String?) async throws {
        try await db.from("signup_claims").update(NoteRow(note: note)).eq("id", value: claim).execute()
    }

    static func remove(claim: UUID) async throws {
        try await db.from("signup_claims").delete().eq("id", value: claim).execute()
    }
}

enum SignupError: Error { case full }

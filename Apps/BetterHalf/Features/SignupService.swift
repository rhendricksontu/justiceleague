import Foundation
import Supabase

enum SignupKind: String, CaseIterable, Identifiable, Codable {
    case mealTrain = "meal_train", shifts, event
    var id: String { rawValue }

    var title: String {
        switch self {
        case .mealTrain: "Meal Train"
        case .shifts:    "Time Slots"
        case .event:     "Event"
        }
    }

    // The choice in the editor's kind picker.
    var pickerTitle: String { self == .mealTrain ? "Meals" : title }

    // Meal trains and time slots repeat their spots across one or more days;
    // an event happens once and its spots are items or jobs.
    var usesDays: Bool { self != .event }

    var icon: String {
        switch self {
        case .mealTrain: "takeoutbag.and.cup.and.straw.fill"
        case .shifts:    "clock.fill"
        case .event:     "party.popper.fill"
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
    var startTime: String?     // "17:00:00"
    var endTime: String?
    var capacity: Int
    var position: Int
    var claims: [SignupClaim]

    var date: Date? { slotDate.flatMap(SignupDate.parse) }
    var dayKey: String? { slotDate.map { String($0.prefix(10)) } }
    var timeLine: String? { SignupTime.range(startTime, endTime) }
    var startMinutes: Int { startTime.flatMap(SignupTime.minutes) ?? -1 }
    var orderedClaims: [SignupClaim] { claims.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) } }
    var openSpots: Int { max(0, capacity - claims.count) }
    var isFull: Bool { openSpots == 0 }
    func claim(by member: UUID?) -> SignupClaim? { claims.first { $0.memberId == member } }

    enum CodingKeys: String, CodingKey {
        case id, label, capacity, position, claims
        case sheetId = "sheet_id"
        case slotDate = "slot_date"
        case startTime = "start_time"
        case endTime = "end_time"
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
    var eventTime: String?     // "12:00:00"
    var eventEndTime: String?
    var eventId: UUID?         // linked calendar event, if any
    var calendarEvent: LinkedEvent?
    var createdAt: Date?
    var member: SignupMember?
    var slots: [SignupSlot]

    var name: String { member?.displayName ?? Copy.memberFallbackName }
    var avatar: String? { member?.avatar }
    var orderedSlots: [SignupSlot] {
        slots.sorted { ($0.dayKey ?? "", $0.startMinutes, $0.position) < ($1.dayKey ?? "", $1.startMinutes, $1.position) }
    }

    // Spots grouped by day (one group with no date for an event's items).
    struct DaySection: Identifiable { let id: String; let date: Date?; let slots: [SignupSlot] }
    var daySections: [DaySection] {
        var out: [DaySection] = []
        for slot in orderedSlots {
            let key = slot.dayKey ?? ""
            if let last = out.last, last.id == key {
                out[out.count - 1] = DaySection(id: key, date: last.date, slots: last.slots + [slot])
            } else {
                out.append(DaySection(id: key, date: slot.date, slots: [slot]))
            }
        }
        return out
    }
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

    // "Fri, Jan 1 at 12:00 PM", "Jan 5 to Jan 18", or nil when the sheet has no dates.
    var dateLine: String? {
        if kind == .event {
            let day = eventDate.flatMap(SignupDate.parse).map(SignupDate.long)
            let time = SignupTime.range(eventTime, eventEndTime)
            switch (day, time) {
            case let (d?, t?): return "\(d) at \(t)"
            case let (d?, nil): return d
            case let (nil, t?): return t
            default: return nil
            }
        }
        let d = dates
        guard let first = d.first, let last = d.last else { return nil }
        if Calendar.current.isDate(first, inSameDayAs: last) { return SignupDate.long(first) }
        return "\(SignupDate.short(first)) to \(SignupDate.short(last))"
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, details, location, member, slots
        case memberId = "member_id"
        case eventDate = "event_date"
        case eventTime = "event_time"
        case eventEndTime = "event_end_time"
        case eventId = "event_id"
        case calendarEvent = "calendar_event"
        case createdAt = "created_at"
    }

    // The calendar event a sheet is linked to (just enough to show and open it).
    struct LinkedEvent: Codable, Hashable {
        let id: UUID
        let title: String
        let startsAt: Date
        enum CodingKeys: String, CodingKey { case id, title, startsAt = "starts_at" }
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

// Times of day are stored as "HH:mm:ss" (no date or time zone).
enum SignupTime {
    static func minutes(_ s: String) -> Int? {
        let p = s.split(separator: ":").compactMap { Int($0) }
        guard p.count >= 2 else { return nil }
        return p[0] * 60 + p[1]
    }
    static func key(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
    // A Date (today) at that time of day, for a time picker.
    static func date(_ s: String?, default fallback: Int) -> Date {
        let m = s.flatMap(minutes) ?? fallback
        return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
    }
    private static func parts(_ m: Int) -> (String, String) {
        let h = m / 60, mm = m % 60
        let h12 = h % 12 == 0 ? 12 : h % 12
        return (mm == 0 ? "\(h12):00" : String(format: "%d:%02d", h12, mm), h < 12 ? "AM" : "PM")
    }
    static func format(_ m: Int) -> String { let (t, ap) = parts(m); return "\(t) \(ap)" }
    // "5:00 to 6:00 PM", "11:00 AM to 1:00 PM", "9:30 AM", or nil.
    static func range(_ start: String?, _ end: String?) -> String? {
        guard let s = start.flatMap(minutes) else { return nil }
        guard let e = end.flatMap(minutes), e != s else { return format(s) }
        let (st, sap) = parts(s), (et, eap) = parts(e)
        return sap == eap ? "\(st) to \(et) \(eap)" : "\(st) \(sap) to \(et) \(eap)"
    }
}

enum SignupService {
    private static var db: SupabaseClient { SupabaseManager.client }

    private static let member = "member:members!%@_member_id_fkey(display_name, avatar)"
    static let select = "id, member_id, kind, title, details, location, event_date, event_time, event_end_time, event_id, created_at, "
        + "calendar_event:events(id, title, starts_at), "
        + String(format: member, "signup_sheets") + ", "
        + "slots:signup_slots(id, sheet_id, label, slot_date, start_time, end_time, capacity, position, "
        + "claims:signup_claims(id, slot_id, member_id, note, created_at, "
        + String(format: member, "signup_claims") + "))"

    static func all() async throws -> [SignupSheet] {
        try await db.from("signup_sheets").select(select)
            .order("created_at", ascending: false)
            .execute().value
    }

    // Sheets linked to a calendar event.
    static func sheets(forEvent event: UUID) async throws -> [SignupSheet] {
        try await db.from("signup_sheets").select(select)
            .eq("event_id", value: event)
            .order("created_at", ascending: true)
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
        let start_time: String?
        let end_time: String?
        let capacity: Int
    }

    private struct SaveParams: Encodable {
        let p_id: UUID?
        let p_kind: String
        let p_title: String
        let p_details: String?
        let p_location: String?
        let p_event_date: String?
        let p_event_time: String?
        let p_event_end_time: String?
        let p_event_id: UUID?
        let p_slots: [SlotInput]
        let p_calendar_start: Date?
        let p_calendar_end: Date?

        // Send nulls explicitly: PostgREST picks the function by argument names.
        enum CodingKeys: String, CodingKey {
            case p_id, p_kind, p_title, p_details, p_location, p_event_date, p_event_time,
                 p_event_end_time, p_event_id, p_slots, p_calendar_start, p_calendar_end
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(p_id, forKey: .p_id)
            try c.encode(p_kind, forKey: .p_kind)
            try c.encode(p_title, forKey: .p_title)
            try c.encode(p_details, forKey: .p_details)
            try c.encode(p_location, forKey: .p_location)
            try c.encode(p_event_date, forKey: .p_event_date)
            try c.encode(p_event_time, forKey: .p_event_time)
            try c.encode(p_event_end_time, forKey: .p_event_end_time)
            try c.encode(p_event_id, forKey: .p_event_id)
            try c.encode(p_slots, forKey: .p_slots)
            try c.encode(p_calendar_start, forKey: .p_calendar_start)
            try c.encode(p_calendar_end, forKey: .p_calendar_end)
        }
    }

    @discardableResult
    static func save(id: UUID?, kind: SignupKind, title: String, details: String?, location: String?,
                     eventDate: String?, eventTime: String?, eventEndTime: String?, eventId: UUID?,
                     slots: [SlotInput], calendar: (start: Date, end: Date)? = nil) async throws -> UUID {
        try await db.rpc("save_signup_sheet", params: SaveParams(
            p_id: id, p_kind: kind.rawValue, p_title: title, p_details: details,
            p_location: location, p_event_date: eventDate, p_event_time: eventTime,
            p_event_end_time: eventEndTime, p_event_id: eventId, p_slots: slots,
            p_calendar_start: calendar?.start, p_calendar_end: calendar?.end)).execute().value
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

import SwiftUI
import Supabase

// Trip details on calendar events: models, saving, and a live model for one event.

// MARK: - Items

enum TripKind: String, Codable, CaseIterable, Identifiable {
    // Order here is the order in the Add menu and the By Type list.
    case reservation, flight, lodging, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .flight: "Flight"
        case .lodging: "Lodging"
        case .reservation: "Reservation"
        case .other: "Other Plan"
        }
    }
    var sectionTitle: String {
        switch self {
        case .flight: "FLIGHTS"
        case .lodging: "LODGING"
        case .reservation: "RESERVATIONS"
        case .other: "OTHER PLANS"
        }
    }
    var icon: String {
        switch self {
        case .flight: "airplane"
        case .lodging: "bed.double.fill"
        case .reservation: "fork.knife"
        case .other: "star.fill"
        }
    }
    // Flights and lodging track who's on them.
    var tracksPeople: Bool { self == .flight || self == .lodging }
    var peopleLabel: String { self == .flight ? "On this flight" : "Staying here" }
    var joinLabel: String { self == .flight ? "I'm on this flight" : "I'm staying here" }
}

struct TripPerson: Codable, Hashable {
    let displayName: String
    enum CodingKeys: String, CodingKey { case displayName = "display_name" }
}

struct TripFile: Codable, Identifiable, Hashable {
    let id: UUID
    let itemId: UUID
    var memberId: UUID?
    var path: String
    var name: String
    var mime: String
    var sizeBytes: Int
    var isImage: Bool { mime.hasPrefix("image/") }
    enum CodingKeys: String, CodingKey {
        case id, path, name, mime
        case itemId = "item_id"
        case memberId = "member_id"
        case sizeBytes = "size_bytes"
    }
}

struct TripItem: Codable, Identifiable, Hashable {
    let id: UUID
    let eventId: UUID
    var memberId: UUID?
    var kind: TripKind
    var title: String
    var fromPlace: String?
    var toPlace: String?
    var address: String?
    var phone: String?
    var startsLocal: String?
    var endsLocal: String?
    var confirmation: String?
    var link: String?
    var notes: String?
    var member: TripPerson?
    var travelers: [Traveler]
    var files: [TripFile]

    struct Traveler: Codable, Hashable {
        let memberId: UUID
        let member: TripPerson?
        enum CodingKeys: String, CodingKey { case memberId = "member_id", member }
    }

    var start: Date? { startsLocal.flatMap(TripTime.parse) }
    var end: Date? { endsLocal.flatMap(TripTime.parse) }
    var addedBy: String { member?.displayName ?? "Someone" }
    func isGoing(_ me: UUID?) -> Bool { travelers.contains { $0.memberId == me } }
    var travelerNames: [String] { travelers.compactMap { $0.member?.displayName }.sorted() }

    // "DFW to LAS"
    var route: String? {
        let f = fromPlace?.trimmed ?? "", t = toPlace?.trimmed ?? ""
        if f.isEmpty && t.isEmpty { return nil }
        if f.isEmpty { return "To \(t)" }
        if t.isEmpty { return "From \(f)" }
        return "\(f) to \(t)"
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, address, phone, confirmation, link, notes, member, travelers, files
        case eventId = "event_id"
        case memberId = "member_id"
        case fromPlace = "from_place"
        case toPlace = "to_place"
        case startsLocal = "starts_local"
        case endsLocal = "ends_local"
    }
}

// Trip times are local wall-clock times at the place ("8:00 AM in Dallas"), stored
// without a time zone and shown exactly as entered.
enum TripTime {
    private static func formatter(_ f: String) -> DateFormatter {
        let d = DateFormatter()
        d.calendar = Calendar(identifier: .gregorian)
        d.locale = Locale(identifier: "en_US_POSIX")
        d.timeZone = .current
        d.dateFormat = f
        return d
    }
    static func parse(_ s: String) -> Date? {
        formatter("yyyy-MM-dd'T'HH:mm:ss").date(from: String(s.replacingOccurrences(of: " ", with: "T").prefix(19)))
    }
    static func key(_ d: Date) -> String { formatter("yyyy-MM-dd'T'HH:mm:00").string(from: d) }
    // "Fri, Feb 13", with the year only when it's far off (same rule as dayHeader).
    static func day(_ d: Date) -> String {
        showsYear(d) ? d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year())
                     : d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
    private static func showsYear(_ d: Date) -> Bool {
        abs(d.timeIntervalSinceNow) / 86_400 > 300 && !Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
    }
    static func time(_ d: Date) -> String { FormFormat.time(d) }
    static func dayTime(_ d: Date) -> String { "\(day(d)), \(time(d))" }
    // "Friday, February 12". The year shows only for dates more than ~10 months out or in the past year.
    static func dayHeader(_ d: Date) -> String {
        d.formatted(showsYear(d) ? .dateTime.weekday(.wide).month(.wide).day().year()
                                    : .dateTime.weekday(.wide).month(.wide).day())
    }
    // "Fri, Mar 6, 8:00 AM to 9:15 AM", or with both days when they differ.
    static func range(_ s: Date?, _ e: Date?) -> String? {
        guard let s else { return nil }
        guard let e, e > s else { return dayTime(s) }
        if Calendar.current.isDate(s, inSameDayAs: e) { return "\(dayTime(s)) to \(time(e))" }
        return "\(dayTime(s)) to \(dayTime(e))"
    }
    // The arrival, with its day only when it isn't the departure day.
    static func arrival(_ s: Date?, _ e: Date) -> String {
        if let s, Calendar.current.isDate(s, inSameDayAs: e) { return time(e) }
        return dayTime(e)
    }
}

// MARK: - Costs

struct TripExpense: Codable, Identifiable, Hashable {
    let id: UUID
    let eventId: UUID
    var memberId: UUID?
    var paidBy: UUID
    var description: String
    var amountCents: Int
    var createdAt: Date?
    var shares: [Share]

    struct Share: Codable, Hashable {
        let memberId: UUID
        let shareCents: Int
        enum CodingKeys: String, CodingKey { case memberId = "member_id", shareCents = "share_cents" }
    }

    enum CodingKeys: String, CodingKey {
        case id, description, shares
        case eventId = "event_id"
        case memberId = "member_id"
        case paidBy = "paid_by"
        case amountCents = "amount_cents"
        case createdAt = "created_at"
    }
}

struct TripPayment: Codable, Identifiable, Hashable {
    let id: UUID
    let eventId: UUID
    var fromMember: UUID
    var toMember: UUID
    var amountCents: Int
    var createdBy: UUID?
    var createdAt: Date?
    enum CodingKeys: String, CodingKey {
        case id
        case eventId = "event_id"
        case fromMember = "from_member"
        case toMember = "to_member"
        case amountCents = "amount_cents"
        case createdBy = "created_by"
        case createdAt = "created_at"
    }
}

enum TripMoney {
    static func format(_ cents: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        f.locale = Locale(identifier: "en_US")
        return f.string(from: NSNumber(value: Double(cents) / 100)) ?? "$\(cents / 100)"
    }
    // "1,200.50" or "$85" typed by a person, in cents.
    static func cents(_ s: String) -> Int? {
        let cleaned = s.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: "").trimmed
        guard !cleaned.isEmpty, let d = Decimal(string: cleaned), d > 0 else { return nil }
        var v = d * 100, r = Decimal()
        NSDecimalRound(&r, &v, 0, .plain)
        return NSDecimalNumber(decimal: r).intValue
    }
    static func plain(_ cents: Int) -> String {
        cents % 100 == 0 ? "\(cents / 100)" : String(format: "%d.%02d", cents / 100, cents % 100)
    }
}

// Who owes whom: each member's net (paid minus owed, adjusted by payments), then
// the fewest payments that settle everyone up.
struct TripBalances {
    struct Transfer: Hashable, Identifiable {
        let from: UUID
        let to: UUID
        let cents: Int
        var id: String { "\(from)-\(to)" }
    }
    let net: [UUID: Int]
    let transfers: [Transfer]
    let total: Int

    init(expenses: [TripExpense], payments: [TripPayment]) {
        var n: [UUID: Int] = [:]
        for e in expenses {
            n[e.paidBy, default: 0] += e.amountCents
            for s in e.shares { n[s.memberId, default: 0] -= s.shareCents }
        }
        for p in payments {
            n[p.fromMember, default: 0] += p.amountCents
            n[p.toMember, default: 0] -= p.amountCents
        }
        net = n
        total = expenses.reduce(0) { $0 + $1.amountCents }
        var debtors = n.filter { $0.value < 0 }.map { ($0.key, -$0.value) }.sorted { $0.1 > $1.1 }
        var creditors = n.filter { $0.value > 0 }.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
        var out: [Transfer] = []
        var i = 0, j = 0
        while i < debtors.count, j < creditors.count {
            let amt = min(debtors[i].1, creditors[j].1)
            if amt > 0 { out.append(Transfer(from: debtors[i].0, to: creditors[j].0, cents: amt)) }
            debtors[i].1 -= amt; creditors[j].1 -= amt
            if debtors[i].1 == 0 { i += 1 }
            if creditors[j].1 == 0 { j += 1 }
        }
        transfers = out
    }
}

// MARK: - Packing list

struct ChecklistItem: Codable, Identifiable, Hashable {
    let id: UUID
    let eventId: UUID
    var memberId: UUID?
    var label: String
    var claimedBy: UUID?
    var done: Bool
    enum CodingKeys: String, CodingKey {
        case id, label, done
        case eventId = "event_id"
        case memberId = "member_id"
        case claimedBy = "claimed_by"
    }
}

// MARK: - Service

enum TripService {
    private static var db: SupabaseClient { SupabaseManager.client }

    static let itemSelect = "id, event_id, member_id, kind, title, from_place, to_place, address, phone, starts_local, ends_local, "
        + "confirmation, link, notes, member:members!event_trip_items_member_id_fkey(display_name), "
        + "travelers:event_trip_travelers(member_id, member:members(display_name)), "
        + "files:event_trip_files(id, item_id, member_id, path, name, mime, size_bytes)"

    static func items(event: UUID) async throws -> [TripItem] {
        try await db.from("event_trip_items").select(itemSelect)
            .eq("event_id", value: event)
            .order("starts_local", ascending: true, nullsFirst: false)
            .order("created_at", ascending: true)
            .execute().value
    }

    struct Draft: Encodable {
        var event_id: UUID
        var member_id: UUID?
        var kind: String
        var title: String
        var from_place: String?
        var to_place: String?
        var address: String?
        var phone: String?
        var starts_local: String?
        var ends_local: String?
        var confirmation: String?
        var link: String?
        var notes: String?

        // Send nulls too, so clearing a field on edit actually clears it.
        enum CodingKeys: String, CodingKey {
            case event_id, member_id, kind, title, from_place, to_place, address, phone, starts_local, ends_local,
                 confirmation, link, notes
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(event_id, forKey: .event_id)
            if let member_id { try c.encode(member_id, forKey: .member_id) }
            try c.encode(kind, forKey: .kind)
            try c.encode(title, forKey: .title)
            try c.encode(from_place, forKey: .from_place)
            try c.encode(to_place, forKey: .to_place)
            try c.encode(address, forKey: .address)
            try c.encode(phone, forKey: .phone)
            try c.encode(starts_local, forKey: .starts_local)
            try c.encode(ends_local, forKey: .ends_local)
            try c.encode(confirmation, forKey: .confirmation)
            try c.encode(link, forKey: .link)
            try c.encode(notes, forKey: .notes)
        }
    }

    private struct NewID: Decodable { let id: UUID }

    // Creates (id nil) or updates an item; returns its id.
    @discardableResult
    static func save(id: UUID?, _ draft: Draft) async throws -> UUID {
        if let id {
            var d = draft; d.member_id = nil   // never reassign who added it
            try await db.from("event_trip_items").update(d).eq("id", value: id).execute()
            return id
        }
        let row: NewID = try await db.from("event_trip_items").insert(draft).select("id").single().execute().value
        return row.id
    }

    static func delete(_ item: TripItem) async throws {
        // Remove the attachments' files too (the rows go with the item).
        let paths = item.files.map(\.path)
        if !paths.isEmpty { _ = try? await db.storage.from("trip-files").remove(paths: paths) }
        try await db.from("event_trip_items").delete().eq("id", value: item.id).execute()
    }

    static func setGoing(_ on: Bool, item: UUID, member: UUID) async throws {
        if on {
            struct Row: Encodable { let item_id: UUID; let member_id: UUID }
            try await db.from("event_trip_travelers")
                .upsert(Row(item_id: item, member_id: member), onConflict: "item_id,member_id", ignoreDuplicates: true)
                .execute()
        } else {
            try await db.from("event_trip_travelers").delete()
                .eq("item_id", value: item).eq("member_id", value: member).execute()
        }
    }

    // MARK: Files

    static func attach(item: UUID, member: UUID, data: Data, name: String, mime: String, ext: String) async throws {
        let path = "\(member.uuidString.lowercased())/\(UUID().uuidString.lowercased()).\(ext)"
        try await db.storage.from("trip-files")
            .upload(path, data: data, options: FileOptions(cacheControl: "3600", contentType: mime, upsert: false))
        struct Row: Encodable {
            let item_id: UUID; let member_id: UUID; let path: String; let name: String; let mime: String; let size_bytes: Int
        }
        do {
            try await db.from("event_trip_files")
                .insert(Row(item_id: item, member_id: member, path: path, name: String(name.prefix(200)),
                            mime: mime, size_bytes: data.count))
                .execute()
        } catch {
            _ = try? await db.storage.from("trip-files").remove(paths: [path])
            throw error
        }
    }

    // Every attachment file on an event's plans (used before deleting the event).
    static func removeAllFiles(event: UUID) async {
        struct Row: Decodable { let path: String }
        struct ItemRow: Decodable { let files: [Row] }
        guard let items: [ItemRow] = try? await db.from("event_trip_items")
            .select("files:event_trip_files(path)").eq("event_id", value: event).execute().value else { return }
        let paths = items.flatMap { $0.files.map(\.path) }
        guard !paths.isEmpty else { return }
        _ = try? await db.storage.from("trip-files").remove(paths: paths)
    }

    static func removeFile(_ f: TripFile) async throws {
        try await db.from("event_trip_files").delete().eq("id", value: f.id).execute()
        _ = try? await db.storage.from("trip-files").remove(paths: [f.path])
    }

    // Downloads an attachment to a temporary file (named as uploaded) for Quick Look.
    static func localCopy(_ f: TripFile) async throws -> URL {
        let data = try await db.storage.from("trip-files").download(path: f.path)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trip-files/\(f.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = f.name.replacingOccurrences(of: "/", with: "-")
        let url = dir.appendingPathComponent(safe.isEmpty ? "attachment" : safe)
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: Costs

    static func expenses(event: UUID) async throws -> [TripExpense] {
        try await db.from("event_trip_expenses")
            .select("id, event_id, member_id, paid_by, description, amount_cents, created_at, shares:event_trip_expense_shares(member_id, share_cents)")
            .eq("event_id", value: event).order("created_at", ascending: true)
            .execute().value
    }

    static func payments(event: UUID) async throws -> [TripPayment] {
        try await db.from("event_trip_payments")
            .select("id, event_id, from_member, to_member, amount_cents, created_by, created_at")
            .eq("event_id", value: event).order("created_at", ascending: true)
            .execute().value
    }

    static func saveExpense(id: UUID?, event: UUID, description: String, cents: Int, paidBy: UUID, members: [UUID]) async throws {
        struct P: Encodable {
            let p_id: UUID?; let p_event: UUID; let p_description: String; let p_amount_cents: Int
            let p_paid_by: UUID; let p_members: [UUID]
            enum CodingKeys: String, CodingKey { case p_id, p_event, p_description, p_amount_cents, p_paid_by, p_members }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(p_id, forKey: .p_id)
                try c.encode(p_event, forKey: .p_event)
                try c.encode(p_description, forKey: .p_description)
                try c.encode(p_amount_cents, forKey: .p_amount_cents)
                try c.encode(p_paid_by, forKey: .p_paid_by)
                try c.encode(p_members, forKey: .p_members)
            }
        }
        try await db.rpc("save_trip_expense", params: P(p_id: id, p_event: event, p_description: description,
                                                         p_amount_cents: cents, p_paid_by: paidBy, p_members: members))
            .execute()
    }

    static func deleteExpense(_ id: UUID) async throws {
        try await db.from("event_trip_expenses").delete().eq("id", value: id).execute()
    }

    static func recordPayment(event: UUID, from: UUID, to: UUID, cents: Int, by: UUID) async throws {
        struct Row: Encodable { let event_id: UUID; let from_member: UUID; let to_member: UUID; let amount_cents: Int; let created_by: UUID }
        try await db.from("event_trip_payments")
            .insert(Row(event_id: event, from_member: from, to_member: to, amount_cents: cents, created_by: by))
            .execute()
    }

    static func deletePayment(_ id: UUID) async throws {
        try await db.from("event_trip_payments").delete().eq("id", value: id).execute()
    }

    // MARK: Packing list

    static func checklist(event: UUID) async throws -> [ChecklistItem] {
        try await db.from("event_checklist").select("id, event_id, member_id, label, claimed_by, done")
            .eq("event_id", value: event).order("created_at", ascending: true)
            .execute().value
    }

    static func addChecklist(event: UUID, member: UUID, label: String) async throws {
        struct Row: Encodable { let event_id: UUID; let member_id: UUID; let label: String }
        try await db.from("event_checklist").insert(Row(event_id: event, member_id: member, label: label)).execute()
    }

    static func updateChecklist(_ id: UUID, claimedBy: UUID?, done: Bool) async throws {
        struct Row: Encodable {
            let claimed_by: UUID?; let done: Bool
            enum CodingKeys: String, CodingKey { case claimed_by, done }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(claimed_by, forKey: .claimed_by)
                try c.encode(done, forKey: .done)
            }
        }
        try await db.from("event_checklist").update(Row(claimed_by: claimedBy, done: done)).eq("id", value: id).execute()
    }

    static func deleteChecklist(_ id: UUID) async throws {
        try await db.from("event_checklist").delete().eq("id", value: id).execute()
    }
}

// MARK: - Live model for one event's trip

@MainActor @Observable
final class TripModel {
    let eventId: UUID
    var items: [TripItem] = []
    var expenses: [TripExpense] = []
    var payments: [TripPayment] = []
    var checklist: [ChecklistItem] = []
    var members: [Member] = []
    var loaded = false

    @ObservationIgnored private var channel: RealtimeChannelV2?
    @ObservationIgnored private var listenTask: Task<Void, Never>?
    @ObservationIgnored private var pendingReload: Task<Void, Never>?

    init(eventId: UUID) { self.eventId = eventId }

    var isEmpty: Bool { items.isEmpty && expenses.isEmpty && payments.isEmpty && checklist.isEmpty }
    var activeMembers: [Member] { members.filter(\.isActive) }
    func name(_ id: UUID?) -> String {
        guard let id else { return "Someone" }
        return members.first { $0.id == id }?.displayName ?? "Someone"
    }
    var balances: TripBalances { TripBalances(expenses: expenses, payments: payments) }

    func load() async {
        async let i = TripService.items(event: eventId)
        async let e = TripService.expenses(event: eventId)
        async let p = TripService.payments(event: eventId)
        async let c = TripService.checklist(event: eventId)
        if let v = try? await i { items = v }
        if let v = try? await e { expenses = v }
        if let v = try? await p { payments = v }
        if let v = try? await c { checklist = v }
        if members.isEmpty, let m = try? await GroupService.allMembers() { members = m }
        loaded = true
    }

    // Coalesce bursts of realtime changes into one reload.
    private func scheduleReload() {
        pendingReload?.cancel()
        pendingReload = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await self?.load()
        }
    }

    func start() async {
        await load()
        guard channel == nil else { return }
        let db = SupabaseManager.client
        let ch = db.channel("trip-\(eventId.uuidString.lowercased())")
        channel = ch
        let byEvent: RealtimePostgresFilter = .eq("event_id", value: eventId.uuidString.lowercased())
        let streams = [
            ch.postgresChange(AnyAction.self, schema: "public", table: "event_trip_items", filter: byEvent),
            ch.postgresChange(AnyAction.self, schema: "public", table: "event_trip_expenses", filter: byEvent),
            ch.postgresChange(AnyAction.self, schema: "public", table: "event_trip_payments", filter: byEvent),
            ch.postgresChange(AnyAction.self, schema: "public", table: "event_checklist", filter: byEvent),
            // These have no event column; they're small, so any change triggers a reload.
            ch.postgresChange(AnyAction.self, schema: "public", table: "event_trip_travelers"),
            ch.postgresChange(AnyAction.self, schema: "public", table: "event_trip_files"),
            ch.postgresChange(AnyAction.self, schema: "public", table: "event_trip_expense_shares"),
        ]
        try? await ch.subscribeWithError()
        listenTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for s in streams {
                    group.addTask { for await _ in s { await self?.scheduleReload() } }
                }
            }
        }
    }

    func stop() {
        listenTask?.cancel(); listenTask = nil
        pendingReload?.cancel()
        if let channel { Task { await SupabaseManager.client.removeChannel(channel) } }
        channel = nil
    }
}

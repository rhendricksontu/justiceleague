import Foundation
import UserNotifications
import Supabase

// Reminders before your own plans, scheduled on the phone.
//
// Plan times are wall-clock times at the place ("9:15 AM in Oklahoma City") with no
// time zone, so the server can't know when they happen. A local notification with a
// floating calendar trigger (no time zone) fires at that wall-clock time wherever the
// phone is, which is exactly right when traveling.
//
// Whose plans: flights and lodging you're marked on; reservations and other plans on
// events you RSVP'd Yes or Maybe to, or that you added. Rescheduled whenever the app
// comes forward and whenever an event's plans load, so edits by others are picked up.
@MainActor
enum PlanReminders {
    static let settingKey = "planReminders"
    private static let prefix = "plan-"
    private static var running = false

    static var enabled: Bool { UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true }

    private struct Row: Decodable {
        let id: UUID
        let eventId: UUID
        let memberId: UUID?
        let kind: TripKind
        let title: String
        let fromPlace: String?
        let toPlace: String?
        let address: String?
        let startsLocal: String?
        let endsLocal: String?
        let confirmation: String?
        let travelers: [T]
        struct T: Decodable { let memberId: UUID; enum CodingKeys: String, CodingKey { case memberId = "member_id" } }
        enum CodingKeys: String, CodingKey {
            case id, kind, title, address, confirmation, travelers
            case eventId = "event_id", memberId = "member_id"
            case fromPlace = "from_place", toPlace = "to_place"
            case startsLocal = "starts_local", endsLocal = "ends_local"
        }
    }
    private struct RSVP: Decodable {
        let eventId: UUID
        enum CodingKeys: String, CodingKey { case eventId = "event_id" }
    }

    struct Reminder: Equatable {
        let id: String
        let fire: Date
        let title: String
        let body: String
        let eventId: UUID
    }

    static func refresh(me: UUID) async {
        guard !running else { return }
        running = true
        defer { running = false }
        let center = UNUserNotificationCenter.current()

        guard enabled else { await clear(center); return }

        let db = SupabaseManager.client
        let today = TripTime.key(Calendar.current.startOfDay(for: Date()))
        guard let rows: [Row] = try? await db.from("event_trip_items")
            .select("id, event_id, member_id, kind, title, from_place, to_place, address, starts_local, ends_local, confirmation, travelers:event_trip_travelers(member_id)")
            .or("starts_local.gte.\(today),ends_local.gte.\(today)")
            .limit(300)
            .execute().value else { return }
        let rsvps: [RSVP] = (try? await db.from("event_rsvps").select("event_id")
            .eq("member_id", value: me).in("status", values: ["yes", "maybe"]).execute().value) ?? []
        let goingTo = Set(rsvps.map(\.eventId))

        let reminders = build(rows: rows, me: me, goingTo: goingTo, now: Date())
        #if DEBUG
        // Dev: PLAN_REMINDER_DUMP=1 writes what would be scheduled to Documents/plan-reminders.txt.
        if ProcessInfo.processInfo.environment["PLAN_REMINDER_DUMP"] != nil,
           let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"
            let text = reminders.map { "\(f.string(from: $0.fire)) | \($0.title) | \($0.body)" }.joined(separator: "\n")
            try? text.write(to: dir.appendingPathComponent("plan-reminders.txt"), atomically: true, encoding: .utf8)
        }
        #endif
        let settings = await center.notificationSettings()
        guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else { return }
        await clear(center)
        for r in reminders.prefix(50) {     // iOS keeps at most 64 pending per app
            let content = UNMutableNotificationContent()
            content.title = r.title
            content.body = r.body
            content.sound = .default
            content.threadIdentifier = "plans"
            content.userInfo = ["route": "ops:\(r.eventId.uuidString.lowercased())"]
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: r.fire)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)   // floating: no time zone
            try? await center.add(UNNotificationRequest(identifier: r.id, content: content, trigger: trigger))
        }
    }

    private static func clear(_ center: UNUserNotificationCenter) async {
        let ids = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    private static func build(rows: [Row], me: UUID, goingTo: Set<UUID>, now: Date) -> [Reminder] {
        var out: [Reminder] = []
        func add(_ item: Row, _ role: String, at fire: Date?, _ title: String, _ body: String) {
            guard let fire, fire > now.addingTimeInterval(60) else { return }
            out.append(Reminder(id: "\(prefix)\(item.id.uuidString.lowercased())-\(role)", fire: fire,
                                title: title, body: body, eventId: item.eventId))
        }
        func conf(_ r: Row) -> String? {
            guard let c = r.confirmation?.trimmed, !c.isEmpty else { return nil }
            return "Confirmation \(c)."
        }
        func joined(_ parts: [String?]) -> String { parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }

        for r in rows {
            let start = r.startsLocal.flatMap(TripTime.parse)
            let end = r.endsLocal.flatMap(TripTime.parse)
            let onIt = r.travelers.contains { $0.memberId == me }
            let mine = onIt || r.memberId == me || goingTo.contains(r.eventId)
            let place = r.address?.trimmed.nilIfEmpty
            switch r.kind {
            case .flight:
                guard onIt, let start else { continue }
                let route = [r.fromPlace?.trimmed.nilIfEmpty, r.toPlace?.trimmed.nilIfEmpty].compactMap { $0 }.joined(separator: " to ")
                add(r, "depart", at: start.addingTimeInterval(-3 * 3600), "\(r.title) departs at \(TripTime.time(start))",
                    joined([route.isEmpty ? nil : "\(route).", conf(r)]).nilIfEmpty ?? "Your flight leaves in 3 hours.")
            case .lodging:
                guard onIt else { continue }
                if let start {
                    add(r, "in", at: start.addingTimeInterval(-2 * 3600), "Check in at \(r.title) at \(TripTime.time(start))",
                        joined([place.map { "\($0)." }, conf(r)]).nilIfEmpty ?? "Check-in is in 2 hours.")
                }
                if let end {
                    add(r, "out", at: end.addingTimeInterval(-3600), "Check out of \(r.title) by \(TripTime.time(end))",
                        "Check-out is in an hour.")
                }
            case .reservation, .other:
                guard mine, let start else { continue }
                let lead: TimeInterval = r.kind == .reservation ? 2 * 3600 : 3600
                add(r, "start", at: start.addingTimeInterval(-lead), "\(r.title) at \(TripTime.time(start))",
                    joined([place.map { "\($0)." }, conf(r)]).nilIfEmpty
                        ?? (r.kind == .reservation ? "Your reservation is in 2 hours." : "Coming up in an hour."))
            }
        }
        return out.sorted { $0.fire < $1.fire }
    }
}

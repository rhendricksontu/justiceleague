import Foundation
import Supabase

// One member's dinner for one day.
struct KitchenMeal: Codable, Identifiable, Hashable {
    let id: UUID
    let memberId: UUID
    let mealDate: String          // yyyy-MM-dd
    var title: String
    var recipeURL: String?
    var recipeText: String?
    var member: MemberName?

    struct MemberName: Codable, Hashable {
        let displayName: String
        let avatar: String?
        enum CodingKeys: String, CodingKey { case displayName = "display_name", avatar }
    }

    var name: String { member?.displayName ?? Copy.memberFallbackName }
    var avatar: String? { member?.avatar }
    var hasRecipe: Bool { link != nil || !(recipeText ?? "").trimmed.isEmpty }
    var link: URL? {
        guard let s = recipeURL?.trimmed, !s.isEmpty else { return nil }
        return URL(string: s)
    }

    enum CodingKeys: String, CodingKey {
        case id, title, member
        case memberId = "member_id"
        case mealDate = "meal_date"
        case recipeURL = "recipe_url"
        case recipeText = "recipe_text"
    }
}

enum KitchenService {
    private static var db: SupabaseClient { SupabaseManager.client }

    static let select = "id, member_id, meal_date, title, recipe_url, recipe_text, member:members!kitchen_meals_member_id_fkey(display_name, avatar)"

    // Everyone's meals from `start` through `end` (inclusive, yyyy-MM-dd).
    static func meals(from start: String, through end: String) async throws -> [KitchenMeal] {
        try await db.from("kitchen_meals")
            .select(select)
            .gte("meal_date", value: start)
            .lte("meal_date", value: end)
            .order("meal_date", ascending: true)
            .order("created_at", ascending: true)
            .execute().value
    }

    struct MealRow: Encodable {
        let member_id: UUID
        let meal_date: String
        let title: String
        let recipe_url: String?
        let recipe_text: String?
    }

    // Add or replace the member's meal for a day.
    static func save(memberId: UUID, day: String, title: String,
                     recipeURL: String?, recipeText: String?) async throws {
        try await db.from("kitchen_meals")
            .upsert(MealRow(member_id: memberId, meal_date: day, title: title,
                            recipe_url: recipeURL, recipe_text: recipeText),
                    onConflict: "member_id,meal_date")
            .execute()
    }

    static func delete(memberId: UUID, day: String) async throws {
        try await db.from("kitchen_meals").delete()
            .eq("member_id", value: memberId)
            .eq("meal_date", value: day)
            .execute()
    }
}

// The Sunday-to-Saturday week containing a given day, in the group's time zone.
struct MealWeek: Equatable {
    let start: Date   // Sunday, midnight (Config.timeZone)

    static var current: MealWeek { MealWeek(containing: Date()) }

    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = Config.timeZone
        c.firstWeekday = 1   // Sunday
        return c
    }

    init(containing date: Date) {
        let c = Self.calendar
        start = c.dateInterval(of: .weekOfYear, for: date)?.start ?? c.startOfDay(for: date)
    }
    private init(start: Date) { self.start = start }

    func shifted(by weeks: Int) -> MealWeek {
        MealWeek(start: Self.calendar.date(byAdding: .day, value: 7 * weeks, to: start)!)
    }

    var days: [Date] { (0..<7).map { Self.calendar.date(byAdding: .day, value: $0, to: start)! } }
    var dayStrings: [String] { days.map { Date.triviaDayString($0) } }
    var isCurrent: Bool { self == .current }

    // "Dec 20 to 26" or "Dec 27 to Jan 2".
    var title: String {
        let f = DateFormatter(); f.timeZone = Config.timeZone
        let end = days[6]
        f.dateFormat = "MMM d"
        let a = f.string(from: start)
        let sameMonth = Self.calendar.component(.month, from: start) == Self.calendar.component(.month, from: end)
        f.dateFormat = sameMonth ? "d" : "MMM d"
        return "\(a) to \(f.string(from: end))"
    }

    static func weekday(_ d: Date, style: String = "EEE") -> String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = style
        return f.string(from: d)
    }
}

import Foundation
import Supabase

enum RecipeCategory: String, CaseIterable, Identifiable, Codable {
    case breakfast, lunch, dinner, appetizer, side, snack, dessert, baking, cocktail, juice, shake, other
    var id: String { rawValue }

    var title: String {
        switch self {
        case .breakfast: "Breakfast"
        case .lunch:     "Lunch"
        case .dinner:    "Dinner"
        case .appetizer: "Appetizers"
        case .side:      "Sides"
        case .snack:     "Snacks"
        case .dessert:   "Desserts"
        case .baking:    "Breads & Baking"
        case .cocktail:  "Cocktails"
        case .juice:     "Juices"
        case .shake:     "Shakes & Smoothies"
        case .other:     "Other"
        }
    }

    var icon: String {
        switch self {
        case .breakfast: "sunrise.fill"
        case .lunch:     "takeoutbag.and.cup.and.straw.fill"
        case .dinner:    "fork.knife"
        case .appetizer: "circle.grid.2x2.fill"
        case .side:      "leaf.fill"
        case .snack:     "carrot.fill"
        case .dessert:   "birthday.cake.fill"
        case .baking:    "oven.fill"
        case .cocktail:  "wineglass.fill"
        case .juice:     "drop.fill"
        case .shake:     "mug.fill"
        case .other:     "book.closed.fill"
        }
    }
}

struct Recipe: Codable, Identifiable, Hashable {
    let id: UUID
    let memberId: UUID
    var title: String
    var category: RecipeCategory
    var sourceURL: String?
    var ingredients: String?
    var instructions: String?
    var photoPath: String?
    var createdAt: Date?
    var member: MemberName?

    struct MemberName: Codable, Hashable {
        let displayName: String
        let avatar: String?
        enum CodingKeys: String, CodingKey { case displayName = "display_name", avatar }
    }

    var name: String { member?.displayName ?? Copy.memberFallbackName }
    var avatar: String? { member?.avatar }
    var link: URL? {
        guard let s = sourceURL?.trimmed, !s.isEmpty else { return nil }
        return URL(string: s)
    }

    func matches(_ query: String) -> Bool {
        let q = query.trimmed.lowercased()
        guard !q.isEmpty else { return true }
        return [title, ingredients ?? "", name, category.title]
            .contains { $0.lowercased().contains(q) }
    }

    enum CodingKeys: String, CodingKey {
        case id, title, category, ingredients, instructions, member
        case memberId = "member_id"
        case sourceURL = "source_url"
        case photoPath = "photo_path"
        case createdAt = "created_at"
    }
}

enum RecipeService {
    private static var db: SupabaseClient { SupabaseManager.client }
    static let photoBucket = "recipe-photos"

    static let select = "id, member_id, title, category, source_url, ingredients, instructions, photo_path, created_at, member:members!recipes_member_id_fkey(display_name, avatar)"

    // The whole book, newest first. The group is small, so search and category
    // filtering happen on the device for instant results.
    static func all() async throws -> [Recipe] {
        try await db.from("recipes").select(select)
            .order("created_at", ascending: false)
            .execute().value
    }

    static func recipe(_ id: UUID) async throws -> Recipe? {
        let rows: [Recipe] = try await db.from("recipes").select(select)
            .eq("id", value: id).limit(1).execute().value
        return rows.first
    }

    struct Row: Encodable {
        let member_id: UUID
        let title: String
        let category: String
        let source_url: String?
        let ingredients: String?
        let instructions: String?
        let photo_path: String?
    }

    static func create(_ row: Row) async throws {
        try await db.from("recipes").insert(row).execute()
    }

    static func update(id: UUID, _ row: Row) async throws {
        try await db.from("recipes").update(row).eq("id", value: id).execute()
    }

    static func delete(_ recipe: Recipe) async throws {
        try await db.from("recipes").delete().eq("id", value: recipe.id).execute()
        if let p = recipe.photoPath {
            try? await GroupService.removeStorageObject(bucket: photoBucket, path: p)
        }
    }
}

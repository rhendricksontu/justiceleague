import Foundation
import Supabase

// Army Memos — the daily group check-in. Shared board: everyone reads everyone's.
enum MemoService {
    private static var db: SupabaseClient { SupabaseManager.client }

    // Name the FK explicitly so the member embed stays unambiguous even if other tables
    // reference army_memos (an implicit junction would otherwise break this embed).
    static let select = "id, member_id, memo_date, body, created_at, member:members!army_memos_member_id_fkey(display_name, avatar)"

    // Everyone's memos for a given day (yyyy-MM-dd), oldest first.
    static func memos(on day: String) async throws -> [ArmyMemo] {
        try await db.from("army_memos")
            .select(select)
            .eq("memo_date", value: day)
            .order("created_at", ascending: true)
            .execute().value
    }

    // The current member's memo for a day, if filed.
    static func myMemo(memberId: UUID, day: String) async throws -> ArmyMemo? {
        let rows: [ArmyMemo] = try await db.from("army_memos")
            .select(select)
            .eq("member_id", value: memberId)
            .eq("memo_date", value: day)
            .limit(1)
            .execute().value
        return rows.first
    }

    struct NewMemo: Encodable { let member_id: UUID; let memo_date: String; let body: String }

    // File (or update) the member's memo for the day.
    static func submit(memberId: UUID, day: String, body: String) async throws {
        try await db.from("army_memos")
            .upsert(NewMemo(member_id: memberId, memo_date: day, body: body),
                    onConflict: "member_id,memo_date")
            .execute()
    }

    // Remove the member's memo for the day.
    static func delete(memberId: UUID, day: String) async throws {
        try await db.from("army_memos").delete()
            .eq("member_id", value: memberId)
            .eq("memo_date", value: day)
            .execute()
    }
}

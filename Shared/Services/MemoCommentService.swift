import Foundation
import Supabase

// Comments + reactions on a League Memo. Isolated from the Comms chat tables.
enum MemoCommentService {
    private static var db: SupabaseClient { SupabaseManager.client }

    static let select = "id, memo_id, member_id, body, created_at, edited_at, member:members!memo_comments_member_id_fkey(display_name, avatar)"

    static func comments(memoId: UUID) async throws -> [MemoComment] {
        try await db.from("memo_comments")
            .select(select)
            .eq("memo_id", value: memoId)
            .order("created_at", ascending: true)
            .execute().value
    }

    struct NewComment: Encodable { let id: UUID; let memo_id: UUID; let member_id: UUID; let body: String }

    // Client generates the id so the optimistic row reconciles with the realtime insert.
    static func send(id: UUID, memoId: UUID, memberId: UUID, body: String) async throws {
        try await db.from("memo_comments")
            .insert(NewComment(id: id, memo_id: memoId, member_id: memberId, body: body))
            .execute()
    }

    static func delete(id: UUID) async throws {
        try await db.from("memo_comments").delete().eq("id", value: id).execute()
    }

    // Reactions decode straight into MessageReaction by aliasing comment_id → message_id.
    static func reactions(commentIds: [UUID]) async throws -> [MessageReaction] {
        guard !commentIds.isEmpty else { return [] }
        return try await db.from("memo_comment_reactions")
            .select("message_id:comment_id, member_id, emoji")
            .in("comment_id", values: commentIds.map(\.uuidString))
            .execute().value
    }

    struct NewReaction: Encodable { let comment_id: UUID; let member_id: UUID; let emoji: String }

    static func setReaction(commentId: UUID, memberId: UUID, emoji: String) async throws {
        try await db.from("memo_comment_reactions")
            .upsert(NewReaction(comment_id: commentId, member_id: memberId, emoji: emoji),
                    onConflict: "comment_id,member_id")
            .execute()
    }

    static func removeReaction(commentId: UUID, memberId: UUID) async throws {
        try await db.from("memo_comment_reactions").delete()
            .eq("comment_id", value: commentId)
            .eq("member_id", value: memberId)
            .execute()
    }

    // MARK: Reactions on the memo itself

    static func memoReactions(memoId: UUID) async throws -> [MessageReaction] {
        try await db.from("memo_reactions")
            .select("message_id:memo_id, member_id, emoji")
            .eq("memo_id", value: memoId)
            .execute().value
    }

    struct NewMemoReaction: Encodable { let memo_id: UUID; let member_id: UUID; let emoji: String }

    static func setMemoReaction(memoId: UUID, memberId: UUID, emoji: String) async throws {
        try await db.from("memo_reactions")
            .upsert(NewMemoReaction(memo_id: memoId, member_id: memberId, emoji: emoji),
                    onConflict: "memo_id,member_id")
            .execute()
    }

    static func removeMemoReaction(memoId: UUID, memberId: UUID) async throws {
        try await db.from("memo_reactions").delete()
            .eq("memo_id", value: memoId)
            .eq("member_id", value: memberId)
            .execute()
    }
}

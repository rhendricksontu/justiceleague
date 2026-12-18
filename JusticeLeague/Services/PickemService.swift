import Foundation
import Supabase

// Sportsbook · Pick 'em data access. RLS is the real gatekeeper (only the Bookie
// writes matchups; members write only their own pick, and only before lock).
enum PickemService {
    private static var db: SupabaseClient { SupabaseManager.client }

    // MARK: Matchups

    static let matchupSelect = "id, sport, side_a, side_b, spread_a, neutral_site, note, lock_at, result, score_a, score_b, created_by, created_at, resolved_at"

    // Newest first — the UI groups these into Open / Locked / Final. Paged so a growing
    // all-time history isn't truncated at the 1000-row cap (which would also drop ids
    // from the picks/participants queries that depend on this list).
    static func matchups() async throws -> [PickemMatchup] {
        try await fetchAllPages { from, to in
            try await db.from("pickem_matchups")
                .select(matchupSelect)
                .order("lock_at", ascending: false).order("id")
                .range(from: from, to: to)
                .execute().value
        }
    }

    struct NewMatchup: Encodable {
        let id: UUID
        let sport: String
        let side_a: String
        let side_b: String
        let spread_a: Double
        let neutral_site: Bool
        let note: String?
        let lock_at: Date
        let created_by: UUID
    }

    static func createMatchup(sport: Sport, sideA: String, sideB: String, spreadA: Double,
                              neutralSite: Bool, note: String?, lockAt: Date, by memberId: UUID) async throws {
        try await db.from("pickem_matchups").insert(
            NewMatchup(id: UUID(), sport: sport.rawValue, side_a: sideA, side_b: sideB,
                       spread_a: spreadA, neutral_site: neutralSite,
                       note: (note?.isEmpty ?? true) ? nil : note,
                       lock_at: lockAt, created_by: memberId)
        ).execute()
    }

    struct MatchupPatch: Encodable {
        let sport: String
        let side_a: String
        let side_b: String
        let spread_a: Double
        let neutral_site: Bool
        let lock_at: Date
    }

    // Fix a matchup's details (e.g. a wrong spread) before it locks.
    static func updateMatchup(id: UUID, sport: Sport, sideA: String, sideB: String, spreadA: Double,
                              neutralSite: Bool, lockAt: Date) async throws {
        try await db.from("pickem_matchups").update(
            MatchupPatch(sport: sport.rawValue, side_a: sideA, side_b: sideB,
                         spread_a: spreadA, neutral_site: neutralSite, lock_at: lockAt)
        ).eq("id", value: id).execute()
    }

    static func deleteMatchup(id: UUID) async throws {
        try await db.from("pickem_matchups").delete().eq("id", value: id).execute()
    }

    // Bookie enters the final score; the server grades against the spread.
    static func resolve(matchupId: UUID, scoreA: Int, scoreB: Int) async throws {
        struct P: Encodable { let p_matchup: UUID; let p_score_a: Int; let p_score_b: Int }
        try await db.rpc("resolve_pickem",
                         params: P(p_matchup: matchupId, p_score_a: scoreA, p_score_b: scoreB)).execute()
    }

    static func reopen(matchupId: UUID) async throws {
        struct P: Encodable { let p_matchup: UUID }
        try await db.rpc("unresolve_pickem", params: P(p_matchup: matchupId)).execute()
    }

    // MARK: Picks

    // Every pick I'm allowed to see for these matchups: my own always, everyone's
    // once a matchup has locked (RLS decides). The UI groups by matchup id. Paged so a
    // large all-time history (>1000 picks) is never truncated by the default row cap.
    static func picks(matchupIds: [UUID]) async throws -> [PickemPickRow] {
        guard !matchupIds.isEmpty else { return [] }
        let ids = matchupIds.map(\.uuidString)
        return try await fetchAllPages { from, to in
            try await db.from("pickem_picks")
                .select("matchup_id, member_id, side, member:members(display_name, avatar)")
                .in("matchup_id", values: ids)
                .order("matchup_id", ascending: true).order("member_id", ascending: true)
                .range(from: from, to: to)
                .execute().value
        }
    }

    struct NewPick: Encodable { let matchup_id: UUID; let member_id: UUID; let side: String }

    static func pick(matchupId: UUID, memberId: UUID, side: String) async throws {
        try await db.from("pickem_picks")
            .upsert(NewPick(matchup_id: matchupId, member_id: memberId, side: side),
                    onConflict: "matchup_id,member_id")
            .execute()
    }

    static func removePick(matchupId: UUID, memberId: UUID) async throws {
        try await db.from("pickem_picks").delete()
            .eq("matchup_id", value: matchupId)
            .eq("member_id", value: memberId)
            .execute()
    }

    // Who has picked each matchup (member only, no side) — for the "still to pick" list.
    struct Participant: Decodable {
        let matchupId: UUID
        let memberId: UUID
        enum CodingKeys: String, CodingKey {
            case matchupId = "matchup_id"
            case memberId = "member_id"
        }
    }
    // Participation is only needed for the still-open (non-resolved) matchups the UI
    // shows "missing picks" for, so scope to those ids. (Fetching the whole view
    // unbounded would hit the 1000-row cap and silently drop the newest picks.)
    static func participants(matchupIds: [UUID]) async throws -> [Participant] {
        guard !matchupIds.isEmpty else { return [] }
        return try await db.from("v_pickem_participants")
            .select("matchup_id, member_id")
            .in("matchup_id", values: matchupIds.map(\.uuidString))
            .execute().value
    }

    // MARK: Records (all-time, per member+sport)

    static func records() async throws -> [PickemRecord] {
        try await db.from("v_pickem_records").select().execute().value
    }

    // Bookie-only: send one push to the group that new pick 'ems are up.
    static func notifyGroup() async throws {
        try await db.rpc("notify_pickem_slate").execute()
    }

    // How many still-open pick 'ems the current member hasn't picked — the MWR badge.
    static func outstandingCount() async throws -> Int {
        try await db.rpc("pickem_outstanding_count").execute().value
    }

    // Bookie-only: reset one league's leaderboard back to 0-0.
    static func resetLeague(_ sport: Sport) async throws {
        struct P: Encodable { let p_sport: String }
        try await db.rpc("reset_pickem_league", params: P(p_sport: sport.rawValue)).execute()
    }
}

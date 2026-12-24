import Foundation
import Supabase

// Trivia (Intel tab) data access. RLS on the server is the real gatekeeper;
// these are just typed helpers over Postgrest.
enum TriviaService {
    private static var db: SupabaseClient { SupabaseManager.client }

    // MARK: Questions

    static func question(on day: String) async throws -> TriviaQuestion? {
        let rows: [TriviaQuestion] = try await db
            .from("trivia_questions")
            .select()
            .eq("question_date", value: day)
            .limit(1)
            .execute().value
        return rows.first
    }

    static func todaysQuestion() async throws -> TriviaQuestion? {
        try await question(on: Date.triviaDayString())
    }

    struct NewQuestion: Encodable {
        let question_date: String
        let prompt: String
        let created_by: UUID
    }
    struct NewAnswerKey: Encodable {
        let question_id: UUID
        let correct_answer: String
    }

    // Master creates today's question + its (hidden) answer key.
    @discardableResult
    static func createQuestion(prompt: String, answer: String, by memberId: UUID,
                               day: String = Date.triviaDayString()) async throws -> TriviaQuestion {
        let inserted: TriviaQuestion = try await db
            .from("trivia_questions")
            .insert(NewQuestion(question_date: day, prompt: prompt, created_by: memberId))
            .select()
            .single()
            .execute().value

        try await db
            .from("trivia_answer_keys")
            .insert(NewAnswerKey(question_id: inserted.id, correct_answer: answer))
            .execute()

        return inserted
    }

    // Master fixes a mistake in the prompt and/or the correct answer.
    static func updateQuestion(questionId: UUID, prompt: String, answer: String) async throws {
        struct PromptPatch: Encodable { let prompt: String }
        try await db
            .from("trivia_questions")
            .update(PromptPatch(prompt: prompt))
            .eq("id", value: questionId)
            .execute()
        try await db
            .from("trivia_answer_keys")
            .upsert(NewAnswerKey(question_id: questionId, correct_answer: answer), onConflict: "question_id")
            .execute()
    }

    struct RevealPatch: Encodable { let revealed = true; let revealed_at: String }

    static func reveal(question: TriviaQuestion) async throws {
        let now = ISO8601DateFormatter().string(from: Date())
        try await db
            .from("trivia_questions")
            .update(RevealPatch(revealed_at: now))
            .eq("id", value: question.id)
            .execute()
    }

    // Undo an accidental reveal — hides answers from members again. Grades are
    // preserved; re-revealing restores everything.
    // Persist the master's grading-lock choice for a question (current day).
    static func setGradingLock(questionId: UUID, locked: Bool) async throws {
        struct LockPatch: Encodable { let grading_locked: Bool }
        try await db
            .from("trivia_questions")
            .update(LockPatch(grading_locked: locked))
            .eq("id", value: questionId)
            .execute()
    }

    // Master-only: wipe the given day's question, answers, and Comms cards so a fresh
    // question can be posted (see the restart_trivia migration).
    static func restartTrivia(day: String) async throws {
        struct DayParam: Encodable { let p_day: String }
        try await db.rpc("restart_trivia", params: DayParam(p_day: day)).execute()
    }

    // Clown avatars.
    static func clownedMemberIds() async throws -> [UUID] {
        struct Row: Decodable { let id: UUID }
        let rows: [Row] = try await db.from("members").select("id").eq("clowned", value: true).execute().value
        return rows.map(\.id)
    }
    static func setMemberClowned(_ memberId: UUID, clowned: Bool) async throws {
        struct P: Encodable { let p_member: UUID; let p_clowned: Bool }
        try await db.rpc("set_member_clowned", params: P(p_member: memberId, p_clowned: clowned)).execute()
    }
    // All-time clown tally, most-clowned first.
    static func clownScores() async throws -> [ClownScore] {
        try await db.from("members")
            .select("id, display_name, avatar, clown_count")
            .gt("clown_count", value: 0)
            .order("clown_count", ascending: false)
            .execute().value
    }

    static func unreveal(question: TriviaQuestion) async throws {
        struct UnrevealPatch: Encodable { let revealed = false }
        try await db
            .from("trivia_questions")
            .update(UnrevealPatch())
            .eq("id", value: question.id)
            .execute()
    }

    // MARK: Answer key (visible to master anytime, everyone after reveal)

    static func answerKey(for questionId: UUID) async throws -> AnswerKey? {
        let rows: [AnswerKey] = try await db
            .from("trivia_answer_keys")
            .select()
            .eq("question_id", value: questionId)
            .limit(1)
            .execute().value
        return rows.first
    }

    // MARK: Responses

    static func myResponse(questionId: UUID, memberId: UUID) async throws -> TriviaResponse? {
        let rows: [TriviaResponse] = try await db
            .from("trivia_responses")
            .select()
            .eq("question_id", value: questionId)
            .eq("member_id", value: memberId)
            .limit(1)
            .execute().value
        return rows.first
    }

    struct NewResponse: Encodable {
        let question_id: UUID
        let member_id: UUID
        let answer: String
    }

    static func submit(questionId: UUID, memberId: UUID, answer: String) async throws {
        try await db
            .from("trivia_responses")
            .upsert(
                NewResponse(question_id: questionId, member_id: memberId, answer: answer),
                onConflict: "question_id,member_id"
            )
            .execute()
    }

    // Responses joined with names. Before reveal RLS returns only your own row;
    // after reveal it returns everyone's.
    static func responses(questionId: UUID) async throws -> [ResponseWithName] {
        try await db
            .from("trivia_responses")
            .select("id, question_id, member_id, answer, is_correct, submitted_at, member:members(display_name, avatar)")
            .eq("question_id", value: questionId)
            .order("submitted_at", ascending: true)
            .execute().value
    }

    struct GradePatch: Encodable { let is_correct: Bool; let graded_at: String }

    static func grade(responseId: UUID, correct: Bool) async throws {
        let now = ISO8601DateFormatter().string(from: Date())
        try await db
            .from("trivia_responses")
            .update(GradePatch(is_correct: correct, graded_at: now))
            .eq("id", value: responseId)
            .execute()
    }

    // Clear a grade back to ungraded (tapping the active grade again).
    static func ungrade(responseId: UUID) async throws {
        struct UngradePatch: Encodable {
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encodeNil(forKey: .is_correct)
                try c.encodeNil(forKey: .graded_at)
            }
            enum CodingKeys: String, CodingKey { case is_correct, graded_at }
        }
        try await db
            .from("trivia_responses")
            .update(UngradePatch())
            .eq("id", value: responseId)
            .execute()
    }

    // Who has answered (names only, no answers) — safe to show before reveal.
    static func participation(questionId: UUID) async throws -> [Participation] {
        try await db
            .rpc("question_participation", params: ["qid": questionId])
            .execute().value
    }

    // MARK: Leaderboards

    static func monthlyScores(monthStart: String) async throws -> [MonthlyScore] {
        try await db
            .from("v_monthly_scores")
            .select()
            .eq("month", value: monthStart)
            .order("correct_count", ascending: false)
            .execute().value
    }

    static func monthlyWinners() async throws -> [MonthlyWinner] {
        try await db
            .from("v_monthly_winners")
            .select()
            .order("month", ascending: false)
            .execute().value
    }

    // Intel (trivia) tab badge.
    static func markTriviaRead() async throws {
        try await db.rpc("mark_trivia_read").execute()
    }
    static func triviaUnreadCount() async throws -> Int {
        try await db.rpc("trivia_unread_count").execute().value
    }

}

// Formatting helpers used by the leaderboard views.
enum MonthFmt {
    static func startOfCurrentMonth() -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = Config.timeZone
        let comps = cal.dateComponents([.year, .month], from: Date())
        let start = cal.date(from: comps)!
        return SupabaseManager.dayFormatter.string(from: start)
    }

    static func label(_ date: Date) -> String {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "LLLL yyyy"
        return f.string(from: date)
    }
}

import Foundation
import Observation
import Supabase

@MainActor
@Observable
final class TodayModel {
    var loading = true
    var errorText: String?
    var day: String = Date.triviaDayString()   // the day being viewed (yyyy-MM-dd)

    // Realtime so a question posted/deleted (e.g. a master restart) updates Intel live.
    private var channel: RealtimeChannelV2?
    private var listenTask: Task<Void, Never>?
    private var viewer: Member?   // the current member, for realtime reloads
    private var db: SupabaseClient { SupabaseManager.client }

    var question: TriviaQuestion?
    var myResponse: TriviaResponse?
    var myMemo: ArmyMemo?        // today's Army Memo — must be filed before answering
    var answerKey: AnswerKey?
    var responses: [ResponseWithName] = []
    var participation: [Participation] = []

    var answeredCount: Int { participation.filter(\.hasAnswered).count }
    var totalCount: Int { participation.count }

    // Responses listed by name A–Z.
    var sortedResponses: [ResponseWithName] {
        responses.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // Cached-first-paint: the last-loaded day's snapshot, so reopening Intel on the
    // same day shows content instantly instead of a spinner.
    struct Cached: Codable {
        var day: String
        var question: TriviaQuestion?
        var myResponse: TriviaResponse?
        var answerKey: AnswerKey?
        var responses: [ResponseWithName]
        var participation: [Participation]
    }
    private static let cacheFile = "intel-today.json"

    @discardableResult
    func applyCache() -> Bool {
        guard question == nil,
              let c = DiskCache.load(Cached.self, from: Self.cacheFile), c.day == day else { return false }
        question = c.question; myResponse = c.myResponse; answerKey = c.answerKey
        responses = c.responses; participation = c.participation
        loading = false
        return true
    }

    private func saveCache() {
        DiskCache.save(Cached(day: day, question: question, myResponse: myResponse,
                              answerKey: answerKey, responses: responses, participation: participation),
                       as: Self.cacheFile)
    }

    func load(member: Member) async {
        viewer = member   // remembered so realtime changes can reload
        loading = true
        errorText = nil
        do {
            async let questionReq = TriviaService.question(on: day)
            // Always refresh the member's memo for the viewed day — even when there's no
            // question yet — so the master's "file a memo before posting" gate is accurate.
            // (It used to be fetched only after this guard, so with no question it went
            // stale and the master could post without being prompted.)
            async let myMemoReq: ArmyMemo? = MemoService.myMemo(memberId: member.id, day: day)
            let q = try await questionReq
            let fetchedMyMemo = try? await myMemoReq
            guard let q else {
                question = nil; myResponse = nil; responses = []
                participation = []; answerKey = nil
                myMemo = fetchedMyMemo
                loading = false
                saveCache()
                return
            }

            // Fetch every dependent section at once so the page loads in a single
            // round-trip's time instead of four back-to-back requests.
            //  - participation: everyone can see who has answered.
            //  - answerKey: master sees it anytime; members only after reveal.
            //  - responses: only exist/visible once revealed.
            //  - myResponse: members only (the master doesn't answer).
            async let participationFetch = TriviaService.participation(questionId: q.id)
            async let answerKeyFetch = TriviaService.answerKey(for: q.id)
            async let responsesFetch: [ResponseWithName] =
                q.revealed ? TriviaService.responses(questionId: q.id) : []
            async let myResponseFetch: TriviaResponse? =
                member.isTriviaMaster ? nil : TriviaService.myResponse(questionId: q.id, memberId: member.id)

            // The master who posted the question stays off the roll call.
            let fetchedParticipation = ((try? await participationFetch) ?? [])
                .filter { $0.memberId != q.createdBy }
            let fetchedAnswerKey = try? await answerKeyFetch
            let fetchedResponses = (try? await responsesFetch) ?? []
            let fetchedMyResponse = try? await myResponseFetch

            // Assign in one pass so all sections appear together.
            question = q
            participation = fetchedParticipation
            answerKey = fetchedAnswerKey
            responses = fetchedResponses
            myResponse = fetchedMyResponse
            myMemo = fetchedMyMemo
            saveCache()
        } catch {
            errorText = friendly(error)
        }
        loading = false
    }

    // MARK: - Realtime (keeps Intel live for posts/edits/deletes of the trivia)

    func startRealtime() async {
        guard channel == nil else { return }
        let channel = db.channel("public:trivia")
        self.channel = channel
        let ins = channel.postgresChange(InsertAction.self, schema: "public", table: "trivia_questions")
        let upd = channel.postgresChange(UpdateAction.self, schema: "public", table: "trivia_questions")
        let del = channel.postgresChange(DeleteAction.self, schema: "public", table: "trivia_questions")
        try? await channel.subscribeWithError()
        let dec = JSONDecoder()
        listenTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await c in ins {
                    if let r = try? c.decodeRecord(as: RealtimeTriviaRow.self, decoder: dec) {
                        await self?.onTriviaUpsert(day: r.question_date)
                    } } }
                group.addTask { for await c in upd {
                    if let r = try? c.decodeRecord(as: RealtimeTriviaRow.self, decoder: dec) {
                        await self?.onTriviaUpsert(day: r.question_date)
                    } } }
                group.addTask { for await c in del {
                    if let r = try? c.decodeOldRecord(as: DeletedIDRow.self, decoder: dec) {
                        await self?.onTriviaDelete(id: r.id)
                    } } }
            }
        }
    }

    func stopRealtime() {
        listenTask?.cancel(); listenTask = nil
        if let channel { Task { await db.removeChannel(channel) } }
        channel = nil
    }

    // A question posted/edited on the day in view — reload so it appears/updates live.
    private func onTriviaUpsert(day changedDay: String) async {
        guard changedDay == day, let m = viewer else { return }
        await load(member: m)
    }

    // The question currently on screen was deleted (e.g. a master restart) — reload so
    // it disappears live and the day reads fresh.
    private func onTriviaDelete(id: UUID) async {
        guard id == question?.id, let m = viewer else { return }
        await load(member: m)
    }

    func post(prompt: String, answer: String, by member: Member) async -> Bool {
        errorText = nil
        do {
            _ = try await TriviaService.createQuestion(prompt: prompt, answer: answer, by: member.id, day: day)
            await load(member: member)
            return true
        } catch {
            errorText = friendly(error)
            return false
        }
    }

    // Master-only: wipe the day's question, all answers, and its Comms cards, then
    // reload to an empty state so a fresh question can be posted.
    func restart(member: Member) async -> Bool {
        errorText = nil
        do {
            try await TriviaService.restartTrivia(day: day)
            await load(member: member)
            return true
        } catch {
            errorText = friendly(error)
            return false
        }
    }

    func submit(answer: String, member: Member) async -> Bool {
        guard let q = question else { return false }
        errorText = nil
        do {
            try await TriviaService.submit(questionId: q.id, memberId: member.id, answer: answer)
            await load(member: member)
            return true
        } catch {
            errorText = friendly(error)
            return false
        }
    }

    func editQuestion(prompt: String, answer: String, member: Member) async -> Bool {
        guard let q = question else { return false }
        errorText = nil
        do {
            try await TriviaService.updateQuestion(questionId: q.id, prompt: prompt, answer: answer)
            await load(member: member)
            return true
        } catch {
            errorText = friendly(error)
            return false
        }
    }

    func setGradingLock(_ locked: Bool, member: Member) async {
        guard let q = question else { return }
        do {
            try await TriviaService.setGradingLock(questionId: q.id, locked: locked)
            await load(member: member)
        } catch {
            errorText = friendly(error)
        }
    }

    func reveal(member: Member) async {
        guard let q = question else { return }
        errorText = nil
        do {
            try await TriviaService.reveal(question: q)
            await load(member: member)
        } catch {
            errorText = friendly(error)
        }
    }

    func unreveal(member: Member) async {
        guard let q = question else { return }
        errorText = nil
        do {
            try await TriviaService.unreveal(question: q)
            await load(member: member)
        } catch {
            errorText = friendly(error)
        }
    }

    func grade(_ response: ResponseWithName, correct: Bool, member: Member) async {
        do {
            try await TriviaService.grade(responseId: response.id, correct: correct)
            responses = try await TriviaService.responses(questionId: response.questionId)
        } catch {
            errorText = friendly(error)
        }
    }

    func ungrade(_ response: ResponseWithName, member: Member) async {
        do {
            try await TriviaService.ungrade(responseId: response.id)
            responses = try await TriviaService.responses(questionId: response.questionId)
        } catch {
            errorText = friendly(error)
        }
    }

    private func friendly(_ error: Error) -> String {
        "Couldn't reach HQ. Pull to refresh and try again."
    }
}

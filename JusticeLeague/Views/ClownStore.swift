import Foundation
import Observation
import Supabase

// App-wide set of members currently wearing the clown avatar. Loaded once, then kept
// live via realtime on `members`, so a clown slapped on during grading shows up for
// everyone instantly. Read by AvatarBadge to swap in the clown portrait.
@MainActor
@Observable
final class ClownStore {
    static let shared = ClownStore()
    private(set) var clowned: Set<UUID> = []

    private var channel: RealtimeChannelV2?
    private var task: Task<Void, Never>?
    private var db: SupabaseClient { SupabaseManager.client }

    func isClowned(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return clowned.contains(id)
    }

    func start() async {
        await refresh()
        guard channel == nil else { return }
        let channel = db.channel("public:clowns")
        self.channel = channel
        let updates = channel.postgresChange(UpdateAction.self, schema: "public", table: "members")
        try? await channel.subscribeWithError()
        task = Task { [weak self] in
            for await _ in updates { await self?.refresh() }
        }
    }

    func refresh() async {
        if let ids = try? await TriviaService.clownedMemberIds() { clowned = Set(ids) }
    }
}

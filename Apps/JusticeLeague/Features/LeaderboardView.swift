import SwiftUI

@MainActor
@Observable
final class LeaderboardModel {
    var monthlyScores: [MonthlyScore] = []
    var winners: [MonthlyWinner] = []
    var clownScores: [ClownScore] = []   // all-time clown tally
    var avatars: [UUID: String] = [:]   // memberId -> chosen avatar id
    var masters: Set<UUID> = []          // trivia masters
    var loading = true

    struct Cached: Codable {
        var scores: [MonthlyScore]; var winners: [MonthlyWinner]
        var avatars: [UUID: String]; var masters: [UUID]
        var clowns: [ClownScore] = []
    }
    private static let cacheFile = "leaderboard.json"

    // Paint the last-known standings instantly (returns whether anything was
    // applied), so the leaderboard doesn't flash a spinner on a cold open.
    @discardableResult
    func applyCache() -> Bool {
        guard monthlyScores.isEmpty && winners.isEmpty,
              let c = DiskCache.load(Cached.self, from: Self.cacheFile) else { return false }
        monthlyScores = c.scores; winners = c.winners
        avatars = c.avatars; masters = Set(c.masters)
        clownScores = c.clowns
        loading = false
        return true
    }

    private func sortScores(_ scores: [MonthlyScore]) -> [MonthlyScore] {
        func firstName(_ n: String) -> String { n.split(separator: " ").first.map(String.init) ?? n }
        return scores.sorted { a, b in
            a.correctCount != b.correctCount
                ? a.correctCount > b.correctCount
                : firstName(a.displayName).localizedCaseInsensitiveCompare(firstName(b.displayName)) == .orderedAscending
        }
    }

    private func saveCache() {
        DiskCache.save(Cached(scores: monthlyScores, winners: winners,
                              avatars: avatars, masters: Array(masters), clowns: clownScores),
                       as: Self.cacheFile)
    }

    func load() async {
        applyCache()          // instant paint, if we have a snapshot
        loading = true
        async let scoresFetch = TriviaService.monthlyScores(monthStart: MonthFmt.startOfCurrentMonth())
        async let winnersFetch = TriviaService.monthlyWinners()
        async let membersFetch = GroupService.allMembers()
        async let clownsFetch = TriviaService.clownScores()

        let scores = sortScores((try? await scoresFetch) ?? [])   // most points first, then A–Z
        let fetchedWinners = (try? await winnersFetch) ?? []
        let members = (try? await membersFetch) ?? []
        let fetchedClowns = (try? await clownsFetch) ?? []

        // Assign in one pass.
        monthlyScores = scores
        winners = fetchedWinners
        clownScores = fetchedClowns
        avatars = Dictionary(uniqueKeysWithValues: members.compactMap { m in m.avatar.map { (m.id, $0) } })
        masters = Set(members.filter(\.isTriviaMaster).map(\.id))
        loading = false
        saveCache()
    }

    // A grade (or a clowning) changes the current point totals and the clown tally —
    // refresh just those instead of reloading winners + the whole roster.
    func refreshScores() async {
        async let scoresFetch = TriviaService.monthlyScores(monthStart: MonthFmt.startOfCurrentMonth())
        async let clownsFetch = TriviaService.clownScores()
        if let fetched = try? await scoresFetch { monthlyScores = sortScores(fetched) }
        if let clowns = try? await clownsFetch { clownScores = clowns }
        saveCache()
    }

    // Group winners by month (newest first) for the Hall of Fame list.
    var winnersByMonth: [(month: Date, winners: [MonthlyWinner])] {
        Dictionary(grouping: winners, by: { $0.month })
            .map { (month: $0.key,
                    winners: $0.value.sorted {
                        $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
                    }) }
            .sorted { $0.month > $1.month }
    }
}

// Leaderboard shown as a section beneath the daily trivia. Owns no nav bar of
// its own; the parent (TodayView) supplies the model and pull-to-refresh.
struct LeaderboardSection: View {
    let model: LeaderboardModel
    @State private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            StencilTitle("Current Leaderboard", size: 20)
                .frame(maxWidth: .infinity)

            Picker("", selection: $tab) {
                Text("THIS MONTH").tag(0)
                Text("HALL OF FAME").tag(1)
                Text("CLOWNING").tag(2)
            }
            .pickerStyle(.segmented)

            if model.loading && model.monthlyScores.isEmpty && model.winners.isEmpty {
                ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 20)
            } else if tab == 0 {
                monthlyBoard
            } else if tab == 1 {
                hallOfFame
            } else {
                clowningBoard
            }
        }
    }

    // Cherry-red tally, most-clowned first — each with their clown portrait. All-time,
    // never reset by month.
    static let cherryRed = Color(hex: 0xD2042D)

    @ViewBuilder
    private var clowningBoard: some View {
        Text("ALL-TIME CLOWNS")
            .font(Theme.label(13, weight: .bold)).tracking(2).foregroundStyle(.black)
        if model.clownScores.isEmpty {
            emptyNote("No clowns yet. Answer carefully, soldier.")
        } else {
            ForEach(model.clownScores) { c in
                LeaderRow(avatarId: c.avatar, name: c.displayName, count: c.clownCount,
                          showAvatarName: true, memberId: c.memberId,
                          forceClown: true, countColor: Self.cherryRed)
            }
        }
    }

    @ViewBuilder
    private var monthlyBoard: some View {
        Text(MonthFmt.label(currentMonthDate()).uppercased())
            .font(Theme.label(13, weight: .bold)).tracking(2).foregroundStyle(.black)
        if model.monthlyScores.isEmpty {
            emptyNote("No correct answers logged yet this month. Get in the game!")
        } else {
            ForEach(model.monthlyScores) { score in
                LeaderRow(avatarId: model.avatars[score.memberId], name: score.displayName, count: score.correctCount, showAvatarName: true, isTriviaMaster: model.masters.contains(score.memberId), memberId: score.memberId)
            }
        }
    }

    @ViewBuilder
    private var hallOfFame: some View {
        // Current month is still in progress — no champion until it ends.
        championGroup(month: currentMonthDate()) {
            Text("In Progress")
                .font(Theme.label(17, weight: .bold)).foregroundStyle(.black)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 18)
                .background(Theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))
        }
        // Completed months — every tied winner is listed.
        ForEach(model.winnersByMonth, id: \.month) { entry in
            championGroup(month: entry.month) {
                ForEach(entry.winners) { w in
                    LeaderRow(avatarId: model.avatars[w.memberId], name: w.displayName, count: w.correctCount, showAvatarName: true, memberId: w.memberId)
                }
            }
        }
    }

    @ViewBuilder
    private func championGroup<Content: View>(month: Date, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(MonthFmt.label(month)) Champion")
                .font(Theme.label(13, weight: .bold)).tracking(2).foregroundStyle(.black)
            content()
        }
    }

    private func emptyNote(_ t: String) -> some View {
        FieldPanel {
            Text(t).font(Theme.label(14, weight: .regular)).foregroundStyle(.black)
        }
    }
}

struct LeaderRow: View {
    let avatarId: String?
    let name: String
    let count: Int?
    var showAvatarName = false
    var isTriviaMaster = false
    var memberId: UUID? = nil
    var forceClown = false
    var countColor: Color = .black

    var body: some View {
        HStack(spacing: 12) {
            if showAvatarName {
                LabeledAvatar(avatarId: avatarId, size: 40, nameSize: 10, memberId: memberId, forceClown: forceClown)
            } else {
                AvatarBadge(avatar: Avatars.find(avatarId), size: 40, memberId: memberId, forceClown: forceClown)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(Theme.label(17, weight: .bold)).foregroundStyle(.black)
                if isTriviaMaster { RoleTag(text: "TRIVIA") }
            }
            Spacer()
            if let count {
                Text("\(count)").font(Theme.stencil(22)).foregroundStyle(countColor)
                Text("pts").font(Theme.label(12)).foregroundStyle(countColor)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))
    }
}

private func currentMonthDate() -> Date {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = Config.timeZone
    return cal.date(from: cal.dateComponents([.year, .month], from: Date())) ?? Date()
}

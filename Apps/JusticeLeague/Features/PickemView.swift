import SwiftUI
import Supabase
import Combine

// Win/loss/push colors, on-theme (military green for a cover, cherry red for a miss).
private extension Theme {
    static let win  = Theme.accentDeep
    static let loss = Theme.action
}

// First names, with a last initial when two people in the list share a first name
// (Mark Walraven → "Mark W.", Mark Anderson → "Mark A.").
func firstNameLabels(_ people: [(id: UUID, name: String)]) -> [UUID: String] {
    var firstCounts: [String: Int] = [:]
    for p in people {
        let first = p.name.split(separator: " ").first.map(String.init) ?? p.name
        firstCounts[first.lowercased(), default: 0] += 1
    }
    var out: [UUID: String] = [:]
    for p in people {
        let parts = p.name.split(separator: " ").map(String.init)
        let first = parts.first ?? p.name
        if (firstCounts[first.lowercased()] ?? 0) > 1, parts.count > 1, let initial = parts[1].first {
            out[p.id] = "\(first) \(initial)."
        } else {
            out[p.id] = first
        }
    }
    return out
}

@MainActor
@Observable
final class PickemModel {
    var myId: UUID?
    var myName = ""
    var myAvatar: String?

    var matchups: [PickemMatchup] = []
    var picksByMatchup: [UUID: [PickemPickRow]] = [:]
    var myPickSide: [UUID: String] = [:]        // matchup id → "a"/"b"
    var records: [PickemRecord] = []
    var activeMembers: [Member] = []            // roster, to compute who hasn't picked
    var pickedBy: [UUID: Set<UUID>] = [:]       // matchup id → member ids who picked
    var loading = true
    var errorText: String?

    // Instant-paint cache: render the last-loaded board immediately on open, then refresh.
    struct Cached: Codable {
        var matchups: [PickemMatchup]
        var picksByMatchup: [UUID: [PickemPickRow]]
        var myPickSide: [UUID: String]
        var records: [PickemRecord]
        var activeMembers: [Member]
        var pickedBy: [UUID: Set<UUID>]
    }
    private static let cacheFile = "mwr-pickem.json"

    @discardableResult
    func applyCache() -> Bool {
        guard matchups.isEmpty, let c = DiskCache.load(Cached.self, from: Self.cacheFile) else { return false }
        matchups = c.matchups; picksByMatchup = c.picksByMatchup; myPickSide = c.myPickSide
        records = c.records; activeMembers = c.activeMembers; pickedBy = c.pickedBy
        loading = false
        return true
    }

    private func saveCache() {
        DiskCache.save(Cached(matchups: matchups, picksByMatchup: picksByMatchup,
                              myPickSide: myPickSide, records: records,
                              activeMembers: activeMembers, pickedBy: pickedBy), as: Self.cacheFile)
    }

    // Active members who haven't picked this matchup, name-sorted.
    func notPicked(_ matchupId: UUID) -> [Member] {
        let picked = pickedBy[matchupId] ?? []
        return activeMembers.filter { !picked.contains($0.id) }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    // Open pick 'ems I still haven't picked — drives the MWR tab badge. Matches the
    // server's pickem_outstanding_count (open = ungraded and not yet locked).
    var myOutstanding: Int {
        matchups.filter { !$0.isResolved && !$0.isLocked && myPickSide[$0.id] == nil }.count
    }

    // Across every not-yet-final pick 'em, how many each member is missing — most first.
    func missingPickCounts() -> [(member: Member, count: Int)] {
        let relevant = matchups.filter { !$0.isResolved }
        var counts: [UUID: Int] = [:]
        for m in relevant {
            let picked = pickedBy[m.id] ?? []
            for member in activeMembers where !picked.contains(member.id) {
                counts[member.id, default: 0] += 1
            }
        }
        return activeMembers.compactMap { m in (counts[m.id] ?? 0) > 0 ? (m, counts[m.id]!) : nil }
            .sorted { $0.0.displayName.localizedCaseInsensitiveCompare($1.0.displayName) == .orderedAscending }
    }

    func configure(_ m: Member?) {
        myId = m?.id; myName = m?.displayName ?? ""; myAvatar = m?.avatar
    }

    func load() async {
        do {
            let ms = try await PickemService.matchups()
            // Participation drives the "missing picks" lists, which only apply to
            // non-resolved matchups — scope the query to those so recent picks aren't
            // dropped by the row cap.
            let openIds = ms.filter { !$0.isResolved }.map(\.id)
            async let picksReq = PickemService.picks(matchupIds: ms.map(\.id))
            async let recsReq  = PickemService.records()
            async let partReq  = PickemService.participants(matchupIds: openIds)
            async let membersReq = GroupService.allMembers()
            let picks = try await picksReq
            let recs  = try await recsReq

            var grouped: [UUID: [PickemPickRow]] = [:]
            var mine: [UUID: String] = [:]
            for p in picks {
                grouped[p.matchupId, default: []].append(p)
                if p.memberId == myId { mine[p.matchupId] = p.side }
            }
            matchups = ms
            picksByMatchup = grouped
            myPickSide = mine
            records = recs
            if let members = try? await membersReq { activeMembers = members.filter(\.isActive) }
            if let parts = try? await partReq {
                var by: [UUID: Set<UUID>] = [:]
                for p in parts { by[p.matchupId, default: []].insert(p.memberId) }
                pickedBy = by
            }
            errorText = nil
            saveCache()
        } catch {
            errorText = "Couldn't load the board."
        }
        loading = false
    }

    // Optimistic pick: flip my selection instantly, then persist. Tapping the side
    // I already picked clears it.
    func setPick(_ m: PickemMatchup, side: String) async {
        guard let myId, !m.isLocked else { return }
        let current = myPickSide[m.id]
        if current == side {
            myPickSide[m.id] = nil
            picksByMatchup[m.id]?.removeAll { $0.memberId == myId }
            pickedBy[m.id]?.remove(myId)
            do { try await PickemService.removePick(matchupId: m.id, memberId: myId) }
            catch { await load() }
        } else {
            myPickSide[m.id] = side
            var rows = picksByMatchup[m.id]?.filter { $0.memberId != myId } ?? []
            rows.append(PickemPickRow(matchupId: m.id, memberId: myId, side: side,
                                      member: .init(displayName: myName, avatar: myAvatar)))
            picksByMatchup[m.id] = rows
            pickedBy[m.id, default: []].insert(myId)
            do { try await PickemService.pick(matchupId: m.id, memberId: myId, side: side) }
            catch { await load() }
        }
    }

    func delete(_ m: PickemMatchup) async {
        do { try await PickemService.deleteMatchup(id: m.id); await load() }
        catch { errorText = "Couldn't delete that matchup." }
    }

    // Realtime: a new matchup or a posted result reloads the board for everyone.
    // The postgresChange binding must be registered *before* subscribe() or the
    // join won't include it and no events arrive.
    func watchInserts() async {
        let channel = SupabaseManager.client.channel("pickem:insert")
        let stream = channel.postgresChange(InsertAction.self, schema: "public", table: "pickem_matchups")
        try? await channel.subscribeWithError()
        for await _ in stream { await load() }
    }

    func watchUpdates() async {
        let channel = SupabaseManager.client.channel("pickem:update")
        let stream = channel.postgresChange(UpdateAction.self, schema: "public", table: "pickem_matchups")
        try? await channel.subscribeWithError()
        for await _ in stream { await load() }
    }
}

// MARK: - Section (embedded in the Sportsbook's Pick 'em tab)

struct PickemSection: View {
    @Environment(AppState.self) private var app
    @State private var model = PickemModel()
    @State private var showCreate = false
    @State private var resolveTarget: PickemMatchup?
    @State private var editTarget: PickemMatchup?
    @State private var confirmNotify = false
    @State private var justNotified = false
    @State private var showUnpicked = false
    // Ticks so cards re-evaluate their lock state as wall-clock passes lock time.
    @State private var now = Date()
    private let clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    private var isBookie: Bool { app.currentMember?.isBookie == true }

    // Every not-yet-final pick 'em, all together — open ones first (soonest lock),
    // then locked ones. Each card carries its own date.
    private var bets: [PickemMatchup] {
        model.matchups.filter { !$0.isResolved }.sorted { a, b in
            if a.isLocked != b.isLocked { return !a.isLocked }
            return a.lockAt < b.lockAt
        }
    }
    // Results panel: finals for everyone; the Bookie also grades locked (not-yet-graded)
    // matchups here. Most recent first.
    private var results: [PickemMatchup] {
        model.matchups.filter { $0.isResolved || (isBookie && $0.isLocked) }
            .sorted { $0.lockAt > $1.lockAt }
    }
    // Progress across the current slate: how many of the live pick 'ems I've picked.
    private var totalCount: Int { bets.count }
    private var pickedCount: Int { bets.filter { model.myPickSide[$0.id] != nil }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isBookie {
                HStack {
                    Button { showCreate = true } label: {
                        Label("NEW PICK 'EM", systemImage: "plus.circle.fill")
                            .font(Theme.label(13, weight: .bold)).foregroundStyle(Theme.accent)
                    }
                    Spacer()
                    Button { confirmNotify = true } label: {
                        Label(justNotified ? "SENT" : "MISSING PICKS",
                              systemImage: justNotified ? "checkmark.circle.fill" : "bell.fill")
                            .font(Theme.label(13, weight: .bold))
                            .foregroundStyle(justNotified ? Avatars.badgeGreen : Theme.action)
                    }
                    .disabled(justNotified)
                }
            }

            if model.loading {
                ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 30)
            } else {
                // All open/locked pick 'ems together in one swipeable carousel.
                HStack {
                    Text("PICK 'EMS").font(Theme.label(12, weight: .bold)).tracking(1.5)
                        .foregroundStyle(Theme.textDim)
                    Spacer()
                    if totalCount > 0 {
                        Button { showUnpicked = true } label: {
                            Text("\(pickedCount)/\(totalCount) PICKED")
                                .font(Theme.label(11, weight: .bold)).tracking(0.5)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(pickedCount < totalCount ? Theme.action : Avatars.badgeGreen)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
                if bets.isEmpty {
                    emptyNote("No pick 'ems on the board right now.")
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        MatchupCarousel(model: model, matchups: bets,
                                        showGrade: false, showDelete: isBookie, showEdit: isBookie,
                                        onResolve: { resolveTarget = $0 }, onEdit: { editTarget = $0 })
                        missingSummary
                    }
                }

                // Grade / View Results — finals (and the Bookie's grading), with the lock.
                if !results.isEmpty {
                    PickemResultsPanel(model: model, matchups: results, isBookie: isBookie,
                                       startsLocked: true,
                                       onResolve: { resolveTarget = $0 }, onEdit: { editTarget = $0 })
                        .padding(.top, 4)
                }

                if let e = model.errorText {
                    Text(e).font(Theme.label(13)).foregroundStyle(Theme.action)
                }

                Divider().overlay(Theme.line).padding(.vertical, 4)
                PickemLeaderboardSection(model: model, isBookie: isBookie)
            }
        }
        .onReceive(clock) { now = $0 }
        // Keep the MWR tab badge in sync as picks are made (and once the board loads).
        .onChange(of: model.myOutstanding) { _, n in app.pickemTodo = n }
        .task {
            model.configure(app.currentMember)
            model.applyCache()          // instant paint from the last snapshot
            await model.load()
            app.pickemTodo = model.myOutstanding
        }
        .task { await model.watchInserts() }
        .task { await model.watchUpdates() }
        .screenSheet(isPresented: $showCreate) {
            CreateMatchupView(model: model).flyUpSheet()
        }
        .screenSheet(item: $editTarget) { m in
            CreateMatchupView(model: model, editing: m).flyUpSheet()
        }
        .screenSheet(item: $resolveTarget) { m in
            ResolveMatchupView(model: model, matchup: m).flyUpSheet()
        }
        .screenSheet(isPresented: $showUnpicked) {
            UnpickedGamesSheet(model: model, matchups: bets).flyUpSheet()
        }
        .confirmationDialog("Notify those who are missing picks?", isPresented: $confirmNotify, titleVisibility: .visible) {
            Button("Send Push") {
                Task {
                    try? await PickemService.notifyGroup()
                    justNotified = true
                    try? await Task.sleep(for: .seconds(3))
                    justNotified = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sends a push notification to everyone missing a pick: “Get your picks in.”")
        }
    }

    // Roll-up of who's behind across every open/locked pick 'em, e.g.
    // "Missing Picks: Ryan (4), Mark W. (2)". Hidden when everyone's caught up.
    @ViewBuilder private var missingSummary: some View {
        let items = model.missingPickCounts()
        if !items.isEmpty {
            let labels = firstNameLabels(items.map { ($0.member.id, $0.member.displayName) })
            let text = items.map { "\(labels[$0.member.id] ?? $0.member.displayName) (\($0.count))" }
                .joined(separator: ", ")
            (Text("Missing Picks: ").font(Theme.label(12, weight: .bold)).foregroundColor(Theme.action)
                + Text(text).font(Theme.label(12, weight: .medium)).foregroundColor(.black))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(Theme.label(12, weight: .bold)).tracking(1.5)
            .foregroundStyle(Theme.textDim).padding(.top, 4)
    }

    private func emptyNote(_ text: String) -> some View {
        FieldPanel {
            Text(text).font(Theme.label(14, weight: .regular)).foregroundStyle(.black)
        }
    }
}

// MARK: - Matchup card

struct MatchupCard: View {
    let model: PickemModel
    let matchup: PickemMatchup
    var showGrade: Bool = false    // Bookie may enter/edit the final score (unlocked grade mode)
    var showDelete: Bool = false   // Bookie may remove the matchup
    var showEdit: Bool = false     // Bookie may fix an open matchup's details
    let onResolve: () -> Void
    var onEdit: () -> Void = {}

    @State private var showMissing = false

    private var m: PickemMatchup { matchup }
    private var myPick: String? { model.myPickSide[m.id] }

    var body: some View {
        FieldPanel(background: cardBackground) {
            VStack(alignment: .leading, spacing: 12) {
                header
                if let note = m.note, !note.isEmpty {
                    Text(note).font(Theme.label(13, weight: .regular)).foregroundStyle(Theme.textDim)
                }
                sideRow(isA: true)
                sideRow(isA: false)
                if showGrade {
                    // Results panel: pill row, then bookie bar (Edit left / grade right), status below.
                    if !m.isResolved { pickedPill }
                    bookieBar
                    HStack { Spacer(); statusView }
                } else {
                    // Open pick 'em card: picked pill + Edit on the left, lock time on the right.
                    HStack(spacing: 12) {
                        pickedPill
                        if showEdit {
                            Button { onEdit() } label: {
                                Text("Edit").font(Theme.label(13, weight: .bold))
                            }.foregroundStyle(Theme.accent)
                        }
                        Spacer(minLength: 8)
                        statusView
                    }
                }
            }
        }
        .screenSheet(isPresented: $showMissing) {
            MissingPicksSheet(model: model, matchup: m).flyUpSheet()
        }
    }

    // Once resolved, tint the whole card by the member's own result: green if their
    // pick covered, red if it missed. Neutral for a push or no pick.
    private var cardBackground: Color {
        guard m.isResolved, let mine = myPick, m.result != "push" else { return Theme.surface }
        return mine == m.result ? Avatars.badgeGreen.opacity(0.18) : Theme.action.opacity(0.14)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(m.sport.tag)
                .font(Theme.label(11, weight: .bold)).tracking(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Theme.accent).clipShape(Capsule())
            if m.neutralSite {
                Text("NEUTRAL SITE")
                    .font(Theme.label(10, weight: .bold)).tracking(0.5)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Theme.accentDeep).clipShape(Capsule())
            }
            Text(dateLabel)
                .font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
            Spacer()
            if showDelete {
                Button(role: .destructive) {
                    Task { await model.delete(m) }
                } label: {
                    Image(systemName: "trash").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.action)
                }
            }
        }
    }

    @ViewBuilder private var statusView: some View {
        if m.isResolved {
            Text("FINAL").font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
        } else if m.isLocked {
            Text("Locked").font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
        } else {
            Text("Locks \(dateLabel) at \(lockTime)")
                .font(Theme.label(12, weight: .bold)).foregroundStyle(Theme.action)
        }
    }

    // The matchup's date, shown in the header so every card is self-explanatory.
    private var dateLabel: String {
        let f = DateFormatter()
        f.timeZone = Config.timeZone
        f.dateFormat = "EEE, MMM d"
        return f.string(from: m.lockAt)
    }
    private var lockTime: String {
        let f = DateFormatter()
        f.timeZone = Config.timeZone
        f.dateFormat = "h:mm a"
        return f.string(from: m.lockAt)
    }

    // One side of the matchup: name + line, tappable to pick while open.
    private func sideRow(isA: Bool) -> some View {
        let sideKey = isA ? "a" : "b"
        let name = isA ? m.sideA : m.sideB
        let mine = myPick == sideKey
        let covered = m.result == sideKey
        let pushed = m.result == "push"
        let lost = m.isResolved && !covered && !pushed
        // Once a result is posted, color by outcome (green cover / red miss) like a
        // graded trivia answer; before that, cyan marks the member's own pick.
        let bg: Color = covered ? Avatars.badgeGreen.opacity(0.22)
                      : lost ? Theme.action.opacity(0.18)
                      : (mine && !m.isResolved ? Theme.accent.opacity(0.12) : Theme.surfaceHi)
        let stroke: Color = covered ? Avatars.badgeGreen
                          : lost ? Theme.action
                          : (mine && !m.isResolved ? Theme.accent : Theme.line)
        let emphasized = covered || lost || (mine && !m.isResolved)
        // The radio marks the outcome once resolved: green for the covering side,
        // red for the losing side; cyan for the member's own pick beforehand.
        let radioColor: Color = m.isResolved
            ? (covered ? Avatars.badgeGreen : (lost ? Theme.action : (mine ? Theme.textDim : Theme.line)))
            : (mine ? Theme.accent : Theme.line)

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                Task { await model.setPick(m, side: sideKey) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: mine ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(radioColor)
                        .font(.system(size: 18))
                    Text(name)
                        .font(Theme.label(16, weight: .bold))
                        .foregroundStyle(.black)
                    if m.isResolved, let s = isA ? m.scoreA : m.scoreB {
                        Text("\(s)").font(Theme.label(16, weight: .heavy)).foregroundStyle(.black)
                    }
                    Spacer()
                    Text(m.line(sideA: isA))
                        .font(Theme.label(14, weight: .bold))
                        .foregroundStyle(Theme.textDim)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(bg)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(stroke, lineWidth: emphasized ? 2 : 1))
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!m.isLocked)   // block picks once locked without greying the card

            // Who picked this side (visible once locked). Once resolved, prefix with
            // Correct:/Wrong: so it's clear who nailed it.
            if m.isLocked, let pickers = pickers(for: sideKey), !pickers.isEmpty {
                if m.isResolved {
                    let tag: (String, Color) = covered ? ("Correct:", Avatars.badgeGreen)
                                             : lost ? ("Wrong:", Theme.action)
                                             : ("Push:", Theme.textDim)
                    pickerNames(pickers, prefix: tag)
                } else {
                    pickerNames(pickers)
                }
            }
        }
    }

    private func pickers(for side: String) -> [PickemPickRow]? {
        model.picksByMatchup[m.id]?.filter { $0.side == side }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func pickerNames(_ rows: [PickemPickRow], prefix: (String, Color)? = nil) -> some View {
        let labels = pickerLabels
        let names = rows.map { labels[$0.memberId] ?? $0.name }.joined(separator: ", ")
        let namesText = Text(names).font(Theme.label(12, weight: .medium)).foregroundColor(.black)
        let line: Text = prefix.map { label, color in
            Text("\(label) ").font(Theme.label(12, weight: .bold)).foregroundColor(color) + namesText
        } ?? namesText
        return line
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // First name only; if two pickers in this matchup share a first name, add the
    // last initial to tell them apart (Mark Walraven → "Mark W.", Mark Anderson → "Mark A.").
    private var pickerLabels: [UUID: String] {
        let all = model.picksByMatchup[m.id] ?? []
        var firstCounts: [String: Int] = [:]
        for r in all {
            let first = r.name.split(separator: " ").first.map(String.init) ?? r.name
            firstCounts[first.lowercased(), default: 0] += 1
        }
        var out: [UUID: String] = [:]
        for r in all {
            let parts = r.name.split(separator: " ").map(String.init)
            let first = parts.first ?? r.name
            if (firstCounts[first.lowercased()] ?? 0) > 1, parts.count > 1, let initial = parts[1].first {
                out[r.memberId] = "\(first) \(initial)."
            } else {
                out[r.memberId] = first
            }
        }
        return out
    }

    // How many active members have picked this matchup, styled like the top "picked"
    // pill (green when everyone's in, red otherwise). Tap to see who's still missing.
    @ViewBuilder private var pickedPill: some View {
        let total = model.activeMembers.count
        if total > 0 {
            let picked = total - model.notPicked(m.id).count
            Button { showMissing = true } label: {
                Text("\(picked)/\(total) PICKED")
                    .font(Theme.label(11, weight: .bold)).tracking(0.5)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(picked < total ? Theme.action : Avatars.badgeGreen)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
    }

    private var bookieBar: some View {
        HStack(spacing: 14) {
            if showEdit {
                Button { onEdit() } label: {
                    Text("Edit").font(Theme.label(13, weight: .bold))
                }.foregroundStyle(Theme.accent)
            }
            Spacer()
            if showGrade {
                Button { onResolve() } label: {
                    Text(m.isResolved ? "Edit Score" : "Enter Final").font(Theme.label(13, weight: .bold))
                }.foregroundStyle(Theme.accent)
            }
        }
        .padding(.top, 2)
    }
}

// MARK: - Missing picks modal

// Lists everyone who still hasn't picked a matchup — opened from a card's
// "Missing Picks (N)" button.
struct MissingPicksSheet: View {
    let model: PickemModel
    let matchup: PickemMatchup

    var body: some View {
        let missing = model.notPicked(matchup.id)
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 12) {
                        Text("\(matchup.sideA) @ \(matchup.sideB)")
                            .font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.textDim)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if missing.isEmpty {
                            Text("Everyone's picked this one.")
                                .font(Theme.label(15)).foregroundStyle(.black)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            ForEach(missing, id: \.id) { member in
                                HStack(spacing: 12) {
                                    AvatarBadge(avatar: Avatars.find(member.avatar), size: 40, memberId: member.id)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(member.displayName)
                                            .font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                                        if let joe = Avatars.find(member.avatar) {
                                            Text(joe.name).font(Theme.label(12)).foregroundStyle(Theme.textDim)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Theme.surface)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
                            }
                        }
                    }
                    .padding(20)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle("Missing Picks", size: 20) }
            }
        }
    }
}

// MARK: - Still-to-pick modal

// Lists the pick 'ems the current member hasn't picked yet — opened from the top
// "{picked}/{total} PICKED" pill. Swipe down to close.
struct UnpickedGamesSheet: View {
    let model: PickemModel
    let matchups: [PickemMatchup]

    private var unpicked: [PickemMatchup] {
        matchups.filter { model.myPickSide[$0.id] == nil }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 12) {
                        if unpicked.isEmpty {
                            Text("You're all caught up. Every pick is in.")
                                .font(Theme.label(15)).foregroundStyle(.black)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            ForEach(unpicked, id: \.id) { m in
                                gameRow(m)
                            }
                        }
                    }
                    .padding(20)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle("Missing Picks", size: 20) }
            }
        }
    }

    private func gameRow(_ m: PickemMatchup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(m.sport.tag)
                    .font(Theme.label(11, weight: .bold)).tracking(1)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Theme.accent).clipShape(Capsule())
                Text(dateLabel(m)).font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
                Spacer()
            }
            Text("\(m.sideA)  @  \(m.sideB)")
                .font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
            Text(m.isLocked ? "Locked" : "Locks \(dateLabel(m)) at \(lockTime(m))")
                .font(Theme.label(12, weight: .bold))
                .foregroundStyle(m.isLocked ? Theme.textDim : Theme.action)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func dateLabel(_ m: PickemMatchup) -> String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "EEE, MMM d"
        return f.string(from: m.lockAt)
    }
    private func lockTime(_ m: PickemMatchup) -> String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "h:mm a"
        return f.string(from: m.lockAt)
    }
}

// MARK: - Matchup carousel

// Reports each card's natural height by id, so the carousel can size its viewport to
// the current card (tight) rather than forcing every card to the tallest.
private struct CardHeightKey: PreferenceKey {
    static var defaultValue: [UUID: CGFloat] { [:] }
    static func reduce(value: inout [UUID: CGFloat], nextValue: () -> [UUID: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

// Pages through matchups one card at a time with left/right arrows. The left arrow
// is hidden at the first card and the right arrow at the last.
struct MatchupCarousel: View {
    let model: PickemModel
    let matchups: [PickemMatchup]
    var showGrade: Bool = false
    var showDelete: Bool = false
    var showEdit: Bool = false
    let onResolve: (PickemMatchup) -> Void
    var onEdit: (PickemMatchup) -> Void = { _ in }
    @State private var currentId: UUID?
    // Each card's natural height by id; the viewport tracks the current card so short
    // cards stay tight while a taller one (e.g. a locked card listing every picker) is
    // still shown in full when swiped to.
    @State private var heights: [UUID: CGFloat] = [:]

    // Index of the card currently in view (from the scroll position), so swipe and
    // the arrows stay in sync.
    private var index: Int { matchups.firstIndex { $0.id == (currentId ?? matchups.first?.id) } ?? 0 }
    private var currentHeight: CGFloat? { (currentId ?? matchups.first?.id).flatMap { heights[$0] } }

    var body: some View {
        if !matchups.isEmpty {
            VStack(spacing: 10) {
                // Paging scroll: swipe between cards. Eager HStack so every card is
                // measured up front (so the viewport height is known before the swipe).
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(matchups) { m in
                            MatchupCard(model: model, matchup: m,
                                        showGrade: showGrade, showDelete: showDelete, showEdit: showEdit,
                                        onResolve: { onResolve(m) }, onEdit: { onEdit(m) })
                                // Hold the card to its natural height so it doesn't stretch to
                                // fill the ScrollView's (initially unbounded) proposed height,
                                // which otherwise makes the measured height — and the viewport — huge.
                                .fixedSize(horizontal: false, vertical: true)
                                .containerRelativeFrame(.horizontal)
                                // Measure AFTER the width is set, so wrapped rows count.
                                .background(GeometryReader { g in
                                    Color.clear.preference(key: CardHeightKey.self, value: [m.id: g.size.height])
                                })
                                .id(m.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .frame(height: currentHeight, alignment: .top)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
                .scrollPosition(id: $currentId)
                .onPreferenceChange(CardHeightKey.self) { heights = $0 }
                #if DEBUG
                .task {
                    if let s = ProcessInfo.processInfo.environment["START_CARD"],
                       let i = Int(s), i >= 0, i < matchups.count {
                        try? await Task.sleep(for: .milliseconds(500))
                        currentId = matchups[i].id
                    }
                }
                #endif

                // Arrows drive the same scroll position; the count reflects it.
                if matchups.count > 1 {
                    HStack {
                        arrow("chevron.left", enabled: index > 0) {
                            withAnimation { currentId = matchups[index - 1].id }
                        }
                        Spacer()
                        Text("\(index + 1) / \(matchups.count)")
                            .font(Theme.label(13, weight: .bold)).foregroundStyle(Theme.textDim)
                        Spacer()
                        arrow("chevron.right", enabled: index < matchups.count - 1) {
                            withAnimation { currentId = matchups[index + 1].id }
                        }
                    }
                }
            }
        }
    }

    private func arrow(_ name: String, enabled: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(systemName: name)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Theme.accent)
                .padding(8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0)     // invisible at the ends
        .disabled(!enabled)
    }
}

// MARK: - Results panel (mirrors Intel's Grade/View Responses)

// A collapsible, lockable panel for a day's locked matchups. The Bookie unlocks to
// GRADE RESULTS (enter final scores); locked — and every member — sees VIEW RESULTS
// (read-only outcomes). Same lock/collapse behavior as the trivia GradingPanel.
struct PickemResultsPanel: View {
    let model: PickemModel
    let matchups: [PickemMatchup]
    let isBookie: Bool
    let onResolve: (PickemMatchup) -> Void
    let onEdit: (PickemMatchup) -> Void
    @State private var expanded: Bool
    @State private var locked: Bool

    init(model: PickemModel, matchups: [PickemMatchup], isBookie: Bool,
         startsLocked: Bool, onResolve: @escaping (PickemMatchup) -> Void,
         onEdit: @escaping (PickemMatchup) -> Void = { _ in }) {
        self.model = model
        self.matchups = matchups
        self.isBookie = isBookie
        self.onResolve = onResolve
        self.onEdit = onEdit
        _locked = State(initialValue: startsLocked)
        _expanded = State(initialValue: !startsLocked)
    }

    // Bookie grades only when the panel is unlocked; everyone else always views.
    private var grading: Bool { isBookie && !locked }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Title absolutely centered; lock (left) + collapse (right) overlaid on
            // the edges so the title stays centered whether or not the lock shows.
            ZStack {
                StencilTitle(grading ? "GRADE RESULTS" : "VIEW RESULTS", size: 20)
                    .frame(maxWidth: .infinity)
                HStack(spacing: 8) {
                    if isBookie {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                locked.toggle()
                                if !locked { expanded = true }   // unlocking opens grading
                            }
                        } label: {
                            Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                                .font(.system(size: 18, weight: .bold)).foregroundStyle(.black)
                                .padding(6).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(locked ? "Unlock grading" : "Lock grading")
                    }
                    Spacer()
                    Button { withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() } } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 14, weight: .bold)).foregroundStyle(.black)
                            .padding(6).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "Collapse results" : "Expand results")
                }
            }

            if expanded {
                if matchups.isEmpty {
                    Text("Nothing to grade yet.").font(Theme.label(14)).foregroundStyle(.black)
                } else {
                    MatchupCarousel(model: model, matchups: matchups,
                                    showGrade: grading, showDelete: grading, showEdit: grading,
                                    onResolve: { onResolve($0) }, onEdit: { onEdit($0) })
                }
            }
        }
    }
}

// MARK: - Bookie: create matchup

struct CreateMatchupView: View {
    let model: PickemModel
    var editing: PickemMatchup? = nil   // when set, edit that matchup instead of creating
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var didLoad = false

    // Side A is the away team (listed first); side B is home.
    enum Fav: String, CaseIterable { case away = "Away Favored", home = "Home Favored", pk = "Pick 'Em" }

    @State private var sport: Sport = .ncaaf
    @State private var sideA = ""
    @State private var sideB = ""
    @State private var fav: Fav = .home
    @State private var points = ""
    @State private var neutral = false
    @State private var lockAt = Date().addingTimeInterval(3600)
    @State private var working = false
    @State private var errorText: String?
    // Form flow: keyboard focus and the open inline picker.
    enum Field: Hashable { case sideA, sideB, points }
    @FocusState private var focus: Field?
    @State private var openPicker: String?
    private var fieldOrder: [Field] { fav == .pk ? [.sideA, .sideB] : [.sideA, .sideB, .points] }

    private var validPoints: Double? {
        if fav == .pk { return 0 }
        guard let v = Double(points), v > 0 else { return nil }
        return v
    }
    private var canSubmit: Bool {
        !sideA.trimmed.isEmpty && !sideB.trimmed.isEmpty && validPoints != nil
    }

    // The game date edits the date part of lockAt; the lock picker edits the time —
    // together they set when picks close on game day.
    private var gameDate: Binding<Date> {
        Binding(
            get: { lockAt },
            set: { newDate in
                let cal = CalFmt.central
                let t = cal.dateComponents([.hour, .minute], from: lockAt)
                var comps = cal.dateComponents([.year, .month, .day], from: newDate)
                comps.hour = t.hour; comps.minute = t.minute
                if let combined = cal.date(from: comps) { lockAt = combined }
            }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 14) {
                                FormDateRow(title: "Game Date", date: gameDate, from: Date(), id: "game", open: $openPicker)
                                FormTimeRow(title: "Locks At", time: $lockAt, id: "lock", open: $openPicker)
                                fieldLabel("SPORT")
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 8) {
                                        ForEach(Sport.allCases) { s in
                                            Button { sport = s; FormHaptics.pick() } label: {
                                                Text(s.label)
                                                    .font(Theme.label(13, weight: .bold)).tracking(0.5)
                                                    .foregroundStyle(sport == s ? .white : Theme.textDim)
                                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                                    .background(sport == s ? Theme.accent : Theme.surfaceHi)
                                                    .clipShape(Capsule())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }

                                fieldLabel(neutral ? "FIRST TEAM" : "AWAY TEAM")
                                inputField($sideA)
                                    .textInputAutocapitalization(.words)
                                    .formField(Field.sideA, focus: $focus, order: fieldOrder)
                                fieldLabel(neutral ? "SECOND TEAM" : "HOME TEAM")
                                inputField($sideB)
                                    .textInputAutocapitalization(.words)
                                    .formField(Field.sideB, focus: $focus, order: fieldOrder)

                                Toggle("Neutral Site", isOn: $neutral).tint(Theme.accent)
                                    .font(Theme.label(15)).foregroundStyle(Theme.textPrimary)
                                Text("No home team (bowl game, March Madness, MCWS, etc.).")
                                    .font(Theme.label(11)).foregroundStyle(Theme.textDim)

                                fieldLabel("SPREAD")
                                Picker("Favorite", selection: $fav) {
                                    ForEach(Fav.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                }.pickerStyle(.segmented)
                                .onChange(of: fav) { _, f in
                                    if f != .pk && points.isEmpty {
                                        Task { try? await Task.sleep(for: .milliseconds(120)); focus = .points }
                                    }
                                }
                                if fav != .pk {
                                    inputField($points, keyboard: .decimalPad)
                                        .formField(Field.points, focus: $focus, order: fieldOrder)
                                        .onChange(of: points) { _, v in
                                            points = v.filter { "0123456789.".contains($0) }
                                        }
                                    Text("Points the favorite gives (e.g. 3.5).")
                                        .font(Theme.label(11)).foregroundStyle(Theme.textDim)
                                }
                            }
                        }
                        if let e = errorText {
                            Text(e).font(Theme.label(13)).foregroundStyle(Theme.action)
                        }
                        Button {
                            submit()
                        } label: {
                            if working { ProgressView().tint(.black) } else { Text(editing == nil ? "POST PICK 'EM" : "SAVE CHANGES") }
                        }
                        .buttonStyle(ActionButtonStyle())
                        .disabled(working || !canSubmit)
                        .opacity(canSubmit ? 1 : 0.5)
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
                .formRevealsPickers(openPicker, proxy: proxy)
                .formClosesPickerOnFocus(focus, open: $openPicker)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Non-breaking space keeps "Pick 'em" as one word so the stencil
                // renders a single star: NEW ★ PICK 'EM.
                ToolbarItem(placement: .principal) {
                    StencilTitle(editing == nil ? "New Pick\u{00A0}'em" : "Edit Pick\u{00A0}'em", size: 20)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundStyle(.black)
                    }
                    .accessibilityLabel("Cancel")
                }
            }
            .formKeyboardBar($focus, order: fieldOrder)
            .dismissKeyboardOnTap()
            .onAppear(perform: prefill)
        }
    }

    // Populate the form from the matchup being edited (once).
    private func prefill() {
        guard let m = editing, !didLoad else { return }
        didLoad = true
        sport = m.sport
        sideA = m.sideA; sideB = m.sideB
        neutral = m.neutralSite
        lockAt = m.lockAt
        if m.spreadA == 0 { fav = .pk; points = "" }
        else if m.spreadA < 0 { fav = .away; points = trimPoints(-m.spreadA) }
        else { fav = .home; points = trimPoints(m.spreadA) }
    }

    private func trimPoints(_ v: Double) -> String {
        v.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(v)) : String(v)
    }

    private func submit() {
        guard let pts = validPoints, let me = app.currentMember?.id else { return }
        // Side A is away, so its line is negative when the away team is favored.
        let spreadA: Double = fav == .away ? -pts : (fav == .home ? pts : 0)
        working = true
        Task {
            do {
                if let m = editing {
                    try await PickemService.updateMatchup(
                        id: m.id, sport: sport, sideA: sideA.trimmed, sideB: sideB.trimmed,
                        spreadA: spreadA, neutralSite: neutral, lockAt: lockAt)
                } else {
                    try await PickemService.createMatchup(
                        sport: sport, sideA: sideA.trimmed, sideB: sideB.trimmed,
                        spreadA: spreadA, neutralSite: neutral, note: nil, lockAt: lockAt, by: me)
                }
                await model.load()
                dismiss()
            } catch {
                errorText = "Couldn't save. Try again."
            }
            working = false
        }
    }
}

// MARK: - Bookie: resolve

struct ResolveMatchupView: View {
    let model: PickemModel
    let matchup: PickemMatchup
    @Environment(\.dismiss) private var dismiss

    @State private var scoreA = ""
    @State private var scoreB = ""
    @State private var working = false
    @State private var errorText: String?
    enum Field: Hashable { case a, b }
    @FocusState private var focus: Field?
    private let fieldOrder: [Field] = [.a, .b]

    private var canSubmit: Bool { Int(scoreA) != nil && Int(scoreB) != nil }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 14) {
                                HStack(spacing: 8) {
                                    Text("\(matchup.sideA) @ \(matchup.sideB)")
                                        .font(Theme.label(15, weight: .bold)).foregroundStyle(.black)
                                    if matchup.neutralSite {
                                        Text("NEUTRAL SITE")
                                            .font(Theme.label(10, weight: .bold)).tracking(0.5)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 8).padding(.vertical, 3)
                                            .background(Theme.accentDeep).clipShape(Capsule())
                                    }
                                    Spacer(minLength: 0)
                                }
                                if matchup.spreadA != 0 {
                                    Text("Spread: \(matchup.sideA) \(matchup.line(sideA: true))")
                                        .font(Theme.label(12)).foregroundStyle(Theme.textDim)
                                }
                                fieldLabel(matchup.sideA.uppercased())
                                inputField($scoreA, keyboard: .numberPad)
                                    .formField(Field.a, focus: $focus, order: fieldOrder)
                                fieldLabel(matchup.sideB.uppercased())
                                inputField($scoreB, keyboard: .numberPad)
                                    .formField(Field.b, focus: $focus, order: fieldOrder)
                                if let a = Int(scoreA), let b = Int(scoreB) {
                                    Text(preview(a: a, b: b))
                                        .font(Theme.label(13, weight: .bold)).foregroundStyle(Theme.win)
                                }
                            }
                        }
                        if let e = errorText {
                            Text(e).font(Theme.label(13)).foregroundStyle(Theme.action)
                        }
                        Button {
                            submit()
                        } label: {
                            if working { ProgressView().tint(.black) } else { Text("POST RESULT") }
                        }
                        .buttonStyle(ActionButtonStyle())
                        .disabled(working || !canSubmit)
                        .opacity(canSubmit ? 1 : 0.5)

                        if matchup.isResolved {
                            Button("REOPEN MATCHUP") {
                                working = true
                                Task {
                                    try? await PickemService.reopen(matchupId: matchup.id)
                                    await model.load(); working = false; dismiss()
                                }
                            }
                            .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                            .disabled(working)
                        }
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle("Final Score", size: 20) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundStyle(.black)
                    }
                    .accessibilityLabel("Cancel")
                }
            }
            .formKeyboardBar($focus, order: fieldOrder)
            .dismissKeyboardOnTap()
            .onAppear {
                if let a = matchup.scoreA { scoreA = "\(a)" }
                if let b = matchup.scoreB { scoreB = "\(b)" }
            }
            .task {   // Unscored games open with the keyboard on the first score.
                guard matchup.scoreA == nil else { return }
                try? await Task.sleep(for: .milliseconds(450))
                focus = .a
            }
        }
    }

    // Live preview of who covers, mirroring the server's grading.
    private func preview(a: Int, b: Int) -> String {
        let adj = Double(a - b) + matchup.spreadA
        // A straight pick 'em (no spread) is won, not covered.
        let verb = matchup.spreadA == 0 ? "Wins" : "Covers"
        if adj > 0 { return "\(matchup.sideA) \(verb)" }
        if adj < 0 { return "\(matchup.sideB) \(verb)" }
        return "Push"
    }

    private func submit() {
        guard let a = Int(scoreA), let b = Int(scoreB) else { return }
        working = true
        Task {
            do {
                try await PickemService.resolve(matchupId: matchup.id, scoreA: a, scoreB: b)
                await model.load()
                dismiss()
            } catch {
                errorText = "Couldn't post the score. Try again."
            }
            working = false
        }
    }
}

// MARK: - Current Leaderboard (all-time, filterable by sport) — flows inline at
// the bottom of the Sportsbook, mirroring Intel's leaderboard.

struct PickemStanding {
    let memberId: UUID
    let name: String
    let avatar: String?
    var wins: Int
    var losses: Int
    var pushes: Int
    var pct: Double {
        let decided = wins + losses
        return decided == 0 ? 0 : Double(wins) / Double(decided)
    }
}

struct PickemLeaderboardSection: View {
    let model: PickemModel
    let isBookie: Bool
    @State private var filter: Sport?      // nil = All
    @State private var confirmReset = false
    @State private var resetting = false

    private var records: [PickemRecord] { model.records }

    // Aggregate to one row per member for the current filter, ranked by record
    // (most wins first, then fewest losses, then first name A–Z on an identical record).
    private var rows: [PickemStanding] {
        let scoped = filter == nil ? records : records.filter { $0.sport == filter }
        var by: [UUID: PickemStanding] = [:]
        for r in scoped {
            var s = by[r.memberId] ?? PickemStanding(memberId: r.memberId, name: r.displayName, avatar: r.avatar, wins: 0, losses: 0, pushes: 0)
            s.wins += r.wins; s.losses += r.losses; s.pushes += r.pushes
            by[r.memberId] = s
        }
        func firstName(_ n: String) -> String { n.split(separator: " ").first.map(String.init) ?? n }
        return by.values.sorted {
            if $0.wins != $1.wins { return $0.wins > $1.wins }
            if $0.losses != $1.losses { return $0.losses < $1.losses }
            return firstName($0.name).localizedCaseInsensitiveCompare(firstName($1.name)) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            StencilTitle("Current Leaderboard", size: 20).frame(maxWidth: .infinity)
            sportFilter
            if rows.isEmpty {
                FieldPanel {
                    Text("No graded pick 'ems yet\(filter == nil ? "" : " for \(filter!.label)").")
                        .font(Theme.label(14, weight: .regular)).foregroundStyle(.black)
                }
            } else {
                ForEach(rows, id: \.memberId) { s in
                    StandingRow(standing: s)
                }
            }

            // Bookie can wipe a single league's records back to 0-0.
            if isBookie, let sport = filter, !rows.isEmpty {
                Button {
                    confirmReset = true
                } label: {
                    if resetting { ProgressView().tint(.black) } else { Text("RESET \(sport.tag)") }
                }
                .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                .disabled(resetting)
                .padding(.top, 4)
                .confirmationDialog("Reset the \(sport.label) leaderboard?",
                                    isPresented: $confirmReset, titleVisibility: .visible) {
                    Button("Reset \(sport.label)", role: .destructive) { reset(sport) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Everyone's \(sport.label) record goes back to 0–0. Past pick 'ems stay in Comms but no longer count.")
                }
            }
        }
    }

    private func reset(_ sport: Sport) {
        resetting = true
        Task {
            try? await PickemService.resetLeague(sport)
            await model.load()
            resetting = false
        }
    }

    private var sportFilter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("ALL", active: filter == nil) { filter = nil }
                ForEach(Sport.allCases) { s in
                    chip(s.tag, active: filter == s) { filter = s }
                }
            }
        }
    }

    private func chip(_ text: String, active: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Text(text)
                .font(Theme.label(12, weight: .bold)).tracking(0.5)
                .foregroundStyle(active ? .white : Theme.textDim)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(active ? Theme.accent : Theme.surfaceHi)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct StandingRow: View {
    let standing: PickemStanding

    var body: some View {
        FieldPanel {
            HStack(spacing: 12) {
                LabeledAvatar(avatarId: standing.avatar, size: 40, nameSize: 9, memberId: standing.memberId)
                Text(standing.name).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                Spacer()
                Text(recordText)
                    .font(Theme.label(17, weight: .heavy)).foregroundStyle(.black)
            }
        }
    }

    private var recordText: String {
        "\(standing.wins)–\(standing.losses)\(standing.pushes > 0 ? "–\(standing.pushes)" : "")"
    }
}

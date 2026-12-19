import SwiftUI
import Supabase

// MARK: - Model

@MainActor
@Observable
final class BibleModel {
    var days: [BiblePlanDay] = []
    var myDone: Set<Int> = []
    var myCompletedAt: [Int: Date] = [:]   // day → when I checked it off (on time vs late)
    var progress: [BibleProgress] = []
    var loading = true
    var errorText: String?
    var myId: UUID?
    var todayKey = BiblePlan.todayKey()

    private var channel: RealtimeChannelV2?
    private var listenTask: Task<Void, Never>?
    private var db: SupabaseClient { SupabaseManager.client }

    // Instant paint from the last snapshot (same pattern as MWR / Ops).
    struct Cached: Codable {
        var myId: UUID?
        var days: [BiblePlanDay]
        var myDone: Set<Int>
        var progress: [BibleProgress]
        var myCompletedAt: [Int: Date]? = nil
    }
    private static let cacheFile = "bible-recap.json"

    // MARK: Derived state

    var started: Bool { todayKey >= BiblePlan.startKey }          // yyyy-MM-dd sorts as text
    var todayDay: BiblePlanDay? { days.first { $0.readingDate == todayKey } }
    // The day the main card shows: today, Day 1 before the start, the last day after the end.
    var featuredDay: BiblePlanDay? { todayDay ?? (started ? days.last : days.first) }
    // Past days I haven't checked off (today isn't "missed" until it's over).
    var missed: [BiblePlanDay] { days.filter { $0.readingDate < todayKey && !myDone.contains($0.day) } }
    var outstanding: Int { (todayDay.map { !myDone.contains($0.day) } ?? false) ? 1 : 0 }

    var board: [BibleProgress] {
        progress.sorted {
            if $0.completed != $1.completed { return $0.completed > $1.completed }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    // MARK: Lifecycle

    func configure(_ member: Member?) { myId = member?.id }

    func start() async {
        applyCache()
        await load()
        await subscribe()
    }

    func stop() {
        listenTask?.cancel(); listenTask = nil
        if let channel { Task { await db.removeChannel(channel) } }
        channel = nil
    }

    private func applyCache() {
        guard days.isEmpty, let c = DiskCache.load(Cached.self, from: Self.cacheFile) else { return }
        days = c.days
        progress = c.progress
        if c.myId == myId { myDone = c.myDone; myCompletedAt = c.myCompletedAt ?? [:] }
        loading = false
    }

    private func saveCache() {
        DiskCache.save(Cached(myId: myId, days: days, myDone: myDone, progress: progress,
                              myCompletedAt: myCompletedAt), as: Self.cacheFile)
    }

    func load() async {
        todayKey = BiblePlan.todayKey()
        await flushPending()                       // send any offline check-offs first
        async let daysReq = BibleService.planDays()
        async let progReq = BibleService.progress()
        if let d = try? await daysReq, !d.isEmpty { days = d }
        if let p = try? await progReq { progress = p }
        if let myId, let mine = try? await BibleService.myReadings(memberId: myId) {
            let merged = applyPending(to: mine)    // keep check-offs still waiting to sync
            myCompletedAt = merged
            myDone = Set(merged.keys)
        }
        errorText = days.isEmpty ? "Couldn't load the reading plan." : nil
        loading = false
        saveCache()
        Task { await prefetchOffline() }
    }

    func reloadProgress() async {
        todayKey = BiblePlan.todayKey()
        if let p = try? await BibleService.progress() { progress = p }
        saveCache()
    }

    func isDone(_ day: Int) -> Bool { myDone.contains(day) }

    // MARK: Check-offs (work offline)

    // A check-off (or un-check) not yet saved to the server. Kept on the phone and sent
    // when the connection returns; `at` keeps the original time so an offline check-off
    // still counts as on time for the streak.
    struct PendingCheck: Codable, Equatable {
        let year: Int
        let day: Int
        let done: Bool
        let at: Date
    }
    private(set) var pending: [PendingCheck] =
        DiskCache.load([PendingCheck].self, from: "bible-pending.json") ?? []
    private func savePending() { DiskCache.save(pending, as: "bible-pending.json") }

    private func applyPending(to server: [Int: Date]) -> [Int: Date] {
        var s = server
        for p in pending where p.year == BiblePlan.planYear {
            if p.done { s[p.day] = p.at } else { s[p.day] = nil }
        }
        return s
    }

    // A past day that isn't checked off.
    func isMissed(_ d: BiblePlanDay) -> Bool { d.readingDate < todayKey && !myDone.contains(d.day) }

    // No reading ahead: a day can be checked off once its date has arrived.
    func isAvailable(_ d: BiblePlanDay) -> Bool { d.readingDate <= todayKey }

    // Checked off, but after its day (counts toward progress, not the streak).
    func isLate(_ d: BiblePlanDay) -> Bool {
        guard myDone.contains(d.day), let at = myCompletedAt[d.day] else { return false }
        return BiblePlan.todayKey(at) > d.readingDate
    }

    // Instant on screen; saved to the server now, or later if offline.
    func toggle(_ day: Int) async {
        guard myId != nil else { return }
        let nowDone = !myDone.contains(day)
        // Can't check off a day that hasn't arrived (un-checking is always allowed).
        if nowDone, let d = days.first(where: { $0.day == day }), !isAvailable(d) { return }
        let at = BiblePlan.now()
        if nowDone { myDone.insert(day); myCompletedAt[day] = at }
        else { myDone.remove(day); myCompletedAt[day] = nil }
        let year = BiblePlan.planYear
        pending.removeAll { $0.year == year && $0.day == day }
        pending.append(PendingCheck(year: year, day: day, done: nowDone, at: at))
        savePending()
        saveCache()
        await flushPending()
        await reloadProgress()
    }

    // Send waiting check-offs in order; stop at the first failure (still offline).
    private func flushPending() async {
        guard let myId, !pending.isEmpty else { return }
        while let p = pending.first {
            do {
                if p.done { try await BibleService.markRead(day: p.day, memberId: myId, year: p.year, at: p.at) }
                else { try await BibleService.unmarkRead(day: p.day, memberId: myId, year: p.year) }
                pending.removeFirst()
                savePending()
            } catch let e as PostgrestError where e.code == "42501" {
                // Rejected by the server's rules (e.g. a day that hasn't arrived):
                // drop it rather than let it block the queue.
                pending.removeFirst()
                savePending()
                if let d = days.first(where: { $0.day == p.day }), p.done {
                    myDone.remove(d.day); myCompletedAt[d.day] = nil
                }
            } catch {
                return   // offline or transient: keep it and retry later
            }
        }
    }

    // MARK: Offline downloads

    // Save the coming week's Scripture (plus a few recent missed days) and, on Wi-Fi,
    // today's and tomorrow's podcast episodes, so they work without a connection.
    func prefetchOffline() async {
        let upcoming = days.filter { $0.readingDate >= todayKey }.prefix(7)
        let recentMissed = missed.suffix(5)
        await BibleService.prefetch(chapters: (Array(upcoming) + recentMissed).flatMap(\.chapters))
        ScriptureStore.purge()

        let audioDays = Array(upcoming.prefix(2))
        for d in audioDays {
            if let url = await RecapListen.remoteURL(for: d) { await RecapAudioDownloads.prefetch(url, day: d.day) }
        }
        // Keep audio for the last couple of days too (catch-up), drop the rest.
        let todayNum = upcoming.first?.day ?? 1
        RecapAudioDownloads.purge(keeping: Set((todayNum - 2)...(todayNum + 1)))
    }

    // Live board: anyone checking off (or un-checking) refreshes the progress view.
    private func subscribe() async {
        guard channel == nil else { return }
        let ch = db.channel("public:bible_readings")
        channel = ch
        let ins = ch.postgresChange(InsertAction.self, schema: "public", table: "bible_readings")
        let del = ch.postgresChange(DeleteAction.self, schema: "public", table: "bible_readings")
        try? await ch.subscribeWithError()
        listenTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { for await _ in ins { await self?.reloadProgress() } }
                group.addTask { for await _ in del { await self?.reloadProgress() } }
            }
        }
    }
}

// MARK: - Tab

struct BibleView: View {
    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var model = BibleModel()
    @State private var readerDay: BiblePlanDay?
    @State private var showPlan = false
    @State private var showBrowser = false
    @State private var browserStart: String?
    @State private var cardDay: Int?          // day shown in the carousel
    @State private var listenNotice: ListenNotice?
    @State private var videoDay: BiblePlanDay?    // day whose recap video is playing in-app
    @State private var showAdminDebug = false     // dev shortcut (BIBLE_ADMIN_TEST)

    struct ListenNotice: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let offerShowPage: Bool
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        content
                        Spacer(minLength: 40)
                    }
                    .padding(20)
                }
                .refreshable { await model.load() }
            }
            .reservesTabBar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle("Bible Recap", size: 20) }
                BareToolbarItem(.topBarTrailing) {
                    Button { showBrowser = true } label: { BarIcon("book.fill") }
                        .accessibilityLabel("Open the Bible")
                }
            }
        }
        .task {
            model.configure(app.currentMember)
            await model.start()
            app.bibleTodo = model.outstanding
        }
        #if DEBUG
        .task {   // Dev shortcuts: BIBLE_READ_DAY=105 opens a plan day; BIBLE_BROWSE=JHN.3
                  // (or "1") opens the Bible browser, optionally at a chapter.
            if let s = ProcessInfo.processInfo.environment["BIBLE_BROWSE"] {
                browserStart = BibleCanon.locate(s) != nil ? s : nil
                showBrowser = true
            }
            if ProcessInfo.processInfo.environment["BIBLE_AUDIO_LIST"] != nil {
                print("AUDIO_LIST_BEGIN\(await BibleService.debugAudioBibles())AUDIO_LIST_END")
            }
            if ProcessInfo.processInfo.environment["BIBLE_ADMIN_TEST"] != nil {
                let a = try? await BibleService.refreshRecapAudio()
                let v = try? await BibleService.refreshRecapVideos()
                print("ADMIN_TEST audio stored=\(a?.stored ?? -1) videos stored=\(v?.stored ?? -1)")
                showAdminDebug = true
            }
            if let mode = ProcessInfo.processInfo.environment["BIBLE_AUDIO_SYNC"] {   // "dry" or "apply"
                let out = await BibleService.debugAudioSync(dryRun: mode != "apply")
                print("AUDIO_SYNC_BEGIN\(out)AUDIO_SYNC_END")
            }
            if let mode = ProcessInfo.processInfo.environment["BIBLE_VIDEO_SYNC"] {   // "dry" or "apply"
                let inspect = (ProcessInfo.processInfo.environment["BIBLE_VIDEO_INSPECT"] ?? "")
                    .split(separator: ",").compactMap { Int($0) }
                let out = await BibleService.debugVideoSync(dryRun: mode != "apply", inspectDays: inspect)
                print("VIDEO_SYNC_BEGIN\(out)VIDEO_SYNC_END")
            }
            if let s = ProcessInfo.processInfo.environment["BIBLE_TOGGLE_DAY"], let n = Int(s) {
                for _ in 0..<40 where model.days.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                await model.toggle(n)
                print("BIBLE_TOGGLED day \(n) done=\(model.isDone(n)) pending=\(model.pending.count)")
            }
            if ProcessInfo.processInfo.environment["BIBLE_PLAN"] != nil {
                for _ in 0..<40 where model.days.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                showPlan = true
            }
            if let s = ProcessInfo.processInfo.environment["BIBLE_WATCH_DAY"], let n = Int(s) {
                for _ in 0..<40 where model.days.first?.videoId == nil { try? await Task.sleep(for: .milliseconds(250)) }
                videoDay = model.days.first { $0.day == n }
            }
            if let s = ProcessInfo.processInfo.environment["BIBLE_LISTEN_DAY"], let n = Int(s) {
                for _ in 0..<40 where model.days.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                if let d = model.days.first(where: { $0.day == n }) { await listen(d) }
                if ProcessInfo.processInfo.environment["RECAP_TEST_BAR"] != nil {
                    try? await Task.sleep(for: .seconds(6))
                    print("RECAP_PLAYBACK playing=\(RecapAudioPlayer.shared.isPlaying) at=\(Int(RecapAudioPlayer.shared.current))s of \(Int(RecapAudioPlayer.shared.duration))s")
                    RecapAudioPlayer.shared.showPlayer = false   // reveal the Now Playing bar
                }
            }
            if let s = ProcessInfo.processInfo.environment["BIBLE_CARD_DAY"], let n = Int(s) {
                for _ in 0..<40 where model.days.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                try? await Task.sleep(for: .milliseconds(500))
                cardDay = n
            }
            if let s = ProcessInfo.processInfo.environment["BIBLE_READ_DAY"], let n = Int(s) {
                for _ in 0..<40 where model.days.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                readerDay = model.days.first { $0.day == n }
            }
        }
        #endif
        .onDisappear { model.stop() }
        .onChange(of: model.myDone) { _, _ in app.bibleTodo = model.outstanding }
        // A new day may have started while the app was in the background.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.load(); app.bibleTodo = model.outstanding } }
        }
        .sheet(item: $readerDay) { d in
            BibleReaderView(model: model, day: d).flyUpSheet()
        }
        .sheet(isPresented: $showPlan) {
            BiblePlanSheet(model: model).flyUpSheet()
        }
        .sheet(isPresented: $showBrowser, onDismiss: { browserStart = nil }) {
            BibleBrowserView(initialChapter: browserStart).flyUpSheet()
        }
        .sheet(isPresented: $showAdminDebug) { ProfileView() }
        .sheet(item: $videoDay) { tapped in
            // Use the latest copy of the day (the first paint can come from a cache
            // saved before video ids existed).
            let d = model.days.first { $0.day == tapped.day } ?? tapped
            if let id = d.videoId {
                RecapVideoView(day: d, videoId: id)
                    .presentationDetents([.fraction(0.58), .large])
                    .presentationDragIndicator(.hidden)   // it draws its own, which closes on tap
            } else {
                RecapVideoUnavailable(day: d)
            }
        }
        .alert(listenNotice?.title ?? "",
               isPresented: Binding(get: { listenNotice != nil }, set: { if !$0 { listenNotice = nil } }),
               presenting: listenNotice) { notice in
            if notice.offerShowPage {
                Button("Open The Bible Recap") { openURL(RecapPodcast.showURL) }
            }
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }

    @ViewBuilder private var content: some View {
        if model.loading && model.days.isEmpty {
            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 40)
        } else if let e = model.errorText, model.days.isEmpty {
            Text(e).font(Theme.label(14)).foregroundStyle(Theme.warning)
        } else {
            if !model.started { countdownPanel }
            if !model.days.isEmpty {
                // Section header in the app's usual style (label left, action right).
                HStack {
                    Text("READING PLAN")
                        .font(Theme.label(12, weight: .bold)).tracking(1.5)
                        .foregroundStyle(Theme.textDim)
                    Spacer()
                    Button { showPlan = true } label: {
                        HStack(spacing: 4) {
                            Text("Full Plan")
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                        }
                        .font(Theme.label(13, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Full reading plan")
                }
                .padding(.bottom, -8)
                dayCarousel
            }
            if model.started && !model.missed.isEmpty { catchUpPanel }
            boardSection
        }
    }

    // MARK: Countdown (before Jan 1, 2027)

    private var countdownPanel: some View {
        let n = BiblePlan.daysUntilStart()
        return FieldPanel(background: Theme.ink) {
            VStack(alignment: .leading, spacing: 6) {
                Text("THE BIBLE RECAP 2027").font(Theme.label(12, weight: .bold)).tracking(1.5)
                    .foregroundStyle(Theme.accent)
                Text(n == 1 ? "Starts Tomorrow" : "Starts in \(n) Days")
                    .font(Theme.stencil(28)).foregroundStyle(.white)
            }
        }
    }

    // MARK: Day carousel

    // Swipe (or use the arrows) through every day of the plan. Opens on today (Day 1
    // before the plan starts); "Back to Today" appears once you've moved away.
    private var dayCarousel: some View {
        let home = model.featuredDay?.day ?? 1
        let current = cardDay ?? home
        let total = model.days.count
        return VStack(spacing: 8) {
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(model.days) { d in
                        dayCard(d)
                            .containerRelativeFrame(.horizontal)
                            .id(d.day)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
            .scrollPosition(id: $cardDay)
            .onAppear { if cardDay == nil { cardDay = home } }
            // A new day started (or the plan loaded): land on it.
            .onChange(of: home) { _, newHome in cardDay = newHome }
            // Look up the visible day's Apple Podcasts episode so Listen opens instantly
            // (only once it's been released; before that Listen just explains).
            .task(id: current) {
                guard let d = model.days.first(where: { $0.day == current }), d.recapReleased else { return }
                let ep = await RecapPodcast.episode(forDay: current)
                #if DEBUG
                if ProcessInfo.processInfo.environment["RECAP_DEBUG"] != nil {
                    print("RECAP_URL day \(current): \(ep?.audioURL.absoluteString ?? "not found")")
                }
                #endif
                _ = ep
            }

            HStack {
                carouselArrow("chevron.left", enabled: current > 1, label: "Previous day") {
                    withAnimation { cardDay = current - 1 }
                }
                Spacer()
                if current != home {
                    Button(model.started ? "Back to Today" : "Back to Day 1") {
                        withAnimation { cardDay = home }
                    }
                    .font(Theme.label(13, weight: .bold)).foregroundStyle(Theme.accent)
                } else {
                    // Where you are in the plan; tap for the full plan.
                    Button { showPlan = true } label: {
                        Text("\(current) / \(total)")
                            .font(Theme.label(13, weight: .bold)).foregroundStyle(Theme.textDim)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Day \(current) of \(total)")
                    .accessibilityHint("Opens the full reading plan")
                }
                Spacer()
                carouselArrow("chevron.right", enabled: current < total, label: "Next day") {
                    withAnimation { cardDay = current + 1 }
                }
            }
        }
    }

    // Play the day's recap in-app: the copy saved on the phone (works offline), else this
    // year's episode once released, else the stored episode from the most recent full
    // year. Only explains if none of those exist.
    private func listen(_ d: BiblePlanDay) async {
        let url = RecapAudioDownloads.localFile(day: d.day)
        let remote = url == nil ? await RecapListen.remoteURL(for: d) : nil
        if let play = url ?? remote {
            RecapAudioPlayer.shared.open(.init(day: d.day, date: d.shortDate, passages: d.passages, audioURL: play))
        } else if !d.recapReleased {
            listenNotice = ListenNotice(
                title: "Not Out Yet",
                message: "The Day \(d.day) recap comes out \(d.longDate). Check back that morning.",
                offerShowPage: false)
        } else {
            listenNotice = ListenNotice(
                title: "Can't Play Right Now",
                message: "Couldn't load the Day \(d.day) episode. Check your connection and try again.",
                offerShowPage: true)
        }
    }

    private func carouselArrow(_ icon: String, enabled: Bool, label: String,
                               _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(Theme.accent)
                .padding(8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private func dayCard(_ d: BiblePlanDay) -> some View {
        let done = model.isDone(d.day)
        let isToday = d.readingDate == model.todayKey
        let dateLabel = isToday ? "Today, \(d.shortDate)" : (!model.started && d.day == 1 ? "Starts \(d.shortDate)" : d.shortDate)
        return FieldPanel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text("DAY \(d.day)")
                        .font(Theme.label(11, weight: .bold)).tracking(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.accent).clipShape(Capsule())
                    Text(dateLabel)
                        .font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
                        .lineLimit(1)
                    // Same pill style as PICKED / FILED: red for missed; a quiet grey once
                    // caught up late (counts toward progress, not the streak).
                    if model.isMissed(d) {
                        StatusPill(text: "MISSED", color: Theme.warning)
                    } else if model.isLate(d) {
                        StatusPill(text: "READ LATE", color: Theme.textDim)
                    }
                    Spacer(minLength: 4)
                    if done {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 22)).foregroundStyle(Avatars.badgeGreen)
                    }
                }
                // Always one line so every card in the carousel is the same height:
                // full book names when they fit, standard abbreviations when they
                // don't, and a slight shrink for the few days still too long.
                ViewThatFits(in: .horizontal) {
                    Text(d.passages).lineLimit(1)
                    Text(d.shortPassages).lineLimit(1)
                    Text(d.shortPassages).lineLimit(1).minimumScaleFactor(0.75)
                }
                .font(Theme.label(24, weight: .bold)).foregroundStyle(.black)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(d.passages)   // VoiceOver reads full book names

                HStack(spacing: 10) {
                    actionChip("Read", icon: "book.fill") { readerDay = d }
                    actionChip("Listen", icon: "headphones") { Task { await listen(d) } }
                    if d.videoId != nil {
                        actionChip("Watch", icon: "play.rectangle.fill") { videoDay = d }   // in-app
                    } else if let url = d.youTubeURL {
                        linkChip("Watch", icon: "play.rectangle.fill", url: url)            // fallback
                    }
                }

                // Shown before launch too, for testing: check-offs made before Jan 1, 2027
                // are cleared automatically at midnight (bible-clear-test-checkoffs).
                MarkReadButton(done: done, availableOn: model.isAvailable(d) ? nil : d.shortDate) {
                    Task { await model.toggle(d.day) }
                }
            }
        }
        // Natural height only; never stretch to the scroll view's proposed height.
        .fixedSize(horizontal: false, vertical: true)
    }

    private func actionChip(_ title: String, icon: String, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) { chipLabel(title, icon: icon) }.buttonStyle(.plain)
    }
    private func linkChip(_ title: String, icon: String, url: URL) -> some View {
        Link(destination: url) { chipLabel(title, icon: icon) }
    }
    private func chipLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(Theme.label(14, weight: .bold))
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(Theme.accent.opacity(0.1))
            .clipShape(Capsule())
    }

    // MARK: Catch-up

    private var catchUpPanel: some View {
        let missed = model.missed
        return FieldPanel {
            VStack(alignment: .leading, spacing: 10) {
                Text(missed.count == 1 ? "1 DAY BEHIND" : "\(missed.count) DAYS BEHIND")
                    .font(Theme.label(12, weight: .bold)).tracking(1.5)
                    .foregroundStyle(Theme.warning)
                ForEach(missed.prefix(5)) { d in
                    BibleDayRow(day: d, done: model.isDone(d.day),
                                onToggle: { Task { await model.toggle(d.day) } },
                                onRead: { readerDay = d })
                }
                if missed.count > 5 {
                    Button("See all \(missed.count) missed days") { showPlan = true }
                        .font(Theme.label(13, weight: .bold)).foregroundStyle(Theme.accent)
                }
            }
        }
    }

    // MARK: Group board

    private var boardSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            StencilTitle(Copy.bibleProgressTitle, size: 20)
                .frame(maxWidth: .infinity)
                .padding(.top, 6)
            // Same status pill as Pick 'em (PICKED) and Memos (FILED).
            if model.started, model.todayDay != nil, !model.board.isEmpty {
                let read = model.board.filter(\.readToday).count
                let total = model.board.count
                HStack {
                    Text("TODAY")
                        .font(Theme.label(12, weight: .bold)).tracking(1.5)
                        .foregroundStyle(Theme.textDim)
                    Spacer()
                    Text("\(read)/\(total) READ")
                        .font(Theme.label(11, weight: .bold)).tracking(0.5)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(read < total ? Theme.action : Avatars.badgeGreen)
                        .clipShape(Capsule())
                        .accessibilityLabel("\(read) of \(total) have read today")
                }
            }
            if model.board.isEmpty {
                FieldPanel { Text("No one on the roster yet.").font(Theme.label(14, weight: .regular)) }
            }
            ForEach(model.board) { p in
                BibleBoardRow(p: p, started: model.started, isMe: p.memberId == model.myId)
            }
        }
    }
}

// MARK: - Status pill

// The app's status capsule (as in "6/7 PICKED", "5/7 FILED").
struct StatusPill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(Theme.label(11, weight: .bold)).tracking(0.5)
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color)
            .clipShape(Capsule())
            .fixedSize()
    }
}

// MARK: - Mark as Read

// Matches the app's buttons: the primary style (blue, black, capitals) to act; once done,
// the green used everywhere for "complete" (PICKED / FILED pills). Tap again to undo.
struct MarkReadButton: View {
    let done: Bool
    var availableOn: String? = nil   // set for a day that hasn't arrived: "Fri, Jan 1"
    let action: () -> Void

    var body: some View {
        if !done, let availableOn {
            // No reading ahead: disabled until the day arrives (same height as the others).
            Button {} label: { Text("AVAILABLE \(availableOn.uppercased())") }
                .buttonStyle(ActionButtonStyle(tint: Theme.surfaceHi, fg: Theme.textDim))
                .disabled(true)
                .accessibilityLabel("Mark as read, available \(availableOn)")
        } else {
            Button(action: action) {
                if done { Label("READ", systemImage: "checkmark") } else { Text("MARK AS READ") }
            }
            .buttonStyle(done ? ActionButtonStyle(tint: Avatars.badgeGreen, fg: Theme.onPrimary) : ActionButtonStyle())
            .accessibilityLabel(done ? "Read" : "Mark as read")
            .accessibilityHint(done ? "Tap to mark as not read" : "")
        }
    }
}

// MARK: - Rows

struct BibleBoardRow: View {
    let p: BibleProgress
    let started: Bool
    let isMe: Bool

    var body: some View {
        FieldPanel {
            HStack(spacing: 12) {
                AvatarBadge(avatar: Avatars.find(p.avatar), size: 40, memberId: p.memberId)
                VStack(alignment: .leading, spacing: 5) {
                    Text(p.displayName).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                    HStack(spacing: 12) {
                        Label("\(p.streak)", systemImage: "flame.fill")
                            .foregroundStyle(p.streak > 0 ? Theme.action : Theme.textDim)
                        Text("\(Int((p.percent * 100).rounded()))%").foregroundStyle(Theme.textDim)
                        if p.daysBehind > 0 {
                            Text("\(p.daysBehind) behind").foregroundStyle(Theme.warning)
                        }
                    }
                    .font(Theme.label(12, weight: .bold))
                    ProgressView(value: p.percent).tint(Theme.accent)
                }
                Spacer(minLength: 8)
                if started {
                    Image(systemName: p.readToday ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 26))
                        .foregroundStyle(p.readToday ? Avatars.badgeGreen : Theme.line)
                        .accessibilityLabel(p.readToday ? "Read today" : "Not read yet today")
                }
            }
        }
    }
}

struct BibleDayRow: View {
    let day: BiblePlanDay
    let done: Bool
    var note: (text: String, color: Color)? = nil   // "Missed" / "Read late"
    var locked = false                               // day hasn't arrived: can't check yet
    let onToggle: () -> Void
    let onRead: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onToggle) {
                Image(systemName: done ? "checkmark.square.fill" : "square")
                    .font(.system(size: 24))
                    .foregroundStyle(done ? Avatars.badgeGreen : Theme.textDim)
                    .opacity(locked && !done ? 0.3 : 1)
            }
            .buttonStyle(.plain)
            .disabled(locked && !done)
            .accessibilityLabel(done ? "Mark day \(day.day) unread"
                                : (locked ? "Day \(day.day), available \(day.shortDate)" : "Mark day \(day.day) read"))

            Button(action: onRead) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text("Day \(day.day)")
                            Text(day.shortDate).fontWeight(.regular)
                            if let note { Text(note.text).foregroundStyle(note.color) }
                        }
                        .font(Theme.label(11, weight: .bold)).foregroundStyle(Theme.textDim)
                        Text(day.passages)
                            .font(Theme.label(15, weight: .bold)).foregroundStyle(.black)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer()
                    Image(systemName: "book").foregroundStyle(Theme.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Full plan

// Two ways in: the "Full Plan" button (tapping a day opens it), or the
// day and date at the top of the reader (picker mode: no buttons, swipe down to close,
// the day being read is highlighted, and tapping a day switches the reader to it).
struct BiblePlanSheet: View {
    let model: BibleModel
    var current: Int? = nil                         // day open in the reader (picker mode)
    var onPick: ((BiblePlanDay) -> Void)? = nil     // set = picker mode
    @State private var readerDay: BiblePlanDay?
    // Which months are open. Set before the first draw (current month, or January
    // before the plan starts) so the opening state is never applied late.
    @State private var expanded: Set<String>
    @State private var didScroll = false

    init(model: BibleModel, current: Int? = nil, onPick: ((BiblePlanDay) -> Void)? = nil) {
        self.model = model
        self.current = current
        self.onPick = onPick
        let focus = current.flatMap { c in model.days.first { $0.day == c } } ?? model.featuredDay
        let start = focus.map { Self.month(of: $0) } ?? ""
        _expanded = State(initialValue: start.isEmpty ? [] : [start])
    }

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US"); f.timeZone = BiblePlan.central; f.dateFormat = "MMMM"
        return f
    }()

    private static func month(of d: BiblePlanDay) -> String {
        BiblePlan.parse(d.readingDate).map { monthFormatter.string(from: $0) } ?? ""
    }

    private var months: [(title: String, days: [BiblePlanDay])] {
        var out: [(String, [BiblePlanDay])] = []
        for d in model.days {
            let title = Self.month(of: d)
            if out.last?.0 == title { out[out.count - 1].1.append(d) } else { out.append((title, [d])) }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    // A plain (non-lazy) stack: each month is a header with its days
                    // below when open. Lazy stacks with pinned section headers can
                    // misroute taps on a pinned header and show stale rows after a
                    // toggle, which is what made months open and close unreliably.
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(months, id: \.title) { m in
                            monthHeader(m.title, days: m.days)
                            if expanded.contains(m.title) {
                                ForEach(m.days) { d in
                                    BibleDayRow(day: d, done: model.isDone(d.day),
                                                note: model.isMissed(d) ? ("Missed", Theme.warning)
                                                    : model.isLate(d) ? ("Read late", Theme.textDim) : nil,
                                                locked: !model.isAvailable(d),
                                                onToggle: { Task { await model.toggle(d.day) } },
                                                onRead: {
                                                    if let onPick { onPick(d) } else { readerDay = d }
                                                })
                                        .padding(.vertical, 4)
                                        .padding(.horizontal, 8)
                                        .background(RoundedRectangle(cornerRadius: 10)
                                            .fill(d.day == current ? Theme.accent.opacity(0.12) : .clear))
                                        .padding(.horizontal, -8)
                                        .id(d.day)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
                .background(Theme.background)
                .onAppear {
                    // Land on the day being read, else today's reading
                    // (January's Day 1 before the plan starts).
                    guard !didScroll, let target = current ?? model.featuredDay?.day else { return }
                    didScroll = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(150))
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
                #if DEBUG
                // Dev check: PLAN_TOGGLE=January,February taps those headers in order.
                .task {
                    guard let s = ProcessInfo.processInfo.environment["PLAN_TOGGLE"] else { return }
                    for title in s.split(separator: ",").map(String.init) {
                        try? await Task.sleep(for: .milliseconds(1200))
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if expanded.contains(title) { expanded.remove(title) } else { expanded.insert(title) }
                        }
                    }
                }
                #endif
            }
            .navigationTitle("Reading Plan")
            .navigationBarTitleDisplayMode(.inline)
        }
        // Opened from the plan, the reader's title just returns here.
        .sheet(item: $readerDay) { d in
            BibleReaderView(model: model, day: d, onPlan: { readerDay = nil }).flyUpSheet()
        }
    }

    // Tappable month header: name, days read this month, and a chevron.
    private func monthHeader(_ title: String, days: [BiblePlanDay]) -> some View {
        let isOpen = expanded.contains(title)
        let read = days.filter { model.isDone($0.day) }.count
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                if isOpen { expanded.remove(title) } else { expanded.insert(title) }
            }
        } label: {
            HStack(spacing: 10) {
                Text(title.uppercased())
                    .font(Theme.label(13, weight: .bold)).tracking(1.5)
                    .foregroundStyle(.black)
                Spacer()
                Text("\(read)/\(days.count)")
                    .font(Theme.label(12, weight: .bold).monospacedDigit())
                    .foregroundStyle(read == days.count ? Avatars.badgeGreen : Theme.textDim)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
        .background(Theme.background)
        .accessibilityLabel("\(title), \(read) of \(days.count) read")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        .accessibilityHint(isOpen ? "Collapses the month" : "Expands the month")
    }
}

// MARK: - Reader

struct BibleReaderView: View {
    let model: BibleModel
    @State private var day: BiblePlanDay
    // The day and date in the top bar opens the full plan as a picker. When the reader was
    // itself opened from the full plan, it just goes back there instead (onPlan).
    var onPlan: (() -> Void)? = nil
    @State private var showPlan = false
    @State private var text: BibleTextResponse?
    @State private var failed = false

    init(model: BibleModel, day: BiblePlanDay, onPlan: (() -> Void)? = nil) {
        self.model = model
        _day = State(initialValue: day)
        self.onPlan = onPlan
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(day.passages).font(Theme.label(24, weight: .bold)).foregroundStyle(Theme.accent)

                    if let text {
                        BibleScripture(text: text, showFooter: false)
                    } else if failed {
                        Text("Couldn't load the Scripture text right now. You can still listen to or watch today's Recap, or read along in your own Bible.")
                            .font(Theme.label(15, weight: .regular)).foregroundStyle(Theme.textDim)
                        Button("Try Again") { Task { await load() } }
                            .font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.accent)
                    } else {
                        ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 30)
                    }

                    MarkReadButton(done: model.isDone(day.day),
                                   availableOn: model.isAvailable(day) ? nil : day.shortDate) {
                        Task { await model.toggle(day.day) }
                    }
                        .padding(.top, 8)

                    if let text { BibleCopyrightFooter(copyright: text.copyright) }
                }
                // Passages sit right under the top bar; swipe the sheet down to close.
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
                .padding(.top, 4)
            }
            .id(day.day)   // a newly picked day starts at the top
            .background(Theme.background)
            .navigationTitle("Day \(day.day), \(day.shortDate)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Button { if let onPlan { onPlan() } else { showPlan = true } } label: {
                        HStack(spacing: 8) {
                            Text("Day \(day.day)").font(Theme.label(16, weight: .bold))
                            Text(day.shortDate).font(Theme.label(16, weight: .regular))
                                .foregroundStyle(Theme.textDim)
                            Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold))
                        }
                        .foregroundStyle(Theme.ink)
                    }
                    .accessibilityLabel("Day \(day.day), \(day.shortDate). Open the full reading plan")
                }
            }
        }
        .sheet(isPresented: $showPlan) {
            BiblePlanSheet(model: model, current: day.day) { picked in
                day = picked
                showPlan = false
            }
            // Same as the Bible's book and chapter picker: 95% height, swipe down to close.
            .presentationDetents([.fraction(0.95)])
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
        }
        .task(id: day.day) { await load() }
        #if DEBUG
        .task {   // Dev check: PLAN_PICKER=5 opens the plan from the top bar, then picks Day 5.
            guard let s = ProcessInfo.processInfo.environment["PLAN_PICKER"] else { return }
            try? await Task.sleep(for: .seconds(2))
            showPlan = true
            guard let n = Int(s), let d = model.days.first(where: { $0.day == n }) else { return }
            try? await Task.sleep(for: .seconds(5))
            day = d
            showPlan = false
        }
        #endif
    }

    private func load() async {
        text = nil
        failed = false
        do { text = try await BibleService.text(chapters: day.chapters) }
        catch { failed = true }
    }

}

// MARK: - Scripture rendering (shared by the plan reader and the Bible browser)

struct BibleScripture: View {
    let text: BibleTextResponse
    var showChapterTitles = true
    var showFooter = true     // the plan reader puts the footer below its Mark as Read button

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(text.chapters) { ch in chapterView(ch) }
            if showFooter { BibleCopyrightFooter(copyright: text.copyright) }
        }
    }

    private func chapterView(_ ch: BibleChapterText) -> some View {
        let blocks = Self.displayBlocks(ch)
        return VStack(alignment: .leading, spacing: 0) {
            if showChapterTitles {
                Text(Self.displayTitle(ch))
                    .font(Theme.stencil(24)).foregroundStyle(Theme.ink)
                    .padding(.top, 6)
            }
            ForEach(Array(blocks.enumerated()), id: \.offset) { i, b in
                blockView(b)
                    // Consecutive poetry lines sit close together, like a printed Bible;
                    // everything else gets paragraph spacing.
                    .padding(.top, (b.k == "q" && i > 0 && blocks[i - 1].k == "q") ? 4 : 12)
            }
        }
    }

    // API.Bible names Psalms chapters "Psalms 7"; show the singular "Psalm 7".
    static func displayTitle(_ ch: BibleChapterText) -> String {
        let parts = ch.id.split(separator: ".")
        if parts.first == "PSA", let n = parts.last { return "Psalm \(n)" }
        return ch.reference
    }

    // NASB's Psalms text opens with its own "PSALM 7" heading; drop it since the
    // chapter title already says so.
    static func displayBlocks(_ ch: BibleChapterText) -> [BibleBlock] {
        guard ch.id.hasPrefix("PSA."), let first = ch.blocks.first, first.k == "h" else { return ch.blocks }
        let text = first.s.map(\.t).joined().trimmingCharacters(in: .whitespaces).uppercased()
        return text == displayTitle(ch).uppercased() ? Array(ch.blocks.dropFirst()) : ch.blocks
    }

    @ViewBuilder private func blockView(_ b: BibleBlock) -> some View {
        switch b.k {
        case "h":
            Text(b.s.map(\.t).joined().trimmingCharacters(in: .whitespaces))
                .font(.system(size: 17, weight: .bold, design: .serif))
                .foregroundStyle(Theme.highlight)   // section headings (JL: the app's blue)
                .padding(.top, 4)
        case "d":
            Text(b.s.map(\.t).joined().trimmingCharacters(in: .whitespaces))
                .font(.system(size: 15, design: .serif).italic())
                .foregroundStyle(Theme.textDim)
        default:
            Text(Self.attributed(b))
                .font(.system(size: 19, design: .serif))
                .foregroundStyle(.black)
                .lineSpacing(6)
                .padding(.leading, b.k == "q" ? 18 : 0)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    // Verse numbers as small raised blue numerals, then the verse text.
    static func attributed(_ b: BibleBlock) -> AttributedString {
        var out = AttributedString()
        for seg in b.s {
            if let v = seg.v, !v.isEmpty {
                if !out.characters.isEmpty, out.characters.last.map({ !$0.isWhitespace }) ?? false {
                    out += AttributedString(" ")
                }
                var vs = AttributedString(v + "\u{00A0}")
                vs.font = .system(size: 11, weight: .bold)
                vs.foregroundColor = Theme.highlight
                vs.baselineOffset = 6
                out += vs
            }
            var t = seg.t
            if seg.v != nil { t = String(t.drop(while: { $0 == " " })) }
            var ts = AttributedString(t)
            // Red letter: only text the NASB publisher marks as the words of Jesus.
            if seg.j == true { ts.foregroundColor = Theme.redLetter }
            out += ts
        }
        return out
    }
}

// API.Bible requires the copyright notice alongside the text, and (on the free
// plan) a visible citation linking to api.bible.
struct BibleCopyrightFooter: View {
    let copyright: String

    var body: some View {
        VStack(alignment: .center, spacing: 6) {
            Divider().overlay(Theme.line)
            if !copyright.isEmpty {
                Text(copyright).font(Theme.label(11, weight: .regular)).foregroundStyle(Theme.textDim)
                    .multilineTextAlignment(.center)
            }
            if let url = URL(string: "https://api.bible") {
                Link("Scripture text provided by API.Bible", destination: url)
                    .font(Theme.label(11, weight: .bold)).foregroundStyle(Theme.accent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }
}

import Foundation
import Supabase

// MARK: - Models

// One day of The Bible Recap plan. `chapters` are API.Bible chapter ids (GEN.1, …).
// `readingDate` stays a "yyyy-MM-dd" string so the calendar day never shifts by timezone.
struct BiblePlanDay: Codable, Identifiable, Hashable {
    let day: Int
    let readingDate: String
    let passages: String
    let chapters: [String]
    var videoId: String? = nil      // the day's YouTube recap (2023 full-length series)
    var audioUrl: String? = nil     // stored podcast episode (most recent full year)
    var id: Int { day }

    var storedAudioURL: URL? { audioUrl.flatMap(URL.init(string:)) }

    enum CodingKeys: String, CodingKey {
        case day, passages, chapters
        case readingDate = "reading_date"
        case videoId = "video_id"
        case audioUrl = "audio_url"
    }

    // "Friday, January 1"
    var longDate: String {
        guard let d = BiblePlan.parse(readingDate) else { return readingDate }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US"); f.timeZone = BiblePlan.central; f.dateFormat = "EEEE, MMMM d"
        return f.string(from: d)
    }

    // "Fri, Jan 1"
    var shortDate: String {
        guard let d = BiblePlan.parse(readingDate) else { return readingDate }
        return BiblePlan.shortFormatter.string(from: d)
    }

    // The passages with standard (SBL) book abbreviations: "2 Sam 24, 1 Chr 21-22, Ps 30".
    // Used where space is tight; full names everywhere else.
    var shortPassages: String {
        passages.components(separatedBy: ", ").map { seg in
            for (name, abbr) in BiblePlan.bookAbbreviations where seg.hasPrefix(name + " ") {
                return abbr + seg.dropFirst(name.count)
            }
            return seg
        }.joined(separator: ", ")
    }

    // The day's podcast episode is published around 1 AM Central on its reading date.
    var recapReleased: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["RECAP_FORCE_RELEASED"] != nil { return true }
        #endif
        guard let start = BiblePlan.parse(readingDate) else { return true }
        return Date() >= start.addingTimeInterval(60 * 60)
    }

    // YouTube search for this day's recap video. The channel's daily videos are
    // evergreen ("Day 143 (2 Samuel 24, …)", reused every year) and this search's top
    // result is the exact video, so it works for any day, including future ones.
    var youTubeURL: URL? {
        var c = URLComponents(string: "https://www.youtube.com/results")
        c?.queryItems = [URLQueryItem(name: "search_query",
                                      value: String(format: "The Bible Recap Day %03d", day))]
        return c?.url
    }
}

struct BibleReadingRow: Codable, Hashable {
    let memberId: UUID
    let day: Int
    var planYear: Int? = nil
    var completedAt: Date? = nil   // when it was checked off (kept for offline check-offs)
    enum CodingKeys: String, CodingKey {
        case day
        case memberId = "member_id"
        case planYear = "plan_year"
        case completedAt = "completed_at"
    }
}

// Group board row (v_bible_progress), one per active member.
struct BibleProgress: Codable, Identifiable, Hashable {
    let memberId: UUID
    let displayName: String
    let avatar: String?
    let todayDay: Int
    let totalDays: Int
    let completed: Int
    let readToday: Bool
    let daysBehind: Int
    let streak: Int
    var id: UUID { memberId }

    var percent: Double { totalDays > 0 ? Double(completed) / Double(totalDays) : 0 }

    enum CodingKeys: String, CodingKey {
        case avatar, completed, streak
        case memberId = "member_id"
        case displayName = "display_name"
        case todayDay = "today_day"
        case totalDays = "total_days"
        case readToday = "read_today"
        case daysBehind = "days_behind"
    }
}

// Scripture text from the bible-text Edge Function (already flattened for display).
struct BibleSegment: Codable, Hashable {
    let v: String?   // verse number that starts here
    let t: String
    let j: Bool?     // publisher-marked words of Jesus (red letter)
}
struct BibleBlock: Codable, Hashable {
    let k: String    // "h" heading, "d" psalm title, "p" prose, "q" poetry
    let s: [BibleSegment]
}
struct BibleChapterText: Codable, Identifiable, Hashable {
    let id: String
    let reference: String
    let blocks: [BibleBlock]
}
struct BibleTextResponse: Codable {
    let chapters: [BibleChapterText]
    let copyright: String
}

// MARK: - Plan constants

enum BiblePlan {
    static let central = TimeZone(identifier: "America/Chicago")!
    static let launchYear = 2027

    // The plan runs every calendar year (Jan 1 to Dec 31); before the 2027 launch it
    // shows 2027. Matches public.bible_plan_year() on the server.
    static var planYear: Int {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = central
        return max(cal.component(.year, from: Date()), launchYear)
    }
    static var startKey: String { "\(planYear)-01-01" }

    // The Bible Recap's season number: Year 9 in 2027, Year 10 in 2028, …
    // (Debug builds can test against a published year with RECAP_YEAR=8.)
    static var recapYear: Int {
        #if DEBUG
        if let s = ProcessInfo.processInfo.environment["RECAP_YEAR"], let y = Int(s) { return y }
        #endif
        return planYear - 2018
    }

    private static let keyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = central
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    static let shortFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.timeZone = central
        f.dateFormat = "EEE, MMM d"
        return f
    }()

    // SBL Handbook of Style abbreviations, longest name first so "1 John" matches
    // before "John". Names match the plan's wording (it uses "Psalm").
    static let bookAbbreviations: [(String, String)] = [
        ("Genesis", "Gen"), ("Exodus", "Exod"), ("Leviticus", "Lev"), ("Numbers", "Num"),
        ("Deuteronomy", "Deut"), ("Joshua", "Josh"), ("Judges", "Judg"), ("Ruth", "Ruth"),
        ("1 Samuel", "1 Sam"), ("2 Samuel", "2 Sam"), ("1 Kings", "1 Kgs"), ("2 Kings", "2 Kgs"),
        ("1 Chronicles", "1 Chr"), ("2 Chronicles", "2 Chr"), ("Ezra", "Ezra"), ("Nehemiah", "Neh"),
        ("Esther", "Esth"), ("Job", "Job"), ("Psalm", "Ps"), ("Proverbs", "Prov"),
        ("Ecclesiastes", "Eccl"), ("Song of Solomon", "Song"), ("Isaiah", "Isa"), ("Jeremiah", "Jer"),
        ("Lamentations", "Lam"), ("Ezekiel", "Ezek"), ("Daniel", "Dan"), ("Hosea", "Hos"),
        ("Joel", "Joel"), ("Amos", "Amos"), ("Obadiah", "Obad"), ("Jonah", "Jonah"),
        ("Micah", "Mic"), ("Nahum", "Nah"), ("Habakkuk", "Hab"), ("Zephaniah", "Zeph"),
        ("Haggai", "Hag"), ("Zechariah", "Zech"), ("Malachi", "Mal"), ("Matthew", "Matt"),
        ("Mark", "Mark"), ("Luke", "Luke"), ("John", "John"), ("Acts", "Acts"),
        ("Romans", "Rom"), ("1 Corinthians", "1 Cor"), ("2 Corinthians", "2 Cor"), ("Galatians", "Gal"),
        ("Ephesians", "Eph"), ("Philippians", "Phil"), ("Colossians", "Col"),
        ("1 Thessalonians", "1 Thess"), ("2 Thessalonians", "2 Thess"), ("1 Timothy", "1 Tim"),
        ("2 Timothy", "2 Tim"), ("Titus", "Titus"), ("Philemon", "Phlm"), ("Hebrews", "Heb"),
        ("James", "Jas"), ("1 Peter", "1 Pet"), ("2 Peter", "2 Pet"), ("1 John", "1 John"),
        ("2 John", "2 John"), ("3 John", "3 John"), ("Jude", "Jude"), ("Revelation", "Rev"),
    ].sorted { $0.0.count > $1.0.count }

    static func parse(_ key: String) -> Date? { keyFormatter.date(from: key) }
    static func todayKey(_ now: Date = BiblePlan.now()) -> String { keyFormatter.string(from: now) }

    // The current time. Debug builds can pretend it's another day (BIBLE_TODAY=2027-01-10)
    // to test missed / late states before the plan starts.
    static func now() -> Date {
        #if DEBUG
        if let s = ProcessInfo.processInfo.environment["BIBLE_TODAY"], let d = keyFormatter.date(from: s) {
            return d.addingTimeInterval(12 * 60 * 60)
        }
        #endif
        return Date()
    }

    // Whole days from today (Central) until the plan starts; 0 once it has.
    static func daysUntilStart(_ now: Date = Date()) -> Int {
        guard let start = parse(startKey), let today = parse(todayKey(now)) else { return 0 }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = central
        return max(0, cal.dateComponents([.day], from: today, to: start).day ?? 0)
    }
}

// MARK: - The Bible Recap podcast (Apple Podcasts)

// Finds a day's episode in Apple Podcasts. Episode links carry an id that can't be
// derived, so we look it up in Apple's public podcast directory by its exact title
// ("Day 001 (Genesis 1-3) - Year 9"). An episode only exists once it's published
// (each one drops on its day); callers check BiblePlanDay.recapReleased first and
// handle a nil result (not listed yet / offline).
@MainActor
enum RecapPodcast {
    static let showId = 1440833267
    static let showURL = URL(string: "https://podcasts.apple.com/us/podcast/the-bible-recap/id1440833267")!
    // A found episode: its audio file (played in-app) and its Apple Podcasts page.
    struct Episode: Equatable {
        let title: String
        let audioURL: URL
        let pageURL: URL?
    }

    private static var found: [Int: Episode] = [:]   // day → episode (only cached once found)
    private static var missedAt: [Int: Date] = [:]   // day → last lookup that found nothing

    private struct Item: Decodable {
        let kind: String?
        let collectionId: Int?
        let trackName: String?
        let trackViewUrl: String?
        let episodeUrl: String?      // direct audio file
        let releaseDate: String?     // ISO-8601, e.g. "2027-01-01T07:00:00Z"
    }
    private struct Response: Decodable { let results: [Item] }

    static func episode(forDay day: Int) async -> Episode? {
        if let e = found[day] { return e }
        // Not found recently: don't re-ask Apple's directory more than every 10 minutes.
        if let t = missedAt[day], Date().timeIntervalSince(t) < 600 { return nil }
        let suffix = "Year \(BiblePlan.recapYear)"
        let yearPrefix = "\(BiblePlan.planYear)-"
        // Tolerant: "Day 1" or "Day 001", and this season either by its "Year N" label or,
        // if they ever title it differently, by being released during this plan year.
        func isThisDay(_ title: String) -> Bool {
            guard let r = title.range(of: #"^Day\s+0*(\d{1,3})\b"#, options: .regularExpression) else { return false }
            return Int(title[r].filter(\.isNumber)) == day
        }
        func isThisSeason(_ it: Item) -> Bool {
            (it.trackName ?? "").hasSuffix(suffix) || (it.releaseDate ?? "").hasPrefix(yearPrefix)
        }
        func match(_ items: [Item]) -> Episode? {
            guard let hit = items.first(where: {
                $0.kind == "podcast-episode" && $0.collectionId == showId &&
                isThisDay($0.trackName ?? "") && isThisSeason($0)
            }), let audio = hit.episodeUrl.flatMap(URL.init(string:)) else { return nil }
            var pageURL: URL?
            if var c = hit.trackViewUrl.flatMap(URLComponents.init(string:)) {
                c.queryItems = c.queryItems?.filter { $0.name == "i" }   // drop tracking params
                pageURL = c.url
            }
            return Episode(title: hit.trackName ?? "", audioURL: audio, pageURL: pageURL)
        }
        // 1) The newest ~200 episodes (covers this year's recent days).
        var lookup = URLComponents(string: "https://itunes.apple.com/lookup")!
        lookup.queryItems = [.init(name: "id", value: String(showId)), .init(name: "media", value: "podcast"),
                             .init(name: "entity", value: "podcastEpisode"), .init(name: "limit", value: "200")]
        // 2) Search, for older days that have scrolled out of the lookup.
        var search = URLComponents(string: "https://itunes.apple.com/search")!
        // (Searches by day only; the season check above picks this year's episode.)
        search.queryItems = [.init(name: "term", value: "The Bible Recap \(String(format: "Day %03d", day))"),
                             .init(name: "media", value: "podcast"), .init(name: "entity", value: "podcastEpisode"),
                             .init(name: "limit", value: "50")]
        for u in [lookup.url, search.url].compactMap({ $0 }) {
            if let (data, _) = try? await URLSession.shared.data(from: u),
               let r = try? JSONDecoder().decode(Response.self, from: data),
               let hit = match(r.results) {
                found[day] = hit
                return hit
            }
        }
        missedAt[day] = Date()
        return nil
    }
}

// MARK: - Service

enum BibleService {
    private static var db: SupabaseClient { SupabaseManager.client }

    static func planDays() async throws -> [BiblePlanDay] {
        try await fetchAllPages { from, to in
            try await db.from("v_bible_plan_days")   // the plan with this year's dates
                .select("day, reading_date, passages, chapters, video_id, audio_url")
                .order("day")
                .range(from: from, to: to)
                .execute().value
        }
    }

    // My check-offs this plan year: day → when it was checked off.
    static func myReadings(memberId: UUID) async throws -> [Int: Date] {
        let rows: [BibleReadingRow] = try await fetchAllPages { from, to in
            try await db.from("bible_readings")
                .select("member_id, day, completed_at")
                .eq("member_id", value: memberId)
                .eq("plan_year", value: BiblePlan.planYear)
                .order("day")
                .range(from: from, to: to)
                .execute().value
        }
        return Dictionary(rows.map { ($0.day, $0.completedAt ?? Date()) }, uniquingKeysWith: { a, _ in a })
    }

    static func progress() async throws -> [BibleProgress] {
        try await db.from("v_bible_progress").select().execute().value
    }

    // `at` is when the member actually checked it off (an offline check-off syncs later
    // but keeps its time, so it still counts as on time for the streak).
    static func markRead(day: Int, memberId: UUID, year: Int, at: Date) async throws {
        try await db.from("bible_readings")
            .upsert(BibleReadingRow(memberId: memberId, day: day, planYear: year, completedAt: at),
                    onConflict: "member_id,plan_year,day", ignoreDuplicates: true)
            .execute()
    }

    static func unmarkRead(day: Int, memberId: UUID, year: Int) async throws {
        try await db.from("bible_readings").delete()
            .eq("member_id", value: memberId)
            .eq("plan_year", value: year)
            .eq("day", value: day)
            .execute()
    }

    // Tab badge: 1 if today's reading is still unchecked, else 0.
    static func outstandingCount() async throws -> Int {
        try await db.rpc("bible_outstanding_count").execute().value
    }

    // Admin: re-link every day to The Bible Recap's latest podcast episode / video.
    struct SyncResult: Decodable {
        let stored: Int?
        let error: String?
    }
    static func refreshRecapAudio() async throws -> SyncResult {
        struct Req: Encodable { let dryRun = false }
        return try await db.functions.invoke("bible-audio-sync", options: FunctionInvokeOptions(body: Req()),
                                             decoder: JSONDecoder())
    }
    static func refreshRecapVideos() async throws -> SyncResult {
        struct Req: Encodable { let dryRun = false }
        return try await db.functions.invoke("bible-video-sync", options: FunctionInvokeOptions(body: Req()),
                                             decoder: JSONDecoder())
    }

    #if DEBUG
    // Dev: list the audio Bibles available on the API.Bible key.
    static func debugAudioBibles() async -> String {
        struct Req: Encodable { let action = "audioBibles" }
        do {
            let data: Data = try await db.functions.invoke(
                "bible-text", options: FunctionInvokeOptions(body: Req())) { d, _ in d }
            return String(data: data, encoding: .utf8) ?? ""
        } catch { return "{\"error\":\"\(error)\"}" }
    }

    // Dev: run the sync functions (dry run or apply) and return their raw JSON.
    static func debugAudioSync(dryRun: Bool) async -> String {
        struct Req: Encodable { let dryRun: Bool }
        do {
            let data: Data = try await db.functions.invoke(
                "bible-audio-sync", options: FunctionInvokeOptions(body: Req(dryRun: dryRun))) { d, _ in d }
            return String(data: data, encoding: .utf8) ?? ""
        } catch { return "{\"error\":\"\(error)\"}" }
    }

    static func debugVideoSync(dryRun: Bool, inspectDays: [Int] = []) async -> String {
        struct Req: Encodable { let dryRun: Bool; let inspectDays: [Int] }
        do {
            let data: Data = try await db.functions.invoke(
                "bible-video-sync",
                options: FunctionInvokeOptions(body: Req(dryRun: dryRun, inspectDays: inspectDays))) { d, _ in d }
            return String(data: data, encoding: .utf8) ?? ""
        } catch { return "{\"error\":\"\(error)\"}" }
    }
    #endif

    // NASB 1995 text for the given chapters: from the phone when saved (works offline),
    // otherwise from the bible-text function, then saved for next time.
    static func text(chapters ids: [String]) async throws -> BibleTextResponse {
        var have: [String: ScriptureStore.Entry] = [:]
        for id in ids { if let e = ScriptureStore.load(id) { have[id] = e } }
        var copyright = have.values.first?.copyright ?? ""
        let missing = ids.filter { have[$0] == nil }
        for start in stride(from: 0, to: missing.count, by: 12) {
            let batch = Array(missing[start..<min(start + 12, missing.count)])
            let r = try await fetchText(chapters: batch)
            for ch in r.chapters {
                ScriptureStore.save(ch, copyright: r.copyright)
                have[ch.id] = ScriptureStore.Entry(chapter: ch, copyright: r.copyright, savedAt: Date())
            }
            if copyright.isEmpty { copyright = r.copyright }
        }
        return BibleTextResponse(chapters: ids.compactMap { have[$0]?.chapter }, copyright: copyright)
    }

    // Save chapters to the phone ahead of time (offline reading). Failures are ignored.
    static func prefetch(chapters ids: [String]) async {
        let missing = Array(Set(ids)).filter { ScriptureStore.load($0) == nil }
        for start in stride(from: 0, to: missing.count, by: 12) {
            let batch = Array(missing[start..<min(start + 12, missing.count)])
            guard let r = try? await fetchText(chapters: batch) else { return }
            for ch in r.chapters { ScriptureStore.save(ch, copyright: r.copyright) }
        }
    }

    private static func fetchText(chapters: [String]) async throws -> BibleTextResponse {
        struct Req: Encodable { let chapters: [String] }
        return try await db.functions.invoke(
            "bible-text",
            options: FunctionInvokeOptions(body: Req(chapters: chapters)),
            decoder: JSONDecoder()
        )
    }
}

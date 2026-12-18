import Foundation

// Offline support for the Bible tab: Scripture text and podcast audio saved on the
// phone ahead of time, so the day's reading works without a connection.

// MARK: - Scripture text

// One file per chapter in Caches. API.Bible requires cached Scripture to be refreshed at
// least every 30 days; the server's copy can be up to 14 days old, so device copies are
// kept at most 14 days (28 total), then fetched again.
enum ScriptureStore {
    struct Entry: Codable {
        let chapter: BibleChapterText
        let copyright: String
        let savedAt: Date
    }

    static let maxAge: TimeInterval = 14 * 24 * 60 * 60

    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BibleText", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func file(_ id: String) -> URL { dir.appendingPathComponent("\(id).json") }

    static func load(_ id: String) -> Entry? {
        guard let data = try? Data(contentsOf: file(id)),
              let e = try? JSONDecoder().decode(Entry.self, from: data),
              Date().timeIntervalSince(e.savedAt) < maxAge else { return nil }
        return e
    }

    static func save(_ chapter: BibleChapterText, copyright: String) {
        let e = Entry(chapter: chapter, copyright: copyright, savedAt: Date())
        if let data = try? JSONEncoder().encode(e) { try? data.write(to: file(chapter.id), options: .atomic) }
    }

    // Delete anything past the refresh window.
    static func purge() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for f in files {
            let mod = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(mod) >= maxAge { try? fm.removeItem(at: f) }
        }
    }
}

// MARK: - Podcast audio

// Downloads a day's episode on Wi-Fi only (never cellular or Low Data Mode) so it plays
// offline. One file per plan day; a newer episode for the same day replaces the old one.
@MainActor
enum RecapAudioDownloads {
    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RecapAudio", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func prefix(_ day: Int) -> String { String(format: "d%03d-", day) }

    private static func filesFor(day: Int) -> [URL] {
        let p = prefix(day)
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(p) }
    }

    // The downloaded episode for a day, if any.
    static func localFile(day: Int) -> URL? { filesFor(day: day).first }

    private static var inFlight: Set<Int> = []

    static func prefetch(_ remote: URL, day: Int) async {
        let target = dir.appendingPathComponent(prefix(day) + remote.lastPathComponent)
        if FileManager.default.fileExists(atPath: target.path) || inFlight.contains(day) { return }
        inFlight.insert(day)
        defer { inFlight.remove(day) }
        let config = URLSessionConfiguration.default
        config.allowsExpensiveNetworkAccess = false      // Wi-Fi only
        config.allowsConstrainedNetworkAccess = false    // respect Low Data Mode
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (tmp, resp) = try? await session.download(from: remote),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
        for old in filesFor(day: day) { try? FileManager.default.removeItem(at: old) }
        try? FileManager.default.moveItem(at: tmp, to: target)
    }

    // Keep only the days still useful (around today); everything else is removed.
    static func purge(keeping days: Set<Int>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files {
            let name = f.lastPathComponent
            guard name.hasPrefix("d"), let day = Int(name.dropFirst().prefix(3)) else { continue }
            if !days.contains(day) { try? FileManager.default.removeItem(at: f) }
        }
    }
}

// MARK: - Which episode Listen plays

@MainActor
enum RecapListen {
    // This year's episode once it's released (found live), otherwise the stored episode
    // from the most recent full year, so Listen never depends on a new upload.
    static func remoteURL(for d: BiblePlanDay) async -> URL? {
        if d.recapReleased, let ep = await RecapPodcast.episode(forDay: d.day) { return ep.audioURL }
        return d.storedAudioURL
    }
}

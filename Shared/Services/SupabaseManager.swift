import Foundation
import Supabase

// Fetch every row of a query that could exceed PostgREST's default 1000-row cap, by
// paging with `.range(...)` until a short page comes back. The closure builds one page
// (it must apply a deterministic `.order(...)` so pages don't overlap). Use this for any
// unbounded read on a table that grows over time (events, matchups, rsvps, etc.).
func fetchAllPages<T: Decodable>(pageSize: Int = 1000,
                                 _ page: (_ from: Int, _ to: Int) async throws -> [T]) async rethrows -> [T] {
    var all: [T] = []
    var from = 0
    while true {
        let rows = try await page(from, from + pageSize - 1)
        all += rows
        if rows.count < pageSize { break }
        from += pageSize
    }
    return all
}

// Shared Supabase client. A custom decoder handles both plain DATE columns
// ("2026-07-05") and full timestamptz values coming back from Postgres.
enum SupabaseManager {
    // Where the app talks to. UI tests point debug builds at a local stand-in
    // (UITests/fake_server.py) with FAKE_SERVER_PORT, so they never touch real data.
    static let baseURL: URL = {
        #if DEBUG
        if let port = ProcessInfo.processInfo.environment["FAKE_SERVER_PORT"].flatMap(Int.init) {
            return URL(string: "http://127.0.0.1:\(port)")!
        }
        #endif
        return Config.supabaseURL
    }()

    static let client: SupabaseClient = {
        SupabaseClient(
            supabaseURL: baseURL,
            supabaseKey: Config.supabaseAnonKey,
            options: SupabaseClientOptions(
                db: SupabaseClientOptions.DatabaseOptions(
                    encoder: makeEncoder(),
                    decoder: makeDecoder()
                )
            )
        )
    }()

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = flexibleDate(from: raw) { return date }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unrecognized date: \(raw)")
        }
        return decoder
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    // Parses ISO8601 (with or without fractional seconds) and bare "yyyy-MM-dd".
    static func flexibleDate(from raw: String) -> Date? {
        if raw.count == 10, let d = dayFormatter.date(from: raw) { return d }
        if let d = isoFractional.date(from: raw) { return d }
        if let d = isoPlain.date(from: raw) { return d }
        return nil
    }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
}

extension Date {
    // "yyyy-MM-dd" in Central Time — the app's notion of "today" for trivia.
    static func triviaDayString(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = Config.timeZone
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}

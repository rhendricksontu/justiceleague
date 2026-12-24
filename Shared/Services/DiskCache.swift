import Foundation

// A tiny JSON disk cache in the Caches directory, used for cached-first-paint:
// a tab shows its last-known content instantly on open, then refreshes over the
// network. Encoder/decoder are symmetric, so Date/UUID fields round-trip cleanly.
enum DiskCache {
    private static func url(_ name: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name)
    }

    static func save<T: Encodable>(_ value: T, as name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url(name), options: .atomic)
    }

    static func load<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

import Foundation

// Supabase project connection for Better Half. This is a separate project from
// Justice League's, so the two groups' data never mix. The publishable key is a
// public client key (access is governed by Row Level Security); the secret /
// service_role key is never placed here.
enum Config {
    static let supabaseURL = URL(string: "https://wytyadbseoebundfsftw.supabase.co")!
    static let supabaseAnonKey = "sb_publishable_LO87wYFn69issM5EsLRxpg_FOou-bvx"

    // Days (Bible plan, prayer requests, meal weeks) roll over at midnight Central.
    static let privacyURL = URL(string: "https://justiceleagueok.com/betterhalf/privacy")!
    static let timeZone = TimeZone(identifier: "America/Chicago")!

    // Giphy API key for in-app GIF search.
    static let giphyKey = "fp0jxUH2qVWjr1rGC53bDX0RTqwxW64I"
    static var giphyConfigured: Bool { !giphyKey.isEmpty }
}

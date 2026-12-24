import SwiftUI

// MARK: - Link helpers

// Detects the first web (http/https) link in a message body, if any.
func firstWebLink(in text: String) -> URL? {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    else { return nil }
    let ns = text as NSString
    let match = detector.firstMatch(in: text, range: NSRange(location: 0, length: ns.length))
    guard let url = match?.url, let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https" else { return nil }
    return url
}

// True when the whole message is a single link, so the bubble can show only the
// preview card instead of the raw URL text.
func isBareLink(_ text: String) -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    else { return false }
    let ns = trimmed as NSString
    guard let m = detector.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) else { return false }
    return m.range.location == 0 && m.range.length == ns.length
}

// Turns raw URLs in a string into tappable, underlined link runs so SwiftUI's
// Text renders them as links (opened via the openURL environment).
func linkifiedText(_ text: String) -> AttributedString {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    else { return AttributedString(text) }
    let ns = text as NSString
    let matches = detector.matches(in: text, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return AttributedString(text) }

    var result = AttributedString()
    var cursor = 0
    for m in matches {
        if m.range.location > cursor {
            result += AttributedString(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
        }
        var linkRun = AttributedString(ns.substring(with: m.range))
        if let url = m.url {
            linkRun.link = url
            linkRun.underlineStyle = .single
        }
        result += linkRun
        cursor = m.range.location + m.range.length
    }
    if cursor < ns.length {
        result += AttributedString(ns.substring(from: cursor))
    }
    return result
}

// MARK: - Link metadata (Open Graph)

struct LinkMeta: Sendable, Codable {
    var title: String?
    var description: String?
    var imageURL: URL?
    var host: String
}

// Fetches and caches basic Open Graph metadata for a URL. Uses only Sendable
// values (String/URL/Data) so it plays nicely with strict concurrency. The cache
// is persisted to disk so previews render instantly on relaunch (and re-scroll)
// instead of re-fetching every URL.
actor LinkMetaStore {
    static let shared = LinkMetaStore()
    private var cache: [String: LinkMeta]

    private static let fileURL: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("link-previews.json")
    }()

    init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([String: LinkMeta].self, from: data) {
            cache = saved
        } else {
            cache = [:]
        }
    }

    func meta(for url: URL) async -> LinkMeta? {
        let key = url.absoluteString
        if let cached = cache[key] { return cached }
        let fetched = await Self.fetch(url)
        if let fetched {
            cache[key] = fetched   // only cache successes so failures retry
            persist()
        }
        return fetched
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: Self.fileURL, options: .atomic)
    }

    private static func fetch(_ url: URL) async -> LinkMeta? {
        // X/Twitter blocks scraping, so use its oEmbed endpoint for a text preview.
        if let host = url.host?.lowercased(),
           host == "x.com" || host == "twitter.com" || host.hasSuffix(".x.com") || host.hasSuffix(".twitter.com"),
           let meta = await fetchTweet(url) {
            return meta
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        // A crawler user-agent gets Open Graph / card tags from sites (like X)
        // that serve a JS-only page to a normal browser UA.
        req.setValue("facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)",
                     forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req) else { return nil }
        // Only parse HTML pages.
        if let mime = (response as? HTTPURLResponse)?.mimeType, !mime.contains("html") { return nil }

        let html = String(decoding: data.prefix(400_000), as: UTF8.self)
        let title = (ogTag(html, "og:title") ?? ogTag(html, "twitter:title") ?? htmlTitle(html))?.decodedHTMLEntities
        let description = (ogTag(html, "og:description") ?? ogTag(html, "twitter:description"))?.decodedHTMLEntities
        let imageStr = ogTag(html, "og:image") ?? ogTag(html, "twitter:image") ?? ogTag(html, "twitter:image:src")
        let image = imageStr.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        let host = (url.host ?? url.absoluteString).replacingOccurrences(of: "www.", with: "")
        // Nothing worth showing without at least a title, image, or description.
        guard title != nil || image != nil || description != nil else { return nil }
        return LinkMeta(title: title, description: description, imageURL: image, host: host)
    }

    // X posts via the public oEmbed endpoint: author + tweet text (no image, as
    // X no longer exposes post images to unauthenticated clients).
    private static func fetchTweet(_ url: URL) async -> LinkMeta? {
        guard var comps = URLComponents(string: "https://publish.twitter.com/oembed") else { return nil }
        comps.queryItems = [
            URLQueryItem(name: "url", value: url.absoluteString),
            URLQueryItem(name: "omit_script", value: "1"),
            URLQueryItem(name: "dnt", value: "true")
        ]
        guard let endpoint = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: endpoint),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        let author = json["author_name"] as? String
        let text = tweetText(from: json["html"] as? String ?? "")
        guard text != nil || author != nil else { return nil }
        let title = author.map { "\($0) on X" } ?? "Post on X"
        return LinkMeta(title: title, description: text, imageURL: nil, host: "x.com")
    }

    private static func tweetText(from oembedHTML: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "<p[^>]*>(.*?)</p>",
                                                options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let m = re.firstMatch(in: oembedHTML, range: NSRange(oembedHTML.startIndex..., in: oembedHTML)),
              let r = Range(m.range(at: 1), in: oembedHTML) else { return nil }
        var text = String(oembedHTML[r])
        text = text.replacingOccurrences(of: "<br ?/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text.decodedHTMLEntities.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func ogTag(_ html: String, _ property: String) -> String? {
        let patterns = [
            "<meta[^>]+(?:property|name)=[\"']\(property)[\"'][^>]+content=[\"']([^\"']*)[\"']",
            "<meta[^>]+content=[\"']([^\"']*)[\"'][^>]+(?:property|name)=[\"']\(property)[\"']"
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p, options: .caseInsensitive) else { continue }
            let range = NSRange(html.startIndex..., in: html)
            if let m = re.firstMatch(in: html, range: range), let r = Range(m.range(at: 1), in: html) {
                let value = String(html[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func htmlTitle(_ html: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "<title[^>]*>([^<]*)</title>", options: .caseInsensitive)
        else { return nil }
        let range = NSRange(html.startIndex..., in: html)
        guard let m = re.firstMatch(in: html, range: range), let r = Range(m.range(at: 1), in: html) else { return nil }
        let value = String(html[r]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

// MARK: - Preview card

// A tappable preview shown under a message that contains a link. It renders
// immediately from the URL (domain + a readable title) so a link is never left
// as a bare URL, then upgrades to a rich image/title/description card once the
// page metadata loads.
struct LinkPreviewCard: View {
    let url: URL
    @Environment(\.openURL) private var openURL
    @State private var meta: LinkMeta

    init(url: URL) {
        self.url = url
        let host = (url.host ?? url.absoluteString).replacingOccurrences(of: "www.", with: "")
        _meta = State(initialValue: LinkMeta(title: nil, description: nil, imageURL: nil, host: host))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let img = meta.imageURL {
                AsyncImage(url: img) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        Theme.surfaceHi
                    }
                }
                .frame(height: 130)
                .frame(maxWidth: .infinity)
                .clipped()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(displayTitle)
                    .font(Theme.label(14, weight: .bold))
                    .foregroundStyle(.black)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let desc = meta.description, !desc.isEmpty {
                    Text(desc)
                        .font(Theme.label(12, weight: .regular))
                        .foregroundStyle(Theme.textDim)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }
                Text(meta.host.uppercased())
                    .font(Theme.label(11, weight: .regular))
                    .foregroundStyle(Theme.textDim)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .frame(maxWidth: 240)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture { openURL(url) }
        .task(id: url) {
            if let fetched = await LinkMetaStore.shared.meta(for: url) { meta = fetched }
        }
    }

    // Real page title once loaded; otherwise a readable guess from the URL path.
    private var displayTitle: String {
        if let t = meta.title, !t.isEmpty { return t }
        let segments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if let slug = segments.last(where: { $0.rangeOfCharacter(from: .letters) != nil }) {
            let cleaned = slug
                .replacingOccurrences(of: ".html", with: "")
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
            if cleaned.count > 2 { return cleaned.capitalized }
        }
        return meta.host
    }
}

// Decodes the handful of HTML entities that commonly appear in titles.
extension String {
    var decodedHTMLEntities: String {
        var s = self
        let map = ["&amp;": "&", "&quot;": "\"", "&#39;": "'", "&apos;": "'",
                   "&lt;": "<", "&gt;": ">", "&nbsp;": " ", "&#x27;": "'", "&#x2F;": "/"]
        for (k, v) in map { s = s.replacingOccurrences(of: k, with: v) }
        return s
    }
}

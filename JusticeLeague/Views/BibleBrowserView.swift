import SwiftUI

// Free reading outside the plan: pick any book and chapter (extra reading, or looking
// up a cross-reference), page chapter to chapter, and pick up where you left off.

// MARK: - Canon

struct BibleBook: Identifiable, Hashable {
    let name: String       // "Psalms", "1 Corinthians"
    let code: String       // API.Bible / USFM code, e.g. "PSA"
    let chapters: Int
    let isNT: Bool
    var id: String { code }

    func title(_ chapter: Int) -> String { "\(code == "PSA" ? "Psalm" : name) \(chapter)" }
}

enum BibleCanon {
    static let books: [BibleBook] = {
        let ot: [(String, String, Int)] = [
            ("Genesis", "GEN", 50), ("Exodus", "EXO", 40), ("Leviticus", "LEV", 27),
            ("Numbers", "NUM", 36), ("Deuteronomy", "DEU", 34), ("Joshua", "JOS", 24),
            ("Judges", "JDG", 21), ("Ruth", "RUT", 4), ("1 Samuel", "1SA", 31),
            ("2 Samuel", "2SA", 24), ("1 Kings", "1KI", 22), ("2 Kings", "2KI", 25),
            ("1 Chronicles", "1CH", 29), ("2 Chronicles", "2CH", 36), ("Ezra", "EZR", 10),
            ("Nehemiah", "NEH", 13), ("Esther", "EST", 10), ("Job", "JOB", 42),
            ("Psalms", "PSA", 150), ("Proverbs", "PRO", 31), ("Ecclesiastes", "ECC", 12),
            ("Song of Solomon", "SNG", 8), ("Isaiah", "ISA", 66), ("Jeremiah", "JER", 52),
            ("Lamentations", "LAM", 5), ("Ezekiel", "EZK", 48), ("Daniel", "DAN", 12),
            ("Hosea", "HOS", 14), ("Joel", "JOL", 3), ("Amos", "AMO", 9),
            ("Obadiah", "OBA", 1), ("Jonah", "JON", 4), ("Micah", "MIC", 7),
            ("Nahum", "NAM", 3), ("Habakkuk", "HAB", 3), ("Zephaniah", "ZEP", 3),
            ("Haggai", "HAG", 2), ("Zechariah", "ZEC", 14), ("Malachi", "MAL", 4),
        ]
        let nt: [(String, String, Int)] = [
            ("Matthew", "MAT", 28), ("Mark", "MRK", 16), ("Luke", "LUK", 24),
            ("John", "JHN", 21), ("Acts", "ACT", 28), ("Romans", "ROM", 16),
            ("1 Corinthians", "1CO", 16), ("2 Corinthians", "2CO", 13), ("Galatians", "GAL", 6),
            ("Ephesians", "EPH", 6), ("Philippians", "PHP", 4), ("Colossians", "COL", 4),
            ("1 Thessalonians", "1TH", 5), ("2 Thessalonians", "2TH", 3), ("1 Timothy", "1TI", 6),
            ("2 Timothy", "2TI", 4), ("Titus", "TIT", 3), ("Philemon", "PHM", 1),
            ("Hebrews", "HEB", 13), ("James", "JAS", 5), ("1 Peter", "1PE", 5),
            ("2 Peter", "2PE", 3), ("1 John", "1JN", 5), ("2 John", "2JN", 1),
            ("3 John", "3JN", 1), ("Jude", "JUD", 1), ("Revelation", "REV", 22),
        ]
        return ot.map { BibleBook(name: $0.0, code: $0.1, chapters: $0.2, isNT: false) }
             + nt.map { BibleBook(name: $0.0, code: $0.1, chapters: $0.2, isNT: true) }
    }()

    static func book(_ code: String) -> BibleBook? { books.first { $0.code == code } }

    // "JHN.3" → (John, 3), validated against the chapter count.
    static func locate(_ chapterId: String) -> (book: BibleBook, chapter: Int)? {
        let parts = chapterId.split(separator: ".")
        guard parts.count == 2, let b = book(String(parts[0])), let n = Int(parts[1]),
              (1...b.chapters).contains(n) else { return nil }
        return (b, n)
    }

    static func title(_ chapterId: String) -> String {
        locate(chapterId).map { $0.book.title($0.chapter) } ?? chapterId
    }

    // Neighbouring chapter ids, crossing book boundaries (Malachi 4 → Matthew 1).
    static func previous(_ chapterId: String) -> String? {
        guard let (b, n) = locate(chapterId) else { return nil }
        if n > 1 { return "\(b.code).\(n - 1)" }
        guard let i = books.firstIndex(of: b), i > 0 else { return nil }
        let p = books[i - 1]
        return "\(p.code).\(p.chapters)"
    }
    static func next(_ chapterId: String) -> String? {
        guard let (b, n) = locate(chapterId) else { return nil }
        if n < b.chapters { return "\(b.code).\(n + 1)" }
        guard let i = books.firstIndex(of: b), i + 1 < books.count else { return nil }
        return "\(books[i + 1].code).1"
    }

    // Book names matching a search ("rom", "1 cor", "song").
    static func search(_ query: String) -> [BibleBook] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return books }
        return books.filter { $0.name.lowercased().contains(q) || $0.code.lowercased() == q }
    }

    // "John 3", "rom 8", "1 cor 13", "ps 23" → a chapter id to jump straight to.
    static func jump(_ query: String) -> String? {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard let r = q.range(of: #"^(.+?)\s+(\d{1,3})$"#, options: .regularExpression) else { return nil }
        let s = String(q[r])
        guard let space = s.lastIndex(of: " "), let n = Int(s[s.index(after: space)...]) else { return nil }
        let name = s[..<space].trimmingCharacters(in: .whitespaces)
        guard let b = books.first(where: { $0.name.lowercased().hasPrefix(name) })
                ?? books.first(where: { $0.name.lowercased().contains(name) }),
              (1...b.chapters).contains(n) else { return nil }
        return "\(b.code).\(n)"
    }
}

// MARK: - Browser

struct BibleBrowserView: View {
    var initialChapter: String? = nil
    @Environment(\.dismiss) private var dismiss
    @AppStorage("bible.lastChapter") private var lastChapter = ""
    @State private var path: [Route] = []
    @State private var query = ""
    @State private var otOpen = false
    @State private var ntOpen = false

    enum Route: Hashable {
        case book(String)       // book code
        case chapter(String)    // chapter id
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let id = BibleCanon.jump(query) {
                    Section {
                        NavigationLink(value: Route.chapter(id)) {
                            Label("Go to \(BibleCanon.title(id))", systemImage: "arrow.right.circle.fill")
                                .font(Theme.label(16, weight: .bold)).foregroundStyle(Theme.cyan)
                        }
                    }
                } else if query.isEmpty, BibleCanon.locate(lastChapter) != nil {
                    Section {
                        NavigationLink(value: Route.chapter(lastChapter)) {
                            Label("Continue: \(BibleCanon.title(lastChapter))", systemImage: "bookmark.fill")
                                .font(Theme.label(16, weight: .bold)).foregroundStyle(Theme.cyan)
                        }
                    }
                }

                let matches = BibleCanon.search(BibleCanon.jump(query) == nil ? query : "")
                let ot = matches.filter { !$0.isNT }, nt = matches.filter(\.isNT)
                // Collapsed by default; searching opens both so matches are never hidden.
                let searching = !query.trimmingCharacters(in: .whitespaces).isEmpty
                if !ot.isEmpty {
                    Section {
                        if searching || otOpen { ForEach(ot) { bookRow($0) } }
                    } header: {
                        testamentHeader("Old Testament", books: ot.count, isOpen: searching || otOpen) {
                            otOpen.toggle()
                        }
                    }
                }
                if !nt.isEmpty {
                    Section {
                        if searching || ntOpen { ForEach(nt) { bookRow($0) } }
                    } header: {
                        testamentHeader("New Testament", books: nt.count, isOpen: searching || ntOpen) {
                            ntOpen.toggle()
                        }
                    }
                }
                if matches.isEmpty && BibleCanon.jump(query) == nil {
                    Text("No book matches \"\(query)\".")
                        .font(Theme.label(14, weight: .regular)).foregroundStyle(Theme.textDim)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Book, or e.g. John 3")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .navigationTitle("Bible")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .book(let code):
                    if let b = BibleCanon.book(code) { BibleChapterGrid(book: b) }
                case .chapter(let id):
                    BibleChapterReader(chapterId: id)
                }
            }
        }
        .onAppear {
            if let id = initialChapter, BibleCanon.locate(id) != nil, path.isEmpty { path = [.chapter(id)] }
        }
    }

    // Tappable testament header: name, book count, chevron.
    private func testamentHeader(_ title: String, books: Int, isOpen: Bool,
                                 _ toggle: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { toggle() }
        } label: {
            HStack(spacing: 10) {
                Text(title.uppercased())
                    .font(Theme.label(13, weight: .bold)).tracking(1.5)
                    .foregroundStyle(.black)
                Spacer()
                Text("\(books) books")
                    .font(Theme.label(12, weight: .bold)).foregroundStyle(Theme.textDim)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textCase(nil)
        .accessibilityLabel("\(title), \(books) books")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
    }

    // One-chapter books (Obadiah, Philemon, 2–3 John, Jude) open straight to the text.
    private func bookRow(_ b: BibleBook) -> some View {
        NavigationLink(value: b.chapters == 1 ? Route.chapter("\(b.code).1") : Route.book(b.code)) {
            HStack {
                Text(b.name).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                Spacer()
                Text(b.chapters == 1 ? "1 chapter" : "\(b.chapters) chapters")
                    .font(Theme.label(12, weight: .regular)).foregroundStyle(Theme.textDim)
            }
        }
    }
}

// MARK: - Chapter grid

struct BibleChapterGrid: View {
    let book: BibleBook
    private let columns = [GridItem(.adaptive(minimum: 54), spacing: 10)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(1...book.chapters, id: \.self) { n in
                    NavigationLink(value: BibleBrowserView.Route.chapter("\(book.code).\(n)")) {
                        Text("\(n)")
                            .font(Theme.label(17, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(Theme.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(book.title(n))
                }
            }
            .padding(20)
        }
        .background(Theme.background)
        .navigationTitle(book.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Chapter reader

struct BibleChapterReader: View {
    @State var chapterId: String
    @AppStorage("bible.lastChapter") private var lastChapter = ""
    @State private var text: BibleTextResponse?
    @State private var failed = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(BibleCanon.title(chapterId))
                        .font(Theme.stencil(30)).foregroundStyle(Theme.ink)
                        .id("top")

                    if let text {
                        BibleScripture(text: text, showChapterTitles: false)
                    } else if failed {
                        Text("Couldn't load this chapter right now.")
                            .font(Theme.label(15, weight: .regular)).foregroundStyle(Theme.textDim)
                        Button("Try Again") { Task { await load() } }
                            .font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.cyan)
                    } else {
                        ProgressView().tint(Theme.cyan).frame(maxWidth: .infinity).padding(.top, 30)
                    }

                    pager(proxy)
                }
                .padding(20)
            }
            .background(Theme.background)
        }
        .navigationTitle(BibleCanon.title(chapterId))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: chapterId) {
            lastChapter = chapterId
            await load()
        }
    }

    private func load() async {
        failed = false
        text = nil
        do { text = try await BibleService.text(chapters: [chapterId]) }
        catch { failed = true }
    }

    private func pager(_ proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 10) {
            if let prev = BibleCanon.previous(chapterId) {
                pageButton("chevron.left", BibleCanon.title(prev), leading: true) { go(prev, proxy) }
            }
            if let next = BibleCanon.next(chapterId) {
                pageButton("chevron.right", BibleCanon.title(next), leading: false) { go(next, proxy) }
            }
        }
        .padding(.top, 8)
    }

    private func go(_ id: String, _ proxy: ScrollViewProxy) {
        chapterId = id
        proxy.scrollTo("top", anchor: .top)
    }

    private func pageButton(_ icon: String, _ title: String, leading: Bool,
                            _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 6) {
                if leading { Image(systemName: icon) }
                Text(title).lineLimit(1).minimumScaleFactor(0.8)
                if !leading { Image(systemName: icon) }
            }
            .font(Theme.label(14, weight: .bold))
            .foregroundStyle(Theme.cyan)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Theme.cyan.opacity(0.1))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(leading ? "Previous chapter, \(title)" : "Next chapter, \(title)")
    }
}

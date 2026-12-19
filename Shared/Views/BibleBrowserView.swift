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

    // Every chapter in order (GEN.1 … REV.22), for paging through the Bible.
    static let allChapterIds: [String] = books.flatMap { b in (1...b.chapters).map { "\(b.code).\($0)" } }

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
}

// MARK: - Browser

// Opens straight to the chapter you were last reading (Genesis 1 the first time).
// The chapter title in the top bar brings up the book and chapter list.
struct BibleBrowserView: View {
    var initialChapter: String? = nil
    @AppStorage("bible.lastChapter") private var lastChapter = ""

    var body: some View {
        NavigationStack {
            BibleChapterReader(chapterId: startChapter)
        }
    }

    private var startChapter: String {
        if let id = initialChapter, BibleCanon.locate(id) != nil { return id }
        if BibleCanon.locate(lastChapter) != nil { return lastChapter }
        return "GEN.1"
    }
}

// MARK: - Book and chapter list

// Books and chapters in one place: tap a book and its chapter numbers open right under
// it; tap a number to read. Opens from the chapter title in the reader.
struct BibleBookList: View {
    var current: String? = nil        // chapter being read: its book starts open, its number highlighted
    let onPick: (String) -> Void

    @State private var otOpen: Bool
    @State private var ntOpen: Bool
    @State private var openBook: String?
    private let columns = [GridItem(.adaptive(minimum: 48), spacing: 8)]

    init(current: String? = nil, onPick: @escaping (String) -> Void) {
        self.current = current
        self.onPick = onPick
        let book = current.flatMap { BibleCanon.locate($0)?.book }
        _otOpen = State(initialValue: book.map { !$0.isNT } ?? false)
        _ntOpen = State(initialValue: book?.isNT ?? false)
        _openBook = State(initialValue: book?.code)
    }

    var body: some View {
        ScrollViewReader { proxy in
            List {
                let ot = BibleCanon.books.filter { !$0.isNT }, nt = BibleCanon.books.filter(\.isNT)
                Section {
                    if otOpen { ForEach(ot) { bookRow($0) } }
                } header: {
                    testamentHeader("Old Testament", books: ot.count, isOpen: otOpen) { otOpen.toggle() }
                }
                Section {
                    if ntOpen { ForEach(nt) { bookRow($0) } }
                } header: {
                    testamentHeader("New Testament", books: nt.count, isOpen: ntOpen) { ntOpen.toggle() }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .task {
                // Picking from the reader: start at the book being read.
                guard let b = openBook else { return }
                try? await Task.sleep(for: .milliseconds(80))
                proxy.scrollTo(b, anchor: .top)
            }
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

    // A book row; tapping it opens its chapter numbers underneath. One-chapter books
    // (Obadiah, Philemon, 2 and 3 John, Jude) open straight to the text.
    @ViewBuilder private func bookRow(_ b: BibleBook) -> some View {
        let isOpen = openBook == b.code
        Button {
            if b.chapters == 1 { onPick("\(b.code).1") }
            else { withAnimation(.easeInOut(duration: 0.2)) { openBook = isOpen ? nil : b.code } }
        } label: {
            HStack {
                Text(b.name).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                Spacer()
                Text(b.chapters == 1 ? "1 chapter" : "\(b.chapters) chapters")
                    .font(Theme.label(12, weight: .regular)).foregroundStyle(Theme.textDim)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.textDim)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(b.code)
        .accessibilityValue(b.chapters == 1 ? "" : (isOpen ? "Expanded" : "Collapsed"))

        if isOpen {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(1...b.chapters, id: \.self) { n in chapterCell(b, n) }
            }
            .padding(.vertical, 4)
        }
    }

    private func chapterCell(_ b: BibleBook, _ n: Int) -> some View {
        let id = "\(b.code).\(n)"
        let isCurrent = id == current
        return Button { onPick(id) } label: {
            Text("\(n)")
                .font(Theme.label(16, weight: .bold))
                .foregroundStyle(isCurrent ? .white : .black)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(isCurrent ? Theme.accent : Theme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isCurrent ? Theme.accent : Theme.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(b.title(n))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

// MARK: - Chapter reader

// Pages through chapters like a book: swipe left for the next chapter, right for the
// previous one.
//
// No back arrow here: with pages that swipe sideways, a "<" reads as "previous chapter".
// The chapter title opens the book and chapter list. Swipe the sheet down to close the Bible.
struct BibleChapterReader: View {
    @State var chapterId: String
    @AppStorage("bible.lastChapter") private var lastChapter = ""
    @State private var showPicker = false

    var body: some View {
        TabView(selection: $chapterId) {
            ForEach(BibleCanon.allChapterIds, id: \.self) { id in
                BibleChapterPage(chapterId: id)
                    .tag(id)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .background(Theme.background)
        .navigationTitle(BibleCanon.title(chapterId))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button { showPicker = true } label: {
                    HStack(spacing: 4) {
                        Text(BibleCanon.title(chapterId))
                            .font(Theme.label(16, weight: .bold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .foregroundStyle(Theme.ink)
                }
                .accessibilityLabel("\(BibleCanon.title(chapterId)), choose book and chapter")
            }
        }
        .sheet(isPresented: $showPicker) {
            NavigationStack {
                BibleBookList(current: chapterId) { id in
                    chapterId = id
                    showPicker = false
                }
                .navigationTitle("Books")
                .navigationBarTitleDisplayMode(.inline)
            }
            // 95% height, no buttons: swipe down to close.
            .presentationDetents([.fraction(0.95)])
            .presentationDragIndicator(.visible)
            .presentationContentInteraction(.scrolls)
        }
        .onChange(of: chapterId, initial: true) { _, id in lastChapter = id }
        #if DEBUG
        .task {   // Dev checks: BIBLE_PAGE_NEXT=1 turns one page forward; BIBLE_PICKER=1 opens the list.
            let env = ProcessInfo.processInfo.environment
            if env["BIBLE_PICKER"] != nil {
                try? await Task.sleep(for: .seconds(2))
                showPicker = true
            }
            guard env["BIBLE_PAGE_NEXT"] != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if let next = BibleCanon.next(chapterId) {
                withAnimation(.easeInOut(duration: 0.3)) { chapterId = next }
            }
        }
        #endif
    }
}

// One chapter of text. Swipe left or right to turn the page.
struct BibleChapterPage: View {
    let chapterId: String
    @State private var text: BibleTextResponse?
    @State private var failed = false

    var body: some View {
        ScrollView {
            // No heading here: the chapter title button in the top bar already names it.
            VStack(alignment: .leading, spacing: 18) {
                if let text {
                    BibleScripture(text: text, showChapterTitles: false)
                } else if failed {
                    Text("Couldn't load this chapter right now.")
                        .font(Theme.label(15, weight: .regular)).foregroundStyle(Theme.textDim)
                    Button("Try Again") { Task { await load() } }
                        .font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.accent)
                } else {
                    ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 30)
                }
            }
            // Text sits right under the top bar (the first block brings its own small gap).
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .background(Theme.background)
        .task {
            await load()
            // Get the neighbouring chapters ready so the next page turn is instant.
            let neighbours = [BibleCanon.next(chapterId), BibleCanon.previous(chapterId)].compactMap { $0 }
            await BibleService.prefetch(chapters: neighbours)
        }
    }

    private func load() async {
        guard text == nil else { return }
        failed = false
        do { text = try await BibleService.text(chapters: [chapterId]) }
        catch { failed = true }
    }
}

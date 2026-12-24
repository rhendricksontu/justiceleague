import SwiftUI

@MainActor @Observable
final class SignupsModel {
    var sheets: [SignupSheet] = []
    var loading = true
    var errorText: String?

    // Open sheets, soonest date first (undated ones after, newest first).
    var open: [SignupSheet] {
        sheets.filter { !$0.isPast }.sorted { a, b in
            switch (Self.nextDate(a), Self.nextDate(b)) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return (a.createdAt ?? .distantPast) > (b.createdAt ?? .distantPast)
            }
        }
    }
    var past: [SignupSheet] {
        sheets.filter(\.isPast).sorted { ($0.dates.last ?? .distantPast) > ($1.dates.last ?? .distantPast) }
    }

    private static func nextDate(_ s: SignupSheet) -> Date? {
        s.dates.first { $0 >= SignupDate.startOfToday } ?? s.dates.last
    }

    func load() async {
        do {
            sheets = try await SignupService.all()
            errorText = nil
        } catch {
            errorText = "Couldn't load sign-ups. Pull to try again."
        }
        loading = false
    }
}

// The Sign-Ups tab: meal trains, events and anything else where the group
// coordinates who does what and who brings what.
struct SignupsView: View {
    // A sheet id to open (set when a Better Halves chat sign-up card is tapped); consumed once handled.
    @Binding var openSheet: UUID?
    var onOpenEvent: (UUID) -> Void = { _ in }
    @Environment(AppState.self) private var app
    @State private var model = SignupsModel()
    @State private var adding: SignupKind?      // the editor, opened for a new sheet of this kind
    @State private var opened: SignupSheet?
    @State private var showPast = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    content.padding(.horizontal, 20).padding(.vertical, 12)
                }
                .refreshable { await model.load() }
            }
            .reservesTabBar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle("Sign-Ups", size: 20) }
                BareToolbarItem(.topBarTrailing) {
                    Button { adding = .mealTrain } label: { BarIcon("plus") }
                        .accessibilityLabel("Post a sign-up")
                }
            }
            .navigationDestination(for: SignupSheet.self) { s in
                SignupDetailView(sheet: s, onChanged: { Task { await model.load() } },
                                 onOpenEvent: onOpenEvent)
            }
            .task { await model.load() }
            #if DEBUG
            .task {   // Dev shortcut: OPEN_SIGNUP=<uuid> opens that sign-up.
                if let s = ProcessInfo.processInfo.environment["OPEN_SIGNUP"], let id = UUID(uuidString: s) {
                    openSheet = id
                }
                if let k = ProcessInfo.processInfo.environment["NEW_SIGNUP"] {
                    adding = SignupKind(rawValue: k) ?? .mealTrain
                }
            }
            #endif
            // Fetch just that sheet (with a couple of retries, since this can fire
            // while the tab is still appearing and the list is mid-load).
            .onChange(of: openSheet, initial: true) { _, id in
                guard let id else { return }
                openSheet = nil
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    for _ in 0..<3 {
                        if let s = try? await SignupService.sheet(id) { opened = s; break }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
            }
            .sheet(item: $opened) { s in
                NavigationStack {
                    SignupDetailView(sheet: s, onChanged: { Task { await model.load() } },
                                     onOpenEvent: { id in opened = nil; onOpenEvent(id) })
                }
                .flyUpSheet()
            }
            .sheet(item: $adding) { kind in
                SignupEditorSheet(sheet: nil, initialKind: kind) { Task { await model.load() } }
                    .flyUpSheet()
            }
        }
    }

    @ViewBuilder private var content: some View {
        if model.loading {
            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 40)
        } else if let e = model.errorText {
            Text(e).font(Theme.label(14)).foregroundStyle(Theme.warning)
        } else if model.sheets.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "list.clipboard").font(.system(size: 36)).foregroundStyle(Theme.accent)
                Text("No sign-ups yet.").font(Theme.stencil(20)).foregroundStyle(Theme.ink)
                Text("Tap + to start a meal train or plan who brings what to an event.")
                    .font(Theme.label(14)).foregroundStyle(Theme.textDim).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.top, 50)
        } else {
            LazyVStack(alignment: .leading, spacing: 10) {
                if model.open.isEmpty {
                    Text("Nothing open right now. Tap + to post a sign-up.")
                        .font(Theme.label(14)).foregroundStyle(Theme.textDim).padding(.vertical, 8)
                }
                ForEach(model.open) { s in
                    NavigationLink(value: s) { SignupCard(sheet: s, me: app.currentMember?.id) }
                        .buttonStyle(.plain)
                }
                if !model.past.isEmpty {
                    Button { withAnimation { showPast.toggle() } } label: {
                        HStack {
                            Text("PAST (\(model.past.count))").font(Theme.label(12, weight: .bold)).tracking(1.5)
                            Spacer()
                            Image(systemName: showPast ? "chevron.up" : "chevron.down").font(.system(size: 12, weight: .bold))
                        }
                        .foregroundStyle(Theme.textDim).padding(.top, 14).padding(.bottom, 2)
                    }
                    .buttonStyle(.plain)
                    if showPast {
                        ForEach(model.past) { s in
                            NavigationLink(value: s) { SignupCard(sheet: s, me: app.currentMember?.id).opacity(0.7) }
                                .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}

struct SignupCard: View {
    let sheet: SignupSheet
    let me: UUID?
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SignupKindTile(kind: sheet.kind, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(sheet.title).font(Theme.label(16, weight: .semibold)).foregroundStyle(Theme.ink)
                    .lineLimit(2).multilineTextAlignment(.leading)
                Text([sheet.kind.title, sheet.dateLine].compactMap { $0 }.joined(separator: ", "))
                    .font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.highlight).lineLimit(2)
                HStack(spacing: 8) {
                    Text(spotsLine).font(Theme.label(13)).foregroundStyle(Theme.textDim).lineLimit(1)
                    if sheet.isSignedUp(me) {
                        Text("You're in").font(Theme.label(11, weight: .bold))
                            .foregroundStyle(Theme.onAccent)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Theme.accent, in: Capsule())
                    }
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.textDim)
                .padding(.top, 4)
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
    }

    private var spotsLine: String {
        let open = sheet.totalSpots - sheet.filledSpots
        if open <= 0 { return "All spots filled" }
        return "\(open) of \(sheet.totalSpots) spot\(sheet.totalSpots == 1 ? "" : "s") open"
    }
}

struct SignupKindTile: View {
    let kind: SignupKind
    let size: CGFloat
    var body: some View {
        ZStack {
            Theme.surfaceHi
            Image(systemName: kind.icon).font(.system(size: size * 0.4)).foregroundStyle(Theme.accentDeep)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Detail

struct SignupDetailView: View {
    @State var sheet: SignupSheet
    var onChanged: () -> Void
    // Opens the linked calendar event; nil when already shown from that event.
    var onOpenEvent: ((UUID) -> Void)? = nil
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var noteTarget: NoteTarget?
    @State private var noteText = ""
    @State private var working: UUID?          // slot being changed
    @State private var errorText: String?

    private enum NoteTarget: Identifiable {
        case join(SignupSlot), edit(SignupClaim)
        var id: UUID { switch self { case .join(let s): s.id; case .edit(let c): c.id } }
    }

    private var me: UUID? { app.currentMember?.id }
    private var canManage: Bool { sheet.memberId == me || app.currentMember?.isAdmin == true }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let d = sheet.details?.trimmed, !d.isEmpty {
                    Text(d)
                        .font(Theme.label(16, weight: .regular)).foregroundStyle(Theme.ink)
                        .lineSpacing(4).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
                }
                if let errorText {
                    Text(errorText).font(Theme.label(14)).foregroundStyle(Theme.warning)
                }
                Text(sectionTitle)
                    .font(Theme.label(12, weight: .bold)).tracking(1.5).foregroundStyle(Theme.textDim)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(sheet.daySections) { sec in
                        if let d = sec.date {
                            Text(SignupDate.dayHeader(d))
                                .font(Theme.stencil(19)).foregroundStyle(Theme.ink)
                                .padding(.top, sec.id == sheet.daySections.first?.id ? 0 : 10)
                                .opacity(d < SignupDate.startOfToday ? 0.6 : 1)
                        }
                        ForEach(sec.slots) { slot in slotCard(slot) }
                    }
                }
            }
            .padding(20)
            .padding(.bottom, 20)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await reload() }
        .toolbar {
            if canManage {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") { editing = true }.foregroundStyle(Theme.accent)
                }
            }
        }
        .sheet(isPresented: $editing) {
            SignupEditorSheet(sheet: sheet, onSaved: { Task { await reload() } },
                              onDeleted: { onChanged(); dismiss() })
                .flyUpSheet()
        }
        .alert(noteTarget.map { if case .join = $0 { "Sign Up" } else { "Edit Your Note" } } ?? "",
               isPresented: Binding(get: { noteTarget != nil }, set: { if !$0 { noteTarget = nil } }),
               presenting: noteTarget) { target in
            TextField(sheet.kind == .shifts ? "Note (optional)" : "What are you bringing? (optional)", text: $noteText)
            Button(isJoin(target) ? "Sign Up" : "Save") { submit(target) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text(isJoin(target) ? (sheet.kind == .shifts ? "Add a note if you like." : "Add a note so everyone knows what you're bringing.") : "")
        }
    }

    private var sectionTitle: String {
        switch sheet.kind {
        case .mealTrain: "MEALS"
        case .shifts:    "TIME SLOTS"
        case .event:     "WHAT'S NEEDED"
        }
    }

    private func isJoin(_ t: NoteTarget) -> Bool { if case .join = t { true } else { false } }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(sheet.kind.title, systemImage: sheet.kind.icon)
                .font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.highlight)
            Text(sheet.title).font(Theme.stencil(30)).foregroundStyle(Theme.ink)
            if let line = sheet.dateLine {
                Label(line, systemImage: "calendar").font(Theme.label(15)).foregroundStyle(Theme.ink)
            }
            if let loc = sheet.location?.trimmed, !loc.isEmpty {
                Label(loc, systemImage: "mappin.and.ellipse").font(Theme.label(15)).foregroundStyle(Theme.ink)
                    .textSelection(.enabled)
            }
            if let ev = sheet.calendarEvent {
                let text = Label("On the calendar: \(ev.title)", systemImage: "calendar.badge.checkmark")
                    .font(Theme.label(15, weight: .semibold)).multilineTextAlignment(.leading)
                if let onOpenEvent {
                    Button { onOpenEvent(ev.id) } label: {
                        HStack(spacing: 4) {
                            text
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                        }
                        .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                } else {
                    text.foregroundStyle(Theme.ink)
                }
            }
            HStack(spacing: 8) {
                AvatarBadge(avatar: Avatars.find(sheet.avatar), size: 28, memberId: sheet.memberId)
                Text("Organized by \(sheet.name)").font(Theme.label(14)).foregroundStyle(Theme.textDim)
            }
        }
    }

    private func slotCard(_ slot: SignupSlot) -> some View {
        let mine = slot.claim(by: me)
        let past = slot.date.map { $0 < SignupDate.startOfToday } ?? false
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    if let t = slot.timeLine {
                        Text(t).font(Theme.label(16, weight: .bold)).foregroundStyle(Theme.ink)
                        Text(slot.label).font(Theme.label(14)).foregroundStyle(Theme.textDim)
                    } else {
                        Text(slot.label).font(Theme.label(16, weight: .bold)).foregroundStyle(Theme.ink)
                    }
                }
                Spacer()
                Text(slot.capacity == 1 ? (slot.isFull ? "Taken" : "Open")
                                        : "\(min(slot.claims.count, slot.capacity)) of \(slot.capacity)")
                    .font(Theme.label(12, weight: .bold))
                    .foregroundStyle(slot.isFull ? Theme.textDim : Theme.onAccent)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(slot.isFull ? Theme.surfaceHi : Theme.accent, in: Capsule())
            }

            ForEach(slot.orderedClaims) { c in
                HStack(alignment: .top, spacing: 10) {
                    AvatarBadge(avatar: Avatars.find(c.avatar), size: 28, memberId: c.memberId)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.memberId == me ? "\(c.name) (you)" : c.name)
                            .font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.ink)
                        if let n = c.trimmedNote {
                            Text(n).font(Theme.label(14)).foregroundStyle(Theme.textDim)
                        }
                    }
                    Spacer(minLength: 0)
                    if canManage && c.memberId != me {
                        Menu {
                            Button("Remove \(c.name)", role: .destructive) { remove(c, slot: slot.id) }
                        } label: {
                            Image(systemName: "ellipsis").font(.system(size: 15, weight: .bold))
                                .foregroundStyle(Theme.textDim).frame(width: 30, height: 28)
                        }
                        .accessibilityLabel("Options for \(c.name)")
                    }
                }
            }

            if working == slot.id {
                ProgressView().tint(Theme.accent).frame(maxWidth: .infinity)
            } else if let mine {
                HStack(spacing: 18) {
                    Button(mine.trimmedNote == nil ? "Add a Note" : "Edit Note") {
                        noteText = mine.note ?? ""; noteTarget = .edit(mine)
                    }
                    .foregroundStyle(Theme.accent)
                    Button("Remove Me") { remove(mine, slot: slot.id) }
                        .foregroundStyle(Theme.warning)
                }
                .font(Theme.label(14, weight: .semibold))
            } else if !slot.isFull && !past {
                Button {
                    noteText = ""; noteTarget = .join(slot)
                } label: {
                    Label("Sign Up", systemImage: "hand.raised.fill")
                        .font(Theme.label(15, weight: .semibold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(Theme.action, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
        .opacity(past ? 0.6 : 1)
    }

    private func submit(_ target: NoteTarget) {
        guard let me else { return }
        let note = noteText.trimmed.isEmpty ? nil : noteText.trimmed
        let slotId: UUID = switch target { case .join(let s): s.id; case .edit(let c): c.slotId }
        working = slotId; errorText = nil
        Task {
            do {
                switch target {
                case .join(let s): try await SignupService.claim(slot: s.id, member: me, note: note)
                case .edit(let c): try await SignupService.updateNote(claim: c.id, note: note)
                }
            } catch SignupError.full {
                errorText = "Someone just took that spot."
            } catch {
                errorText = "Couldn't save. Try again."
            }
            await reload()
            working = nil
        }
    }

    private func remove(_ claim: SignupClaim, slot: UUID) {
        working = slot; errorText = nil
        Task {
            do { try await SignupService.remove(claim: claim.id) }
            catch { errorText = "Couldn't remove. Try again." }
            await reload()
            working = nil
        }
    }

    private func reload() async {
        if let fresh = try? await SignupService.sheet(sheet.id) { sheet = fresh }
        onChanged()
    }
}

// MARK: - Editor

struct SignupEditorSheet: View {
    let sheet: SignupSheet?
    var onSaved: () -> Void
    var onDeleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kind: SignupKind
    @State private var title: String
    @State private var details: String
    @State private var location: String
    // Meal train / time slots: which days.
    @State private var multiDay: Bool
    @State private var day: Date
    @State private var fromDay: Date
    @State private var toDay: Date
    @State private var weekdays: Set<Int>          // Calendar weekday numbers, 1 = Sunday
    // The spots repeated on each of those days.
    @State private var mealSlots: [SlotDraft]
    @State private var shiftSlots: [SlotDraft]
    // Event: when it happens, and what's needed.
    @State private var hasDate: Bool
    @State private var eventDate: Date
    @State private var hasTime: Bool
    @State private var eventStart: Date
    @State private var hasEnd: Bool
    @State private var eventEnd: Date
    @State private var items: [ItemDraft]
    // Linked calendar event (optional), and the upcoming events to pick from.
    @State private var eventId: UUID?
    @State private var eventTitle: String?
    @State private var calendarEvents: [CalEvent] = []
    @State private var addToCalendar: Bool      // create a calendar event for it on save
    // Form flow: which text field has the keyboard, and which inline picker is open.
    enum Field: Hashable { case title, location, slot(UUID), item(UUID) }
    @FocusState private var focus: Field?
    @State private var openPicker: String?
    @State private var working = false
    @State private var confirmDelete = false
    @State private var confirmDrop: Int?        // sign-ups that saving would remove
    @State private var errorText: String?

    static let maxDays = 62
    static let maxSlots = 400

    // A spot repeated on each day: "Dinner", or "9:00 to 11:00 AM" with 2 spots.
    // slotIds remembers the existing spot for each day so edits keep sign-ups.
    struct SlotDraft: Identifiable {
        let id = UUID()
        var label: String
        var hasTime: Bool
        var start: Date
        var end: Date
        var capacity: Int
        var slotIds: [String: UUID] = [:]
        var claimed: [String: Int] = [:]
        var maxClaimed: Int { claimed.values.max() ?? 0 }
    }

    struct ItemDraft: Identifiable {
        let id = UUID()
        var slotId: UUID?
        var label: String
        var capacity: Int
        var claimed: Int
    }

    static func defaultMeal() -> SlotDraft {
        SlotDraft(label: "Dinner", hasTime: false, start: SignupTime.date(nil, default: 17 * 60),
                  end: SignupTime.date(nil, default: 18 * 60), capacity: 1)
    }
    static func defaultShift(after prev: SlotDraft? = nil) -> SlotDraft {
        let startM = prev.map { SignupTime.minutes(SignupTime.key($0.end)) ?? 9 * 60 } ?? 9 * 60
        let len = prev.map { max(30, (SignupTime.minutes(SignupTime.key($0.end)) ?? 0) - (SignupTime.minutes(SignupTime.key($0.start)) ?? 0)) } ?? 120
        return SlotDraft(label: prev?.label ?? "", hasTime: true,
                         start: SignupTime.date(nil, default: min(startM, 23 * 60)),
                         end: SignupTime.date(nil, default: min(startM + len, 23 * 60 + 59)),
                         capacity: prev?.capacity ?? 2)
    }

    // linkTo starts a new sign-up from a calendar event: linked, and filled in
    // with the event's title, place, day and time.
    init(sheet: SignupSheet?, initialKind: SignupKind = .mealTrain, linkTo: Occurrence? = nil,
         onSaved: @escaping () -> Void, onDeleted: @escaping () -> Void = {}) {
        self.sheet = sheet; self.onSaved = onSaved; self.onDeleted = onDeleted
        let k = sheet?.kind ?? (linkTo != nil ? .event : initialKind)
        _eventId = State(initialValue: sheet?.eventId ?? linkTo?.event.id)
        _eventTitle = State(initialValue: sheet?.calendarEvent?.title ?? linkTo?.event.title)
        _addToCalendar = State(initialValue: sheet == nil && linkTo == nil)
        let today = SignupDate.startOfToday
        _kind = State(initialValue: k)
        _title = State(initialValue: sheet?.title ?? "")
        _details = State(initialValue: sheet?.details ?? "")
        _location = State(initialValue: sheet?.location ?? "")

        // Days and repeating spots, rebuilt from an existing meal train / time slots sheet.
        var multi = false, one = today, from = today
        var to = Calendar.current.date(byAdding: .day, value: 6, to: today) ?? today
        var wds: Set<Int> = Set(1...7)
        var drafts: [SlotDraft] = []
        if let sheet, k.usesDays {
            let sections = sheet.daySections.filter { $0.date != nil }
            let dates = sections.compactMap(\.date)
            if dates.count == 1 { one = dates[0] }
            if dates.count > 1, let f = dates.first, let l = dates.last {
                multi = true; from = f; to = l
                wds = Set(dates.map { Calendar.current.component(.weekday, from: $0) })
            }
            if let first = sections.first {
                drafts = first.slots.map { s in
                    SlotDraft(label: s.label, hasTime: s.startTime != nil,
                              start: SignupTime.date(s.startTime, default: 17 * 60),
                              end: SignupTime.date(s.endTime ?? s.startTime, default: 18 * 60),
                              capacity: s.capacity)
                }
                for sec in sections {
                    for (i, s) in sec.slots.enumerated() where i < drafts.count {
                        drafts[i].slotIds[sec.id] = s.id
                        drafts[i].claimed[sec.id] = s.claims.count
                    }
                }
            }
        }
        _multiDay = State(initialValue: multi)
        _day = State(initialValue: one)
        _fromDay = State(initialValue: from)
        _toDay = State(initialValue: to)
        _weekdays = State(initialValue: wds)
        _mealSlots = State(initialValue: k == .mealTrain && !drafts.isEmpty ? drafts : [Self.defaultMeal()])
        _shiftSlots = State(initialValue: k == .shifts && !drafts.isEmpty ? drafts : [Self.defaultShift()])

        let ed = sheet?.eventDate.flatMap(SignupDate.parse)
        _hasDate = State(initialValue: sheet == nil ? true : ed != nil)
        _eventDate = State(initialValue: ed ?? today)
        _hasTime = State(initialValue: sheet == nil ? true : sheet?.eventTime != nil)
        _eventStart = State(initialValue: SignupTime.date(sheet?.eventTime, default: 12 * 60))
        _hasEnd = State(initialValue: sheet?.eventEndTime != nil)
        _eventEnd = State(initialValue: SignupTime.date(sheet?.eventEndTime, default: 14 * 60))
        let slots = sheet?.orderedSlots ?? []
        _items = State(initialValue: k == .event && !slots.isEmpty
            ? slots.map { ItemDraft(slotId: $0.id, label: $0.label, capacity: $0.capacity, claimed: $0.claims.count) }
            : [ItemDraft(label: "", capacity: 1, claimed: 0)])

        if sheet == nil, let occ = linkTo {
            let f = Self.prefill(occ.event, start: occ.start, end: occ.end)
            _title = State(initialValue: occ.event.title)
            _location = State(initialValue: occ.event.location ?? "")
            _eventDate = State(initialValue: f.day)
            _eventStart = State(initialValue: f.start)
            _hasEnd = State(initialValue: f.end != nil)
            if let e = f.end { _eventEnd = State(initialValue: e) }
        }
    }

    // A calendar event's day and times, as the editor's local day and time pickers.
    private static func prefill(_ ev: CalEvent, start: Date, end: Date) -> (day: Date, start: Date, end: Date?) {
        let c = CalFmt.central
        let d = c.dateComponents([.year, .month, .day, .hour, .minute], from: start)
        let e = c.dateComponents([.hour, .minute], from: end)
        let day = Calendar.current.date(from: DateComponents(year: d.year, month: d.month, day: d.day)) ?? SignupDate.startOfToday
        let s = SignupTime.date(nil, default: (d.hour ?? 12) * 60 + (d.minute ?? 0))
        let endM = (e.hour ?? 0) * 60 + (e.minute ?? 0)
        let sameDay = c.isDate(start, inSameDayAs: end)
        return (day, s, sameDay && end > start ? SignupTime.date(nil, default: endM) : nil)
    }

    // Events worth linking: anything still ahead (repeating ones until they end),
    // plus whatever this sheet is already linked to.
    private var linkableEvents: [CalEvent] {
        let today = SignupDate.startOfToday
        return calendarEvents.filter { ev in
            if ev.id == eventId { return true }
            if ev.recurrence == .none { return ev.endsAt >= today }
            return ev.recurrenceUntil.map { $0 >= today } ?? true
        }
        .sorted { $0.startsAt < $1.startsAt }
    }

    private func eventChoiceLabel(_ ev: CalEvent) -> String {
        ev.recurrence == .none ? "\(ev.title), \(CalFmt.shortDate(ev.startsAt))" : "\(ev.title), \(ev.recurrence.label.lowercased())"
    }

    private func link(_ ev: CalEvent?) {
        eventId = ev?.id; eventTitle = ev?.title
        guard let ev else { return }
        if title.trimmed.isEmpty { title = ev.title }
        if location.trimmed.isEmpty { location = ev.location ?? "" }
        // A one-time event fills in the sign-up's day and time.
        if kind == .event, ev.recurrence == .none {
            let f = Self.prefill(ev, start: ev.startsAt, end: ev.endsAt)
            hasDate = true; eventDate = f.day; hasTime = true; eventStart = f.start
            hasEnd = f.end != nil
            if let e = f.end { eventEnd = e }
        }
    }

    // A calendar day and time (in the group's time zone) from a "yyyy-MM-dd" key and minutes.
    private func calendarDate(_ key: String, _ minutes: Int) -> Date? {
        guard let d = SignupDate.parse(key) else { return nil }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return CalFmt.central.date(from: DateComponents(year: c.year, month: c.month, day: c.day,
                                                        hour: minutes / 60, minute: minutes % 60))
    }

    // What "Add to the calendar" would create: the event's day and time, or a meal
    // train / time slots sheet's first day through its last, using the spots' times
    // (dinnertime for untimed meals). Nil until there's a day (and, for an event, a time).
    private var calendarRange: (start: Date, end: Date)? {
        let mins = { (d: Date) in SignupTime.minutes(SignupTime.key(d)) ?? 0 }
        let first: String, last: String
        var startM: Int, endM: Int
        if kind == .event {
            guard hasDate, hasTime else { return nil }
            first = SignupDate.key(eventDate); last = first
            startM = mins(eventStart)
            endM = hasEnd && mins(eventEnd) > startM ? mins(eventEnd) : min(startM + 120, 23 * 60 + 59)
        } else {
            let keys = dayKeys.sorted()
            guard let f = keys.first, let l = keys.last else { return nil }
            first = f; last = l
            let timed = repeating.wrappedValue.filter { $0.hasTime || kind == .shifts }
            if timed.isEmpty {
                startM = 17 * 60; endM = 19 * 60
            } else {
                startM = timed.map { mins($0.start) }.min() ?? 9 * 60
                endM = timed.map { max(mins($0.end), mins($0.start) + 60) }.max() ?? startM + 60
            }
            endM = min(endM, 23 * 60 + 59)
        }
        if first == last, endM <= startM { endM = min(startM + 60, 23 * 60 + 59) }
        guard let s = calendarDate(first, startM), let e = calendarDate(last, endM), e > s else { return nil }
        return (s, e)
    }

    private var calendarSummary: String {
        guard let r = calendarRange else {
            return kind == .event ? "Set a day and time to add it to the calendar." : "Pick the days to add it to the calendar."
        }
        if CalFmt.central.isDate(r.start, inSameDayAs: r.end) {
            return "Adds \(CalFmt.shortDate(r.start)), \(CalFmt.time(r.start)) to \(CalFmt.time(r.end)) to the calendar."
        }
        return "Adds \(CalFmt.shortDate(r.start)), \(CalFmt.time(r.start)) to \(CalFmt.shortDate(r.end)), \(CalFmt.time(r.end)) to the calendar."
    }

    @ViewBuilder private var calendarField: some View {
        fieldLabel("CALENDAR")
        if eventId == nil {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $addToCalendar.animation()) {
                    Text("Add to the calendar").font(Theme.label(16)).foregroundStyle(Theme.ink)
                }
                .tint(Theme.accent)
                if addToCalendar {
                    Text(calendarSummary).font(Theme.label(13))
                        .foregroundStyle(calendarRange == nil ? Theme.warning : Theme.textDim)
                }
            }
            .modifier(SignupField())
        }
        if eventId != nil || !addToCalendar {
            Menu {
                Button("None") { link(nil) }
                ForEach(linkableEvents) { ev in
                    Button(eventChoiceLabel(ev)) { link(ev) }
                }
            } label: {
                HStack {
                    Image(systemName: "calendar").foregroundStyle(Theme.accent)
                    Text(eventTitle ?? "Or link an event already on the calendar")
                        .font(Theme.label(16)).foregroundStyle(eventTitle == nil ? Theme.textDim : Theme.ink)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textDim)
                }
                .modifier(SignupField())
            }
            if eventId != nil {
                Text("Linked, so the sign-up and the event each show the other.")
                    .font(Theme.label(13)).foregroundStyle(Theme.textDim)
            }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        fieldLabel("WHAT KIND")
                        Picker("Kind", selection: $kind) {
                            ForEach(SignupKind.allCases) { Text($0.pickerTitle).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Text(kindHint).font(Theme.label(13)).foregroundStyle(Theme.textDim)

                        fieldLabel("TITLE")
                        TextField(titlePlaceholder, text: $title)
                            .textInputAutocapitalization(.words)
                            .formField(Field.title, focus: $focus, order: fieldOrder)
                            .modifier(SignupField())

                        fieldLabel("DETAILS (OPTIONAL)")
                        CursorStableTextEditor(text: $details, size: 16, weight: .regular)
                            .frame(minHeight: 100).modifier(SignupField())
                            .overlay(alignment: .topLeading) {
                                if details.isEmpty {
                                    Text(detailsPlaceholder).font(Theme.label(16, weight: .regular))
                                        .foregroundStyle(Theme.textDim.opacity(0.7))
                                        .padding(14).allowsHitTesting(false)
                                }
                            }

                        fieldLabel(kind == .mealTrain ? "DROP-OFF ADDRESS (OPTIONAL)" : "LOCATION (OPTIONAL)")
                        TextField(kind == .mealTrain ? "Where meals should go" : "Where it is", text: $location)
                            .textContentType(.fullStreetAddress)
                            .autocorrectionDisabled()
                            .formField(Field.location, focus: $focus, order: fieldOrder)
                            .modifier(SignupField())

                        calendarField

                        if kind.usesDays {
                            dayFields
                            repeatingSlotFields
                        } else {
                            eventFields
                            itemFields
                        }

                        if let errorText {
                            Text(errorText).font(Theme.label(14)).foregroundStyle(Theme.warning)
                        }

                        Button { save(confirmed: false) } label: {
                            if working { ProgressView().tint(Theme.onPrimary) } else { Text(sheet == nil ? "POST SIGN-UP" : "SAVE CHANGES") }
                        }
                        .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                        .disabled(working || !canSave)
                        .opacity(canSave ? 1 : 0.5)

                        if sheet != nil {
                            Button(role: .destructive) { confirmDelete = true } label: { Text("Delete Sign-Up") }
                                .font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.warning)
                                .frame(maxWidth: .infinity).disabled(working)
                        }
                    }
                    .padding(20)
                    Color.clear.frame(height: 1).id("bottom")
                }
                .scrollDismissesKeyboard(.interactively)
                .formRevealsPickers(openPicker, proxy: proxy)
                .formClosesPickerOnFocus(focus, open: $openPicker)
                .task { calendarEvents = (try? await GroupService.events()) ?? [] }
                .task {   // A new sign-up starts with the keyboard on the title.
                    guard sheet == nil, title.isEmpty else { return }
                    try? await Task.sleep(for: .milliseconds(450))
                    focus = .title
                }
                #if DEBUG
                .task {   // Dev shortcut: EDITOR_SCROLL=1 (or "multi") shows the lower half of the form.
                    if let v = ProcessInfo.processInfo.environment["EDITOR_SCROLL"] {
                        if v == "multi" { multiDay = true; weekdays = [2, 3, 4, 5, 6]; mealSlots[0].hasTime = true }
                        try? await Task.sleep(for: .milliseconds(600)); proxy.scrollTo("bottom", anchor: .bottom)
                    }
                    if let id = ProcessInfo.processInfo.environment["FORM_PICKER"] {   // opens that inline picker
                        try? await Task.sleep(for: .milliseconds(900)); focus = nil; openPicker = id
                    }
                }
                #endif
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    StencilTitle(sheet == nil ? "New Sign-Up" : "Edit Sign-Up", size: 20)
                }
            }
            .formKeyboardBar($focus, order: fieldOrder)
            .alert("Delete this sign-up?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { delete() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("It will be removed for everyone, along with everyone's sign-ups.") }
            .alert("Remove sign-ups?", isPresented: Binding(get: { confirmDrop != nil }, set: { if !$0 { confirmDrop = nil } })) {
                Button("Save Anyway", role: .destructive) { save(confirmed: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                let n = confirmDrop ?? 0
                Text("You removed spots that \(n == 1 ? "1 person has" : "\(n) people have") already signed up for. They'll be taken off.")
            }
        }
    }

    private var kindHint: String {
        switch kind {
        case .mealTrain: "Meals over one day or several, like for a new baby or a hard season."
        case .shifts:    "Time slots on one day or several, like volunteer shifts for a charity."
        case .event:     "Something happening at a set time, where people sign up to bring or do things, like a potluck."
        }
    }

    private var titlePlaceholder: String {
        switch kind {
        case .mealTrain: "Meals for the Smith family"
        case .shifts:    "Food pantry volunteers"
        case .event:     "New Year's Day potluck"
        }
    }

    private var detailsPlaceholder: String {
        switch kind {
        case .mealTrain: "How many people, allergies or dislikes, anything to know"
        case .shifts:    "What you'll be doing and anything to bring"
        case .event:     "What to wear, anything to know"
        }
    }

    // MARK: Days (meal train, time slots)

    @ViewBuilder private var dayFields: some View {
        fieldLabel("WHICH DAYS")
        Picker("Days", selection: $multiDay.animation(.snappy(duration: 0.25))) {
            Text("One Day").tag(false)
            Text("Several Days").tag(true)
        }
        .pickerStyle(.segmented)
        if multiDay {
            VStack(spacing: 10) {
                FormDateRow(title: "From", date: $fromDay, id: "from", open: $openPicker)
                Divider().overlay(Theme.line)
                FormDateRow(title: "To", date: $toDay, from: fromDay, id: "to", open: $openPicker)
            }
            .modifier(SignupField())
            .onChange(of: fromDay) { _, f in if toDay < f { toDay = f } }
            weekdayChips
            Text(dayCountLine).font(Theme.label(13)).foregroundStyle(dayKeys.count > Self.maxDays ? Theme.warning : Theme.textDim)
        } else {
            FormDateRow(title: "Date", date: $day, id: "day", open: $openPicker)
                .modifier(SignupField())
        }
    }

    private var weekdayChips: some View {
        let symbols = Calendar.current.veryShortWeekdaySymbols   // S M T W T F S
        return HStack(spacing: 6) {
            ForEach(1...7, id: \.self) { wd in
                let on = weekdays.contains(wd)
                Button {
                    if on { if weekdays.count > 1 { weekdays.remove(wd) } } else { weekdays.insert(wd) }
                } label: {
                    Text(symbols[wd - 1])
                        .font(Theme.label(14, weight: .bold))
                        .frame(maxWidth: .infinity).frame(height: 36)
                        .foregroundStyle(on ? Theme.onAccent : Theme.ink)
                        .background(on ? Theme.accent : Theme.surface, in: Circle())
                        .overlay(Circle().strokeBorder(on ? Color.clear : Theme.line))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Calendar.current.weekdaySymbols[wd - 1])
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    private var dayCountLine: String {
        let n = dayKeys.count
        if n > Self.maxDays { return "That's \(n) days. Pick up to \(Self.maxDays)." }
        let skipping = weekdays.count < 7 ? ", only on the days highlighted" : ""
        return "\(n) day\(n == 1 ? "" : "s")\(skipping)."
    }

    // Every day the spots repeat on, as "yyyy-MM-dd".
    private var dayKeys: [String] {
        guard multiDay else { return [SignupDate.key(day)] }
        let cal = Calendar.current
        var out: [String] = []
        var d = cal.startOfDay(for: fromDay)
        let end = cal.startOfDay(for: toDay)
        while d <= end, out.count <= Self.maxDays {
            if weekdays.contains(cal.component(.weekday, from: d)) { out.append(SignupDate.key(d)) }
            guard let next = cal.date(byAdding: .day, value: 1, to: d) else { break }
            d = next
        }
        return out
    }

    // MARK: Repeating spots (meal train, time slots)

    private var repeating: Binding<[SlotDraft]> { kind == .mealTrain ? $mealSlots : $shiftSlots }

    @ViewBuilder private var repeatingSlotFields: some View {
        fieldLabel(kind == .mealTrain ? "MEALS EACH DAY" : "TIME SLOTS EACH DAY")
        Text(kind == .mealTrain
             ? "Usually one, like Dinner. Add a drop-off time if you like."
             : "Each slot repeats on every day you picked.")
            .font(Theme.label(13)).foregroundStyle(Theme.textDim)
        ForEach(repeating) { $slot in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField(kind == .mealTrain ? "Dinner" : "What it's for (optional)", text: $slot.label)
                        .textInputAutocapitalization(.words)
                        .formField(Field.slot(slot.id), focus: $focus, order: fieldOrder)
                    if repeating.wrappedValue.count > 1 {
                        Button { repeating.wrappedValue.removeAll { $0.id == slot.id } } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(Theme.warning)
                        }
                        .accessibilityLabel("Remove this slot")
                    }
                }
                Divider().overlay(Theme.line)
                if kind == .mealTrain {
                    Toggle(isOn: $slot.hasTime.animation(.snappy(duration: 0.25))) {
                        Text("Set a time").font(Theme.label(15)).foregroundStyle(Theme.ink)
                    }
                    .tint(Theme.accent)
                }
                if slot.hasTime || kind == .shifts {
                    FormTimeRow(title: "Starts", time: $slot.start, id: "\(slot.id).start", open: $openPicker)
                    FormTimeRow(title: "Ends", time: $slot.end, id: "\(slot.id).end", open: $openPicker)
                }
                Stepper(value: $slot.capacity, in: max(1, slot.maxClaimed)...50) {
                    Text(spotsText(slot.capacity, perDay: true)).font(Theme.label(15)).foregroundStyle(Theme.ink)
                }
            }
            .font(Theme.label(15)).tint(Theme.accent)
            .modifier(SignupField())
        }
        Button {
            let new = kind == .mealTrain
                ? SlotDraft(label: "", hasTime: false, start: SignupTime.date(nil, default: 12 * 60),
                            end: SignupTime.date(nil, default: 13 * 60), capacity: 1)
                : Self.defaultShift(after: shiftSlots.last)
            withAnimation(.snappy(duration: 0.25)) {
                if kind == .mealTrain { mealSlots.append(new) } else { shiftSlots.append(new) }
            }
            focusSoon(.slot(new.id))
        } label: {
            Label(kind == .mealTrain ? "Add Another Meal" : "Add a Time Slot", systemImage: "plus.circle.fill")
                .font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.accent)
        }
        if totalSlots > Self.maxSlots {
            Text("That's \(totalSlots) spots in all. Pick fewer days or slots (up to \(Self.maxSlots)).")
                .font(Theme.label(13)).foregroundStyle(Theme.warning)
        }
    }

    // "1 person each day" for a meal; "3 spots" for a time slot.
    private func spotsText(_ n: Int, perDay: Bool) -> String {
        if kind == .mealTrain && perDay { return n == 1 ? "1 person each day" : "\(n) people each day" }
        return n == 1 ? "1 spot" : "\(n) spots"
    }

    // MARK: Event

    @ViewBuilder private var eventFields: some View {
        fieldLabel("WHEN")
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $hasDate.animation(.snappy(duration: 0.25))) {
                Text("Happens on a set day").font(Theme.label(16)).foregroundStyle(Theme.ink)
            }
            if hasDate {
                FormDateRow(title: "Date", date: $eventDate, id: "eventDate", open: $openPicker)
                Divider().overlay(Theme.line)
                Toggle(isOn: $hasTime.animation(.snappy(duration: 0.25))) {
                    Text("Set a time").font(Theme.label(16)).foregroundStyle(Theme.ink)
                }
                if hasTime {
                    FormTimeRow(title: "Starts", time: $eventStart, id: "eventStart", open: $openPicker)
                    Toggle(isOn: $hasEnd.animation(.snappy(duration: 0.25))) {
                        Text("Set an end time").font(Theme.label(16)).foregroundStyle(Theme.ink)
                    }
                    if hasEnd {
                        FormTimeRow(title: "Ends", time: $eventEnd, id: "eventEnd", open: $openPicker)
                    }
                }
            }
        }
        .font(Theme.label(16)).tint(Theme.accent)
        .modifier(SignupField())
    }

    @ViewBuilder private var itemFields: some View {
        fieldLabel("WHAT'S NEEDED")
        Text("Add each item or job and how many people can take it.")
            .font(Theme.label(13)).foregroundStyle(Theme.textDim)
        ForEach($items) { $item in
            VStack(spacing: 8) {
                HStack {
                    TextField("Desserts, set-up crew, paper plates", text: $item.label)
                        .textInputAutocapitalization(.sentences)
                        .formField(Field.item(item.id), focus: $focus, order: fieldOrder)
                    if items.count > 1 {
                        Button { items.removeAll { $0.id == item.id } } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(Theme.warning)
                        }
                        .accessibilityLabel("Remove this item")
                    }
                }
                Stepper(value: $item.capacity, in: max(1, item.claimed)...50) {
                    Text(item.capacity == 1 ? "1 spot" : "\(item.capacity) spots")
                        .font(Theme.label(14)).foregroundStyle(Theme.textDim)
                }
            }
            .modifier(SignupField())
        }
        Button {
            let new = ItemDraft(label: "", capacity: 1, claimed: 0)
            withAnimation(.snappy(duration: 0.25)) { items.append(new) }
            focusSoon(.item(new.id))
        } label: {
            Label("Add Another", systemImage: "plus.circle.fill")
                .font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.accent)
        }
    }

    // MARK: Form flow

    // The text fields in order, for Next and the keyboard arrows.
    private var fieldOrder: [Field] {
        [.title, .location] + (kind.usesDays
            ? repeating.wrappedValue.map { .slot($0.id) }
            : items.map { .item($0.id) })
    }

    // Focus a field that was just added (after it has appeared).
    private func focusSoon(_ f: Field) {
        openPicker = nil
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            focus = f
        }
    }

    // MARK: Save

    private var totalSlots: Int { dayKeys.count * repeating.wrappedValue.count }

    private var slotInputs: [SignupService.SlotInput] {
        if kind.usesDays {
            let sameKind = sheet?.kind == kind
            let fallback = kind == .mealTrain ? "Meal" : "Volunteer"
            var out: [SignupService.SlotInput] = []
            for key in dayKeys {
                for slot in repeating.wrappedValue {
                    let timed = slot.hasTime || kind == .shifts
                    let start = SignupTime.key(slot.start), end = SignupTime.key(slot.end)
                    out.append(.init(id: sameKind ? slot.slotIds[key] : nil,
                                     label: slot.label.trimmed.isEmpty ? fallback : slot.label.trimmed,
                                     slot_date: key,
                                     start_time: timed ? start : nil,
                                     end_time: timed && end > start ? end : nil,
                                     capacity: max(slot.capacity, slot.claimed[key] ?? 0)))
                }
            }
            return out
        }
        let reuse = sheet?.kind == .event
        return items.filter { !$0.label.trimmed.isEmpty }.map {
            .init(id: reuse ? $0.slotId : nil, label: $0.label.trimmed, slot_date: nil,
                  start_time: nil, end_time: nil, capacity: $0.capacity)
        }
    }

    private var canSave: Bool {
        guard !title.trimmed.isEmpty, !slotInputs.isEmpty else { return false }
        if eventId == nil, addToCalendar, calendarRange == nil { return false }
        if kind.usesDays { return dayKeys.count <= Self.maxDays && totalSlots <= Self.maxSlots }
        return true
    }

    // Sign-ups on spots that this save would remove.
    private var droppedClaims: Int {
        guard let sheet else { return 0 }
        let kept = Set(slotInputs.compactMap(\.id))
        return sheet.slots.filter { !kept.contains($0.id) }.reduce(0) { $0 + $1.claims.count }
    }

    private func nilIfBlank(_ s: String) -> String? { s.trimmed.isEmpty ? nil : s.trimmed }

    private func save(confirmed: Bool) {
        if !confirmed, droppedClaims > 0 { confirmDrop = droppedClaims; return }
        let isEvent = kind == .event
        let start = SignupTime.key(eventStart), end = SignupTime.key(eventEnd)
        working = true; errorText = nil
        Task {
            do {
                try await SignupService.save(
                    id: sheet?.id, kind: kind, title: title.trimmed, details: nilIfBlank(details),
                    location: nilIfBlank(location),
                    eventDate: isEvent && hasDate ? SignupDate.key(eventDate) : nil,
                    eventTime: isEvent && hasDate && hasTime ? start : nil,
                    eventEndTime: isEvent && hasDate && hasTime && hasEnd && end > start ? end : nil,
                    eventId: eventId,
                    slots: slotInputs,
                    calendar: eventId == nil && addToCalendar ? calendarRange : nil)
                onSaved(); dismiss()
            } catch {
                errorText = "Couldn't save the sign-up. Try again."; working = false
            }
        }
    }

    private func delete() {
        guard let sheet else { return }
        working = true
        Task {
            do { try await SignupService.delete(sheet); onDeleted(); dismiss() }
            catch { errorText = "Couldn't delete. Try again."; working = false }
        }
    }
}

private struct SignupField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Theme.label(16, weight: .regular))
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
    }
}

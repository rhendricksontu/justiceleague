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
    // A sheet id to open (set when a Front Porch sign-up card is tapped); consumed once handled.
    @Binding var openSheet: UUID?
    @Environment(AppState.self) private var app
    @State private var model = SignupsModel()
    @State private var adding = false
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
                    Button { adding = true } label: { BarIcon("plus") }
                        .accessibilityLabel("Post a sign-up")
                }
            }
            .navigationDestination(for: SignupSheet.self) { s in
                SignupDetailView(sheet: s) { Task { await model.load() } }
            }
            .task { await model.load() }
            #if DEBUG
            .task {   // Dev shortcut: OPEN_SIGNUP=<uuid> opens that sign-up.
                if let s = ProcessInfo.processInfo.environment["OPEN_SIGNUP"], let id = UUID(uuidString: s) {
                    openSheet = id
                }
                if ProcessInfo.processInfo.environment["NEW_SIGNUP"] != nil { adding = true }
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
                    SignupDetailView(sheet: s) { Task { await model.load() } }
                }
                .flyUpSheet()
            }
            .sheet(isPresented: $adding) {
                SignupEditorSheet(sheet: nil) { Task { await model.load() } }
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

private struct SignupCard: View {
    let sheet: SignupSheet
    let me: UUID?
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            SignupKindTile(kind: sheet.kind, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(sheet.title).font(Theme.label(16, weight: .semibold)).foregroundStyle(Theme.ink)
                    .lineLimit(2).multilineTextAlignment(.leading)
                Text([sheet.kind.title, sheet.dateLine].compactMap { $0 }.joined(separator: ", "))
                    .font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.highlight).lineLimit(1)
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
                Text(sheet.kind == .mealTrain ? "MEALS" : "SPOTS")
                    .font(Theme.label(12, weight: .bold)).tracking(1.5).foregroundStyle(Theme.textDim)
                VStack(spacing: 10) {
                    ForEach(sheet.orderedSlots) { slot in slotCard(slot) }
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
            TextField(sheet.kind == .mealTrain ? "What are you bringing?" : "Note (optional)", text: $noteText)
            Button(isJoin(target) ? "Sign Up" : "Save") { submit(target) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text(isJoin(target) ? "Add a note so everyone knows what you're bringing (optional)." : "")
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
                    if let d = slot.date {
                        Text(SignupDate.dayHeader(d)).font(Theme.label(16, weight: .bold)).foregroundStyle(Theme.ink)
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
    @State private var hasDate: Bool
    @State private var eventDate: Date
    // Meal train: the days, plus what's needed each day and how many people per day.
    @State private var mealDays: Set<DateComponents>
    @State private var mealLabel: String
    @State private var mealCapacity: Int
    // Event / other: a list of items or jobs.
    @State private var items: [ItemDraft]
    @State private var working = false
    @State private var confirmDelete = false
    @State private var confirmDrop: Int?        // sign-ups that saving would remove
    @State private var errorText: String?

    struct ItemDraft: Identifiable {
        let id = UUID()
        var slotId: UUID?
        var label: String
        var capacity: Int
        var claimed: Int
    }

    init(sheet: SignupSheet?, onSaved: @escaping () -> Void, onDeleted: @escaping () -> Void = {}) {
        self.sheet = sheet; self.onSaved = onSaved; self.onDeleted = onDeleted
        let k = sheet?.kind ?? .mealTrain
        let slots = sheet?.orderedSlots ?? []
        _kind = State(initialValue: k)
        _title = State(initialValue: sheet?.title ?? "")
        _details = State(initialValue: sheet?.details ?? "")
        _location = State(initialValue: sheet?.location ?? "")
        let ed = sheet?.eventDate.flatMap(SignupDate.parse)
        _hasDate = State(initialValue: ed != nil)
        _eventDate = State(initialValue: ed ?? Calendar.current.startOfDay(for: Date()))
        if k == .mealTrain {
            _mealDays = State(initialValue: Set(slots.compactMap(\.date).map(Self.components)))
            _mealLabel = State(initialValue: slots.first?.label ?? "Dinner")
            _mealCapacity = State(initialValue: slots.first?.capacity ?? 1)
            _items = State(initialValue: [ItemDraft(label: "", capacity: 1, claimed: 0)])
        } else {
            _mealDays = State(initialValue: [])
            _mealLabel = State(initialValue: "Dinner")
            _mealCapacity = State(initialValue: 1)
            _items = State(initialValue: slots.isEmpty
                ? [ItemDraft(label: "", capacity: 1, claimed: 0)]
                : slots.map { ItemDraft(slotId: $0.id, label: $0.label, capacity: $0.capacity, claimed: $0.claims.count) })
        }
    }

    static func components(_ d: Date) -> DateComponents {
        Calendar.current.dateComponents([.calendar, .era, .year, .month, .day], from: d)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        fieldLabel("WHAT KIND")
                        Picker("Kind", selection: $kind) {
                            ForEach(SignupKind.allCases) { Text($0.pickerTitle).tag($0) }
                        }
                        .pickerStyle(.segmented)

                        fieldLabel("TITLE")
                        TextField(titlePlaceholder, text: $title)
                            .textInputAutocapitalization(.words).modifier(SignupField())

                        fieldLabel("DETAILS (OPTIONAL)")
                        TextEditor(text: $details)
                            .frame(minHeight: 100).scrollContentBackground(.hidden).modifier(SignupField())
                            .overlay(alignment: .topLeading) {
                                if details.isEmpty {
                                    Text(detailsPlaceholder).font(Theme.label(16, weight: .regular))
                                        .foregroundStyle(Theme.textDim.opacity(0.7))
                                        .padding(.horizontal, 17).padding(.vertical, 20).allowsHitTesting(false)
                                }
                            }

                        fieldLabel(kind == .mealTrain ? "DROP-OFF ADDRESS (OPTIONAL)" : "LOCATION (OPTIONAL)")
                        TextField(kind == .mealTrain ? "Where meals should go" : "Where it is", text: $location)
                            .modifier(SignupField())

                        if kind == .mealTrain { mealFields } else { itemFields }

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
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    StencilTitle(sheet == nil ? "New Sign-Up" : "Edit Sign-Up", size: 20)
                }
            }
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

    private var titlePlaceholder: String {
        switch kind {
        case .mealTrain: "Meals for the Smith family"
        case .event:     "Christmas party"
        case .other:     "Nursery volunteers"
        }
    }

    private var detailsPlaceholder: String {
        switch kind {
        case .mealTrain: "Drop-off time, how many people, allergies or dislikes"
        case .event:     "Time, what to wear, anything to know"
        case .other:     "What it's for and anything to know"
        }
    }

    // MARK: Meal train

    @ViewBuilder private var mealFields: some View {
        fieldLabel("PICK THE DAYS")
        MultiDatePicker("Days", selection: $mealDays)
            .tint(Theme.accent)
            .padding(8)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
        Text(mealDays.isEmpty ? "Tap each day a meal is needed."
                              : "\(mealDays.count) day\(mealDays.count == 1 ? "" : "s") picked.")
            .font(Theme.label(13)).foregroundStyle(Theme.textDim)

        fieldLabel("WHAT'S NEEDED EACH DAY")
        TextField("Dinner", text: $mealLabel)
            .textInputAutocapitalization(.words).modifier(SignupField())
        Stepper(value: $mealCapacity, in: 1...10) {
            Text(mealCapacity == 1 ? "1 person per day" : "\(mealCapacity) people per day")
                .font(Theme.label(16)).foregroundStyle(Theme.ink)
        }
        .modifier(SignupField())
    }

    // MARK: Event / other

    @ViewBuilder private var itemFields: some View {
        Toggle(isOn: $hasDate.animation()) {
            Text("Happens on a set day").font(Theme.label(16)).foregroundStyle(Theme.ink)
        }
        .tint(Theme.accent)
        .modifier(SignupField())
        if hasDate {
            DatePicker("Date", selection: $eventDate, displayedComponents: .date)
                .font(Theme.label(16)).tint(Theme.accent)
                .modifier(SignupField())
        }

        fieldLabel("WHAT'S NEEDED")
        Text("Add each item or job and how many people can take it.")
            .font(Theme.label(13)).foregroundStyle(Theme.textDim)
        ForEach($items) { $item in
            VStack(spacing: 8) {
                HStack {
                    TextField("Desserts, set-up crew, paper plates", text: $item.label)
                        .textInputAutocapitalization(.sentences)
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
            items.append(ItemDraft(label: "", capacity: 1, claimed: 0))
        } label: {
            Label("Add Another", systemImage: "plus.circle.fill")
                .font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.accent)
        }
    }

    // MARK: Save

    private var dayKeys: [String] {
        mealDays.compactMap { c in
            guard let y = c.year, let m = c.month, let d = c.day else { return nil }
            return String(format: "%04d-%02d-%02d", y, m, d)
        }
        .sorted()
    }

    private var slotInputs: [SignupService.SlotInput] {
        if kind == .mealTrain {
            let existing = (sheet?.kind == .mealTrain ? sheet?.slots : nil) ?? []
            let byDay = Dictionary(existing.compactMap { s in s.slotDate.map { (String($0.prefix(10)), s) } },
                                   uniquingKeysWith: { a, _ in a })
            let label = mealLabel.trimmed.isEmpty ? "Dinner" : mealLabel.trimmed
            return dayKeys.map { k in
                let old = byDay[k]
                return .init(id: old?.id, label: label, slot_date: k,
                             capacity: max(mealCapacity, old?.claims.count ?? 0))
            }
        }
        let reuse = sheet?.kind != .mealTrain
        return items.filter { !$0.label.trimmed.isEmpty }.map {
            .init(id: reuse ? $0.slotId : nil, label: $0.label.trimmed, slot_date: nil, capacity: $0.capacity)
        }
    }

    private var canSave: Bool { !title.trimmed.isEmpty && !slotInputs.isEmpty }

    // Sign-ups on spots that this save would remove.
    private var droppedClaims: Int {
        guard let sheet else { return 0 }
        let kept = Set(slotInputs.compactMap(\.id))
        return sheet.slots.filter { !kept.contains($0.id) }.reduce(0) { $0 + $1.claims.count }
    }

    private func nilIfBlank(_ s: String) -> String? { s.trimmed.isEmpty ? nil : s.trimmed }

    private func save(confirmed: Bool) {
        if !confirmed, droppedClaims > 0 { confirmDrop = droppedClaims; return }
        working = true; errorText = nil
        Task {
            do {
                try await SignupService.save(
                    id: sheet?.id, kind: kind, title: title.trimmed, details: nilIfBlank(details),
                    location: nilIfBlank(location),
                    eventDate: (kind != .mealTrain && hasDate) ? SignupDate.key(eventDate) : nil,
                    slots: slotInputs)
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

import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// Add or edit one trip item: a flight, lodging, a reservation or another plan.
struct TripItemEditor: View {
    let event: CalEvent
    let kind: TripKind
    let item: TripItem?
    var people: [Member] = []          // active members, for who's on it and the cost split
    var onSaved: () -> Void
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss

    enum Field: Hashable { case title, from, to, address, phone, confirmation, link, cost }
    @FocusState private var focus: Field?
    @State private var openPicker: String?

    @State private var title: String
    @State private var fromPlace: String
    @State private var toPlace: String
    @State private var address: String
    @State private var phone: String
    @State private var confirmation: String
    @State private var link: String
    @State private var notes: String
    @State private var hasStart: Bool
    @State private var start: Date
    @State private var hasEnd: Bool
    @State private var end: Date
    @State private var onIt: Set<UUID>          // who's on this flight / staying here
    @State private var onItSeeded = false
    @State private var cost = ""                // optional total, added to Shared Costs
    @State private var split: Set<UUID> = []
    @State private var splitSeeded = false
    @State private var pending: [PendingFile] = []
    @State private var photoPicks: [PhotosPickerItem] = []
    @State private var showFilePicker = false
    @State private var savedId: UUID?           // set once saved, if an attachment then fails
    @State private var working = false
    @State private var errorText: String?

    struct PendingFile: Identifiable {
        let id = UUID()
        let data: Data; let name: String; let mime: String; let ext: String
        let thumb: UIImage?
    }

    init(event: CalEvent, kind: TripKind, item: TripItem?, people: [Member] = [], onSaved: @escaping () -> Void) {
        self.event = event; self.kind = kind; self.item = item; self.people = people; self.onSaved = onSaved
        _onIt = State(initialValue: Set(item?.travelers.map(\.memberId) ?? []))
        #if DEBUG
        // PLAN_AUTOFILL prefills a new plan: everyone on it, a cost and a photo.
        if item == nil, ProcessInfo.processInfo.environment["PLAN_AUTOFILL"] != nil {
            let img = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { c in
                UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            }
            _onIt = State(initialValue: Set(people.map(\.id)))
            _onItSeeded = State(initialValue: true)
            _cost = State(initialValue: "300")
            _pending = State(initialValue: [PendingFile(data: img.jpegData(compressionQuality: 0.8)!, name: "Confirmation.jpg",
                                                         mime: "image/jpeg", ext: "jpg", thumb: img.tripResized(maxSide: 120))])
        }
        #endif
        #if DEBUG
        let fill = item == nil && ProcessInfo.processInfo.environment["PLAN_AUTOFILL"] != nil
        _title = State(initialValue: fill ? "Lake house on Airbnb" : item?.title ?? "")
        #else
        _title = State(initialValue: item?.title ?? "")
        #endif
        _fromPlace = State(initialValue: item?.fromPlace ?? "")
        _toPlace = State(initialValue: item?.toPlace ?? "")
        _address = State(initialValue: item?.address ?? "")
        _phone = State(initialValue: item?.phone ?? "")
        _confirmation = State(initialValue: item?.confirmation ?? "")
        _link = State(initialValue: item?.link ?? "")
        _notes = State(initialValue: item?.notes ?? "")

        // Defaults sit on the event's first day (and its last day for checking out).
        let cal = Calendar.current
        let firstDay = cal.startOfDay(for: event.startsAt)
        var lastDay = cal.startOfDay(for: max(event.endsAt, event.startsAt))
        if cal.isDate(lastDay, inSameDayAs: firstDay) { lastDay = cal.date(byAdding: .day, value: 1, to: firstDay) ?? firstDay }
        func at(_ day: Date, _ h: Int) -> Date { cal.date(bySettingHour: h, minute: 0, second: 0, of: day) ?? day }
        // A one-day event (dinner out, a local outing) defaults to the event's own time.
        let oneDay = cal.isDate(event.startsAt, inSameDayAs: event.endsAt) || event.endsAt <= event.startsAt
        let eventSpan = (event.startsAt, max(event.endsAt, event.startsAt.addingTimeInterval(3600)))
        let defaults: (Date, Date) = switch kind {
        case .flight: (at(firstDay, 8), at(firstDay, 10))
        case .lodging: (at(firstDay, 15), at(lastDay, 11))
        case .reservation: oneDay ? eventSpan : (at(firstDay, 19), at(firstDay, 21))
        case .other: oneDay ? eventSpan : (at(firstDay, 9), at(firstDay, 10))
        }
        let s = item?.start, e = item?.end
        _hasStart = State(initialValue: item == nil ? kind != .other : s != nil)
        _start = State(initialValue: s ?? defaults.0)
        _hasEnd = State(initialValue: item == nil ? (kind == .flight || kind == .lodging) : e != nil)
        _end = State(initialValue: e ?? defaults.1)
    }

    private var fieldOrder: [Field] {
        switch kind {
        case .flight: [.title, .from, .to, .confirmation] + costField
        case .lodging: [.title, .address, .phone, .confirmation, .link] + costField
        case .reservation: [.title, .address, .phone, .confirmation] + costField
        case .other: [.title, .address, .phone, .confirmation, .link] + costField
        }
    }

    // The cost field only appears when adding; after that it lives in Shared Costs.
    private var costField: [Field] { item == nil ? [.cost] : [] }
    private var costCents: Int? { TripMoney.cents(cost) }
    // Who a new cost is split between: the people on it, or a pick for other plans.
    private var splitIds: [UUID] {
        let set = kind.tracksPeople ? onIt : split
        return people.map(\.id).filter { set.contains($0) }
    }

    private var titleLabel: String {
        switch kind {
        case .flight: "AIRLINE AND FLIGHT"
        case .lodging: "WHERE YOU'RE STAYING"
        case .reservation: "RESTAURANT OR PLACE"
        case .other: "WHAT IT IS"
        }
    }
    private var titlePlaceholder: String {
        switch kind {
        case .flight: "Southwest 1234"
        case .lodging: "Lake house on Airbnb"
        case .reservation: "Perry's Steakhouse"
        case .other: "Rental car, boat tour, tee time"
        }
    }
    private var notesPlaceholder: String {
        switch kind {
        case .flight: "Gate, seats, who's driving to the airport"
        case .lodging: "Door code, parking, who's in which room"
        case .reservation: "Party of 10, under Smith"
        case .other: "Anything to know"
        }
    }
    private var startTitle: String {
        switch kind { case .flight: "Departs"; case .lodging: "Check in"; default: "Starts" }
    }
    private var endTitle: String {
        switch kind { case .flight: "Arrives"; case .lodging: "Check out"; default: "Ends" }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            fieldLabel(titleLabel)
                            TextField(titlePlaceholder, text: $title)
                                .textInputAutocapitalization(.words)
                                .formField(Field.title, focus: $focus, order: fieldOrder)
                                .modifier(TripField())

                            if kind == .flight {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        fieldLabel("FROM")
                                        TextField("DFW", text: $fromPlace)
                                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                                            .formField(Field.from, focus: $focus, order: fieldOrder)
                                            .modifier(TripField())
                                    }
                                    VStack(alignment: .leading, spacing: 6) {
                                        fieldLabel("TO")
                                        TextField("LAS", text: $toPlace)
                                            .textInputAutocapitalization(.characters).autocorrectionDisabled()
                                            .formField(Field.to, focus: $focus, order: fieldOrder)
                                            .modifier(TripField())
                                    }
                                }
                            } else {
                                fieldLabel(kind == .lodging ? "ADDRESS" : "ADDRESS (OPTIONAL)")
                                TextField("Street, city", text: $address)
                                    .textContentType(.fullStreetAddress).autocorrectionDisabled()
                                    .formField(Field.address, focus: $focus, order: fieldOrder)
                                    .modifier(TripField())
                                fieldLabel("PHONE (OPTIONAL)")
                                TextField(kind == .lodging ? "Host or front desk" : "To call if you're running late", text: $phone)
                                    .keyboardType(.phonePad).textContentType(.telephoneNumber)
                                    .formField(Field.phone, focus: $focus, order: fieldOrder)
                                    .modifier(TripField())
                            }

                            fieldLabel("WHEN")
                            VStack(alignment: .leading, spacing: 10) {
                                if kind == .other {
                                    Toggle(isOn: $hasStart.animation(.snappy(duration: 0.25))) {
                                        Text("Set a date and time").font(Theme.label(16)).foregroundStyle(Theme.ink)
                                    }
                                    .tint(Theme.accent)
                                }
                                if hasStart {
                                    FormDateTimeRow(title: startTitle, value: Binding(
                                        get: { start },
                                        set: { new in
                                            // Keep the length when the start moves.
                                            if hasEnd { end = end.addingTimeInterval(new.timeIntervalSince(start)) }
                                            start = new
                                        }), id: "start", open: $openPicker)
                                    if kind == .reservation || kind == .other {
                                        Toggle(isOn: $hasEnd.animation(.snappy(duration: 0.25))) {
                                            Text("Set an end time").font(Theme.label(16)).foregroundStyle(Theme.ink)
                                        }
                                        .tint(Theme.accent)
                                    }
                                    if hasEnd {
                                        Divider().overlay(Theme.line)
                                        // Flights keep local times at each airport, so a westbound
                                        // flight can land at an earlier clock time than it left.
                                        FormDateTimeRow(title: endTitle, value: Binding(
                                            get: { end }, set: { end = kind == .flight ? $0 : max($0, start) }),
                                                        from: kind == .flight ? nil : start, id: "end", open: $openPicker)
                                        if kind == .flight {
                                            Text("Use each airport's local time.")
                                                .font(Theme.label(13)).foregroundStyle(Theme.textDim)
                                        }
                                    }
                                }
                            }
                            .modifier(TripField())

                            fieldLabel("CONFIRMATION (OPTIONAL)")
                            TextField("ABC123", text: $confirmation)
                                .textInputAutocapitalization(.characters).autocorrectionDisabled()
                                .formField(Field.confirmation, focus: $focus, order: fieldOrder)
                                .modifier(TripField())

                            if kind == .lodging || kind == .other {
                                fieldLabel(kind == .lodging ? "LISTING OR BOOKING LINK (OPTIONAL)" : "LINK (OPTIONAL)")
                                TextField("airbnb.com/rooms/...", text: $link)
                                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                                    .formField(Field.link, focus: $focus, order: fieldOrder)
                                    .modifier(TripField())
                            }

                            fieldLabel("NOTES (OPTIONAL)")
                            CursorStableTextEditor(text: $notes, size: 16, weight: .regular)
                                .frame(minHeight: 90).modifier(TripField())
                                .overlay(alignment: .topLeading) {
                                    if notes.isEmpty {
                                        Text(notesPlaceholder).font(Theme.label(16, weight: .regular))
                                            .foregroundStyle(Theme.textDim.opacity(0.7))
                                            .padding(14).allowsHitTesting(false)
                                    }
                                }

                            if kind.tracksPeople && !people.isEmpty {
                                pickerHeader(kind.peopleLabel.uppercased(), selection: $onIt)
                                MemberChipPicker(people: people, me: app.currentMember?.id, selection: $onIt)
                            }

                            attachmentsSection

                            if item == nil { costSection }

                            if let errorText {
                                Text(errorText).font(Theme.label(14)).foregroundStyle(Theme.warning)
                            }

                            Button { save() } label: {
                                if working { ProgressView().tint(Theme.onPrimary) }
                                else { Text(savedId != nil ? "DONE" : item == nil ? "ADD PLAN" : "SAVE CHANGES") }
                            }
                            .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                            .disabled(working || title.trimmed.isEmpty)
                            .opacity(title.trimmed.isEmpty ? 0.5 : 1)
                        }
                        .padding(20)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    #if DEBUG
                    .defaultScrollAnchor(ProcessInfo.processInfo.environment["PLAN_SCROLL"] != nil ? .bottom : nil)
                    #endif
                    .formRevealsPickers(openPicker, proxy: proxy)
                    .formClosesPickerOnFocus(focus, open: $openPicker)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    StencilTitle(item == nil ? "Add \(kind.title)" : "Edit \(kind.title)", size: 20)
                }
            }
            .formKeyboardBar($focus, order: fieldOrder)
            .onChange(of: photoPicks) { _, picks in
                guard !picks.isEmpty else { return }
                photoPicks = []
                Task { for p in picks { await addPhoto(p) } }
            }
            .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.pdf, .image]) { result in
                if case .success(let url) = result { addFile(url) }
            }
            .interactiveDismissDisabled(working)
            .task {
                // A new plan starts with you on it; a new cost starts split between everyone.
                if !onItSeeded {
                    onItSeeded = true
                    if item == nil, let me = app.currentMember?.id { onIt = [me] }
                }
                if !splitSeeded { splitSeeded = true; split = Set(people.map(\.id)) }
                guard item == nil else { return }
                #if DEBUG
                if ProcessInfo.processInfo.environment["PLAN_AUTOFILL"] != nil { return }
                #endif
                try? await Task.sleep(for: .milliseconds(450))
                focus = .title
            }
            #if DEBUG
            .task {   // Dev shortcut: FORM_PICKER=<id> opens that inline picker.
                if let id = ProcessInfo.processInfo.environment["FORM_PICKER"] {
                    try? await Task.sleep(for: .milliseconds(700)); focus = nil; openPicker = id
                }
                // PLAN_AUTOFILL=save also saves the prefilled plan (see init).
                if item == nil, !Self.autofilled, ProcessInfo.processInfo.environment["PLAN_AUTOFILL"] == "save" {
                    Self.autofilled = true
                    try? await Task.sleep(for: .milliseconds(2500)); save()
                }
            }
            #endif
        }
    }

    #if DEBUG
    nonisolated(unsafe) static var autofilled = false
    nonisolated(unsafe) static var tripAddFired = false
    #endif

    // "airbnb.com/rooms/1" becomes "https://airbnb.com/rooms/1".
    static func url(from s: String) -> URL? {
        let t = s.trimmed
        guard !t.isEmpty else { return nil }
        let withScheme = t.lowercased().hasPrefix("http://") || t.lowercased().hasPrefix("https://") ? t : "https://\(t)"
        guard let u = URL(string: withScheme), u.host() != nil else { return nil }
        return u
    }

    private func nilIfBlank(_ s: String) -> String? { s.trimmed.isEmpty ? nil : s.trimmed }

    // MARK: Sections

    private func pickerHeader(_ title: String, selection: Binding<Set<UUID>>) -> some View {
        HStack {
            fieldLabel(title)
            Spacer()
            Button(selection.wrappedValue.count == people.count ? "Clear" : "Everyone") {
                withAnimation(.snappy(duration: 0.2)) {
                    selection.wrappedValue = selection.wrappedValue.count == people.count ? [] : Set(people.map(\.id))
                }
            }
            .font(Theme.label(14, weight: .semibold)).foregroundStyle(Theme.accent)
        }
    }

    @ViewBuilder
    private var attachmentsSection: some View {
        fieldLabel("ATTACHMENTS (OPTIONAL)")
        VStack(alignment: .leading, spacing: 10) {
            if let n = item?.files.count, n > 0 {
                Text("\(n) already attached. Add more here.").font(Theme.label(14)).foregroundStyle(Theme.textDim)
            } else if pending.isEmpty {
                Text("Confirmation screenshot, boarding pass or a PDF.")
                    .font(Theme.label(14)).foregroundStyle(Theme.textDim)
            }
            ForEach(pending) { f in
                HStack(spacing: 10) {
                    Group {
                        if let t = f.thumb {
                            Image(uiImage: t).resizable().scaledToFill()
                        } else {
                            Image(systemName: "doc.fill").font(.system(size: 18)).foregroundStyle(Theme.accent)
                        }
                    }
                    .frame(width: 36, height: 36).background(Theme.surfaceHi)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    Text(f.name).font(Theme.label(15)).foregroundStyle(Theme.ink).lineLimit(1)
                    Spacer()
                    Button { withAnimation { pending.removeAll { $0.id == f.id } } } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(Theme.textDim)
                    }
                    .accessibilityLabel("Remove \(f.name)")
                }
            }
            HStack(spacing: 16) {
                PhotosPicker(selection: $photoPicks, maxSelectionCount: 5, matching: .images) {
                    Label("Photo", systemImage: "photo").font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.accent)
                }
                Button { focus = nil; showFilePicker = true } label: {
                    Label("File", systemImage: "doc").font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.accent)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(TripField())
    }

    @ViewBuilder
    private var costSection: some View {
        fieldLabel("TOTAL COST (OPTIONAL)")
        HStack(spacing: 4) {
            Text("$").foregroundStyle(Theme.textDim)
            TextField("0.00", text: $cost)
                .keyboardType(.decimalPad)
                .formField(Field.cost, focus: $focus, order: fieldOrder)
        }
        .modifier(TripField())
        if costCents != nil {
            if !kind.tracksPeople && !people.isEmpty {
                pickerHeader("SPLIT BETWEEN", selection: $split)
                MemberChipPicker(people: people, me: app.currentMember?.id, selection: $split)
            }
            Text(costLine).font(Theme.label(14, weight: .semibold)).foregroundStyle(Theme.textDim)
        }
    }

    private var costLine: String {
        guard let c = costCents else { return "" }
        let n = splitIds.count
        guard n > 0 else { return kind.tracksPeople ? "Pick who's on it to split the cost." : "Pick who's splitting it." }
        let each = c / n, extra = c % n
        let share = "\(extra == 0 ? "" : "About ")\(TripMoney.format(each)) each"
        return "Goes in Shared Costs as paid by you. \(share), \(n) \(n == 1 ? "person" : "people")."
    }

    // MARK: Attachments

    private func addPhoto(_ pick: PhotosPickerItem) async {
        guard let data = try? await pick.loadTransferable(type: Data.self), let img = UIImage(data: data),
              let jpeg = img.tripResized(maxSide: 2200).jpegData(compressionQuality: 0.8) else {
            errorText = "Couldn't read that photo."; return
        }
        let thumb = img.tripResized(maxSide: 120)
        withAnimation { pending.append(PendingFile(data: jpeg, name: "Photo \(pending.count + 1).jpg", mime: "image/jpeg", ext: "jpg", thumb: thumb)) }
    }

    private func addFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { errorText = "Couldn't read that file."; return }
        guard data.count <= 25 * 1024 * 1024 else { errorText = "That file is over 25 MB."; return }
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        let mime = type.preferredMIMEType ?? "application/octet-stream"
        let ext = url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "dat") : url.pathExtension.lowercased()
        let thumb = type.conforms(to: .image) ? UIImage(data: data)?.tripResized(maxSide: 120) : nil
        withAnimation { pending.append(PendingFile(data: data, name: url.lastPathComponent, mime: mime, ext: ext, thumb: thumb)) }
    }

    // MARK: Save

    private func save() {
        if savedId != nil { onSaved(); dismiss(); return }
        guard let me = app.currentMember?.id else { return }
        let trimmedLink = nilIfBlank(link)
        if let l = trimmedLink, Self.url(from: l) == nil {
            errorText = "That link doesn't look right. Check it and try again."
            return
        }
        if item == nil, !cost.trimmed.isEmpty {
            guard costCents != nil else { errorText = "That cost doesn't look right."; return }
            guard !splitIds.isEmpty else { errorText = costLine; return }
        }
        let keepEnd = hasStart && hasEnd && (kind == .flight ? end != start : end > start)
        let draft = TripService.Draft(
            event_id: event.id, member_id: me, kind: kind.rawValue, title: title.trimmed,
            from_place: kind == .flight ? nilIfBlank(fromPlace) : nil,
            to_place: kind == .flight ? nilIfBlank(toPlace) : nil,
            address: kind == .flight ? nil : nilIfBlank(address),
            phone: kind == .flight ? nil : nilIfBlank(phone),
            starts_local: hasStart ? TripTime.key(start) : nil,
            ends_local: keepEnd ? TripTime.key(end) : nil,
            confirmation: nilIfBlank(confirmation),
            link: (kind == .lodging || kind == .other) ? trimmedLink : nil,
            notes: nilIfBlank(notes))
        working = true; errorText = nil
        Task {
            let id: UUID
            do {
                id = try await TripService.save(id: item?.id, draft)
            } catch {
                errorText = "Couldn't save. Try again."; working = false
                return
            }
            var problems: [String] = []
            if kind.tracksPeople {
                let before = Set(item?.travelers.map(\.memberId) ?? [])
                for m in onIt.subtracting(before) { try? await TripService.setGoing(true, item: id, member: m) }
                for m in before.subtracting(onIt) { try? await TripService.setGoing(false, item: id, member: m) }
            }
            if item == nil, let c = costCents {
                do {
                    try await TripService.saveExpense(id: nil, event: event.id, description: title.trimmed,
                                                      cents: c, paidBy: me, members: splitIds)
                } catch { problems.append("the cost") }
            }
            var failed = 0
            for f in pending {
                do { try await TripService.attach(item: id, member: me, data: f.data, name: f.name, mime: f.mime, ext: f.ext) }
                catch { failed += 1 }
            }
            if failed > 0 { problems.append(failed == 1 ? "1 attachment" : "\(failed) attachments") }
            FormHaptics.pick()
            if problems.isEmpty {
                onSaved(); dismiss()
            } else {
                // The plan itself is saved; say what didn't make it so it can be added from the plan.
                savedId = id; pending = []
                errorText = "Saved, but couldn't add \(problems.joined(separator: " or ")). Add it from the plan."
                working = false
            }
        }
    }
}

// Tap-to-toggle member chips, shared by who's on a plan and cost splits.
struct MemberChipPicker: View {
    let people: [Member]
    let me: UUID?
    @Binding var selection: Set<UUID>

    // You first, then everyone else in roster order.
    private var ordered: [Member] { people.filter { $0.id == me } + people.filter { $0.id != me } }

    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(ordered) { m in
                let on = selection.contains(m.id)
                Button {
                    FormHaptics.pick()
                    if on { selection.remove(m.id) } else { selection.insert(m.id) }
                } label: {
                    Label(m.id == me ? "You" : m.displayName, systemImage: on ? "checkmark.circle.fill" : "circle")
                        .font(Theme.label(14, weight: .semibold))
                        .foregroundStyle(on ? Theme.onAccent : Theme.ink)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(on ? Theme.accent : Theme.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(on ? Color.clear : Theme.line))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

struct TripField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Theme.label(16, weight: .regular))
            .foregroundStyle(Theme.ink)
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
    }
}

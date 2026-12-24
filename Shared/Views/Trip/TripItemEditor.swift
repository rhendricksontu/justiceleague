import SwiftUI

// Add or edit one trip item: a flight, lodging, a reservation or another plan.
struct TripItemEditor: View {
    let event: CalEvent
    let kind: TripKind
    let item: TripItem?
    var onSaved: () -> Void
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss

    enum Field: Hashable { case title, from, to, address, phone, confirmation, link }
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
    @State private var going: Bool
    @State private var working = false
    @State private var errorText: String?

    init(event: CalEvent, kind: TripKind, item: TripItem?, onSaved: @escaping () -> Void) {
        self.event = event; self.kind = kind; self.item = item; self.onSaved = onSaved
        _title = State(initialValue: item?.title ?? "")
        _fromPlace = State(initialValue: item?.fromPlace ?? "")
        _toPlace = State(initialValue: item?.toPlace ?? "")
        _address = State(initialValue: item?.address ?? "")
        _phone = State(initialValue: item?.phone ?? "")
        _confirmation = State(initialValue: item?.confirmation ?? "")
        _link = State(initialValue: item?.link ?? "")
        _notes = State(initialValue: item?.notes ?? "")
        _going = State(initialValue: item == nil)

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
        case .flight: [.title, .from, .to, .confirmation]
        case .lodging: [.title, .address, .phone, .confirmation, .link]
        case .reservation: [.title, .address, .phone, .confirmation]
        case .other: [.title, .address, .phone, .confirmation, .link]
        }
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

                            if kind.tracksPeople && item == nil {
                                Toggle(isOn: $going) {
                                    Text(kind.joinLabel).font(Theme.label(16)).foregroundStyle(Theme.ink)
                                }
                                .tint(Theme.accent)
                                .modifier(TripField())
                            }

                            if let errorText {
                                Text(errorText).font(Theme.label(14)).foregroundStyle(Theme.warning)
                            }

                            Button { save() } label: {
                                if working { ProgressView().tint(Theme.onPrimary) } else { Text(item == nil ? "ADD TO TRIP" : "SAVE CHANGES") }
                            }
                            .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                            .disabled(working || title.trimmed.isEmpty)
                            .opacity(title.trimmed.isEmpty ? 0.5 : 1)
                        }
                        .padding(20)
                    }
                    .scrollDismissesKeyboard(.interactively)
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
            .task {
                guard item == nil else { return }
                try? await Task.sleep(for: .milliseconds(450))
                focus = .title
            }
            #if DEBUG
            .task {   // Dev shortcut: FORM_PICKER=<id> opens that inline picker.
                if let id = ProcessInfo.processInfo.environment["FORM_PICKER"] {
                    try? await Task.sleep(for: .milliseconds(700)); focus = nil; openPicker = id
                }
            }
            #endif
        }
    }

    // "airbnb.com/rooms/1" becomes "https://airbnb.com/rooms/1".
    static func url(from s: String) -> URL? {
        let t = s.trimmed
        guard !t.isEmpty else { return nil }
        let withScheme = t.lowercased().hasPrefix("http://") || t.lowercased().hasPrefix("https://") ? t : "https://\(t)"
        guard let u = URL(string: withScheme), u.host() != nil else { return nil }
        return u
    }

    private func nilIfBlank(_ s: String) -> String? { s.trimmed.isEmpty ? nil : s.trimmed }

    private func save() {
        guard let me = app.currentMember?.id else { return }
        let trimmedLink = nilIfBlank(link)
        if let l = trimmedLink, Self.url(from: l) == nil {
            errorText = "That link doesn't look right. Check it and try again."
            return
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
            do {
                let id = try await TripService.save(id: item?.id, draft)
                if kind.tracksPeople, item == nil, going {
                    try? await TripService.setGoing(true, item: id, member: me)
                }
                FormHaptics.pick()
                onSaved(); dismiss()
            } catch {
                errorText = "Couldn't save. Try again."; working = false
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

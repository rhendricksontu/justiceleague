import SwiftUI
import Supabase

// MARK: - Date helpers

enum CalFmt {
    static var central: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = Config.timeZone
        return c
    }
    static func dayKey(_ date: Date, tz: TimeZone = Config.timeZone) -> String {
        let f = DateFormatter(); f.calendar = central; f.timeZone = tz
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
    static func dayKeyUTC(_ date: Date) -> String { dayKey(date, tz: TimeZone(identifier: "UTC")!) }

    static func time(_ date: Date) -> String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "h:mm a"
        return f.string(from: date)
    }
    static func shortDate(_ date: Date) -> String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "MMM d"
        return f.string(from: date)
    }
    static func dayHeader(_ date: Date) -> String {
        let cal = central
        if cal.isDateInToday(date) { return "TODAY" }
        if cal.isDateInTomorrow(date) { return "TOMORROW" }
        let f = DateFormatter(); f.timeZone = Config.timeZone
        f.dateFormat = cal.isDate(date, equalTo: Date(), toGranularity: .year) ? "EEEE, MMM d" : "EEE, MMM d, yyyy"
        return f.string(from: date).uppercased()
    }
    static func monthTitle(_ date: Date) -> String {
        let f = DateFormatter(); f.timeZone = Config.timeZone; f.dateFormat = "LLLL yyyy"
        return f.string(from: date)
    }
}

struct Occurrence: Identifiable, Hashable {
    let event: CalEvent
    let start: Date
    let end: Date
    let occKey: String
    var id: String { "\(event.id.uuidString)-\(occKey)" }
    var isMultiDay: Bool { !CalFmt.central.isDate(start, inSameDayAs: end) }
}

// A single day an occurrence appears on (a multi-day event yields one per day).
struct DaySlice: Identifiable, Hashable {
    let occ: Occurrence
    let day: Date
    let isStart: Bool
    let isEnd: Bool
    var id: String { "\(occ.event.id.uuidString)-\(occ.occKey)-\(CalFmt.dayKey(day))" }
}

// MARK: - Model

@MainActor
@Observable
final class CalendarModel {
    var events: [CalEvent] = []
    var rsvps: [EventRSVP] = []
    var notes: [String: String] = [:]      // "eventId-occKey" → per-occurrence note
    var exceptions: Set<String> = []       // "eventId-occKey" deleted occurrences
    var loading = true
    var currentMemberId: UUID?
    var errorText: String?

    private var channel: RealtimeChannelV2?
    private var listenTask: Task<Void, Never>?
    private var hasConnectedOnce = false
    private var db: SupabaseClient { SupabaseManager.client }

    struct Cached: Codable { var events: [CalEvent]; var rsvps: [EventRSVP] }
    private static let cacheFile = "ops-events.json"

    func start() async {
        // Instant paint from the last snapshot, then refresh.
        if events.isEmpty, let c = DiskCache.load(Cached.self, from: Self.cacheFile) {
            events = c.events; rsvps = c.rsvps; loading = false
        }
        await load()
        await subscribe()
    }
    func stop() {
        listenTask?.cancel(); listenTask = nil
        if let channel { Task { await db.removeChannel(channel) } }
        channel = nil
    }

    private func saveCache() {
        DiskCache.save(Cached(events: events, rsvps: rsvps), as: Self.cacheFile)
    }

    func load() async {
        // Independent fetches, so run them concurrently. Keep prior data if a
        // fetch fails (e.g. a transient/stale-token error) rather than wiping it.
        async let eventsFetch = GroupService.events()
        async let rsvpsFetch = GroupService.eventRSVPs()
        async let notesFetch = GroupService.eventNotes()
        async let exFetch = GroupService.eventExceptions()
        if let e = try? await eventsFetch { events = e }
        if let r = try? await rsvpsFetch { rsvps = r }
        if let n = try? await notesFetch {
            notes = Dictionary(n.map { (noteKey($0.eventId, $0.occurrence), $0.body) }, uniquingKeysWith: { a, _ in a })
        }
        if let x = try? await exFetch {
            exceptions = Set(x.map { noteKey($0.eventId, $0.occurrence) })
        }
        loading = false
        saveCache()
    }

    private func noteKey(_ eventId: UUID, _ occKey: String) -> String { "\(eventId.uuidString)-\(occKey)" }
    func isExcluded(_ eventId: UUID, _ occKey: String) -> Bool { exceptions.contains(noteKey(eventId, occKey)) }

    private func reloadExceptions() async {
        guard let x = try? await GroupService.eventExceptions() else { return }
        exceptions = Set(x.map { noteKey($0.eventId, $0.occurrence) })
    }

    // Delete just this occurrence of a recurring event.
    func deleteOccurrence(_ occ: Occurrence) async {
        do {
            try await GroupService.deleteEventOccurrence(eventId: occ.event.id, occurrence: occ.occKey)
            exceptions.insert(noteKey(occ.event.id, occ.occKey))
            rsvps.removeAll { $0.eventId == occ.event.id && $0.occurrence == occ.occKey }
            notes[noteKey(occ.event.id, occ.occKey)] = nil
        } catch { errorText = "Couldn't delete that event." }
    }

    // The per-occurrence override, if one was saved for this date.
    func occNote(_ eventId: UUID, _ occKey: String) -> String? { notes[noteKey(eventId, occKey)] }

    // What to display for an occurrence: its own note, else the shared description.
    func effectiveNote(_ occ: Occurrence) -> String {
        occNote(occ.event.id, occ.occKey) ?? (occ.event.description ?? "")
    }

    private func reloadNotes() async {
        guard let n = try? await GroupService.eventNotes() else { return }
        notes = Dictionary(n.map { (noteKey($0.eventId, $0.occurrence), $0.body) }, uniquingKeysWith: { a, _ in a })
    }

    // Save (or clear) the notes for one occurrence.
    func setNote(_ occ: Occurrence, _ body: String) async {
        do {
            try await GroupService.setEventNote(eventId: occ.event.id, occurrence: occ.occKey, body: body)
            let key = noteKey(occ.event.id, occ.occKey)
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { notes[key] = nil } else { notes[key] = trimmed }
        } catch { errorText = "Couldn't save notes." }
    }

    // MARK: incremental realtime — patch one row instead of reloading everything.

    private func refreshEvent(_ id: UUID) async {
        guard let ev = try? await GroupService.event(id: id) else { return }
        if let i = events.firstIndex(where: { $0.id == id }) { events[i] = ev } else { events.append(ev) }
        events.sort { $0.startsAt < $1.startsAt }
        saveCache()
    }
    private func removeEvent(_ id: UUID) {
        events.removeAll { $0.id == id }
        rsvps.removeAll { $0.eventId == id }   // cascade-deleted server-side too
        saveCache()
    }
    private func refreshRSVP(eventId: UUID, memberId: UUID, occurrence: String) async {
        guard let r = try? await GroupService.rsvp(eventId: eventId, memberId: memberId, occurrence: occurrence)
        else { return }
        rsvps.removeAll { $0.eventId == eventId && $0.memberId == memberId && $0.occurrence == occurrence }
        rsvps.append(r)
        saveCache()
    }
    private func removeRSVP(eventId: UUID, memberId: UUID, occurrence: String) {
        rsvps.removeAll { $0.eventId == eventId && $0.memberId == memberId && $0.occurrence == occurrence }
        saveCache()
    }

    private func subscribe() async {
        let channel = db.channel("public:calendar")
        self.channel = channel
        let evIns = channel.postgresChange(InsertAction.self, schema: "public", table: "events")
        let evUpd = channel.postgresChange(UpdateAction.self, schema: "public", table: "events")
        let evDel = channel.postgresChange(DeleteAction.self, schema: "public", table: "events")
        let rvIns = channel.postgresChange(InsertAction.self, schema: "public", table: "event_rsvps")
        let rvUpd = channel.postgresChange(UpdateAction.self, schema: "public", table: "event_rsvps")
        let rvDel = channel.postgresChange(DeleteAction.self, schema: "public", table: "event_rsvps")
        let noteIns = channel.postgresChange(InsertAction.self, schema: "public", table: "event_occurrence_notes")
        let noteUpd = channel.postgresChange(UpdateAction.self, schema: "public", table: "event_occurrence_notes")
        let noteDel = channel.postgresChange(DeleteAction.self, schema: "public", table: "event_occurrence_notes")
        let exIns = channel.postgresChange(InsertAction.self, schema: "public", table: "event_exceptions")
        let exDel = channel.postgresChange(DeleteAction.self, schema: "public", table: "event_exceptions")
        try? await channel.subscribeWithError()
        let dec = JSONDecoder()
        listenTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                // Gap-fill on reconnect (fall back to a full load).
                group.addTask {
                    for await status in SupabaseManager.client.realtimeV2.statusChange {
                        if case .connected = status { await self?.onReconnect() }
                    }
                }
                group.addTask { for await c in evIns {
                    if let r = try? c.decodeRecord(as: RealtimeIDRow.self, decoder: dec) { await self?.refreshEvent(r.id) }
                    else { await self?.load() } } }
                group.addTask { for await c in evUpd {
                    if let r = try? c.decodeRecord(as: RealtimeIDRow.self, decoder: dec) { await self?.refreshEvent(r.id) }
                    else { await self?.load() } } }
                group.addTask { for await c in evDel {
                    if let r = try? c.decodeOldRecord(as: RealtimeIDRow.self, decoder: dec) { await self?.removeEvent(r.id) }
                    else { await self?.load() } } }
                group.addTask { for await c in rvIns {
                    if let r = try? c.decodeRecord(as: RealtimeRSVPRow.self, decoder: dec) {
                        await self?.refreshRSVP(eventId: r.event_id, memberId: r.member_id, occurrence: r.occurrence)
                    } else { await self?.load() } } }
                group.addTask { for await c in rvUpd {
                    if let r = try? c.decodeRecord(as: RealtimeRSVPRow.self, decoder: dec) {
                        await self?.refreshRSVP(eventId: r.event_id, memberId: r.member_id, occurrence: r.occurrence)
                    } else { await self?.load() } } }
                group.addTask { for await c in rvDel {
                    if let r = try? c.decodeOldRecord(as: RealtimeRSVPRow.self, decoder: dec) {
                        await self?.removeRSVP(eventId: r.event_id, memberId: r.member_id, occurrence: r.occurrence)
                    } else { await self?.load() } } }
                group.addTask { for await _ in noteIns { await self?.reloadNotes() } }
                group.addTask { for await _ in noteUpd { await self?.reloadNotes() } }
                group.addTask { for await _ in noteDel { await self?.reloadNotes() } }
                group.addTask { for await _ in exIns { await self?.reloadExceptions() } }
                group.addTask { for await _ in exDel { await self?.reloadExceptions() } }
            }
        }
    }

    // First connect is the initial subscribe; later ones are reconnects, where we
    // resync in case events/RSVPs changed while the socket was down.
    private func onReconnect() async {
        if hasConnectedOnce { await load() }
        hasConnectedOnce = true
    }

    // Expand events into occurrences within [from, to].
    func occurrences(from: Date, to: Date) -> [Occurrence] {
        var out: [Occurrence] = []
        let cal = CalFmt.central
        for e in events {
            let duration = max(0, e.endsAt.timeIntervalSince(e.startsAt))
            if e.recurrence == .none {
                if e.startsAt <= to && e.startsAt.addingTimeInterval(duration) >= from {
                    out.append(Occurrence(event: e, start: e.startsAt, end: e.endsAt, occKey: CalFmt.dayKey(e.startsAt)))
                }
                continue
            }
            let untilKey = e.recurrenceUntil.map { CalFmt.dayKeyUTC($0) }
            var s = e.startsAt
            var guardN = 0
            while s <= to && guardN < 500 {
                let occKey = CalFmt.dayKey(s)
                if let uk = untilKey, occKey > uk { break }
                if !isExcluded(e.id, occKey), s.addingTimeInterval(duration) >= from {
                    out.append(Occurrence(event: e, start: s, end: s.addingTimeInterval(duration), occKey: occKey))
                }
                s = next(s, e.recurrence, cal)
                guardN += 1
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    private func next(_ d: Date, _ r: Recurrence, _ cal: Calendar) -> Date {
        switch r {
        case .daily:    return cal.date(byAdding: .day, value: 1, to: d) ?? d.addingTimeInterval(86400)
        case .weekly:   return cal.date(byAdding: .day, value: 7, to: d) ?? d.addingTimeInterval(604800)
        case .biweekly: return cal.date(byAdding: .day, value: 14, to: d) ?? d.addingTimeInterval(1209600)
        case .monthly:  return cal.date(byAdding: .month, value: 1, to: d) ?? d.addingTimeInterval(2629800)
        case .none:     return d.addingTimeInterval(1e12)
        }
    }

    func rsvps(for occ: Occurrence) -> [EventRSVP] {
        rsvps.filter { $0.eventId == occ.event.id && $0.occurrence == occ.occKey }
    }
    func myStatus(_ occ: Occurrence) -> RSVPStatus? {
        rsvps.first { $0.eventId == occ.event.id && $0.occurrence == occ.occKey && $0.memberId == currentMemberId }?.status
    }
    func counts(_ occ: Occurrence) -> (yes: Int, no: Int, maybe: Int) {
        let r = rsvps(for: occ)
        return (r.filter { $0.status == .yes }.count, r.filter { $0.status == .no }.count, r.filter { $0.status == .maybe }.count)
    }

    func setRSVP(_ occ: Occurrence, _ status: RSVPStatus) async {
        guard let me = currentMemberId else { return }
        do {
            if myStatus(occ) == status {
                try await GroupService.removeRSVP(eventId: occ.event.id, memberId: me, occurrence: occ.occKey)
            } else {
                try await GroupService.setRSVP(eventId: occ.event.id, memberId: me, occurrence: occ.occKey, status: status)
            }
            await load()
            await PlanReminders.refresh(me: me)   // going or not changes which plans remind you
        } catch { errorText = "Couldn't save your RSVP." }
    }

    func delete(_ event: CalEvent) async {
        do { try await GroupService.deleteEvent(id: event.id); await load() }
        catch { errorText = "Couldn't delete that event." }
    }
}

// MARK: - Calendar screen

struct CalendarView: View {
    // An event id to open straight into its detail (set when a Comms event card is
    // tapped); consumed once handled.
    @Binding var openEvent: UUID?
    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = CalendarModel()
    @State private var monthAnchor = CalFmt.central.date(from: CalFmt.central.dateComponents([.year, .month], from: Date())) ?? Date()
    @State private var selectedDay = Calendar(identifier: .gregorian).startOfDay(for: Date())
    @State private var showCreate = false
    @State private var editing: Occurrence?   // carries the date, so its notes always load
    @State private var detail: Occurrence?

    // Current month defaults to today (past events stay hidden), but extends back
    // when a past day is tapped on the grid so its event becomes visible. Other
    // months span from the 1st. Runs through a year out.
    private var windowStart: Date {
        let cal = CalFmt.central
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: monthAnchor)) ?? cal.startOfDay(for: monthAnchor)
        guard isCurrentMonth else { return monthStart }
        let today = cal.startOfDay(for: Date())
        return max(monthStart, min(today, cal.startOfDay(for: selectedDay)))
    }
    private var windowEnd: Date {
        CalFmt.central.date(byAdding: .month, value: 12, to: windowStart) ?? windowStart
    }

    private var isCurrentMonth: Bool {
        CalFmt.central.isDate(monthAnchor, equalTo: Date(), toGranularity: .month)
    }

    // One card per event, on its start day (or the window start if it began
    // earlier and spans into view), grouped by day.
    private var agenda: [(day: Date, items: [DaySlice])] {
        let cal = CalFmt.central
        var slices: [DaySlice] = []
        for o in model.occurrences(from: windowStart, to: windowEnd) {
            let startDay = cal.startOfDay(for: o.start)
            let endDay = cal.startOfDay(for: o.end)
            let cardDay = max(startDay, windowStart)
            guard cardDay <= windowEnd, endDay >= windowStart else { continue }
            slices.append(DaySlice(occ: o, day: cardDay,
                                   isStart: cal.isDate(cardDay, inSameDayAs: startDay),
                                   isEnd: cal.isDate(cardDay, inSameDayAs: endDay)))
        }
        let grouped = Dictionary(grouping: slices) { CalFmt.dayKey($0.day) }
        var result: [(day: Date, items: [DaySlice])] = grouped.keys.sorted().compactMap { key in
            guard let items = grouped[key], let first = items.first else { return nil }
            return (first.day, items.sorted { $0.occ.start < $1.occ.start })
        }
        // On the current month, always include today (empty → "No Events Today")
        // in chronological order so it anchors the view.
        if isCurrentMonth {
            let today = cal.startOfDay(for: Date())
            if !result.contains(where: { cal.isDate($0.day, inSameDayAs: today) }) {
                result.append((today, []))
                result.sort { $0.day < $1.day }
            }
        }
        return result
    }

    // Single-day events show a dot on their day; multi-day events show a line
    // spanning every day they cover.
    private var monthMarks: (dots: Set<String>, spans: Set<String>) {
        let cal = CalFmt.central
        let comps = cal.dateComponents([.year, .month], from: monthAnchor)
        guard let start = cal.date(from: comps),
              let end = cal.date(byAdding: DateComponents(month: 1, day: 1), to: start) else { return ([], []) }
        var dots = Set<String>()
        var spans = Set<String>()
        for o in model.occurrences(from: start, to: end) {
            if o.isMultiDay {
                var day = cal.startOfDay(for: o.start)
                let endDay = cal.startOfDay(for: o.end)
                var n = 0
                while day <= endDay && n < 90 {
                    spans.insert(CalFmt.dayKey(day))
                    day = cal.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86400)
                    n += 1
                }
            } else {
                dots.insert(CalFmt.dayKey(o.start))
            }
        }
        return (dots, spans)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollViewReader { proxy in
                    ScrollView {
                        // Lazy so a year of agenda cards only renders as it scrolls
                        // into view — no manual "reveal 10 more" paging to stall.
                        LazyVStack(spacing: 14) {
                            MonthGrid(monthAnchor: $monthAnchor, selectedDay: $selectedDay,
                                      dotDays: monthMarks.dots, spanDays: monthMarks.spans) { day in
                                selectedDay = day
                                // Small delay so the target day lays out before scrolling.
                                Task {
                                    try? await Task.sleep(for: .milliseconds(60))
                                    withAnimation { proxy.scrollTo("day-\(CalFmt.dayKey(day))", anchor: .top) }
                                }
                            }
                            .padding(.horizontal, 16).padding(.top, 8)

                            Divider().overlay(Theme.line).padding(.horizontal, 16)

                            if model.loading {
                                ProgressView().tint(Theme.accent).padding(.top, 30)
                            } else if agenda.isEmpty {
                                emptyState
                            } else {
                                ForEach(agenda, id: \.day) { section in
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(CalFmt.dayHeader(section.day))
                                            .font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(.black)
                                            .padding(.horizontal, 16)
                                        if section.items.isEmpty {
                                            Text("No Events Today")
                                                .font(Theme.label(14, weight: .medium)).foregroundStyle(.black)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(16)
                                                .background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 14))
                                                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
                                                .padding(.horizontal, 16)
                                        } else {
                                            ForEach(section.items) { slice in
                                                EventCard(slice: slice, model: model, onOpen: { detail = slice.occ })
                                                    .padding(.horizontal, 16)
                                            }
                                        }
                                    }
                                    .id("day-\(CalFmt.dayKey(section.day))")
                                }
                            }
                        }
                        .padding(.bottom, 30)
                    }
                    .refreshable { await model.load() }
                }
            }
            .reservesTabBar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle(Copy.calendarTitle, size: 20) }
                BareToolbarItem(.topBarTrailing) {
                    Button { showCreate = true } label: { BarIcon("calendar.badge.plus") }
                }
            }
            .task { model.currentMemberId = app.currentMember?.id; await model.start() }
            #if DEBUG
            .task {   // Dev shortcut: OPEN_EVENT=<uuid> opens that event.
                if let v = ProcessInfo.processInfo.environment["OPEN_EVENT"], let id = UUID(uuidString: v) { openEvent = id }
                if ProcessInfo.processInfo.environment["NEW_EVENT"] != nil { showCreate = true }
            }
            #endif
            // A Comms event card asked to open a specific event — present its detail
            // once the event is loaded (fetching first if needed), then consume it.
            .task(id: openEvent) {
                guard let id = openEvent else { return }
                if !model.events.contains(where: { $0.id == id }) { await model.load() }
                if let ev = model.events.first(where: { $0.id == id }) {
                    detail = Occurrence(event: ev, start: ev.startsAt, end: ev.endsAt,
                                        occKey: CalFmt.dayKey(ev.startsAt))
                }
                openEvent = nil
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await app.onForeground(); await model.load() }
            }
            .onDisappear {
                model.stop()
                // Leaving Ops resets to the current month with today selected.
                monthAnchor = CalFmt.central.date(from: CalFmt.central.dateComponents([.year, .month], from: Date())) ?? Date()
                selectedDay = Calendar(identifier: .gregorian).startOfDay(for: Date())
            }
            .sheet(isPresented: $showCreate) { EventEditView(model: model, editing: nil, initialDay: selectedDay).flyUpSheet() }
            .sheet(item: $editing) { occ in
                EventEditView(model: model, editing: occ.event, occ: occ).flyUpSheet()
            }
            .sheet(item: $detail) { occ in
                EventDetailView(occ: occ, model: model,
                                canManage: occ.event.createdBy == app.currentMember?.id || app.currentMember?.isAdmin == true,
                                onEdit: { detail = nil; editing = occ })
                    .flyUpSheet()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "calendar").font(.system(size: 34)).foregroundStyle(.black)
            Text("No upcoming events.").font(Theme.label(15, weight: .bold)).foregroundStyle(.black)
            Text("Tap the calendar icon to add one.").font(Theme.label(13)).foregroundStyle(.black)
        }
        .frame(maxWidth: .infinity).padding(.top, 50)
    }
}

// MARK: - Month grid

struct MonthGrid: View {
    @Binding var monthAnchor: Date
    @Binding var selectedDay: Date
    let dotDays: Set<String>
    let spanDays: Set<String>
    let onSelect: (Date) -> Void

    private let cal = CalFmt.central
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button { shift(-1) } label: { Image(systemName: "chevron.left").foregroundStyle(.black) }
                Spacer()
                Text(CalFmt.monthTitle(monthAnchor)).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                Spacer()
                Button { shift(1) } label: { Image(systemName: "chevron.right").foregroundStyle(.black) }
            }
            LazyVGrid(columns: cols, spacing: 2) {
                // Index-based id: the weekday letters repeat ("T", "S"), so id:\.self
                // would collapse the duplicates and drop Thursday and Saturday.
                ForEach(Array(["S", "M", "T", "W", "T", "F", "S"].enumerated()), id: \.offset) { _, d in
                    Text(d).font(Theme.label(11, weight: .bold)).foregroundStyle(Theme.textDim)
                }
                ForEach(Array(days.enumerated()), id: \.offset) { _, day in
                    if let day { dayCell(day) } else { Color.clear.frame(height: 38) }
                }
            }
        }
        .padding(14)
        .background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
    }

    private func dayCell(_ day: Date) -> some View {
        let key = CalFmt.dayKey(day)
        let isSelected = cal.isDate(day, inSameDayAs: selectedDay)
        let isToday = cal.isDateInToday(day)
        let markColor = isSelected ? Theme.onPrimary : Theme.accent
        let weekday = cal.component(.weekday, from: day)   // 1 = Sun … 7 = Sat
        let covered = spanDays.contains(key)
        let hasDot = dotDays.contains(key)
        // The span line connects to a neighbor only within the same week row.
        let contLeft = covered && weekday != 1 &&
            (cal.date(byAdding: .day, value: -1, to: day).map { spanDays.contains(CalFmt.dayKey($0)) } ?? false)
        let contRight = covered && weekday != 7 &&
            (cal.date(byAdding: .day, value: 1, to: day).map { spanDays.contains(CalFmt.dayKey($0)) } ?? false)
        return Button { onSelect(day) } label: {
            VStack(spacing: 2) {
                Text("\(cal.component(.day, from: day))")
                    .font(Theme.label(14, weight: isToday ? .bold : .regular))
                    .foregroundStyle(isSelected ? Theme.onPrimary : .black)
                ZStack {
                    if covered {
                        UnevenRoundedRectangle(
                            topLeadingRadius: contLeft ? 0 : 3, bottomLeadingRadius: contLeft ? 0 : 3,
                            bottomTrailingRadius: contRight ? 0 : 3, topTrailingRadius: contRight ? 0 : 3)
                            .fill(markColor)
                            .frame(height: 4)
                            .padding(.leading, contLeft ? 0 : 6)
                            .padding(.trailing, contRight ? 0 : 6)
                    }
                    // A node dot at each day makes the span read as connected.
                    if covered || hasDot {
                        Circle().fill(markColor).frame(width: 6, height: 6)
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 6)
            }
            .frame(maxWidth: .infinity).frame(height: 38)
            .background(isSelected ? Theme.accent : (isToday ? Theme.surfaceHi : .clear))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private var days: [Date?] {
        let comps = cal.dateComponents([.year, .month], from: monthAnchor)
        guard let first = cal.date(from: comps),
              let range = cal.range(of: .day, in: .month, for: first) else { return [] }
        let leading = cal.component(.weekday, from: first) - 1  // Sunday = 1
        var result: [Date?] = Array(repeating: nil, count: leading)
        for d in range { result.append(cal.date(byAdding: .day, value: d - 1, to: first)) }
        while result.count % 7 != 0 { result.append(nil) }
        return result
    }

    private func shift(_ months: Int) {
        if let d = cal.date(byAdding: .month, value: months, to: monthAnchor) { monthAnchor = d }
    }
}

// MARK: - Event card (agenda row)

struct EventCard: View {
    let slice: DaySlice
    let model: CalendarModel
    let onOpen: () -> Void
    @Environment(\.openURL) private var openURL

    private var occ: Occurrence { slice.occ }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(occ.event.title).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                            .lineLimit(1)
                        if occ.isMultiDay {
                            Text("MULTI-DAY").font(Theme.label(9, weight: .bold)).foregroundStyle(Theme.onPrimary)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Theme.accent).clipShape(Capsule())
                        }
                    }
                    Text(timeText).font(Theme.label(13)).foregroundStyle(.black)
                    if occ.event.hasLocation, let loc = occ.event.location {
                        Button { openInMaps(loc) } label: {
                            Label(loc, systemImage: "mappin.and.ellipse")
                                .font(Theme.label(13, weight: .medium)).foregroundStyle(Theme.accent).lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 10) {
                        if occ.event.recurrence != .none {
                            Label(occ.event.recurrence.shortLabel, systemImage: "repeat")
                                .font(Theme.label(11, weight: .bold)).foregroundStyle(Theme.accent)
                        }
                        let c = model.counts(occ)
                        Text("✓ \(c.yes)   ? \(c.maybe)   ✗ \(c.no)")
                            .font(Theme.label(12, weight: .bold)).foregroundStyle(.black)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.black)
            }
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }

            // RSVP once, on the event's starting day.
            if slice.isStart {
                HStack(spacing: 8) {
                    ForEach(RSVPStatus.allCases, id: \.self) { status in
                        let mine = model.myStatus(occ) == status
                        Button { Task { await model.setRSVP(occ, status) } } label: {
                            Text(status.label)
                                .font(Theme.label(13, weight: .bold))
                                .frame(maxWidth: .infinity).padding(.vertical, 7)
                                .background(mine ? color(status) : Theme.surfaceHi)
                                .foregroundStyle(mine ? Theme.onPrimary : .black)
                                .clipShape(Capsule())
                                .overlay(Capsule().strokeBorder(color(status).opacity(mine ? 1 : 0.4)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .background(Theme.surface).clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
    }

    // "5:00 PM to 8:00 PM" for a single day; the full start-to-end span for a
    // multi-day event (shown on its single card).
    private var timeText: String {
        if !occ.isMultiDay { return "\(CalFmt.time(occ.start)) to \(CalFmt.time(occ.end))" }
        return "\(CalFmt.shortDate(occ.start)), \(CalFmt.time(occ.start)) to \(CalFmt.shortDate(occ.end)), \(CalFmt.time(occ.end))"
    }

    private func openInMaps(_ location: String) {
        let q = location.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "http://maps.apple.com/?q=\(q)") { openURL(url) }
    }

    private func color(_ s: RSVPStatus) -> Color {
        switch s { case .yes: return Theme.accent; case .no: return Theme.warning; case .maybe: return Avatars.badgeGreen }
    }
}

// Renders event notes: bullet lines (- / * / •) get a hanging bullet, blank
// lines become spacing, everything else is a readable paragraph.
struct EventNotesView: View {
    let text: String

    private struct Line: Identifiable { let id: Int; let raw: String }
    private var lines: [Line] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .enumerated().map { Line(id: $0.offset, raw: $0.element) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(lines) { line in
                let trimmed = line.raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Color.clear.frame(height: 2)
                } else if let bullet = bulletBody(trimmed) {
                    HStack(alignment: .top, spacing: 8) {
                        Text("•").font(Theme.label(15, weight: .bold)).foregroundStyle(.black)
                        Text(bullet).font(Theme.label(15)).foregroundStyle(.black)
                            .fixedSize(horizontal: false, vertical: true)
                            .lineSpacing(2)
                        Spacer(minLength: 0)
                    }
                } else {
                    Text(line.raw).font(Theme.label(15)).foregroundStyle(.black)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(2)
                }
            }
        }
    }

    // Returns the text after a leading bullet marker, or nil if the line isn't a bullet.
    private func bulletBody(_ line: String) -> String? {
        for marker in ["- ", "* ", "• ", "– "] where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count))
        }
        return nil
    }
}

// MARK: - Event detail

struct EventDetailView: View {
    let occ: Occurrence
    let model: CalendarModel
    let canManage: Bool
    let onEdit: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var confirmDelete = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .top) {
                                    Text(occ.event.title).font(Theme.label(20, weight: .heavy)).foregroundStyle(.black)
                                    Spacer()
                                    if canManage {
                                        Button { onEdit() } label: {
                                            Image(systemName: "pencil").font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                                        }
                                        .accessibilityLabel("Edit event")
                                    }
                                }
                                Label(dateLine, systemImage: "clock").font(Theme.label(14)).foregroundStyle(.black)
                                if occ.event.recurrence != .none {
                                    Label(occ.event.recurrence.label, systemImage: "repeat").font(Theme.label(13)).foregroundStyle(.black)
                                }
                                if occ.event.hasLocation, let loc = occ.event.location {
                                    Button { openInMaps(loc) } label: {
                                        Label(loc, systemImage: "mappin.and.ellipse")
                                            .font(Theme.label(14, weight: .medium)).foregroundStyle(Theme.accent)
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                Text("Added by \(occ.event.creatorName)").font(Theme.label(12)).foregroundStyle(.black)

                                // Notes live in this same card, edited via the one pencil above.
                                notesSection
                            }
                        }

                        FieldPanel {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("YOUR RSVP").font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(.black)
                                HStack(spacing: 8) {
                                    ForEach(RSVPStatus.allCases, id: \.self) { status in
                                        let mine = model.myStatus(occ) == status
                                        Button { Task { await model.setRSVP(occ, status) } } label: {
                                            Text(status.label)
                                                .font(Theme.label(13, weight: .bold))
                                                .frame(maxWidth: .infinity).padding(.vertical, 7)
                                                .background(mine ? color(status) : Theme.surfaceHi)
                                                .foregroundStyle(mine ? Theme.onPrimary : .black)
                                                .clipShape(Capsule())
                                                .overlay(Capsule().strokeBorder(color(status).opacity(mine ? 1 : 0.4)))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                if !model.rsvps(for: occ).isEmpty {
                                    Divider().overlay(Theme.accentDeep)
                                    Text("ALL RSVPS").font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(.black)
                                    rsvpList
                                }
                            }
                        }

                        TripDetailsPanel(event: occ.event)

                        #if !JUSTICE_LEAGUE
                        EventSignupsPanel(occ: occ)
                        #endif

                        if canManage {
                            Button("DELETE EVENT") { confirmDelete = true }
                                .buttonStyle(ActionButtonStyle(tint: Theme.warning, fg: Theme.onPrimary))
                        }
                    }
                    .padding(20)
                }
                #if DEBUG
                .defaultScrollAnchor(ProcessInfo.processInfo.environment["EVENT_SCROLL"] != nil ? .bottom : nil)
                #endif
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle("Special Event", size: 20) }
            }
            .hostsSheets()   // for the plans, costs and sign-ups panels
            .confirmationDialog("Delete event?", isPresented: $confirmDelete, titleVisibility: .visible) {
                if occ.event.recurrence != .none {
                    Button("Delete This Event Only", role: .destructive) {
                        Task { await model.deleteOccurrence(occ); dismiss() }
                    }
                    Button("Delete All Events in Series", role: .destructive) {
                        Task { await model.delete(occ.event); dismiss() }
                    }
                } else {
                    Button("Delete", role: .destructive) {
                        Task { await model.delete(occ.event); dismiss() }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(occ.event.recurrence == .none
                     ? "This removes the event, its RSVPs, and any plans, shared costs and attachments."
                     : "This is a repeating event. Delete just this date, or the whole series? Deleting the series also removes its plans, shared costs and attachments.")
            }
        }
    }

    // Notes shown inside the details card. Add/Edit Notes opens the same editor as
    // the pencil. Others see notes only when present.
    @ViewBuilder
    private var notesSection: some View {
        let desc = model.effectiveNote(occ)
        let hasNotes = !desc.isEmpty
        if hasNotes || canManage {
            Divider().overlay(Theme.accentDeep).padding(.top, 4)
            HStack {
                Text("EVENT NOTES").font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(.black)
                Spacer()
                if canManage {
                    Button(hasNotes ? "Edit Notes" : "Add Notes") { onEdit() }
                        .font(Theme.label(13, weight: .bold)).foregroundStyle(Theme.accent)
                }
            }
            .padding(.top, 4)
            if hasNotes {
                EventNotesView(text: desc)
            } else {
                Text("No notes yet.").font(Theme.label(14)).foregroundStyle(Theme.textDim)
            }
        }
    }

    private var dateLine: String {
        if occ.isMultiDay {
            return "\(CalFmt.shortDate(occ.start)), \(CalFmt.time(occ.start)) to \(CalFmt.shortDate(occ.end)), \(CalFmt.time(occ.end))"
        }
        return "\(CalFmt.dayHeader(occ.start).capitalized), \(CalFmt.time(occ.start)) to \(CalFmt.time(occ.end))"
    }

    private func openInMaps(_ location: String) {
        let q = location.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "http://maps.apple.com/?q=\(q)") { openURL(url) }
    }

    private var rsvpList: some View {
        let r = model.rsvps(for: occ)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach([RSVPStatus.yes, .maybe, .no], id: \.self) { status in
                let names = r.filter { $0.status == status }.compactMap { $0.member?.displayName }.sorted()
                if !names.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text(badge(status)).font(Theme.label(13, weight: .bold)).foregroundStyle(color(status))
                            .frame(width: 62, alignment: .leading)
                        Text(names.joined(separator: ", ")).font(Theme.label(14)).foregroundStyle(.black)
                        Spacer()
                    }
                }
            }
        }
    }

    private func badge(_ s: RSVPStatus) -> String { s.label }   // Yes / Maybe / No, matching the buttons
    private func color(_ s: RSVPStatus) -> Color {
        switch s { case .yes: return Theme.accent; case .no: return Theme.warning; case .maybe: return Avatars.badgeGreen }
    }
}

#if !JUSTICE_LEAGUE
// Sign-ups linked to an event: on the event page, and in the new-event flow.
// A repeating event shows the ones for this date (or with no date of their own).
struct EventSignupsPanel: View {
    let occ: Occurrence
    @Environment(AppState.self) private var app
    @State private var signups: [SignupSheet] = []
    @State private var openSignup: SignupSheet?
    @State private var addingSignup = false

    var body: some View {
        FieldPanel {
            VStack(alignment: .leading, spacing: 12) {
                Text("SIGN-UPS").font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(.black)
                if signups.isEmpty {
                    Text("Need meals, food or helpers for this? Post a sign-up and it will show here.")
                        .font(Theme.label(14)).foregroundStyle(Theme.textDim)
                }
                ForEach(signups) { s in
                    Button { openSignup = s } label: { SignupCard(sheet: s, me: app.currentMember?.id) }
                        .buttonStyle(.plain)
                }
                Button { addingSignup = true } label: {
                    Label("Add a Sign-Up", systemImage: "list.clipboard")
                        .font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.accent)
                }
            }
        }
        .task { await load() }
        #if DEBUG
        .task {   // Dev shortcut: ADD_SIGNUP=1 opens the linked sign-up editor.
            if ProcessInfo.processInfo.environment["ADD_SIGNUP"] != nil {
                try? await Task.sleep(for: .milliseconds(600)); addingSignup = true
            }
        }
        #endif
        .screenSheet(item: $openSignup) { s in
            NavigationStack {
                SignupDetailView(sheet: s, onChanged: { Task { await load() } })
            }
            .flyUpSheet()
        }
        .screenSheet(isPresented: $addingSignup) {
            SignupEditorSheet(sheet: nil, linkTo: occ) { Task { await load() } }
                .flyUpSheet()
        }
    }

    private func load() async {
        guard let all = try? await SignupService.sheets(forEvent: occ.event.id) else { return }
        let day = CalFmt.dayKey(occ.start)
        signups = occ.event.recurrence == .none ? all : all.filter { s in
            s.dates.isEmpty || s.dates.contains { SignupDate.key($0) == day }
        }
    }
}
#endif

// MARK: - Create / edit

struct EventEditView: View {
    let model: CalendarModel
    let editing: CalEvent?
    var occ: Occurrence? = nil      // edit mode: the date whose notes are shown
    var initialDay: Date? = nil   // date the user had selected on the calendar (create mode)
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var location = ""
    @State private var start = Date()
    @State private var end = Date().addingTimeInterval(3600)
    @State private var recurrence: Recurrence = .none
    @State private var hasUntil = false
    @State private var until = Date().addingTimeInterval(60 * 86400)
    @State private var notes = ""
    @State private var working = false
    @State private var errorText: String?
    // Set once a new event is saved: the sheet moves on to plans and sign-ups.
    @State private var created: Occurrence?
    // Form flow: which field has the keyboard, and which inline picker is open.
    enum Field: Hashable { case title, location }
    @FocusState private var focus: Field?
    @State private var openPicker: String?
    private let fieldOrder: [Field] = [.title, .location]

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                if let occ = created {
                    extrasStep(occ)
                } else {
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 12) {
                                fieldLabel("TITLE")
                                inputField($title)
                                    .textInputAutocapitalization(.words)
                                    .formField(Field.title, focus: $focus, order: fieldOrder)
                                fieldLabel("LOCATION")
                                inputField($location)
                                    .textContentType(.fullStreetAddress)
                                    .autocorrectionDisabled()
                                    .formField(Field.location, focus: $focus, order: fieldOrder)
                            }
                        }
                        FieldPanel {
                            VStack(alignment: .leading, spacing: 12) {
                                FormDateTimeRow(title: "Starts", value: Binding(
                                    get: { start },
                                    set: { newStart in
                                        // Move the end by the same amount so changing the start
                                        // keeps the event's length intact.
                                        end = end.addingTimeInterval(newStart.timeIntervalSince(start))
                                        start = newStart
                                    }
                                ), id: "start", open: $openPicker)
                                FormDateTimeRow(title: "Ends", value: Binding(
                                    get: { end },
                                    set: { end = max($0, start) }
                                ), from: start, id: "end", open: $openPicker)
                                Divider().overlay(Theme.accentDeep)
                                Picker("Repeat", selection: $recurrence) {
                                    ForEach(Recurrence.allCases, id: \.self) { Text($0.label).tag($0) }
                                }
                                .tint(Theme.accent).font(Theme.label(15))
                                if recurrence != .none {
                                    Toggle("End repeat on a date", isOn: $hasUntil.animation(.snappy(duration: 0.25)))
                                        .tint(Theme.accent).font(Theme.label(15)).foregroundStyle(.black)
                                    if hasUntil {
                                        FormDateRow(title: "Until", date: $until, from: start, id: "until", open: $openPicker)
                                    }
                                }
                            }
                        }
                        if editing == nil || occ != nil {
                            // Notes. On a repeating event they belong to one date.
                            FieldPanel {
                                VStack(alignment: .leading, spacing: 8) {
                                    fieldLabel("NOTES")
                                    if let occ, occ.event.recurrence != .none {
                                        Text("These notes apply to \(CalFmt.shortDate(occ.start)) only.")
                                            .font(Theme.label(11, weight: .bold)).foregroundStyle(Theme.accent)
                                    }
                                    Text("Optional. Start a line with “- ” for bullet points.")
                                        .font(Theme.label(11)).foregroundStyle(Theme.textDim)
                                    CursorStableTextEditor(text: $notes, size: 15)
                                        .frame(minHeight: 110)
                                        .padding(8).background(Theme.surfaceHi)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))
                                }
                            }
                        }
                        if let e = errorText { Text(e).font(Theme.label(13)).foregroundStyle(Theme.warning) }

                        Button { save() } label: {
                            if working { ProgressView().tint(.black) } else { Text(editing == nil ? "CREATE EVENT" : "SAVE CHANGES") }
                        }
                        .buttonStyle(ActionButtonStyle())
                        .disabled(working || title.trimmed.isEmpty)
                        if editing == nil, let next = nextStepHint {
                            Text(next).font(Theme.label(12)).foregroundStyle(Theme.textDim)
                                .multilineTextAlignment(.center).frame(maxWidth: .infinity)
                        }
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
                .formRevealsPickers(openPicker, proxy: proxy)
                .formClosesPickerOnFocus(focus, open: $openPicker)
                }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    StencilTitle(created != nil ? "Event Created" : editing == nil ? "New Event" : "Edit Event", size: 20)
                }
            }
            .interactiveDismissDisabled(working)
            .hostsSheets()   // for the plans and sign-ups step
            .formKeyboardBar($focus, order: fieldOrder)
            .onAppear(perform: prime)
            .task {   // A new event starts with the keyboard on the title.
                guard editing == nil else { return }
                try? await Task.sleep(for: .milliseconds(450))
                focus = .title
            }
            #if DEBUG
            .task {   // Dev shortcut: FORM_PICKER=<id> opens that inline picker.
                if let id = ProcessInfo.processInfo.environment["FORM_PICKER"] {
                    try? await Task.sleep(for: .milliseconds(700)); focus = nil; openPicker = id
                }
                // NEW_EVENT_SAVE=<title> fills the form and creates it.
                if editing == nil, let t = ProcessInfo.processInfo.environment["NEW_EVENT_SAVE"] {
                    try? await Task.sleep(for: .milliseconds(900))
                    title = t; location = "Ludivine, OKC"; notes = "- Dress up a little\n- Bring cash for valet"
                    try? await Task.sleep(for: .milliseconds(1200)); save()
                }
            }
            #endif
        }
    }

    // What the second step will offer, so the creator knows it's coming.
    private var nextStepHint: String? {
        #if JUSTICE_LEAGUE
        recurrence == .none ? "Next you can add plans and shared costs." : nil
        #else
        recurrence == .none ? "Next you can add plans, shared costs and sign-ups." : "Next you can add sign-ups."
        #endif
    }

    private var hasExtras: Bool { nextStepHint != nil }

    // Step two of creating: the new event's plans and sign-ups, right here.
    private func extrasStep(_ occ: Occurrence) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                FieldPanel {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("\(occ.event.title) is on the calendar.", systemImage: "checkmark.circle.fill")
                            .font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                        Text("You're down as going. Add plans or sign-ups now, or anytime from the event.")
                            .font(Theme.label(13)).foregroundStyle(.black)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if occ.event.recurrence == .none {
                    TripDetailsPanel(event: occ.event)
                }
                #if !JUSTICE_LEAGUE
                EventSignupsPanel(occ: occ)
                #endif
                Button("DONE") { dismiss() }
                    .buttonStyle(ActionButtonStyle())
            }
            .padding(20)
        }
    }

    private func prime() {
        guard let e = editing else {
            // Create mode: default to the day selected on the calendar, keeping
            // the current time of day.
            if let day = initialDay {
                let cal = CalFmt.central
                let t = cal.dateComponents([.hour, .minute], from: Date())
                var comps = cal.dateComponents([.year, .month, .day], from: day)
                comps.hour = t.hour; comps.minute = t.minute
                let s = cal.date(from: comps) ?? day
                start = s
                end = s.addingTimeInterval(3600)
            }
            return
        }
        title = e.title
        location = e.location ?? ""
        if let occ { notes = model.effectiveNote(occ) }
        start = e.startsAt
        end = e.endsAt
        recurrence = e.recurrence
        if let u = e.recurrenceUntil { hasUntil = true; until = u }
    }

    private func save() {
        guard let me = app.currentMember?.id else { return }
        errorText = nil
        working = true
        let untilStr = (recurrence != .none && hasUntil) ? CalFmt.dayKey(until) : nil
        Task {
            do {
                if let e = editing {
                    // Notes are edited separately (per occurrence), so leave the
                    // event's shared description untouched here.
                    // A one-time event keeps its notes on the event itself (so clearing them
                    // sticks); a repeating event's notes belong to the date being edited.
                    let oneTime = occ != nil && e.recurrence == .none
                    try await GroupService.updateEvent(id: e.id, title: title.trimmed,
                                                        description: oneTime ? notes.trimmed : e.description,
                                                        location: location.trimmed, startsAt: start, endsAt: end,
                                                        recurrence: recurrence, recurrenceUntil: untilStr)
                    if let occ {
                        if oneTime {
                            if model.occNote(e.id, occ.occKey) != nil { await model.setNote(occ, "") }
                        } else if notes.trimmed != model.effectiveNote(occ).trimmed {
                            await model.setNote(occ, notes)
                        }
                    }
                } else {
                    let id = try await GroupService.createEvent(createdBy: me, title: title.trimmed, description: notes.trimmed,
                                                                 location: location.trimmed, startsAt: start, endsAt: end,
                                                                 recurrence: recurrence, recurrenceUntil: untilStr)
                    // The creator is going. A repeating event's RSVPs are per date,
                    // so this covers the first one.
                    try? await GroupService.setRSVP(eventId: id, memberId: me, occurrence: CalFmt.dayKey(start), status: .yes)
                    await model.load()
                    if hasExtras, let ev = model.events.first(where: { $0.id == id }) {
                        focus = nil
                        withAnimation(.snappy(duration: 0.3)) {
                            created = Occurrence(event: ev, start: ev.startsAt, end: ev.endsAt, occKey: CalFmt.dayKey(ev.startsAt))
                        }
                    } else {
                        dismiss()
                    }
                    working = false
                    return
                }
                await model.load()
                dismiss()
            } catch {
                // The write may actually have gone through (a lost response), so
                // refresh and tell the user to check before creating a duplicate.
                await model.load()
                errorText = "Couldn't confirm the event saved. Check the calendar before creating it again."
            }
            working = false
        }
    }
}

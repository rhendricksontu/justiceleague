import SwiftUI
import PhotosUI
import QuickLook
import UniformTypeIdentifiers

// The plans section of an event's detail: reservations, flights, lodging and other
// plans (by day or by type), shared costs, and (Justice League) the packing list. Works
// for a local dinner as well as a trip. Everything is optional; an event with nothing
// added shows a single "Add Plans" button.
struct TripDetailsPanel: View {
    let event: CalEvent
    @Environment(AppState.self) private var app
    @State private var model: TripModel
    @AppStorage("tripViewByDay") private var byDay = true

    @State private var editor: EditorTarget?
    @State private var costEditor: CostTarget?
    @State private var showChecklist = false
    @State private var detailItem: UUID?             // itinerary row opened in a sheet
    @State private var confirmDelete: TripItem?
    @State private var attachTarget: UUID?
    @State private var showPhotoPicker = false
    @State private var photoPick: PhotosPickerItem?
    @State private var showFilePicker = false
    @State private var uploading: UUID?
    @State private var previewURL: URL?
    @State private var errorText: String?

    struct EditorTarget: Identifiable { let id = UUID(); let kind: TripKind; let item: TripItem? }
    struct CostTarget: Identifiable { let id = UUID(); let expense: TripExpense? }

    init(event: CalEvent) {
        self.event = event
        _model = State(initialValue: TripModel(eventId: event.id))
    }

    private var me: UUID? { app.currentMember?.id }
    private var isAdmin: Bool { app.currentMember?.isAdmin == true }
    // Plans belong to the whole event, so a repeating event would show the same plans on
    // every date. New plans can't be added to one; any already there still show.
    private var canAdd: Bool { event.recurrence == .none }

    var body: some View {
        VStack(spacing: 16) {
            if canAdd && model.loaded && model.isEmpty && !showChecklist {
                addMenu { bigAddLabel }
            }
            if !model.items.isEmpty { itemsPanel }
            if !model.expenses.isEmpty || !model.payments.isEmpty {
                TripCostsPanel(model: model, event: event,
                               onAdd: { costEditor = CostTarget(expense: nil) },
                               onEdit: { costEditor = CostTarget(expense: $0) })
            }
            #if JUSTICE_LEAGUE
            if !model.checklist.isEmpty || showChecklist {
                EventChecklistPanel(model: model, event: event, startFocused: showChecklist && model.checklist.isEmpty)
            }
            #endif
            if let errorText {
                Text(errorText).font(Theme.label(13)).foregroundStyle(Theme.warning)
            }
        }
        .task(id: event.id) { await model.start() }
        .onDisappear { model.stop() }
        // Plans changed (yours or someone else's, live): re-plan your reminders.
        .onChange(of: model.items) { _, _ in
            if let me { Task { await PlanReminders.refresh(me: me) } }
        }
        #if DEBUG
        .task {   // Dev shortcuts: TRIP_ADD=<flight|lodging|reservation|other|cost|packing> opens that editor.
            if !TripItemEditor.tripAddFired, let k = ProcessInfo.processInfo.environment["TRIP_ADD"] {
                TripItemEditor.tripAddFired = true
                try? await Task.sleep(for: .milliseconds(900))
                if k == "cost" { costEditor = CostTarget(expense: nil) }
                else if k == "packing" { showChecklist = true }
                else if let kind = TripKind(rawValue: k) { editor = EditorTarget(kind: kind, item: nil) }
            }
            if ProcessInfo.processInfo.environment["TRIP_BY_TYPE"] != nil { byDay = false }
            if ProcessInfo.processInfo.environment["TRIP_BY_DAY"] != nil { byDay = true }
            if ProcessInfo.processInfo.environment["TRIP_DELETE_EVENT"] == event.id.uuidString {
                for _ in 0..<40 where !model.loaded { try? await Task.sleep(for: .milliseconds(250)) }
                try? await GroupService.deleteEvent(id: event.id)
            }
            if let other = ProcessInfo.processInfo.environment["TRIP_SELFTEST"].flatMap(UUID.init(uuidString:)) {
                await selfTest(other: other)
            }
        }
        #endif
        .screenSheet(item: $editor) { t in
            TripItemEditor(event: event, kind: t.kind, item: t.item, people: model.activeMembers) { Task { await model.load() } }
                .flyUpSheet()
        }
        .screenSheet(item: $costEditor) { t in
            TripCostEditor(model: model, event: event, expense: t.expense) { Task { await model.load() } }
                .flyUpSheet()
        }
        .screenSheet(item: Binding(get: { detailItem.map { IDBox(id: $0) } }, set: { detailItem = $0?.id })) { box in
            itemSheet(box.id)
        }
        .alert("Delete this?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
               presenting: confirmDelete) { item in
            Button("Delete", role: .destructive) {
                Task { try? await TripService.delete(item); await model.load() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("\(item.title) will be removed for everyone\(item.files.isEmpty ? "" : ", with its attachments").")
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoPick, matching: .images)
        .onChange(of: photoPick) { _, pick in
            guard let pick, let target = attachTarget else { return }
            photoPick = nil
            Task { await uploadPhoto(pick, to: target) }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.pdf, .image]) { result in
            guard case .success(let url) = result, let target = attachTarget else { return }
            Task { await uploadFile(url, to: target) }
        }
        .quickLookPreview($previewURL)
    }

    private struct IDBox: Identifiable { let id: UUID }

    #if DEBUG
    // Dev self-test: TRIP_SELFTEST=<another member's id> runs attachments, costs, payments
    // (and the packing list in Justice League) through the same calls the buttons use,
    // printing SELFTEST lines, then opens the PDF in Quick Look.
    private func selfTest(other: UUID) async {
        func log(_ s: String) { print("SELFTEST \(s)"); fflush(stdout) }
        for _ in 0..<40 where !model.loaded { try? await Task.sleep(for: .milliseconds(250)) }
        guard let me, let item = model.items.first(where: { $0.kind == .flight }) ?? model.items.first else { log("FAIL no item"); return }
        do {
            let img = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { c in
                UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            }
            try await TripService.attach(item: item.id, member: me, data: img.jpegData(compressionQuality: 0.8)!,
                                         name: "Photo.jpg", mime: "image/jpeg", ext: "jpg")
            let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { c in
                c.beginPage()
                ("BOARDING PASS  \(item.title)" as NSString).draw(at: CGPoint(x: 60, y: 80),
                    withAttributes: [.font: UIFont.boldSystemFont(ofSize: 28)])
            }
            try await TripService.attach(item: item.id, member: me, data: pdf, name: "Boarding Pass.pdf", mime: "application/pdf", ext: "pdf")
            await model.load()
            let files = model.items.first(where: { $0.id == item.id })?.files ?? []
            log("attach files=\(files.count) \(files.count == 2 ? "OK" : "FAIL")")

            try await TripService.saveExpense(id: nil, event: event.id, description: "Uber", cents: 4501, paidBy: me, members: [me, other])
            await model.load()
            let uber = model.expenses.first { $0.description == "Uber" }
            let shares = uber?.shares.map(\.shareCents).sorted() ?? []
            log("expense shares=\(shares) \(shares == [2250, 2251] ? "OK" : "FAIL")")

            try await TripService.recordPayment(event: event.id, from: other, to: me, cents: 2250, by: me)
            await model.load()
            let pay = model.payments.first { $0.amountCents == 2250 }
            log("payment recorded \(pay != nil ? "OK" : "FAIL")")
            if let pay { try await TripService.deletePayment(pay.id) }
            await model.load()
            log("payment undone \(model.payments.contains { $0.amountCents == 2250 } ? "FAIL" : "OK")")

            #if JUSTICE_LEAGUE
            showChecklist = true
            try await TripService.addChecklist(event: event.id, member: me, label: "Cooler")
            try await TripService.addChecklist(event: event.id, member: me, label: "Extension cord")
            await model.load()
            if let c = model.checklist.first(where: { $0.label == "Cooler" }) {
                try await TripService.updateChecklist(c.id, claimedBy: me, done: true)
            }
            await model.load()
            log("checklist count=\(model.checklist.count) \(model.checklist.count == 2 ? "OK" : "FAIL")")
            #endif

            if let f = files.first(where: { !$0.isImage }) {
                previewURL = try await TripService.localCopy(f)
                log("open pdf \(previewURL.map { FileManager.default.fileExists(atPath: $0.path) } == true ? "OK" : "FAIL")")
            }
        } catch { log("FAIL \(error)") }
    }
    #endif

    // MARK: Add menu

    private func addMenu<L: View>(@ViewBuilder label: () -> L) -> some View {
        Menu {
            Section("Plans") {
                ForEach(TripKind.allCases) { k in
                    Button { editor = EditorTarget(kind: k, item: nil) } label: { Label(k.title, systemImage: k.icon) }
                }
            }
            Section {
                Button { costEditor = CostTarget(expense: nil) } label: { Label("Cost to Split", systemImage: "dollarsign.circle") }
                #if JUSTICE_LEAGUE
                if model.checklist.isEmpty && !showChecklist {
                    Button { withAnimation(.snappy(duration: 0.25)) { showChecklist = true } } label: {
                        Label("Packing List", systemImage: "checklist")
                    }
                }
                #endif
            }
        } label: { label() }
        .accessibilityHint("Add a reservation, flight, lodging, plan or cost")
    }

    private var bigAddLabel: some View {
        HStack(spacing: 10) {
            Image(systemName: "list.bullet.clipboard.fill").font(.system(size: 17, weight: .semibold))
            VStack(alignment: .leading, spacing: 2) {
                Text("Add Plans").font(Theme.label(15, weight: .bold))
                Text("Reservations, flights, lodging, shared costs").font(Theme.label(12, weight: .medium))
                    .foregroundStyle(Theme.textDim)
            }
            Spacer()
            Image(systemName: "plus.circle.fill").font(.system(size: 20))
        }
        .foregroundStyle(Theme.accent)
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
        .contentShape(Rectangle())
    }

    private var smallAddLabel: some View {
        Label("Add", systemImage: "plus.circle.fill")
            .font(Theme.label(14, weight: .bold)).foregroundStyle(Theme.accent)
            .padding(.vertical, 4)
    }

    // MARK: Itinerary panel

    private var itemsPanel: some View {
        FieldPanel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("PLANS").font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(Theme.ink)
                    Spacer()
                    if canAdd { addMenu { smallAddLabel } }
                }
                if model.items.count > 1 {
                    Picker("View", selection: $byDay.animation(.snappy(duration: 0.25))) {
                        Text("By Day").tag(true)
                        Text("By Type").tag(false)
                    }
                    .pickerStyle(.segmented)
                }
                if byDay && model.items.count > 1 { itinerary } else { byType }
            }
        }
    }

    private var byType: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(TripKind.allCases) { kind in
                let group = model.items.filter { $0.kind == kind }
                if !group.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(kind.sectionTitle).font(Theme.label(11, weight: .bold)).tracking(1.2)
                            .foregroundStyle(Theme.textDim)
                        ForEach(group) { card($0) }
                    }
                }
            }
        }
    }

    // MARK: By day

    private enum Role { case main, checkIn, checkOut }
    private struct Entry: Identifiable {
        let item: TripItem
        let role: Role
        let time: Date?
        var id: String { "\(item.id)-\(role)" }
    }

    private var entries: [Entry] {
        var out: [Entry] = []
        for i in model.items {
            if i.kind == .lodging {
                if let s = i.start { out.append(Entry(item: i, role: .checkIn, time: s)) }
                if let e = i.end { out.append(Entry(item: i, role: .checkOut, time: e)) }
                if i.start == nil && i.end == nil { out.append(Entry(item: i, role: .main, time: nil)) }
            } else {
                out.append(Entry(item: i, role: .main, time: i.start))
            }
        }
        return out.sorted { a, b in
            switch (a.time, b.time) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.item.title < b.item.title
            }
        }
    }

    private var itinerary: some View {
        let all = entries
        let cal = Calendar.current
        var days: [(Date?, [Entry])] = []
        for e in all {
            let d = e.time.map { cal.startOfDay(for: $0) }
            if let last = days.last, last.0 == d { days[days.count - 1].1.append(e) } else { days.append((d, [e])) }
        }
        return VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(days.enumerated()), id: \.offset) { _, group in
                VStack(alignment: .leading, spacing: 8) {
                    Text(group.0.map(TripTime.dayHeader) ?? "Anytime")
                        .font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.ink)
                    VStack(spacing: 0) {
                        ForEach(Array(group.1.enumerated()), id: \.element.id) { idx, entry in
                            if idx > 0 { Divider().overlay(Theme.line).padding(.leading, 84) }
                            itineraryRow(entry)
                        }
                    }
                    .background(Theme.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
                }
            }
        }
    }

    private func itineraryRow(_ e: Entry) -> some View {
        Button { detailItem = e.item.id } label: {
            HStack(spacing: 10) {
                Text(e.time.map(TripTime.time) ?? "")
                    .font(Theme.label(13, weight: .bold)).monospacedDigit()
                    .foregroundStyle(Theme.ink)
                    .frame(width: 66, alignment: .leading)
                Image(systemName: e.role == .checkOut ? "door.left.hand.open" : e.item.kind.icon)
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.accent).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(e.item.title).font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.ink)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    if let sub = subtitle(e) {
                        Text(sub).font(Theme.label(13)).foregroundStyle(Theme.textDim)
                            .lineLimit(e.item.kind == .flight ? 2 : 1).multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.textDim)
            }
            .padding(.horizontal, 12).padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows the details")
    }

    private func subtitle(_ e: Entry) -> String? {
        let i = e.item
        switch e.role {
        case .checkIn: return "Check in"
        case .checkOut: return "Check out"
        case .main:
            if i.kind == .flight {
                let land = i.end.map { "Lands \(TripTime.arrival(i.start, $0))" }
                return [i.route, land].compactMap { $0 }.joined(separator: "\n").nilIfEmpty
            }
            return (i.address?.trimmed.nilIfEmpty) ?? i.notes?.trimmed.split(separator: "\n").first.map(String.init)
        }
    }

    // MARK: Item sheet (from an itinerary row)

    @ViewBuilder private func itemSheet(_ id: UUID) -> some View {
        NavigationStack {
            ScrollView {
                if let item = model.items.first(where: { $0.id == id }) {
                    card(item, inSheet: true).padding(20)
                } else {
                    Text("This was removed.").font(Theme.label(15)).foregroundStyle(Theme.textDim).padding(40)
                }
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    StencilTitle(model.items.first(where: { $0.id == id })?.kind.title ?? "Plans", size: 20)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // Runs an action that presents something, closing the itinerary sheet first if it's up.
    private func afterSheet(_ action: @escaping () -> Void) {
        if detailItem != nil {
            detailItem = nil
            Task { try? await Task.sleep(for: .milliseconds(400)); action() }
        } else {
            action()
        }
    }

    // MARK: Card

    private func card(_ i: TripItem, inSheet: Bool = false) -> some View {
        TripItemCard(
            item: i, me: me, canEdit: i.memberId == me || isAdmin, isAdmin: isAdmin,
            uploading: uploading == i.id,
            onEdit: { afterSheet { editor = EditorTarget(kind: i.kind, item: i) } },
            onDelete: { afterSheet { confirmDelete = i } },
            onAttachPhoto: { attachTarget = i.id; afterSheet { showPhotoPicker = true } },
            onAttachFile: { attachTarget = i.id; afterSheet { showFilePicker = true } },
            onOpenFile: { f in Task { await open(f) } },
            onRemoveFile: { f in Task { try? await TripService.removeFile(f); await model.load() } },
            onToggleGoing: { going in
                guard let me else { return }
                Task { try? await TripService.setGoing(going, item: i.id, member: me); FormHaptics.pick(); await model.load() }
            })
    }

    // MARK: Attachments

    private func open(_ f: TripFile) async {
        do { previewURL = try await TripService.localCopy(f) }
        catch { errorText = "Couldn't open that attachment. Try again." }
    }

    private func uploadPhoto(_ pick: PhotosPickerItem, to item: UUID) async {
        guard let me else { return }
        uploading = item; errorText = nil
        defer { uploading = nil }
        guard let data = try? await pick.loadTransferable(type: Data.self), let img = UIImage(data: data),
              let jpeg = img.tripResized(maxSide: 2200).jpegData(compressionQuality: 0.8) else {
            errorText = "Couldn't read that photo."; return
        }
        do {
            try await TripService.attach(item: item, member: me, data: jpeg, name: "Photo.jpg", mime: "image/jpeg", ext: "jpg")
            FormHaptics.pick()
            await model.load()
        } catch { errorText = "Couldn't attach the photo. Try again." }
    }

    private func uploadFile(_ url: URL, to item: UUID) async {
        guard let me else { return }
        uploading = item; errorText = nil
        defer { uploading = nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { errorText = "Couldn't read that file."; return }
        guard data.count <= 25 * 1024 * 1024 else { errorText = "That file is over 25 MB."; return }
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        let mime = type.preferredMIMEType ?? "application/octet-stream"
        let ext = url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "dat") : url.pathExtension.lowercased()
        do {
            try await TripService.attach(item: item, member: me, data: data, name: url.lastPathComponent, mime: mime, ext: ext)
            FormHaptics.pick()
            await model.load()
        } catch { errorText = "Couldn't attach the file. Try again." }
    }
}

// MARK: - One item, in full

struct TripItemCard: View {
    let item: TripItem
    let me: UUID?
    let canEdit: Bool
    let isAdmin: Bool
    let uploading: Bool
    var onEdit: () -> Void
    var onDelete: () -> Void
    var onAttachPhoto: () -> Void
    var onAttachFile: () -> Void
    var onOpenFile: (TripFile) -> Void
    var onRemoveFile: (TripFile) -> Void
    var onToggleGoing: (Bool) -> Void
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.kind.icon).font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent).frame(width: 22).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(Theme.label(16, weight: .bold)).foregroundStyle(Theme.ink)
                    if item.kind == .flight, let route = item.route {
                        Text(route).font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.ink)
                    }
                    timeLines
                }
                Spacer(minLength: 0)
                menu
            }
            VStack(alignment: .leading, spacing: 8) {
                actionChips
                if let c = item.confirmation?.trimmed, !c.isEmpty { confirmationRow(c) }
                if let n = item.notes?.trimmed, !n.isEmpty {
                    Text(n).font(Theme.label(14, weight: .regular)).foregroundStyle(Theme.ink)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if !item.files.isEmpty || uploading { files }
                if item.kind.tracksPeople { people }
                Text("Added by \(item.addedBy)").font(Theme.label(12)).foregroundStyle(Theme.textDim)
            }
            .padding(.leading, 32)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
    }

    private var menu: some View {
        Menu {
            Button(action: onAttachPhoto) { Label("Attach Photo", systemImage: "photo") }
            Button(action: onAttachFile) { Label("Attach PDF or File", systemImage: "doc") }
            if canEdit {
                Divider()
                Button(action: onEdit) { Label("Edit", systemImage: "pencil") }
                Button(role: .destructive, action: onDelete) { Label("Delete", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 20)).foregroundStyle(Theme.textDim)
                .frame(width: 36, height: 36).contentShape(Rectangle())
        }
        .accessibilityLabel("Options for \(item.title)")
    }

    @ViewBuilder private var timeLines: some View {
        switch item.kind {
        case .lodging:
            if let s = item.start { line("Check in \(TripTime.dayTime(s))") }
            if let e = item.end { line("Check out \(TripTime.dayTime(e))") }
        case .flight:
            if let s = item.start { line("Departs \(TripTime.dayTime(s))") }
            if let e = item.end { line("Arrives \(TripTime.arrival(item.start, e))") }
        default:
            if let r = TripTime.range(item.start, item.end) { line(r) }
        }
    }

    private func line(_ s: String) -> some View {
        Text(s).font(Theme.label(14)).foregroundStyle(Theme.ink)
    }

    // Quick actions as tappable chips: directions, call, flight status, link.
    @ViewBuilder private var actionChips: some View {
        let address = item.address?.trimmed ?? ""
        let phone = item.phone?.trimmed ?? ""
        let link = item.link.flatMap(TripItemEditor.url(from:))
        if !address.isEmpty {
            Button { openMaps(address) } label: {
                Label(address, systemImage: "mappin.and.ellipse").font(Theme.label(14, weight: .medium))
                    .foregroundStyle(Theme.accent).multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Maps")
        }
        let showFlightStatus = item.kind == .flight
        if !phone.isEmpty || showFlightStatus || link != nil {
            FlowLayout(spacing: 8) {
                if !phone.isEmpty, let tel = telURL(phone) {
                    chip("Call", "phone.fill") { openURL(tel) }
                        .accessibilityLabel("Call \(phone)")
                }
                if showFlightStatus, let url = flightStatusURL {
                    chip("Flight Status", "airplane.circle") { openURL(url) }
                }
                if let link {
                    chip(link.host()?.replacingOccurrences(of: "www.", with: "") ?? "Open Link", "link") { openURL(link) }
                }
            }
        }
    }

    private func chip(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.accent).lineLimit(1)
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(Theme.accent.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func confirmationRow(_ c: String) -> some View {
        Button {
            UIPasteboard.general.string = c
            FormHaptics.pick()
            withAnimation { copied = true }
            Task { try? await Task.sleep(for: .seconds(1.6)); withAnimation { copied = false } }
        } label: {
            HStack(spacing: 6) {
                Text("Confirmation").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                Text(c).font(Theme.label(14, weight: .bold)).foregroundStyle(Theme.ink).monospaced()
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
                if copied { Text("Copied").font(Theme.label(12, weight: .semibold)).foregroundStyle(Theme.accent) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Confirmation \(c)")
        .accessibilityHint("Copies it")
    }

    private var files: some View {
        FlowLayout(spacing: 8) {
            ForEach(item.files) { f in
                Button { onOpenFile(f) } label: {
                    Label(f.isImage ? "Photo" : f.name, systemImage: f.isImage ? "photo" : "doc.richtext")
                        .font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                        .padding(.horizontal, 11).padding(.vertical, 7)
                        .background(Theme.surfaceHi, in: Capsule())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if f.memberId == me || isAdmin {
                        Button(role: .destructive) { onRemoveFile(f) } label: { Label("Remove Attachment", systemImage: "trash") }
                    }
                }
                .accessibilityHint("Opens the attachment")
            }
            if uploading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Attaching").font(Theme.label(13)).foregroundStyle(Theme.textDim)
                }
                .padding(.vertical, 7)
            }
        }
    }

    @ViewBuilder private var people: some View {
        let names = item.travelerNames
        let mine = item.isGoing(me)
        if !names.isEmpty {
            Text("\(item.kind.peopleLabel): \(names.joined(separator: ", "))")
                .font(Theme.label(14)).foregroundStyle(Theme.ink)
        }
        Button { onToggleGoing(!mine) } label: {
            Label(mine ? item.kind.joinLabel : (names.isEmpty ? item.kind.joinLabel : "\(item.kind.joinLabel) too"),
                  systemImage: mine ? "checkmark.circle.fill" : "plus.circle")
                .font(Theme.label(14, weight: .bold))
                .foregroundStyle(mine ? Theme.onAccent : Theme.accent)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(mine ? Theme.accent : Theme.accent.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityHint(mine ? "Takes you off" : "Adds you")
    }

    private var flightStatusURL: URL? {
        var c = URLComponents(string: "https://www.google.com/search")
        c?.queryItems = [URLQueryItem(name: "q", value: "\(item.title) flight status")]
        return c?.url
    }

    private func telURL(_ phone: String) -> URL? {
        let digits = phone.filter { $0.isNumber || $0 == "+" }
        return digits.isEmpty ? nil : URL(string: "tel:\(digits)")
    }

    private func openMaps(_ a: String) {
        let q = a.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        if let url = URL(string: "http://maps.apple.com/?q=\(q)") { openURL(url) }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension UIImage {
    // Scales down so the longest side is at most maxSide (never up).
    func tripResized(maxSide: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        guard longest > maxSide else { return self }
        let scale = maxSide / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in draw(in: CGRect(origin: .zero, size: target)) }
    }
}

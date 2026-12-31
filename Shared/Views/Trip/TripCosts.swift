import SwiftUI

// Trip costs: who paid for what, split between whom, and the fewest payments that
// settle everyone up.
struct TripCostsPanel: View {
    let model: TripModel
    let event: CalEvent
    var onAdd: () -> Void
    var onEdit: (TripExpense) -> Void
    @Environment(AppState.self) private var app
    @State private var confirmTransfer: TripBalances.Transfer?
    @State private var confirmUndo: TripPayment?
    @State private var venmoPending: TripBalances.Transfer?   // sent to Venmo; ask "did you pay?" on return
    @State private var showProfile = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    private var me: UUID? { app.currentMember?.id }
    private var isAdmin: Bool { app.currentMember?.isAdmin == true }

    var body: some View {
        let b = model.balances
        FieldPanel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("SHARED COSTS").font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(Theme.ink)
                    Spacer()
                    Button(action: onAdd) {
                        Label("Add", systemImage: "plus.circle.fill").font(Theme.label(14, weight: .bold)).foregroundStyle(Theme.accent)
                    }
                    .accessibilityLabel("Add a cost")
                }

                summary(b)

                if !b.transfers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("TO SETTLE UP").font(Theme.label(11, weight: .bold)).tracking(1.2).foregroundStyle(Theme.textDim)
                        ForEach(b.transfers) { t in transferRow(t) }
                        if needsMyVenmo(b) { venmoHint }
                    }
                }

                if !model.expenses.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("EXPENSES").font(Theme.label(11, weight: .bold)).tracking(1.2).foregroundStyle(Theme.textDim)
                            .padding(.bottom, 8)
                        ForEach(Array(model.expenses.enumerated()), id: \.element.id) { idx, e in
                            if idx > 0 { Divider().overlay(Theme.line) }
                            expenseRow(e)
                        }
                    }
                }

                if !model.payments.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("PAID BACK").font(Theme.label(11, weight: .bold)).tracking(1.2).foregroundStyle(Theme.textDim)
                        ForEach(model.payments) { p in
                            HStack {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent).font(.system(size: 13))
                                Text("\(who(p.fromMember)) paid \(whom(p.toMember))")
                                    .font(Theme.label(14)).foregroundStyle(Theme.ink)
                                Spacer()
                                Text(TripMoney.format(p.amountCents)).font(Theme.label(14, weight: .semibold)).monospacedDigit()
                                    .foregroundStyle(Theme.ink)
                            }
                            .contentShape(Rectangle())
                            .contextMenu {
                                if p.createdBy == me || isAdmin {
                                    Button(role: .destructive) { confirmUndo = p } label: { Label("Undo Payment", systemImage: "arrow.uturn.backward") }
                                }
                            }
                        }
                    }
                }
            }
        }
        .confirmationDialog(confirmTransfer.map(transferQuestion) ?? "", isPresented: Binding(
            get: { confirmTransfer != nil }, set: { if !$0 { confirmTransfer = nil } }),
                            titleVisibility: .visible, presenting: confirmTransfer) { t in
            Button("Mark as Paid") {
                guard let me else { return }
                Task {
                    try? await TripService.recordPayment(event: event.id, from: t.from, to: t.to, cents: t.cents, by: me)
                    FormHaptics.pick()
                    await model.load()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        // Back from Venmo: offer to mark it paid (Venmo can't tell us it went through).
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, let t = venmoPending else { return }
            venmoPending = nil
            Task { try? await Task.sleep(for: .milliseconds(450)); confirmTransfer = t }
        }
        .screenSheet(isPresented: $showProfile) { EditProfileView().flyUpSheet() }
        .alert("Undo this payment?", isPresented: Binding(get: { confirmUndo != nil }, set: { if !$0 { confirmUndo = nil } }),
               presenting: confirmUndo) { p in
            Button("Undo", role: .destructive) { Task { try? await TripService.deletePayment(p.id); await model.load() } }
            Button("Cancel", role: .cancel) {}
        } message: { p in Text("\(who(p.fromMember)) will owe \(whom(p.toMember)) \(TripMoney.format(p.amountCents)) again.") }
    }

    private func who(_ id: UUID) -> String { id == me ? "You" : model.name(id) }
    private func whom(_ id: UUID) -> String { id == me ? "you" : model.name(id) }

    @ViewBuilder private func summary(_ b: TripBalances) -> some View {
        let mine = me.flatMap { b.net[$0] } ?? 0
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(mine > 0 ? "You're owed" : mine < 0 ? "You owe" : "You're all square")
                    .font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.textDim)
                if mine != 0 {
                    Text(TripMoney.format(abs(mine)))
                        .font(Theme.label(24, weight: .bold)).monospacedDigit()
                        .foregroundStyle(mine > 0 ? Theme.accent : Theme.warning)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("Total").font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.textDim)
                Text(TripMoney.format(b.total)).font(Theme.label(17, weight: .bold)).monospacedDigit().foregroundStyle(Theme.ink)
            }
        }
    }

    private func transferRow(_ t: TripBalances.Transfer) -> some View {
        let involvesMe = t.from == me || t.to == me
        return VStack(alignment: .leading, spacing: 8) {
            transferLine(t, involvesMe: involvesMe)
            if let v = venmoAction(t) {
                Button { openVenmo(t, v) } label: {
                    Label(v.pay ? "Pay with Venmo" : "Request on Venmo", systemImage: v.pay ? "paperplane.fill" : "arrow.down.left")
                        .font(Theme.label(13, weight: .bold)).foregroundStyle(Theme.accent)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint(v.pay ? "Opens Venmo to pay \(model.name(t.to)) \(TripMoney.format(t.cents))"
                                         : "Opens Venmo to request \(TripMoney.format(t.cents)) from \(model.name(t.from))")
            }
        }
        .padding(10)
        .background(involvesMe ? Theme.accent.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
    }

    private func transferLine(_ t: TripBalances.Transfer, involvesMe: Bool) -> some View {
        HStack(spacing: 10) {
            Text(t.from == me ? "You pay \(model.name(t.to))" : t.to == me ? "\(model.name(t.from)) pays you" : "\(model.name(t.from)) pays \(model.name(t.to))")
                .font(Theme.label(14, weight: involvesMe ? .bold : .regular)).foregroundStyle(Theme.ink)
            Spacer()
            Text(TripMoney.format(t.cents)).font(Theme.label(14, weight: .bold)).monospacedDigit().foregroundStyle(Theme.ink)
            if involvesMe || isAdmin {
                Button { confirmTransfer = t } label: {
                    Text(t.to == me ? "Got It" : "Paid").font(Theme.label(13, weight: .bold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.to == me ? "Mark that \(model.name(t.from)) paid you" : "Mark as paid")
            }
        }
    }

    // MARK: Venmo

    private func venmoName(_ id: UUID) -> String? {
        let v = model.members.first { $0.id == id }?.venmo?.trimmed ?? ""
        return v.isEmpty ? nil : v
    }

    // Pay: you owe someone with a Venmo. Request: someone owes you and has a Venmo.
    private func venmoAction(_ t: TripBalances.Transfer) -> (pay: Bool, user: String)? {
        if t.from == me, let u = venmoName(t.to) { return (true, u) }
        if t.to == me, let u = venmoName(t.from) { return (false, u) }
        return nil
    }

    // You're owed money but haven't added your Venmo yet.
    private func needsMyVenmo(_ b: TripBalances) -> Bool {
        guard let me, app.currentMember?.venmo?.trimmed.isEmpty ?? true else { return false }
        return b.transfers.contains { $0.to == me }
    }

    private var venmoHint: some View {
        Button { showProfile = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "person.crop.circle.badge.plus").font(.system(size: 15))
                Text("Add your Venmo so people can pay you back in one tap")
                    .font(Theme.label(13, weight: .semibold)).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold))
            }
            .foregroundStyle(Theme.accent)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func openVenmo(_ t: TripBalances.Transfer, _ v: (pay: Bool, user: String)) {
        let txn = v.pay ? "pay" : "charge"
        let items = [URLQueryItem(name: "txn", value: txn),
                     URLQueryItem(name: "recipients", value: v.user),
                     URLQueryItem(name: "amount", value: TripMoney.plain(t.cents)),
                     URLQueryItem(name: "note", value: event.title)]
        var inApp = URLComponents(); inApp.scheme = "venmo"; inApp.host = "paycharge"; inApp.queryItems = items
        var web = URLComponents(string: "https://venmo.com/")!
        web.queryItems = items
        if v.pay { venmoPending = t }
        if let a = inApp.url {
            openURL(a) { opened in
                if !opened, let w = web.url { openURL(w) }   // no Venmo app: the website takes it from there
            }
        } else if let w = web.url { openURL(w) }
    }

    private func transferQuestion(_ t: TripBalances.Transfer) -> String {
        let amount = TripMoney.format(t.cents)
        if t.from == me { return "Did you pay \(model.name(t.to)) \(amount)?" }
        if t.to == me { return "Did \(model.name(t.from)) pay you \(amount)?" }
        return "Did \(model.name(t.from)) pay \(model.name(t.to)) \(amount)?"
    }

    private func expenseRow(_ e: TripExpense) -> some View {
        let canEdit = e.memberId == me || e.paidBy == me || isAdmin
        let n = e.shares.count
        let myShare = e.shares.first { $0.memberId == me }?.shareCents
        return Button { if canEdit { onEdit(e) } } label: {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(e.description).font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.ink)
                        .multilineTextAlignment(.leading)
                    Text("\(who(e.paidBy)) paid, split \(n == 1 ? "1 way" : "\(n) ways")")
                        .font(Theme.label(13)).foregroundStyle(Theme.textDim)
                    if let myShare, e.paidBy != me {
                        Text("Your share \(TripMoney.format(myShare))").font(Theme.label(13, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                    }
                }
                Spacer()
                Text(TripMoney.format(e.amountCents)).font(Theme.label(15, weight: .bold)).monospacedDigit()
                    .foregroundStyle(Theme.ink)
                if canEdit {
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.textDim)
                        .padding(.top, 3)
                }
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(canEdit)          // not .disabled: rows you can't edit shouldn't look greyed out
        .accessibilityAddTraits(canEdit ? .isButton : [])
        .accessibilityHint(canEdit ? "Edits this cost" : "")
    }
}

// Add or edit one expense.
struct TripCostEditor: View {
    let model: TripModel
    let event: CalEvent
    let expense: TripExpense?
    var onSaved: () -> Void
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss

    enum Field: Hashable { case description, amount }
    @FocusState private var focus: Field?
    private let fieldOrder: [Field] = [.description, .amount]

    @State private var description: String
    @State private var amount: String
    @State private var paidBy: UUID?
    @State private var split: Set<UUID>
    @State private var working = false
    @State private var confirmDelete = false
    @State private var errorText: String?

    init(model: TripModel, event: CalEvent, expense: TripExpense?, onSaved: @escaping () -> Void) {
        self.model = model; self.event = event; self.expense = expense; self.onSaved = onSaved
        _description = State(initialValue: expense?.description ?? "")
        _amount = State(initialValue: expense.map { TripMoney.plain($0.amountCents) } ?? "")
        _paidBy = State(initialValue: expense?.paidBy)
        _split = State(initialValue: Set(expense?.shares.map(\.memberId) ?? model.activeMembers.map(\.id)))
    }

    private var cents: Int? { TripMoney.cents(amount) }
    private var people: [Member] { model.activeMembers }
    private var canSave: Bool { !description.trimmed.isEmpty && cents != nil && !split.isEmpty && paidBy != nil }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        fieldLabel("WHAT FOR")
                        TextField("Vrbo, groceries, gas", text: $description)
                            .textInputAutocapitalization(.sentences)
                            .formField(Field.description, focus: $focus, order: fieldOrder)
                            .modifier(TripField())

                        fieldLabel("AMOUNT")
                        HStack(spacing: 4) {
                            Text("$").font(Theme.label(28, weight: .bold)).foregroundStyle(Theme.textDim)
                            TextField("0.00", text: $amount)
                                .keyboardType(.decimalPad)
                                .font(Theme.label(28, weight: .bold)).monospacedDigit()
                                .formField(Field.amount, focus: $focus, order: fieldOrder)
                        }
                        .padding(14)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))

                        fieldLabel("PAID BY")
                        Menu {
                            ForEach(people) { m in
                                Button { paidBy = m.id } label: {
                                    if paidBy == m.id { Label(label(m), systemImage: "checkmark") } else { Text(label(m)) }
                                }
                            }
                        } label: {
                            HStack {
                                Text(paidBy.map { $0 == app.currentMember?.id ? "You" : model.name($0) } ?? "Choose")
                                    .font(Theme.label(16)).foregroundStyle(Theme.ink)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.textDim)
                            }
                            .modifier(TripField())
                        }

                        HStack {
                            fieldLabel("SPLIT BETWEEN")
                            Spacer()
                            Button(split.count == people.count ? "Clear" : "Everyone") {
                                withAnimation(.snappy(duration: 0.2)) {
                                    split = split.count == people.count ? [] : Set(people.map(\.id))
                                }
                            }
                            .font(Theme.label(14, weight: .semibold)).foregroundStyle(Theme.accent)
                        }
                        FlowLayout(spacing: 8) {
                            ForEach(people) { m in
                                let on = split.contains(m.id)
                                Button {
                                    FormHaptics.pick()
                                    if on { split.remove(m.id) } else { split.insert(m.id) }
                                } label: {
                                    Label(label(m), systemImage: on ? "checkmark.circle.fill" : "circle")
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
                        Text(splitLine).font(Theme.label(14, weight: .semibold)).foregroundStyle(Theme.textDim)

                        if let errorText {
                            Text(errorText).font(Theme.label(14)).foregroundStyle(Theme.warning)
                        }

                        Button { save() } label: {
                            if working { ProgressView().tint(Theme.onPrimary) } else { Text(expense == nil ? "ADD COST" : "SAVE CHANGES") }
                        }
                        .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                        .disabled(working || !canSave)
                        .opacity(canSave ? 1 : 0.5)

                        if expense != nil {
                            Button(role: .destructive) { confirmDelete = true } label: { Text("Delete Cost") }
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
                ToolbarItem(placement: .principal) { StencilTitle(expense == nil ? "Add a Cost" : "Edit Cost", size: 20) }
            }
            .formKeyboardBar($focus, order: fieldOrder)
            .task {
                if paidBy == nil { paidBy = app.currentMember?.id }
                if model.members.isEmpty { await model.load() }
                if expense == nil && split.isEmpty { split = Set(model.activeMembers.map(\.id)) }
                guard expense == nil else { return }
                try? await Task.sleep(for: .milliseconds(450))
                focus = .description
            }
            .alert("Delete this cost?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { delete() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Everyone's balances will update.") }
        }
    }

    private func label(_ m: Member) -> String { m.id == app.currentMember?.id ? "You" : m.displayName }

    private var splitLine: String {
        guard let c = cents, !split.isEmpty else {
            return split.isEmpty ? "Pick who's splitting it." : "Enter the amount to see each share."
        }
        let each = c / split.count, extra = c % split.count
        let base = "\(TripMoney.format(each)) each, \(split.count) \(split.count == 1 ? "person" : "people")"
        return extra == 0 ? base : "About \(base)"
    }

    private func save() {
        guard let c = cents, let payer = paidBy else { return }
        // Keep a stable order (roster order) so leftover cents land predictably.
        let ids = people.map(\.id).filter { split.contains($0) }
        working = true; errorText = nil
        Task {
            do {
                try await TripService.saveExpense(id: expense?.id, event: event.id, description: description.trimmed,
                                                  cents: c, paidBy: payer, members: ids)
                FormHaptics.pick()
                onSaved(); dismiss()
            } catch {
                errorText = "Couldn't save. Try again."; working = false
            }
        }
    }

    private func delete() {
        guard let e = expense else { return }
        working = true
        Task {
            do { try await TripService.deleteExpense(e.id); onSaved(); dismiss() }
            catch { errorText = "Couldn't delete. Try again."; working = false }
        }
    }
}

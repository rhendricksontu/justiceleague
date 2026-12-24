import SwiftUI

// Packing and supplies for an event: anyone adds items, claims "I'll bring it", and
// checks things off. Adding is quick: Return adds the item and keeps the keyboard up
// for the next one.
struct EventChecklistPanel: View {
    let model: TripModel
    let event: CalEvent
    var startFocused: Bool = false
    @Environment(AppState.self) private var app
    @State private var newLabel = ""
    @FocusState private var adding: Bool
    @State private var working = false

    private var me: UUID? { app.currentMember?.id }
    private var isAdmin: Bool { app.currentMember?.isAdmin == true }

    var body: some View {
        FieldPanel {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("PACKING & SUPPLIES").font(Theme.label(12, weight: .bold)).tracking(1).foregroundStyle(Theme.ink)
                    Spacer()
                    if !model.checklist.isEmpty {
                        let done = model.checklist.filter(\.done).count
                        Text("\(done) of \(model.checklist.count) done").font(Theme.label(12, weight: .semibold))
                            .foregroundStyle(Theme.textDim)
                    }
                }
                VStack(spacing: 0) {
                    ForEach(Array(model.checklist.enumerated()), id: \.element.id) { idx, item in
                        if idx > 0 { Divider().overlay(Theme.line).padding(.leading, 36) }
                        row(item)
                    }
                }
                HStack(spacing: 10) {
                    Image(systemName: "plus.circle.fill").font(.system(size: 20)).foregroundStyle(Theme.accent)
                    TextField("Add an item, like cooler or sunscreen", text: $newLabel)
                        .font(Theme.label(15, weight: .regular))
                        .focused($adding)
                        .submitLabel(.done)
                        .onSubmit(add)
                    if !newLabel.trimmed.isEmpty {
                        Button("Add", action: add).font(Theme.label(14, weight: .bold)).foregroundStyle(Theme.accent)
                            .disabled(working)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .task {
            guard startFocused else { return }
            try? await Task.sleep(for: .milliseconds(350))
            adding = true
        }
    }

    private func row(_ item: ChecklistItem) -> some View {
        HStack(spacing: 10) {
            Button {
                FormHaptics.pick()
                Task {
                    try? await TripService.updateChecklist(item.id, claimedBy: item.claimedBy, done: !item.done)
                    await model.load()
                }
            } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22)).foregroundStyle(item.done ? Theme.accent : Theme.textDim)
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.done ? "Done" : "Not done")
            .accessibilityHint("Toggles \(item.label)")

            Text(item.label)
                .font(Theme.label(15, weight: .medium))
                .foregroundStyle(item.done ? Theme.textDim : Theme.ink)
                .strikethrough(item.done, color: Theme.textDim)
            Spacer(minLength: 8)
            claim(item)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .contextMenu {
            if item.claimedBy != nil {
                Button { set(item, claimedBy: nil) } label: { Label("Nobody's Bringing It", systemImage: "person.badge.minus") }
            }
            if item.memberId == me || isAdmin {
                Button(role: .destructive) {
                    Task { try? await TripService.deleteChecklist(item.id); await model.load() }
                } label: { Label("Delete", systemImage: "trash") }
            }
        }
    }

    @ViewBuilder private func claim(_ item: ChecklistItem) -> some View {
        if let who = item.claimedBy {
            Button { if who == me { set(item, claimedBy: nil) } } label: {
                Text(who == me ? "You" : model.name(who))
                    .font(Theme.label(13, weight: .semibold))
                    .foregroundStyle(who == me ? Theme.onAccent : Theme.ink)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(who == me ? Theme.accent : Theme.surfaceHi, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(who == me ? "You're bringing it" : "\(model.name(who)) is bringing it")
            .accessibilityHint(who == me ? "Tap to take your name off" : "")
        } else {
            Button { set(item, claimedBy: me) } label: {
                Text("I'll bring it").font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private func set(_ item: ChecklistItem, claimedBy: UUID?) {
        FormHaptics.pick()
        Task {
            try? await TripService.updateChecklist(item.id, claimedBy: claimedBy, done: item.done)
            await model.load()
        }
    }

    private func add() {
        let label = newLabel.trimmed
        guard !label.isEmpty, let me, !working else { return }
        working = true
        newLabel = ""
        adding = true   // keep the keyboard up for the next item
        Task {
            try? await TripService.addChecklist(event: event.id, member: me, label: String(label.prefix(120)))
            await model.load()
            working = false
        }
    }
}

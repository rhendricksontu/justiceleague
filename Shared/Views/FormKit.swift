import SwiftUI
import UIKit

// Shared form behavior for both apps, so filling in a form feels the same everywhere:
//
//  * Date and time rows open their picker inline, right under the row. Picking a
//    day closes the calendar; a time wheel closes with Done or when another row
//    opens. Only one picker is open at a time (the form owns `openPicker`).
//  * Text fields chain: Return says Next and moves to the next field (Done on the
//    last), and the keyboard bar has up/down arrows and Done.
//  * Opening a picker closes the keyboard, and the form scrolls only the minimum
//    needed to show the open picker, so the screen doesn't jump around.

enum FormHaptics {
    @MainActor static func pick() { UISelectionFeedbackGenerator().selectionChanged() }
}

enum FormFormat {
    static func date(_ d: Date) -> String {
        let sameYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
        return sameYear
            ? d.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
            : d.formatted(.dateTime.month(.abbreviated).day().year())
    }
    static func time(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }
}

// The tappable value on the right of a row: a pill that highlights while its picker is open.
private struct FormValuePill: View {
    let text: String
    let isOpen: Bool
    var body: some View {
        Text(text)
            .font(Theme.label(16, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(isOpen ? Theme.accent : Theme.ink)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(isOpen ? Theme.accent.opacity(0.14) : Theme.surfaceHi, in: Capsule())
    }
}

// Shared open/close for the picker rows: closes the keyboard first and animates briefly.
@MainActor
private func togglePicker(_ id: String, _ open: Binding<String?>) {
    KeyboardDismiss.resign()
    withAnimation(.snappy(duration: 0.25)) { open.wrappedValue = open.wrappedValue == id ? nil : id }
}

// A date row: "Date   [Fri, Jan 1]". Tap to open a calendar; picking a day closes it.
struct FormDateRow: View {
    let title: String
    @Binding var date: Date
    var from: Date? = nil
    let id: String
    @Binding var open: String?

    private var isOpen: Bool { open == id }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { togglePicker(id, $open) } label: {
                HStack {
                    Text(title).font(Theme.label(16)).foregroundStyle(Theme.ink)
                    Spacer()
                    FormValuePill(text: FormFormat.date(date), isOpen: isOpen)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(FormFormat.date(date))
            .accessibilityHint(isOpen ? "Closes the calendar" : "Opens a calendar")
            if isOpen {
                FormCalendar(date: $date, from: from) {
                    FormHaptics.pick()
                    withAnimation(.snappy(duration: 0.25)) { open = nil }
                }
                .transition(.opacity)
            }
        }
        .id(id)
    }
}

// The inline calendar. Changing the month doesn't change the selection, so any change
// here is a day being picked, which closes it.
private struct FormCalendar: View {
    @Binding var date: Date
    var from: Date?
    var onPick: () -> Void
    var body: some View {
        let picked = Binding(get: { date }, set: { new in
            // Keep the time of day the date already had (only the day changes).
            let cal = Calendar.current
            let t = cal.dateComponents([.hour, .minute, .second], from: date)
            date = cal.date(bySettingHour: t.hour ?? 0, minute: t.minute ?? 0, second: t.second ?? 0, of: new) ?? new
            onPick()
        })
        Group {
            if let from {
                DatePicker("", selection: picked, in: Calendar.current.startOfDay(for: from)..., displayedComponents: .date)
            } else {
                DatePicker("", selection: picked, displayedComponents: .date)
            }
        }
        .datePickerStyle(.graphical)
        .labelsHidden()
        .tint(Theme.accent)
    }
}

// A time row: "Starts   [5:00 PM]". Tap to open a wheel; Done (or opening another row) closes it.
struct FormTimeRow: View {
    let title: String
    @Binding var time: Date
    let id: String
    @Binding var open: String?

    private var isOpen: Bool { open == id }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { togglePicker(id, $open) } label: {
                HStack {
                    Text(title).font(Theme.label(16)).foregroundStyle(Theme.ink)
                    Spacer()
                    FormValuePill(text: FormFormat.time(time), isOpen: isOpen)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(FormFormat.time(time))
            if isOpen {
                FormTimeWheel(time: $time) { withAnimation(.snappy(duration: 0.25)) { open = nil } }
                    .transition(.opacity)
            }
        }
        .id(id)
    }
}

private struct FormTimeWheel: View {
    @Binding var time: Date
    var onDone: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            DatePicker("", selection: $time, displayedComponents: .hourAndMinute)
                .datePickerStyle(.wheel)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .frame(height: 170)
                .clipped()
            Button("Done") { FormHaptics.pick(); onDone() }
                .font(Theme.label(16, weight: .semibold)).foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

// A date-and-time row for one moment: "Starts   [Fri, Jan 1] [5:00 PM]". Each pill
// opens its own picker (ids "<id>.date" and "<id>.time").
struct FormDateTimeRow: View {
    let title: String
    @Binding var value: Date
    var from: Date? = nil
    let id: String
    @Binding var open: String?

    private var dateId: String { id + ".date" }
    private var timeId: String { id + ".time" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).font(Theme.label(16)).foregroundStyle(Theme.ink)
                Spacer(minLength: 4)
                Button { togglePicker(dateId, $open) } label: {
                    FormValuePill(text: FormFormat.date(value), isOpen: open == dateId)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title) date")
                .accessibilityValue(FormFormat.date(value))
                Button { togglePicker(timeId, $open) } label: {
                    FormValuePill(text: FormFormat.time(value), isOpen: open == timeId)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title) time")
                .accessibilityValue(FormFormat.time(value))
            }
            if open == dateId {
                FormCalendar(date: $value, from: from) {
                    FormHaptics.pick()
                    withAnimation(.snappy(duration: 0.25)) { open = nil }
                }
                .transition(.opacity)
            } else if open == timeId {
                FormTimeWheel(time: $value) { withAnimation(.snappy(duration: 0.25)) { open = nil } }
                    .transition(.opacity)
            }
        }
        .id(id)
    }
}

// MARK: - Text field chaining

extension View {
    /// One field in a form's tab order: Return says Next (Done on the last field) and
    /// moves focus along `order`.
    func formField<F: Hashable>(_ field: F, focus: FocusState<F?>.Binding, order: [F]) -> some View {
        let i = order.firstIndex(of: field)
        let isLast = i.map { $0 == order.count - 1 } ?? true
        return self
            .focused(focus, equals: field)
            .submitLabel(isLast ? .done : .next)
            .onSubmit {
                if let i, i + 1 < order.count { focus.wrappedValue = order[i + 1] } else { focus.wrappedValue = nil }
            }
            .id(field)
    }

    /// The keyboard bar for a form: up/down arrows through `order`, and Done. Drawn as
    /// a bar pinned above the keyboard (SwiftUI's keyboard toolbar is unreliable in sheets).
    func formKeyboardBar<F: Hashable>(_ focus: FocusState<F?>.Binding, order: [F]) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if let f = focus.wrappedValue, let i = order.firstIndex(of: f) {
                HStack(spacing: 22) {
                    Button { focus.wrappedValue = order[i - 1] } label: {
                        Image(systemName: "chevron.up").font(.system(size: 18, weight: .semibold))
                    }
                    .disabled(i == 0)
                    .accessibilityLabel("Previous field")
                    Button { focus.wrappedValue = order[i + 1] } label: {
                        Image(systemName: "chevron.down").font(.system(size: 18, weight: .semibold))
                    }
                    .disabled(i + 1 >= order.count)
                    .accessibilityLabel("Next field")
                    Spacer()
                    Button("Done") { focus.wrappedValue = nil; KeyboardDismiss.resign() }
                        .font(Theme.label(17, weight: .semibold))
                }
                .tint(Theme.accent)
                .padding(.horizontal, 20).frame(height: 44)
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
            }
        }
    }

    /// Scrolls just enough to show a picker when it opens (no jump when it closes).
    func formRevealsPickers(_ open: String?, proxy: ScrollViewProxy) -> some View {
        onChange(of: open) { _, id in
            guard let id else { return }
            let row = id.hasSuffix(".date") || id.hasSuffix(".time") ? String(id.dropLast(5)) : id
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                withAnimation(.snappy(duration: 0.3)) { proxy.scrollTo(row) }
            }
        }
    }

    /// Typing in a field closes any open picker.
    func formClosesPickerOnFocus<F: Hashable>(_ focus: F?, open: Binding<String?>) -> some View {
        onChange(of: focus) { _, f in
            if f != nil, open.wrappedValue != nil { withAnimation(.snappy(duration: 0.2)) { open.wrappedValue = nil } }
        }
    }
}

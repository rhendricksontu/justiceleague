import SwiftUI

@MainActor @Observable
final class KitchenModel {
    var week = MealWeek.current
    var meals: [KitchenMeal] = []
    var loading = true
    var errorText: String?

    func load() async {
        let days = week.dayStrings
        do {
            meals = try await KitchenService.meals(from: days[0], through: days[6])
            errorText = nil
        } catch {
            errorText = "Couldn't load this week's menus. Pull to try again."
        }
        loading = false
    }

    func shift(by weeks: Int) {
        week = week.shifted(by: weeks)
        meals = []
        loading = true
    }

    func mine(_ me: UUID?, on day: String) -> KitchenMeal? {
        meals.first { $0.memberId == me && $0.mealDate == day }
    }
    func others(_ me: UUID?, on day: String) -> [KitchenMeal] {
        meals.filter { $0.memberId != me && $0.mealDate == day }
    }
}

// Kitchen: each week the women post what they're making each day, so everyone
// gets ideas for their own house.
struct KitchenView: View {
    @Environment(AppState.self) private var app
    @State private var model = KitchenModel()
    @State private var editing: EditTarget?
    @State private var viewing: KitchenMeal?

    struct EditTarget: Identifiable {
        let day: Date
        let meal: KitchenMeal?
        var id: String { Date.triviaDayString(day) }
    }

    private var meId: UUID? { app.currentMember?.id }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        weekNav
                        if model.loading {
                            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 40)
                        } else {
                            if let e = model.errorText {
                                Text(e).font(Theme.label(14)).foregroundStyle(Theme.action)
                            }
                            sectionLabel("YOUR WEEK")
                            yourWeek
                            sectionLabel("THE CIRCLE'S TABLES").padding(.top, 8)
                            circleMenus
                        }
                    }
                    .padding(20)
                }
                .refreshable { await model.load() }
            }
            .reservesTabBar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle("Kitchen", size: 20) }
            }
            .task(id: model.week.start) { await model.load() }
            .sheet(item: $editing) { t in
                if let me = app.currentMember {
                    MealEditorSheet(day: t.day, meal: t.meal, memberId: me.id) {
                        Task { await model.load() }
                    }
                    .flyUpSheet()
                }
            }
            .sheet(item: $viewing) { meal in
                MealDetailSheet(meal: meal)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private var weekNav: some View {
        HStack(spacing: 14) {
            Button { model.shift(by: -1) } label: {
                Image(systemName: "chevron.left").font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.accent)
            }
            .accessibilityLabel("Previous week")
            VStack(spacing: 2) {
                Text(model.week.title).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                if !model.week.isCurrent {
                    Button("Back to This Week") { model.week = .current; model.loading = true }
                        .font(Theme.label(12, weight: .semibold)).foregroundStyle(Theme.accent)
                }
            }
            Button { model.shift(by: 1) } label: {
                Image(systemName: "chevron.right").font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.accent)
            }
            .accessibilityLabel("Next week")
        }
        .frame(maxWidth: .infinity)
    }

    // One row per day: your dinner, or a prompt to add it.
    private var yourWeek: some View {
        VStack(spacing: 0) {
            ForEach(Array(model.week.days.enumerated()), id: \.offset) { i, day in
                let key = Date.triviaDayString(day)
                let meal = model.mine(meId, on: key)
                Button { editing = EditTarget(day: day, meal: meal) } label: {
                    HStack(spacing: 14) {
                        dayStamp(day, isToday: key == Date.triviaDayString())
                        if let meal {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(meal.title).font(Theme.label(16, weight: .semibold))
                                    .foregroundStyle(Theme.ink).lineLimit(2)
                                if meal.hasRecipe {
                                    Label("Recipe", systemImage: meal.link != nil ? "link" : "text.alignleft")
                                        .font(Theme.label(12)).foregroundStyle(Theme.accent)
                                }
                            }
                        } else {
                            Text("Add dinner").font(Theme.label(15)).foregroundStyle(Theme.textDim)
                        }
                        Spacer()
                        Image(systemName: meal == nil ? "plus.circle" : "pencil")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(meal == nil ? Theme.accent : Theme.textDim)
                    }
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if i < 6 { Divider().overlay(Theme.line) }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 4)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
    }

    // Everyone else's dinners, day by day.
    @ViewBuilder private var circleMenus: some View {
        let days = model.week.days.filter { !model.others(meId, on: Date.triviaDayString($0)).isEmpty }
        if days.isEmpty {
            Text("No one else has posted for this week yet.")
                .font(Theme.label(14)).foregroundStyle(Theme.textDim)
                .frame(maxWidth: .infinity).padding(.vertical, 24)
        } else {
            ForEach(days, id: \.self) { day in
                VStack(alignment: .leading, spacing: 8) {
                    Text(MealWeek.weekday(day, style: "EEEE, MMM d"))
                        .font(Theme.stencil(18)).foregroundStyle(Theme.ink)
                    ForEach(model.others(meId, on: Date.triviaDayString(day))) { meal in
                        Button { viewing = meal } label: { mealCard(meal) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func mealCard(_ meal: KitchenMeal) -> some View {
        FieldPanel {
            HStack(spacing: 12) {
                AvatarBadge(avatar: Avatars.find(meal.avatar), size: 36, memberId: meal.memberId)
                VStack(alignment: .leading, spacing: 2) {
                    Text(meal.title).font(Theme.label(16, weight: .semibold)).foregroundStyle(Theme.ink)
                        .lineLimit(2)
                    Text(meal.name).font(Theme.label(13)).foregroundStyle(Theme.textDim)
                }
                Spacer()
                if meal.hasRecipe {
                    Image(systemName: meal.link != nil ? "link" : "text.alignleft")
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.accent)
                        .accessibilityLabel("Has a recipe")
                }
            }
        }
    }

    private func dayStamp(_ day: Date, isToday: Bool) -> some View {
        VStack(spacing: 0) {
            Text(MealWeek.weekday(day).uppercased())
                .font(Theme.label(10, weight: .bold)).tracking(1)
            Text(MealWeek.weekday(day, style: "d"))
                .font(Theme.stencil(20))
        }
        .foregroundStyle(isToday ? Theme.onPrimary : Theme.ink)
        .frame(width: 46, height: 46)
        .background(isToday ? Theme.action : Theme.surfaceHi, in: RoundedRectangle(cornerRadius: 10))
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(Theme.label(12, weight: .bold)).tracking(1.5).foregroundStyle(Theme.textDim)
    }
}

// Add or edit your dinner for a day.
struct MealEditorSheet: View {
    let day: Date
    let meal: KitchenMeal?
    let memberId: UUID
    var onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var link: String
    @State private var recipe: String
    @State private var working = false
    @State private var errorText: String?

    init(day: Date, meal: KitchenMeal?, memberId: UUID, onChanged: @escaping () -> Void) {
        self.day = day; self.meal = meal; self.memberId = memberId; self.onChanged = onChanged
        _title = State(initialValue: meal?.title ?? "")
        _link = State(initialValue: meal?.recipeURL ?? "")
        _recipe = State(initialValue: meal?.recipeText ?? "")
    }

    private var dayKey: String { Date.triviaDayString(day) }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(MealWeek.weekday(day, style: "EEEE, MMMM d"))
                            .font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.textDim)

                        fieldLabel("WHAT'S FOR DINNER?")
                        TextField("Chicken pot pie", text: $title)
                            .textInputAutocapitalization(.words)
                            .modifier(KitchenField())

                        fieldLabel("RECIPE LINK (OPTIONAL)")
                        TextField("Paste a link from a recipe site", text: $link)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .modifier(KitchenField())

                        fieldLabel("RECIPE OR NOTES (OPTIONAL)")
                        TextEditor(text: $recipe)
                            .frame(minHeight: 160)
                            .scrollContentBackground(.hidden)
                            .modifier(KitchenField())

                        if let errorText {
                            Text(errorText).font(Theme.label(14)).foregroundStyle(Theme.action)
                        }

                        Button { save() } label: {
                            if working { ProgressView().tint(Theme.onPrimary) } else { Text("SAVE") }
                        }
                        .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                        .disabled(working || title.trimmed.isEmpty)
                        .opacity(title.trimmed.isEmpty ? 0.5 : 1)

                        if meal != nil {
                            Button(role: .destructive) { remove() } label: { Text("Remove This Dinner") }
                                .font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.action)
                                .frame(maxWidth: .infinity)
                                .disabled(working)
                        }
                    }
                    .padding(20)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    StencilTitle(meal == nil ? "Add Dinner" : "Edit Dinner", size: 20)
                }
            }
        }
    }

    // Accept "allrecipes.com/..." as well as full links.
    private var normalizedLink: String? {
        let s = link.trimmed
        guard !s.isEmpty else { return nil }
        if s.lowercased().hasPrefix("http://") || s.lowercased().hasPrefix("https://") { return s }
        return "https://" + s
    }

    private func save() {
        working = true; errorText = nil
        Task {
            do {
                try await KitchenService.save(memberId: memberId, day: dayKey, title: title.trimmed,
                                              recipeURL: normalizedLink,
                                              recipeText: recipe.trimmed.isEmpty ? nil : recipe.trimmed)
                onChanged(); dismiss()
            } catch {
                errorText = "Couldn't save. Try again."; working = false
            }
        }
    }

    private func remove() {
        working = true; errorText = nil
        Task {
            do {
                try await KitchenService.delete(memberId: memberId, day: dayKey)
                onChanged(); dismiss()
            } catch {
                errorText = "Couldn't remove. Try again."; working = false
            }
        }
    }
}

private struct KitchenField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Theme.label(16, weight: .regular))
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
    }
}

// Someone's dinner, with her recipe link and notes.
struct MealDetailSheet: View {
    let meal: KitchenMeal

    private var day: Date? { SupabaseManager.dayFormatter.date(from: meal.mealDate) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SheetGrabber().frame(maxWidth: .infinity)
                HStack(spacing: 12) {
                    AvatarBadge(avatar: Avatars.find(meal.avatar), size: 40, memberId: meal.memberId)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(meal.name).font(Theme.label(15, weight: .bold)).foregroundStyle(Theme.ink)
                        if let day {
                            Text(dayLabel(day)).font(Theme.label(13)).foregroundStyle(Theme.textDim)
                        }
                    }
                }
                Text(meal.title).font(Theme.stencil(28)).foregroundStyle(Theme.ink)

                if let url = meal.link {
                    Link(destination: url) {
                        HStack {
                            Image(systemName: "link")
                            Text(url.host(percentEncoded: false)?.replacingOccurrences(of: "www.", with: "") ?? "Open Recipe")
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                        }
                        .font(Theme.label(15, weight: .semibold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(14)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 10))
                    }
                }

                if let text = meal.recipeText?.trimmed, !text.isEmpty {
                    Text(text)
                        .font(Theme.label(16, weight: .regular)).foregroundStyle(Theme.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
                }

                if !meal.hasRecipe {
                    Text("No recipe shared. Ask her about it in the chat!")
                        .font(Theme.label(14)).foregroundStyle(Theme.textDim)
                }
            }
            .padding(20)
        }
        .background(Theme.background.ignoresSafeArea())
        .presentationDragIndicator(.hidden)
    }

    // The stored date is a UTC calendar day; format it in UTC so it doesn't shift.
    private func dayLabel(_ d: Date) -> String {
        let f = DateFormatter(); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "EEEE, MMMM d"
        return f.string(from: d)
    }
}

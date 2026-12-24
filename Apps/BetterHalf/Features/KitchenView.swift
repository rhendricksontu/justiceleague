import SwiftUI
import PhotosUI

@MainActor @Observable
final class RecipeBookModel {
    var recipes: [Recipe] = []
    var loading = true
    var errorText: String?
    var query = ""
    var category: RecipeCategory?

    var filtered: [Recipe] {
        recipes.filter { (category == nil || $0.category == category) && $0.matches(query) }
    }

    func count(_ c: RecipeCategory) -> Int { recipes.filter { $0.category == c }.count }

    func load() async {
        do {
            recipes = try await RecipeService.all()
            errorText = nil
        } catch {
            errorText = "Couldn't load the recipe book. Pull to try again."
        }
        loading = false
    }
}

// The Kitchen tab: a shared recipe book. Search by name, ingredient or who shared
// it, and filter by category.
struct KitchenView: View {
    // A recipe id to open straight into its page (set when a Better Halves chat recipe
    // card is tapped); consumed once handled.
    @Binding var openRecipe: UUID?
    @Environment(AppState.self) private var app
    @State private var model = RecipeBookModel()
    @State private var adding = false
    @State private var opened: Recipe?   // a recipe opened from a Better Halves chat card

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        searchField.padding(.horizontal, 20)
                        categoryChips
                        content.padding(.horizontal, 20)
                    }
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.immediately)
                .refreshable { await model.load() }
            }
            .reservesTabBar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle("Recipe Book", size: 20) }
                BareToolbarItem(.topBarTrailing) {
                    Button { adding = true } label: { BarIcon("plus") }
                        .accessibilityLabel("Add a recipe")
                }
            }
            .navigationDestination(for: Recipe.self) { r in
                RecipeDetailView(recipe: r, isMine: r.memberId == app.currentMember?.id) {
                    Task { await model.load() }
                }
            }
            .task { await model.load() }
            #if DEBUG
            .task {   // Dev shortcut: OPEN_RECIPE=<uuid> opens that recipe's page.
                if let s = ProcessInfo.processInfo.environment["OPEN_RECIPE"], let id = UUID(uuidString: s) {
                    openRecipe = id
                }
            }
            #endif
            // Fetch just that recipe (with a couple of retries, since this can fire
            // while the tab is still appearing and the book is mid-load).
            .onChange(of: openRecipe, initial: true) { _, id in
                guard let id else { return }
                openRecipe = nil
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    for _ in 0..<3 {
                        if let r = try? await RecipeService.recipe(id) { opened = r; break }
                        try? await Task.sleep(for: .seconds(1))
                    }
                }
            }
            .sheet(item: $opened) { r in
                NavigationStack {
                    RecipeDetailView(recipe: r, isMine: r.memberId == app.currentMember?.id) {
                        Task { await model.load() }
                    }
                }
                .flyUpSheet()
            }
            .sheet(isPresented: $adding) {
                RecipeEditorSheet(recipe: nil, defaultCategory: model.category) {
                    Task { await model.load() }
                }
                .flyUpSheet()
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.textDim)
            TextField("Search recipes or ingredients", text: $model.query)
                .submitLabel(.search)
                .font(Theme.label(16, weight: .regular))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !model.query.isEmpty {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.textDim)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", icon: "square.grid.2x2.fill", on: model.category == nil) { model.category = nil }
                ForEach(RecipeCategory.allCases) { c in
                    chip(c.title, icon: c.icon, on: model.category == c) {
                        model.category = (model.category == c) ? nil : c
                    }
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func chip(_ title: String, icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(Theme.label(14, weight: .semibold))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .foregroundStyle(on ? Theme.onAccent : Theme.ink)
                .background(on ? Theme.accent : Theme.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(on ? Color.clear : Theme.line))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var content: some View {
        if model.loading {
            ProgressView().tint(Theme.accent).frame(maxWidth: .infinity).padding(.top, 40)
        } else if let e = model.errorText {
            Text(e).font(Theme.label(14)).foregroundStyle(Theme.warning)
        } else if model.recipes.isEmpty {
            emptyState("The recipe book is empty.", detail: "Tap + to add the first recipe.")
        } else if model.filtered.isEmpty {
            emptyState("No recipes match.", detail: model.category.map { "Nothing in \($0.title) yet." } ?? "Try a different search.")
        } else {
            LazyVStack(spacing: 10) {
                ForEach(model.filtered) { r in
                    NavigationLink(value: r) { RecipeCard(recipe: r) }
                        .buttonStyle(.plain)
                }
            }
        }
    }

    private func emptyState(_ title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "book.closed").font(.system(size: 36)).foregroundStyle(Theme.accent)
            Text(title).font(Theme.stencil(20)).foregroundStyle(Theme.ink)
            Text(detail).font(Theme.label(14)).foregroundStyle(Theme.textDim)
        }
        .frame(maxWidth: .infinity).padding(.top, 50)
    }
}

private struct RecipeCard: View {
    let recipe: Recipe
    var body: some View {
        HStack(spacing: 12) {
            RecipeThumb(recipe: recipe, size: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(recipe.title).font(Theme.label(16, weight: .semibold)).foregroundStyle(Theme.ink)
                    .lineLimit(2).multilineTextAlignment(.leading)
                Text(recipe.category.title).font(Theme.label(13, weight: .semibold))
                    .foregroundStyle(Theme.highlight).lineLimit(1)
                Text("from \(recipe.name)").font(Theme.label(13))
                    .foregroundStyle(Theme.textDim).lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.textDim)
        }
        .padding(10)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
    }
}

// Recipe photo, or the category's icon on a soft tile when there's no photo.
private struct RecipeThumb: View {
    let recipe: Recipe
    let size: CGFloat
    var body: some View {
        Group {
            if let p = recipe.photoPath {
                RecipePhoto(path: p)
            } else {
                ZStack {
                    Theme.surfaceHi
                    Image(systemName: recipe.category.icon)
                        .font(.system(size: size * 0.36)).foregroundStyle(Theme.accentDeep)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// The thumbnail on a Better Halves chat "New Recipe" card (built from the card's meta,
// so it doesn't need the full recipe).
struct RecipeChatThumb: View {
    let photoPath: String?
    let category: String?
    let size: CGFloat
    var body: some View {
        Group {
            if let p = photoPath {
                RecipePhoto(path: p)
            } else {
                ZStack {
                    Theme.surfaceHi
                    Image(systemName: category.flatMap(RecipeCategory.init(rawValue:))?.icon ?? "fork.knife")
                        .font(.system(size: size * 0.36)).foregroundStyle(Theme.accentDeep)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct RecipePhoto: View {
    let path: String
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Theme.surfaceHi
            if let image { Image(uiImage: image).resizable().scaledToFill() }
        }
        .task(id: path) { image = await ProfilePhotoCache.shared.image(for: path, bucket: RecipeService.photoBucket) }
    }
}

// A recipe's full page.
struct RecipeDetailView: View {
    @State var recipe: Recipe
    let isMine: Bool
    var onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let p = recipe.photoPath {
                    RecipePhoto(path: p)
                        .frame(maxWidth: .infinity).frame(height: 240)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Label(recipe.category.title, systemImage: recipe.category.icon)
                        .font(Theme.label(13, weight: .semibold)).foregroundStyle(Theme.highlight)
                    Text(recipe.title).font(Theme.stencil(30)).foregroundStyle(Theme.ink)
                    HStack(spacing: 8) {
                        AvatarBadge(avatar: Avatars.find(recipe.avatar), size: 28, memberId: recipe.memberId)
                        Text("Shared by \(recipe.name)").font(Theme.label(14)).foregroundStyle(Theme.textDim)
                    }
                }

                if let url = recipe.link {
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

                section("INGREDIENTS", recipe.ingredients)
                section("DIRECTIONS", recipe.instructions)
            }
            .padding(20)
            .padding(.bottom, 20)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isMine {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") { editing = true }.foregroundStyle(Theme.accent)
                }
            }
        }
        .sheet(isPresented: $editing) {
            RecipeEditorSheet(recipe: recipe, defaultCategory: nil, onSaved: { onChanged(); dismiss() },
                              onDeleted: { onChanged(); dismiss() })
                .flyUpSheet()
        }
    }

    @ViewBuilder private func section(_ label: String, _ text: String?) -> some View {
        if let t = text?.trimmed, !t.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(label).font(Theme.label(12, weight: .bold)).tracking(1.5).foregroundStyle(Theme.textDim)
                Text(t)
                    .font(Theme.label(16, weight: .regular)).foregroundStyle(Theme.ink)
                    .lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
            }
        }
    }
}

// Add or edit a recipe.
struct RecipeEditorSheet: View {
    let recipe: Recipe?
    var onSaved: () -> Void
    var onDeleted: () -> Void

    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var category: RecipeCategory
    @State private var link: String
    @State private var ingredients: String
    @State private var instructions: String
    @State private var photoItem: PhotosPickerItem?
    @State private var newPhoto: UIImage?
    @State private var removePhoto = false
    @State private var working = false
    @State private var confirmDelete = false
    @State private var errorText: String?
    // Form flow: up/down through the text fields, Done closes the keyboard.
    enum Field: Hashable { case title, link, ingredients, instructions }
    @FocusState private var focus: Field?
    private let fieldOrder: [Field] = [.title, .link, .ingredients, .instructions]

    init(recipe: Recipe?, defaultCategory: RecipeCategory?,
         onSaved: @escaping () -> Void, onDeleted: @escaping () -> Void = {}) {
        self.recipe = recipe; self.onSaved = onSaved; self.onDeleted = onDeleted
        _title = State(initialValue: recipe?.title ?? "")
        _category = State(initialValue: recipe?.category ?? defaultCategory ?? .dinner)
        _link = State(initialValue: recipe?.sourceURL ?? "")
        _ingredients = State(initialValue: recipe?.ingredients ?? "")
        _instructions = State(initialValue: recipe?.instructions ?? "")
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        fieldLabel("RECIPE NAME")
                        TextField("Grandma's banana bread", text: $title)
                            .textInputAutocapitalization(.words).modifier(RecipeField())
                            .formField(Field.title, focus: $focus, order: fieldOrder)

                        fieldLabel("CATEGORY")
                        Menu {
                            Picker("Category", selection: Binding(get: { category }, set: { category = $0; FormHaptics.pick() })) {
                                ForEach(RecipeCategory.allCases) { c in
                                    Label(c.title, systemImage: c.icon).tag(c)
                                }
                            }
                        } label: {
                            HStack {
                                Label(category.title, systemImage: category.icon).foregroundStyle(Theme.ink)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down").foregroundStyle(Theme.textDim)
                            }
                            .modifier(RecipeField())
                        }

                        fieldLabel("PHOTO (OPTIONAL)")
                        photoRow

                        fieldLabel("LINK TO RECIPE (OPTIONAL)")
                        TextField("Paste a link from a recipe site", text: $link)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .modifier(RecipeField())
                            .formField(Field.link, focus: $focus, order: fieldOrder)

                        fieldLabel("INGREDIENTS")
                        TextEditor(text: $ingredients)
                            .frame(minHeight: 140).scrollContentBackground(.hidden).modifier(RecipeField())
                            .focused($focus, equals: .ingredients).id(Field.ingredients)

                        fieldLabel("DIRECTIONS")
                        TextEditor(text: $instructions)
                            .frame(minHeight: 180).scrollContentBackground(.hidden).modifier(RecipeField())
                            .focused($focus, equals: .instructions).id(Field.instructions)

                        if let errorText {
                            Text(errorText).font(Theme.label(14)).foregroundStyle(Theme.warning)
                        }

                        Button { save() } label: {
                            if working { ProgressView().tint(Theme.onPrimary) } else { Text("SAVE RECIPE") }
                        }
                        .buttonStyle(ActionButtonStyle(tint: Theme.action, fg: Theme.onPrimary))
                        .disabled(working || title.trimmed.isEmpty)
                        .opacity(title.trimmed.isEmpty ? 0.5 : 1)

                        if recipe != nil {
                            Button(role: .destructive) { confirmDelete = true } label: { Text("Delete Recipe") }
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
                    StencilTitle(recipe == nil ? "Add Recipe" : "Edit Recipe", size: 20)
                }
            }
            .formKeyboardBar($focus, order: fieldOrder)
            .task {   // A new recipe starts with the keyboard on its name.
                guard recipe == nil else { return }
                try? await Task.sleep(for: .milliseconds(450))
                focus = .title
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task {
                    if let d = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: d) {
                        newPhoto = img; removePhoto = false
                    }
                    photoItem = nil
                }
            }
            .alert("Delete this recipe?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) { delete() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("It will be removed from the recipe book for everyone.") }
        }
    }

    @ViewBuilder private var photoRow: some View {
        let existing = removePhoto ? nil : recipe?.photoPath
        HStack(spacing: 12) {
            Group {
                if let newPhoto {
                    Image(uiImage: newPhoto).resizable().scaledToFill()
                } else if let existing {
                    RecipePhoto(path: existing)
                } else {
                    ZStack { Theme.surfaceHi; Image(systemName: "photo").foregroundStyle(Theme.textDim) }
                }
            }
            .frame(width: 72, height: 72).clipShape(RoundedRectangle(cornerRadius: 10))

            let pickTitle = newPhoto != nil || existing != nil ? "Change Photo" : "Add a Photo"
            PhotosPicker(selection: $photoItem, matching: .images) {
                Text(pickTitle)
                    .font(Theme.label(15, weight: .semibold)).foregroundStyle(Theme.accent)
            }
            Spacer()
            if newPhoto != nil || existing != nil {
                Button("Remove") { newPhoto = nil; removePhoto = true }
                    .font(Theme.label(14)).foregroundStyle(Theme.warning)
            }
        }
    }

    private var normalizedLink: String? {
        let s = link.trimmed
        guard !s.isEmpty else { return nil }
        let l = s.lowercased()
        return (l.hasPrefix("http://") || l.hasPrefix("https://")) ? s : "https://" + s
    }

    private func nilIfBlank(_ s: String) -> String? { s.trimmed.isEmpty ? nil : s.trimmed }

    private func save() {
        guard let me = app.currentMember else { return }
        working = true; errorText = nil
        Task {
            do {
                var photoPath = removePhoto ? nil : recipe?.photoPath
                if let img = newPhoto, let jpeg = Self.scaled(img, maxSide: 1400).jpegData(compressionQuality: 0.8) {
                    let path = try await GroupService.uploadJPEG(jpeg, bucket: RecipeService.photoBucket, memberId: me.id)
                    ProfilePhotoCache.shared.store(img, for: path, bucket: RecipeService.photoBucket)
                    photoPath = path
                }
                let row = RecipeService.Row(member_id: me.id, title: title.trimmed, category: category.rawValue,
                                            source_url: normalizedLink, ingredients: nilIfBlank(ingredients),
                                            instructions: nilIfBlank(instructions), photo_path: photoPath)
                if let recipe {
                    try await RecipeService.update(id: recipe.id, row)
                    if let old = recipe.photoPath, old != photoPath {
                        try? await GroupService.removeStorageObject(bucket: RecipeService.photoBucket, path: old)
                    }
                } else {
                    try await RecipeService.create(row)
                }
                onSaved(); dismiss()
            } catch {
                errorText = "Couldn't save the recipe. Try again."; working = false
            }
        }
    }

    private func delete() {
        guard let recipe else { return }
        working = true
        Task {
            do { try await RecipeService.delete(recipe); onDeleted(); dismiss() }
            catch { errorText = "Couldn't delete. Try again."; working = false }
        }
    }

    static func scaled(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let w = image.size.width, h = image.size.height
        let s = min(1, maxSide / max(w, h))
        guard s < 1 else { return image }
        let size = CGSize(width: w * s, height: h * s)
        let format = UIGraphicsImageRendererFormat.default(); format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

private struct RecipeField: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Theme.label(16, weight: .regular))
            .padding(12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
    }
}

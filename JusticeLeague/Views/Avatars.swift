import SwiftUI

// The selectable G.I. Joe (1983) avatars — each a character portrait image.
struct JoeAvatar: Identifiable, Hashable {
    let id: String
    let name: String
    let image: String        // asset-catalog image name
    let clownImage: String   // clown-portrait variant, shown when the member is clowned
    let hex: UInt32
    var color: Color { Color(hex: hex) }
}

enum Avatars {
    static let all: [JoeAvatar] = [
        JoeAvatar(id: "duke",          name: "Duke",          image: "Duke",         clownImage: "DukeClown",         hex: 0xC79A3B),
        JoeAvatar(id: "flint",         name: "Flint",         image: "Flint",        clownImage: "FlintClown",        hex: 0x6B7B3A),
        JoeAvatar(id: "sgt_slaughter", name: "SGT Slaughter", image: "SgtSlaughter", clownImage: "SGTSlaughterClown", hex: 0x7B241C),
        JoeAvatar(id: "roadblock",     name: "Roadblock",     image: "Roadblock",    clownImage: "RoadblockClown",    hex: 0xC0651D),
        JoeAvatar(id: "destro",        name: "Destro",        image: "Destro",       clownImage: "DestroClown",       hex: 0x566573),
        JoeAvatar(id: "cobra",         name: "Cobra",         image: "Cobra",        clownImage: "CobraClown",        hex: 0x922B21),
        JoeAvatar(id: "snake_eyes",    name: "Snake Eyes",    image: "SnakeEyes",    clownImage: "SnakeEyesClown",    hex: 0x26262B),
    ]
    static func find(_ id: String?) -> JoeAvatar? {
        guard let id else { return nil }
        return all.first { $0.id == id }
    }

    // Every avatar shares one field-drab green (Stalker's) for a cohesive look.
    static let badgeGreen     = Color(hex: 0x4E6B2F)
    static let badgeGreenTop  = Color(hex: 0x5E7F3A)   // slightly lit top for depth
    static let badgeGreenEdge = Color(hex: 0x374B20)   // thin darker rim
}

// Circular avatar badge — the chosen G.I. Joe's portrait, clipped to a circle.
// Falls back to a neutral person glyph when no avatar has been chosen.
struct AvatarBadge: View {
    let avatar: JoeAvatar?
    var size: CGFloat = 56
    var memberId: UUID? = nil   // when this member is clowned, the clown portrait shows
    var forceClown: Bool = false   // always show the clown portrait (e.g. the Clowning board)

    private var imageName: String? {
        guard let avatar else { return nil }
        let clown = forceClown || ClownStore.shared.isClowned(memberId)
        return clown ? avatar.clownImage : avatar.image
    }

    var body: some View {
        ZStack {
            if let imageName {
                Image(imageName)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle().fill(Theme.surfaceHi)
                Image(systemName: "person")
                    .font(.system(size: size * 0.44, weight: .regular))
                    .foregroundStyle(.black)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(
                avatar == nil ? Color.black.opacity(0.18) : Avatars.badgeGreenEdge,
                lineWidth: 1
            )
        )
    }
}

// Avatar badge with the chosen G.I. Joe's codename beneath it. Shows nothing
// under the badge when the member hasn't picked an avatar yet.
struct LabeledAvatar: View {
    let avatarId: String?
    var size: CGFloat = 56
    var nameSize: CGFloat = 11
    var memberId: UUID? = nil
    var forceClown: Bool = false

    var body: some View {
        VStack(spacing: 4) {
            AvatarBadge(avatar: Avatars.find(avatarId), size: size, memberId: memberId, forceClown: forceClown)
            if let joe = Avatars.find(avatarId) {
                Text(joe.name)
                    .font(Theme.label(nameSize, weight: .bold))
                    .foregroundStyle(.black)
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .frame(maxWidth: size + 16)
            }
        }
    }
}

struct AvatarPickerView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var takenByOthers: Set<String> = []
    @State private var savingId: String?
    @State private var errorText: String?

    private let columnGap: CGFloat = 14
    private var currentId: String? { app.currentMember?.avatar }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: columnGap), count: 3)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 14) {
                        Text("Pick your G.I. Joe. Once you choose, no one else in the group can use it.")
                            .font(Theme.label(14, weight: .regular)).foregroundStyle(.black)
                            .multilineTextAlignment(.center).padding(.horizontal, 8)

                        if let e = errorText {
                            Text(e).font(Theme.label(13)).foregroundStyle(Theme.red)
                        }

                        LazyVGrid(columns: columns, spacing: 18) {
                            ForEach(Avatars.all) { a in
                                cell(a)
                            }
                        }
                    }
                    .padding(20)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { StencilTitle("Choose Avatar", size: 20) }
            }
            .task { await loadTaken() }
        }
    }

    @ViewBuilder
    private func cell(_ a: JoeAvatar) -> some View {
        let taken = takenByOthers.contains(a.id)
        let selected = currentId == a.id
        Button {
            Task { await select(a) }
        } label: {
            VStack(spacing: 6) {
                AvatarBadge(avatar: a, size: 68)
                    .opacity(taken ? 0.3 : 1)
                    .overlay(alignment: .topTrailing) {
                        if selected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 20))
                                .foregroundStyle(Theme.cyan)
                                .background(Circle().fill(.white))
                        }
                    }
                    .overlay {
                        if savingId == a.id { ProgressView().tint(.white) }
                    }
                Text(a.name)
                    .font(Theme.label(12, weight: .bold))
                    .foregroundStyle(.black)
                    .lineLimit(1).minimumScaleFactor(0.7)
                Text(taken ? "Taken" : (selected ? "Yours" : " "))
                    .font(Theme.label(10, weight: .bold))
                    .foregroundStyle(taken ? Theme.red : Theme.cyan)
            }
        }
        .disabled(taken || savingId != nil)
    }

    private func loadTaken() async {
        let members = (try? await TriviaService.allMembers()) ?? []
        let mine = app.currentMember?.id
        takenByOthers = Set(members.filter { $0.id != mine }.compactMap { $0.avatar })
    }

    private func select(_ a: JoeAvatar) async {
        errorText = nil
        savingId = a.id
        // Tapping the avatar you already have clears it back to the default.
        let newValue: String? = (currentId == a.id) ? nil : a.id
        if await app.setMyAvatar(newValue) {
            dismiss()
        } else {
            errorText = "\(a.name) was just taken. Pick another."
            await loadTaken()
        }
        savingId = nil
    }
}

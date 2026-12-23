import SwiftUI
import PhotosUI

// One selectable avatar. Each app lists its own set in `Avatars.all` (Brand/AvatarSet.swift).
struct AvatarOption: Identifiable, Hashable {
    let id: String
    let name: String
    let image: String        // asset-catalog image name
    let clownImage: String   // clown-portrait variant, shown when the member is clowned
    let hex: UInt32
    var photoPath: String? = nil   // set for an uploaded profile photo (see Avatars.find)
    var color: Color { Color(hex: hex) }
}

extension Avatars {
    // A member's avatar value is either an id from `all` or "photo:<storage path>"
    // for an uploaded profile photo (Better Half).
    static let photoPrefix = "photo:"

    static func find(_ id: String?) -> AvatarOption? {
        guard let id else { return nil }
        if id.hasPrefix(photoPrefix) {
            return AvatarOption(id: id, name: "", image: "", clownImage: "", hex: 0,
                                photoPath: String(id.dropFirst(photoPrefix.count)))
        }
        return all.first { $0.id == id }
    }
}

// Circular avatar badge — the chosen G.I. Joe's portrait, clipped to a circle.
// Falls back to a neutral person glyph when no avatar has been chosen.
struct AvatarBadge: View {
    let avatar: AvatarOption?
    var size: CGFloat = 56
    var memberId: UUID? = nil   // when this member is clowned, the clown portrait shows
    var forceClown: Bool = false   // always show the clown portrait (e.g. the Clowning board)

    private var imageName: String? {
        guard let avatar, avatar.photoPath == nil else { return nil }
        #if JUSTICE_LEAGUE
        let clown = forceClown || ClownStore.shared.isClowned(memberId)
        return clown ? avatar.clownImage : avatar.image
        #else
        return avatar.image
        #endif
    }

    var body: some View {
        ZStack {
            if let path = avatar?.photoPath {
                ProfilePhotoImage(path: path, size: size)
            } else if let imageName {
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
            if let joe = Avatars.find(avatarId), joe.photoPath == nil {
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
                        Text("Pick your \(Copy.avatarNoun). Once you choose, no one else in the group can use it.")
                            .font(Theme.label(14, weight: .regular)).foregroundStyle(.black)
                            .multilineTextAlignment(.center).padding(.horizontal, 8)

                        if let e = errorText {
                            Text(e).font(Theme.label(13)).foregroundStyle(Theme.warning)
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
    private func cell(_ a: AvatarOption) -> some View {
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
                                .foregroundStyle(Theme.accent)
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
                    .foregroundStyle(taken ? Theme.warning : Theme.accent)
            }
        }
        .disabled(taken || savingId != nil)
    }

    private func loadTaken() async {
        let members = (try? await GroupService.allMembers()) ?? []
        let mine = app.currentMember?.id
        takenByOthers = Set(members.filter { $0.id != mine }.compactMap { $0.avatar })
    }

    private func select(_ a: AvatarOption) async {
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

// An uploaded profile photo from the private profile-photos bucket.
struct ProfilePhotoImage: View {
    let path: String
    let size: CGFloat
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Circle().fill(Theme.surfaceHi)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .task(id: path) { image = await ProfilePhotoCache.shared.image(for: path) }
    }
}

// Images from private storage buckets (profile and recipe photos), cached in
// memory for the session so lists don't refetch them.
@MainActor
final class ProfilePhotoCache {
    static let shared = ProfilePhotoCache()
    private var images: [String: UIImage] = [:]
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    func image(for path: String, bucket: String = GroupService.profilePhotoBucket) async -> UIImage? {
        let key = bucket + "/" + path
        if let img = images[key] { return img }
        if let task = inFlight[key] { return await task.value }
        let task = Task<UIImage?, Never> {
            guard let data = try? await GroupService.storageData(bucket: bucket, path: path) else { return nil }
            return UIImage(data: data)
        }
        inFlight[key] = task
        let img = await task.value
        inFlight[key] = nil
        if let img { images[key] = img }
        return img
    }

    func store(_ image: UIImage, for path: String, bucket: String = GroupService.profilePhotoBucket) {
        images[bucket + "/" + path] = image
    }
}

// Edit Profile row for choosing a real profile photo (Better Half). The photo is
// center-cropped to a square, scaled down and uploaded as a JPEG.
@MainActor
struct ProfilePhotoPickerRow: View {
    @Environment(AppState.self) private var app
    @State private var item: PhotosPickerItem?
    @State private var working = false
    @State private var failed = false

    var body: some View {
        let avatarId = app.currentMember?.avatar
        let memberId = app.currentMember?.id
        let title = avatarId == nil ? "Add a Photo" : "Change Photo"
        let subtitle = failed ? "Couldn't upload. Try again." : "Choose a photo from your library"
        let isFailed = failed, isWorking = working
        PhotosPicker(selection: $item, matching: .images) {
            PhotoRowLabel(avatarId: avatarId, memberId: memberId, title: title,
                          subtitle: subtitle, failed: isFailed, working: isWorking)
        }
        .disabled(working)
        .onChange(of: item) { _, newItem in
            guard let newItem else { return }
            Task { await upload(newItem) }
        }
    }

    private func upload(_ item: PhotosPickerItem) async {
        guard let me = app.currentMember else { return }
        working = true; failed = false
        defer { working = false; self.item = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let img = UIImage(data: data),
              let square = Self.squareThumbnail(img, side: 600),
              let jpeg = square.jpegData(compressionQuality: 0.82) else { failed = true; return }
        do {
            let path = try await GroupService.uploadProfilePhoto(jpeg, memberId: me.id)
            ProfilePhotoCache.shared.store(square, for: path)
            if !(await app.setMyAvatar(Avatars.photoPrefix + path)) { failed = true }
        } catch {
            failed = true
        }
    }

    static func squareThumbnail(_ image: UIImage, side: CGFloat) -> UIImage? {
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0 else { return nil }
        let scale = side / min(w, h)
        let drawSize = CGSize(width: w * scale, height: h * scale)
        let origin = CGPoint(x: (side - drawSize.width) / 2, y: (side - drawSize.height) / 2)
        let format = UIGraphicsImageRendererFormat.default(); format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(origin: origin, size: drawSize))
        }
    }
}

private struct PhotoRowLabel: View {
    let avatarId: String?
    let memberId: UUID?
    let title: String
    let subtitle: String
    let failed: Bool
    let working: Bool

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                AvatarBadge(avatar: Avatars.find(avatarId), size: 56, memberId: memberId)
                if working { ProgressView().tint(Theme.accent) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.label(16, weight: .bold)).foregroundStyle(.black)
                Text(subtitle).font(Theme.label(12)).foregroundStyle(failed ? Theme.warning : Theme.textDim)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.black)
        }
    }
}

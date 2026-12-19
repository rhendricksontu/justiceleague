import SwiftUI

// Kitchen: each week the women post what they're making each day, so everyone
// gets ideas for their own house. (Placeholder until the feature is built.)
struct KitchenView: View {
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        Image(systemName: "fork.knife")
                            .font(.system(size: 44)).foregroundStyle(Theme.accent)
                        Text("This week's menus are coming soon.")
                            .font(Theme.label(16)).foregroundStyle(Theme.textDim)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 120)
                }
            }
            .reservesTabBar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle("Kitchen", size: 20) }
            }
        }
    }
}

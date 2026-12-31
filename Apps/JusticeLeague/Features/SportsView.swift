import SwiftUI

// The Pick 'Em tab — gentlemen's betting for fun (never for money).
struct SportsView: View {
    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        PickemSection()
                        Spacer(minLength: 40)
                    }
                    .padding(20)
                }
            }
            .reservesTabBar()
            .hostsSheets()   // for the Pick 'Em board's forms
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                BareToolbarItem(.topBarLeading) { ProfileAvatarButton() }
                ToolbarItem(placement: .principal) { StencilTitle("Pick 'Em", size: 20) }
            }
        }
    }
}

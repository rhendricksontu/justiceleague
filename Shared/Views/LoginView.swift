import SwiftUI

struct LoginView: View {
    @Environment(AppState.self) private var app
    @State private var phone = ""
    @FocusState private var focused: Bool

    // Formats digits into (XXX) XXX-XXXX live as the user types. Idempotent.
    private func formatUSPhone(_ raw: String) -> String {
        let digits = String(raw.filter(\.isNumber).prefix(10))
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i == 0 { out += "(" }
            else if i == 3 { out += ") " }
            else if i == 6 { out += "-" }
            out.append(ch)
        }
        return out
    }

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            VStack(spacing: 22) {
                Spacer().frame(maxHeight: 90)

                AppWordmark(size: 38)

                FieldPanel {
                    VStack(alignment: .leading, spacing: 14) {
                        StencilTitle(Copy.loginTitle, size: 20, solid: true, slanted: false)
                        Text("Enter your phone number to sign in.")
                            .font(Theme.label(14, weight: .regular))
                            .foregroundStyle(.black)

                        TextField("", text: $phone)
                            .keyboardType(.phonePad)
                            .textContentType(.telephoneNumber)
                            .focused($focused)
                            .onChange(of: phone) { _, newValue in
                                let formatted = formatUSPhone(newValue)
                                if formatted != newValue { phone = formatted }
                            }
                            .font(Theme.label(20, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(12)
                            .background(Theme.surfaceHi)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))

                        if let err = app.loginError {
                            Text(err)
                                .font(Theme.label(13, weight: .medium))
                                .foregroundStyle(Theme.warning)
                        }

                        Button {
                            focused = false
                            Task { await app.signIn(phone: phone) }
                        } label: {
                            if app.isWorkingOnLogin {
                                ProgressView().tint(.black)
                            } else {
                                Text("SIGN IN")
                            }
                        }
                        .buttonStyle(ActionButtonStyle())
                        .disabled(app.isWorkingOnLogin || phone.filter(\.isNumber).count < 10)
                        .opacity(phone.filter(\.isNumber).count < 10 ? 0.5 : 1)
                    }
                }
                .padding(.horizontal, 20)

                Spacer()
            }
        }
        // Keep the layout fixed so the card doesn't jump when the keypad shows/hides;
        // the content sits high enough to stay clear of the keyboard.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onAppear { focused = true }
        .dismissKeyboardOnTap()
    }
}

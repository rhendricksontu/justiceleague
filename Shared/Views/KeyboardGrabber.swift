import SwiftUI

// Keyboard dismissal helpers. Tapping empty space (or scrolling) closes the
// keyboard, so no on-screen grabber bar is needed. Attach `.dismissKeyboardOnTap()`
// to any text-entry screen.
extension View {
    /// Tap anywhere on this view — outside a control like a TextField or Button —
    /// to close the keyboard. Uses `onTapGesture` so taps on interactive controls
    /// still reach them (i.e. tapping a field to focus it keeps working).
    func dismissKeyboardOnTap() -> some View {
        onTapGesture { KeyboardDismiss.resign() }
    }
}

@MainActor
enum KeyboardDismiss {
    static func resign() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
    }
}

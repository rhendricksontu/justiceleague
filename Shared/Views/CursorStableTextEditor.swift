import SwiftUI
import UIKit

// A drop-in replacement for SwiftUI's `TextEditor` that doesn't fight the caret.
// SwiftUI's TextEditor snaps the cursor to the end of the text on any incidental
// re-render of the enclosing view — so tapping to reposition the caret "bounces"
// you elsewhere. This UITextView-backed editor only rewrites its contents when the
// text has genuinely changed (and never mid-IME-composition), so wherever you put
// the cursor is where it stays.
struct CursorStableTextEditor: UIViewRepresentable {
    @Binding var text: String
    var size: CGFloat = 17
    var weight: Font.Weight = .semibold
    var doneBar: Bool = true      // a Done button above the keyboard to close it

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.font = font
        tv.backgroundColor = .clear
        tv.textColor = UIColor(Theme.textPrimary)
        tv.tintColor = UIColor(Theme.accent)
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.text = text
        if doneBar {
            let bar = UIToolbar()
            bar.items = [UIBarButtonItem(systemItem: .flexibleSpace),
                         UIBarButtonItem(title: "Done", style: .done, target: tv,
                                         action: #selector(UIResponder.resignFirstResponder))]
            bar.tintColor = UIColor(Theme.accent)
            bar.sizeToFit()
            tv.inputAccessoryView = bar
        }
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.font != font { uiView.font = font }
        // The fix: leave the text (and therefore the selection) untouched unless it
        // actually differs from the binding and the user isn't mid-composition.
        if uiView.text != text && uiView.markedTextRange == nil { uiView.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        let parent: CursorStableTextEditor
        init(_ parent: CursorStableTextEditor) { self.parent = parent }
        func textViewDidChange(_ textView: UITextView) { parent.text = textView.text }
    }

    // Match Theme.label: the system font at the requested size/weight (rounded in
    // Justice League, the default design in Better Half).
    private var font: UIFont {
        let base = UIFont.systemFont(ofSize: size, weight: uiWeight)
        #if JUSTICE_LEAGUE
        if let d = base.fontDescriptor.withDesign(.rounded) { return UIFont(descriptor: d, size: size) }
        #endif
        return base
    }
    private var uiWeight: UIFont.Weight {
        if weight == .bold { return .bold }
        if weight == .semibold { return .semibold }
        if weight == .medium { return .medium }
        if weight == .heavy { return .heavy }
        if weight == .light { return .light }
        return .regular
    }
}

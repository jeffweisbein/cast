#if os(macOS)
import AppKit

extension Notification.Name {
    /// Asks the chat composer to take the keyboard back, e.g. after Find closes.
    static let castRestoreComposerFocus = Notification.Name("CastRestoreComposerFocus")
}

/// Restore the chat insertion point on activation, after AppKit has delivered
/// the click that activated the window. Never compete with another text editor.
final class MacOSComposerTextView: NSTextView {
    var applicationIsActive: () -> Bool = { NSApp.isActive }
    /// Reports when the editor actually gains or loses first responder, including a plain
    /// click into the field. `textDidBeginEditing` only fires on the first keystroke.
    var onFocusChange: ((Bool) -> Void)?
    private var focusRequest = 0

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { self.onFocusChange?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { self.onFocusChange?(false) }
        return resigned
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        focusRequest += 1
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self, selector: #selector(activationChanged),
            name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(
            self, selector: #selector(activationChanged),
            name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(
            self, selector: #selector(activationChanged),
            name: .castRestoreComposerFocus, object: nil)
        requestComposerFocus()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func activationChanged(_ notification: Notification) {
        requestComposerFocus()
    }

    private func requestComposerFocus() {
        focusRequest += 1
        let request = focusRequest
        DispatchQueue.main.async { [weak self] in
            guard let self, self.focusRequest == request else { return }
            self.restoreComposerFocus()
        }
    }

    @discardableResult
    func restoreComposerFocus() -> Bool {
        guard applicationIsActive(), let window, window.isKeyWindow,
              !window.isMiniaturized, window.attachedSheet == nil,
              NSApp.modalWindow == nil, !isHiddenOrHasHiddenAncestor,
              isEditable else { return false }
        if window.firstResponder === self { return true }
        if let editor = window.firstResponder as? NSTextView,
           editor.isEditable || editor.selectedRange().length > 0 { return false }
        if let field = window.firstResponder as? NSTextField,
           field.isEditable || field.isSelectable { return false }
        return window.makeFirstResponder(self)
    }
}
#endif

import UIKit

/// UITextInput conformance — the IME integration at the heart of this app.
///
/// Design (see docs/ARCHITECTURE.md §4.4): the "document" UIKit edits is
/// only the current preedit buffer. Committed text is sent to the pty and
/// leaves the document immediately, so the document is empty whenever the
/// user is not composing. Japanese input flows like this:
///
///   1. User types "nihongo" → IME calls setMarkedText("にほんご", ...)
///      repeatedly as the composition evolves. Nothing goes to the remote;
///      the view draws the preedit overlay at the terminal cursor.
///   2. Space opens candidates; IME keeps replacing the marked text
///      ("日本語"). Arrow keys stay with the IME (keyCommands is empty
///      while composing).
///   3. Return (or candidate tap) commits → insertText("日本語") →
///      the string finally goes over SSH and the overlay disappears.
///      The remote echoes it back and it appears in the grid.
///
/// UIKit talks UTF-16 (NSRange); all offsets here are UTF-16 units.
extension TerminalGridUIView: UITextInput {

    // MARK: Document accessors

    private var documentText: NSString {
        (preedit?.text ?? "") as NSString
    }

    private func clamp(_ offset: Int) -> Int {
        min(max(offset, 0), documentText.length)
    }

    // MARK: UIKeyInput (inherited by UITextInput)

    var hasText: Bool { true }

    func insertText(_ text: String) {
        // Commit: end composition (overlay disappears) and send for real.
        // The remote's echo-back repaints the text into the grid.
        preedit = nil
        // Sticky Ctrl from the key bar turns this character into its
        // control byte (and disarms either way).
        if stickyCtrl, let control = applyStickyCtrl(to: text) {
            onInput?(control)
            return
        }
        // The software keyboard's return key arrives as "\n"; a PTY expects CR.
        onInput?(text.replacingOccurrences(of: "\n", with: "\r"))
    }

    func deleteBackward() {
        // While composing the IME edits via setMarkedText and this is not
        // called; defensively drop one grapheme if it ever is.
        if var p = preedit {
            guard !p.text.isEmpty else { return }
            p.text.removeLast()
            p.selectedRange = NSRange(location: (p.text as NSString).length, length: 0)
            preedit = p.text.isEmpty ? nil : p
            return
        }
        onInput?("\u{7f}")
    }

    // MARK: Marked text (the IME composition)

    var markedTextRange: UITextRange? {
        guard preedit != nil else { return nil }
        return TerminalTextRange(start: 0, end: documentText.length)
    }

    var markedTextStyle: [NSAttributedString.Key: Any]? {
        get { markedTextStyleStorage }
        set { markedTextStyleStorage = newValue }
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let text = markedText ?? ""
        if text.isEmpty {
            preedit = nil
            return
        }
        let length = (text as NSString).length
        let location = min(max(selectedRange.location, 0), length)
        let clampedLength = min(selectedRange.length, length - location)
        preedit = Preedit(
            text: text,
            selectedRange: NSRange(location: location, length: clampedLength))
    }

    func unmarkText() {
        // Contract: accept the composition as if typed.
        guard let text = preedit?.text else { return }
        insertText(text)
    }

    // MARK: Selection

    var selectedTextRange: UITextRange? {
        get {
            guard let preedit else {
                return TerminalTextRange(start: 0, end: 0)
            }
            return TerminalTextRange(preedit.selectedRange)
        }
        set {
            guard var p = preedit, let range = newValue as? TerminalTextRange else { return }
            p.selectedRange = range.nsRange
            preedit = p
        }
    }

    func text(in range: UITextRange) -> String? {
        guard let range = range as? TerminalTextRange else { return nil }
        let bounded = NSIntersectionRange(
            range.nsRange, NSRange(location: 0, length: documentText.length))
        return documentText.substring(with: bounded)
    }

    func replace(_ range: UITextRange, withText text: String) {
        // Only the preedit is editable. Outside composition (e.g. dictation
        // inserting into the "empty document") this degenerates to a commit.
        guard var p = preedit, let range = range as? TerminalTextRange else {
            insertText(text)
            return
        }
        let bounded = NSIntersectionRange(
            range.nsRange, NSRange(location: 0, length: (p.text as NSString).length))
        p.text = (p.text as NSString).replacingCharacters(in: bounded, with: text)
        let caret = bounded.location + (text as NSString).length
        p.selectedRange = NSRange(location: caret, length: 0)
        preedit = p.text.isEmpty ? nil : p
    }

    // MARK: Positions and ranges (UTF-16 offset arithmetic)

    var beginningOfDocument: UITextPosition { TerminalTextPosition(0) }
    var endOfDocument: UITextPosition { TerminalTextPosition(documentText.length) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = fromPosition as? TerminalTextPosition,
              let to = toPosition as? TerminalTextPosition else { return nil }
        return TerminalTextRange(start: from.offset, end: to.offset)
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let position = position as? TerminalTextPosition else { return nil }
        let target = position.offset + offset
        guard target >= 0, target <= documentText.length else { return nil }
        return TerminalTextPosition(target)
    }

    func position(
        from position: UITextPosition,
        in direction: UITextLayoutDirection,
        offset: Int
    ) -> UITextPosition? {
        switch direction {
        case .right: self.position(from: position, offset: offset)
        case .left: self.position(from: position, offset: -offset)
        default: position // single line: up/down don't move
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = (position as? TerminalTextPosition)?.offset,
              let b = (other as? TerminalTextPosition)?.offset else { return .orderedSame }
        if a < b { return .orderedAscending }
        if a > b { return .orderedDescending }
        return .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = (from as? TerminalTextPosition)?.offset,
              let b = (toPosition as? TerminalTextPosition)?.offset else { return 0 }
        return b - a
    }

    func position(
        within range: UITextRange, farthestIn direction: UITextLayoutDirection
    ) -> UITextPosition? {
        guard let range = range as? TerminalTextRange else { return nil }
        return direction == .left || direction == .up ? range.start : range.end
    }

    func characterRange(
        byExtending position: UITextPosition, in direction: UITextLayoutDirection
    ) -> UITextRange? {
        guard let position = position as? TerminalTextPosition else { return nil }
        return direction == .left || direction == .up
            ? TerminalTextRange(start: 0, end: position.offset)
            : TerminalTextRange(start: position.offset, end: documentText.length)
    }

    // MARK: Geometry — where the IME shows its candidate window

    func caretRect(for position: UITextPosition) -> CGRect {
        let offset = clamp((position as? TerminalTextPosition)?.offset ?? 0)
        let origin = preeditOrigin
        return CGRect(
            x: origin.x + preeditPrefixWidth(upTo: offset),
            y: origin.y,
            width: 2,
            height: cellHeight)
    }

    func firstRect(for range: UITextRange) -> CGRect {
        guard let range = range as? TerminalTextRange else { return .zero }
        let origin = preeditOrigin
        let startX = preeditPrefixWidth(upTo: clamp(range.startOffset))
        let endX = preeditPrefixWidth(upTo: clamp(range.endOffset))
        return CGRect(
            x: origin.x + startX,
            y: origin.y,
            width: max(endX - startX, 2),
            height: cellHeight)
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        [TerminalTextSelectionRect(
            rect: firstRect(for: range), containsStart: true, containsEnd: true)]
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        // Rough single-line hit test over the preedit; exactness only
        // matters for tap-to-move-caret inside the composition.
        let x = point.x - preeditOrigin.x
        var best = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for offset in 0...documentText.length {
            let distance = abs(preeditPrefixWidth(upTo: offset) - x)
            if distance < bestDistance {
                bestDistance = distance
                best = offset
            }
        }
        return TerminalTextPosition(best)
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        closestPosition(to: point)
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        guard let position = closestPosition(to: point) as? TerminalTextPosition,
              position.offset < documentText.length else { return nil }
        return TerminalTextRange(start: position.offset, end: position.offset + 1)
    }

    // MARK: Writing direction (single-direction terminal)

    func baseWritingDirection(
        for position: UITextPosition, in direction: UITextStorageDirection
    ) -> NSWritingDirection {
        .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    // MARK: Plumbing

    var inputDelegate: (any UITextInputDelegate)? {
        get { textInputDelegate }
        set { textInputDelegate = newValue }
    }

    var tokenizer: any UITextInputTokenizer { tokenizerStorage }

    var textInputView: UIView { self }
}

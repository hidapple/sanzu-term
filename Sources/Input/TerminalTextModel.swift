import UIKit

/// Text-model objects for the UITextInput conformance.
///
/// The "document" UIKit sees is only the current preedit (IME marked text)
/// buffer — committed text goes straight to the pty and is never part of
/// the document. Positions are therefore plain UTF-16 offsets into that
/// small buffer (UIKit's NSRange-based IME calls are UTF-16 native).

final class TerminalTextPosition: UITextPosition {
    let offset: Int

    init(_ offset: Int) {
        self.offset = offset
    }
}

final class TerminalTextRange: UITextRange {
    let startOffset: Int
    let endOffset: Int

    init(start: Int, end: Int) {
        self.startOffset = min(start, end)
        self.endOffset = max(start, end)
    }

    convenience init(_ range: NSRange) {
        self.init(start: range.location, end: range.location + range.length)
    }

    var nsRange: NSRange {
        NSRange(location: startOffset, length: endOffset - startOffset)
    }

    override var start: UITextPosition { TerminalTextPosition(startOffset) }
    override var end: UITextPosition { TerminalTextPosition(endOffset) }
    override var isEmpty: Bool { startOffset == endOffset }
}

/// UIKit asks for selection rects to draw its own selection UI; the
/// preedit is a single line so one rect is always enough.
final class TerminalTextSelectionRect: UITextSelectionRect {
    private let rectValue: CGRect
    private let start: Bool
    private let end: Bool

    init(rect: CGRect, containsStart: Bool, containsEnd: Bool) {
        self.rectValue = rect
        self.start = containsStart
        self.end = containsEnd
    }

    override var rect: CGRect { rectValue }
    override var writingDirection: NSWritingDirection { .leftToRight }
    override var isVertical: Bool { false }
    override var containsStart: Bool { start }
    override var containsEnd: Bool { end }
}

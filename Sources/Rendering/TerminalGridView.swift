import SwiftUI
import UIKit
import CoreText

/// SwiftUI wrapper for the cell grid renderer.
struct TerminalGridView: UIViewRepresentable {
    var snapshot: TerminalSnapshot?
    /// Called with bytes the user typed; nil disables input handling.
    var onInput: ((String) -> Void)?

    func makeUIView(context: Context) -> TerminalGridUIView {
        TerminalGridUIView()
    }

    func updateUIView(_ view: TerminalGridUIView, context: Context) {
        view.snapshot = snapshot
        view.onInput = onInput
    }
}

/// CoreText-based cell grid renderer.
///
/// CPU drawing of the full grid is plenty fast at this stage and keeps the
/// coordinate/metrics logic in one obvious place; the plan is to swap this
/// for a Metal renderer behind the same `TerminalSnapshot` boundary once
/// SSH IO makes redraw frequency matter.
final class TerminalGridUIView: UIView {
    var snapshot: TerminalSnapshot? {
        didSet {
            setNeedsDisplay()
            if (snapshot?.cols, snapshot?.rows) != (oldValue?.cols, oldValue?.rows) {
                invalidateIntrinsicContentSize()
            }
        }
    }

    var onInput: ((String) -> Void)?

    private let metrics = FontMetrics(size: 14)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didTap)))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: Keyboard input (interim)
    //
    // UIKeyInput is a stopgap so the terminal is usable before the real
    // UITextInput/IME layer lands: ASCII and hardware keys work, but
    // Japanese conversion goes uncomposed. Do not grow this into a text
    // system — replace it.

    override var canBecomeFirstResponder: Bool { onInput != nil }

    @objc private func didTap() {
        becomeFirstResponder()
    }

    override var keyCommands: [UIKeyCommand]? {
        let keys: [(String, String)] = [
            (UIKeyCommand.inputUpArrow, "\u{1b}[A"),
            (UIKeyCommand.inputDownArrow, "\u{1b}[B"),
            (UIKeyCommand.inputRightArrow, "\u{1b}[C"),
            (UIKeyCommand.inputLeftArrow, "\u{1b}[D"),
            (UIKeyCommand.inputEscape, "\u{1b}"),
        ]
        return keys.map { input, sequence in
            let command = UIKeyCommand(
                action: #selector(didPressKeyCommand),
                input: input,
                propertyList: ["seq": sequence])
            // Let repeated arrow presses through without menu interception.
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    @objc private func didPressKeyCommand(_ sender: UIKeyCommand) {
        if let dict = sender.propertyList as? [String: String], let seq = dict["seq"] {
            onInput?(seq)
        }
    }

    override var intrinsicContentSize: CGSize {
        guard let snapshot else { return .zero }
        return CGSize(
            width: CGFloat(snapshot.cols) * metrics.cellSize.width,
            height: CGFloat(snapshot.rows) * metrics.cellSize.height)
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), let snapshot else { return }
        let cellW = metrics.cellSize.width
        let cellH = metrics.cellSize.height

        ctx.setFillColor(snapshot.background.cgColor())
        ctx.fill(bounds)

        // Pass 1: cell backgrounds. Spacer tails are iterated like any other
        // column and carry their own resolved background, so every cell
        // paints exactly one column.
        for (y, row) in snapshot.cells.enumerated() {
            for (x, cell) in row.enumerated() {
                let colors = resolve(cell, in: snapshot)
                guard let bg = colors.background, bg != snapshot.background else { continue }
                ctx.setFillColor(bg.cgColor())
                ctx.fill(CGRect(
                    x: CGFloat(x) * cellW, y: CGFloat(y) * cellH,
                    width: cellW, height: cellH))
            }
        }

        // Pass 2: cursor, under the text so the glyph stays readable.
        if let cursor = snapshot.cursor {
            drawCursor(cursor, in: ctx, snapshot: snapshot)
        }

        // Pass 3: text and decorations. CoreText draws with a y-up
        // coordinate system, so flip once and position each cell at its
        // shared baseline (font fallback for CJK/emoji keeps the baseline).
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)

        for (y, row) in snapshot.cells.enumerated() {
            let cellTop = CGFloat(y) * cellH
            let baseline = bounds.height - (cellTop + metrics.ascent)
            for (x, cell) in row.enumerated() {
                guard cell.width > 0 else { continue }
                let colors = resolve(cell, in: snapshot)
                var fg = colors.foreground

                // A block cursor repaints its cell; flip the glyph to the
                // background color for contrast.
                if let cursor = snapshot.cursor, cursor.style == .block,
                   cursor.x == x, cursor.y == y {
                    fg = colors.background ?? snapshot.background
                }

                var alpha: CGFloat = 1
                if cell.faint { alpha = 0.6 }

                if !cell.text.isEmpty {
                    let line = makeLine(text: cell.text, cell: cell, color: fg, alpha: alpha)
                    ctx.textPosition = CGPoint(x: CGFloat(x) * cellW, y: baseline)
                    CTLineDraw(line, ctx)
                }

                // CTLineDraw ignores underline/strikethrough attributes;
                // draw them as plain rects (in the flipped coordinates).
                if cell.underline || cell.strikethrough {
                    ctx.setFillColor(fg.cgColor(alpha: alpha))
                    let width = cellW * CGFloat(cell.width)
                    if cell.underline {
                        ctx.fill(CGRect(
                            x: CGFloat(x) * cellW, y: baseline - 2,
                            width: width, height: 1))
                    }
                    if cell.strikethrough {
                        ctx.fill(CGRect(
                            x: CGFloat(x) * cellW, y: baseline + metrics.xHeight / 2,
                            width: width, height: 1))
                    }
                }
            }
        }
        ctx.restoreGState()
    }

    private struct ResolvedColors {
        var foreground: TermColor
        var background: TermColor?
    }

    private func resolve(
        _ cell: TerminalSnapshot.Cell, in snapshot: TerminalSnapshot
    ) -> ResolvedColors {
        let fg = cell.foreground ?? snapshot.foreground
        if cell.inverse {
            return ResolvedColors(
                foreground: cell.background ?? snapshot.background,
                background: fg)
        }
        return ResolvedColors(foreground: fg, background: cell.background)
    }

    private func makeLine(
        text: String, cell: TerminalSnapshot.Cell, color: TermColor, alpha: CGFloat
    ) -> CTLine {
        let font = metrics.font(bold: cell.bold, italic: cell.italic)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String):
                color.cgColor(alpha: alpha),
        ])
        return CTLineCreateWithAttributedString(attributed)
    }

    private func drawCursor(
        _ cursor: TerminalSnapshot.Cursor, in ctx: CGContext, snapshot: TerminalSnapshot
    ) {
        let cellW = metrics.cellSize.width
        let cellH = metrics.cellSize.height
        let color = cursor.color ?? snapshot.foreground
        let frame = CGRect(
            x: CGFloat(cursor.x) * cellW, y: CGFloat(cursor.y) * cellH,
            width: cellW, height: cellH)
        ctx.setFillColor(color.cgColor())
        switch cursor.style {
        case .block:
            ctx.fill(frame)
        case .bar:
            ctx.fill(CGRect(x: frame.minX, y: frame.minY, width: 2, height: cellH))
        case .underline:
            ctx.fill(CGRect(x: frame.minX, y: frame.maxY - 2, width: cellW, height: 2))
        case .blockHollow:
            ctx.setStrokeColor(color.cgColor())
            ctx.stroke(frame.insetBy(dx: 0.5, dy: 0.5), width: 1)
        }
    }
}

/// Menlo-based monospaced font set with the cell metrics derived from it.
/// Wide (CJK) glyphs come from CoreText's automatic cascade and occupy two
/// cells, matching libghostty-vt's wide-cell accounting.
private struct FontMetrics {
    let cellSize: CGSize
    let ascent: CGFloat
    let xHeight: CGFloat

    private let regular: UIFont
    private let bold: UIFont
    private let italic: UIFont
    private let boldItalic: UIFont

    init(size: CGFloat) {
        func menlo(_ name: String) -> UIFont? { UIFont(name: name, size: size) }
        regular = menlo("Menlo-Regular") ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        bold = menlo("Menlo-Bold") ?? .monospacedSystemFont(ofSize: size, weight: .bold)
        italic = menlo("Menlo-Italic") ?? regular
        boldItalic = menlo("Menlo-BoldItalic") ?? bold

        let ctFont = regular as CTFont
        var advance = CGSize.zero
        var glyph = CGGlyph(0)
        var char: UniChar = 0x30 // "0"
        if CTFontGetGlyphsForCharacters(ctFont, &char, &glyph, 1) {
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &glyph, &advance, 1)
        }
        let width = advance.width > 0 ? advance.width : size * 0.6
        cellSize = CGSize(
            width: (width * 2).rounded(.up) / 2,
            height: (regular.lineHeight * 2).rounded(.up) / 2)
        ascent = regular.ascender
        xHeight = regular.xHeight
    }

    func font(bold isBold: Bool, italic isItalic: Bool) -> UIFont {
        switch (isBold, isItalic) {
        case (false, false): regular
        case (true, false): bold
        case (false, true): italic
        case (true, true): boldItalic
        }
    }
}

extension TerminalGridUIView: UIKeyInput {
    var hasText: Bool { true }

    func insertText(_ text: String) {
        // The software keyboard's return key arrives as "\n"; a PTY expects CR.
        onInput?(text.replacingOccurrences(of: "\n", with: "\r"))
    }

    func deleteBackward() {
        onInput?("\u{7f}")
    }
}

extension TermColor {
    func cgColor(alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat(r) / 255,
            green: CGFloat(g) / 255,
            blue: CGFloat(b) / 255,
            alpha: alpha)
    }
}

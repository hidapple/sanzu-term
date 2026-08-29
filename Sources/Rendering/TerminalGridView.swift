import SwiftUI
import UIKit
import CoreText

/// SwiftUI wrapper for the cell grid renderer.
struct TerminalGridView: UIViewRepresentable {
    var snapshot: TerminalSnapshot?
    var fontSize: CGFloat = 14
    /// Called with bytes the user typed; nil disables input handling.
    var onInput: ((String) -> Void)?
    /// Reports how many cells fit whenever the layout size changes:
    /// (cols, rows, cell size in device pixels).
    var onGridSizeChange: ((Int, Int, (width: Int, height: Int)) -> Void)?
    /// Offers a tap (position in device pixels) to the remote as a mouse
    /// click; returns whether the remote consumed it (mouse reporting on).
    var onMouseTap: ((_ pixelX: Float, _ pixelY: Float) -> Bool)?
    /// Fires on every tap, before anything else: in a split tab this is
    /// how the model learns which pane the keyboard moved to.
    var onFocus: (() -> Void)?

    func makeUIView(context: Context) -> TerminalGridUIView {
        TerminalGridUIView()
    }

    func updateUIView(_ view: TerminalGridUIView, context: Context) {
        view.snapshot = snapshot
        view.fontSize = fontSize
        view.onInput = onInput
        view.onGridSizeChange = onGridSizeChange
        view.onMouseTap = onMouseTap
        view.onFocus = onFocus
    }
}

/// CoreText-based cell grid renderer.
///
/// CPU drawing of the full grid is plenty fast at this stage and keeps the
/// coordinate/metrics logic in one obvious place; the plan is to swap this
/// for a Metal renderer behind the same `TerminalSnapshot` boundary once
/// SSH IO makes redraw frequency matter.
final class TerminalGridUIView: UIView {
    // NOTE: deliberately no intrinsicContentSize override — the view must
    // always follow the size SwiftUI proposes, never drive it. Publishing
    // the grid size as intrinsic creates a feedback loop (report rows →
    // snapshot resize → intrinsic change → SwiftUI re-layout → report…)
    // that visibly oscillates when the keyboard changes the layout.
    var snapshot: TerminalSnapshot? {
        didSet {
            setNeedsDisplay()
        }
    }

    var onInput: ((String) -> Void)?
    var onGridSizeChange: ((Int, Int, (width: Int, height: Int)) -> Void)?
    var onMouseTap: ((Float, Float) -> Bool)?
    var onFocus: (() -> Void)?

    /// Changing the size rebuilds the cell metrics and re-reports the
    /// grid, so a mid-session font change reflows the terminal locally
    /// and propagates the new cols x rows to the remote (SIGWINCH) —
    /// the same machinery as a window resize.
    var fontSize: CGFloat = 14 {
        didSet {
            guard fontSize != oldValue else { return }
            metrics = FontMetrics(size: fontSize)
            lastReportedGrid = (0, 0)
            setNeedsLayout()
            setNeedsDisplay()
        }
    }

    private var metrics = FontMetrics(size: 14)
    private var lastReportedGrid: (cols: Int, rows: Int) = (0, 0)

    /// Height of the keyboard (incl. the accessory key bar) currently
    /// covering the bottom of this view, tracked from
    /// keyboardWillChangeFrame. The grid sizes itself to the area above
    /// it. We handle the keyboard HERE instead of relying on SwiftUI's
    /// keyboard avoidance because the automatic avoidance translates the
    /// whole layout upward (tab strip and top terminal rows slide
    /// off-screen) instead of resizing the grid; the terminal page opts
    /// out via .ignoresSafeArea(.keyboard) and this inset does the rest.
    private var keyboardOverlap: CGFloat = 0

    override func layoutSubviews() {
        super.layoutSubviews()
        // Report the cell grid that fits the usable bounds (above the
        // keyboard); the session resizes the terminal and remote PTY to
        // match, and the shell reflows — the view itself never moves.
        // Deduped so repeated layout passes at the same size stay silent.
        let cols = Int(bounds.width / metrics.cellSize.width)
        let rows = Int((bounds.height - keyboardOverlap) / metrics.cellSize.height)
        guard cols >= 2, rows >= 2, (cols, rows) != lastReportedGrid else { return }
        lastReportedGrid = (cols, rows)
        let scale = window?.screen.scale ?? 2
        onGridSizeChange?(cols, rows, (
            width: Int(metrics.cellSize.width * scale),
            height: Int(metrics.cellSize.height * scale)))
    }

    /// Recompute how much of this view the keyboard covers. Uses the
    /// intersection in window coordinates so it is exact wherever the
    /// view sits; a floating/split keyboard (narrower than the view) is
    /// ignored — resizing the grid for a keyboard that covers a corner
    /// would be worse than letting it overlap.
    ///
    /// Applied immediately: debouncing/deferring was tried while chasing
    /// an English-typing lag (suspecting QuickType-bar height flapping)
    /// but Japanese input — whose candidate bar moves the most — was
    /// never slow, disproving the theory, and the machinery changed
    /// nothing on device. The residual sporadic lag tracks the network
    /// path (e.g. Tailscale relay → direct upgrade), not this code.
    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard let window,
              let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey]
                as? CGRect
        else { return }
        let keyboardInWindow = window.convert(endFrame, from: window.screen.coordinateSpace)
        let viewInWindow = convert(bounds, to: window)
        let intersection = viewInWindow.intersection(keyboardInWindow)
        let overlap: CGFloat
        if intersection.isNull || intersection.width < viewInWindow.width * 0.9 {
            overlap = 0
        } else {
            overlap = intersection.height
        }
        guard overlap != keyboardOverlap else { return }
        keyboardOverlap = overlap
        setNeedsLayout()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(didTap(_:))))
        // Track actual keyboard visibility: the dismiss key hides the
        // keyboard without resigning first responder, so responder state
        // alone cannot tell us whether a tap should re-summon it.
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardDidShow),
            name: UIResponder.keyboardDidShowNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardDidHide),
            name: UIResponder.keyboardDidHideNotification, object: nil)
        // Keyboard geometry (show/hide/height change, incl. the accessory
        // bar): the grid resizes itself to the uncovered area — see
        // keyboardWillChangeFrame(_:).
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: Keyboard & IME input state
    //
    // The UITextInput conformance itself lives in
    // Sources/Input/TerminalGridUIView+TextInput.swift; the stored state
    // has to be here because extensions cannot add stored properties.

    /// IME composing (preedit) state. The text is NOT sent to the remote
    /// until committed — it exists only as a local overlay at the cursor.
    struct Preedit {
        var text: String
        /// Caret/selection inside `text`, in UTF-16 units (UIKit native).
        var selectedRange: NSRange
    }

    var preedit: Preedit? {
        didSet {
            setNeedsDisplay()
            keyBar.isComposing = preedit != nil
        }
    }

    var isComposing: Bool { preedit != nil }

    // UITextInput plumbing (stored here, used by the extension).
    weak var textInputDelegate: (any UITextInputDelegate)?
    var markedTextStyleStorage: [NSAttributedString.Key: Any]?
    lazy var tokenizerStorage: any UITextInputTokenizer =
        UITextInputStringTokenizer(textInput: self)

    // UITextInputTraits: kill every "helpful" transformation — a terminal
    // must receive exactly what was typed. keyboardType stays .default so
    // Japanese keyboards remain selectable.
    var keyboardType: UIKeyboardType = .default
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    override var canBecomeFirstResponder: Bool { onInput != nil }

    // MARK: Ctrl handling and the software key bar

    /// Armed by the key bar's Ctrl button: the next typed character is
    /// converted to its control byte (see `insertText`).
    var stickyCtrl = false

    private lazy var keyBar: TerminalKeyBar = {
        let bar = TerminalKeyBar()
        bar.onKey = { [weak self] sequence in self?.onInput?(sequence) }
        bar.onCtrlToggle = { [weak self] armed in self?.stickyCtrl = armed }
        return bar
    }()

    override var inputAccessoryView: UIView? { keyBar }

    /// Consume the sticky Ctrl: convert one character to its control byte.
    /// Returns nil when the character has no control mapping.
    func applyStickyCtrl(to text: String) -> String? {
        stickyCtrl = false
        keyBar.isCtrlArmed = false
        guard let byte = Self.controlByte(for: text) else { return nil }
        return String(UnicodeScalar(byte))
    }

    /// ASCII control byte for a typed character (Ctrl+C → 0x03).
    /// Covers letters, @[\]^_, space (NUL), and ? (DEL).
    static func controlByte(for text: String) -> UInt8? {
        guard text.unicodeScalars.count == 1,
              let scalar = text.unicodeScalars.first, scalar.isASCII
        else { return nil }
        switch scalar.value {
        case 0x3f: return 0x7f              // Ctrl+? = DEL
        case 0x20: return 0x00              // Ctrl+Space = NUL
        case 0x40...0x5f: return UInt8(scalar.value & 0x1f)
        case 0x61...0x7a: return UInt8(scalar.value & 0x1f)
        default: return nil
        }
    }

    /// Hardware keyboard Ctrl combos never reach insertText as control
    /// bytes; intercept the raw key press and translate.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !isComposing else {
            super.pressesBegan(presses, with: event)
            return
        }
        for press in presses {
            guard let key = press.key else { continue }
            let mods = key.modifierFlags
            // Ctrl+Space is iPadOS's input-source switcher (Japanese/
            // English) — let the system have it. Terminals traditionally
            // map it to NUL, but Ctrl+@ produces NUL too and IME switching
            // is this app's whole reason to exist.
            if key.charactersIgnoringModifiers == " " { continue }
            if mods.contains(.control), !mods.contains(.command),
               let byte = Self.controlByte(for: key.charactersIgnoringModifiers) {
                onInput?(String(UnicodeScalar(byte)))
                return // handled: skip super so no duplicate text event
            }
        }
        super.pressesBegan(presses, with: event)
    }

    override func resignFirstResponder() -> Bool {
        // Losing focus cancels composition; committing on blur would send
        // text the user never confirmed.
        preedit = nil
        return super.resignFirstResponder()
    }

    private var keyboardVisible = false

    @objc private func keyboardDidShow() { keyboardVisible = true }
    @objc private func keyboardDidHide() { keyboardVisible = false }

    /// Dev-only (SANZU_DEV_AUTOFOCUS=1): grab first responder as soon as
    /// the view lands in a window, so CLI-driven simulator runs can bring
    /// up the software keyboard without a tap (simctl cannot tap).
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, onInput != nil,
           ProcessInfo.processInfo.environment["SANZU_DEV_AUTOFOCUS"] == "1" {
            DispatchQueue.main.async { self.becomeFirstResponder() }
        }
    }

    @objc private func didTap(_ recognizer: UITapGestureRecognizer) {
        // Focus first: in a split tab the model tracks which pane the
        // keyboard belongs to, and any tap on this grid claims it.
        onFocus?()
        // Offer the tap to the remote first: full-screen apps that enable
        // mouse reporting (htop, herdr tabs, tmux `mouse on`, …) expect
        // taps as clicks. Positions go out in device pixels to match the
        // cell size reported through onGridSizeChange.
        let location = recognizer.location(in: self)
        let scale = window?.screen.scale ?? 2
        let remoteConsumed = onMouseTap?(
            Float(location.x * scale), Float(location.y * scale)) ?? false

        if !isFirstResponder {
            becomeFirstResponder()
        } else if !keyboardVisible, !remoteConsumed {
            // Dismissed via the keyboard's dismiss key: we are still first
            // responder, so a plain becomeFirstResponder() would no-op.
            // Cycle the responder status; the become must wait a runloop
            // turn or it races the in-flight resign. Skipped when the
            // remote consumed the tap — clicking a UI element in a TUI is
            // not a request for the keyboard.
            _ = resignFirstResponder()
            DispatchQueue.main.async { self.becomeFirstResponder() }
        }
        // else: keyboard already up — a tap should not bounce it. Dismissal
        // is the keyboard's dismiss key.
    }

    override var keyCommands: [UIKeyCommand]? {
        // While composing, arrows/escape belong to the IME (candidate
        // navigation, cancel); intercepting them breaks conversion.
        guard !isComposing else { return [] }
        let keys: [(String, String)] = [
            (UIKeyCommand.inputUpArrow, "\u{1b}[A"),
            (UIKeyCommand.inputDownArrow, "\u{1b}[B"),
            (UIKeyCommand.inputRightArrow, "\u{1b}[C"),
            (UIKeyCommand.inputLeftArrow, "\u{1b}[D"),
            (UIKeyCommand.inputEscape, "\u{1b}"),
            // Hardware Tab: claimed here so iPadOS focus navigation
            // doesn't steal it from the shell.
            ("\t", "\t"),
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

    // MARK: Preedit geometry (shared by overlay drawing and caretRect)

    /// Top-left of the preedit overlay = the terminal cursor's cell.
    var preeditOrigin: CGPoint {
        guard let cursor = snapshot?.cursor else { return .zero }
        return CGPoint(
            x: CGFloat(cursor.x) * metrics.cellSize.width,
            y: CGFloat(cursor.y) * metrics.cellSize.height)
    }

    var cellHeight: CGFloat { metrics.cellSize.height }

    /// Typographic width of the preedit text up to a UTF-16 offset,
    /// measured with the same font used to draw it.
    func preeditPrefixWidth(upTo utf16Offset: Int) -> CGFloat {
        guard let preedit, utf16Offset > 0 else { return 0 }
        let text = preedit.text as NSString
        let prefix = text.substring(to: min(utf16Offset, text.length))
        return CTLineGetTypographicBounds(preeditLine(prefix), nil, nil, nil)
    }

    private func preeditLine(_ text: String) -> CTLine {
        // Inverse video: colored with the terminal background because the
        // overlay is drawn on a foreground-colored band.
        let color = (snapshot?.background ?? TermColor(r: 0, g: 0, b: 0)).cgColor()
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String):
                metrics.font(bold: false, italic: false),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
        return CTLineCreateWithAttributedString(attributed)
    }

    /// Draws the composing text as an inverse-video band starting at the
    /// cursor cell, with an underline (the iOS convention for preedit) and
    /// a caret bar at the selection point. Runs after the grid passes so
    /// it overlays whatever is beneath, including the block cursor.
    func drawPreeditOverlay(in ctx: CGContext) {
        guard let preedit, let snapshot else { return }
        let origin = preeditOrigin
        let line = preeditLine(preedit.text)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        guard width > 0 else { return }

        let band = CGRect(x: origin.x, y: origin.y, width: width, height: cellHeight)
        ctx.setFillColor(snapshot.foreground.cgColor())
        ctx.fill(band)

        // Text (flipped coordinates, same convention as the grid pass).
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = CGPoint(
            x: origin.x, y: bounds.height - (origin.y + metrics.ascent))
        CTLineDraw(line, ctx)
        ctx.restoreGState()

        // Preedit underline, distinct from the band edge.
        ctx.setFillColor(snapshot.background.cgColor())
        ctx.fill(CGRect(x: origin.x, y: band.maxY - 2, width: width, height: 1.5))

        // Caret inside the composition.
        let caretX = origin.x + preeditPrefixWidth(
            upTo: preedit.selectedRange.location + preedit.selectedRange.length)
        ctx.fill(CGRect(x: caretX, y: origin.y + 1, width: 2, height: cellHeight - 2))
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
        // Normalized so a cursor on (or on the spacer tail of) a wide
        // character covers both of its cells — a one-cell cursor would
        // visually chop 全角 glyphs in half.
        let cursorSpan = cursorCellSpan(in: snapshot)
        if let cursor = snapshot.cursor, let cursorSpan {
            drawCursor(cursor, span: cursorSpan, in: ctx, snapshot: snapshot)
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
                   let span = cursorSpan, span.x == x, cursor.y == y {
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

        // Pass 4: IME preedit overlay, on top of everything.
        drawPreeditOverlay(in: ctx)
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

    /// The cell span the cursor visually occupies: the base cell x and the
    /// number of cells (2 for wide characters). A cursor reported on a
    /// spacer tail is normalized back to the wide character's base cell.
    private func cursorCellSpan(
        in snapshot: TerminalSnapshot
    ) -> (x: Int, cells: Int)? {
        guard let cursor = snapshot.cursor else { return nil }
        guard cursor.y >= 0, cursor.y < snapshot.cells.count else {
            return (cursor.x, 1)
        }
        let row = snapshot.cells[cursor.y]
        var x = cursor.x
        guard x >= 0, x < row.count else { return (cursor.x, 1) }
        if row[x].width == 0, x > 0 {
            x -= 1
        }
        return (x, row[x].width == 2 ? 2 : 1)
    }

    private func drawCursor(
        _ cursor: TerminalSnapshot.Cursor,
        span: (x: Int, cells: Int),
        in ctx: CGContext,
        snapshot: TerminalSnapshot
    ) {
        let cellW = metrics.cellSize.width
        let cellH = metrics.cellSize.height
        let color = cursor.color ?? snapshot.foreground
        let frame = CGRect(
            x: CGFloat(span.x) * cellW, y: CGFloat(cursor.y) * cellH,
            width: cellW * CGFloat(span.cells), height: cellH)
        ctx.setFillColor(color.cgColor())
        switch cursor.style {
        case .block:
            ctx.fill(frame)
        case .bar:
            ctx.fill(CGRect(x: frame.minX, y: frame.minY, width: 2, height: cellH))
        case .underline:
            ctx.fill(CGRect(x: frame.minX, y: frame.maxY - 2, width: frame.width, height: 2))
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

extension TermColor {
    func cgColor(alpha: CGFloat = 1) -> CGColor {
        CGColor(
            srgbRed: CGFloat(r) / 255,
            green: CGFloat(g) / 255,
            blue: CGFloat(b) / 255,
            alpha: alpha)
    }
}

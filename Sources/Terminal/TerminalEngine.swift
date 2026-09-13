import Foundation
import GhosttyVt

/// Owns a libghostty-vt terminal instance plus the render state used to read
/// it, and converts the visible screen into `TerminalSnapshot` values.
///
/// Not thread-safe: all calls must come from a single thread (currently the
/// main thread). When the SSH layer lands, IO will feed bytes through a lock
/// and we can switch to the two-phase begin/end update API.
final class TerminalEngine {
    private let terminal: GhosttyTerminal
    private let renderState: GhosttyRenderState
    private var rowIterator: GhosttyRenderStateRowIterator
    private var rowCells: GhosttyRenderStateRowCells
    private let mouseEncoder: GhosttyMouseEncoder
    private let mouseEvent: GhosttyMouseEvent

    /// Bytes the terminal wants sent back to the process (query responses
    /// like DA1/DSR). Fires synchronously during `feed`; forward to the pty
    /// (SSH channel) or shells hang waiting for answers.
    var onResponse: (([UInt8]) -> Void)?

    /// BEL (0x07) received — parsed properly by libghostty, so a BEL that
    /// merely terminates an OSC sequence does not fire this. Agents like
    /// Claude Code ring the bell when they finish or need input, which is
    /// what makes it a usable attention signal. Fires synchronously
    /// during `feed`.
    var onBell: (() -> Void)?

    /// Terminal title changed via OSC 0/2. Shells set this to user@host,
    /// and agents keep it updated with what they are working on, so it
    /// doubles as a live status line. Fires synchronously during `feed`.
    var onTitleChanged: ((String) -> Void)?

    /// Desktop notification via OSC 9 / OSC 777, delivered as a single
    /// message string (body, falling back to title). Agents can be
    /// configured to send these with a human-readable reason ("needs your
    /// permission…"), which beats a bare bell as an attention signal.
    /// Fires synchronously during `feed`.
    var onDesktopNotification: ((String) -> Void)?

    init?(cols: UInt16, rows: UInt16) {
        var terminal: GhosttyTerminal? = nil
        guard ghostty_terminal_new(nil, &terminal, cols, rows) == GHOSTTY_SUCCESS,
              let terminal else { return nil }

        var state: GhosttyRenderState? = nil
        guard ghostty_render_state_new(nil, &state) == GHOSTTY_SUCCESS, let state else {
            ghostty_terminal_free(terminal)
            return nil
        }

        var iterator: GhosttyRenderStateRowIterator? = nil
        var cells: GhosttyRenderStateRowCells? = nil
        guard ghostty_render_state_row_iterator_new(nil, &iterator) == GHOSTTY_SUCCESS,
              let iterator,
              ghostty_render_state_row_cells_new(nil, &cells) == GHOSTTY_SUCCESS,
              let cells
        else {
            ghostty_render_state_row_iterator_free(iterator)
            ghostty_render_state_free(state)
            ghostty_terminal_free(terminal)
            return nil
        }

        var encoder: GhosttyMouseEncoder? = nil
        var event: GhosttyMouseEvent? = nil
        guard ghostty_mouse_encoder_new(nil, &encoder) == GHOSTTY_SUCCESS, let encoder,
              ghostty_mouse_event_new(nil, &event) == GHOSTTY_SUCCESS, let event
        else {
            ghostty_mouse_encoder_free(encoder)
            ghostty_render_state_row_cells_free(cells)
            ghostty_render_state_row_iterator_free(iterator)
            ghostty_render_state_free(state)
            ghostty_terminal_free(terminal)
            return nil
        }

        self.terminal = terminal
        self.renderState = state
        self.rowIterator = iterator
        self.rowCells = cells
        self.mouseEncoder = encoder
        self.mouseEvent = event

        ghostty_terminal_set(
            terminal, GHOSTTY_TERMINAL_OPT_USERDATA,
            Unmanaged.passUnretained(self).toOpaque())
        let writePty: GhosttyTerminalWritePtyFn = { _, userdata, data, len in
            guard let userdata, let data, len > 0 else { return }
            let engine = Unmanaged<TerminalEngine>.fromOpaque(userdata).takeUnretainedValue()
            engine.onResponse?(Array(UnsafeBufferPointer(start: data, count: len)))
        }
        ghostty_terminal_set(
            terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY,
            unsafeBitCast(writePty, to: UnsafeRawPointer.self))

        let bell: GhosttyTerminalBellFn = { _, userdata in
            guard let userdata else { return }
            let engine = Unmanaged<TerminalEngine>.fromOpaque(userdata).takeUnretainedValue()
            engine.onBell?()
        }
        ghostty_terminal_set(
            terminal, GHOSTTY_TERMINAL_OPT_BELL,
            unsafeBitCast(bell, to: UnsafeRawPointer.self))

        let titleChanged: GhosttyTerminalTitleChangedFn = { _, userdata in
            guard let userdata else { return }
            let engine = Unmanaged<TerminalEngine>.fromOpaque(userdata).takeUnretainedValue()
            // Borrowed string, valid until the next vt_write — copy now.
            var title = GhosttyString()
            guard ghostty_terminal_get(
                engine.terminal, GHOSTTY_TERMINAL_DATA_TITLE, &title
            ) == GHOSTTY_SUCCESS, title.len > 0, let ptr = title.ptr else { return }
            engine.onTitleChanged?(String(
                decoding: UnsafeBufferPointer(start: ptr, count: title.len),
                as: UTF8.self))
        }
        ghostty_terminal_set(
            terminal, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED,
            unsafeBitCast(titleChanged, to: UnsafeRawPointer.self))

        let notification: GhosttyTerminalDesktopNotificationFn = { _, userdata, notification in
            guard let userdata, let notification else { return }
            let engine = Unmanaged<TerminalEngine>.fromOpaque(userdata).takeUnretainedValue()
            // Borrowed strings — copy before returning.
            func copy(_ s: GhosttyString) -> String {
                guard s.len > 0, let ptr = s.ptr else { return "" }
                return String(
                    decoding: UnsafeBufferPointer(start: ptr, count: s.len), as: UTF8.self)
            }
            let body = copy(notification.pointee.body)
            let message = body.isEmpty ? copy(notification.pointee.title) : body
            guard !message.isEmpty else { return }
            engine.onDesktopNotification?(message)
        }
        ghostty_terminal_set(
            terminal, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION,
            unsafeBitCast(notification, to: UnsafeRawPointer.self))
    }

    deinit {
        ghostty_mouse_event_free(mouseEvent)
        ghostty_mouse_encoder_free(mouseEncoder)
        ghostty_render_state_row_cells_free(rowCells)
        ghostty_render_state_row_iterator_free(rowIterator)
        ghostty_render_state_free(renderState)
        ghostty_terminal_free(terminal)
    }

    /// Whether the alternate screen is active — the mode full-screen
    /// programs (tmux, herdr, vim, …) switch to. Used as the "is this tab
    /// showing a plain shell prompt?" signal when deciding whether typing
    /// an attach command into the session is safe, and to route scroll
    /// gestures (the alternate screen has no scrollback).
    var isAlternateScreenActive: Bool {
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        guard ghostty_terminal_get(
            terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen
        ) == GHOSTTY_SUCCESS else { return false }
        return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    /// DECCKM (cursor keys application mode): decides whether synthesized
    /// arrow keys are ESC O A (application) or ESC [ A (normal).
    /// `ghostty_mode_new(1, false)` = the GHOSTTY_MODE_DECCKM macro,
    /// which being function-like does not import into Swift.
    var isCursorKeysApplicationMode: Bool {
        var enabled = false
        guard ghostty_terminal_mode_get(
            terminal, ghostty_mode_new(1, false), &enabled
        ) == GHOSTTY_SUCCESS else { return false }
        return enabled
    }

    /// Bracketed paste (mode 2004): the application wants pasted text
    /// delimited by ESC[200~ … ESC[201~ so it can tell a paste from
    /// typing (no auto-indent in editors, no line-by-line execution in
    /// shells that support it). Interactive fish/zsh/bash 5.1+ and vim
    /// all turn it on.
    var isBracketedPasteMode: Bool {
        var enabled = false
        guard ghostty_terminal_mode_get(
            terminal, ghostty_mode_new(2004, false), &enabled
        ) == GHOSTTY_SUCCESS else { return false }
        return enabled
    }

    // MARK: Viewport scrolling (scrollback)

    /// Whether the viewport is pinned to the live bottom (active area).
    /// True also when there is no scrollback at all.
    var isViewportAtBottom: Bool {
        var bar = GhosttyTerminalScrollbar()
        guard ghostty_terminal_get(
            terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar
        ) == GHOSTTY_SUCCESS else { return true }
        return bar.offset + bar.len >= bar.total
    }

    /// Scroll the viewport by rows (negative = up, toward older output).
    /// No-op on the alternate screen (libghostty clamps to the active
    /// area). Scrolling marks the moved rows dirty, so the incremental
    /// row cache stays correct (verified against the C library).
    func scrollViewport(byRows delta: Int) {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_SCROLL_VIEWPORT_DELTA
        behavior.value.delta = delta
        ghostty_terminal_scroll_viewport(terminal, behavior)
    }

    /// Scroll the viewport to an absolute row offset from the top of the
    /// scrollable area — the same row space as the snapshot's
    /// `scrollOffset`, so the view's scroll position round-trips cleanly.
    func scrollViewport(toRow row: Int) {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_SCROLL_VIEWPORT_ROW
        behavior.value.row = max(0, row)
        ghostty_terminal_scroll_viewport(terminal, behavior)
    }

    /// Any of the xterm mouse tracking modes (9/1000/1002/1003) on —
    /// scroll gestures should become wheel events, not local scrolling.
    var isMouseTrackingActive: Bool {
        for mode: UInt16 in [9, 1000, 1002, 1003] {
            var enabled = false
            if ghostty_terminal_mode_get(
                terminal, ghostty_mode_new(mode, false), &enabled
            ) == GHOSTTY_SUCCESS, enabled {
                return true
            }
        }
        return false
    }

    /// Snap the viewport back to the live output.
    func scrollViewportToBottom() {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_SCROLL_VIEWPORT_BOTTOM
        ghostty_terminal_scroll_viewport(terminal, behavior)
    }

    /// Resize the terminal grid. The primary screen reflows; libghostty
    /// also emits size reports to the shell where protocol requires.
    func resize(cols: UInt16, rows: UInt16, cellWidthPx: UInt32, cellHeightPx: UInt32) {
        ghostty_terminal_resize(terminal, cols, rows, cellWidthPx, cellHeightPx)
        // Keep the mouse encoder's pixel→cell geometry in lockstep; it has
        // no view into the terminal's size.
        var size = GhosttyMouseEncoderSize()
        size.size = MemoryLayout<GhosttyMouseEncoderSize>.size
        size.screen_width = UInt32(cols) * cellWidthPx
        size.screen_height = UInt32(rows) * cellHeightPx
        size.cell_width = cellWidthPx
        size.cell_height = cellHeightPx
        ghostty_mouse_encoder_setopt(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size)
        mouseGeometryValid = true
    }

    /// Set once `resize` has given the mouse encoder real cell metrics;
    /// encoding against the zeroed default would divide by a 0-px cell.
    private var mouseGeometryValid = false

    /// Encode a tap as a left-button press+release at a surface position
    /// (device pixels, same scale as the cell size passed to `resize`).
    ///
    /// Returns nil when the remote app has not enabled mouse reporting —
    /// the encoder is synced from the terminal's live DECSET state on
    /// every call, and with tracking off it encodes to zero bytes. The
    /// caller uses nil to fall back to local tap behavior.
    func encodeMouseClick(pixelX: Float, pixelY: Float) -> [UInt8]? {
        guard mouseGeometryValid else { return nil }
        ghostty_mouse_encoder_setopt_from_terminal(mouseEncoder, terminal)
        ghostty_mouse_event_set_button(mouseEvent, GHOSTTY_MOUSE_BUTTON_LEFT)
        ghostty_mouse_event_set_position(
            mouseEvent, GhosttyMousePosition(x: pixelX, y: pixelY))

        var bytes: [UInt8] = []
        for (action, pressed) in [
            (GHOSTTY_MOUSE_ACTION_PRESS, false),
            (GHOSTTY_MOUSE_ACTION_RELEASE, true),
        ] {
            // The encoder wants the button state as it was BEFORE each
            // event: nothing held at press time, the button held at
            // release time. (X10 mode reports no release; that encodes to
            // zero bytes and the press alone is the whole click.)
            var anyPressed = pressed
            ghostty_mouse_encoder_setopt(
                mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &anyPressed)
            ghostty_mouse_event_set_action(mouseEvent, action)
            var buf = [CChar](repeating: 0, count: 64)
            var len = 0
            guard ghostty_mouse_encoder_encode(
                mouseEncoder, mouseEvent, &buf, buf.count, &len
            ) == GHOSTTY_SUCCESS else { continue }
            bytes.append(contentsOf: buf[0..<len].map { UInt8(bitPattern: $0) })
        }
        return bytes.isEmpty ? nil : bytes
    }

    /// Encode a scroll gesture as mouse wheel events (button 4 = wheel
    /// up / 5 = wheel down, press-only per xterm convention), one per
    /// row. Same nil contract as `encodeMouseClick`: nil when the remote
    /// has not enabled mouse reporting.
    func encodeMouseWheel(rows: Int, pixelX: Float, pixelY: Float) -> [UInt8]? {
        guard mouseGeometryValid, rows != 0 else { return nil }
        ghostty_mouse_encoder_setopt_from_terminal(mouseEncoder, terminal)
        var anyPressed = false
        ghostty_mouse_encoder_setopt(
            mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &anyPressed)
        ghostty_mouse_event_set_button(
            mouseEvent, rows > 0 ? GHOSTTY_MOUSE_BUTTON_FOUR : GHOSTTY_MOUSE_BUTTON_FIVE)
        ghostty_mouse_event_set_action(mouseEvent, GHOSTTY_MOUSE_ACTION_PRESS)
        ghostty_mouse_event_set_position(
            mouseEvent, GhosttyMousePosition(x: pixelX, y: pixelY))

        var bytes: [UInt8] = []
        // One wheel click per row, capped so a huge fling cannot flood
        // the channel.
        for _ in 0..<min(abs(rows), 30) {
            var buf = [CChar](repeating: 0, count: 64)
            var len = 0
            guard ghostty_mouse_encoder_encode(
                mouseEncoder, mouseEvent, &buf, buf.count, &len
            ) == GHOSTTY_SUCCESS else { continue }
            bytes.append(contentsOf: buf[0..<len].map { UInt8(bitPattern: $0) })
        }
        return bytes.isEmpty ? nil : bytes
    }

    /// Feed raw VT bytes (e.g. SSH output) into the terminal.
    func feed(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { buf in
            ghostty_terminal_vt_write(terminal, buf.baseAddress, buf.count)
        }
    }

    func feed(_ text: String) {
        feed(Array(text.utf8))
    }

    /// Rows from the previous snapshot, reused for rows whose dirty flag
    /// is clear. Rebuilding the full grid on every output chunk made a
    /// single echoed keystroke cost ~7ms (simulator measurement, worse on
    /// device) — with the cache, a keystroke rebuilds only the row(s) it
    /// touched. Value-type rows make the reuse safe (no shared mutation).
    private var cachedRows: [[TerminalSnapshot.Cell]] = []
    private var cachedCols = 0

    /// Read the current screen into a snapshot and mark the render state clean.
    ///
    /// Incremental: clean rows are served from `cachedRows`; only dirty
    /// rows are read back from the C API (and then marked clean).
    func snapshot() -> TerminalSnapshot? {
        guard ghostty_render_state_update(renderState, terminal) == GHOSTTY_SUCCESS
        else { return nil }

        var cols: UInt16 = 0
        var rows: UInt16 = 0
        ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_COLS, &cols)
        ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROWS, &rows)

        var colors = GhosttyRenderStateColors()
        colors.size = MemoryLayout<GhosttyRenderStateColors>.size
        ghostty_render_state_colors_get(renderState, &colors)

        var snapshot = TerminalSnapshot(
            cols: Int(cols),
            rows: Int(rows),
            background: TermColor(colors.background),
            foreground: TermColor(colors.foreground),
            cells: [],
            cursor: readCursor(explicitColor: colors.cursor_has_value ? TermColor(colors.cursor) : nil)
        )

        guard ghostty_render_state_get(
            renderState, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rowIterator
        ) == GHOSTTY_SUCCESS else { return nil }

        // Reuse is only sound while the grid shape is unchanged; any
        // resize rebuilds everything (reflow moves content between rows).
        let reusable = cachedCols == Int(cols) && cachedRows.count == Int(rows)

        var grid: [[TerminalSnapshot.Cell]] = []
        grid.reserveCapacity(Int(rows))
        var utf8Scratch = [UInt8](repeating: 0, count: 128)
        var rowIndex = 0

        while ghostty_render_state_row_iterator_next(rowIterator) {
            var dirty = true
            ghostty_render_state_row_get(
                rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY, &dirty)
            if !dirty, reusable, rowIndex < cachedRows.count {
                grid.append(cachedRows[rowIndex])
                rowIndex += 1
                continue
            }
            snapshot.dirtyRows.insert(rowIndex)
            rowIndex += 1

            guard ghostty_render_state_row_get(
                rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &rowCells
            ) == GHOSTTY_SUCCESS else { continue }

            var row: [TerminalSnapshot.Cell] = []
            row.reserveCapacity(Int(cols))
            while ghostty_render_state_row_cells_next(rowCells) {
                row.append(readCell(scratch: &utf8Scratch))
            }
            grid.append(row)

            // Rebuilding the row means it is now clean.
            var clean = false
            ghostty_render_state_row_set(
                rowIterator, GHOSTTY_RENDER_STATE_ROW_OPTION_DIRTY, &clean)
        }
        snapshot.cells = grid
        cachedRows = grid
        cachedCols = Int(cols)

        var bar = GhosttyTerminalScrollbar()
        if ghostty_terminal_get(
            terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar
        ) == GHOSTTY_SUCCESS {
            snapshot.scrollTotal = Int(bar.total)
            snapshot.scrollOffset = Int(bar.offset)
        }
        snapshot.wantsRemoteScroll = isAlternateScreenActive || isMouseTrackingActive

        var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        ghostty_render_state_set(renderState, GHOSTTY_RENDER_STATE_OPTION_DIRTY, &dirty)

        return snapshot
    }

    private func readCell(scratch: inout [UInt8]) -> TerminalSnapshot.Cell {
        var cell = TerminalSnapshot.Cell()

        var raw: GhosttyCell = 0
        if ghostty_render_state_row_cells_get(
            rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw
        ) == GHOSTTY_SUCCESS {
            var wide = GHOSTTY_CELL_WIDE_NARROW
            ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
            switch wide {
            case GHOSTTY_CELL_WIDE_WIDE: cell.width = 2
            case GHOSTTY_CELL_WIDE_SPACER_TAIL, GHOSTTY_CELL_WIDE_SPACER_HEAD: cell.width = 0
            default: cell.width = 1
            }
        }

        if cell.width > 0 {
            cell.text = scratch.withUnsafeMutableBufferPointer { buf in
                var out = GhosttyBuffer(ptr: buf.baseAddress, cap: buf.count, len: 0)
                guard ghostty_render_state_row_cells_get(
                    rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &out
                ) == GHOSTTY_SUCCESS, out.len > 0 else { return "" }
                return String(decoding: buf[0..<out.len], as: UTF8.self)
            }
        }

        // FG/BG return GHOSTTY_INVALID_VALUE when the cell has no explicit
        // color; nil in the snapshot means "use default".
        var rgb = GhosttyColorRgb()
        if ghostty_render_state_row_cells_get(
            rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &rgb
        ) == GHOSTTY_SUCCESS {
            cell.foreground = TermColor(rgb)
        }
        if ghostty_render_state_row_cells_get(
            rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &rgb
        ) == GHOSTTY_SUCCESS {
            cell.background = TermColor(rgb)
        }

        var hasStyling = false
        ghostty_render_state_row_cells_get(
            rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &hasStyling)
        if hasStyling {
            var style = GhosttyStyle()
            style.size = MemoryLayout<GhosttyStyle>.size
            if ghostty_render_state_row_cells_get(
                rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style
            ) == GHOSTTY_SUCCESS {
                cell.bold = style.bold
                cell.italic = style.italic
                cell.faint = style.faint
                cell.inverse = style.inverse
                cell.underline = style.underline != 0
                cell.strikethrough = style.strikethrough
            }
        }

        return cell
    }

    private func readCursor(explicitColor: TermColor?) -> TerminalSnapshot.Cursor? {
        var visible = false
        ghostty_render_state_get(
            renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE, &visible)
        var inViewport = false
        ghostty_render_state_get(
            renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE, &inViewport)
        guard visible, inViewport else { return nil }

        var x: UInt16 = 0
        var y: UInt16 = 0
        ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X, &x)
        ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y, &y)

        var rawStyle = GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_BLOCK
        ghostty_render_state_get(
            renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISUAL_STYLE, &rawStyle)
        let style: TerminalSnapshot.CursorStyle
        switch rawStyle {
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_BAR: style = .bar
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_UNDERLINE: style = .underline
        case GHOSTTY_RENDER_STATE_CURSOR_VISUAL_STYLE_BLOCK_HOLLOW: style = .blockHollow
        default: style = .block
        }

        return TerminalSnapshot.Cursor(x: Int(x), y: Int(y), style: style, color: explicitColor)
    }
}

private extension TermColor {
    init(_ rgb: GhosttyColorRgb) {
        self.init(r: rgb.r, g: rgb.g, b: rgb.b)
    }
}

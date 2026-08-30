import Foundation

/// RGB color from the terminal (0-255 per channel).
struct TermColor: Equatable, Hashable {
    var r: UInt8
    var g: UInt8
    var b: UInt8
}

/// Immutable value snapshot of the visible terminal screen, produced by
/// `TerminalEngine` from libghostty-vt's render state. Renderers read only
/// this type and never touch the C API, so the drawing backend can be
/// swapped (CoreText now, Metal later) without touching the engine.
struct TerminalSnapshot {
    struct Cell {
        /// UTF-8 grapheme cluster for this cell. Empty when blank.
        var text: String = ""
        /// Columns this cell occupies: 1 narrow, 2 wide, 0 spacer tail
        /// (spacer tails still carry a background but draw no text).
        var width: Int = 1
        /// nil means "use the snapshot default".
        var foreground: TermColor?
        var background: TermColor?
        var bold = false
        var italic = false
        var faint = false
        var inverse = false
        var underline = false
        var strikethrough = false
    }

    enum CursorStyle {
        case block
        case bar
        case underline
        case blockHollow
    }

    struct Cursor {
        var x: Int
        var y: Int
        var style: CursorStyle
        /// nil means no explicit cursor color; renderer picks a default.
        var color: TermColor?
    }

    var cols: Int
    var rows: Int
    var background: TermColor
    var foreground: TermColor
    /// `cells[row][col]`, always `rows` x `cols`.
    var cells: [[Cell]]
    /// nil when the cursor is hidden or scrolled out of the viewport.
    var cursor: Cursor?
    /// Rows rebuilt since the previous snapshot (the rest were served
    /// from the engine's row cache unchanged). The renderer uses this to
    /// invalidate only the changed rows; a reshaped grid reports all
    /// rows.
    var dirtyRows = IndexSet()

    // MARK: Scroll state (drives the view's scroll physics)

    /// Total rows in the scrollable area (scrollback + active screen).
    var scrollTotal = 0
    /// Viewport's row offset from the top of the scrollable area;
    /// `scrollTotal - rows` when pinned to the live bottom.
    var scrollOffset = 0
    /// True when scroll gestures belong to the remote (mouse tracking
    /// enabled, or the alternate screen where wheel = arrow keys) rather
    /// than the local scrollback viewport.
    var wantsRemoteScroll = false
}

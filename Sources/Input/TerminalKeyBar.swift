import UIKit

/// Accessory bar above the software keyboard providing the terminal keys
/// iOS keyboards lack: Esc, Tab, a sticky Ctrl, arrows — and a paste key.
/// After those come the user's own keys (`CustomKey`): one tap types a
/// whole command. The strip ends with a + key that opens the editor,
/// and a long press on a custom key offers Edit / Delete, so keys are
/// managed right where they are used (the home screen's Custom Keys
/// category is the same list with reordering).
///
/// Layout (2026-09-23/24): the built-in keys are a fixed-width group at
/// the leading edge so Ctrl and the arrows never move; after a hairline
/// separator, a horizontally scrolling strip holds the custom keys
/// (each sized to its caption, so any number fits) and the + key. The
/// layout is the same with zero keys — the strip then shows just + —
/// so the bar never changes shape, and its height never changes, so
/// the keyboard geometry the grid tracks is unaffected.
///
/// Ctrl is sticky: tap it, then the next typed character is converted to
/// its control byte (Ctrl+C = 0x03) by the grid view. The button stays
/// highlighted while armed.
///
/// Paste is a system `UIPasteControl` (2026-09-13): the one kind of
/// button iOS lets read the pasteboard without the "Allow Paste?"
/// banner. It hands the clipboard to its `target` (the grid view) via
/// `paste(itemProviders:)` and greys itself out while the pasteboard
/// holds no text.
final class TerminalKeyBar: UIInputView {
    /// Emits ready-to-send byte sequences (Esc, Tab, arrows, custom keys).
    var onKey: ((String) -> Void)?
    /// Toggles the grid view's sticky-Ctrl state.
    var onCtrlToggle: ((Bool) -> Void)?
    /// The + key and the long-press menu: the bar only reports intent;
    /// SwiftUI (PaneView) presents the editor or updates the store.
    var onCustomKeyAction: ((CustomKeyAction) -> Void)?

    private static let spacing: CGFloat = 8
    /// Fits "ctrl" at the caption font with the key's 8pt side insets.
    private static let keyWidth: CGFloat = 56
    /// Width of the built-in group (8 keys plus 7 gaps). Yields in a
    /// window too narrow for it so the strip collapses instead of
    /// overflowing.
    private static let builtInGroupWidth: CGFloat = 8 * keyWidth + 7 * spacing

    private let ctrlButton = UIButton(type: .system)
    private let pasteControl: UIPasteControl
    private let addButton = UIButton(type: .system)
    private let builtInStack = UIStackView()
    private let separator = UIView()
    private let customScroll = UIScrollView()
    private let customStack = UIStackView()
    private var builtInButtons: [UIButton] = []
    private var customButtons: [UIButton] = []

    /// Every key that composing disables (+ stays usable: it sends
    /// nothing).
    private var allButtons: [UIButton] { builtInButtons + customButtons }

    var isCtrlArmed: Bool = false {
        didSet { ctrlButton.isSelected = isCtrlArmed }
    }

    /// While the IME is composing, none of these keys can do their job:
    /// arrows/esc belong to the IME (which we cannot feed), and sending
    /// sequences to the remote mid-composition is meaningless. Disable
    /// the whole bar so the state is visible.
    var isComposing: Bool = false {
        didSet {
            guard isComposing != oldValue else { return }
            if isComposing { isCtrlArmed = false }
            for button in allButtons {
                button.isEnabled = !isComposing
            }
            // The paste control manages its own isEnabled (pasteboard
            // contents), so composing is expressed without touching it.
            pasteControl.isUserInteractionEnabled = !isComposing
            pasteControl.alpha = isComposing ? 0.4 : 1
        }
    }

    /// User-defined keys in bar order. Assigning rebuilds the strip.
    /// Pushed from SwiftUI (PaneView → TerminalGridView) whenever the
    /// store changes, so a key saved in the editor shows up on the bar
    /// behind it at once.
    var customKeys: [CustomKey] = [] {
        didSet {
            guard customKeys != oldValue else { return }
            rebuildCustomKeys()
        }
    }

    /// `pasteTarget` receives the pasteboard contents through
    /// `paste(itemProviders:)` — the grid view.
    init(pasteTarget: any UIPasteConfigurationSupporting) {
        let pasteConfiguration = UIPasteControl.Configuration()
        // Icon only: the control's label uses the system font and would
        // not match the monospaced key captions anyway.
        pasteConfiguration.displayMode = .iconOnly
        pasteConfiguration.cornerStyle = .medium
        pasteConfiguration.baseBackgroundColor = .secondarySystemFill
        pasteConfiguration.baseForegroundColor = .label
        pasteControl = UIPasteControl(configuration: pasteConfiguration)

        super.init(
            frame: CGRect(x: 0, y: 0, width: 0, height: 48),
            inputViewStyle: .keyboard)

        pasteControl.target = pasteTarget

        let keys: [(String, String)] = [
            ("esc", "\u{1b}"),
            ("tab", "\t"),
            ("↑", "\u{1b}[A"),
            ("↓", "\u{1b}[B"),
            ("←", "\u{1b}[D"),
            ("→", "\u{1b}[C"),
        ]
        var buttons: [UIButton] = []

        ctrlButton.configuration = Self.keyConfiguration(title: "ctrl")
        ctrlButton.configurationUpdateHandler = { button in
            button.configuration?.background.backgroundColor =
                button.isSelected ? .systemBlue : .secondarySystemFill
        }
        ctrlButton.addAction(
            UIAction { [weak self] _ in
                guard let self else { return }
                self.isCtrlArmed.toggle()
                self.onCtrlToggle?(self.isCtrlArmed)
            }, for: .touchUpInside)
        buttons.append(ctrlButton)

        for (title, sequence) in keys {
            let button = UIButton(type: .system)
            button.configuration = Self.keyConfiguration(title: title)
            button.addAction(
                UIAction { [weak self] _ in self?.onKey?(sequence) },
                for: .touchUpInside)
            buttons.append(button)
        }
        builtInButtons = buttons

        for view in buttons + [pasteControl] {
            builtInStack.addArrangedSubview(view)
        }
        builtInStack.axis = .horizontal
        builtInStack.spacing = Self.spacing
        builtInStack.distribution = .fillEqually
        builtInStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(builtInStack)

        separator.backgroundColor = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)

        // The + key: a text caption in the same monospaced font as the
        // arrows, so it is optically their size. An SF Symbol "plus"
        // sits on the cap height even at 15pt and reads a size larger
        // than the arrow glyphs beside it (checked in screenshots).
        addButton.configuration = Self.keyConfiguration(title: "+")
        addButton.accessibilityLabel = String(localized: "Add Key")
        addButton.addAction(
            UIAction { [weak self] _ in self?.onCustomKeyAction?(.add) },
            for: .touchUpInside)
        addButton.widthAnchor.constraint(equalToConstant: Self.keyWidth).isActive = true
        customStack.addArrangedSubview(addButton)

        customStack.axis = .horizontal
        customStack.spacing = Self.spacing
        customStack.translatesAutoresizingMaskIntoConstraints = false
        customScroll.showsHorizontalScrollIndicator = false
        // Highlight on touch-down like the built-ins; a drag still
        // cancels the touch and scrolls.
        customScroll.delaysContentTouches = false
        customScroll.translatesAutoresizingMaskIntoConstraints = false
        customScroll.addSubview(customStack)
        addSubview(customScroll)

        let safe = safeAreaLayoutGuide
        let builtInWidth = builtInStack.widthAnchor.constraint(
            equalToConstant: Self.builtInGroupWidth)
        builtInWidth.priority = .defaultHigh

        NSLayoutConstraint.activate([
            builtInStack.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: Self.spacing),
            builtInStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            builtInStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            builtInWidth,
            separator.leadingAnchor.constraint(equalTo: builtInStack.trailingAnchor, constant: Self.spacing),
            separator.widthAnchor.constraint(equalToConstant: 1),
            separator.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            customScroll.leadingAnchor.constraint(equalTo: separator.trailingAnchor, constant: Self.spacing),
            customScroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -Self.spacing),
            customScroll.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            customScroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            // The required floor the built-in width yields to.
            customScroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 0),
            customStack.leadingAnchor.constraint(equalTo: customScroll.contentLayoutGuide.leadingAnchor),
            customStack.trailingAnchor.constraint(equalTo: customScroll.contentLayoutGuide.trailingAnchor),
            customStack.topAnchor.constraint(equalTo: customScroll.contentLayoutGuide.topAnchor),
            customStack.bottomAnchor.constraint(equalTo: customScroll.contentLayoutGuide.bottomAnchor),
            customStack.heightAnchor.constraint(equalTo: customScroll.frameLayoutGuide.heightAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Replace the custom keys, keeping + as the strip's last key.
    private func rebuildCustomKeys() {
        for button in customButtons {
            customStack.removeArrangedSubview(button)
            button.removeFromSuperview()
        }
        customButtons = customKeys.enumerated().map { index, key in
            let button = UIButton(type: .system)
            // A long caption truncates (keyConfiguration) rather than
            // turning one key into a banner; the minimum keeps one-letter
            // captions key-shaped.
            button.configuration = Self.keyConfiguration(title: key.caption)
            button.isEnabled = !isComposing
            button.addAction(
                UIAction { [weak self] _ in self?.onKey?(key.sequence) },
                for: .touchUpInside)
            // Long press (menu without showsMenuAsPrimaryAction) — a tap
            // still types the command.
            button.menu = UIMenu(children: [
                UIAction(
                    title: String(localized: "Edit Key"),
                    image: UIImage(systemName: "pencil")
                ) { [weak self] _ in self?.onCustomKeyAction?(.edit(key)) },
                UIAction(
                    title: String(localized: "Delete"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { [weak self] _ in self?.onCustomKeyAction?(.delete(key)) },
            ])
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.keyWidth),
                button.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
            ])
            customStack.insertArrangedSubview(button, at: index)
            return button
        }
    }

    private static func keyConfiguration(title: String?) -> UIButton.Configuration {
        var config = UIButton.Configuration.gray()
        config.title = title
        config.baseForegroundColor = .label
        config.background.backgroundColor = .secondarySystemFill
        config.cornerStyle = .medium
        // Narrower than the default 12pt so "ctrl" fits a 56pt key, and
        // one line always: a caption that does not fit truncates rather
        // than wrapping into two rows.
        config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 8, bottom: 7, trailing: 8)
        config.titleLineBreakMode = .byTruncatingTail
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var attrs = attrs
            attrs.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .medium)
            return attrs
        }
        return config
    }
}

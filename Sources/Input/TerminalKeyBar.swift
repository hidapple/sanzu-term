import UIKit

/// Accessory bar above the software keyboard providing the terminal keys
/// iOS keyboards lack: Esc, Tab, a sticky Ctrl, arrows — and a paste key.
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
    /// Emits ready-to-send byte sequences (Esc, Tab, arrows).
    var onKey: ((String) -> Void)?
    /// Toggles the grid view's sticky-Ctrl state.
    var onCtrlToggle: ((Bool) -> Void)?

    private let ctrlButton = UIButton(type: .system)
    private let pasteControl: UIPasteControl
    private var allButtons: [UIButton] = []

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

    /// `pasteTarget` receives the pasteboard contents through
    /// `paste(itemProviders:)` — the grid view.
    init(pasteTarget: any UIPasteConfigurationSupporting) {
        var pasteConfiguration = UIPasteControl.Configuration()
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

        allButtons = buttons
        let stack = UIStackView(arrangedSubviews: buttons + [pasteControl])
        stack.axis = .horizontal
        stack.spacing = 8
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private static func keyConfiguration(title: String) -> UIButton.Configuration {
        var config = UIButton.Configuration.gray()
        config.title = title
        config.baseForegroundColor = .label
        config.background.backgroundColor = .secondarySystemFill
        config.cornerStyle = .medium
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var attrs = attrs
            attrs.font = UIFont.monospacedSystemFont(ofSize: 15, weight: .medium)
            return attrs
        }
        return config
    }
}

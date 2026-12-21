import AppKit

/// Strip between the tab bar and the terminals while UI changes are not being saved. It has its own
/// row (no height without a notice), so it never covers a terminal, and it never takes focus.
@MainActor
final class ConfigNoticeView: NSView {
    private let onAction: (ConfigNotice.Action) -> Void
    private let onShowFile: () -> Void
    private var notice: ConfigNotice?
    private var collapsed: NSLayoutConstraint!

    init(onAction: @escaping (ConfigNotice.Action) -> Void, onShowFile: @escaping () -> Void) {
        self.onAction = onAction
        self.onShowFile = onShowFile
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.bgTabBar.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        collapsed = heightAnchor.constraint(equalToConstant: 0)
        collapsed.isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(_ new: ConfigNotice?) {
        guard new != notice else { return }
        notice = new
        subviews.forEach { $0.removeFromSuperview() }
        collapsed.isActive = new == nil
        toolTip = new?.detail
        if let new { build(new) }
    }

    private func build(_ notice: ConfigNotice) {
        let label = NSTextField(wrappingLabelWithString: notice.text)
        label.isSelectable = false
        label.font = Theme.fontBanner
        label.textColor = Theme.stateWaiting
        label.translatesAutoresizingMaskIntoConstraints = false
        // The text wraps; it must not widen the window.
        label.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let buttons = NSStackView()
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        if notice.showsFile {
            buttons.addArrangedSubview(ActionButton(title: PaneMessage.Action.showInFinder.rawValue, handler: onShowFile))
        }
        buttons.addArrangedSubview(ActionButton(title: notice.action.rawValue) { [onAction] in onAction(notice.action) })
        for case let button as NSButton in buttons.arrangedSubviews {
            button.refusesFirstResponder = true
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        buttons.setHuggingPriority(.required, for: .horizontal)

        let rule = HairlineView(color: Theme.borderHairline)
        rule.translatesAutoresizingMaskIntoConstraints = false

        addSubview(label)
        addSubview(buttons)
        addSubview(rule)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: buttons.leadingAnchor, constant: -12),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            buttons.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bottomAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1),
        ])
    }
}

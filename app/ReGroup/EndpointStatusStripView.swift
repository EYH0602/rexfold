import AppKit

// Hosts of the selected project that have no tabs to show because they are not online.
// Deliberately not tabs: they cannot be selected, dragged, cycled, or saved in tabOrder.

@MainActor
final class EndpointStatusStripView: NSStackView {
    private var statuses: [EndpointStatus] = []

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 6
        alignment = .centerY
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Rebuilds the items only when they changed; renderUI calls this on every live event.
    func update(_ new: [EndpointStatus]) {
        guard new != statuses else { return }
        statuses = new
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        new.forEach { addArrangedSubview(EndpointStatusItemView(status: $0)) }
    }
}

@MainActor
private final class EndpointStatusItemView: NSView {
    init(status: EndpointStatus) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 1
        layer?.borderColor = Theme.borderHairline.cgColor
        toolTip = status.detail

        let icon = StatusIndicatorView()
        icon.mode = StatusIndicatorView.forRollup(activity: .unknown, isUnseen: false,
                                                  connectivity: status.connectivity)
        let host = Self.label(status.hostAlias, color: Theme.textTertiary)
        let state = Self.label(status.shortLabel,
                               color: status.kind == .signInFailed ? Theme.stateWaiting : Theme.textSecondary)
        // In a narrow window the alias truncates before the state does.
        host.setContentCompressionResistancePriority(.init(470), for: .horizontal)
        state.setContentCompressionResistancePriority(.init(480), for: .horizontal)

        let stack = NSStackView(views: [icon, host, state])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            icon.widthAnchor.constraint(equalToConstant: 10),
            icon.heightAnchor.constraint(equalToConstant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(status.detail)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func accessibilityChildren() -> [Any]? { [] } // the item reads as one element

    private static func label(_ text: String, color: NSColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = Theme.fontHostMono
        field.textColor = color
        field.lineBreakMode = .byTruncatingTail
        return field
    }
}

import AppKit

/// Small quiet button used in status strips.
@MainActor
final class ActionButton: NSButton {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        self.title = title
        self.isBordered = false
        self.wantsLayer = true
        self.layer?.backgroundColor = Theme.bgChip.cgColor
        self.layer?.cornerRadius = 4
        self.layer?.borderColor = Theme.borderStrong.cgColor
        self.layer?.borderWidth = 0.5
        self.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        self.contentTintColor = Theme.textPrimary
        self.target = self
        self.action = #selector(clicked)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 14, height: 20)
    }
    @objc private func clicked() { handler() }
}

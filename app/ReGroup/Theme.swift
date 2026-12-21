import AppKit

// Calm dark-mode design tokens matching docs/ui-spec.md and docs/sidebar-mockup.html.

@MainActor
enum Theme {
    // MARK: - Surfaces
    static let bgCanvas      = NSColor(hex: 0x0f1013)
    static let bgPaneActive  = NSColor(hex: 0x121317)
    static let bgSidebar     = NSColor(hex: 0x141519)
    static let bgTabBar      = NSColor(hex: 0x141519)
    static let bgElevated    = NSColor(hex: 0x1b1d23)
    static let bgHover       = NSColor(white: 1.0, alpha: 0.042)
    static let bgSelected    = NSColor(white: 1.0, alpha: 0.072)
    static let bgChip        = NSColor(white: 1.0, alpha: 0.060)
    static let bgBannerMuted = NSColor(white: 1.0, alpha: 0.035)
    static let bgOverlayScrim = NSColor(hex: 0x090a0c, alpha: 0.62)

    // MARK: - Hairline Borders
    static let borderHairline = NSColor(white: 1.0, alpha: 0.065)
    static let borderStrong   = NSColor(white: 1.0, alpha: 0.12)
    static let borderFocus    = NSColor(hex: 0x7aa2d8, alpha: 0.24)

    // MARK: - Text Hierarchy
    static let textPrimary    = NSColor(hex: 0xe4e7ec)
    static let textSecondary  = NSColor(hex: 0xa0a6b2)
    static let textTertiary   = NSColor(hex: 0x6f7684)
    static let textQuaternary = NSColor(hex: 0x4f5561)

    // MARK: - Low-Chroma Activity & Connectivity States
    static let stateWorking   = NSColor(hex: 0x7aa2d8)
    static let stateWaiting   = NSColor(hex: 0xc9a462)
    static let stateBlocked   = NSColor(hex: 0xc97b7b)
    static let stateCompleted = NSColor(hex: 0x75a98f)
    static let stateStale     = NSColor(hex: 0x636976)
    static let stateUnknown   = NSColor(hex: 0x4b515c)
    static let stateOffline   = NSColor(hex: 0x585e6a)

    // MARK: - Typography Scale
    static let fontGroupHeader = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    static let fontProject     = NSFont.systemFont(ofSize: 13.0, weight: .regular)
    static let fontProjectAct  = NSFont.systemFont(ofSize: 13.0, weight: .medium)
    static let fontWorkRoot    = NSFont.systemFont(ofSize: 12.0, weight: .regular)
    static let fontWorkRootAct = NSFont.systemFont(ofSize: 12.0, weight: .medium)
    static let fontTab         = NSFont.systemFont(ofSize: 12.0, weight: .regular)
    static let fontTabActive   = NSFont.systemFont(ofSize: 12.0, weight: .medium)
    static let fontHostMono    = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
    static let fontCount       = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .regular)
    static let fontBanner      = NSFont.systemFont(ofSize: 11.5, weight: .regular)
    static let fontSheetTitle  = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
    static let fontSheetBody   = NSFont.systemFont(ofSize: 12.0, weight: .regular)

    // MARK: - Layout Metrics
    static let sidebarDefaultWidth: CGFloat = 248
    static let sidebarMinWidth: CGFloat = 208
    static let sidebarMaxWidth: CGFloat = 360
    static let topBarHeight: CGFloat = 38
    static let tabPillHeight: CGFloat = 26
    static let groupRowHeight: CGFloat = 24
    static let projectRowHeight: CGFloat = 28
    static let workRootRowHeight: CGFloat = 24
    static let paneHeaderHeight: CGFloat = 22
    static let dotSize: CGFloat = 6
    static let staleDotSize: CGFloat = 5
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1.0) {
        let r = CGFloat((hex >> 16) & 0xff) / 255.0
        let g = CGFloat((hex >> 8) & 0xff) / 255.0
        let b = CGFloat(hex & 0xff) / 255.0
        self.init(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
}

/// Subtle 6px activity dot or hollow dashed offline ring aligned cleanly in a 14px trailing column.
@MainActor
final class StatusIndicatorView: NSView {
    enum Mode: Equatable {
        case hidden
        case dot(NSColor, size: CGFloat, pulsing: Bool)
        case hollowRing(NSColor, dashed: Bool)
        case ellipsis(NSColor)    // connecting
        case exclamation(NSColor) // needs the user
    }

    var mode: Mode = .hidden {
        didSet {
            if mode != oldValue {
                updatePulse()
                needsDisplay = true
            }
        }
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 14, height: 14) }

    /// Spoken name of the connection symbols; activity dots stay silent as before.
    private var connectionLabel: String? {
        switch mode {
        case .ellipsis: return ConnectivityState.reconnecting.displayLabel
        case .exclamation: return ConnectivityState.authFailed.displayLabel
        case .hollowRing(_, dashed: true): return ConnectivityState.offline.displayLabel
        case .hidden, .dot, .hollowRing: return nil
        }
    }
    override func isAccessibilityElement() -> Bool { connectionLabel != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityLabel() -> String? { connectionLabel }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func updatePulse() {
        layer?.removeAnimation(forKey: "pulse")
        if case .dot(_, _, true) = mode,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1.0
            anim.toValue = 0.38
            anim.duration = 1.1
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(anim, forKey: "pulse")
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setShouldAntialias(true)
        let cx = bounds.midX
        let cy = bounds.midY

        switch mode {
        case .hidden:
            return
        case .dot(let color, let size, _):
            let rect = CGRect(x: cx - size / 2, y: cy - size / 2, width: size, height: size)
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: rect)
        case .hollowRing(let color, let dashed):
            let size: CGFloat = 7.0
            let rect = CGRect(x: cx - size / 2, y: cy - size / 2, width: size, height: size)
            ctx.setStrokeColor(color.cgColor)
            ctx.setLineWidth(1.25)
            if dashed {
                ctx.setLineDash(phase: 0, lengths: [2.0, 1.8])
            }
            ctx.strokeEllipse(in: rect)
        case .ellipsis(let color):
            ctx.setFillColor(color.cgColor)
            for dx in [-3.5, 0, 3.5] {
                ctx.fillEllipse(in: CGRect(x: cx + dx - 1, y: cy - 1, width: 2, height: 2))
            }
        case .exclamation(let color):
            ctx.setFillColor(color.cgColor)
            ctx.fill(CGRect(x: cx - 0.9, y: cy - 1.2, width: 1.8, height: 5.2))
            ctx.fillEllipse(in: CGRect(x: cx - 1.1, y: cy - 4.4, width: 2.2, height: 2.2))
        }
    }

    static func forRollup(activity: ActivityState, isUnseen: Bool, connectivity: ConnectivityState) -> Mode {
        switch connectivity {
        case .reconnecting:
            return .ellipsis(Theme.textTertiary)
        case .authFailed:
            return .exclamation(Theme.stateWaiting)
        case .offline:
            return .hollowRing(Theme.stateOffline, dashed: true)
        case .online:
            switch activity {
            case .blocked:
                return .dot(Theme.stateBlocked, size: Theme.dotSize, pulsing: false)
            case .waiting:
                return .dot(Theme.stateWaiting, size: Theme.dotSize, pulsing: false)
            case .working:
                return .dot(Theme.stateWorking, size: Theme.dotSize, pulsing: true)
            case .completed:
                return isUnseen ? .hollowRing(Theme.stateCompleted, dashed: false) : .hidden
            case .stale:
                return .dot(Theme.stateStale, size: Theme.staleDotSize, pulsing: false)
            case .unknown:
                return .hidden
            }
        }
    }
}

/// Crisp 1px hairline separator view.
@MainActor
final class HairlineView: NSView {
    init(color: NSColor = Theme.borderHairline) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
    }
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

/// Helper for uppercase tracked group section labels.
func makeAttributedLabel(_ text: String, font: NSFont, color: NSColor, kern: CGFloat = 0) -> NSAttributedString {
    NSAttributedString(string: text, attributes: [
        .font: font,
        .foregroundColor: color,
        .kern: kern,
    ])
}

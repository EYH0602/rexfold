import AppKit

// Option A aggregated Project tab bar + Work Root filter chip + subtle inline host marker.

@MainActor
final class TabBarView: NSView {
    struct Callbacks {
        var onSelectTab: (String) -> Void
        var onCloseTabRequested: (String) -> Void
        var onNewTab: () -> Void
        var onClearFilter: () -> Void
    }

    private let callbacks: Callbacks
    private let scrollView = NSScrollView()
    private let tabsStack = NSStackView()
    private let filterChip = NSView()
    private let filterLabel = NSTextField(labelWithString: "")
    private let addButton = NSButton(title: "+", target: nil, action: nil)
    private var scrollLeadingNoFilter: NSLayoutConstraint!
    private var scrollLeadingWithFilter: NSLayoutConstraint!

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.bgTabBar.cgColor

        // Subtle Work Root filter chip (shown only when a single Work Root is filtered)
        filterChip.wantsLayer = true
        filterChip.layer?.backgroundColor = Theme.bgChip.cgColor
        filterChip.layer?.cornerRadius = 5
        filterChip.translatesAutoresizingMaskIntoConstraints = false
        filterChip.isHidden = true

        filterLabel.font = Theme.fontHostMono
        filterLabel.textColor = Theme.textSecondary
        filterLabel.translatesAutoresizingMaskIntoConstraints = false

        let clearBtn = NSButton(title: "×", target: self, action: #selector(clearFilterTapped))
        clearBtn.isBordered = false
        clearBtn.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        clearBtn.contentTintColor = Theme.textTertiary
        clearBtn.translatesAutoresizingMaskIntoConstraints = false

        filterChip.addSubview(filterLabel)
        filterChip.addSubview(clearBtn)

        tabsStack.orientation = .horizontal
        tabsStack.spacing = 4
        tabsStack.alignment = .centerY
        tabsStack.translatesAutoresizingMaskIntoConstraints = false

        let clipDoc = NSView()
        clipDoc.translatesAutoresizingMaskIntoConstraints = false
        clipDoc.addSubview(tabsStack)

        scrollView.documentView = clipDoc
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        // The bar sits under the transparent titlebar. Automatic insets would cover the tabs,
        // and the scroll view would take every click meant for them.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        addButton.isBordered = false
        addButton.font = NSFont.systemFont(ofSize: 15, weight: .light)
        addButton.contentTintColor = Theme.textTertiary
        addButton.toolTip = "New tab (⌘T)"
        addButton.target = self
        addButton.action = #selector(newTabTapped)
        addButton.translatesAutoresizingMaskIntoConstraints = false

        let bottomHairline = HairlineView(color: Theme.borderHairline)
        bottomHairline.translatesAutoresizingMaskIntoConstraints = false

        addSubview(filterChip)
        addSubview(scrollView)
        addSubview(addButton)
        addSubview(bottomHairline)

        scrollLeadingNoFilter = scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        scrollLeadingWithFilter = scrollView.leadingAnchor.constraint(equalTo: filterChip.trailingAnchor, constant: 8)
        scrollLeadingNoFilter.isActive = true

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Theme.topBarHeight),

            filterChip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            filterChip.centerYAnchor.constraint(equalTo: centerYAnchor),
            filterChip.heightAnchor.constraint(equalToConstant: 22),

            filterLabel.leadingAnchor.constraint(equalTo: filterChip.leadingAnchor, constant: 8),
            filterLabel.centerYAnchor.constraint(equalTo: filterChip.centerYAnchor),
            clearBtn.leadingAnchor.constraint(equalTo: filterLabel.trailingAnchor, constant: 4),
            clearBtn.trailingAnchor.constraint(equalTo: filterChip.trailingAnchor, constant: -5),
            clearBtn.centerYAnchor.constraint(equalTo: filterChip.centerYAnchor),

            scrollView.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -8),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomHairline.topAnchor),

            tabsStack.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
            tabsStack.trailingAnchor.constraint(lessThanOrEqualTo: clipDoc.trailingAnchor, constant: -6),
            tabsStack.centerYAnchor.constraint(equalTo: clipDoc.centerYAnchor),
            clipDoc.heightAnchor.constraint(equalTo: scrollView.heightAnchor),

            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 24),
            addButton.heightAnchor.constraint(equalToConstant: 24),

            bottomHairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomHairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomHairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomHairline.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func reload(
        tabs: [TabRecord],
        activeTabKey: String?,
        filterAlias: String?,
        connectivityByEndpoint: [EndpointID: ConnectivityState]
    ) {
        if let filterAlias, !filterAlias.isEmpty {
            filterChip.isHidden = false
            filterLabel.stringValue = filterAlias
            scrollLeadingNoFilter.isActive = false
            scrollLeadingWithFilter.isActive = true
        } else {
            filterChip.isHidden = true
            filterLabel.stringValue = ""
            scrollLeadingWithFilter.isActive = false
            scrollLeadingNoFilter.isActive = true
        }

        tabsStack.arrangedSubviews.forEach { v in
            tabsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let showHostMarker = filterAlias == nil
        for tab in tabs {
            let conn = connectivityByEndpoint[tab.ref.endpointID] ?? .offline
            let pill = TabPillView(
                tab: tab,
                isActive: tab.id == activeTabKey,
                showHostMarker: showHostMarker,
                connectivity: conn,
                onSelect: { [weak self] in self?.callbacks.onSelectTab(tab.id) },
                onClose: { [weak self] in self?.callbacks.onCloseTabRequested(tab.id) }
            )
            tabsStack.addArrangedSubview(pill)
        }
    }

    @objc private func newTabTapped() {
        callbacks.onNewTab()
    }

    @objc private func clearFilterTapped() {
        callbacks.onClearFilter()
    }
}

/// An `NSControl` because, under the titlebar, AppKit keeps plain views in the window-drag area
/// even when `mouseDownCanMoveWindow` is false.
@MainActor
private final class TabPillView: NSControl {
    private let isActive: Bool
    private let isOffline: Bool
    private let onSelect: () -> Void
    private let onClose: () -> Void
    private let closeBtn = NSButton(title: "×", target: nil, action: nil)

    init(
        tab: TabRecord,
        isActive: Bool,
        showHostMarker: Bool,
        connectivity: ConnectivityState,
        onSelect: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.isActive = isActive
        self.isOffline = connectivity != .online
        self.onSelect = onSelect
        self.onClose = onClose
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.backgroundColor = isActive ? Theme.bgSelected.cgColor : NSColor.clear.cgColor
        alphaValue = isOffline ? 0.58 : 1.0
        toolTip = "\(tab.hostAlias) · \(tab.title)\(isOffline ? " (Offline)" : "")"

        let dot = StatusIndicatorView()
        dot.mode = StatusIndicatorView.forRollup(
            activity: tab.activity.state,
            isUnseen: tab.activity.isUnseen,
            connectivity: connectivity
        )
        dot.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false

        if dot.mode != .hidden {
            stack.addArrangedSubview(dot)
            dot.widthAnchor.constraint(equalToConstant: 10).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 10).isActive = true
        }

        if showHostMarker {
            let host = NSTextField(labelWithString: tab.hostAlias)
            host.font = Theme.fontHostMono
            host.textColor = isActive ? Theme.textSecondary : Theme.textQuaternary
            stack.addArrangedSubview(host)
        }

        let title = NSTextField(labelWithString: tab.title)
        title.font = isActive ? Theme.fontTabActive : Theme.fontTab
        title.textColor = isActive ? Theme.textPrimary : Theme.textSecondary
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.widthAnchor.constraint(lessThanOrEqualToConstant: 148).isActive = true
        stack.addArrangedSubview(title)

        closeBtn.isBordered = false
        closeBtn.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        closeBtn.contentTintColor = Theme.textTertiary
        closeBtn.target = self
        closeBtn.action = #selector(closeTapped)
        closeBtn.isHidden = true
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(closeBtn)

        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Theme.tabPillHeight),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 82),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        if !isActive { layer?.backgroundColor = Theme.bgHover.cgColor }
        closeBtn.isHidden = false
    }

    override func mouseExited(with event: NSEvent) {
        if !isActive { layer?.backgroundColor = NSColor.clear.cgColor }
        closeBtn.isHidden = true
    }

    override func mouseDown(with event: NSEvent) {
        onSelect()
    }

    @objc private func closeTapped() {
        onClose()
    }
}

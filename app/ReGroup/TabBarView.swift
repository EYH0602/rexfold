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
    private let endpointStrip = EndpointStatusStripView()
    private var tabsFillWidth: NSLayoutConstraint!
    private var tabsHugContent: [NSLayoutConstraint] = []
    private var keepSomeTabs: NSLayoutConstraint!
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
        addSubview(endpointStrip)
        addSubview(bottomHairline)

        scrollLeadingNoFilter = scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        scrollLeadingWithFilter = scrollView.leadingAnchor.constraint(equalTo: filterChip.trailingAnchor, constant: 8)
        scrollLeadingNoFilter.isActive = true

        // With status items, the tab area shrinks to its tabs so the items follow the last tab and
        // stay visible when tabs overflow (down to 140 pt of tabs, then the items truncate).
        // Priorities below 500 (windowSizeStayPut) keep long tabs from widening the window.
        tabsFillWidth = scrollView.trailingAnchor.constraint(equalTo: addButton.leadingAnchor, constant: -8)
        tabsFillWidth.isActive = true
        let atMostTabs = scrollView.widthAnchor.constraint(lessThanOrEqualTo: tabsStack.widthAnchor, constant: 6)
        keepSomeTabs = scrollView.widthAnchor.constraint(greaterThanOrEqualToConstant: 0) // set in reload
        let allTabs = scrollView.widthAnchor.constraint(equalTo: tabsStack.widthAnchor, constant: 6)
        atMostTabs.priority = .init(999)
        keepSomeTabs.priority = .init(490)
        allTabs.priority = .init(400)
        tabsHugContent = [atMostTabs, keepSomeTabs, allTabs,
                          endpointStrip.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -8)]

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

            endpointStrip.leadingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: 2),
            endpointStrip.centerYAnchor.constraint(equalTo: centerYAnchor),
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

    /// Args:
    ///   statusByEndpoint: Endpoints that are not online; their cached tabs show that state.
    ///   endpointItems: Endpoints without tabs to show, listed after the tabs.
    func reload(
        tabs: [TabRecord],
        activeTabKey: String?,
        filterAlias: String?,
        connectivityByEndpoint: [EndpointID: ConnectivityState],
        statusByEndpoint: [EndpointID: EndpointStatus] = [:],
        endpointItems: [EndpointStatus] = []
    ) {
        endpointStrip.update(endpointItems)
        if endpointItems.isEmpty == tabsHugContent[0].isActive {
            tabsFillWidth.isActive = false
            NSLayoutConstraint.deactivate(tabsHugContent)
            NSLayoutConstraint.activate(endpointItems.isEmpty ? [tabsFillWidth] : tabsHugContent)
        }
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
                status: statusByEndpoint[tab.ref.endpointID],
                onSelect: { [weak self] in self?.callbacks.onSelectTab(tab.id) },
                onClose: { [weak self] in self?.callbacks.onCloseTabRequested(tab.id) }
            )
            tabsStack.addArrangedSubview(pill)
        }
        keepSomeTabs.constant = tabs.isEmpty ? 0 : min(140, tabsStack.fittingSize.width + 6)
    }

    @objc private func newTabTapped() {
        callbacks.onNewTab()
    }

    @objc private func clearFilterTapped() {
        callbacks.onClearFilter()
    }
}

@MainActor
private final class TabPillView: NSView {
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
        status: EndpointStatus?,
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
        toolTip = "\(tab.hostAlias) · \(tab.title)\(status.map { "\n\($0.detail)" } ?? "")"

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

        let hostParts = [showHostMarker ? tab.hostAlias : nil, isOffline ? connectivity.displayLabel.lowercased() : nil]
            .compactMap { $0 }
        if !hostParts.isEmpty {
            let host = NSTextField(labelWithString: hostParts.joined(separator: " · "))
            host.font = Theme.fontHostMono
            host.textColor = isActive || isOffline ? Theme.textSecondary : Theme.textQuaternary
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

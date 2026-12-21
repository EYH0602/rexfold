import AppKit

// Split-pane workspace container hosting real GhosttyKit surfaces with draggable 1px
// hairline dividers, subtle active pane framing, and calm offline / conflict status strips.

@MainActor
final class PaneContainerView: NSView {
    struct Callbacks {
        var onPaneFocused: (String) -> Void
        var onReconnectPane: (String) -> Void
        var onTakeOverPane: (String) -> Void
        var onBridgeExited: (String, UInt32, String?) -> Void
        var onRetryConnections: () -> Void
        var onShowConfigInFinder: () -> Void
        var onNewTabAction: () -> Void
        var onClearFilterAction: () -> Void
    }

    private let callbacks: Callbacks
    private let host: GhosttyHost
    private var liveSurfaceViews: [String: GhosttyTerminalView] = [:]
    private var renderedLayoutSignature: String = ""

    init(host: GhosttyHost, callbacks: Callbacks) {
        self.host = host
        self.callbacks = callbacks
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.bgCanvas.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func tearDownAllSurfaces() {
        for (_, view) in liveSurfaceViews {
            view.tearDown()
        }
        liveSurfaceViews.removeAll()
        renderedLayoutSignature = ""
    }

    func focusSurface(paneKey: String) {
        if let view = liveSurfaceViews[paneKey] {
            window?.makeFirstResponder(view)
        }
    }

    func reconnectSurface(paneKey: String) {
        if let existing = liveSurfaceViews.removeValue(forKey: paneKey) {
            existing.tearDown()
            existing.removeFromSuperview()
        }
        renderedLayoutSignature = ""
    }

    /// Shows a centered message instead of terminals; a no-op while the same message is showing.
    func showMessage(_ message: PaneMessage) {
        let sig = "message|\(message)"
        if sig == renderedLayoutSignature { return }
        renderedLayoutSignature = sig
        subviews.forEach { $0.removeFromSuperview() }
        if message.title.isEmpty { return }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 12
        stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false

        let lines: [(String?, NSFont, NSColor)] = [
            (message.title, NSFont.systemFont(ofSize: 13, weight: .regular),
             message.detail == nil ? Theme.textTertiary : Theme.textSecondary),
            (message.detail, Theme.fontSheetBody, Theme.textTertiary),
            (message.reason, Theme.fontHostMono, Theme.textTertiary),
        ]
        for case (let text?, let font, let color) in lines {
            let label = NSTextField(wrappingLabelWithString: text)
            label.isSelectable = false
            label.font = font
            label.textColor = color
            label.alignment = .center
            stack.addArrangedSubview(label)
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        }

        let btnRow = NSStackView()
        btnRow.orientation = .horizontal
        btnRow.spacing = 10

        for action in message.actions {
            let selector: Selector
            switch action {
            case .newTerminal, .newTerminalHere: selector = #selector(newTerminalTapped)
            case .showAllTabs: selector = #selector(showAllTabsTapped)
            case .retryNow: selector = #selector(retryNowTapped)
            case .showInFinder: selector = #selector(showInFinderTapped)
            }
            btnRow.addArrangedSubview(makeQuietButton(action.rawValue, action: selector))
        }
        if !btnRow.arrangedSubviews.isEmpty {
            stack.addArrangedSubview(btnRow)
        }

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func render(
        tab: TabRecord,
        activePaneKey: String?,
        endpoint: EndpointConfig,
        connectivity: ConnectivityState,
        status: EndpointStatus?,
        bridgeBinaryPath: String
    ) {
        let panesByKey = Dictionary(uniqueKeysWithValues: tab.panes.map { ($0.id, $0) })
        let showPaneHeaders = tab.panes.count > 1

        // Rebuild view hierarchy only when tab/layout/connectivity/bridge state meaningfully changes.
        let bridgeExists = FileManager.default.isExecutableFile(atPath: bridgeBinaryPath)
        let stateSummary = tab.panes.map { "\($0.id):\($0.bridgeState):\($0.activity.state.rawValue)" }.joined(separator: ",")
        let sig = "\(tab.id)|\(tab.layout)|\(connectivity.rawValue)|\(status?.detail ?? "")|\(bridgeExists)|\(activePaneKey ?? "")|\(stateSummary)"
        if sig == renderedLayoutSignature { return }
        renderedLayoutSignature = sig

        // Clear old container subviews (keeping live GhosttyTerminalView instances cached when still in tab!)
        let activeKeys = Set(tab.panes.map(\.id))
        subviews.forEach { $0.removeFromSuperview() }

        let rootNodeView = buildNodeView(
            node: tab.layout,
            panesByKey: panesByKey,
            activePaneKey: activePaneKey,
            hostAlias: tab.hostAlias,
            endpoint: endpoint,
            connectivity: connectivity,
            showPaneHeaders: showPaneHeaders,
            bridgeBinaryPath: bridgeBinaryPath,
            bridgeExists: bridgeExists
        )
        rootNodeView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootNodeView)

        var topAnchorTarget = topAnchor
        if connectivity != .online {
            let banner = makeBanner(
                text: status?.bannerText ?? "\(tab.hostAlias) is offline · Read-only · No input queued",
                buttonTitle: (status?.canRetryNow ?? true) ? PaneMessage.Action.retryNow.rawValue : nil,
                action: callbacks.onRetryConnections
            )
            banner.toolTip = status?.detail
            banner.translatesAutoresizingMaskIntoConstraints = false
            addSubview(banner)
            NSLayoutConstraint.activate([
                banner.topAnchor.constraint(equalTo: topAnchor),
                banner.leadingAnchor.constraint(equalTo: leadingAnchor),
                banner.trailingAnchor.constraint(equalTo: trailingAnchor),
                banner.heightAnchor.constraint(equalToConstant: 28),
            ])
            topAnchorTarget = banner.bottomAnchor
        }

        NSLayoutConstraint.activate([
            rootNodeView.topAnchor.constraint(equalTo: topAnchorTarget),
            rootNodeView.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootNodeView.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootNodeView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Avoid leaking surfaces belonging to deleted panes of this tab
        let staleKeys = liveSurfaceViews.keys.filter { key in
            !activeKeys.contains(key) && key.hasPrefix("\(endpoint.id.rawValue)|\(tab.ref.sessionID)|\(tab.ref.tabID ?? "")|")
        }
        for key in staleKeys {
            liveSurfaceViews.removeValue(forKey: key)?.tearDown()
        }
    }

    private func buildNodeView(
        node: PaneLayoutNode,
        panesByKey: [String: PaneRecord],
        activePaneKey: String?,
        hostAlias: String,
        endpoint: EndpointConfig,
        connectivity: ConnectivityState,
        showPaneHeaders: Bool,
        bridgeBinaryPath: String,
        bridgeExists: Bool
    ) -> NSView {
        switch node {
        case .leaf(let paneKey):
            guard let pane = panesByKey[paneKey] else {
                let placeholder = NSView()
                placeholder.wantsLayer = true
                placeholder.layer?.backgroundColor = Theme.bgCanvas.cgColor
                return placeholder
            }
            return buildPaneWrapper(
                pane: pane,
                isFocused: paneKey == activePaneKey,
                hostAlias: hostAlias,
                endpoint: endpoint,
                connectivity: connectivity,
                showHeader: showPaneHeaders,
                bridgeBinaryPath: bridgeBinaryPath,
                bridgeExists: bridgeExists
            )
        case .split(let axis, let ratio, let first, let second):
            let split = CalmHairlineSplitView()
            split.isVertical = (axis == .horizontal) // NSSplitView vertical = side-by-side
            split.dividerStyle = .thin
            let v1 = buildNodeView(
                node: first, panesByKey: panesByKey, activePaneKey: activePaneKey,
                hostAlias: hostAlias, endpoint: endpoint, connectivity: connectivity,
                showPaneHeaders: showPaneHeaders, bridgeBinaryPath: bridgeBinaryPath, bridgeExists: bridgeExists
            )
            let v2 = buildNodeView(
                node: second, panesByKey: panesByKey, activePaneKey: activePaneKey,
                hostAlias: hostAlias, endpoint: endpoint, connectivity: connectivity,
                showPaneHeaders: showPaneHeaders, bridgeBinaryPath: bridgeBinaryPath, bridgeExists: bridgeExists
            )
            split.addArrangedSubview(v1)
            split.addArrangedSubview(v2)
            split.setHoldingPriority(.defaultLow, forSubviewAt: 0)
            split.setHoldingPriority(.defaultLow, forSubviewAt: 1)
            if axis == .horizontal {
                v1.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
                v2.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
            }
            DispatchQueue.main.async {
                split.layoutSubtreeIfNeeded()
                let dim = (axis == .horizontal) ? split.bounds.width : split.bounds.height
                if dim > 40 {
                    split.setPosition(dim * CGFloat(ratio), ofDividerAt: 0)
                }
            }
            return split
        }
    }

    private func buildPaneWrapper(
        pane: PaneRecord,
        isFocused: Bool,
        hostAlias: String,
        endpoint: EndpointConfig,
        connectivity: ConnectivityState,
        showHeader: Bool,
        bridgeBinaryPath: String,
        bridgeExists: Bool
    ) -> NSView {
        let wrapper = NSView()
        wrapper.wantsLayer = true
        wrapper.layer?.backgroundColor = isFocused ? Theme.bgPaneActive.cgColor : Theme.bgCanvas.cgColor

        // Subtle focus cue along top hairline when split
        var topTarget = wrapper.topAnchor
        if showHeader {
            let header = NSView()
            header.wantsLayer = true
            header.layer?.backgroundColor = isFocused ? Theme.bgPaneActive.cgColor : Theme.bgCanvas.cgColor
            header.translatesAutoresizingMaskIntoConstraints = false

            let dotMode = StatusIndicatorView.forRollup(
                activity: pane.activity.state,
                isUnseen: pane.activity.isUnseen,
                connectivity: connectivity
            )
            let dot = StatusIndicatorView()
            dot.mode = dotMode
            dot.translatesAutoresizingMaskIntoConstraints = false

            let title = NSTextField(labelWithString: pane.title)
            title.font = Theme.fontHostMono
            title.textColor = isFocused ? Theme.textSecondary : Theme.textTertiary
            title.lineBreakMode = .byTruncatingTail
            title.translatesAutoresizingMaskIntoConstraints = false

            let hostLbl = NSTextField(labelWithString: hostAlias)
            hostLbl.font = Theme.fontHostMono
            hostLbl.textColor = Theme.textQuaternary
            hostLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            hostLbl.setContentHuggingPriority(.required, for: .horizontal)
            hostLbl.translatesAutoresizingMaskIntoConstraints = false
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let rule = HairlineView(color: isFocused ? Theme.borderFocus : Theme.borderHairline)
            rule.translatesAutoresizingMaskIntoConstraints = false

            header.addSubview(title)
            header.addSubview(hostLbl)
            header.addSubview(rule)
            wrapper.addSubview(header)

            var hConstraints: [NSLayoutConstraint] = [
                header.topAnchor.constraint(equalTo: wrapper.topAnchor),
                header.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                header.heightAnchor.constraint(equalToConstant: Theme.paneHeaderHeight),

                title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                title.trailingAnchor.constraint(lessThanOrEqualTo: hostLbl.leadingAnchor, constant: -10),

                hostLbl.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
                hostLbl.centerYAnchor.constraint(equalTo: header.centerYAnchor),

                rule.leadingAnchor.constraint(equalTo: header.leadingAnchor),
                rule.trailingAnchor.constraint(equalTo: header.trailingAnchor),
                rule.bottomAnchor.constraint(equalTo: header.bottomAnchor),
                rule.heightAnchor.constraint(equalToConstant: 1),
            ]
            if dotMode != .hidden {
                header.addSubview(dot)
                hConstraints.append(contentsOf: [
                    dot.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
                    dot.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                    dot.widthAnchor.constraint(equalToConstant: 10),
                    dot.heightAnchor.constraint(equalToConstant: 10),
                    title.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
                ])
            } else {
                hConstraints.append(title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14))
            }
            NSLayoutConstraint.activate(hConstraints)
            topTarget = header.bottomAnchor
        }

        // Surface area or calm state overlay
        switch pane.bridgeState {
        case .conflict(let reason):
            let banner = makeBanner(
                text: "Owned by another client (\(reason))",
                buttonTitle: "Take Over",
                paneKey: pane.id,
                isConflict: true
            )
            banner.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(banner)
            NSLayoutConstraint.activate([
                banner.topAnchor.constraint(equalTo: topTarget),
                banner.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                banner.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                banner.heightAnchor.constraint(equalToConstant: 28),
            ])
            topTarget = banner.bottomAnchor
        case .disconnected(let reason):
            let banner = makeBanner(
                text: "Bridge disconnected: \(reason)",
                buttonTitle: "Reconnect",
                paneKey: pane.id,
                isConflict: false
            )
            banner.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(banner)
            NSLayoutConstraint.activate([
                banner.topAnchor.constraint(equalTo: topTarget),
                banner.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                banner.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                banner.heightAnchor.constraint(equalToConstant: 28),
            ])
            topTarget = banner.bottomAnchor
        case .protocolError(let reason):
            let banner = makeBanner(
                text: "Bridge error: \(reason)",
                buttonTitle: "Retry",
                paneKey: pane.id,
                isConflict: false
            )
            banner.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(banner)
            NSLayoutConstraint.activate([
                banner.topAnchor.constraint(equalTo: topTarget),
                banner.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                banner.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                banner.heightAnchor.constraint(equalToConstant: 28),
            ])
            topTarget = banner.bottomAnchor
        case .detachedClean:
            let banner = makeBanner(
                text: "Detached cleanly · remote session still running",
                buttonTitle: "Reattach",
                paneKey: pane.id,
                isConflict: false
            )
            banner.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(banner)
            NSLayoutConstraint.activate([
                banner.topAnchor.constraint(equalTo: topTarget),
                banner.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                banner.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                banner.heightAnchor.constraint(equalToConstant: 28),
            ])
            topTarget = banner.bottomAnchor
        default:
            break
        }

        if !bridgeExists {
            let msg = NSTextField(labelWithString: "Waiting for bridge binary at app/bridge/.build/regroup-herdr-bridge")
            msg.font = Theme.fontHostMono
            msg.textColor = Theme.textTertiary
            msg.alignment = .center
            msg.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(msg)
            NSLayoutConstraint.activate([
                msg.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
                msg.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            ])
            return wrapper
        }

        if connectivity == .online {
            let termView = surfaceView(for: pane, endpoint: endpoint, bridgeBinaryPath: bridgeBinaryPath)
            termView.removeFromSuperview()
            termView.translatesAutoresizingMaskIntoConstraints = false
            termView.alphaValue = 1.0
            wrapper.addSubview(termView)
            // Reflect active/inactive pane cursor state cleanly (hollow cursor when unfocused)
            termView.setVisualFocus(isFocused)
            NSLayoutConstraint.activate([
                termView.topAnchor.constraint(equalTo: topTarget),
                termView.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                termView.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                termView.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            ])
        } else {
            // Hard-block input when offline — show muted read-only state (never fake-online!)
            let msg = NSTextField(labelWithString: "\(hostAlias) · \(connectivity.displayLabel.lowercased()) · input blocked")
            msg.font = Theme.fontHostMono
            msg.textColor = Theme.textQuaternary
            msg.translatesAutoresizingMaskIntoConstraints = false
            wrapper.addSubview(msg)
            NSLayoutConstraint.activate([
                msg.centerXAnchor.constraint(equalTo: wrapper.centerXAnchor),
                msg.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            ])
        }

        return wrapper
    }

    private func surfaceView(
        for pane: PaneRecord,
        endpoint: EndpointConfig,
        bridgeBinaryPath: String
    ) -> GhosttyTerminalView {
        if let existing = liveSurfaceViews[pane.id] {
            return existing
        }

        let targetID = pane.ref.terminalID ?? pane.ref.paneID ?? ""
        var args = [shellQuote(bridgeBinaryPath), "--pane", shellQuote(targetID)]
        if let sock = endpoint.socketPath, !sock.isEmpty {
            args.append(contentsOf: ["--socket", shellQuote(sock)])
        }
        if let ssh = endpoint.sshTarget, !ssh.isEmpty {
            args.append(contentsOf: ["--ssh", shellQuote(ssh)])
        }
        if let herdrBin = endpoint.herdrBin, !herdrBin.isEmpty {
            args.append(contentsOf: ["--herdr-bin", shellQuote(herdrBin)])
        }
        if case .ownedBySelf = pane.ownership {
            // Normal attach
        } else if case .conflict = pane.bridgeState {
            // Do NOT auto-steal! User must click Take Over explicitly.
        }
        let cmd = args.joined(separator: " ")

        let view = GhosttyTerminalView(
            host: host,
            paneKey: pane.id,
            command: cmd,
            frame: NSRect(x: 0, y: 0, width: 640, height: 420)
        )
        let key = pane.id
        view.onFocusRequested = { [weak self] in
            self?.callbacks.onPaneFocused(key)
        }
        view.onChildExited = { [weak self] code, reason in
            self?.callbacks.onBridgeExited(key, code, reason)
        }
        liveSurfaceViews[key] = view
        return view
    }

    func respawnWithTakeover(
        pane: PaneRecord,
        endpoint: EndpointConfig,
        bridgeBinaryPath: String
    ) {
        if let old = liveSurfaceViews.removeValue(forKey: pane.id) {
            old.tearDown()
            old.removeFromSuperview()
        }
        let targetID = pane.ref.terminalID ?? pane.ref.paneID ?? ""
        var args = [shellQuote(bridgeBinaryPath), "--pane", shellQuote(targetID), "--takeover"]
        if let sock = endpoint.socketPath, !sock.isEmpty {
            args.append(contentsOf: ["--socket", shellQuote(sock)])
        }
        if let ssh = endpoint.sshTarget, !ssh.isEmpty {
            args.append(contentsOf: ["--ssh", shellQuote(ssh)])
        }
        if let herdrBin = endpoint.herdrBin, !herdrBin.isEmpty {
            args.append(contentsOf: ["--herdr-bin", shellQuote(herdrBin)])
        }
        let view = GhosttyTerminalView(
            host: host,
            paneKey: pane.id,
            command: args.joined(separator: " "),
            frame: NSRect(x: 0, y: 0, width: 640, height: 420)
        )
        let key = pane.id
        view.onFocusRequested = { [weak self] in
            self?.callbacks.onPaneFocused(key)
        }
        view.onChildExited = { [weak self] code, reason in
            self?.callbacks.onBridgeExited(key, code, reason)
        }
        liveSurfaceViews[key] = view
        renderedLayoutSignature = ""
    }

    private func makeBanner(text: String, buttonTitle: String, paneKey: String?, isConflict: Bool) -> NSView {
        makeBanner(text: text, buttonTitle: buttonTitle, isConflict: isConflict) { [callbacks] in
            guard let key = paneKey else { return }
            isConflict ? callbacks.onTakeOverPane(key) : callbacks.onReconnectPane(key)
        }
    }

    private func makeBanner(text: String, buttonTitle: String?, isConflict: Bool = false,
                            action: @escaping () -> Void) -> NSView {
        let bar = NSView()
        bar.wantsLayer = true
        bar.layer?.backgroundColor = Theme.bgBannerMuted.cgColor

        let label = NSTextField(labelWithString: text)
        label.font = Theme.fontBanner
        label.textColor = isConflict ? Theme.stateWaiting : Theme.textSecondary
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        let btn = ActionButton(title: buttonTitle ?? "", handler: action)
        btn.isHidden = buttonTitle == nil
        btn.translatesAutoresizingMaskIntoConstraints = false

        let rule = HairlineView(color: Theme.borderHairline)
        rule.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(label)
        bar.addSubview(btn)
        bar.addSubview(rule)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: btn.leadingAnchor, constant: -10),

            btn.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            btn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            rule.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            rule.heightAnchor.constraint(equalToConstant: 1),
        ])
        return bar
    }

    private func makeQuietButton(_ title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.bezelStyle = .rounded
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.backgroundColor = Theme.bgChip.cgColor
        btn.layer?.borderColor = Theme.borderStrong.cgColor
        btn.layer?.borderWidth = 1
        btn.layer?.cornerRadius = 6
        btn.font = Theme.fontTab
        btn.contentTintColor = Theme.textPrimary
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return btn
    }

    @objc private func newTerminalTapped() { callbacks.onNewTabAction() }
    @objc private func showAllTabsTapped() { callbacks.onClearFilterAction() }
    @objc private func retryNowTapped() { callbacks.onRetryConnections() }
    @objc private func showInFinderTapped() { callbacks.onShowConfigInFinder() }

    private func shellQuote(_ s: String) -> String {
        "'\(s.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

@MainActor
private final class CalmHairlineSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 1.0 }
    override var dividerColor: NSColor { Theme.borderHairline }
}

@MainActor
private final class ActionButton: NSButton {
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

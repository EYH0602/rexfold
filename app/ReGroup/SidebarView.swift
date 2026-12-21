import AppKit

// Calm 4-level sidebar: Group -> Project -> Work Root.
// Enforces the Restraint Budget from docs/ui-spec.md:
// at rest, at most 1 leading chevron, 1 label, 1 quiet trailing signal (dot OR collapsed count).

@MainActor
final class SidebarView: NSView {
    struct RowCallbacks {
        var onToggleGroup: (GroupID) -> Void
        var onToggleProjectExpand: (ProjectID) -> Void
        var onSelectProject: (ProjectID) -> Void
        var onSelectWorkRoot: (ProjectID, WorkRootID) -> Void
        var onNewTabForProject: (ProjectID) -> Void
        var onNewTabForWorkRoot: (WorkRootID) -> Void
    }

    private let stackView = NSStackView()
    private let scrollView = NSScrollView()
    private let callbacks: RowCallbacks

    init(callbacks: RowCallbacks) {
        self.callbacks = callbacks
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = Theme.bgSidebar.cgColor

        // Top traffic-lights + brand row (38px matches tab bar for seamless L-frame)
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false

        let brand = NSTextField(labelWithString: "ReGroup")
        brand.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        brand.textColor = Theme.textQuaternary
        brand.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(brand)

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 1
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedContainerView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(stackView)

        scrollView.documentView = docView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let footerBorder = HairlineView(color: Theme.borderHairline)
        footerBorder.translatesAutoresizingMaskIntoConstraints = false

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        let hintLabel = NSTextField(labelWithString: "Quick Switcher")
        hintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = Theme.textQuaternary
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        let hintKey = NSTextField(labelWithString: "⌘K")
        hintKey.font = Theme.fontHostMono
        hintKey.textColor = Theme.textQuaternary
        hintKey.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(hintLabel)
        footer.addSubview(hintKey)

        let rightBorder = HairlineView(color: Theme.borderHairline)
        rightBorder.translatesAutoresizingMaskIntoConstraints = false

        addSubview(header)
        addSubview(scrollView)
        addSubview(footerBorder)
        addSubview(footer)
        addSubview(rightBorder)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: Theme.topBarHeight),

            brand.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
            brand.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: rightBorder.leadingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerBorder.topAnchor),

            footerBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            footerBorder.trailingAnchor.constraint(equalTo: rightBorder.leadingAnchor),
            footerBorder.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footerBorder.heightAnchor.constraint(equalToConstant: 1),

            footer.leadingAnchor.constraint(equalTo: leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: rightBorder.leadingAnchor),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 30),

            hintLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 14),
            hintLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            hintKey.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),
            hintKey.centerYAnchor.constraint(equalTo: footer.centerYAnchor),

            rightBorder.topAnchor.constraint(equalTo: topAnchor),
            rightBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightBorder.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightBorder.widthAnchor.constraint(equalToConstant: 1),

            docView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            stackView.topAnchor.constraint(equalTo: docView.topAnchor, constant: 2),
            stackView.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: 8),
            stackView.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -8),
            stackView.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -14),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func reload(
        config: WorkspaceConfig,
        selectedProjectID: ProjectID?,
        filteredWorkRootID: WorkRootID?,
        tabsByProject: [ProjectID: [TabRecord]],
        connectivityByEndpoint: [EndpointID: ConnectivityState],
        statusByEndpoint: [EndpointID: EndpointStatus]
    ) {
        stackView.arrangedSubviews.forEach { view in
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let sortedGroups = config.groups.sorted { $0.order < $1.order }
        for (idx, group) in sortedGroups.enumerated() {
            if idx > 0 {
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                spacer.heightAnchor.constraint(equalToConstant: 12).isActive = true
                stackView.addArrangedSubview(spacer)
            }

            let projects = config.projects.filter { $0.groupID == group.id }
            let groupRow = SidebarRowView(
                kind: .group,
                title: group.name.uppercased(),
                isSelected: false,
                isCollapsed: group.isCollapsed,
                trailingCount: group.isCollapsed && !projects.isEmpty ? projects.count : nil,
                indicatorMode: .hidden,
                tooltipText: "\(projects.count) project\(projects.count == 1 ? "" : "s")",
                onPrimaryClick: { [weak self] in self?.callbacks.onToggleGroup(group.id) },
                onChevronClick: { [weak self] in self?.callbacks.onToggleGroup(group.id) },
                onAddClick: nil
            )
            addFullWidth(groupRow)

            if group.isCollapsed { continue }

            for project in projects {
                let roots = config.workRoots.filter { $0.projectID == project.id }
                let tabs = tabsByProject[project.id] ?? []
                let rollup = ActivitySnapshot.rollup(tabs.map(\.activity))
                let states = roots.map { connectivityByEndpoint[$0.endpointID] ?? .offline }
                let worst = [ConnectivityState.authFailed, .offline, .reconnecting].first(where: states.contains)
                let isSelected = project.id == selectedProjectID && filteredWorkRootID == nil

                // Collapsed project shows highest-priority dot OR open tab count (never crowded)
                let projectMode: StatusIndicatorView.Mode
                let showCount: Int?
                if let worst, !states.contains(.online) {
                    projectMode = StatusIndicatorView.forRollup(activity: .unknown, isUnseen: false, connectivity: worst)
                    showCount = project.isCollapsed && !tabs.isEmpty ? tabs.count : nil
                } else {
                    projectMode = StatusIndicatorView.forRollup(
                        activity: rollup.state,
                        isUnseen: rollup.isUnseen,
                        connectivity: .online
                    )
                    showCount = project.isCollapsed && !tabs.isEmpty ? tabs.count : nil
                }

                let projectRow = SidebarRowView(
                    kind: .project,
                    title: project.name,
                    isSelected: isSelected,
                    isCollapsed: project.isCollapsed,
                    trailingCount: showCount,
                    indicatorMode: projectMode,
                    tooltipText: "\(tabs.count) tab\(tabs.count == 1 ? "" : "s") across \(roots.count) root\(roots.count == 1 ? "" : "s")",
                    onPrimaryClick: { [weak self] in self?.callbacks.onSelectProject(project.id) },
                    onChevronClick: { [weak self] in self?.callbacks.onToggleProjectExpand(project.id) },
                    onAddClick: { [weak self] in self?.callbacks.onNewTabForProject(project.id) }
                )
                addFullWidth(projectRow)

                if project.isCollapsed { continue }

                for root in roots {
                    let rootTabs = tabs.filter { $0.workRootID == root.id }
                    let rootRollup = ActivitySnapshot.rollup(rootTabs.map(\.activity))
                    let conn = connectivityByEndpoint[root.endpointID] ?? .offline
                    let isRootSelected = root.id == filteredWorkRootID

                    var tipParts = [root.workingDirectory]
                    if let branch = root.branchHint, !branch.isEmpty {
                        tipParts.append("branch: \(branch)")
                    }
                    tipParts.append(statusByEndpoint[root.endpointID]?.detail ?? conn.displayLabel)
                    if conn == .online {
                        tipParts.append("\(rootTabs.count) tab\(rootTabs.count == 1 ? "" : "s")")
                    }

                    let rootMode = StatusIndicatorView.forRollup(
                        activity: rootRollup.state,
                        isUnseen: rootRollup.isUnseen,
                        connectivity: conn
                    )

                    let rootRow = SidebarRowView(
                        kind: .workRoot(offline: conn != .online),
                        title: root.alias,
                        isSelected: isRootSelected,
                        isCollapsed: false,
                        trailingCount: nil,
                        indicatorMode: rootMode,
                        tooltipText: tipParts.joined(separator: "  ·  "),
                        onPrimaryClick: { [weak self] in self?.callbacks.onSelectWorkRoot(project.id, root.id) },
                        onChevronClick: nil,
                        onAddClick: conn == .online ? { [weak self] in self?.callbacks.onNewTabForWorkRoot(root.id) } : nil
                    )
                    addFullWidth(rootRow)
                }
            }
        }
    }

    private func addFullWidth(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
    }
}

private final class FlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class SidebarRowView: NSView {
    enum Kind {
        case group
        case project
        case workRoot(offline: Bool)
    }

    private let kind: Kind
    private let isSelected: Bool
    private var isHovered = false
    private let onPrimaryClick: () -> Void
    private let onChevronClick: (() -> Void)?
    private let onAddClick: (() -> Void)?

    private let addButton = NSButton(title: "+", target: nil, action: nil)
    private let indicator = StatusIndicatorView()
    private let countLabel = NSTextField(labelWithString: "")

    init(
        kind: Kind,
        title: String,
        isSelected: Bool,
        isCollapsed: Bool,
        trailingCount: Int?,
        indicatorMode: StatusIndicatorView.Mode,
        tooltipText: String?,
        onPrimaryClick: @escaping () -> Void,
        onChevronClick: (() -> Void)?,
        onAddClick: (() -> Void)?
    ) {
        self.kind = kind
        self.isSelected = isSelected
        self.onPrimaryClick = onPrimaryClick
        self.onChevronClick = onChevronClick
        self.onAddClick = onAddClick
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = {
            switch kind {
            case .group: return 5
            case .project: return 6
            case .workRoot: return 5
            }
        }()
        layer?.backgroundColor = isSelected ? Theme.bgSelected.cgColor : NSColor.clear.cgColor
        toolTip = tooltipText

        let height: CGFloat
        let leadingPad: CGFloat
        switch kind {
        case .group:
            height = Theme.groupRowHeight
            leadingPad = 8
        case .project:
            height = Theme.projectRowHeight
            leadingPad = 6
        case .workRoot:
            height = Theme.workRootRowHeight
            leadingPad = 26
        }
        heightAnchor.constraint(equalToConstant: height).isActive = true

        let label = NSTextField(labelWithString: title)
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        switch kind {
        case .group:
            label.attributedStringValue = makeAttributedLabel(
                title, font: Theme.fontGroupHeader, color: Theme.textQuaternary, kern: 0.75
            )
        case .project:
            label.font = isSelected ? Theme.fontProjectAct : Theme.fontProject
            label.textColor = isSelected ? Theme.textPrimary : Theme.textSecondary
        case .workRoot(let offline):
            label.font = isSelected ? Theme.fontWorkRootAct : Theme.fontWorkRoot
            label.textColor = isSelected ? Theme.textPrimary : (offline ? Theme.textQuaternary : Theme.textTertiary)
        }

        let chevronBtn: NSButton?
        if let onChevronClick {
            let symbol = isCollapsed ? "▸" : "▾"
            let btn = NSButton(title: symbol, target: nil, action: nil)
            btn.isBordered = false
            btn.font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
            btn.contentTintColor = Theme.textQuaternary
            btn.translatesAutoresizingMaskIntoConstraints = false
            btn.target = self
            btn.action = #selector(chevronTapped)
            _ = onChevronClick
            chevronBtn = btn
        } else {
            chevronBtn = nil
        }

        indicator.mode = indicatorMode
        indicator.translatesAutoresizingMaskIntoConstraints = false

        if let c = trailingCount, c > 0 {
            countLabel.stringValue = "\(c)"
            countLabel.font = Theme.fontCount
            countLabel.textColor = Theme.textQuaternary
            countLabel.alignment = .right
        }
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        addButton.isBordered = false
        addButton.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        addButton.contentTintColor = Theme.textTertiary
        addButton.translatesAutoresizingMaskIntoConstraints = false
        addButton.target = self
        addButton.action = #selector(addTapped)
        addButton.isHidden = true

        if let chevronBtn { addSubview(chevronBtn) }
        addSubview(label)
        addSubview(countLabel)
        addSubview(indicator)
        addSubview(addButton)

        var constraints: [NSLayoutConstraint] = [
            indicator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            indicator.centerYAnchor.constraint(equalTo: centerYAnchor),
            indicator.widthAnchor.constraint(equalToConstant: 14),
            indicator.heightAnchor.constraint(equalToConstant: 14),

            addButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            addButton.widthAnchor.constraint(equalToConstant: 18),
            addButton.heightAnchor.constraint(equalToConstant: 18),

            countLabel.trailingAnchor.constraint(equalTo: indicator.leadingAnchor, constant: indicatorMode == .hidden ? 14 : -4),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -6),
        ]

        if let chevronBtn {
            constraints.append(contentsOf: [
                chevronBtn.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingPad),
                chevronBtn.centerYAnchor.constraint(equalTo: centerYAnchor),
                chevronBtn.widthAnchor.constraint(equalToConstant: 14),
                label.leadingAnchor.constraint(equalTo: chevronBtn.trailingAnchor, constant: 4),
            ])
        } else {
            constraints.append(label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingPad))
        }
        NSLayoutConstraint.activate(constraints)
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
        isHovered = true
        if !isSelected { layer?.backgroundColor = Theme.bgHover.cgColor }
        if onAddClick != nil {
            addButton.isHidden = false
            indicator.isHidden = true
            countLabel.isHidden = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if !isSelected { layer?.backgroundColor = NSColor.clear.cgColor }
        addButton.isHidden = true
        indicator.isHidden = false
        countLabel.isHidden = false
    }

    override func mouseDown(with event: NSEvent) {
        onPrimaryClick()
    }

    @objc private func chevronTapped() {
        onChevronClick?()
    }

    @objc private func addTapped() {
        onAddClick?()
    }
}

import AppKit

// Calm elevated modal sheets obeying docs/ui-spec.md & docs/contracts.md:
// - ⌘T explicit Work Root target picker (never guesses silently on multi-root Project)
// - ⌘W pinned close-target confirmation (immutable PinnedCloseTarget snapshot)
// - ⌘K quick switcher across Groups / Projects / Work Roots / Tabs

@MainActor
enum Modals {
    /// Displays an explicit, calm confirmation sheet for an immutable PinnedCloseTarget.
    /// Confirm always acts on `target.ref`; cancel never dispatches a close call.
    static func showPinnedCloseConfirmation(
        in window: NSWindow,
        target: PinnedCloseTarget,
        onConfirm: @escaping (PinnedCloseTarget) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let scopeLabel = target.scope == .tab ? "tab" : "pane"
        alert.messageText = "Close \(scopeLabel) in \(target.capturedHostAlias) · \(target.capturedWorkRootAlias)?"
        var detail = "Target: \"\(target.capturedTitle)\"\n"
        detail += "Remote ID: \(target.ref.paneID ?? target.ref.tabID ?? target.ref.sessionID)\n\n"
        if target.endpointIsOnline {
            detail += "Confirming terminates the running process inside this \(scopeLabel). Quitting ReGroup only detaches."
        } else {
            detail += "This endpoint is currently offline — closing is blocked so nothing is destroyed."
        }
        alert.informativeText = detail

        let closeBtn = alert.addButton(withTitle: target.scope == .tab ? "Terminate Tab" : "Terminate Pane")
        closeBtn.hasDestructiveAction = true
        closeBtn.isEnabled = target.endpointIsOnline
        alert.addButton(withTitle: "Cancel")

        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn && target.endpointIsOnline {
                onConfirm(target)
            }
        }
    }

    /// Displays explicit ownership takeover confirmation before passing --takeover.
    static func showTakeOverConfirmation(
        in window: NSWindow,
        hostAlias: String,
        paneTitle: String,
        onConfirm: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Take over ownership of \"\(paneTitle)\" on \(hostAlias)?"
        alert.informativeText = "Another client currently controls this terminal. Taking over detaches the other client's input stream without killing the remote process."
        alert.addButton(withTitle: "Take Over Ownership")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                onConfirm()
            }
        }
    }

    /// Shows the keyboard-first Target Picker popover/sheet when pressing ⌘T on an unfiltered multi-root Project.
    static func showWorkRootTargetPicker(
        in window: NSWindow,
        projectName: String,
        roots: [(root: WorkRoot, hostAlias: String, connectivity: ConnectivityState)],
        defaultRootID: WorkRootID?,
        onSelect: @escaping (WorkRootID) -> Void
    ) {
        let vc = TargetPickerViewController(
            title: "New tab in \(projectName)",
            subtitle: "Choose a Work Root — ReGroup never guesses across machines",
            items: roots.map { entry in
                TargetPickerViewController.Item(
                    id: entry.root.id.rawValue,
                    primary: entry.root.alias,
                    secondary: "\(entry.hostAlias)  ·  \(entry.root.workingDirectory)",
                    badge: entry.connectivity == .online ? nil : entry.connectivity.displayLabel,
                    enabled: entry.connectivity == .online
                )
            },
            defaultID: defaultRootID?.rawValue,
            onSelect: { selectedID in
                onSelect(WorkRootID(rawValue: selectedID))
            }
        )
        let panel = NSPanel(contentViewController: vc)
        panel.styleMask = [.titled, .closable]
        panel.title = "New Tab"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = Theme.bgElevated
        window.beginSheet(panel) { _ in }
        vc.dismissHandler = {
            window.endSheet(panel)
        }
    }

    /// Shows ⌘K Quick Switcher across Projects, Work Roots, and open Tabs.
    static func showQuickSwitcher(
        in window: NSWindow,
        entries: [QuickSwitcherEntry],
        onSelect: @escaping (QuickSwitcherEntry) -> Void
    ) {
        let vc = TargetPickerViewController(
            title: "Quick Switcher",
            subtitle: "Jump to any Project, Work Root, or open Tab",
            items: entries.map { e in
                TargetPickerViewController.Item(
                    id: e.id,
                    primary: e.title,
                    secondary: e.subtitle,
                    badge: e.badge,
                    enabled: true
                )
            },
            defaultID: entries.first?.id,
            onSelect: { selectedID in
                if let match = entries.first(where: { $0.id == selectedID }) {
                    onSelect(match)
                }
            }
        )
        let panel = NSPanel(contentViewController: vc)
        panel.styleMask = [.titled, .closable]
        panel.title = "Quick Switcher"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = Theme.bgElevated
        window.beginSheet(panel) { _ in }
        vc.dismissHandler = {
            window.endSheet(panel)
        }
    }
}

struct QuickSwitcherEntry: Sendable {
    enum Target: Sendable {
        case project(ProjectID)
        case workRoot(ProjectID, WorkRootID)
        case tab(ProjectID, String)
    }
    let id: String
    let title: String
    let subtitle: String
    let badge: String?
    let target: Target
}

@MainActor
private final class TargetPickerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    struct Item {
        let id: String
        let primary: String
        let secondary: String
        let badge: String?
        let enabled: Bool
    }

    private let headerTitle: String
    private let headerSubtitle: String
    private let allItems: [Item]
    private var filteredItems: [Item]
    private let defaultID: String?
    private let onSelect: (String) -> Void
    var dismissHandler: (() -> Void)?

    private let searchField = NSSearchField()
    private let tableView = NSTableView()

    init(
        title: String,
        subtitle: String,
        items: [Item],
        defaultID: String?,
        onSelect: @escaping (String) -> Void
    ) {
        self.headerTitle = title
        self.headerSubtitle = subtitle
        self.allItems = items
        self.filteredItems = items
        self.defaultID = defaultID
        self.onSelect = onSelect
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 320))
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.bgElevated.cgColor

        let titleLbl = NSTextField(labelWithString: headerTitle)
        titleLbl.font = Theme.fontSheetTitle
        titleLbl.textColor = Theme.textPrimary
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        let subLbl = NSTextField(labelWithString: headerSubtitle)
        subLbl.font = Theme.fontSheetBody
        subLbl.textColor = Theme.textTertiary
        subLbl.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = "Filter…"
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        col.width = 420
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 44
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(confirmSelection)

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelTapped))
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false

        let openBtn = NSButton(title: "Select", target: self, action: #selector(confirmSelection))
        openBtn.keyEquivalent = "\r"
        openBtn.translatesAutoresizingMaskIntoConstraints = false

        let divider = HairlineView(color: Theme.borderHairline)
        divider.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(titleLbl)
        root.addSubview(subLbl)
        root.addSubview(searchField)
        root.addSubview(scroll)
        root.addSubview(divider)
        root.addSubview(cancelBtn)
        root.addSubview(openBtn)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 460),
            root.heightAnchor.constraint(equalToConstant: 320),

            titleLbl.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            titleLbl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            titleLbl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            subLbl.topAnchor.constraint(equalTo: titleLbl.bottomAnchor, constant: 3),
            subLbl.leadingAnchor.constraint(equalTo: titleLbl.leadingAnchor),
            subLbl.trailingAnchor.constraint(equalTo: titleLbl.trailingAnchor),

            searchField.topAnchor.constraint(equalTo: subLbl.bottomAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: titleLbl.leadingAnchor),
            searchField.trailingAnchor.constraint(equalTo: titleLbl.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: divider.topAnchor, constant: -6),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: openBtn.topAnchor, constant: -10),
            divider.heightAnchor.constraint(equalToConstant: 1),

            openBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            openBtn.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            cancelBtn.trailingAnchor.constraint(equalTo: openBtn.leadingAnchor, constant: -8),
            cancelBtn.centerYAnchor.constraint(equalTo: openBtn.centerYAnchor),
        ])

        self.view = root
        selectDefaultRow()
    }

    private func selectDefaultRow() {
        if let defaultID, let idx = filteredItems.firstIndex(where: { $0.id == defaultID && $0.enabled }) {
            tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        } else if let idx = filteredItems.firstIndex(where: { $0.enabled }) {
            tableView.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            filteredItems = allItems
        } else {
            filteredItems = allItems.filter {
                $0.primary.lowercased().contains(q) || $0.secondary.lowercased().contains(q)
            }
        }
        tableView.reloadData()
        selectDefaultRow()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filteredItems.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let item = filteredItems[row]
        let cell = NSView()
        let p = NSTextField(labelWithString: item.primary)
        p.font = Theme.fontProjectAct
        p.textColor = item.enabled ? Theme.textPrimary : Theme.textQuaternary
        p.translatesAutoresizingMaskIntoConstraints = false

        let s = NSTextField(labelWithString: item.secondary)
        s.font = Theme.fontHostMono
        s.textColor = Theme.textTertiary
        s.lineBreakMode = .byTruncatingMiddle
        s.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(p)
        cell.addSubview(s)

        if let badge = item.badge {
            let b = NSTextField(labelWithString: badge)
            b.font = Theme.fontHostMono
            b.textColor = Theme.stateOffline
            b.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(b)
            NSLayoutConstraint.activate([
                b.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                b.centerYAnchor.constraint(equalTo: p.centerYAnchor),
            ])
        }

        NSLayoutConstraint.activate([
            p.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),
            p.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            p.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -80),
            s.topAnchor.constraint(equalTo: p.bottomAnchor, constant: 2),
            s.leadingAnchor.constraint(equalTo: p.leadingAnchor),
            s.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        filteredItems[row].enabled
    }

    @objc private func confirmSelection() {
        let row = tableView.selectedRow
        guard row >= 0, row < filteredItems.count else { return }
        let item = filteredItems[row]
        guard item.enabled else { return }
        dismissHandler?()
        onSelect(item.id)
    }

    @objc private func cancelTapped() {
        dismissHandler?()
    }
}

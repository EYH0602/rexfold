import AppKit
import Foundation

// Main ReGroup macOS application controller & entry point.
// Wires: Sidebar (4-level) + TabBar (Option A) + PaneContainer (GhosttyKit) +
// Herdr socket backend + live events.subscribe + atomic workspace persistence.

@main
@MainActor
enum ReGroupMain {
    static func main() {
        let initCode = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
        guard initCode == GHOSTTY_SUCCESS else {
            NSLog("[ReGroup] ghostty_init failed with code %d", initCode)
            exit(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = ReGroupAppDelegate()
        app.delegate = delegate
        app.run()
    }
}

#if GHOSTTY_MODULE_libghostty
import libghostty
#else
import GhosttyKit
#endif

@MainActor
final class ReGroupAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var ghosttyHost: GhosttyHost?
    private var window: NSWindow?
    private var sidebarView: SidebarView?
    private var tabBarView: TabBarView?
    private var paneContainer: PaneContainerView?

    private var configStore: ConfigStore!
    private var workspaceConfig: WorkspaceConfig!
    private var clientsByEndpoint: [EndpointID: HerdrSocketClient] = [:]
    private var connectivityByEndpoint: [EndpointID: ConnectivityState] = [:]
    private var snapshotsByEndpoint: [EndpointID: BackendSnapshot] = [:]
    private var tabsByProject: [ProjectID: [TabRecord]] = [:]
    private var seenCompletionSeqByPane: [String: Int] = [:]
    private var bridgeStateByPane: [String: BridgeState] = [:]

    private var selectedProjectID: ProjectID?
    private var filteredWorkRootID: WorkRootID?
    private var activeTabKeyByProject: [ProjectID: String] = [:]
    private var activePaneKeyByTab: [String: String] = [:]
    private var bridgeBinaryPath: String = ""

    private var statusToastTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = parseLaunchArgs()
        let configURL = args.configPath.map { URL(fileURLWithPath: $0) } ?? ConfigStore.defaultConfigURL()
        self.configStore = ConfigStore(fileURL: configURL)
        self.workspaceConfig = configStore.load() ?? ConfigStore.defaultSampleConfig()
        self.selectedProjectID = workspaceConfig.selectedProjectID ?? workspaceConfig.projects.first?.id
        self.bridgeBinaryPath = args.bridgePath ?? Self.resolveDefaultBridgePath()

        guard let host = GhosttyHost.create() else {
            NSLog("[ReGroup] Could not initialize GhosttyKit runtime")
            NSApp.terminate(nil)
            return
        }
        self.ghosttyHost = host

        setupMainMenu()
        buildWindow(host: host)
        setupClients()
        refreshAllEndpoints()
        renderUI()
    }

    private struct LaunchArgs {
        var configPath: String?
        var bridgePath: String?
    }

    private func parseLaunchArgs() -> LaunchArgs {
        var result = LaunchArgs()
        let argv = CommandLine.arguments
        var i = 1
        while i < argv.count {
            switch argv[i] {
            case "--config":
                if i + 1 < argv.count { result.configPath = argv[i + 1]; i += 1 }
            case "--bridge":
                if i + 1 < argv.count { result.bridgePath = argv[i + 1]; i += 1 }
            default:
                break
            }
            i += 1
        }
        return result
    }

    private static func resolveDefaultBridgePath() -> String {
        // Walk up from app bundle or cwd to find app/bridge/.build/regroup-herdr-bridge
        let candidates = [
            "\(FileManager.default.currentDirectoryPath)/app/bridge/.build/regroup-herdr-bridge",
            "\(FileManager.default.currentDirectoryPath)/bridge/.build/regroup-herdr-bridge",
            Bundle.main.bundleURL
                .deletingLastPathComponent() // .build
                .deletingLastPathComponent() // app
                .appendingPathComponent("bridge/.build/regroup-herdr-bridge").path,
        ]
        for c in candidates {
            if FileManager.default.isExecutableFile(atPath: c) {
                return c
            }
        }
        return candidates[0]
    }

    // MARK: - Window & Layout

    private func buildWindow(host: GhosttyHost) {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1260, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "ReGroup"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = Theme.bgCanvas
        win.minSize = NSSize(width: 780, height: 480)
        win.isReleasedWhenClosed = false
        win.delegate = self

        let sidebar = SidebarView(callbacks: .init(
            onToggleGroup: { [weak self] gid in self?.toggleGroup(gid) },
            onToggleProjectExpand: { [weak self] pid in self?.toggleProjectExpand(pid) },
            onSelectProject: { [weak self] pid in self?.selectProject(pid) },
            onSelectWorkRoot: { [weak self] pid, wid in self?.selectWorkRoot(projectID: pid, workRootID: wid) },
            onNewTabForProject: { [weak self] pid in
                self?.selectProject(pid)
                self?.handleNewTabShortcut()
            },
            onNewTabForWorkRoot: { [weak self] wid in self?.createTab(in: wid) }
        ))
        sidebar.translatesAutoresizingMaskIntoConstraints = false

        let tabBar = TabBarView(callbacks: .init(
            onSelectTab: { [weak self] key in self?.selectTab(key) },
            onCloseTabRequested: { [weak self] key in self?.requestCloseTab(tabKey: key) },
            onNewTab: { [weak self] in self?.handleNewTabShortcut() },
            onClearFilter: { [weak self] in self?.clearWorkRootFilter() }
        ))
        tabBar.translatesAutoresizingMaskIntoConstraints = false

        let panes = PaneContainerView(host: host, callbacks: .init(
            onPaneFocused: { [weak self] key in self?.handlePaneFocused(key) },
            onReconnectPane: { [weak self] key in self?.reconnectPane(key) },
            onTakeOverPane: { [weak self] key in self?.requestTakeOver(key) },
            onBridgeExited: { [weak self] key, code, reason in self?.handleBridgeExit(paneKey: key, exitCode: code, reason: reason) },
            onNewTabAction: { [weak self] in self?.handleNewTabShortcut() },
            onClearFilterAction: { [weak self] in self?.clearWorkRootFilter() }
        ))
        panes.translatesAutoresizingMaskIntoConstraints = false

        let rightCol = NSView()
        rightCol.wantsLayer = true
        rightCol.layer?.backgroundColor = Theme.bgCanvas.cgColor
        rightCol.translatesAutoresizingMaskIntoConstraints = false
        rightCol.addSubview(tabBar)
        rightCol.addSubview(panes)

        let root = NSView(frame: win.contentRect(forFrameRect: win.frame))
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.bgCanvas.cgColor
        root.addSubview(sidebar)
        root.addSubview(rightCol)

        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: Theme.sidebarDefaultWidth),

            rightCol.topAnchor.constraint(equalTo: root.topAnchor),
            rightCol.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            rightCol.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rightCol.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            tabBar.topAnchor.constraint(equalTo: rightCol.topAnchor),
            tabBar.leadingAnchor.constraint(equalTo: rightCol.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: rightCol.trailingAnchor),

            panes.topAnchor.constraint(equalTo: tabBar.bottomAnchor),
            panes.leadingAnchor.constraint(equalTo: rightCol.leadingAnchor),
            panes.trailingAnchor.constraint(equalTo: rightCol.trailingAnchor),
            panes.bottomAnchor.constraint(equalTo: rightCol.bottomAnchor),
        ])

        win.contentView = root
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.window = win
        self.sidebarView = sidebar
        self.tabBarView = tabBar
        self.paneContainer = panes
    }

    // MARK: - Main Menu & Keyboard Shortcuts

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About ReGroup", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit ReGroup (Detach Only)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File / Workspace menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "Session")
        let newTab = NSMenuItem(title: "New Tab…", action: #selector(menuNewTab), keyEquivalent: "t")
        newTab.target = self
        fileMenu.addItem(newTab)

        let splitRight = NSMenuItem(title: "Split Pane Right", action: #selector(menuSplitRight), keyEquivalent: "d")
        splitRight.target = self
        fileMenu.addItem(splitRight)

        let splitDown = NSMenuItem(title: "Split Pane Down", action: #selector(menuSplitDown), keyEquivalent: "D")
        splitDown.keyEquivalentModifierMask = [.command, .shift]
        splitDown.target = self
        fileMenu.addItem(splitDown)

        fileMenu.addItem(.separator())
        let quickSwitch = NSMenuItem(title: "Quick Switcher…", action: #selector(menuQuickSwitcher), keyEquivalent: "k")
        quickSwitch.target = self
        fileMenu.addItem(quickSwitch)

        let refresh = NSMenuItem(title: "Refresh Backends", action: #selector(menuRefresh), keyEquivalent: "r")
        refresh.target = self
        fileMenu.addItem(refresh)

        fileMenu.addItem(.separator())
        let closePane = NSMenuItem(title: "Close Pane / Tab…", action: #selector(menuCloseActive), keyEquivalent: "w")
        closePane.target = self
        fileMenu.addItem(closePane)

        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu (Copy / Paste)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(GhosttyTerminalView.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(GhosttyTerminalView.paste(_:)), keyEquivalent: "v")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Tab cycling
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let prevTab = NSMenuItem(title: "Previous Tab", action: #selector(menuPrevTab), keyEquivalent: "[")
        prevTab.keyEquivalentModifierMask = [.command, .shift]
        prevTab.target = self
        viewMenu.addItem(prevTab)
        let nextTab = NSMenuItem(title: "Next Tab", action: #selector(menuNextTab), keyEquivalent: "]")
        nextTab.keyEquivalentModifierMask = [.command, .shift]
        nextTab.target = self
        viewMenu.addItem(nextTab)
        let clearFilter = NSMenuItem(title: "Clear Work Root Filter", action: #selector(menuClearFilter), keyEquivalent: "\u{1b}")
        clearFilter.keyEquivalentModifierMask = []
        viewMenu.addItem(clearFilter)
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Backend Lifecycle & Reconciliation

    private func setupClients() {
        for (_, c) in clientsByEndpoint { c.stopEventStream() }
        clientsByEndpoint.removeAll()

        for ep in workspaceConfig.endpoints {
            if ep.simulatedOffline == true {
                connectivityByEndpoint[ep.id] = .offline
                continue
            }
            let client = HerdrSocketClient(endpoint: ep)
            clientsByEndpoint[ep.id] = client
            connectivityByEndpoint[ep.id] = .reconnecting

            let epID = ep.id
            client.startEventStream(
                onEvent: { [weak self] event in
                    DispatchQueue.main.async {
                        self?.handleBackendEvent(endpointID: epID, event: event)
                    }
                },
                onDisconnect: { [weak self] msg in
                    NSLog("[ReGroup] Endpoint %@ event stream disconnected: %@", epID.rawValue, msg)
                    DispatchQueue.main.async {
                        self?.connectivityByEndpoint[epID] = .offline
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                }
            )
        }
    }

    private func refreshAllEndpoints() {
        for ep in workspaceConfig.endpoints {
            if ep.simulatedOffline == true {
                connectivityByEndpoint[ep.id] = .offline
                continue
            }
            guard let client = clientsByEndpoint[ep.id] else { continue }
            let epID = ep.id
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let snap = try client.fetchSnapshot()
                    DispatchQueue.main.async {
                        self?.snapshotsByEndpoint[epID] = snap
                        self?.connectivityByEndpoint[epID] = .online
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                } catch {
                    DispatchQueue.main.async {
                        self?.connectivityByEndpoint[epID] = .offline
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                }
            }
        }
    }

    private func handleBackendEvent(endpointID: EndpointID, event: BackendEvent) {
        switch event {
        case .snapshotNeeded:
            guard let client = clientsByEndpoint[endpointID] else { return }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                if let snap = try? client.fetchSnapshot() {
                    DispatchQueue.main.async {
                        self?.snapshotsByEndpoint[endpointID] = snap
                        self?.connectivityByEndpoint[endpointID] = .online
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                }
            }
        case .agentStatusChanged(let paneID, let wsID, let status, let agent):
            if var snap = snapshotsByEndpoint[endpointID] {
                if let idx = snap.panes.firstIndex(where: { $0.paneID == paneID && $0.workspaceID == wsID }) {
                    let old = snap.panes[idx]
                    snap.panes[idx] = HerdrPane(
                        paneID: old.paneID, tabID: old.tabID, workspaceID: old.workspaceID,
                        terminalID: old.terminalID, title: old.title, cwd: old.cwd,
                        agent: agent ?? old.agent, agentStatus: status, focused: old.focused,
                        completionSeq: old.completionSeq
                    )
                    snapshotsByEndpoint[endpointID] = snap
                    reconcileAllProjects()
                    renderUI()
                }
            }
        case .agentReleased(let paneID, let wsID):
            handleBackendEvent(
                endpointID: endpointID,
                event: .agentStatusChanged(paneID: paneID, workspaceID: wsID, status: "unknown", agent: nil)
            )
        }
    }

    private func reconcileAllProjects() {
        let epByID = Dictionary(uniqueKeysWithValues: workspaceConfig.endpoints.map { ($0.id, $0) })
        var newTabsByProject: [ProjectID: [TabRecord]] = [:]

        for project in workspaceConfig.projects {
            let roots = workspaceConfig.workRoots.filter { $0.projectID == project.id }
            var discovered: [TabRecord] = []

            for root in roots {
                guard let ep = epByID[root.endpointID] else { continue }
                let conn = connectivityByEndpoint[ep.id] ?? .offline
                guard let snap = snapshotsByEndpoint[ep.id] else {
                    // Retain cached offline tab entry if previously present
                    if let prev = tabsByProject[project.id]?.filter({ $0.workRootID == root.id }) {
                        discovered.append(contentsOf: prev.map { t in
                            var copy = t
                            copy.isReadOnlyOffline = (conn != .online)
                            return copy
                        })
                    }
                    continue
                }

                let wsTabs = snap.tabs.filter { $0.workspaceID == root.remoteSessionID }
                    .sorted { $0.number < $1.number }

                for ht in wsTabs {
                    let hPanes = snap.panes.filter { $0.tabID == ht.tabID && $0.workspaceID == ht.workspaceID }
                    guard !hPanes.isEmpty else { continue }

                    let paneRecords: [PaneRecord] = hPanes.map { hp in
                        let ref = RemoteRef(
                            endpointID: ep.id,
                            backendKind: ep.backendKind,
                            sessionID: hp.workspaceID,
                            tabID: hp.tabID,
                            paneID: hp.paneID,
                            terminalID: hp.terminalID
                        )
                        let seen = seenCompletionSeqByPane[ref.paneKey]
                        let act = mapHerdrAgentStatus(
                            hp.agentStatus,
                            completionSeq: hp.completionSeq,
                            seenSeq: seen,
                            agent: hp.agent
                        )
                        let bState = bridgeStateByPane[ref.paneKey] ?? .idle
                        return PaneRecord(
                            ref: ref,
                            title: hp.title,
                            foregroundProcess: hp.agent,
                            cwd: hp.cwd,
                            agentName: hp.agent,
                            activity: act,
                            ownership: .unknown,
                            bridgeState: bState
                        )
                    }

                    let layout = buildLayoutTree(
                        tabID: ht.tabID,
                        paneRecords: paneRecords,
                        layouts: snap.layouts
                    )
                    let tabRef = RemoteRef(
                        endpointID: ep.id,
                        backendKind: ep.backendKind,
                        sessionID: ht.workspaceID,
                        tabID: ht.tabID,
                        paneID: nil,
                        terminalID: nil
                    )
                    let label = ht.label.isEmpty ? (paneRecords.first?.title ?? ht.tabID) : ht.label
                    discovered.append(TabRecord(
                        ref: tabRef,
                        workRootID: root.id,
                        projectID: project.id,
                        hostAlias: ep.alias,
                        title: label,
                        isCustomTitle: false,
                        panes: paneRecords,
                        layout: layout,
                        isReadOnlyOffline: (conn != .online)
                    ))
                }
            }

            // Order by project-local tabOrder; append newly discovered tabs at the end.
            let orderIndex = Dictionary(
                uniqueKeysWithValues: project.tabOrder.enumerated().map { ($0.element.tabKey, $0.offset) }
            )
            discovered.sort { a, b in
                let ia = orderIndex[a.id] ?? Int.max
                let ib = orderIndex[b.id] ?? Int.max
                if ia != ib { return ia < ib }
                return a.title < b.title
            }
            newTabsByProject[project.id] = discovered

            // Ensure active tab stays valid
            if let cur = activeTabKeyByProject[project.id],
               !discovered.contains(where: { $0.id == cur }) {
                activeTabKeyByProject[project.id] = discovered.first?.id
            } else if activeTabKeyByProject[project.id] == nil {
                activeTabKeyByProject[project.id] = discovered.first?.id
            }
        }

        tabsByProject = newTabsByProject
    }

    private func buildLayoutTree(
        tabID: String,
        paneRecords: [PaneRecord],
        layouts: [HerdrLayout]
    ) -> PaneLayoutNode {
        if paneRecords.count == 1 {
            return .leaf(paneKey: paneRecords[0].id)
        }
        // Build clean horizontal or vertical split from layout coordinates if available
        if let layout = layouts.first(where: { $0.tabID == tabID }), layout.panes.count == paneRecords.count {
            let mapByPaneID = Dictionary(uniqueKeysWithValues: paneRecords.map { ($0.ref.paneID ?? "", $0.id) })
            let sorted = layout.panes.sorted { a, b in
                if abs(a.x - b.x) > 0.01 { return a.x < b.x }
                return a.y < b.y
            }
            let keys = sorted.compactMap { mapByPaneID[$0.paneID] }
            if keys.count == paneRecords.count {
                let isVerticalSplit = Set(layout.panes.map { Int($0.x.rounded()) }).count == 1
                let axis: SplitAxis = isVerticalSplit ? .vertical : .horizontal
                return keys.dropFirst().reduce(PaneLayoutNode.leaf(paneKey: keys[0])) { acc, nextKey in
                    .split(axis: axis, ratio: 0.5, first: acc, second: .leaf(paneKey: nextKey))
                }
            }
        }
        let keys = paneRecords.map(\.id)
        return keys.dropFirst().reduce(PaneLayoutNode.leaf(paneKey: keys[0])) { acc, nextKey in
            .split(axis: .horizontal, ratio: 0.5, first: acc, second: .leaf(paneKey: nextKey))
        }
    }

    // MARK: - Rendering

    private func renderUI() {
        guard let sidebarView, let tabBarView, let paneContainer else { return }
        sidebarView.reload(
            config: workspaceConfig,
            selectedProjectID: selectedProjectID,
            filteredWorkRootID: filteredWorkRootID,
            tabsByProject: tabsByProject,
            connectivityByEndpoint: connectivityByEndpoint
        )

        guard let projectID = selectedProjectID,
              let project = workspaceConfig.projects.first(where: { $0.id == projectID }) else {
            tabBarView.reload(tabs: [], activeTabKey: nil, filterAlias: nil, connectivityByEndpoint: connectivityByEndpoint)
            paneContainer.showEmptyState(title: "No project selected", primaryAction: nil, secondaryAction: nil)
            return
        }

        let allProjectTabs = tabsByProject[projectID] ?? []
        let visibleTabs: [TabRecord]
        let filterAlias: String?
        if let rootID = filteredWorkRootID,
           let root = workspaceConfig.workRoots.first(where: { $0.id == rootID }) {
            visibleTabs = allProjectTabs.filter { $0.workRootID == rootID }
            filterAlias = root.alias
        } else {
            visibleTabs = allProjectTabs
            filterAlias = nil
        }

        let activeKey: String?
        if let cur = activeTabKeyByProject[projectID], visibleTabs.contains(where: { $0.id == cur }) {
            activeKey = cur
        } else {
            activeKey = visibleTabs.first?.id
            if let activeKey { activeTabKeyByProject[projectID] = activeKey }
        }

        tabBarView.reload(
            tabs: visibleTabs,
            activeTabKey: activeKey,
            filterAlias: filterAlias,
            connectivityByEndpoint: connectivityByEndpoint
        )

        let roots = workspaceConfig.workRoots.filter { $0.projectID == projectID }
        if roots.isEmpty {
            paneContainer.showEmptyState(title: "No work roots configured for \(project.name)", primaryAction: nil, secondaryAction: nil)
            return
        }

        guard let activeKey, let activeTab = visibleTabs.first(where: { $0.id == activeKey }),
              let ep = workspaceConfig.endpoints.first(where: { $0.id == activeTab.ref.endpointID }) else {
            if let filterAlias {
                paneContainer.showEmptyState(
                    title: "No open tabs in \(filterAlias)",
                    primaryAction: "New Terminal here",
                    secondaryAction: "Show all project tabs"
                )
            } else {
                paneContainer.showEmptyState(
                    title: "No open tabs in \(project.name)",
                    primaryAction: "New Terminal",
                    secondaryAction: nil
                )
            }
            return
        }

        let activePaneKey = activePaneKeyByTab[activeTab.id] ?? activeTab.panes.first?.id
        if let activePaneKey { activePaneKeyByTab[activeTab.id] = activePaneKey }
        let conn = connectivityByEndpoint[ep.id] ?? .offline

        paneContainer.render(
            tab: activeTab,
            activePaneKey: activePaneKey,
            endpoint: ep,
            connectivity: conn,
            bridgeBinaryPath: bridgeBinaryPath
        )
    }

    // MARK: - Persistence

    private func persistConfig() {
        workspaceConfig.selectedProjectID = selectedProjectID
        do {
            try configStore.save(workspaceConfig)
        } catch {
            NSLog("[ReGroup] Atomic config save failed: %@", error.localizedDescription)
        }
    }

    // MARK: - User Actions

    private func toggleGroup(_ id: GroupID) {
        if let idx = workspaceConfig.groups.firstIndex(where: { $0.id == id }) {
            workspaceConfig.groups[idx].isCollapsed.toggle()
            persistConfig()
            renderUI()
        }
    }

    private func toggleProjectExpand(_ id: ProjectID) {
        if let idx = workspaceConfig.projects.firstIndex(where: { $0.id == id }) {
            workspaceConfig.projects[idx].isCollapsed.toggle()
            persistConfig()
            renderUI()
        }
    }

    private func selectProject(_ id: ProjectID) {
        selectedProjectID = id
        filteredWorkRootID = nil
        persistConfig()
        renderUI()
    }

    private func selectWorkRoot(projectID: ProjectID, workRootID: WorkRootID) {
        if selectedProjectID == projectID && filteredWorkRootID == workRootID {
            filteredWorkRootID = nil
        } else {
            selectedProjectID = projectID
            filteredWorkRootID = workRootID
            if let idx = workspaceConfig.projects.firstIndex(where: { $0.id == projectID }) {
                workspaceConfig.projects[idx].lastSelectedWorkRootID = workRootID
                persistConfig()
            }
        }
        renderUI()
    }

    private func clearWorkRootFilter() {
        guard filteredWorkRootID != nil else { return }
        filteredWorkRootID = nil
        renderUI()
    }

    private func selectTab(_ tabKey: String) {
        guard let projectID = selectedProjectID else { return }
        activeTabKeyByProject[projectID] = tabKey
        // Mark seen completion seq locally (client-side seen state per Herdr Gate 0 lesson)
        if let tab = tabsByProject[projectID]?.first(where: { $0.id == tabKey }) {
            for p in tab.panes {
                if let seq = p.activity.completionSeq {
                    seenCompletionSeqByPane[p.id] = seq
                }
            }
        }
        reconcileAllProjects()
        renderUI()
    }

    private func handlePaneFocused(_ paneKey: String) {
        guard let projectID = selectedProjectID,
              let tabs = tabsByProject[projectID],
              let tab = tabs.first(where: { $0.panes.contains(where: { $0.id == paneKey }) }) else { return }
        activePaneKeyByTab[tab.id] = paneKey
        if let pane = tab.panes.first(where: { $0.id == paneKey }),
           let seq = pane.activity.completionSeq {
            seenCompletionSeqByPane[paneKey] = seq
        }
        renderUI()
    }

    private func handleBridgeExit(paneKey: String, exitCode: UInt32, reason: String?) {
        let msg = reason ?? "exit \(exitCode)"
        NSLog("[ReGroup] Bridge exited on %@ (code=%u, reason=%@)", paneKey, exitCode, msg)
        switch exitCode {
        case 0:
            bridgeStateByPane[paneKey] = .detachedClean
        case 10:
            bridgeStateByPane[paneKey] = .conflict(reason: msg)
        case 11:
            bridgeStateByPane[paneKey] = .closed(reason: msg)
            refreshAllEndpoints()
        case 12:
            bridgeStateByPane[paneKey] = .disconnected(reason: msg)
        case 13:
            bridgeStateByPane[paneKey] = .protocolError(reason: msg)
        default:
            bridgeStateByPane[paneKey] = .disconnected(reason: msg)
        }
        reconcileAllProjects()
        renderUI()
    }

    private func reconnectPane(_ paneKey: String) {
        bridgeStateByPane[paneKey] = .idle
        paneContainer?.reconnectSurface(paneKey: paneKey)
        reconcileAllProjects()
        renderUI()
    }

    private func requestTakeOver(_ paneKey: String) {
        guard let window,
              let found = findPane(byKey: paneKey) else { return }
        Modals.showTakeOverConfirmation(in: window, hostAlias: found.tab.hostAlias, paneTitle: found.pane.title) { [weak self] in
            guard let self,
                  let ep = self.workspaceConfig.endpoints.first(where: { $0.id == found.pane.ref.endpointID }) else { return }
            self.bridgeStateByPane[paneKey] = .attached
            self.paneContainer?.respawnWithTakeover(pane: found.pane, endpoint: ep, bridgeBinaryPath: self.bridgeBinaryPath)
            self.reconcileAllProjects()
            self.renderUI()
        }
    }

    private func findPane(byKey paneKey: String) -> (tab: TabRecord, pane: PaneRecord)? {
        for (_, tabs) in tabsByProject {
            for t in tabs {
                if let p = t.panes.first(where: { $0.id == paneKey }) {
                    return (t, p)
                }
            }
        }
        return nil
    }

    // MARK: - ⌘T New Tab (with Explicit Target Picker on Multi-Root Projects)

    private func handleNewTabShortcut() {
        guard let projectID = selectedProjectID,
              let project = workspaceConfig.projects.first(where: { $0.id == projectID }) else { return }

        if let filterID = filteredWorkRootID {
            createTab(in: filterID)
            return
        }

        let roots = workspaceConfig.workRoots.filter { $0.projectID == projectID }
        if roots.count == 1 {
            createTab(in: roots[0].id)
            return
        }
        guard let window, !roots.isEmpty else { return }

        let pickerItems = roots.map { root in
            let ep = workspaceConfig.endpoints.first(where: { $0.id == root.endpointID })
            let conn = connectivityByEndpoint[root.endpointID] ?? .offline
            return (root: root, hostAlias: ep?.alias ?? root.endpointID.rawValue, connectivity: conn)
        }
        Modals.showWorkRootTargetPicker(
            in: window,
            projectName: project.name,
            roots: pickerItems,
            defaultRootID: project.lastSelectedWorkRootID
        ) { [weak self] chosenRootID in
            self?.createTab(in: chosenRootID)
        }
    }

    private func createTab(in workRootID: WorkRootID) {
        guard let root = workspaceConfig.workRoots.first(where: { $0.id == workRootID }),
              connectivityByEndpoint[root.endpointID] == .online,
              let client = clientsByEndpoint[root.endpointID] else { return }

        let epID = root.endpointID
        let wsID = root.remoteSessionID
        let cwd = root.workingDirectory
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try client.createTab(workspaceID: wsID, label: nil, cwd: cwd)
                let snap = try client.fetchSnapshot()
                DispatchQueue.main.async {
                    self?.snapshotsByEndpoint[epID] = snap
                    self?.reconcileAllProjects()
                    if let newest = self?.tabsByProject[root.projectID]?.last(where: { $0.workRootID == root.id }) {
                        self?.activeTabKeyByProject[root.projectID] = newest.id
                    }
                    self?.renderUI()
                }
            } catch {
                NSLog("[ReGroup] tab.create failed: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - ⌘D / ⌘⇧D Split Pane

    private func splitActivePane(axis: SplitAxis) {
        guard let projectID = selectedProjectID,
              let tabKey = activeTabKeyByProject[projectID],
              let tab = tabsByProject[projectID]?.first(where: { $0.id == tabKey }),
              connectivityByEndpoint[tab.ref.endpointID] == .online,
              let client = clientsByEndpoint[tab.ref.endpointID] else { return }

        let paneKey = activePaneKeyByTab[tabKey] ?? tab.panes.first?.id
        guard let pane = tab.panes.first(where: { $0.id == paneKey }),
              let targetPaneID = pane.ref.paneID else { return }

        let epID = tab.ref.endpointID
        let cwd = pane.cwd
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try client.splitPane(targetPaneID: targetPaneID, axis: axis, cwd: cwd)
                let snap = try client.fetchSnapshot()
                DispatchQueue.main.async {
                    self?.snapshotsByEndpoint[epID] = snap
                    self?.reconcileAllProjects()
                    self?.renderUI()
                }
            } catch {
                NSLog("[ReGroup] pane.split failed: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - ⌘W Pinned Close-Target Confirmation

    private func requestCloseTab(tabKey: String) {
        guard let window,
              let projectID = selectedProjectID,
              let tab = tabsByProject[projectID]?.first(where: { $0.id == tabKey }),
              let root = workspaceConfig.workRoots.first(where: { $0.id == tab.workRootID }) else { return }

        let isOnline = (connectivityByEndpoint[tab.ref.endpointID] ?? .offline) == .online
        let target = PinnedCloseTarget(
            ref: tab.ref,
            workRootID: tab.workRootID,
            projectID: tab.projectID,
            capturedHostAlias: tab.hostAlias,
            capturedWorkRootAlias: root.alias,
            capturedTitle: tab.title,
            capturedAt: Date(),
            scope: .tab,
            endpointIsOnline: isOnline
        )
        presentPinnedClose(in: window, target: target)
    }

    private func requestCloseActivePaneOrTab() {
        guard let window,
              let projectID = selectedProjectID,
              let tabKey = activeTabKeyByProject[projectID],
              let tab = tabsByProject[projectID]?.first(where: { $0.id == tabKey }),
              let root = workspaceConfig.workRoots.first(where: { $0.id == tab.workRootID }) else { return }

        let isOnline = (connectivityByEndpoint[tab.ref.endpointID] ?? .offline) == .online
        if tab.panes.count > 1,
           let paneKey = activePaneKeyByTab[tab.id],
           let pane = tab.panes.first(where: { $0.id == paneKey }) {
            let target = PinnedCloseTarget(
                ref: pane.ref,
                workRootID: tab.workRootID,
                projectID: tab.projectID,
                capturedHostAlias: tab.hostAlias,
                capturedWorkRootAlias: root.alias,
                capturedTitle: pane.title,
                capturedAt: Date(),
                scope: .pane,
                endpointIsOnline: isOnline
            )
            presentPinnedClose(in: window, target: target)
        } else {
            requestCloseTab(tabKey: tab.id)
        }
    }

    private func presentPinnedClose(in window: NSWindow, target: PinnedCloseTarget) {
        Modals.showPinnedCloseConfirmation(in: window, target: target) { [weak self] pinned in
            guard let self else { return }
            // Pre-dispatch re-verification against live snapshot (single-shot, zero auto-retry)
            guard self.connectivityByEndpoint[pinned.ref.endpointID] == .online,
                  let client = self.clientsByEndpoint[pinned.ref.endpointID],
                  let snap = self.snapshotsByEndpoint[pinned.ref.endpointID] else {
                return
            }

            let exists: Bool
            switch pinned.scope {
            case .pane:
                exists = snap.panes.contains { $0.paneID == pinned.ref.paneID && $0.workspaceID == pinned.ref.sessionID }
            case .tab:
                exists = snap.tabs.contains { $0.tabID == pinned.ref.tabID && $0.workspaceID == pinned.ref.sessionID }
            }
            guard exists else { return }

            let epID = pinned.ref.endpointID
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    switch pinned.scope {
                    case .pane:
                        if let pid = pinned.ref.paneID { try client.closePane(paneID: pid) }
                    case .tab:
                        if let tid = pinned.ref.tabID { try client.closeTab(tabID: tid) }
                    }
                    let newSnap = try client.fetchSnapshot()
                    DispatchQueue.main.async {
                        self?.snapshotsByEndpoint[epID] = newSnap
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                } catch {
                    NSLog("[ReGroup] Pinned close failed (no retry): %@", error.localizedDescription)
                }
            }
        }
    }

    // MARK: - ⌘K Quick Switcher

    private func showQuickSwitcher() {
        guard let window else { return }
        var entries: [QuickSwitcherEntry] = []
        for p in workspaceConfig.projects {
            entries.append(QuickSwitcherEntry(
                id: "p:\(p.id.rawValue)",
                title: p.name,
                subtitle: "Project · Option A aggregated tabs",
                badge: "project",
                target: .project(p.id)
            ))
            for r in workspaceConfig.workRoots where r.projectID == p.id {
                let conn = connectivityByEndpoint[r.endpointID] ?? .offline
                entries.append(QuickSwitcherEntry(
                    id: "r:\(r.id.rawValue)",
                    title: r.alias,
                    subtitle: "\(p.name) · \(r.workingDirectory)",
                    badge: conn == .online ? "root" : conn.displayLabel.lowercased(),
                    target: .workRoot(p.id, r.id)
                ))
            }
            for t in tabsByProject[p.id] ?? [] {
                entries.append(QuickSwitcherEntry(
                    id: "t:\(t.id)",
                    title: t.title,
                    subtitle: "\(p.name) · \(t.hostAlias)",
                    badge: t.activity.state == .unknown ? "tab" : t.activity.state.rawValue,
                    target: .tab(p.id, t.id)
                ))
            }
        }
        Modals.showQuickSwitcher(in: window, entries: entries) { [weak self] chosen in
            switch chosen.target {
            case .project(let pid):
                self?.selectProject(pid)
            case .workRoot(let pid, let wid):
                self?.selectWorkRoot(projectID: pid, workRootID: wid)
            case .tab(let pid, let tabKey):
                self?.selectedProjectID = pid
                self?.filteredWorkRootID = nil
                self?.selectTab(tabKey)
            }
        }
    }

    // MARK: - Menu Selectors

    @objc private func menuNewTab() { handleNewTabShortcut() }
    @objc private func menuSplitRight() { splitActivePane(axis: .horizontal) }
    @objc private func menuSplitDown() { splitActivePane(axis: .vertical) }
    @objc private func menuQuickSwitcher() { showQuickSwitcher() }
    @objc private func menuRefresh() { setupClients(); refreshAllEndpoints() }
    @objc private func menuCloseActive() { requestCloseActivePaneOrTab() }
    @objc private func menuClearFilter() { clearWorkRootFilter() }
    @objc private func menuPrevTab() { cycleTab(delta: -1) }
    @objc private func menuNextTab() { cycleTab(delta: 1) }

    private func cycleTab(delta: Int) {
        guard let pid = selectedProjectID,
              let all = tabsByProject[pid], !all.isEmpty else { return }
        let visible = filteredWorkRootID.map { fid in all.filter { $0.workRootID == fid } } ?? all
        guard !visible.isEmpty else { return }
        let curIdx = visible.firstIndex(where: { $0.id == activeTabKeyByProject[pid] }) ?? 0
        let nextIdx = (curIdx + delta + visible.count) % visible.count
        selectTab(visible[nextIdx].id)
    }

    // MARK: - App Lifecycle (Detach Only on Quit!)

    func applicationDidBecomeActive(_ notification: Notification) {
        ghosttyHost?.setActive(true)
    }

    func applicationDidResignActive(_ notification: Notification) {
        ghosttyHost?.setActive(false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        for (_, c) in clientsByEndpoint { c.stopEventStream() }
        paneContainer?.tearDownAllSurfaces()
    }
}

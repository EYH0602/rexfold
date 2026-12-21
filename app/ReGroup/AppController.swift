import AppKit
import Foundation

#if GHOSTTY_MODULE_libghostty
import libghostty
#else
import GhosttyKit
#endif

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

@MainActor
final class ReGroupAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var ghosttyHost: GhosttyHost?
    var window: NSWindow?
    var sidebarView: SidebarView?
    var tabBarView: TabBarView?
    var paneContainer: PaneContainerView?

    var configStore: ConfigStore!
    var workspaceConfig: WorkspaceConfig!
    /// Why workspace.json could not be loaded; `workspaceConfig` is then empty.
    var configProblem: ConfigProblem?
    var clientsByEndpoint: [EndpointID: HerdrSocketClient] = [:]
    var forwardersByEndpoint: [EndpointID: SSHForwarder] = [:]
    var connectivityByEndpoint: [EndpointID: ConnectivityState] = [:] {
        didSet { connectivityDidChange(from: oldValue) }
    }
    /// Endpoints that began connecting within the grace period, with the state shown until it ends.
    var settlingByEndpoint: [EndpointID: (from: ConnectivityState, timer: DispatchWorkItem)] = [:]
    /// Short reason of each endpoint's last failure; cleared when it comes online.
    var failureReasonByEndpoint: [EndpointID: String] = [:]
    var snapshotsByEndpoint: [EndpointID: BackendSnapshot] = [:]
    var tabsByProject: [ProjectID: [TabRecord]] = [:]
    var seenCompletionSeqByPane: [String: Int] = [:]
    var bridgeStateByPane: [String: BridgeState] = [:]

    var selectedProjectID: ProjectID?
    var filteredWorkRootID: WorkRootID?
    var activeTabKeyByProject: [ProjectID: String] = [:]
    /// Tabs remembered from the last launch whose endpoint has not reported yet.
    var pendingRestoreTabKeyByProject: [ProjectID: String] = [:]
    var activePaneKeyByTab: [String: String] = [:]
    var bridgeBinaryPath: String = ""

    var statusToastTimer: Timer?
    var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Treat SIGTERM like ⌘Q so applicationWillTerminate stops ssh forwards and bridges.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { NSApp.terminate(nil) }
        term.resume()
        sigtermSource = term

        let args = parseLaunchArgs()
        let configURL = args.configPath.map { URL(fileURLWithPath: $0) } ?? ConfigStore.defaultConfigURL()
        self.configStore = ConfigStore(fileURL: configURL)
        loadConfig()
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

    /// Loads workspace.json into the app state. If it cannot be used, the state stays empty: nothing to
    /// connect to, and no menu action has a target.
    func loadConfig() {
        configProblem = nil
        switch configStore.load() {
        case .missing:
            workspaceConfig = ConfigStore.defaultSampleConfig()
        case .loaded(let config):
            workspaceConfig = config
        case .failed(let problem):
            NSLog("[ReGroup] Could not load %@: %@", configStore.fileURL.path, problem.localizedDescription)
            configProblem = problem
            workspaceConfig = .empty
        }
        selectedProjectID = workspaceConfig.selectedProjectID ?? workspaceConfig.projects.first?.id
        for p in workspaceConfig.projects {
            guard let key = p.lastActiveTabKey else { continue }
            activeTabKeyByProject[p.id] = key
            pendingRestoreTabKeyByProject[p.id] = key
        }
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
            onMoveTab: { [weak self] key, target in self?.moveTab(key, before: target) },
            onNewTab: { [weak self] in self?.handleNewTabShortcut() },
            onClearFilter: { [weak self] in self?.clearWorkRootFilter() }
        ))
        tabBar.translatesAutoresizingMaskIntoConstraints = false

        let panes = PaneContainerView(host: host, callbacks: .init(
            onPaneFocused: { [weak self] key in self?.handlePaneFocused(key) },
            onReconnectPane: { [weak self] key in self?.reconnectPane(key) },
            onTakeOverPane: { [weak self] key in self?.requestTakeOver(key) },
            onBridgeExited: { [weak self] key, code, reason in self?.handleBridgeExit(paneKey: key, exitCode: code, reason: reason) },
            onRetryConnections: { [weak self] in self?.retryConnections() },
            onShowConfigInFinder: { [weak self] in
                guard let url = self?.configStore.fileURL else { return }
                NSWorkspace.shared.activateFileViewerSelecting([url])
            },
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
        for (_, f) in forwardersByEndpoint { f.stop() }
    }
}

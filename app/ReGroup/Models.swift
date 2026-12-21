import Foundation

// Backend-agnostic domain contracts matching docs/contracts.md.
// ReGroup persists ONLY organizational metadata (no scrollback, keystrokes, or credentials).

// MARK: - Immutable Local IDs

struct GroupID: RawRepresentable, Hashable, Codable, Sendable { let rawValue: String }
struct ProjectID: RawRepresentable, Hashable, Codable, Sendable { let rawValue: String }
struct WorkRootID: RawRepresentable, Hashable, Codable, Sendable { let rawValue: String }
struct EndpointID: RawRepresentable, Hashable, Codable, Sendable { let rawValue: String }

enum BackendKind: String, Codable, Sendable {
    case herdr
    case rex
}

struct RemoteRef: Hashable, Codable, Sendable {
    let endpointID: EndpointID
    let backendKind: BackendKind
    let sessionID: String      // Herdr workspace_id (or session name scope)
    let tabID: String?         // Herdr tab_id
    let paneID: String?        // Herdr pane_id
    let terminalID: String?    // Herdr stable terminal_id (preferred for stream attach)

    var tabKey: String {
        "\(endpointID.rawValue)|\(sessionID)|\(tabID ?? "")"
    }

    var paneKey: String {
        "\(endpointID.rawValue)|\(sessionID)|\(tabID ?? "")|\(paneID ?? terminalID ?? "")"
    }
}

// MARK: - Orthogonal Connectivity & Activity Enums

enum ConnectivityState: String, Codable, Sendable {
    case online
    case reconnecting
    case offline
    case authFailed

    var displayLabel: String {
        switch self {
        case .online: return "Online"
        case .reconnecting: return "Connecting"
        case .offline: return "Offline"
        case .authFailed: return "Sign-in failed"
        }
    }
}

enum ActivityState: String, Codable, Sendable {
    case working
    case waiting
    case blocked
    case completed
    case stale
    case unknown

    /// Precedence matching docs/contracts.md §8.4 (higher = wins rollup).
    func precedence(isUnseen: Bool) -> Int {
        switch self {
        case .blocked: return 5
        case .waiting: return 4
        case .working: return 3
        case .completed: return isUnseen ? 2 : 0
        case .stale: return 1
        case .unknown: return 0
        }
    }

    var displayLabel: String {
        switch self {
        case .working: return "Working"
        case .waiting: return "Waiting"
        case .blocked: return "Blocked"
        case .completed: return "Completed"
        case .stale: return "Stale"
        case .unknown: return "Idle"
        }
    }
}

enum ActivitySource: String, Codable, Sendable {
    case selfReported
    case backendDerived
    case heuristic
    case manual
}

struct ActivitySnapshot: Equatable, Codable, Sendable {
    var state: ActivityState
    var source: ActivitySource
    var isUnseen: Bool
    var updatedAt: Date
    var lastHeartbeatAt: Date?
    var summary: String?
    var completionSeq: Int?

    static let unknown = ActivitySnapshot(
        state: .unknown,
        source: .backendDerived,
        isUnseen: false,
        updatedAt: Date(),
        lastHeartbeatAt: nil,
        summary: nil,
        completionSeq: nil
    )

    static func rollup(_ snapshots: [ActivitySnapshot]) -> ActivitySnapshot {
        var best = ActivitySnapshot(
            state: .unknown,
            source: .backendDerived,
            isUnseen: false,
            updatedAt: .distantPast,
            lastHeartbeatAt: nil,
            summary: nil,
            completionSeq: nil
        )
        for snap in snapshots {
            let p = snap.state.precedence(isUnseen: snap.isUnseen)
            let bp = best.state.precedence(isUnseen: best.isUnseen)
            if p > bp || (p == bp && snap.updatedAt > best.updatedAt) {
                best = snap
            }
        }
        return best
    }
}

enum OwnershipState: Equatable, Sendable {
    case ownedBySelf
    case sharedAttach
    case ownedByOther(clientHint: String?)
    case unowned
    case unknown
}

// MARK: - Persisted Workspace Organization

struct EndpointConfig: Identifiable, Codable, Sendable {
    let id: EndpointID
    var alias: String
    var backendKind: BackendKind
    var socketPath: String?
    var sshTarget: String?     // nil for local Unix socket
    var sessionName: String?
    var herdrBin: String?
    var simulatedOffline: Bool? // optional demo/sandbox toggle
    /// Remote Herdr socket for sshTarget endpoints; nil = discover via `herdr session list --json`.
    var remoteSocketPath: String? = nil
}

struct Group: Identifiable, Codable, Sendable {
    let id: GroupID
    var name: String
    var order: Int
    var isCollapsed: Bool
}

struct Project: Identifiable, Codable, Sendable {
    let id: ProjectID
    var groupID: GroupID
    var name: String
    var isCollapsed: Bool
    var tabOrder: [RemoteRef]
    var lastSelectedWorkRootID: WorkRootID?
    /// Tab key the user last selected in this project; restored on launch.
    var lastActiveTabKey: String? = nil
}

struct WorkRoot: Identifiable, Codable, Sendable {
    let id: WorkRootID
    let projectID: ProjectID
    var alias: String
    var endpointID: EndpointID
    var remoteSessionID: String   // Herdr workspace_id (matched stably)
    var workingDirectory: String
    var branchHint: String?
}

struct WorkspaceConfig: Codable, Sendable {
    var version: Int = 1
    var endpoints: [EndpointConfig]
    var groups: [Group]
    var projects: [Project]
    var workRoots: [WorkRoot]
    var selectedProjectID: ProjectID?
}

// MARK: - Live Runtime State (Not Persisted)

enum SplitAxis: String, Codable, Sendable {
    case horizontal // left | right (⌘D)
    case vertical   // top / bottom (⌘⇧D)
}

indirect enum PaneLayoutNode: Equatable, Sendable {
    case leaf(paneKey: String)
    case split(axis: SplitAxis, ratio: Double, first: PaneLayoutNode, second: PaneLayoutNode)

    func replacingLeaf(_ targetKey: String, with node: PaneLayoutNode) -> PaneLayoutNode {
        switch self {
        case .leaf(let key):
            return key == targetKey ? node : self
        case .split(let axis, let ratio, let first, let second):
            return .split(
                axis: axis,
                ratio: ratio,
                first: first.replacingLeaf(targetKey, with: node),
                second: second.replacingLeaf(targetKey, with: node)
            )
        }
    }

    func allPaneKeys() -> [String] {
        switch self {
        case .leaf(let key): return [key]
        case .split(_, _, let a, let b): return a.allPaneKeys() + b.allPaneKeys()
        }
    }

    func removingLeaf(_ targetKey: String) -> PaneLayoutNode? {
        switch self {
        case .leaf(let key):
            return key == targetKey ? nil : self
        case .split(let axis, let ratio, let first, let second):
            let newFirst = first.removingLeaf(targetKey)
            let newSecond = second.removingLeaf(targetKey)
            switch (newFirst, newSecond) {
            case (nil, nil): return nil
            case (let f?, nil): return f
            case (nil, let s?): return s
            case (let f?, let s?): return .split(axis: axis, ratio: ratio, first: f, second: s)
            }
        }
    }
}

struct PaneRecord: Identifiable, Sendable {
    let ref: RemoteRef
    var id: String { ref.paneKey }
    var title: String
    var foregroundProcess: String?
    var cwd: String?
    var agentName: String?
    var activity: ActivitySnapshot
    var ownership: OwnershipState
    var bridgeState: BridgeState = .idle
}

enum BridgeState: Equatable, Sendable {
    case idle
    case attached
    case detachedClean
    case conflict(reason: String)      // exit code 10
    case closed(reason: String)        // exit code 11
    case disconnected(reason: String)  // exit code 12
    case protocolError(reason: String) // exit code 13
    case missingBridge(path: String)
}

struct TabRecord: Identifiable, Sendable {
    let ref: RemoteRef
    var id: String { ref.tabKey }
    let workRootID: WorkRootID
    let projectID: ProjectID
    var hostAlias: String
    var title: String
    var isCustomTitle: Bool
    var panes: [PaneRecord]
    var layout: PaneLayoutNode
    var isReadOnlyOffline: Bool

    var activity: ActivitySnapshot {
        ActivitySnapshot.rollup(panes.map(\.activity))
    }
}

// MARK: - Pinned Close Target (Safety Invariant per docs/contracts.md §4)

enum CloseScope: String, Sendable {
    case pane
    case tab
}

struct PinnedCloseTarget: Equatable, Sendable {
    let ref: RemoteRef
    let workRootID: WorkRootID
    let projectID: ProjectID
    let capturedHostAlias: String
    let capturedWorkRootAlias: String
    let capturedTitle: String
    let capturedAt: Date
    let scope: CloseScope
    let endpointIsOnline: Bool
}

// MARK: - Atomic Local JSON Store

@MainActor
final class ConfigStore {
    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() -> WorkspaceConfig? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        return try? decoder.decode(WorkspaceConfig.self, from: data)
    }

    func save(_ config: WorkspaceConfig) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)

        let tmpURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)")
        try data.write(to: tmpURL, options: .atomic)
        // Atomic replace preserving prior file on error
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmpURL)
    }

    static func defaultConfigURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("ReGroup/workspace.json")
    }

    static func defaultSampleConfig() -> WorkspaceConfig {
        let localEp = EndpointID(rawValue: "ep_local")
        let grpARA = GroupID(rawValue: "grp_ara")
        let grpMisc = GroupID(rawValue: "grp_misc")
        let prjRegroup = ProjectID(rawValue: "prj_regroup")
        let prjNotes = ProjectID(rawValue: "prj_notes")
        let wrLocal = WorkRootID(rawValue: "wr_local_regroup")
        let wrNotes = WorkRootID(rawValue: "wr_local_notes")

        return WorkspaceConfig(
            version: 1,
            endpoints: [
                EndpointConfig(
                    id: localEp,
                    alias: "mac",
                    backendKind: .herdr,
                    socketPath: nil,
                    sshTarget: nil,
                    sessionName: nil,
                    herdrBin: "/Users/yfhe/.local/bin/herdr",
                    simulatedOffline: false
                ),
            ],
            groups: [
                Group(id: grpARA, name: "Workspace", order: 0, isCollapsed: false),
                Group(id: grpMisc, name: "misc", order: 1, isCollapsed: false),
            ],
            projects: [
                Project(id: prjRegroup, groupID: grpARA, name: "ReGroup", isCollapsed: false, tabOrder: [], lastSelectedWorkRootID: wrLocal),
                Project(id: prjNotes, groupID: grpMisc, name: "scratch", isCollapsed: false, tabOrder: [], lastSelectedWorkRootID: wrNotes),
            ],
            workRoots: [
                WorkRoot(
                    id: wrLocal,
                    projectID: prjRegroup,
                    alias: "mac · ReGroup",
                    endpointID: localEp,
                    remoteSessionID: "w1",
                    workingDirectory: FileManager.default.currentDirectoryPath,
                    branchHint: "main"
                ),
                WorkRoot(
                    id: wrNotes,
                    projectID: prjNotes,
                    alias: "mac · scratch",
                    endpointID: localEp,
                    remoteSessionID: "w2",
                    workingDirectory: "/tmp",
                    branchHint: nil
                ),
            ],
            selectedProjectID: prjRegroup
        )
    }
}

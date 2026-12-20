import Darwin
import Foundation

// Thin backend adapter targeting Herdr 0.9.5 (protocol 22) over AF_UNIX NDJSON.
// Zero external local relay daemon: connects directly from inside ReGroup.

struct BackendSnapshot: Sendable {
    var workspaces: [HerdrWorkspace]
    var tabs: [HerdrTab]
    var panes: [HerdrPane]
    var layouts: [HerdrLayout]
}

struct HerdrWorkspace: Sendable {
    let workspaceID: String
    let label: String
    let agentStatus: String
}

struct HerdrTab: Sendable {
    let tabID: String
    let workspaceID: String
    let label: String
    let number: Int
    let agentStatus: String
    let focused: Bool
}

struct HerdrPane: Sendable {
    let paneID: String
    let tabID: String
    let workspaceID: String
    let terminalID: String
    let title: String
    let cwd: String?
    let agent: String?
    let agentStatus: String
    let focused: Bool
    let completionSeq: Int?
}

struct HerdrLayout: Sendable {
    let tabID: String
    let workspaceID: String
    let panes: [HerdrLayoutPane]
}

struct HerdrLayoutPane: Sendable {
    let paneID: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

enum BackendEvent: Sendable {
    case snapshotNeeded
    case agentStatusChanged(paneID: String, workspaceID: String, status: String, agent: String?)
    case agentReleased(paneID: String, workspaceID: String)
}

enum BackendError: Error, LocalizedError, Sendable {
    case missingSocketPath
    case socketConnectFailed(errno: Int32, path: String)
    case writeFailed(errno: Int32)
    case closed
    case invalidJSON
    case rpcError(String)
    case simulatedOffline

    var errorDescription: String? {
        switch self {
        case .missingSocketPath: return "No Unix socket configured for this endpoint."
        case .socketConnectFailed(let e, let p): return "Cannot connect to socket \(p) (errno \(e))."
        case .writeFailed(let e): return "Socket write failed (errno \(e))."
        case .closed: return "Backend socket closed."
        case .invalidJSON: return "Invalid JSON response from backend."
        case .rpcError(let msg): return msg
        case .simulatedOffline: return "Endpoint is offline (simulated)."
        }
    }
}

func mapHerdrAgentStatus(_ raw: String, completionSeq: Int? = nil, seenSeq: Int? = nil, agent: String? = nil) -> ActivitySnapshot {
    let lower = raw.lowercased()
    let state: ActivityState
    var unseen = false
    switch lower {
    case "working":
        state = .working
    case "blocked":
        state = .blocked
        unseen = true
    case "waiting":
        state = .waiting
        unseen = true
    case "done":
        state = .completed
        if let seq = completionSeq, let seen = seenSeq {
            unseen = seq > seen
        } else {
            unseen = true
        }
    default:
        state = .unknown
    }
    return ActivitySnapshot(
        state: state,
        source: agent != nil ? .selfReported : .backendDerived,
        isUnseen: unseen,
        updatedAt: Date(),
        lastHeartbeatAt: Date(),
        summary: agent.map { "\($0) · \(state.displayLabel.lowercased())" },
        completionSeq: completionSeq
    )
}

// MARK: - Low-level AF_UNIX NDJSON Client

final class HerdrSocketClient: @unchecked Sendable {
    let endpoint: EndpointConfig
    private var eventFD: Int32 = -1
    private var eventStop = false
    private let stateLock = NSLock()

    init(endpoint: EndpointConfig) {
        self.endpoint = endpoint
    }

    deinit {
        stopEventStream()
    }

    var resolvedSocketPath: String? {
        if let explicit = endpoint.socketPath, !explicit.isEmpty {
            return explicit
        }
        if endpoint.sshTarget != nil {
            return nil
        }
        let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
            ?? "\(NSHomeDirectory())/.config"
        // Herdr's default session lives at the config root; named sessions under sessions/<name>/.
        let candidate: String
        if let session = endpoint.sessionName, !session.isEmpty, session != "default" {
            candidate = "\(xdg)/herdr/sessions/\(session)/herdr.sock"
        } else {
            candidate = "\(xdg)/herdr/herdr.sock"
        }
        return FileManager.default.fileExists(atPath: candidate) ? candidate : nil
    }

    private func connectUnixSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw BackendError.socketConnectFailed(errno: errno, path: path)
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw BackendError.socketConnectFailed(errno: ENAMETOOLONG, path: path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
        }
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw BackendError.socketConnectFailed(errno: err, path: path)
        }
        // Set 5-second read timeout for synchronous RPC calls
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func sendAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BackendError.writeFailed(errno: errno)
                }
                sent += n
            }
        }
    }

    private func readLine(fd: Int32) throws -> Data {
        var result = Data()
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n == 0 {
                if result.isEmpty { throw BackendError.closed }
                return result
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw BackendError.closed
            }
            if byte == 0x0A { // '\n'
                return result
            }
            result.append(byte)
        }
    }

    func callRPC(method: String, params: [String: Any] = [:]) throws -> [String: Any] {
        if endpoint.simulatedOffline == true {
            throw BackendError.simulatedOffline
        }
        guard let path = resolvedSocketPath else {
            throw BackendError.missingSocketPath
        }
        let fd = try connectUnixSocket(path: path)
        defer { Darwin.close(fd) }

        let reqID = "rg-\(UUID().uuidString.prefix(8))"
        let payload: [String: Any] = [
            "id": reqID,
            "method": method,
            "params": params,
        ]
        var line = try JSONSerialization.data(withJSONObject: payload)
        line.append(0x0A)
        try sendAll(fd: fd, data: line)

        let respData = try readLine(fd: fd)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw BackendError.invalidJSON
        }
        if let err = obj["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "RPC error"
            throw BackendError.rpcError(msg)
        }
        if let result = obj["result"] as? [String: Any] {
            return result
        }
        return obj
    }

    // MARK: - High-level Herdr Operations

    func fetchSnapshot() throws -> BackendSnapshot {
        let res = try callRPC(method: "session.snapshot")
        let snap = (res["snapshot"] as? [String: Any]) ?? res

        var workspaces: [HerdrWorkspace] = []
        if let rawWS = snap["workspaces"] as? [[String: Any]] {
            for w in rawWS {
                guard let id = w["workspace_id"] as? String else { continue }
                workspaces.append(HerdrWorkspace(
                    workspaceID: id,
                    label: (w["label"] as? String) ?? id,
                    agentStatus: (w["agent_status"] as? String) ?? "unknown"
                ))
            }
        }

        var tabs: [HerdrTab] = []
        if let rawTabs = snap["tabs"] as? [[String: Any]] {
            for t in rawTabs {
                guard let tid = t["tab_id"] as? String,
                      let wid = t["workspace_id"] as? String else { continue }
                tabs.append(HerdrTab(
                    tabID: tid,
                    workspaceID: wid,
                    label: (t["label"] as? String) ?? tid,
                    number: (t["number"] as? Int) ?? 0,
                    agentStatus: (t["agent_status"] as? String) ?? "unknown",
                    focused: (t["focused"] as? Bool) ?? false
                ))
            }
        }

        var panes: [HerdrPane] = []
        if let rawPanes = snap["panes"] as? [[String: Any]] {
            for p in rawPanes {
                guard let pid = p["pane_id"] as? String,
                      let tid = p["tab_id"] as? String,
                      let wid = p["workspace_id"] as? String,
                      let termID = p["terminal_id"] as? String else { continue }
                let title = (p["label"] as? String)
                    ?? (p["terminal_title_stripped"] as? String)
                    ?? (p["title"] as? String)
                    ?? pid
                panes.append(HerdrPane(
                    paneID: pid,
                    tabID: tid,
                    workspaceID: wid,
                    terminalID: termID,
                    title: title.isEmpty ? pid : title,
                    cwd: (p["foreground_cwd"] as? String) ?? (p["cwd"] as? String),
                    agent: (p["display_agent"] as? String) ?? (p["agent"] as? String),
                    agentStatus: (p["agent_status"] as? String) ?? "unknown",
                    focused: (p["focused"] as? Bool) ?? false,
                    completionSeq: p["completion_seq"] as? Int
                ))
            }
        }

        var layouts: [HerdrLayout] = []
        if let rawLayouts = snap["layouts"] as? [[String: Any]] {
            for l in rawLayouts {
                guard let tid = l["tab_id"] as? String,
                      let wid = l["workspace_id"] as? String else { continue }
                var lp: [HerdrLayoutPane] = []
                if let rawLP = l["panes"] as? [[String: Any]] {
                    for item in rawLP {
                        guard let pid = item["pane_id"] as? String else { continue }
                        let rect = (item["rect"] as? [String: Any]) ?? item
                        lp.append(HerdrLayoutPane(
                            paneID: pid,
                            x: (rect["x"] as? NSNumber)?.doubleValue ?? 0,
                            y: (rect["y"] as? NSNumber)?.doubleValue ?? 0,
                            width: (rect["width"] as? NSNumber)?.doubleValue ?? 1,
                            height: (rect["height"] as? NSNumber)?.doubleValue ?? 1
                        ))
                    }
                }
                layouts.append(HerdrLayout(tabID: tid, workspaceID: wid, panes: lp))
            }
        }

        return BackendSnapshot(workspaces: workspaces, tabs: tabs, panes: panes, layouts: layouts)
    }

    func createTab(workspaceID: String, label: String?, cwd: String?) throws -> [String: Any] {
        var params: [String: Any] = ["workspace_id": workspaceID, "focus": false]
        if let label, !label.isEmpty { params["label"] = label }
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        return try callRPC(method: "tab.create", params: params)
    }

    /// Extracts the new tab ID from a `tab.create` result (`{"tab": {"tab_id": ...}}` in Herdr 0.9.5).
    static func createdTabID(from result: [String: Any]) -> String? {
        (result["tab"] as? [String: Any])?["tab_id"] as? String
    }

    func splitPane(targetPaneID: String, axis: SplitAxis, cwd: String?) throws -> [String: Any] {
        var params: [String: Any] = [
            "target_pane_id": targetPaneID,
            "direction": axis == .horizontal ? "right" : "down",
            "focus": false,
        ]
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        return try callRPC(method: "pane.split", params: params)
    }

    func closePane(paneID: String) throws {
        _ = try callRPC(method: "pane.close", params: ["pane_id": paneID])
    }

    func closeTab(tabID: String) throws {
        _ = try callRPC(method: "tab.close", params: ["tab_id": tabID])
    }

    // MARK: - Live Event Subscription

    func startEventStream(
        onEvent: @escaping @Sendable (BackendEvent) -> Void,
        onDisconnect: @escaping @Sendable (String) -> Void
    ) {
        stopEventStream()
        guard endpoint.simulatedOffline != true, let path = resolvedSocketPath else {
            return
        }

        stateLock.lock()
        eventStop = false
        stateLock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            do {
                let fd = try self.connectUnixSocket(path: path)
                // Remove read timeout for long-lived subscription stream
                var tv = timeval(tv_sec: 0, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                self.stateLock.lock()
                if self.eventStop {
                    self.stateLock.unlock()
                    Darwin.close(fd)
                    return
                }
                self.eventFD = fd
                self.stateLock.unlock()

                let subTypes = [
                    "workspace.created", "workspace.closed", "workspace.renamed",
                    "tab.created", "tab.closed", "tab.renamed", "tab.focused",
                    "pane.created", "pane.closed", "pane.updated", "pane.moved",
                    "pane.exited", "pane.agent_detected", "layout.updated",
                ]
                let subPayload: [String: Any] = [
                    "id": "rg-ev",
                    "method": "events.subscribe",
                    "params": ["subscriptions": subTypes.map { ["type": $0] }],
                ]
                var line = try JSONSerialization.data(withJSONObject: subPayload)
                line.append(0x0A)
                try self.sendAll(fd: fd, data: line)

                while true {
                    self.stateLock.lock()
                    let stopped = self.eventStop
                    self.stateLock.unlock()
                    if stopped { break }

                    let evData = try self.readLine(fd: fd)
                    guard let obj = try? JSONSerialization.jsonObject(with: evData) as? [String: Any] else {
                        continue
                    }
                    if let err = obj["error"] as? [String: Any] {
                        let msg = (err["message"] as? String) ?? "subscription error"
                        NSLog("[ReGroup] events.subscribe error: %@", msg)
                        throw BackendError.rpcError(msg)
                    }
                    guard let evName = obj["event"] as? String else {
                        continue
                    }
                    let data = (obj["data"] as? [String: Any]) ?? [:]
                    switch evName {
                    case "pane.agent_status_changed":
                        if let pid = data["pane_id"] as? String,
                           let wid = data["workspace_id"] as? String,
                           let status = data["agent_status"] as? String {
                            let agent = (data["display_agent"] as? String) ?? (data["agent"] as? String)
                            onEvent(.agentStatusChanged(paneID: pid, workspaceID: wid, status: status, agent: agent))
                        }
                    case "pane_agent_detected", "pane.agent_detected":
                        if let released = data["released"] as? Bool, released,
                           let pid = data["pane_id"] as? String,
                           let wid = data["workspace_id"] as? String {
                            onEvent(.agentReleased(paneID: pid, workspaceID: wid))
                        } else {
                            onEvent(.snapshotNeeded)
                        }
                    default:
                        onEvent(.snapshotNeeded)
                    }
                }
            } catch {
                self.stateLock.lock()
                let stopped = self.eventStop
                self.stateLock.unlock()
                if !stopped {
                    onDisconnect(error.localizedDescription)
                }
            }
        }
    }

    func stopEventStream() {
        stateLock.lock()
        eventStop = true
        let fd = eventFD
        eventFD = -1
        stateLock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }
}

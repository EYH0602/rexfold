import Darwin
import Foundation

// One OpenSSH Unix-socket forward per remote endpoint (spikes/herdr-remote/REPORT.md):
//   ssh -N -L <local>/herdr.sock:<remote>/herdr.sock -L <local>/herdr-client.sock:<remote>/herdr-client.sock host
// Snapshot/RPC/events and bridge terminal streams all use the local sockets, so a remote endpoint
// behaves like a local one and no per-attach SSH exec session is needed.

// MARK: - Pure helpers (unit-tested in app/Tests)

enum SSHForward {
    /// Options shared by discovery and the forward. BatchMode: never prompt; fail instead.
    static let baseOptions: [String] = [
        "-o", "BatchMode=yes",
        "-o", "StrictHostKeyChecking=yes",
        "-o", "ConnectTimeout=20",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=4",
    ]

    /// macOS sun_path limit (104 bytes including the terminating NUL).
    static let maxSocketPathBytes = 103

    struct RemoteSession: Equatable, Sendable {
        let socketPath: String
        let running: Bool
    }

    enum DiscoveryError: Error, Equatable, Sendable {
        case invalidOutput
        case sessionNotFound(String)
        case notRunning(String)
    }

    enum Failure: Error, Equatable, Sendable {
        case auth(String)      // permission denied, host key problems: do not auto-retry
        case transient(String) // network, server restart: retry with backoff
    }

    /// Remote command printing Herdr's session table as JSON.
    static func discoveryCommand(herdrBin: String?) -> String {
        let bin: String
        if let herdrBin, !herdrBin.isEmpty {
            bin = herdrBin.hasPrefix("~/") ? "\"$HOME\"/" + shellQuote(String(herdrBin.dropFirst(2))) : shellQuote(herdrBin)
        } else {
            // Non-interactive shells often lack ~/.local/bin on PATH.
            bin = "\"$(command -v herdr 2>/dev/null || echo \"$HOME/.local/bin/herdr\")\""
        }
        return "\(bin) session list --json"
    }

    /// Picks the configured session (or Herdr's default) from `herdr session list --json`.
    static func parseSessionList(_ data: Data, sessionName: String?) -> Result<RemoteSession, DiscoveryError> {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = obj["sessions"] as? [[String: Any]] else {
            return .failure(.invalidOutput)
        }
        let wanted = (sessionName?.isEmpty == false) ? sessionName! : nil
        let match = sessions.first { s in
            if let wanted { return (s["name"] as? String) == wanted }
            return (s["default"] as? Bool) == true
        }
        let label = wanted ?? "default"
        guard let match, let path = match["socket_path"] as? String, !path.isEmpty else {
            return .failure(.sessionNotFound(label))
        }
        let running = (match["running"] as? Bool) ?? false
        guard running else { return .failure(.notRunning(label)) }
        return .success(RemoteSession(socketPath: path, running: running))
    }

    /// Herdr's client socket sits next to the server socket: ".../herdr.sock" -> ".../herdr-client.sock".
    static func clientSocketPath(forServerSocket path: String) -> String {
        let base = path.hasSuffix(".sock") ? String(path.dropLast(".sock".count)) : path
        return base + "-client.sock"
    }

    /// Short, stable per-endpoint directory so socket paths stay under the sun_path limit.
    static func localDirectory(endpointID: String, base: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325 // FNV-1a 64
        for byte in endpointID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        return "\(trimmed)/rg-fwd-\(String(hash, radix: 16).prefix(10))"
    }

    static func localSockets(in dir: String) -> (server: String, client: String) {
        ("\(dir)/herdr.sock", "\(dir)/herdr-client.sock")
    }

    static func forwardArguments(host: String, localDir: String, remoteSocket: String) -> [String] {
        let local = localSockets(in: localDir)
        return ["-N"] + baseOptions + [
            "-o", "ExitOnForwardFailure=yes",
            "-o", "StreamLocalBindUnlink=yes",
            "-L", "\(local.server):\(remoteSocket)",
            "-L", "\(local.client):\(clientSocketPath(forServerSocket: remoteSocket))",
            "--", host,
        ]
    }

    /// Classifies ssh stderr; auth and host-key problems need the user, everything else is retried.
    static func classifyFailure(stderr: String, exitCode: Int32) -> Failure {
        let lower = stderr.lowercased()
        let authMarkers = ["permission denied", "host key verification failed", "no matching host key",
                           "remote host identification has changed", "too many authentication failures"]
        let line = stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty && !$0.hasPrefix("Via ") } ?? "ssh exited with code \(exitCode)"
        if authMarkers.contains(where: lower.contains) { return .auth(line) }
        return .transient(line)
    }

    /// Reconnect delay: 2, 4, 8, ... capped at 60 seconds.
    static func backoffSeconds(attempt: Int) -> Double {
        min(60, 2 * pow(2, Double(max(0, attempt))))
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - Process manager

/// Thread-safe capped byte buffer for ssh stderr.
private final class LockedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        if data.count < 8192 { data.append(chunk.prefix(8192 - data.count)) }
    }
    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Cancellation token shared with the background work of one attempt.
private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if let process, process.isRunning { process.terminate() }
        process = nil
    }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Starts `new` and terminates it on `cancel()`. Throws if already cancelled.
    func run(_ new: Process) throws {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw CancellationError() }
        try new.run()
        process = new
    }
}

@MainActor
final class SSHForwarder {
    enum State: Equatable {
        case idle
        case connecting
        case ready(localSocket: String)
        case failed(SSHForward.Failure)
    }

    let endpoint: EndpointConfig
    private(set) var state: State = .idle
    var onStateChange: ((State) -> Void)?

    private let host: String
    private let localDir: String
    private var process: Process?
    private var attempt = 0
    private var generation = 0
    private var retryWork: DispatchWorkItem?
    private var attemptFlag = CancelFlag()

    init?(endpoint: EndpointConfig) {
        guard let host = endpoint.sshTarget, !host.isEmpty else { return nil }
        self.endpoint = endpoint
        self.host = host
        self.localDir = SSHForward.localDirectory(endpointID: endpoint.id.rawValue, base: NSTemporaryDirectory())
    }

    var isReady: Bool { if case .ready = state { return true } else { return false } }

    /// The endpoint as seen by local clients and bridges once the forward is ready.
    func localizedEndpoint() -> EndpointConfig? {
        guard case .ready(let sock) = state else { return nil }
        var ep = endpoint
        ep.socketPath = sock
        ep.sshTarget = nil
        ep.herdrBin = nil // the bridge runs the local herdr CLI against the forwarded socket
        return ep
    }

    func start() {
        guard process == nil, state != .connecting else { return }
        retryWork?.cancel()
        let gen = beginAttempt()
        setState(.connecting)

        let host = self.host
        let localDir = self.localDir
        let ep = endpoint
        let flag = attemptFlag
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let remote = Self.resolveRemoteSocket(endpoint: ep, host: host, flag: flag)
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                switch remote {
                case .failure(let failure):
                    self.fail(failure)
                case .success(let remoteSocket):
                    self.launchForward(remoteSocket: remoteSocket, host: host, localDir: localDir, generation: gen)
                }
            }
        }
    }

    func stop() {
        _ = beginAttempt()
        retryWork?.cancel()
        retryWork = nil
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        removeLocalSockets()
        unlink(pidFile)
        setState(.idle)
    }

    // MARK: Internals

    private func setState(_ new: State) {
        guard new != state else { return }
        state = new
        onStateChange?(new)
    }

    /// Invalidates callbacks from the previous attempt and returns the new generation.
    private func beginAttempt() -> Int {
        generation += 1
        attemptFlag.cancel()
        attemptFlag = CancelFlag()
        return generation
    }

    private func fail(_ failure: SSHForward.Failure) {
        NSLog("[ReGroup] SSH forward %@ failed: %@", endpoint.id.rawValue, "\(failure)")
        _ = beginAttempt() // the killed process's terminationHandler must not fail() again
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        setState(.failed(failure))
        guard case .transient = failure else { return } // auth problems wait for a manual refresh
        let delay = SSHForward.backoffSeconds(attempt: attempt)
        attempt += 1
        let work = DispatchWorkItem { [weak self] in self?.start() }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func removeLocalSockets() {
        let socks = SSHForward.localSockets(in: localDir)
        unlink(socks.server)
        unlink(socks.client)
    }

    private var pidFile: String { "\(localDir)/ssh.pid" }

    /// Stops an ssh left behind by a crashed/killed previous run (only if that PID is still /usr/bin/ssh).
    private func killStaleForward() {
        defer { unlink(pidFile) }
        guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        var buf = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0, String(decoding: buf.prefix(Int(len)), as: UTF8.self) == "/usr/bin/ssh" else { return }
        NSLog("[ReGroup] stopping stale ssh forward pid %d for %@", pid, endpoint.id.rawValue)
        kill(pid, SIGTERM)
    }

    private func launchForward(remoteSocket: String, host: String, localDir: String, generation gen: Int) {
        do {
            try FileManager.default.createDirectory(atPath: localDir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            fail(.transient("cannot create \(localDir): \(error.localizedDescription)"))
            return
        }
        killStaleForward()
        removeLocalSockets()

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = SSHForward.forwardArguments(host: host, localDir: localDir, remoteSocket: remoteSocket)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        let errBuf = LockedBuffer()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil } else { errBuf.append(chunk) }
        }
        p.standardError = errPipe
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.process = nil
                self.fail(SSHForward.classifyFailure(stderr: errBuf.string, exitCode: code))
            }
        }
        do {
            try p.run()
        } catch {
            fail(.transient("cannot launch ssh: \(error.localizedDescription)"))
            return
        }
        process = p
        try? "\(p.processIdentifier)\n".write(toFile: pidFile, atomically: false, encoding: .utf8)

        // The local socket file appears before the link works; wait for a real RPC to succeed.
        let localServer = SSHForward.localSockets(in: localDir).server
        var probeEP = endpoint
        probeEP.socketPath = localServer
        probeEP.sshTarget = nil
        let probeEndpoint = probeEP
        let flag = attemptFlag
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let client = HerdrSocketClient(endpoint: probeEndpoint)
            let deadline = Date().addingTimeInterval(60)
            var ok = false
            while Date() < deadline && !flag.isCancelled {
                if (try? client.callRPC(method: "session.snapshot")) != nil { ok = true; break }
                Thread.sleep(forTimeInterval: 0.3)
            }
            if flag.isCancelled { return }
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                if ok {
                    self.attempt = 0
                    self.setState(.ready(localSocket: localServer))
                } else {
                    self.fail(.transient("forward did not answer within 60 s"))
                }
            }
        }
    }

    /// Uses `remoteSocketPath` when configured; otherwise asks the remote Herdr (one SSH exec).
    nonisolated private static func resolveRemoteSocket(endpoint: EndpointConfig, host: String, flag: CancelFlag)
        -> Result<String, SSHForward.Failure> {
        if let fixed = endpoint.remoteSocketPath, !fixed.isEmpty { return .success(fixed) }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = SSHForward.baseOptions + ["-T", "--", host,
                                                SSHForward.discoveryCommand(herdrBin: endpoint.herdrBin)]
        p.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do { try flag.run(p) } catch { return .failure(.transient("cannot launch ssh: \(error.localizedDescription)")) }

        let timeout = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: timeout)
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        timeout.cancel()

        guard p.terminationStatus == 0 else {
            return .failure(SSHForward.classifyFailure(stderr: err, exitCode: p.terminationStatus))
        }
        switch SSHForward.parseSessionList(out, sessionName: endpoint.sessionName) {
        case .success(let s): return .success(s.socketPath)
        case .failure(.notRunning(let name)): return .failure(.transient("Herdr session '\(name)' is not running on \(host)"))
        case .failure(.sessionNotFound(let name)): return .failure(.transient("Herdr session '\(name)' not found on \(host)"))
        case .failure(.invalidOutput): return .failure(.transient("unexpected output from herdr session list on \(host)"))
        }
    }
}

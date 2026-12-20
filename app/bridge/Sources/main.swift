import Darwin
import Foundation

// MARK: - Self-pipe signal handling (async-signal-safe)

private struct BridgeError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

private nonisolated(unsafe) var gWakeWriteFD: Int32 = -1
private nonisolated(unsafe) var gGotWinch: sig_atomic_t = 0
private nonisolated(unsafe) var gGotTerminate: sig_atomic_t = 0
private nonisolated(unsafe) var gGotChild: sig_atomic_t = 0

private func signalWake() {
    let fd = gWakeWriteFD
    if fd >= 0 {
        var b: UInt8 = 1
        _ = Darwin.write(fd, &b, 1)
    }
}

private func handleWinch(_ sig: Int32) {
    gGotWinch = 1
    signalWake()
}

private func handleTerminate(_ sig: Int32) {
    gGotTerminate = 1
    signalWake()
}

private func handleChild(_ sig: Int32) {
    gGotChild = 1
    signalWake()
}

// MARK: - Error / exit helpers

private let exitOK: Int32 = 0
private let exitConflict: Int32 = 10
private let exitClosed: Int32 = 11
private let exitTransport: Int32 = 12
private let exitProtocol: Int32 = 13

private struct SavedTermios {
    var fd: Int32
    var state: termios
    var active: Bool = false

    mutating func enableRaw() {
        guard isatty(fd) == 1 else { return }
        var current = termios()
        guard tcgetattr(fd, &current) == 0 else { return }
        state = current
        var raw = current
        cfmakeraw(&raw)
        raw.c_cc.16 = 1 // VMIN
        raw.c_cc.17 = 0 // VTIME
        if tcsetattr(fd, TCSANOW, &raw) == 0 {
            active = true
        }
    }

    mutating func restore() {
        guard active else { return }
        var orig = state
        _ = tcsetattr(fd, TCSANOW, &orig)
        active = false
    }
}

private func installSignal(_ sig: Int32, _ handler: @convention(c) (Int32) -> Void) {
    var sa = sigaction()
    sa.__sigaction_u.__sa_handler = handler
    sigemptyset(&sa.sa_mask)
    sa.sa_flags = 0 // Do NOT set SA_RESTART so SIGTERM interrupts blocking writes.
    _ = sigaction(sig, &sa, nil)
}

private func writeAll(fd: Int32, bytes: UnsafeRawPointer, count: Int, abortOnTerminate: Bool = false) -> Bool {
    var offset = 0
    while offset < count {
        if abortOnTerminate && gGotTerminate != 0 {
            return false
        }
        let n = Darwin.write(fd, bytes.advanced(by: offset), count - offset)
        if n > 0 {
            offset += n
        } else if n == -1 && errno == EINTR {
            if abortOnTerminate && gGotTerminate != 0 {
                return false
            }
            continue
        } else if n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            _ = Darwin.poll(&pfd, 1, 50)
            continue
        } else {
            return false
        }
    }
    return true
}

private func writeAll(fd: Int32, data: Data, abortOnTerminate: Bool = false) -> Bool {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return true }
        return writeAll(fd: fd, bytes: base, count: raw.count, abortOnTerminate: abortOnTerminate)
    }
}

private func writeErrorJSON(code: Int32, reason: String) {
    let sanitized = reason
        .replacingOccurrences(of: "\r", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let payload: [String: Any] = ["code": Int(code), "reason": sanitized.isEmpty ? "unknown error" : sanitized]
    if let json = try? JSONSerialization.data(withJSONObject: payload, options: []),
       var line = String(data: json, encoding: .utf8) {
        line.append("\n")
        if let out = line.data(using: .utf8) {
            _ = writeAll(fd: STDERR_FILENO, data: out)
        }
    } else {
        let fallback = "{\"code\":\(code),\"reason\":\"internal error\"}\n"
        if let out = fallback.data(using: .utf8) {
            _ = writeAll(fd: STDERR_FILENO, data: out)
        }
    }
}

private func setNonBlocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
}

private func setCloExec(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFD)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
    }
}

private func currentWindowSize() -> (cols: Int, rows: Int) {
    for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
        var ws = winsize()
        if ioctl(fd, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 && ws.ws_row > 0 {
            return (Int(ws.ws_col), Int(ws.ws_row))
        }
    }
    return (80, 24)
}

private func shellSingleQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

// MARK: - CLI parsing

private struct Options {
    var pane: String = ""
    var socketPath: String?
    var sshTarget: String?
    var herdrBin: String?
    var takeover: Bool = false
    var observe: Bool = false
    var showHelp: Bool = false
}

private func printHelp() {
    let text = """
    Usage: regroup-herdr-bridge --pane <id> [--socket <path>] [--ssh <target>] [--herdr-bin <path>] [--takeover] [--observe]

    Bridges a Herdr 0.9.5 NDJSON terminal session (`control` or `observe`) to raw stdin/stdout.

    Exit codes:
      0   Clean detach (SIGTERM / SIGINT / SIGHUP / EOF) after terminal.release
      10  Ownership conflict (already attached or evicted by takeover)
      11  Remote terminal closed / not found
      12  Transport / socket / SSH disconnect or error
      13  Invalid arguments / protocol mismatch
    """
    if let data = (text + "\n").data(using: .utf8) {
        _ = writeAll(fd: STDERR_FILENO, data: data)
    }
}

private func hasControlChars(_ s: String) -> Bool {
    s.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
}

private func parseOptions(_ args: [String]) -> Result<Options, BridgeError> {
    var opts = Options()
    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--help", "-h":
            opts.showHelp = true
            return .success(opts)
        case "--pane":
            i += 1
            guard i < args.count else { return .failure(BridgeError("missing value for --pane")) }
            opts.pane = args[i]
        case "--socket":
            i += 1
            guard i < args.count else { return .failure(BridgeError("missing value for --socket")) }
            opts.socketPath = args[i]
        case "--ssh":
            i += 1
            guard i < args.count else { return .failure(BridgeError("missing value for --ssh")) }
            opts.sshTarget = args[i]
        case "--herdr-bin":
            i += 1
            guard i < args.count else { return .failure(BridgeError("missing value for --herdr-bin")) }
            opts.herdrBin = args[i]
        case "--takeover":
            opts.takeover = true
        case "--observe":
            opts.observe = true
        default:
            return .failure(BridgeError("unknown argument: \(arg)"))
        }
        i += 1
    }

    guard !opts.pane.isEmpty else {
        return .failure(BridgeError("missing required option --pane <id>"))
    }
    if opts.pane.hasPrefix("-") || hasControlChars(opts.pane) {
        return .failure(BridgeError("invalid --pane value"))
    }
    if let sock = opts.socketPath, sock.isEmpty || hasControlChars(sock) {
        return .failure(BridgeError("invalid --socket value"))
    }
    if let ssh = opts.sshTarget, ssh.isEmpty || ssh.hasPrefix("-") || hasControlChars(ssh) {
        return .failure(BridgeError("invalid --ssh value"))
    }
    if let bin = opts.herdrBin, bin.isEmpty || hasControlChars(bin) {
        return .failure(BridgeError("invalid --herdr-bin value"))
    }
    if opts.takeover && opts.observe {
        return .failure(BridgeError("--takeover and --observe are mutually exclusive"))
    }
    return .success(opts)
}

private func resolveLocalHerdrBin(_ explicit: String?) -> String? {
    let fm = FileManager.default
    if let explicit {
        if explicit.contains("/") {
            return fm.isExecutableFile(atPath: explicit) ? explicit : nil
        }
        return findInPath(explicit)
    }
    let defaultPath = "/Users/yfhe/.local/bin/herdr"
    if fm.isExecutableFile(atPath: defaultPath) {
        return defaultPath
    }
    return findInPath("herdr")
}

private func findInPath(_ tool: String) -> String? {
    let fm = FileManager.default
    let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    for dir in pathEnv.split(separator: ":") {
        let candidate = "\(dir)/\(tool)"
        if fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }
    return nil
}

// MARK: - Reason classification

private func classifyClosedReason(_ reason: String) -> (Int32, String) {
    let lower = reason.lowercased()
    if lower == "detached" {
        return (exitOK, reason)
    }
    if lower.contains("already has an attached client") || lower.contains("taken over") {
        return (exitConflict, reason)
    }
    if lower.contains("not found") || lower.contains("exited") || lower.contains("closed") {
        return (exitClosed, reason)
    }
    if lower.contains("protocol") || lower.contains("unsupported") || lower.contains("unknown option") || lower.contains("unknown command") || lower.contains("invalid") {
        return (exitProtocol, reason)
    }
    if lower.contains("server") || lower.contains("socket") || lower.contains("unavailable") || lower.contains("connection") {
        return (exitTransport, reason)
    }
    return (exitClosed, reason)
}

private func classifyStderr(_ stderrText: String, sshMode: Bool) -> (Int32, String) {
    let trimmed = stderrText
        .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    let summary = trimmed.last ?? (sshMode ? "ssh transport failed" : "herdr process exited unexpectedly")
    let lower = trimmed.joined(separator: " ").lowercased()

    if lower.contains("already has an attached client") || lower.contains("taken over") {
        return (exitConflict, summary)
    }
    if lower.contains("unknown option") || lower.contains("unknown command") || lower.contains("unsupported encoding") || lower.contains("protocol") || lower.contains("incompatible") || lower.contains("command not found") {
        return (exitProtocol, summary)
    }
    if lower.contains("terminal") && lower.contains("not found") {
        return (exitClosed, summary)
    }
    return (exitTransport, summary)
}

// MARK: - JSON command builders

private func sendJSONLine(fd: Int32, obj: [String: Any]) -> Bool {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else {
        return false
    }
    var line = data
    line.append(0x0a)
    return writeAll(fd: fd, data: line)
}

private func sendInput(fd: Int32, bytes: Data) -> Bool {
    sendJSONLine(fd: fd, obj: [
        "type": "terminal.input",
        "bytes": bytes.base64EncodedString(),
    ])
}

private func sendResize(fd: Int32, cols: Int, rows: Int) -> Bool {
    sendJSONLine(fd: fd, obj: [
        "type": "terminal.resize",
        "cols": cols,
        "rows": rows,
    ])
}

private func sendRelease(fd: Int32) {
    _ = sendJSONLine(fd: fd, obj: ["type": "terminal.release"])
}

// MARK: - Child spawning via posix_spawn

private struct ChildProcess {
    var pid: pid_t
    var stdinFD: Int32
    var stdoutFD: Int32
    var stderrFD: Int32
}

private func spawnChild(executable: String, arguments: [String], envOverrides: [String: String]) -> Result<ChildProcess, BridgeError> {
    var inPipe: [Int32] = [-1, -1]
    var outPipe: [Int32] = [-1, -1]
    var errPipe: [Int32] = [-1, -1]
    guard Darwin.pipe(&inPipe) == 0, Darwin.pipe(&outPipe) == 0, Darwin.pipe(&errPipe) == 0 else {
        for fd in inPipe + outPipe + errPipe where fd >= 0 { _ = Darwin.close(fd) }
        return .failure(BridgeError("pipe() failed: \(errno)"))
    }

    var fileActions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fileActions)
    defer { posix_spawn_file_actions_destroy(&fileActions) }

    posix_spawn_file_actions_adddup2(&fileActions, inPipe[0], STDIN_FILENO)
    posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)
    for fd in [inPipe[0], inPipe[1], outPipe[0], outPipe[1], errPipe[0], errPipe[1]] {
        posix_spawn_file_actions_addclose(&fileActions, fd)
    }

    // Build argv
    let allArgs = [executable] + arguments
    var cArgs: [UnsafeMutablePointer<CChar>?] = allArgs.map { strdup($0) }
    cArgs.append(nil)
    defer { for p in cArgs { if let p { free(p) } } }

    // Build envp
    var envDict = ProcessInfo.processInfo.environment
    for (k, v) in envOverrides {
        envDict[k] = v
    }
    var cEnv: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") }
    cEnv.append(nil)
    defer { for p in cEnv { if let p { free(p) } } }

    var childPID: pid_t = -1
    let rc = posix_spawn(&childPID, executable, &fileActions, nil, &cArgs, &cEnv)

    _ = Darwin.close(inPipe[0])
    _ = Darwin.close(outPipe[1])
    _ = Darwin.close(errPipe[1])

    guard rc == 0 else {
        _ = Darwin.close(inPipe[1])
        _ = Darwin.close(outPipe[0])
        _ = Darwin.close(errPipe[0])
        return .failure(BridgeError("posix_spawn failed (\(rc)): \(String(cString: strerror(rc)))"))
    }

    setCloExec(inPipe[1])
    setCloExec(outPipe[0])
    setCloExec(errPipe[0])
    setNonBlocking(outPipe[0])
    setNonBlocking(errPipe[0])

    return .success(ChildProcess(pid: childPID, stdinFD: inPipe[1], stdoutFD: outPipe[0], stderrFD: errPipe[0]))
}

private func waitForChildExit(pid: pid_t, timeoutSeconds: Double) -> Int32? {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while true {
        var status: Int32 = 0
        let w = waitpid(pid, &status, WNOHANG)
        if w == pid {
            if (status & 0x7f) == 0 {
                return (status >> 8) & 0xff
            }
            return -(status & 0x7f)
        } else if w == -1 {
            return nil
        }
        if Date() >= deadline {
            return nil
        }
        usleep(10_000)
    }
}

private func shutdownChild(_ child: inout ChildProcess, sendReleaseCommand: Bool) {
    if child.stdinFD >= 0 {
        if sendReleaseCommand {
            sendRelease(fd: child.stdinFD)
        }
        _ = Darwin.close(child.stdinFD)
        child.stdinFD = -1
    }
    if waitForChildExit(pid: child.pid, timeoutSeconds: 1.5) == nil {
        _ = Darwin.kill(child.pid, SIGTERM)
        if waitForChildExit(pid: child.pid, timeoutSeconds: 0.5) == nil {
            _ = Darwin.kill(child.pid, SIGKILL)
            _ = waitForChildExit(pid: child.pid, timeoutSeconds: 0.5)
        }
    }
    if child.stdoutFD >= 0 { _ = Darwin.close(child.stdoutFD); child.stdoutFD = -1 }
    if child.stderrFD >= 0 { _ = Darwin.close(child.stderrFD); child.stderrFD = -1 }
}

// MARK: - Main

private func run() -> Int32 {
    let parsed = parseOptions(CommandLine.arguments)
    guard case .success(let opts) = parsed else {
        if case .failure(let err) = parsed {
            writeErrorJSON(code: exitProtocol, reason: err.message)
        }
        return exitProtocol
    }
    if opts.showHelp {
        printHelp()
        return exitOK
    }

    _ = signal(SIGPIPE, SIG_IGN)

    var wakePipe: [Int32] = [-1, -1]
    guard Darwin.pipe(&wakePipe) == 0 else {
        writeErrorJSON(code: exitTransport, reason: "failed to create signal pipe")
        return exitTransport
    }
    setNonBlocking(wakePipe[0])
    setNonBlocking(wakePipe[1])
    setCloExec(wakePipe[0])
    setCloExec(wakePipe[1])
    gWakeWriteFD = wakePipe[1]
    defer {
        gWakeWriteFD = -1
        _ = Darwin.close(wakePipe[0])
        _ = Darwin.close(wakePipe[1])
    }

    installSignal(SIGWINCH, handleWinch)
    installSignal(SIGTERM, handleTerminate)
    installSignal(SIGINT, handleTerminate)
    installSignal(SIGHUP, handleTerminate)
    installSignal(SIGCHLD, handleChild)

    let initialSize = currentWindowSize()
    let mode = opts.observe ? "observe" : "control"

    var execPath: String
    var execArgs: [String]
    var envOverrides: [String: String] = [:]

    if let sshTarget = opts.sshTarget {
        guard let sshBin = findInPath("ssh") else {
            writeErrorJSON(code: exitTransport, reason: "ssh binary not found in PATH")
            return exitTransport
        }
        let remoteHerdr = opts.herdrBin ?? "herdr"
        var remoteParts: [String] = []
        if let remoteSock = opts.socketPath {
            remoteParts.append("HERDR_SOCKET_PATH=\(shellSingleQuote(remoteSock))")
        }
        remoteParts.append(shellSingleQuote(remoteHerdr))
        remoteParts.append("terminal")
        remoteParts.append("session")
        remoteParts.append(mode)
        remoteParts.append(shellSingleQuote(opts.pane))
        if opts.takeover {
            // Note: Herdr 0.9.5 requires `--takeover` AFTER the positional target.
            remoteParts.append("--takeover")
        }
        remoteParts.append("--cols")
        remoteParts.append("\(initialSize.cols)")
        remoteParts.append("--rows")
        remoteParts.append("\(initialSize.rows)")
        let remoteCmd = remoteParts.joined(separator: " ")

        execPath = sshBin
        execArgs = [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=4",
            "--",
            sshTarget,
            remoteCmd,
        ]
    } else {
        guard let herdrBin = resolveLocalHerdrBin(opts.herdrBin) else {
            writeErrorJSON(code: exitProtocol, reason: "herdr binary not found or not executable")
            return exitProtocol
        }
        execPath = herdrBin
        execArgs = ["terminal", "session", mode, opts.pane]
        if opts.takeover {
            // Note: Herdr 0.9.5 requires `--takeover` AFTER the positional target.
            execArgs.append("--takeover")
        }
        execArgs.append(contentsOf: ["--cols", "\(initialSize.cols)", "--rows", "\(initialSize.rows)"])
        if let sock = opts.socketPath {
            envOverrides["HERDR_SOCKET_PATH"] = sock
        }
    }

    var savedTerm = SavedTermios(fd: STDIN_FILENO, state: termios(), active: false)
    savedTerm.enableRaw()
    defer { savedTerm.restore() }

    let spawned = spawnChild(executable: execPath, arguments: execArgs, envOverrides: envOverrides)
    guard case .success(var child) = spawned else {
        if case .failure(let err) = spawned {
            writeErrorJSON(code: exitTransport, reason: err.message)
        }
        return exitTransport
    }

    var lastSize = initialSize
    var stdoutBuf = Data()
    var stderrBuf = Data()
    var stdinOpen = true
    var childStdoutOpen = true
    var childStderrOpen = true
    var childReaped = false
    var childExitCode: Int32?
    var closedDecision: (Int32, String)?

    let inChunkSize = 16384
    let inChunk = UnsafeMutablePointer<UInt8>.allocate(capacity: inChunkSize)
    defer { inChunk.deallocate() }

    let outChunkSize = 65536
    let outChunk = UnsafeMutablePointer<UInt8>.allocate(capacity: outChunkSize)
    defer { outChunk.deallocate() }

    var wakeBuf: [UInt8] = Array(repeating: 0, count: 64)

    func drainStdoutLines() {
        while let nl = stdoutBuf.firstIndex(of: 0x0a) {
            let lineData = stdoutBuf[stdoutBuf.startIndex..<nl]
            stdoutBuf.removeSubrange(stdoutBuf.startIndex...nl)
            if lineData.isEmpty { continue }

            guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let type = obj["type"] as? String else {
                closedDecision = (exitProtocol, "invalid NDJSON message from herdr")
                return
            }

            switch type {
            case "terminal.frame":
                if let enc = obj["encoding"] as? String, enc != "ansi" {
                    closedDecision = (exitProtocol, "unsupported frame encoding: \(enc)")
                    return
                }
                guard let b64 = obj["bytes"] as? String,
                      let decoded = Data(base64Encoded: b64) else {
                    closedDecision = (exitProtocol, "invalid base64 payload in terminal.frame")
                    return
                }
                if !decoded.isEmpty && !writeAll(fd: STDOUT_FILENO, data: decoded, abortOnTerminate: true) {
                    // Outer stdout closed or terminating — treat as clean detach.
                    closedDecision = (exitOK, "stdout closed")
                    return
                }

            case "terminal.closed":
                let reason = (obj["reason"] as? String) ?? "closed"
                closedDecision = classifyClosedReason(reason)
                return

            default:
                // Ignore unknown future event types for forward compatibility within proto 22.
                break
            }
        }
    }

    while closedDecision == nil {
        if gGotTerminate != 0 {
            closedDecision = (exitOK, "terminated")
            break
        }

        if gGotWinch != 0 {
            gGotWinch = 0
            let newSize = currentWindowSize()
            if !opts.observe && newSize != lastSize {
                lastSize = newSize
                if child.stdinFD >= 0 {
                    _ = sendResize(fd: child.stdinFD, cols: newSize.cols, rows: newSize.rows)
                }
            }
        }

        if gGotChild != 0 {
            gGotChild = 0
            var status: Int32 = 0
            let w = waitpid(child.pid, &status, WNOHANG)
            if w == child.pid {
                childReaped = true
                if (status & 0x7f) == 0 {
                    childExitCode = (status >> 8) & 0xff
                } else {
                    childExitCode = -((status & 0x7f))
                }
            }
        }

        if childReaped && !childStdoutOpen && !childStderrOpen {
            break
        }

        var pfds: [pollfd] = []
        let wakeIdx = 0
        pfds.append(pollfd(fd: wakePipe[0], events: Int16(POLLIN), revents: 0))

        let stdinIdx: Int?
        if stdinOpen && !opts.observe {
            stdinIdx = pfds.count
            pfds.append(pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0))
        } else if stdinOpen && opts.observe {
            // Still monitor stdin EOF/HUP so observe mode detaches cleanly on caller close.
            stdinIdx = pfds.count
            pfds.append(pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0))
        } else {
            stdinIdx = nil
        }

        let childOutIdx: Int?
        if childStdoutOpen {
            childOutIdx = pfds.count
            pfds.append(pollfd(fd: child.stdoutFD, events: Int16(POLLIN), revents: 0))
        } else {
            childOutIdx = nil
        }

        let childErrIdx: Int?
        if childStderrOpen {
            childErrIdx = pfds.count
            pfds.append(pollfd(fd: child.stderrFD, events: Int16(POLLIN), revents: 0))
        } else {
            childErrIdx = nil
        }

        let ready = Darwin.poll(&pfds, nfds_t(pfds.count), 250)
        if ready < 0 {
            if errno == EINTR { continue }
            closedDecision = (exitTransport, "poll() failed: \(errno)")
            break
        }

        if (pfds[wakeIdx].revents & Int16(POLLIN)) != 0 {
            while Darwin.read(wakePipe[0], &wakeBuf, wakeBuf.count) > 0 {}
        }

        if let idx = childOutIdx, (pfds[idx].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
            while gGotTerminate == 0 {
                let n = Darwin.read(child.stdoutFD, outChunk, outChunkSize)
                if n > 0 {
                    stdoutBuf.append(outChunk, count: n)
                    drainStdoutLines()
                    if closedDecision != nil { break }
                } else if n == 0 {
                    childStdoutOpen = false
                    break
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                } else {
                    childStdoutOpen = false
                    break
                }
            }
            if closedDecision != nil { break }
        }

        if let idx = childErrIdx, (pfds[idx].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
            while true {
                let n = Darwin.read(child.stderrFD, outChunk, outChunkSize)
                if n > 0 {
                    if stderrBuf.count < 8192 {
                        stderrBuf.append(outChunk, count: min(n, 8192 - stderrBuf.count))
                    }
                } else if n == 0 {
                    childStderrOpen = false
                    break
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                } else {
                    childStderrOpen = false
                    break
                }
            }
        }

        if let idx = stdinIdx, (pfds[idx].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
            let n = Darwin.read(STDIN_FILENO, inChunk, inChunkSize)
            if n > 0 {
                if !opts.observe && child.stdinFD >= 0 {
                    let data = Data(bytes: inChunk, count: n)
                    if !sendInput(fd: child.stdinFD, bytes: data) {
                        // Child stdin closed — wait for terminal.closed / exit.
                        stdinOpen = false
                    }
                }
            } else if n == 0 {
                stdinOpen = false
                closedDecision = (exitOK, "stdin EOF")
                break
            } else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                stdinOpen = false
                closedDecision = (exitOK, "stdin closed")
                break
            }
        }
    }

    // Drain any trailing bytes on stderr quickly if we have no decision yet.
    if closedDecision == nil && childStderrOpen {
        while true {
            let n = Darwin.read(child.stderrFD, outChunk, outChunkSize)
            if n > 0 && stderrBuf.count < 8192 {
                stderrBuf.append(outChunk, count: min(n, 8192 - stderrBuf.count))
            } else {
                break
            }
        }
    }

    if !childReaped {
        shutdownChild(&child, sendReleaseCommand: !opts.observe)
    } else {
        if child.stdinFD >= 0 { _ = Darwin.close(child.stdinFD); child.stdinFD = -1 }
        if child.stdoutFD >= 0 { _ = Darwin.close(child.stdoutFD); child.stdoutFD = -1 }
        if child.stderrFD >= 0 { _ = Darwin.close(child.stderrFD); child.stderrFD = -1 }
    }

    savedTerm.restore()

    if let (code, reason) = closedDecision {
        if code != exitOK {
            writeErrorJSON(code: code, reason: reason)
        }
        return code
    }

    let stderrText = String(data: stderrBuf, encoding: .utf8) ?? ""
    if let exitCode = childExitCode, exitCode != 0 {
        let (code, reason) = classifyStderr(stderrText, sshMode: opts.sshTarget != nil)
        writeErrorJSON(code: code, reason: reason)
        return code
    }

    if !stderrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        let (code, reason) = classifyStderr(stderrText, sshMode: opts.sshTarget != nil)
        writeErrorJSON(code: code, reason: reason)
        return code
    }

    writeErrorJSON(code: exitTransport, reason: "herdr stream ended without terminal.closed")
    return exitTransport
}

exit(run())

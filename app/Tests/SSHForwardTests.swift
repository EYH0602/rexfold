import Foundation

// Unit tests for the pure SSH-forward helpers (SSHForward) and local socket resolution.

func testDiscoveryCommand() {
    let auto = SSHForward.discoveryCommand(herdrBin: nil)
    expect(auto.contains("command -v herdr"), "falls back to PATH lookup: \(auto)")
    expect(auto.contains("$HOME/.local/bin/herdr"), "then ~/.local/bin: \(auto)")
    expect(auto.hasSuffix(" session list --json"), "lists sessions as JSON: \(auto)")
    expectEqual(SSHForward.discoveryCommand(herdrBin: "/opt/herdr bin/herdr"),
                "'/opt/herdr bin/herdr' session list --json", "absolute path quoted")
    expectEqual(SSHForward.discoveryCommand(herdrBin: "~/.local/bin/herdr"),
                "\"$HOME\"/'.local/bin/herdr' session list --json", "tilde expanded remotely")
    expectEqual(SSHForward.discoveryCommand(herdrBin: "/x/it's"), "'/x/it'\\''s' session list --json", "quote escaping")
}

// Shape observed from `herdr 0.9.5 session list --json`.
private let sessionListJSON = Data("""
{"sessions":[
 {"default":true,"name":"default","running":true,"session_dir":"/home/u/.config/herdr","socket_path":"/home/u/.config/herdr/herdr.sock"},
 {"default":false,"name":"work","running":false,"session_dir":"/home/u/.config/herdr/sessions/work","socket_path":"/home/u/.config/herdr/sessions/work/herdr.sock"},
 {"default":false,"name":"gpu","running":true,"session_dir":"/home/u/.config/herdr/sessions/gpu","socket_path":"/home/u/.config/herdr/sessions/gpu/herdr.sock"}
]}
""".utf8)

func testParseSessionList() {
    expectEqual(SSHForward.parseSessionList(sessionListJSON, sessionName: nil),
                .success(.init(socketPath: "/home/u/.config/herdr/herdr.sock", running: true)), "default session")
    expectEqual(SSHForward.parseSessionList(sessionListJSON, sessionName: ""),
                .success(.init(socketPath: "/home/u/.config/herdr/herdr.sock", running: true)), "empty name = default")
    expectEqual(SSHForward.parseSessionList(sessionListJSON, sessionName: "gpu"),
                .success(.init(socketPath: "/home/u/.config/herdr/sessions/gpu/herdr.sock", running: true)), "named")
    expectEqual(SSHForward.parseSessionList(sessionListJSON, sessionName: "work"), .failure(.notRunning("work")),
                "stopped session")
    expectEqual(SSHForward.parseSessionList(sessionListJSON, sessionName: "nope"), .failure(.sessionNotFound("nope")),
                "unknown session")
    expectEqual(SSHForward.parseSessionList(Data("Via host:443\n".utf8), sessionName: nil), .failure(.invalidOutput),
                "non-JSON output")
    expectEqual(SSHForward.parseSessionList(Data(#"{"sessions":[]}"#.utf8), sessionName: nil),
                .failure(.sessionNotFound("default")), "no sessions")
}

func testClientSocketPath() {
    expectEqual(SSHForward.clientSocketPath(forServerSocket: "/tmp/rgr-x/xdg/herdr/sessions/rgr/herdr.sock"),
                "/tmp/rgr-x/xdg/herdr/sessions/rgr/herdr-client.sock", "observed on oncology")
    expectEqual(SSHForward.clientSocketPath(forServerSocket: "/a/h.sock"), "/a/h-client.sock", "derived like the CLI")
    expectEqual(SSHForward.clientSocketPath(forServerSocket: "/a/sock"), "/a/sock-client.sock", "no .sock suffix")
}

func testLocalDirectoryIsShortStableAndDistinct() {
    let base = NSTemporaryDirectory()
    let a1 = SSHForward.localDirectory(endpointID: "ep_oncology", base: base)
    let a2 = SSHForward.localDirectory(endpointID: "ep_oncology", base: base)
    let b = SSHForward.localDirectory(endpointID: "ep_gpu", base: base)
    expectEqual(a1, a2, "stable across calls")
    expect(a1 != b, "distinct per endpoint")
    expect(!a1.contains("//"), "no double slash with trailing-slash base: \(a1)")
    let longest = SSHForward.localSockets(in: SSHForward.localDirectory(
        endpointID: String(repeating: "x", count: 300), base: base)).client
    expect(longest.utf8.count <= SSHForward.maxSocketPathBytes,
           "client socket fits sun_path (\(longest.utf8.count) bytes): \(longest)")
}

func testForwardArguments() {
    let args = SSHForward.forwardArguments(host: "oncology.gradebot.org", localDir: "/t/rg-fwd-1",
                                           remoteSocket: "/home/u/.config/herdr/herdr.sock")
    let joined = args.joined(separator: " ")
    expectEqual(args.first, "-N", "no remote command")
    for opt in ["BatchMode=yes", "StrictHostKeyChecking=yes", "ExitOnForwardFailure=yes", "StreamLocalBindUnlink=yes"] {
        expect(joined.contains("-o \(opt)"), "has \(opt)")
    }
    expect(joined.contains("-L /t/rg-fwd-1/herdr.sock:/home/u/.config/herdr/herdr.sock"), "server socket forward")
    expect(joined.contains("-L /t/rg-fwd-1/herdr-client.sock:/home/u/.config/herdr/herdr-client.sock"),
           "client socket forward")
    expectEqual(Array(args.suffix(2)), ["--", "oncology.gradebot.org"], "host last, after --")
}

func testClassifyFailure() {
    expectEqual(SSHForward.classifyFailure(stderr: "yfhe@host: Permission denied (publickey).\n", exitCode: 255),
                .auth("yfhe@host: Permission denied (publickey)."), "auth")
    expectEqual(SSHForward.classifyFailure(stderr: "Host key verification failed.\n", exitCode: 255),
                .auth("Host key verification failed."), "host key")
    expectEqual(SSHForward.classifyFailure(
        stderr: "Via oncology.gradebot.org:443 -> oncology.gradebot.org:22\nConnection closed by remote host\n",
        exitCode: 255), .transient("Connection closed by remote host"), "proxytunnel banner skipped")
    expectEqual(SSHForward.classifyFailure(stderr: "Via a:443 -> a:22\n", exitCode: 255),
                .transient("ssh exited with code 255"), "only banner")
}

func testBackoff() {
    expectEqual(SSHForward.backoffSeconds(attempt: 0), 2, "first retry")
    expectEqual(SSHForward.backoffSeconds(attempt: 1), 4, "second")
    expectEqual(SSHForward.backoffSeconds(attempt: 5), 60, "capped")
    expectEqual(SSHForward.backoffSeconds(attempt: 50), 60, "stays capped")
    expectEqual(SSHForward.backoffSeconds(attempt: -3), 2, "negative clamps")
}

func testLocalDefaultSocketPath() {
    // Herdr's default session socket is <config>/herdr/herdr.sock, not sessions/default/herdr.sock.
    let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
    let root = (tmp.hasSuffix("/") ? tmp : tmp + "/") + "rg-test-xdg-\(getpid())"
    let fm = FileManager.default
    defer { try? fm.removeItem(atPath: root) }
    try? fm.createDirectory(atPath: root + "/herdr/sessions/foo", withIntermediateDirectories: true)
    func touch(_ path: String) -> Bool { // POSIX create: FileManager's atomic temp-file write fails in some sandboxes
        let fd = open(path, O_CREAT | O_WRONLY, 0o600)
        if fd >= 0 { close(fd) }
        return fd >= 0
    }
    let made = touch(root + "/herdr/herdr.sock") && touch(root + "/herdr/sessions/foo/herdr.sock")
    expect(made, "fixture files created under \(root)")
    let saved = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
    setenv("XDG_CONFIG_HOME", root, 1)
    defer { if let saved { setenv("XDG_CONFIG_HOME", saved, 1) } else { unsetenv("XDG_CONFIG_HOME") } }

    func ep(_ session: String?, ssh: String? = nil) -> EndpointConfig {
        EndpointConfig(id: EndpointID(rawValue: "e"), alias: "e", backendKind: .herdr, socketPath: nil, sshTarget: ssh,
                       sessionName: session, herdrBin: nil, simulatedOffline: nil)
    }
    expectEqual(HerdrSocketClient(endpoint: ep(nil)).resolvedSocketPath, root + "/herdr/herdr.sock", "nil session")
    expectEqual(HerdrSocketClient(endpoint: ep("default")).resolvedSocketPath, root + "/herdr/herdr.sock", "'default'")
    expectEqual(HerdrSocketClient(endpoint: ep("foo")).resolvedSocketPath, root + "/herdr/sessions/foo/herdr.sock",
                "named session")
    expect(HerdrSocketClient(endpoint: ep("missing")).resolvedSocketPath == nil, "missing named session")
    expect(HerdrSocketClient(endpoint: ep(nil, ssh: "host")).resolvedSocketPath == nil, "ssh endpoint has no local path")
}

func sshForwardTests() -> [(String, () -> Void)] {
    [
        ("discoveryCommand", testDiscoveryCommand),
        ("parseSessionList", testParseSessionList),
        ("clientSocketPath", testClientSocketPath),
        ("localDirectoryIsShortStableAndDistinct", testLocalDirectoryIsShortStableAndDistinct),
        ("forwardArguments", testForwardArguments),
        ("classifyFailure", testClassifyFailure),
        ("backoff", testBackoff),
        ("localDefaultSocketPath", testLocalDefaultSocketPath),
    ]
}

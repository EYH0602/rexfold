import Foundation

// Tests for loading, checking and saving workspace.json, on files in a disposable directory.

// MARK: - Fixtures

private let validJSON = """
{
  "version": 1,
  "endpoints": [
    {"id": "ep_a", "alias": "mac", "backendKind": "herdr"},
    {"id": "ep_b", "alias": "gpu-01", "backendKind": "herdr", "sshTarget": "gpu-01"}
  ],
  "groups": [{"id": "grp_a", "name": "Work", "order": 0, "isCollapsed": false}],
  "projects": [
    {"id": "prj_a", "groupID": "grp_a", "name": "Demo", "isCollapsed": false, "tabOrder": []},
    {"id": "prj_b", "groupID": "grp_a", "name": "Other", "isCollapsed": false, "tabOrder": []}
  ],
  "workRoots": [
    {"id": "wr_a", "projectID": "prj_a", "alias": "mac", "endpointID": "ep_a", "remoteSessionID": "w1", "workingDirectory": "/"},
    {"id": "wr_b", "projectID": "prj_a", "alias": "gpu", "endpointID": "ep_b", "remoteSessionID": "w1", "workingDirectory": "/"}
  ]
}
"""

private func edited(_ old: String, _ new: String) -> String {
    expect(validJSON.contains(old), "fixture contains \(old)")
    return validJSON.replacingOccurrences(of: old, with: new)
}

/// Runs `body` with a path inside a new directory, holding `contents` unless nil.
@MainActor
private func withFile(_ contents: String?, _ body: (URL) throws -> Void) {
    let base = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
    let dir = URL(fileURLWithPath: base).appendingPathComponent("regroup-tests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("workspace.json")
        if let contents { try Data(contents.utf8).write(to: url) }
        try body(url)
    } catch {
        expect(false, "unexpected error: \(error)")
    }
}

private func issues(_ json: String) -> [String] {
    do throws(ConfigProblem) {
        _ = try WorkspaceConfig.parse(Data(json.utf8))
        return []
    } catch {
        return error.issues
    }
}

private func problem(_ result: ConfigLoadResult) -> ConfigProblem? {
    if case .failed(let problem) = result { return problem } else { return nil }
}

private func loaded(_ result: ConfigLoadResult) -> WorkspaceConfig? {
    if case .loaded(let config) = result { return config } else { return nil }
}

@MainActor
private func saveFails(_ store: ConfigStore, _ config: WorkspaceConfig = ConfigStore.defaultSampleConfig()) -> Bool {
    do { try store.save(config); return false } catch { return true }
}

// MARK: - Loading and saving

@MainActor
func testMissingFileIsFirstLaunch() {
    withFile(nil) { url in
        let store = ConfigStore(fileURL: url)
        guard case .missing = store.load() else { return expect(false, "missing file") }
        try store.save(ConfigStore.defaultSampleConfig())
        expect(loaded(store.load())?.projects.isEmpty == false, "first save creates the file")
    }
}

@MainActor
func testValidFileLoadsAndSaves() {
    withFile(validJSON) { url in
        let store = ConfigStore(fileURL: url)
        guard var config = loaded(store.load()) else { return expect(false, "valid file loads") }
        expectEqual(config.endpoints.map(\.alias), ["mac", "gpu-01"], "contents")
        // Twice: the second save must accept the file written by the first.
        for collapsed in [true, false] {
            config.groups[0].isCollapsed = collapsed
            try store.save(config)
            expectEqual(loaded(ConfigStore(fileURL: url).load())?.groups[0].isCollapsed, collapsed, "saved")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        expectEqual(names, ["workspace.json"], "no temporary files left")
    }
}

/// The bug this file exists for: a typo plus one click replaced the whole config with the sample.
@MainActor
func testFailedLoadNeverChangesTheFile() {
    let broken = ["", "{", edited(#""order": 0, "#, ""), edited(#""ep_b", "alias""#, #""ep_a", "alias""#)]
    for contents in broken {
        withFile(contents) { url in
            let store = ConfigStore(fileURL: url)
            expect(saveFails(store), "save before any load")
            expect(problem(store.load()) != nil, "load fails")
            expect(saveFails(store) && saveFails(store, .empty), "save after a failed load")
            expectEqual(try Data(contentsOf: url), Data(contents.utf8), "file bytes")

            try Data(validJSON.utf8).write(to: url)
            expect(saveFails(store), "fixed file is safe until it is loaded")
            guard let config = loaded(store.load()) else { return expect(false, "fixed file loads") }
            try store.save(config)
        }
    }
}

@MainActor
func testFailedReloadLocksTheFileAgain() {
    withFile(validJSON) { url in
        let store = ConfigStore(fileURL: url)
        guard let config = loaded(store.load()) else { return expect(false, "valid file loads") }
        try Data("{".utf8).write(to: url)
        expect(problem(store.load()) != nil, "reload fails")
        expect(saveFails(store, config), "save after a failed reload")
        expectEqual(try Data(contentsOf: url), Data("{".utf8), "file bytes")
    }
}

@MainActor
func testUnreadableFiles() {
    withFile(validJSON) { url in
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        let store = ConfigStore(fileURL: url)
        let text = problem(store.load())?.issues.first ?? "none"
        expect(text.contains("permission"), "permission message: \(text)")
        expect(saveFails(store), "save over an unreadable file")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        expectEqual(try Data(contentsOf: url), Data(validJSON.utf8), "file bytes")
    }
    withFile(nil) { url in
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: "/nonexistent/workspace.json")
        let store = ConfigStore(fileURL: url)
        expectEqual(problem(store.load())?.issues, ["The file is a link to a file that does not exist."], "broken link")
        expect(saveFails(store), "save over a broken link")
    }
}

/// The user edits the file while the app runs; the app's older copy must not replace the edit.
@MainActor
func testEditWhileRunningIsKept() {
    withFile(validJSON) { url in
        let store = ConfigStore(fileURL: url)
        guard let config = loaded(store.load()) else { return expect(false, "valid file loads") }
        let edit = edited("Demo", "Renamed")
        try Data(edit.utf8).write(to: url)
        expect(saveFails(store, config), "save over an edit")
        expectEqual(try Data(contentsOf: url), Data(edit.utf8), "file bytes")
    }
    withFile(nil) { url in
        let store = ConfigStore(fileURL: url)
        _ = store.load()
        try Data(validJSON.utf8).write(to: url)
        expect(saveFails(store), "save over a file created since launch")
        expectEqual(try Data(contentsOf: url), Data(validJSON.utf8), "file bytes")
    }
}

// MARK: - Messages

func testDecodingMessages() {
    expectEqual(issues(""), ["The file is empty."], "empty")
    expectEqual(issues(edited(#""order": 0, "#, "")), ["groups[0]: missing field “order”"], "missing field")
    expectEqual(issues("{\"version\": 1}"), ["top level: missing field “endpoints”"], "missing top-level field")
    expectEqual(issues("[]"), ["top level: expected an object { }"], "wrong top level")
    expectEqual(issues(edited(#""order": 0"#, #""order": "0""#)), ["groups[0].order: expected a whole number"], "wrong type")
    expectEqual(issues(edited(#""order": 0"#, #""order": null"#)),
                ["groups[0].order: expected a whole number, found null"], "null")
    expectEqual(issues(edited(#""tabOrder": []"#, #""tabOrder": {}"#)), ["projects[0].tabOrder: expected a list [ ]"], "not a list")
    expectEqual(issues(edited(#""backendKind": "herdr", "sshTarget""#, #""backendKind": "tmux", "sshTarget""#)),
                ["endpoints[1].backendKind: unknown value “tmux”"], "unknown enum value")
}

func testInvalidJSONSaysWhere() {
    // Foundation reports the first one as line 4, column 0.
    expectEqual(issues("{\n  \"groups\": [\n    {]\n}"),
                ["Invalid JSON: Unexpected character ']' at line 3, column 6"], "end of a line")
    expectEqual(issues("{\n\"groups\" []}"),
                ["Invalid JSON: Unexpected character '[' in object at line 2, column 10"], "missing colon")
    expectEqual(issues("{\"groups\": ["), ["Invalid JSON: Unexpected end of file"], "truncated")
}

func testDuplicateIDs() {
    expectEqual(issues(edited(#""id": "ep_b""#, #""id": "ep_a""#)),
                ["endpoints[1]: id “ep_a” is already used by endpoints[0]"], "endpoint")
    let both = edited(#""id": "prj_b""#, #""id": "prj_a""#).replacingOccurrences(of: #""id": "wr_b""#, with: #""id": "wr_a""#)
    expectEqual(issues(both), ["projects[1]: id “prj_a” is already used by projects[0]",
                               "workRoots[1]: id “wr_a” is already used by workRoots[0]"], "all are listed")
}

/// These worked before the checks were added, so they must keep loading.
func testTolerableConfigsStillLoad() {
    expectEqual(issues(validJSON), [], "without the newer optional fields")
    expectEqual(issues(edited(#""groupID": "grp_a""#, #""groupID": "grp_x""#)), [], "project in an unknown group")
    expectEqual(issues(edited(#""projectID": "prj_a""#, #""projectID": "prj_x""#)), [], "work root of an unknown project")
    expectEqual(issues(edited(#""endpointID": "ep_b""#, #""endpointID": "ep_x""#)), [], "work root on an unknown endpoint")
    let group = #"{"id": "grp_a", "name": "Work", "order": 0, "isCollapsed": false}"#
    expectEqual(issues(edited(group, "\(group), \(group)")), [], "repeated group")
}

func testPaneMessage() {
    let url = URL(fileURLWithPath: "/tmp/demo/workspace.json")
    let message = ConfigProblem(issues: (1...7).map { "issue \($0)" }).paneMessage(fileURL: url)
    expectEqual(message.title, "workspace.json could not be loaded", "title")
    expect(message.detail?.hasPrefix("issue 1\n") == true, "issues come first")
    expect(message.detail?.contains("issue 5\n…and 2 more\n") == true, "long lists are cut")
    expectEqual(message.reason, "/tmp/demo/workspace.json", "path")
    expectEqual(message.actions, [.retryNow, .showInFinder], "actions")
}

// MARK: - Registry

func configStoreTests() -> [(String, () -> Void)] {
    [
        ("missingFileIsFirstLaunch", { MainActor.assumeIsolated { testMissingFileIsFirstLaunch() } }),
        ("validFileLoadsAndSaves", { MainActor.assumeIsolated { testValidFileLoadsAndSaves() } }),
        ("failedLoadNeverChangesTheFile", { MainActor.assumeIsolated { testFailedLoadNeverChangesTheFile() } }),
        ("failedReloadLocksTheFileAgain", { MainActor.assumeIsolated { testFailedReloadLocksTheFileAgain() } }),
        ("unreadableFiles", { MainActor.assumeIsolated { testUnreadableFiles() } }),
        ("editWhileRunningIsKept", { MainActor.assumeIsolated { testEditWhileRunningIsKept() } }),
        ("decodingMessages", testDecodingMessages),
        ("invalidJSONSaysWhere", testInvalidJSONSaysWhere),
        ("duplicateIDs", testDuplicateIDs),
        ("tolerableConfigsStillLoad", testTolerableConfigsStillLoad),
        ("paneMessage", testPaneMessage),
    ]
}

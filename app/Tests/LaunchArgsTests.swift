import Foundation

// Tests for the command line, above all which workspace.json is used and what happens if it is missing.

private func parse(_ arguments: String...) -> LaunchArgs? {
    try? LaunchArgs.parse(["ReGroup"] + arguments)
}

func testArguments() {
    expectEqual(parse(), LaunchArgs(), "none")
    expectEqual(parse("--config", "/a.json", "--bridge", "/b"), LaunchArgs(configPath: "/a.json", bridgePath: "/b"), "both")
    expectEqual(parse("-NSDocumentRevisionsDebugMode", "YES", "--config", "a.json"), LaunchArgs(configPath: "a.json"), "others are ignored")
}

func testConfigWithoutPathIsRejected() {
    expect(parse("--config") == nil, "last argument")
    expect(parse("--config", "") == nil, "empty, such as an unset shell variable")
    expect(parse("--config", "--bridge", "/b") == nil, "followed by another option")
}

@MainActor
func testMissingExplicitFileIsReported() {
    withFile(nil) { url in
        guard let store = parse("--config", url.path)?.makeConfigStore() else { return expect(false, "parses") }
        expectEqual(store.fileURL.path, url.path, "path")
        for _ in 1...2 { // at launch and on ⌘R
            expectEqual(problem(store.load()), .missingFile, "missing file")
            expect((try? store.save(ConfigStore.defaultSampleConfig())) == nil, "save fails")
            expect(!FileManager.default.fileExists(atPath: url.path), "nothing is written")
        }
        try Data(validJSON.utf8).write(to: url)
        guard let config = loaded(store.load()) else { return expect(false, "loads once the file is there") }
        try store.save(config)
    }
}

/// Without `--config` nothing changes: a missing file is a first launch. Only the path is checked for
/// the real default store, so the test never touches the user's file.
@MainActor
func testDefaultFileMayBeMissing() {
    expectEqual(parse()?.makeConfigStore().fileURL, ConfigStore.defaultConfigURL(), "default path")
    withFile(nil) { url in
        guard case .missing = ConfigStore(fileURL: url).load() else { return expect(false, "first launch") }
    }
}

func testMissingFileMessage() {
    let message = ConfigProblem.missingFile.paneMessage(fileURL: URL(fileURLWithPath: "/tmp/demo/typo.json"))
    expectEqual(message.title, "typo.json could not be loaded", "title")
    expect(message.detail?.contains("does not exist") == true, "problem")
    expect(message.detail?.contains("unchanged") == false, "does not claim there is a file")
    expectEqual(message.reason, "/tmp/demo/typo.json", "path")
    expectEqual(message.actions, [.retryNow], "nothing to show in Finder")
}

func launchArgsTests() -> [(String, () -> Void)] {
    [
        ("arguments", testArguments),
        ("configWithoutPathIsRejected", testConfigWithoutPathIsRejected),
        ("missingExplicitFileIsReported", { MainActor.assumeIsolated { testMissingExplicitFileIsReported() } }),
        ("defaultFileMayBeMissing", { MainActor.assumeIsolated { testDefaultFileMayBeMissing() } }),
        ("missingFileMessage", testMissingFileMessage),
    ]
}

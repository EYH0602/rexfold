import Foundation

// Fields of workspace.json that the app does not know must survive a save, exactly as written.

// MARK: - Fixtures

/// Every level has a field the app does not know (`note…`, `future`).
private let annotatedJSON = #"""
{
  "version": 1,
  "note": "top",
  "future": {"on": true, "off": false, "nothing": null, "list": [1, true, 1.10, {"deep": 0.1}], "text": "a/b \u00e9 é"},
  "big": 12345678901234567890123, "huge": 1e999, "exact": 9007199254740993, "zero": 1.0,
  "endpoints": [
    {"id": "ep_a", "alias": "mac", "backendKind": "herdr", "note": "ep_a"},
    {"id": "ep_b", "alias": "gpu-01", "backendKind": "herdr", "sshTarget": "gpu-01", "note": "ep_b"}
  ],
  "groups": [{"id": "grp_a", "name": "Work", "order": 0, "isCollapsed": false, "note": "grp_a"}],
  "projects": [
    {"id": "prj_a", "groupID": "grp_a", "name": "Demo", "isCollapsed": false, "note": "prj_a", "tabOrder": [
      {"endpointID": "ep_a", "backendKind": "herdr", "sessionID": "w1", "tabID": "t1", "note": "t1"},
      {"endpointID": "ep_a", "backendKind": "herdr", "sessionID": "w1", "tabID": "t2", "note": "t2"}
    ], "lastSelectedWorkRootID": "wr_a", "lastActiveTabKey": "ep_a|w1|t1"},
    {"id": "prj_b", "groupID": "grp_a", "name": "Other", "isCollapsed": false, "tabOrder": [], "note": "prj_b"}
  ],
  "workRoots": [
    {"id": "wr_a", "projectID": "prj_a", "alias": "mac", "endpointID": "ep_a", "remoteSessionID": "w1", "workingDirectory": "/", "branchHint": null, "note": "wr_a"},
    {"id": "wr_b", "projectID": "prj_a", "alias": "gpu", "endpointID": "ep_b", "remoteSessionID": "w1", "workingDirectory": "/", "branchHint": "main", "note": "wr_b"}
  ]
}
"""#

/// Loads `contents`, applies `change`, saves, and returns the saved text.
@MainActor
private func saved(_ contents: String, _ change: (inout WorkspaceConfig) -> Void) -> String {
    var result = ""
    withFile(contents) { url in
        let store = ConfigStore(fileURL: url)
        guard var config = loaded(store.load()) else { return expect(false, "fixture loads") }
        change(&config)
        try store.save(config)
        // A second save must neither lose nor repeat anything.
        let first = try Data(contentsOf: url)
        try store.save(config)
        expectEqual(try Data(contentsOf: url), first, "second save")
        guard case .loaded = ConfigStore(fileURL: url).load() else { return expect(false, "saved file loads") }
        result = String(decoding: first, as: UTF8.self)
    }
    return result
}

private struct Lists: Decodable {
    struct Entry: Decodable { var id: String; var name: String?; var note: String? }
    let endpoints: [Entry], groups: [Entry], projects: [Entry], workRoots: [Entry]
}

/// "id:note" (or "name:note") of each entry of a list, in file order.
private func notes(_ json: String, _ list: KeyPath<Lists, [Lists.Entry]>, byName: Bool = false) -> [String] {
    guard let lists = try? JSONDecoder().decode(Lists.self, from: Data(json.utf8)) else { return ["not valid"] }
    return lists[keyPath: list].map { "\((byName ? $0.name : $0.id) ?? "-"):\($0.note ?? "-")" }
}

// MARK: - Tests

@MainActor
func testUnknownFieldsSurviveAtEveryLevel() {
    let text = saved(annotatedJSON) { $0.groups[0].isCollapsed = true; $0.selectedProjectID = .init(rawValue: "prj_b") }
    expect(text.contains(#""isCollapsed" : true"#) && text.contains(#""selectedProjectID" : "prj_b""#), "change saved")
    expect(text.contains(#""note" : "top""#), "top level")
    expectEqual(notes(text, \.endpoints), ["ep_a:ep_a", "ep_b:ep_b"], "endpoints")
    expectEqual(notes(text, \.groups), ["grp_a:grp_a"], "groups")
    expectEqual(notes(text, \.projects), ["prj_a:prj_a", "prj_b:prj_b"], "projects")
    expectEqual(notes(text, \.workRoots), ["wr_a:wr_a", "wr_b:wr_b"], "work roots")
}

@MainActor
func testUnknownValuesAreKeptExactly() {
    let text = saved(annotatedJSON) { _ in }
    for line in [#""on" : true"#, #""off" : false"#, #""nothing" : null"#, #""big" : 12345678901234567890123"#,
                 #""huge" : 1e999"#, #""exact" : 9007199254740993"#, #""zero" : 1.0"#, #""deep" : 0.1"#,
                 "      1,\n      true,\n      1.10,\n", #""text" : "a/b \u00e9 é""#] {
        expect(text.contains(line), "keeps \(line)")
    }
}

@MainActor
func testKnownFieldsSetToNilAreRemoved() {
    let text = saved(annotatedJSON) {
        $0.projects[0].lastSelectedWorkRootID = nil
        $0.projects[0].lastActiveTabKey = nil
        $0.workRoots[1].branchHint = nil
    }
    expect(!text.contains("lastSelectedWorkRootID") && !text.contains("lastActiveTabKey"), "project fields")
    expect(!text.contains(#""branchHint" : "main""#), "work root field")
    expectEqual(notes(text, \.projects), ["prj_a:prj_a", "prj_b:prj_b"], "notes stay")
}

@MainActor
func testMovedAddedAndRemovedEntries() {
    let text = saved(annotatedJSON) {
        $0.endpoints.reverse()
        $0.endpoints.append(EndpointConfig(id: .init(rawValue: "ep_c"), alias: "new", backendKind: .herdr))
        $0.projects.removeFirst()
        $0.workRoots.reverse()
        $0.workRoots[0].alias = "renamed"
    }
    expectEqual(notes(text, \.endpoints), ["ep_b:ep_b", "ep_a:ep_a", "ep_c:-"], "moved and added")
    expectEqual(notes(text, \.projects), ["prj_b:prj_b"], "removed")
    expectEqual(notes(text, \.workRoots), ["wr_b:wr_b", "wr_a:wr_a"], "moved and changed")
}

@MainActor
func testTabOrderKeepsUnknownFields() {
    let text = saved(annotatedJSON) { $0.projects[0].tabOrder.reverse() }
    let first = text.range(of: #""note" : "t2""#), second = text.range(of: #""note" : "t1""#)
    expect(first != nil && second != nil && first!.lowerBound < second!.lowerBound, "notes move with their tabs")
}

@MainActor
func testRepeatedGroupIDs() {
    func groups(_ entries: (name: String, note: String)...) -> String {
        let list = entries.map {
            #"{"id": "grp_a", "name": "\#($0.name)", "order": 0, "isCollapsed": false, "note": "\#($0.note)"}"#
        }
        return edited(#"{"id": "grp_a", "name": "Work", "order": 0, "isCollapsed": false}"#, list.joined(separator: ", "))
    }
    let different = groups(("One", "1"), ("Two", "2"), ("Three", "3"))
    expectEqual(notes(saved(different) { $0.groups[0].isCollapsed.toggle() }, \.groups, byName: true),
                ["One:1", "Two:2", "Three:3"], "one changed")
    expectEqual(notes(saved(different) { $0.groups.reverse() }, \.groups, byName: true),
                ["Three:3", "Two:2", "One:1"], "moved")
    expectEqual(notes(saved(different) { $0.groups.removeFirst() }, \.groups, byName: true),
                ["Two:2", "Three:3"], "one removed")
    // Equal except for the note: only the position tells them apart.
    let equal = groups(("Same", "1"), ("Same", "2"))
    for changed in [0, 1] {
        expectEqual(notes(saved(equal) { $0.groups[changed].isCollapsed.toggle() }, \.groups, byName: true),
                    ["Same:1", "Same:2"], "equal groups, \(changed) changed")
    }
}

@MainActor
func testFormatIsUnchanged() {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    withFile(annotatedJSON) { url in
        guard let config = loaded(ConfigStore(fileURL: url).load()) else { return expect(false, "fixture loads") }
        let expected = try encoder.encode(config)
        expectEqual(try JSONText(expected).prettyPrinted(), expected, "same layout as JSONEncoder")
    }
    let text = saved(validJSON) { _ in }
    withFile(validJSON) { url in
        guard let config = loaded(ConfigStore(fileURL: url).load()) else { return expect(false, "fixture loads") }
        expectEqual(text, String(decoding: try encoder.encode(config), as: UTF8.self), "file without unknown fields")
    }
}

/// What JSONDecoder accepts and a hand-edited file may contain.
@MainActor
func testUnusualButValidJSON() {
    let text = saved("\u{FEFF}" + edited(#""version": 1,"#, #""version": 1, "v\"1": "}]\\", "\u006eote": [], "empty": {},"#)
        .replacingOccurrences(of: "\"tabOrder\": []}\n  ]", with: "\"tabOrder\": [],}\n  ,]")) { _ in }
    expect(text.contains(#""v\"1" : "}]\\""#) && text.contains(#""\u006eote" : ["#) && text.contains(#""empty" : {"#), "kept")
    let twice = saved(edited(#""name": "Demo""#, #""name": "Demo", "name": "Ignored""#)) { $0.projects[0].name = "New" }
    expect(twice.contains(#""name" : "New""#) && !twice.contains("Ignored") && !twice.contains("Demo"), "repeated known field")
}

/// JSONDecoder also reads UTF-16. Its unknown fields cannot be carried over, so it is not replaced.
@MainActor
func testFileInAnotherEncodingIsNotReplaced() {
    withFile(nil) { url in
        let data = annotatedJSON.data(using: .utf16)!
        try data.write(to: url)
        let store = ConfigStore(fileURL: url)
        guard let config = loaded(store.load()) else { return expect(false, "loads") }
        do {
            try store.save(config)
            expect(false, "save must fail")
        } catch {
            expectEqual(error.localizedDescription, "The file is not UTF-8 text.", "reason")
        }
        expectEqual(try Data(contentsOf: url), data, "file bytes")
    }
}

// MARK: - Registry

func unknownFieldTests() -> [(String, () -> Void)] {
    [
        ("surviveAtEveryLevel", { MainActor.assumeIsolated { testUnknownFieldsSurviveAtEveryLevel() } }),
        ("valuesAreKeptExactly", { MainActor.assumeIsolated { testUnknownValuesAreKeptExactly() } }),
        ("knownFieldsSetToNilAreRemoved", { MainActor.assumeIsolated { testKnownFieldsSetToNilAreRemoved() } }),
        ("movedAddedAndRemovedEntries", { MainActor.assumeIsolated { testMovedAddedAndRemovedEntries() } }),
        ("tabOrderKeepsUnknownFields", { MainActor.assumeIsolated { testTabOrderKeepsUnknownFields() } }),
        ("repeatedGroupIDs", { MainActor.assumeIsolated { testRepeatedGroupIDs() } }),
        ("formatIsUnchanged", { MainActor.assumeIsolated { testFormatIsUnchanged() } }),
        ("unusualButValidJSON", { MainActor.assumeIsolated { testUnusualButValidJSON() } }),
        ("fileInAnotherEncodingIsNotReplaced", { MainActor.assumeIsolated { testFileInAnotherEncodingIsNotReplaced() } }),
    ]
}

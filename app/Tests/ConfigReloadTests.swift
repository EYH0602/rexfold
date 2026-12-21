import AppKit

// Tests for edits of workspace.json while the app runs: refused saves, reloading, and the notice.

// MARK: - Helpers

/// Notice for saving `config` now, or nil if it was saved.
@MainActor
private func notice(_ store: ConfigStore, _ config: WorkspaceConfig) -> ConfigNotice? {
    do {
        try store.save(config)
        return nil
    } catch {
        return ConfigNotice(saveError: error, fileName: "workspace.json")
    }
}

@MainActor
private func withLoadedStore(_ body: (URL, ConfigStore, WorkspaceConfig) throws -> Void) {
    withFile(validJSON) { url in
        let store = ConfigStore(fileURL: url)
        guard let config = loaded(store.load()) else { return expect(false, "fixture loads") }
        try body(url, store, config)
    }
}

private func write(_ text: String, to url: URL) throws {
    try Data(text.utf8).write(to: url)
}

private func config(_ json: String = validJSON) -> WorkspaceConfig {
    (try? WorkspaceConfig.parse(Data(json.utf8))) ?? .empty
}

private let projectA = ProjectID(rawValue: "prj_a"), projectB = ProjectID(rawValue: "prj_b")

/// Endpoints dropped when `json` replaces the fixture.
private func dropped(_ json: String) -> [String] {
    ConfigReload(from: config(), to: config(json), current: .init()).droppedEndpoints.map(\.rawValue).sorted()
}

// MARK: - Store

@MainActor
func testReloadAfterAnEditMakesSavingWorkAgain() {
    withLoadedStore { url, store, config in
        let edit = edited("Demo", "Renamed")
        try write(edit, to: url)
        expectEqual(notice(store, config)?.action, .reload, "save is refused")
        expectEqual(try String(contentsOf: url, encoding: .utf8), edit, "edit is kept")

        guard var reloaded = store.reload().flatMap(loaded) else { return expect(false, "edit loads") }
        expectEqual(reloaded.projects[0].name, "Renamed", "file wins")
        reloaded.groups[0].isCollapsed = true
        expectEqual(notice(store, reloaded), nil, "saving works again")
        let result = loaded(ConfigStore(fileURL: url).load())
        expectEqual(result?.projects[0].name, "Renamed", "edit is still there")
        expectEqual(result?.groups[0].isCollapsed, true, "change is saved")
        expect(store.reload() == nil, "nothing new after the app's own save")
    }
}

@MainActor
func testInvalidEditKeepsTheRunningConfig() {
    withLoadedStore { url, store, config in
        let broken = edited(#""order": 0, "#, "")
        try write(broken, to: url)
        for _ in 1...2 {
            expect(notice(store, config)?.text.contains("groups[0]: missing field “order”") == true, "refused save says why")
            expectEqual(store.reload().flatMap(problem)?.issues, ["groups[0]: missing field “order”"], "reload fails")
        }
        expectEqual(try String(contentsOf: url, encoding: .utf8), broken, "file bytes")

        try write(validJSON, to: url)
        expect(store.reload() == nil, "undoing the edit leaves nothing to load")
        expectEqual(notice(store, config), nil, "and the running config can be saved")

        try write(broken, to: url)
        _ = store.reload()
        try write(edited("Demo", "Fixed"), to: url)
        expectEqual(notice(store, config)?.action, .reload, "a fixed edit is still not overwritten")
        expectEqual(store.reload().flatMap(loaded)?.projects[0].name, "Fixed", "fixed edit loads")
    }
}

/// Formatting and fields the app does not know are not worth a notice, but must not get lost either.
@MainActor
func testEditWithTheSameMeaningIsTakenOver() {
    withLoadedStore { url, store, config in
        try write(edited(#""name": "Demo""#, #""name"   :   "Demo", "note": "mine""#), to: url)
        var changed = config
        changed.groups[0].isCollapsed = true
        expectEqual(notice(store, changed), nil, "saved without a notice")
        let text = try String(contentsOf: url, encoding: .utf8)
        expect(text.contains(#""note" : "mine""#) && text.contains(#""isCollapsed" : true"#), "edit and change are both there")

        try write(text + "\n\n", to: url)
        expect(store.reload() == nil, "nothing to load")
        expectEqual(notice(store, config), nil, "saves after reload")
    }
}

@MainActor
func testReloadOfAMissingFile() {
    withLoadedStore { url, store, config in
        try FileManager.default.removeItem(at: url)
        expect(store.reload() == nil, "a deleted file does not end the session")
        expectEqual(notice(store, config), nil, "the next save writes it again")
    }
    withFile(nil) { url in
        let store = ConfigStore(fileURL: url)
        _ = store.load()
        expect(store.reload() == nil, "still a first launch")
        try write(validJSON, to: url)
        expectEqual(store.reload().flatMap(loaded)?.projects.count, 2, "a file created meanwhile is loaded")
    }
}

@MainActor
func testSaveThroughASymbolicLink() {
    withLoadedStore { url, _, _ in
        let link = url.deletingLastPathComponent().appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "workspace.json")
        let store = ConfigStore(fileURL: link)
        guard var config = loaded(store.load()) else { return expect(false, "link loads") }
        config.groups[0].isCollapsed = true
        expectEqual(notice(store, config), nil, "saved")
        expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), "workspace.json", "still a link")
        expectEqual(loaded(ConfigStore(fileURL: url).load())?.groups[0].isCollapsed, true, "target has the change")
    }
}

// MARK: - Notice

@MainActor
func testOtherSaveFailures() {
    withLoadedStore { url, store, config in
        let dir = url.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir)
        let shown = notice(store, config)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        expectEqual(shown?.text, "workspace.json could not be saved: ReGroup may not write to its folder. "
            + "Selected tabs and tab order are kept only until you quit.", "permission")
        expectEqual(shown?.action, .saveAgain, "action")
        expectEqual(notice(store, config), nil, "saves once the folder is writable")
    }
    let full = ConfigNotice(saveError: CocoaError(.fileWriteOutOfSpace), fileName: "workspace.json")
    expect(full?.text.contains("The disk is full.") == true, "disk full")
    expectEqual(ConfigNotice(saveError: ConfigSaveError.notLoaded, fileName: "a"), nil, "the pane area explains this one")
}

func testNoticeWording() {
    let changed = ConfigNotice(saveError: ConfigSaveError.changedOnDisk(problem: nil), fileName: "workspace.json")
    expectEqual(changed, ConfigNotice(text: "workspace.json was changed outside ReGroup, so selected tabs and tab order "
        + "are no longer saved. Reload (⌘R) uses the edited file and drops the unsaved changes.", action: .reload), "changed")
    let invalid = ConfigNotice(invalidEdit: ConfigProblem(issues: ["The file is empty.", "two"]), fileName: "workspace.json")
    expectEqual(invalid, ConfigNotice(text: "workspace.json was changed outside ReGroup and cannot be loaded: The file is empty "
        + "(and 1 more). ReGroup keeps running with the previous settings and saves nothing. Fix the file, then reload (⌘R).",
        detail: "The file is empty.\ntwo", action: .reload, showsFile: true), "invalid")
}

@MainActor
func testNoticeViewHasItsOwnRow() {
    var actions: [ConfigNotice.Action] = []
    let view = ConfigNoticeView(onAction: { actions.append($0) }, onShowFile: {})
    let below = NSView(), root = NSView(frame: NSRect(x: 0, y: 0, width: 532, height: 400)) // smallest window
    below.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(view)
    root.addSubview(below)
    NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: root.topAnchor), below.topAnchor.constraint(equalTo: view.bottomAnchor),
        below.bottomAnchor.constraint(equalTo: root.bottomAnchor),
    ] + [view, below].flatMap {
        [$0.leadingAnchor.constraint(equalTo: root.leadingAnchor), $0.trailingAnchor.constraint(equalTo: root.trailingAnchor)]
    })
    func height() -> CGFloat { root.layoutSubtreeIfNeeded(); return view.frame.height }

    expectEqual(height(), 0, "no notice, no space")
    view.update(ConfigNotice(saveError: ConfigSaveError.changedOnDisk(problem: nil), fileName: "workspace.json"))
    expect(height() >= 30 && height() < 100, "height with notice: \(height())")
    expect(view.fittingSize.width < 532, "long text does not widen the window: \(view.fittingSize.width)")
    expectEqual(below.frame.height, 400 - height(), "terminals are below, not covered")
    let button = view.subviews.compactMap { $0 as? NSStackView }.first?.arrangedSubviews.last as? NSButton
    expect(button?.refusesFirstResponder == true, "button does not take focus")
    button?.performClick(nil)
    expectEqual(actions, [.reload], "action")
    view.update(nil)
    expectEqual(height(), 0, "space is given back")
}

// MARK: - Reload decisions

func testOnlyChangedEndpointsAreDropped() {
    expectEqual(dropped(validJSON), [], "same file")
    expectEqual(dropped(edited(#""alias": "gpu-01""#, #""alias": "renamed""#)), [], "display name")
    expectEqual(dropped(edited(#""name": "Demo""#, #""name": "Renamed""#)), [], "project name")
    expectEqual(dropped(edited(#""sshTarget": "gpu-01""#, #""sshTarget": "gpu-02""#)), ["ep_b"], "ssh target")
    let settings = [#""socketPath": "/tmp/s""#, #""sessionName": "x""#, #""herdrBin": "/h""#, #""simulatedOffline": true"#,
                    #""remoteSocketPath": "/r""#]
    for setting in settings {
        expectEqual(dropped(edited(#""alias": "mac", "#, #""alias": "mac", \#(setting), "#)), ["ep_a"], setting)
    }
    expectEqual(dropped(edited(#""id": "ep_a""#, #""id": "ep_new""#)), ["ep_a"], "removed; a new one is not dropped")
    expectEqual(ConfigReload(from: config(), to: .empty, current: .init()).droppedEndpoints.count, 2, "all removed")
}

func testSelectionAfterReload() {
    let filter = WorkRootID(rawValue: "wr_b")
    let current = WorkspaceSelection(projectID: projectA, workRootFilter: filter, activeTabKeyByProject: [projectA: "ep_a|w1|t2"])
    var old = config()
    old.selectedProjectID = projectA
    old.projects[0].lastActiveTabKey = "ep_a|w1|t1"

    expectEqual(ConfigReload(from: old, to: old, current: current).selection, current, "window stays as it is")

    var new = old
    new.selectedProjectID = projectB
    new.projects[0].lastActiveTabKey = "ep_a|w1|t3"
    let moved = ConfigReload(from: old, to: new, current: current).selection
    expectEqual(moved, WorkspaceSelection(projectID: projectB, activeTabKeyByProject: [projectA: "ep_a|w1|t3"]), "file wins")

    new = old
    new.workRoots.removeAll { $0.id == filter }
    expectEqual(ConfigReload(from: old, to: new, current: current).selection.workRootFilter, nil, "filtered work root removed")

    new = old
    new.projects.removeFirst()
    let removed = ConfigReload(from: old, to: new, current: current).selection
    expectEqual(removed, WorkspaceSelection(projectID: projectB), "selected project removed")

    let launch = ConfigReload(from: .empty, to: old, current: .init()).selection
    expectEqual(launch, WorkspaceSelection(projectID: projectA, activeTabKeyByProject: [projectA: "ep_a|w1|t1"]), "launch")
}

// MARK: - Registry

func configReloadTests() -> [(String, () -> Void)] {
    [
        ("reloadAfterAnEditMakesSavingWorkAgain", { MainActor.assumeIsolated { testReloadAfterAnEditMakesSavingWorkAgain() } }),
        ("invalidEditKeepsTheRunningConfig", { MainActor.assumeIsolated { testInvalidEditKeepsTheRunningConfig() } }),
        ("editWithTheSameMeaningIsTakenOver", { MainActor.assumeIsolated { testEditWithTheSameMeaningIsTakenOver() } }),
        ("reloadOfAMissingFile", { MainActor.assumeIsolated { testReloadOfAMissingFile() } }),
        ("saveThroughASymbolicLink", { MainActor.assumeIsolated { testSaveThroughASymbolicLink() } }),
        ("otherSaveFailures", { MainActor.assumeIsolated { testOtherSaveFailures() } }),
        ("noticeWording", testNoticeWording),
        ("noticeViewHasItsOwnRow", { MainActor.assumeIsolated { testNoticeViewHasItsOwnRow() } }),
        ("onlyChangedEndpointsAreDropped", testOnlyChangedEndpointsAreDropped),
        ("selectionAfterReload", testSelectionAfterReload),
    ]
}

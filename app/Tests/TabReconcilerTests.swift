import Foundation

// Unit tests for TabReconciler (pure snapshot -> project tab model).
// Compiled together with Models.swift, SessionBackend.swift and TabReconciler.swift by app/test.sh.
// Harness and runner live in TestRunner.swift.

// MARK: - Fixtures

let epMac = EndpointID(rawValue: "ep_mac")
let epGPU = EndpointID(rawValue: "ep_gpu")
let prjA = ProjectID(rawValue: "prj_a")
let prjB = ProjectID(rawValue: "prj_b")
let wrMac = WorkRootID(rawValue: "wr_mac")
let wrGPU = WorkRootID(rawValue: "wr_gpu")
let wrB = WorkRootID(rawValue: "wr_b")

func endpoint(_ id: EndpointID, _ alias: String) -> EndpointConfig {
    EndpointConfig(id: id, alias: alias, backendKind: .herdr, socketPath: nil, sshTarget: nil,
                   sessionName: nil, herdrBin: nil, simulatedOffline: nil)
}

func project(_ id: ProjectID, tabOrder: [RemoteRef] = []) -> Project {
    Project(id: id, groupID: GroupID(rawValue: "g"), name: id.rawValue, isCollapsed: false,
            tabOrder: tabOrder, lastSelectedWorkRootID: nil)
}

func root(_ id: WorkRootID, _ prj: ProjectID, _ ep: EndpointID, ws: String) -> WorkRoot {
    WorkRoot(id: id, projectID: prj, alias: id.rawValue, endpointID: ep, remoteSessionID: ws,
             workingDirectory: "/", branchHint: nil)
}

/// Project A spans two machines (mac ws "w1", gpu ws "w1"); project B lives on mac ws "w2".
func baseConfig(tabOrderA: [RemoteRef] = []) -> WorkspaceConfig {
    WorkspaceConfig(
        endpoints: [endpoint(epMac, "mac"), endpoint(epGPU, "gpu-01")],
        groups: [],
        projects: [project(prjA, tabOrder: tabOrderA), project(prjB)],
        workRoots: [root(wrMac, prjA, epMac, ws: "w1"), root(wrGPU, prjA, epGPU, ws: "w1"),
                    root(wrB, prjB, epMac, ws: "w2")],
        selectedProjectID: prjA
    )
}

func tab(_ id: String, ws: String, label: String = "", number: Int) -> HerdrTab {
    HerdrTab(tabID: id, workspaceID: ws, label: label, number: number, agentStatus: "idle", focused: false)
}

func pane(_ id: String, tab: String, ws: String, title: String = "shell", status: String = "idle",
          agent: String? = nil, seq: Int? = nil) -> HerdrPane {
    HerdrPane(paneID: id, tabID: tab, workspaceID: ws, terminalID: "term-\(id)", title: title, cwd: "/",
              agent: agent, agentStatus: status, focused: false, completionSeq: seq)
}

func snapshot(tabs: [HerdrTab], panes: [HerdrPane], layouts: [HerdrLayout] = []) -> BackendSnapshot {
    BackendSnapshot(workspaces: [], tabs: tabs, panes: panes, layouts: layouts)
}

func reconciler(
    config: WorkspaceConfig = baseConfig(),
    online: [EndpointID: ConnectivityState] = [epMac: .online, epGPU: .online],
    snaps: [EndpointID: BackendSnapshot],
    seen: [String: Int] = [:],
    bridge: [String: BridgeState] = [:]
) -> TabReconciler {
    TabReconciler(config: config, connectivityByEndpoint: online, snapshotsByEndpoint: snaps,
                  seenCompletionSeqByPane: seen, bridgeStateByPane: bridge)
}

func run(_ r: TabReconciler, prev: [ProjectID: [TabRecord]] = [:],
         active: [ProjectID: String] = [:]) -> TabReconciler.Result {
    r.reconcile(previousTabsByProject: prev, activeTabKeyByProject: active)
}

let macSnap = snapshot(
    tabs: [tab("t1", ws: "w1", label: "dev", number: 1), tab("t2", ws: "w1", label: "tests", number: 2),
           tab("t9", ws: "w2", label: "notes", number: 1)],
    panes: [pane("p1", tab: "t1", ws: "w1"), pane("p2", tab: "t2", ws: "w1"), pane("p9", tab: "t9", ws: "w2")]
)
let gpuSnap = snapshot(
    tabs: [tab("g1", ws: "w1", label: "train", number: 1)],
    panes: [pane("gp1", tab: "g1", ws: "w1")]
)

// MARK: - Tests

func testAggregatesTabsAcrossMachinesPerProject() {
    let res = run(reconciler(snaps: [epMac: macSnap, epGPU: gpuSnap]))
    let a = res.tabsByProject[prjA] ?? []
    expectEqual(a.map(\.title).sorted(), ["dev", "tests", "train"], "project A tabs")
    expectEqual(a.first { $0.title == "train" }?.hostAlias, "gpu-01", "gpu tab host alias")
    expectEqual(a.first { $0.title == "dev" }?.workRootID, wrMac, "mac tab work root")
    expectEqual(res.tabsByProject[prjB]?.map(\.title), ["notes"], "project B only sees ws w2")
    expect(a.allSatisfy { !$0.isReadOnlyOffline }, "online tabs are writable")
}

func testSkipsTabsWithoutPanes() {
    let snap = snapshot(tabs: [tab("t1", ws: "w1", label: "dev", number: 1), tab("t3", ws: "w1", label: "empty", number: 3)],
                        panes: [pane("p1", tab: "t1", ws: "w1")])
    let res = run(reconciler(snaps: [epMac: snap]))
    expectEqual(res.tabsByProject[prjA]?.map(\.title), ["dev"], "pane-less tab skipped")
}

func testSkipsWorkRootWithUnknownEndpoint() {
    var cfg = baseConfig()
    cfg.endpoints.removeAll { $0.id == epGPU }
    let res = run(reconciler(config: cfg, snaps: [epMac: macSnap, epGPU: gpuSnap]))
    expectEqual(res.tabsByProject[prjA]?.map(\.title).sorted(), ["dev", "tests"], "gpu root ignored")
}

func testTabOrderWinsThenUnorderedKeepDiscoveryOrder() {
    let tTests = RemoteRef(endpointID: epMac, backendKind: .herdr, sessionID: "w1", tabID: "t2", paneID: nil, terminalID: nil)
    let tTrain = RemoteRef(endpointID: epGPU, backendKind: .herdr, sessionID: "w1", tabID: "g1", paneID: nil, terminalID: nil)
    let res = run(reconciler(config: baseConfig(tabOrderA: [tTrain, tTests]), snaps: [epMac: macSnap, epGPU: gpuSnap]))
    expectEqual(res.tabsByProject[prjA]?.map(\.title), ["train", "tests", "dev"], "tabOrder then remainder")
}

func testUnorderedTabsKeepHerdrNumberOrder() {
    let snap = snapshot(tabs: [tab("t2", ws: "w1", label: "alpha", number: 2), tab("t1", ws: "w1", label: "zeta", number: 1)],
                        panes: [pane("p1", tab: "t1", ws: "w1"), pane("p2", tab: "t2", ws: "w1")])
    let res = run(reconciler(snaps: [epMac: snap]))
    expectEqual(res.tabsByProject[prjA]?.map(\.title), ["zeta", "alpha"], "Herdr number order, not title")
}

func testUnorderedTabsFollowWorkRootConfigOrder() {
    // Config lists wr_mac before wr_gpu, so the mac tab comes first even though "alpha" < "zeta".
    let snap = snapshot(tabs: [tab("t1", ws: "w1", label: "zeta", number: 1)], panes: [pane("p1", tab: "t1", ws: "w1")])
    let gpu = snapshot(tabs: [tab("g1", ws: "w1", label: "alpha", number: 1)], panes: [pane("gp1", tab: "g1", ws: "w1")])
    let res = run(reconciler(snaps: [epMac: snap, epGPU: gpu]))
    expectEqual(res.tabsByProject[prjA]?.map(\.title), ["zeta", "alpha"], "work root order")
}

func testNumericDefaultLabelsDoNotReorder() {
    // Herdr labels new tabs with their number; "10" < "2" < "dev" as strings must not matter.
    let snap = snapshot(
        tabs: [tab("t1", ws: "w1", label: "dev", number: 1), tab("t2", ws: "w1", label: "2", number: 2),
               tab("t10", ws: "w1", label: "10", number: 10)],
        panes: [pane("p1", tab: "t1", ws: "w1"), pane("p2", tab: "t2", ws: "w1"), pane("p10", tab: "t10", ws: "w1")])
    let res = run(reconciler(snaps: [epMac: snap]))
    expectEqual(res.tabsByProject[prjA]?.map(\.title), ["dev", "2", "10"], "numeric labels keep number order")
}

// MARK: - New tab selection (Cmd-T)

func testCreatedTabIsSelectedByBackendID() {
    // Regression: Cmd-T used to pick the last tab in title order, not the tab Herdr just created.
    let before = snapshot(tabs: [tab("w1:t1", ws: "w1", label: "dev", number: 1), tab("w1:t2", ws: "w1", label: "tests", number: 2)],
                          panes: [pane("p1", tab: "w1:t1", ws: "w1"), pane("p2", tab: "w1:t2", ws: "w1")])
    let after = snapshot(tabs: before.tabs + [tab("w1:t3", ws: "w1", label: "3", number: 3)],
                         panes: before.panes + [pane("p3", tab: "w1:t3", ws: "w1")])
    let tabs = run(reconciler(snaps: [epMac: after, epGPU: gpuSnap])).tabsByProject[prjA] ?? []
    let macRoot = baseConfig().workRoots[0]
    expectEqual(TabReconciler.keyForCreatedTab(in: tabs, workRoot: macRoot, createdTabID: "w1:t3"),
                "ep_mac|w1|w1:t3", "selects created tab")
    expectEqual(tabs.last { $0.workRootID == wrMac }?.title, "3", "created tab is last in its work root")
}

func testCreatedTabMatchIsScopedToWorkRootEndpoint() {
    // Same tab ID on another machine must not be selected.
    let mac = snapshot(tabs: [tab("w1:t1", ws: "w1", label: "dev", number: 1)], panes: [pane("p1", tab: "w1:t1", ws: "w1")])
    let gpu = snapshot(tabs: [tab("w1:t1", ws: "w1", label: "train", number: 1), tab("w1:t2", ws: "w1", label: "2", number: 2)],
                       panes: [pane("g1", tab: "w1:t1", ws: "w1"), pane("g2", tab: "w1:t2", ws: "w1")])
    let tabs = run(reconciler(snaps: [epMac: mac, epGPU: gpu])).tabsByProject[prjA] ?? []
    let gpuRoot = baseConfig().workRoots[1]
    expectEqual(TabReconciler.keyForCreatedTab(in: tabs, workRoot: gpuRoot, createdTabID: "w1:t1"),
                "ep_gpu|w1|w1:t1", "matches on gpu endpoint only")
}

func testCreatedTabFallsBackToLastTabInWorkRoot() {
    let tabs = run(reconciler(snaps: [epMac: macSnap, epGPU: gpuSnap])).tabsByProject[prjA] ?? []
    let macRoot = baseConfig().workRoots[0]
    let lastMac = tabs.last { $0.workRootID == wrMac }?.id
    expectEqual(TabReconciler.keyForCreatedTab(in: tabs, workRoot: macRoot, createdTabID: nil), lastMac, "nil ID")
    expectEqual(TabReconciler.keyForCreatedTab(in: tabs, workRoot: macRoot, createdTabID: "not-yet-visible"), lastMac,
                "ID missing from snapshot")
    expect(TabReconciler.keyForCreatedTab(in: [], workRoot: macRoot, createdTabID: "x") == nil, "no tabs -> nil")
}

func testCreatedTabIDParsing() {
    // Shape observed from Herdr 0.9.5 tab.create over the socket.
    let result: [String: Any] = ["type": "tab_created",
                                 "tab": ["tab_id": "w1:t2", "workspace_id": "w1", "number": 2, "label": "2"],
                                 "root_pane": ["pane_id": "w1:p3"]]
    expectEqual(HerdrSocketClient.createdTabID(from: result), "w1:t2", "tab.tab_id")
    expect(HerdrSocketClient.createdTabID(from: [:]) == nil, "missing tab -> nil")
    expect(HerdrSocketClient.createdTabID(from: ["tab": ["tab_id": 2]]) == nil, "non-string ID -> nil")
}

func testEmptyLabelFallsBackToFirstPaneTitle() {
    let snap = snapshot(tabs: [tab("t1", ws: "w1", number: 1), tab("t2", ws: "w1", number: 2)],
                        panes: [pane("p1", tab: "t1", ws: "w1", title: "vim"), pane("p2", tab: "t2", ws: "w1", title: "")])
    let titles = run(reconciler(snaps: [epMac: snap])).tabsByProject[prjA]?.map(\.title) ?? []
    expect(titles.contains("vim"), "label falls back to pane title, got \(titles)")
    expect(titles.contains(""), "empty pane title is used as-is (no tab ID fallback), got \(titles)")
}

func testMissingSnapshotKeepsPreviousTabsReadOnly() {
    let first = run(reconciler(snaps: [epMac: macSnap, epGPU: gpuSnap]))
    let second = run(reconciler(online: [epMac: .online, epGPU: .offline], snaps: [epMac: macSnap]),
                     prev: first.tabsByProject)
    let train = second.tabsByProject[prjA]?.first { $0.title == "train" }
    expect(train != nil, "cached gpu tab retained")
    expectEqual(train?.isReadOnlyOffline, true, "cached tab is read-only")
    let dev = second.tabsByProject[prjA]?.first { $0.title == "dev" }
    expectEqual(dev?.isReadOnlyOffline, false, "live mac tab stays writable")
}

func testMissingSnapshotWithoutHistoryYieldsNoTabs() {
    let res = run(reconciler(online: [epMac: .online, epGPU: .reconnecting], snaps: [epMac: macSnap]))
    expect(!(res.tabsByProject[prjA]?.contains { $0.workRootID == wrGPU } ?? true), "no gpu tabs without history")
}

func testStaleSnapshotOnOfflineEndpointIsReadOnly() {
    let res = run(reconciler(online: [epMac: .offline, epGPU: .online], snaps: [epMac: macSnap, epGPU: gpuSnap]))
    let a = res.tabsByProject[prjA] ?? []
    expectEqual(a.first { $0.title == "dev" }?.isReadOnlyOffline, true, "offline endpoint")
    expectEqual(a.first { $0.title == "train" }?.isReadOnlyOffline, false, "online endpoint")
}

func testActiveTabRepair() {
    let r = reconciler(snaps: [epMac: macSnap, epGPU: gpuSnap])
    let tabs = run(r).tabsByProject[prjA] ?? []
    let firstKey = tabs.first?.id
    let devKey = tabs.first { $0.title == "dev" }?.id ?? ""
    let other = ProjectID(rawValue: "prj_gone")

    let res = run(r, active: [prjA: "ep_mac|w1|deleted", prjB: "unrelated", other: "keep-me"])
    expectEqual(res.activeTabKeyByProject[prjA], firstKey, "vanished active tab -> first tab")
    expectEqual(res.activeTabKeyByProject[prjB], res.tabsByProject[prjB]?.first?.id, "invalid key repaired")
    expectEqual(res.activeTabKeyByProject[other], "keep-me", "projects outside config untouched")

    let kept = run(r, active: [prjA: devKey])
    expectEqual(kept.activeTabKeyByProject[prjA], devKey, "valid active tab preserved")
    expectEqual(run(r).activeTabKeyByProject[prjA], firstKey, "nil active -> first tab")
}

func testActiveTabClearedWhenProjectHasNoTabs() {
    let res = run(reconciler(snaps: [:]), active: [prjA: "ep_mac|w1|t1"])
    expect(res.activeTabKeyByProject[prjA] == nil, "active key cleared when no tabs")
}

func testActivityAndSeenStateMapping() {
    let snap = snapshot(tabs: [tab("t1", ws: "w1", label: "dev", number: 1)],
                        panes: [pane("p1", tab: "t1", ws: "w1", status: "done", agent: "codex", seq: 5),
                                pane("p2", tab: "t1", ws: "w1", status: "done", agent: "codex", seq: 3)])
    let p1Key = "ep_mac|w1|t1|p1", p2Key = "ep_mac|w1|t1|p2"
    let res = run(reconciler(snaps: [epMac: snap], seen: [p1Key: 4, p2Key: 3],
                             bridge: [p1Key: .conflict(reason: "busy")]))
    let panes = res.tabsByProject[prjA]?.first?.panes ?? []
    let p1 = panes.first { $0.id == p1Key }, p2 = panes.first { $0.id == p2Key }
    expectEqual(p1?.activity.state, .completed, "done -> completed")
    expectEqual(p1?.activity.isUnseen, true, "seq 5 > seen 4 -> unseen")
    expectEqual(p2?.activity.isUnseen, false, "seq 3 == seen 3 -> seen")
    expectEqual(p1?.activity.source, .selfReported, "agent present -> selfReported")
    expectEqual(p1?.bridgeState, .conflict(reason: "busy"), "bridge state applied")
    expectEqual(p2?.bridgeState, .idle, "default bridge state")
    expectEqual(p1?.ref.terminalID, "term-p1", "terminal ID carried into ref")
}

// MARK: - Layout tree

func paneRecords(_ ids: [String]) -> [PaneRecord] {
    ids.map { id in
        PaneRecord(ref: RemoteRef(endpointID: epMac, backendKind: .herdr, sessionID: "w1", tabID: "t1", paneID: id, terminalID: nil),
                   title: id, activity: .unknown, ownership: .unknown)
    }
}

func layout(_ panes: [(String, Double, Double)]) -> HerdrLayout {
    HerdrLayout(tabID: "t1", workspaceID: "w1",
                panes: panes.map { HerdrLayoutPane(paneID: $0.0, x: $0.1, y: $0.2, width: 1, height: 1) })
}

func key(_ id: String) -> String { "ep_mac|w1|t1|\(id)" }

func testLayoutSinglePaneIsLeaf() {
    expectEqual(TabReconciler.buildLayoutTree(tabID: "t1", paneRecords: paneRecords(["a"]), layouts: []),
                .leaf(paneKey: key("a")), "single leaf")
}

func testLayoutSideBySideSortsByX() {
    let tree = TabReconciler.buildLayoutTree(tabID: "t1", paneRecords: paneRecords(["a", "b"]),
                                             layouts: [layout([("b", 0, 0), ("a", 80, 0)])])
    expectEqual(tree, .split(axis: .horizontal, ratio: 0.5, first: .leaf(paneKey: key("b")), second: .leaf(paneKey: key("a"))),
                "horizontal split ordered by x")
}

func testLayoutStackedSameXIsVertical() {
    let tree = TabReconciler.buildLayoutTree(tabID: "t1", paneRecords: paneRecords(["a", "b"]),
                                             layouts: [layout([("a", 0, 20), ("b", 0, 0)])])
    expectEqual(tree, .split(axis: .vertical, ratio: 0.5, first: .leaf(paneKey: key("b")), second: .leaf(paneKey: key("a"))),
                "vertical split ordered by y")
}

func testLayoutFallbacksToHorizontalChain() {
    let expected = PaneLayoutNode.split(axis: .horizontal, ratio: 0.5,
        first: .split(axis: .horizontal, ratio: 0.5, first: .leaf(paneKey: key("a")), second: .leaf(paneKey: key("b"))),
        second: .leaf(paneKey: key("c")))
    let recs = paneRecords(["a", "b", "c"])
    expectEqual(TabReconciler.buildLayoutTree(tabID: "t1", paneRecords: recs, layouts: []), expected, "no layout")
    expectEqual(TabReconciler.buildLayoutTree(tabID: "t1", paneRecords: recs, layouts: [layout([("a", 0, 0), ("b", 50, 0)])]),
                expected, "pane count mismatch")
    expectEqual(TabReconciler.buildLayoutTree(tabID: "t1", paneRecords: recs,
                                              layouts: [layout([("a", 0, 0), ("b", 50, 0), ("zz", 90, 0)])]),
                expected, "unknown pane ID in layout")
}

// MARK: - Restore last active tab on launch

let gpuKey = "ep_gpu|w1|g1"

func runRestore(_ r: TabReconciler, pending: String, active: String? = nil) -> TabReconciler.Result {
    r.reconcile(previousTabsByProject: [:], activeTabKeyByProject: [prjA: active ?? pending],
                pendingRestoreByProject: [prjA: pending])
}

func testRestoreHeldWhileEndpointConnecting() {
    let r = reconciler(online: [epMac: .online, epGPU: .reconnecting], snaps: [epMac: macSnap])
    let res = runRestore(r, pending: gpuKey)
    expectEqual(res.activeTabKeyByProject[prjA], gpuKey, "remote tab stays active while connecting")
    expectEqual(res.pendingRestoreByProject[prjA], gpuKey, "restore still pending")
    expectEqual(res.tabsByProject[prjA]?.map(\.title), ["dev", "tests"], "local tabs still listed")
}

func testRestoreAppliedWhenTabAppears() {
    let r = reconciler(snaps: [epMac: macSnap, epGPU: gpuSnap])
    let res = runRestore(r, pending: gpuKey, active: "ep_mac|w1|t1")
    expectEqual(res.activeTabKeyByProject[prjA], gpuKey, "restored tab selected once discovered")
    expect(res.pendingRestoreByProject[prjA] == nil, "restore cleared after applying")
}

func testRestoreDroppedWhenTabGone() {
    let r = reconciler(snaps: [epMac: macSnap, epGPU: gpuSnap])
    let res = runRestore(r, pending: "ep_gpu|w1|closed")
    expectEqual(res.activeTabKeyByProject[prjA], res.tabsByProject[prjA]?.first?.id, "falls back to first tab")
    expect(res.pendingRestoreByProject[prjA] == nil, "restore cleared when tab is gone")
}

func testRestoreDroppedWhenEndpointFails() {
    for state in [ConnectivityState.offline, .authFailed] {
        let r = reconciler(online: [epMac: .online, epGPU: state], snaps: [epMac: macSnap])
        let res = runRestore(r, pending: gpuKey)
        expectEqual(res.activeTabKeyByProject[prjA], "ep_mac|w1|t1", "fallback when gpu is \(state)")
        expect(res.pendingRestoreByProject[prjA] == nil, "restore cleared when gpu is \(state)")
    }
    let unknown = runRestore(reconciler(snaps: [epMac: macSnap]), pending: "ep_nowhere|w1|t1")
    expect(unknown.pendingRestoreByProject[prjA] == nil, "restore cleared for unknown endpoint")
}

func testTabKeyHelpers() {
    expectEqual(TabReconciler.endpointID(ofTabKey: gpuKey), epGPU, "endpoint parsed")
    expect(TabReconciler.endpointID(ofTabKey: "") == nil, "empty key")
    let gpuRoot = root(wrGPU, prjA, epGPU, ws: "w1")
    expect(TabReconciler.tabKey(gpuKey, isIn: gpuRoot), "key in its root")
    expect(!TabReconciler.tabKey("ep_gpu|w10|g1", isIn: gpuRoot), "workspace prefix must match exactly")
    expect(!TabReconciler.tabKey("ep_mac|w1|t1", isIn: gpuRoot), "other endpoint")
}

func testLastActiveTabKeyCodable() throws {
    let legacy = #"{"id":"prj_a","groupID":"g","name":"A","isCollapsed":false,"tabOrder":[]}"#
    let old = try JSONDecoder().decode(Project.self, from: Data(legacy.utf8))
    expect(old.lastActiveTabKey == nil, "config without the field still loads")
    var p = project(prjA)
    p.lastActiveTabKey = gpuKey
    let back = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
    expectEqual(back.lastActiveTabKey, gpuKey, "round-trips")
}

// MARK: - Registry

func tabReconcilerTests() -> [(String, () -> Void)] {
    [
        ("aggregatesTabsAcrossMachinesPerProject", testAggregatesTabsAcrossMachinesPerProject),
        ("skipsTabsWithoutPanes", testSkipsTabsWithoutPanes),
        ("skipsWorkRootWithUnknownEndpoint", testSkipsWorkRootWithUnknownEndpoint),
        ("tabOrderWinsThenUnorderedKeepDiscoveryOrder", testTabOrderWinsThenUnorderedKeepDiscoveryOrder),
        ("unorderedTabsKeepHerdrNumberOrder", testUnorderedTabsKeepHerdrNumberOrder),
        ("unorderedTabsFollowWorkRootConfigOrder", testUnorderedTabsFollowWorkRootConfigOrder),
        ("numericDefaultLabelsDoNotReorder", testNumericDefaultLabelsDoNotReorder),
        ("createdTabIsSelectedByBackendID", testCreatedTabIsSelectedByBackendID),
        ("createdTabMatchIsScopedToWorkRootEndpoint", testCreatedTabMatchIsScopedToWorkRootEndpoint),
        ("createdTabFallsBackToLastTabInWorkRoot", testCreatedTabFallsBackToLastTabInWorkRoot),
        ("createdTabIDParsing", testCreatedTabIDParsing),
        ("emptyLabelFallsBackToFirstPaneTitle", testEmptyLabelFallsBackToFirstPaneTitle),
        ("missingSnapshotKeepsPreviousTabsReadOnly", testMissingSnapshotKeepsPreviousTabsReadOnly),
        ("missingSnapshotWithoutHistoryYieldsNoTabs", testMissingSnapshotWithoutHistoryYieldsNoTabs),
        ("staleSnapshotOnOfflineEndpointIsReadOnly", testStaleSnapshotOnOfflineEndpointIsReadOnly),
        ("activeTabRepair", testActiveTabRepair),
        ("activeTabClearedWhenProjectHasNoTabs", testActiveTabClearedWhenProjectHasNoTabs),
        ("restoreHeldWhileEndpointConnecting", testRestoreHeldWhileEndpointConnecting),
        ("restoreAppliedWhenTabAppears", testRestoreAppliedWhenTabAppears),
        ("restoreDroppedWhenTabGone", testRestoreDroppedWhenTabGone),
        ("restoreDroppedWhenEndpointFails", testRestoreDroppedWhenEndpointFails),
        ("tabKeyHelpers", testTabKeyHelpers),
        ("lastActiveTabKeyCodable", { do { try testLastActiveTabKeyCodable() } catch { expect(false, "\(error)") } }),
        ("activityAndSeenStateMapping", testActivityAndSeenStateMapping),
        ("layoutSinglePaneIsLeaf", testLayoutSinglePaneIsLeaf),
        ("layoutSideBySideSortsByX", testLayoutSideBySideSortsByX),
        ("layoutStackedSameXIsVertical", testLayoutStackedSameXIsVertical),
        ("layoutFallbacksToHorizontalChain", testLayoutFallbacksToHorizontalChain),
    ]
}

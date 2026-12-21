import Foundation

// Unit tests for ConnectionPresenter (which status items and pane message to show).
// Reuses the fixtures in TabReconcilerTests.swift: project A spans "mac" (local) and "gpu-01".

private let wrGPU2 = WorkRootID(rawValue: "wr_gpu2")

private func remoteConfig() -> WorkspaceConfig {
    var cfg = baseConfig()
    cfg.endpoints[1].sshTarget = "gpu-01"
    return cfg
}

/// Project A lives only on gpu-01, in two work roots.
private func gpuOnlyConfig() -> WorkspaceConfig {
    var cfg = remoteConfig()
    cfg.workRoots = [root(wrGPU, prjA, epGPU, ws: "w1"), root(wrGPU2, prjA, epGPU, ws: "w2")]
    return cfg
}

private func presenter(_ cfg: WorkspaceConfig = remoteConfig(), mac: ConnectivityState = .online,
                       gpu: ConnectivityState, settling: [EndpointID: ConnectivityState] = [:],
                       retrying: Bool = false, reason: String? = nil) -> ConnectionPresenter {
    ConnectionPresenter(config: cfg, connectivityByEndpoint: [epMac: mac, epGPU: gpu], settlingFrom: settling,
                        autoRetrying: retrying ? [epGPU] : [],
                        failureReasons: reason.map { [epGPU: $0] } ?? [:])
}

private func items(_ p: ConnectionPresenter, project: ProjectID = prjA, filter: WorkRootID? = nil,
                   tabs: [TabRecord] = []) -> [String] {
    p.tabBarItems(projectID: project, filter: filter, visibleTabs: tabs).map { "\($0.hostAlias) \($0.shortLabel)" }
}

private func message(_ p: ConnectionPresenter, filter: WorkRootID? = nil, restoring: EndpointID? = nil) -> PaneMessage {
    p.paneMessage(project: p.config.projects[0], filter: filter, restoringFrom: restoring)
}

private func tabs(_ snaps: [EndpointID: BackendSnapshot], gpu: ConnectivityState) -> [TabRecord] {
    run(reconciler(config: remoteConfig(), online: [epMac: .online, epGPU: gpu], snaps: snaps)).tabsByProject[prjA] ?? []
}

// MARK: - Tab bar items

func testItemForEachState() {
    let local = tabs([epMac: macSnap], gpu: .reconnecting)
    expectEqual(items(presenter(gpu: .reconnecting), tabs: local), ["gpu-01 connecting…"], "connecting")
    expectEqual(items(presenter(gpu: .offline, retrying: true), tabs: local), ["gpu-01 offline, retrying"], "backoff")
    expectEqual(items(presenter(gpu: .offline), tabs: local), ["gpu-01 offline"], "no retry claimed when none is scheduled")
    expectEqual(items(presenter(gpu: .authFailed, retrying: true), tabs: local), ["gpu-01 sign-in failed"], "sign-in")
    expectEqual(items(presenter(gpu: .online), tabs: local), [], "cleared when online, even with no tabs there")
}

func testOneItemPerEndpoint() {
    expectEqual(items(presenter(gpuOnlyConfig(), gpu: .reconnecting)), ["gpu-01 connecting…"], "two work roots, one item")
}

func testItemsFollowProjectAndFilter() {
    let p = presenter(mac: .offline, gpu: .offline)
    expectEqual(items(p), ["mac offline", "gpu-01 offline"], "work root order")
    expectEqual(items(p, filter: wrGPU), ["gpu-01 offline"], "filter hides the other host")
    expectEqual(items(presenter(gpu: .offline), project: prjB), [], "endpoint not used by the project")
}

func testCachedTabsReplaceTheItem() {
    let cached = tabs([epMac: macSnap, epGPU: gpuSnap], gpu: .offline)
    let p = presenter(gpu: .offline, retrying: true)
    expectEqual(items(p, tabs: cached), [], "state is on the cached tabs")
    expectEqual(p.statusByEndpoint[epGPU]?.shortLabel, "offline, retrying", "and available for them")
    expect(p.statusByEndpoint[epMac] == nil, "online endpoint has no status")
}

// MARK: - Settling (no flash on fast connections)

func testSettlingShowsPreviousState() {
    let first = presenter(gpuOnlyConfig(), gpu: .reconnecting, settling: [epGPU: .online])
    expectEqual(items(first), [], "nothing during the first moments")
    expectEqual(message(first), PaneMessage(title: ""), "no 'No open tabs' claim, no New Terminal")
    expectEqual(first.shownConnectivity[epGPU], .online, "live tabs are not dimmed")

    let retry = presenter(gpu: .reconnecting, settling: [epGPU: .offline], retrying: true)
    expectEqual(items(retry), ["gpu-01 offline, retrying"], "quick retries do not flip the text")

    let down = presenter(gpu: .offline, settling: [epGPU: .online])
    expectEqual(items(down), ["gpu-01 offline"], "a real failure shows at once")
}

// MARK: - Pane message

func testPaneMessageForEachState() {
    let cfg = gpuOnlyConfig()
    let connecting = message(presenter(cfg, gpu: .reconnecting))
    expectEqual(connecting.title, "Connecting to gpu-01…", "connecting")
    expectEqual(connecting.actions, [], "nothing to do while connecting")

    let retrying = message(presenter(cfg, gpu: .offline, retrying: true, reason: "Connection refused"))
    expectEqual(retrying.title, "gpu-01 is offline", "offline")
    expectEqual(retrying.detail, "ReGroup keeps retrying. Press ⌘R to retry now.", "transient next step")
    expectEqual(retrying.reason, "Connection refused", "reason")
    expectEqual(retrying.actions, [.retryNow], "no New Terminal while offline")

    let stopped = message(presenter(cfg, gpu: .offline))
    expect(stopped.detail?.contains("not retrying") == true, "honest when no retry is scheduled")

    let auth = message(presenter(cfg, gpu: .authFailed, reason: "SSH key was not accepted"))
    expectEqual(auth.title, "Sign-in to gpu-01 failed", "sign-in")
    expect(auth.detail?.contains("ssh gpu-01") == true && auth.detail?.contains("⌘R") == true, "tells the user what to do")
    expect(auth.detail?.contains("retrying") == false, "no automatic retry claimed")
    expectEqual(auth.actions, [.retryNow], "retry offered")
}

func testPaneMessageLocalOffline() {
    var cfg = remoteConfig()
    cfg.workRoots.removeAll { $0.id == wrGPU }
    let m = message(presenter(cfg, mac: .offline, gpu: .online))
    expectEqual(m.title, "mac is offline", "local Herdr down is reported")
    expect(m.detail?.contains("Herdr is running on this Mac") == true, "local advice")
}

func testPaneMessageMixedHosts() {
    let mixed = message(presenter(gpu: .reconnecting))
    expectEqual(mixed.title, "Connecting to gpu-01…", "empty local host does not hide the connecting one")
    expectEqual(mixed.actions, [.newTerminal], "mac can accept a terminal")

    let both = message(presenter(mac: .offline, gpu: .authFailed))
    expectEqual(both.title, "2 hosts are not online", "several hosts")
    expect(both.detail?.contains("mac: offline\ngpu-01: sign-in failed") == true, "one line each: \(both.detail ?? "")")
    expect(both.detail?.contains("ssh gpu-01") == true, "the step that needs the user wins")
    expectEqual(both.actions, [.retryNow], "no New Terminal")
}

func testPaneMessageOnlineAndEmptyIsUnchanged() {
    let p = presenter(gpu: .online)
    expectEqual(message(p), PaneMessage(title: "No open tabs in prj_a", actions: [.newTerminal]), "project")
    expectEqual(message(p, filter: wrGPU),
                PaneMessage(title: "No open tabs in wr_gpu", actions: [.newTerminalHere, .showAllTabs]), "filtered")
    var cfg = remoteConfig()
    cfg.workRoots = []
    expectEqual(message(presenter(cfg, gpu: .online)), PaneMessage(title: "No work roots configured for prj_a"), "no roots")
}

func testPaneMessageRespectsFilter() {
    let p = presenter(gpu: .offline)
    expectEqual(message(p, filter: wrMac).title, "No open tabs in wr_mac", "offline host outside the filter is ignored")
    expectEqual(message(p, filter: wrGPU).actions, [.retryNow, .showAllTabs], "no New Terminal here")
}

func testPaneMessageWhileRestoring() {
    let p = presenter(gpu: .reconnecting)
    expectEqual(message(p, restoring: epGPU).title, "Connecting to gpu-01…", "waits for last launch's tab")
    expectEqual(message(p, restoring: epGPU).actions, [], "as before: no actions")
}

func testSimulatedOfflineOffersNoRetry() {
    var cfg = gpuOnlyConfig()
    cfg.endpoints[1].simulatedOffline = true
    let m = message(presenter(cfg, gpu: .offline))
    expectEqual(m.actions, [], "⌘R would not connect it")
    expect(m.detail?.contains("⌘R") == false, "and is not suggested")
}

// MARK: - Reasons

func testShortReason() {
    expectEqual(ConnectionPresenter.shortReason("ssh: Could not resolve hostname x.invalid: nodename nor servname provided"),
                "Host name not found", "DNS")
    expectEqual(ConnectionPresenter.shortReason("u@gpu-01: Permission denied (publickey)."), "SSH key was not accepted", "key")
    expectEqual(ConnectionPresenter.shortReason("Herdr session 'work' is not running on gpu-01"),
                "Herdr session 'work' is not running on gpu-01", "own messages pass through")
    expectEqual(ConnectionPresenter.shortReason("No ED25519 host key is known.\r\nHost key verification failed.\r\n"),
                "Host key is unknown or has changed", "ssh's CRLF output")
    let long = ConnectionPresenter.shortReason("noise\r\n" + String(repeating: "x", count: 500))
    expect(long.count == 100 && long.hasSuffix("…") && !long.contains("\n"), "unknown output: one short line")
    expect(!ConnectionPresenter.shortReason(BackendError.socketConnectFailed(errno: 61, path: "/a/b.sock")).contains("/a/"),
           "no socket path")
}

func testReasonInTooltip() {
    let failed = presenter(gpu: .offline, retrying: true, reason: "Connection refused").statusByEndpoint[epGPU]
    expect(failed?.detail.hasSuffix("\nConnection refused") == true, "reason in tooltip: \(failed?.detail ?? "")")
    let again = presenter(gpu: .reconnecting, reason: "Connection refused").statusByEndpoint[epGPU]
    expectEqual(again?.reasonText, "Last attempt: Connection refused", "not presented as the current state")
}

func testUnknownEndpointIsNamed() {
    var cfg = remoteConfig()
    cfg.workRoots[1].endpointID = EndpointID(rawValue: "ep_x")
    let m = message(presenter(cfg, gpu: .online), filter: wrGPU)
    expectEqual(m.title, "Unknown host in wr_gpu", "work root on an endpoint that is not configured")
    expectEqual(m.detail, "workspace.json has no endpoint with id “ep_x”.", "names the ID")
    expectEqual(m.actions, [.showAllTabs], "no new terminal there")
}

// MARK: - Registry

func connectionStatusTests() -> [(String, () -> Void)] {
    [
        ("itemForEachState", testItemForEachState),
        ("oneItemPerEndpoint", testOneItemPerEndpoint),
        ("itemsFollowProjectAndFilter", testItemsFollowProjectAndFilter),
        ("cachedTabsReplaceTheItem", testCachedTabsReplaceTheItem),
        ("settlingShowsPreviousState", testSettlingShowsPreviousState),
        ("paneMessageForEachState", testPaneMessageForEachState),
        ("paneMessageLocalOffline", testPaneMessageLocalOffline),
        ("paneMessageMixedHosts", testPaneMessageMixedHosts),
        ("paneMessageOnlineAndEmptyIsUnchanged", testPaneMessageOnlineAndEmptyIsUnchanged),
        ("paneMessageRespectsFilter", testPaneMessageRespectsFilter),
        ("paneMessageWhileRestoring", testPaneMessageWhileRestoring),
        ("simulatedOfflineOffersNoRetry", testSimulatedOfflineOffersNoRetry),
        ("shortReason", testShortReason),
        ("reasonInTooltip", testReasonInTooltip),
        ("unknownEndpointIsNamed", testUnknownEndpointIsNamed),
    ]
}

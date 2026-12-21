import Foundation

// Unit tests for drag-to-reorder: TabReconciler.tabOrder and how reconcile reads the saved order.
// Fixtures (epMac, baseConfig, snapshot, ...) live in TabReconcilerTests.swift.

// MARK: - Fixtures

private func ref(_ tabID: String, _ ep: EndpointID = epMac) -> RemoteRef {
    RemoteRef(endpointID: ep, backendKind: .herdr, sessionID: "w1", tabID: tabID, paneID: nil, terminalID: nil)
}

private func snap(_ ids: [String]) -> BackendSnapshot {
    snapshot(tabs: ids.enumerated().map { tab($0.element, ws: "w1", label: $0.element, number: $0.offset + 1) },
             panes: ids.map { pane("p-\($0)", tab: $0, ws: "w1") })
}

/// Project A as the app sees it: saved order plus the latest snapshot per endpoint.
private struct Bar {
    var order: [RemoteRef] = []
    var snaps: [EndpointID: BackendSnapshot]

    var tabs: [TabRecord] {
        run(reconciler(config: baseConfig(tabOrderA: order), snaps: snaps)).tabsByProject[prjA] ?? []
    }
    var titles: [String] { tabs.map(\.title) }
    var saved: [String] { order.map { $0.tabID ?? "" } }

    /// Drops `moved` before `target` (nil = end). Returns whether there was anything to save.
    @discardableResult
    mutating func drop(_ moved: RemoteRef, before target: RemoteRef?, filter: WorkRootID? = nil) -> Bool {
        let all = tabs
        guard let next = TabReconciler.tabOrder(
            moving: moved.tabKey, before: target?.tabKey,
            visibleTabs: filter.map { id in all.filter { $0.workRootID == id } } ?? all,
            allTabs: all, storedOrder: order, snapshotsByEndpoint: snaps
        ) else { return false }
        order = next
        return true
    }
}

// MARK: - Moving

private func testMoveLeftRightAndToEnds() {
    var bar = Bar(snaps: [epMac: snap(["a", "b", "c", "d"])])
    expect(bar.drop(ref("c"), before: ref("b")), "left is a change")
    expectEqual(bar.titles, ["a", "c", "b", "d"], "left")
    bar.drop(ref("a"), before: ref("d"))
    expectEqual(bar.titles, ["c", "b", "a", "d"], "right")
    bar.drop(ref("c"), before: nil)
    expectEqual(bar.titles, ["b", "a", "d", "c"], "to the end")
    bar.drop(ref("c"), before: ref("b"))
    expectEqual(bar.titles, ["c", "b", "a", "d"], "to the start")
}

private func testMoveAcrossMachines() {
    var bar = Bar(snaps: [epMac: snap(["a", "b"]), epGPU: snap(["g"])])
    bar.drop(ref("g", epGPU), before: ref("a"))
    expectEqual(bar.titles, ["g", "a", "b"], "gpu tab first")
}

private func testNoOpDropSavesNothing() {
    // "gone" would be pruned by a real move; a no-op must not even do that.
    let order = [ref("gone"), ref("b"), ref("a"), ref("c")]
    var bar = Bar(order: order, snaps: [epMac: snap(["a", "b", "c"])])
    expect(!bar.drop(ref("a"), before: ref("c")), "before its right neighbour")
    expect(!bar.drop(ref("a"), before: ref("a")), "before itself")
    expect(!bar.drop(ref("c"), before: nil), "last tab to the end")
    expectEqual(bar.order, order, "order untouched")
}

private func testVanishedTabsSaveNothing() {
    var bar = Bar(snaps: [epMac: snap(["a", "b"])])
    expect(!bar.drop(ref("x"), before: ref("a")), "dragged tab is gone")
    expect(!bar.drop(ref("b"), before: ref("x")), "drop target is gone")
}

// MARK: - Hidden tabs

private func testFilteredViewLeavesHiddenTabsInPlace() {
    var bar = Bar(order: [ref("a"), ref("g1", epGPU), ref("b"), ref("g2", epGPU), ref("c")],
                  snaps: [epMac: snap(["a", "b", "c"]), epGPU: snap(["g1", "g2"])])
    bar.drop(ref("c"), before: ref("a"), filter: wrMac)
    expectEqual(bar.titles, ["c", "g1", "a", "g2", "b"], "only mac tabs trade places")
    expect(!bar.drop(ref("b"), before: nil, filter: wrMac), "already last among visible tabs")
    expect(!bar.drop(ref("c"), before: ref("g1", epGPU), filter: wrMac), "hidden tab is not a target")
}

private func testConnectingEndpointTabsKeepTheirPlace() {
    var bar = Bar(order: [ref("g1", epGPU), ref("a"), ref("g2", epGPU), ref("b")],
                  snaps: [epMac: snap(["a", "b"])])
    expectEqual(bar.titles, ["a", "b"], "gpu has not reported")
    bar.drop(ref("b"), before: ref("a"))
    expectEqual(bar.saved, ["g1", "b", "g2", "a"], "gpu entries keep their slots")
    bar.snaps[epGPU] = snap(["g1", "g2"])
    expectEqual(bar.titles, ["g1", "b", "g2", "a"], "gpu tabs come back in place")
}

// MARK: - Pruning and new tabs

private func testDropPrunesOnlyTabsConfirmedClosed() {
    var bar = Bar(order: [ref("closed"), ref("a"), ref("g", epGPU), ref("paneless"), ref("b")],
                  snaps: [epMac: snapshot(
                      tabs: snap(["a", "b"]).tabs + [tab("paneless", ws: "w1", number: 3)],
                      panes: snap(["a", "b"]).panes)])
    bar.drop(ref("b"), before: ref("a"))
    expectEqual(bar.saved, ["b", "g", "paneless", "a"], "only the closed tab is dropped")
}

private func testNewTabsLandAtTheEndAfterReorder() {
    var bar = Bar(snaps: [epMac: snap(["a", "b"]), epGPU: snap(["g"])])
    bar.drop(ref("g", epGPU), before: ref("a"))
    bar.snaps[epMac] = snap(["a", "b", "new"])
    expectEqual(bar.titles, ["g", "a", "b", "new"], "new tab last")
}

// MARK: - Saved data

private func testDuplicateEntriesAreTolerated() {
    var bar = Bar(order: [ref("b"), ref("a"), ref("b"), ref("c")], snaps: [epMac: snap(["a", "b", "c"])])
    expectEqual(bar.titles, ["b", "a", "c"], "first position wins")
    bar.drop(ref("c"), before: ref("b"))
    expectEqual(bar.saved, ["c", "b", "a"], "saved without duplicates")
}

private func testOrderSurvivesEncodeDecode() {
    var bar = Bar(snaps: [epMac: snap(["a", "b"]), epGPU: snap(["g"])])
    bar.drop(ref("g", epGPU), before: ref("a"))
    do {
        let data = try JSONEncoder().encode(baseConfig(tabOrderA: bar.order))
        let back = try JSONDecoder().decode(WorkspaceConfig.self, from: data)
        bar.order = back.projects[0].tabOrder
        expectEqual(bar.titles, ["g", "a", "b"], "order after relaunch")
    } catch {
        expect(false, "\(error)")
    }
}

// MARK: - Registry

func tabOrderTests() -> [(String, () -> Void)] {
    [
        ("moveLeftRightAndToEnds", testMoveLeftRightAndToEnds),
        ("moveAcrossMachines", testMoveAcrossMachines),
        ("noOpDropSavesNothing", testNoOpDropSavesNothing),
        ("vanishedTabsSaveNothing", testVanishedTabsSaveNothing),
        ("filteredViewLeavesHiddenTabsInPlace", testFilteredViewLeavesHiddenTabsInPlace),
        ("connectingEndpointTabsKeepTheirPlace", testConnectingEndpointTabsKeepTheirPlace),
        ("dropPrunesOnlyTabsConfirmedClosed", testDropPrunesOnlyTabsConfirmedClosed),
        ("newTabsLandAtTheEndAfterReorder", testNewTabsLandAtTheEndAfterReorder),
        ("duplicateEntriesAreTolerated", testDuplicateEntriesAreTolerated),
        ("orderSurvivesEncodeDecode", testOrderSurvivesEncodeDecode),
    ]
}

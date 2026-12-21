import Foundation

// Pure reconciliation of backend snapshots into the project-aggregated tab model.
// Holds no UI or I/O; the app delegate feeds it current state and applies the result.

struct TabReconciler {
    struct Result {
        let tabsByProject: [ProjectID: [TabRecord]]
        let activeTabKeyByProject: [ProjectID: String]
        /// Restores still waiting for their endpoint's first snapshot.
        let pendingRestoreByProject: [ProjectID: String]
    }

    let config: WorkspaceConfig
    let connectivityByEndpoint: [EndpointID: ConnectivityState]
    let snapshotsByEndpoint: [EndpointID: BackendSnapshot]
    let seenCompletionSeqByPane: [String: Int]
    let bridgeStateByPane: [String: BridgeState]

    /// Rebuilds every project's tab list from the latest snapshots.
    ///
    /// Args:
    ///   previousTabsByProject: Last reconciled tabs; reused (marked read-only) for endpoints without a snapshot.
    ///   activeTabKeyByProject: Current active tab per project; repaired if its tab disappeared.
    ///   pendingRestoreByProject: Tabs remembered from the last launch. Each stays active while its
    ///     endpoint is still connecting (no snapshot yet), and is dropped once the endpoint reports
    ///     without that tab or stops connecting.
    /// Returns:
    ///   New tabs per project, the repaired active-tab map, and the restores still pending.
    func reconcile(
        previousTabsByProject: [ProjectID: [TabRecord]],
        activeTabKeyByProject: [ProjectID: String],
        pendingRestoreByProject: [ProjectID: String] = [:]
    ) -> Result {
        let epByID = Dictionary(uniqueKeysWithValues: config.endpoints.map { ($0.id, $0) })
        var newTabsByProject: [ProjectID: [TabRecord]] = [:]
        var activeKeys = activeTabKeyByProject
        var pending = pendingRestoreByProject

        for project in config.projects {
            let roots = config.workRoots.filter { $0.projectID == project.id }
            var discovered: [TabRecord] = []

            for root in roots {
                guard let ep = epByID[root.endpointID] else { continue }
                let conn = connectivityByEndpoint[ep.id] ?? .offline
                guard let snap = snapshotsByEndpoint[ep.id] else {
                    // Retain cached offline tab entry if previously present
                    if let prev = previousTabsByProject[project.id]?.filter({ $0.workRootID == root.id }) {
                        discovered.append(contentsOf: prev.map { t in
                            var copy = t
                            copy.isReadOnlyOffline = (conn != .online)
                            return copy
                        })
                    }
                    continue
                }
                discovered.append(contentsOf: tabs(
                    in: snap, project: project, root: root, endpoint: ep, connectivity: conn
                ))
            }

            // Order by project-local tabOrder; tabs not in tabOrder keep discovery order
            // (work root order in config, then Herdr tab number) so new tabs land at the end.
            // A hand-edited config may repeat a tab: its first position wins.
            let orderIndex = Dictionary(
                project.tabOrder.enumerated().map { ($0.element.tabKey, $0.offset) },
                uniquingKeysWith: { first, _ in first }
            )
            discovered = discovered.enumerated().sorted { a, b in
                let ia = orderIndex[a.element.id] ?? Int.max
                let ib = orderIndex[b.element.id] ?? Int.max
                if ia != ib { return ia < ib }
                return a.offset < b.offset
            }.map(\.element)
            newTabsByProject[project.id] = discovered

            if let want = pending[project.id] {
                if discovered.contains(where: { $0.id == want }) {
                    activeKeys[project.id] = want
                    pending[project.id] = nil
                } else if isAwaitingFirstSnapshot(Self.endpointID(ofTabKey: want)) {
                    activeKeys[project.id] = want
                    continue
                } else {
                    pending[project.id] = nil
                }
            }

            // Ensure active tab stays valid
            if let cur = activeKeys[project.id],
               !discovered.contains(where: { $0.id == cur }) {
                activeKeys[project.id] = discovered.first?.id
            } else if activeKeys[project.id] == nil {
                activeKeys[project.id] = discovered.first?.id
            }
        }

        return Result(tabsByProject: newTabsByProject, activeTabKeyByProject: activeKeys,
                      pendingRestoreByProject: pending)
    }

    /// True while a configured endpoint is connecting and has not produced a snapshot yet.
    private func isAwaitingFirstSnapshot(_ id: EndpointID?) -> Bool {
        guard let id, config.endpoints.contains(where: { $0.id == id }) else { return false }
        return snapshotsByEndpoint[id] == nil && connectivityByEndpoint[id] == .reconnecting
    }

    /// Endpoint encoded in a tab key (`RemoteRef.tabKey`: "endpoint|session|tab").
    static func endpointID(ofTabKey key: String) -> EndpointID? {
        guard let first = key.split(separator: "|", omittingEmptySubsequences: false).first,
              !first.isEmpty else { return nil }
        return EndpointID(rawValue: String(first))
    }

    /// Whether a tab key belongs to `root` (same endpoint and Herdr workspace).
    static func tabKey(_ key: String, isIn root: WorkRoot) -> Bool {
        key.hasPrefix("\(root.endpointID.rawValue)|\(root.remoteSessionID)|")
    }

    /// Computes `Project.tabOrder` after the user drops a tab in the tab bar.
    ///
    /// Only the visible tabs trade places. Every other entry (tabs hidden by the work-root filter, or
    /// on an endpoint that is offline or still connecting) keeps its slot. This is also the only place
    /// that prunes: an entry goes once its endpoint has a snapshot that no longer lists the tab.
    ///
    /// Args:
    ///   movedKey: Key of the dragged tab.
    ///   targetKey: Visible tab to insert in front of; nil moves to the end of the visible tabs.
    ///   visibleTabs: Tabs shown in the bar, in display order.
    ///   allTabs: All of the project's current tabs, in display order.
    ///   storedOrder: The project's saved order.
    ///   snapshotsByEndpoint: Latest snapshots, used to tell closed tabs from unavailable ones.
    /// Returns:
    ///   The order to save, or nil when the drop changes nothing or refers to a tab that is gone.
    static func tabOrder(
        moving movedKey: String,
        before targetKey: String?,
        visibleTabs: [TabRecord],
        allTabs: [TabRecord],
        storedOrder: [RemoteRef],
        snapshotsByEndpoint: [EndpointID: BackendSnapshot]
    ) -> [RemoteRef]? {
        let visible = uniqueByTabKey(visibleTabs.map(\.ref))
        guard let from = visible.firstIndex(where: { $0.tabKey == movedKey }) else { return nil }
        var reordered = visible
        let moved = reordered.remove(at: from)
        if let targetKey {
            guard let to = reordered.firstIndex(where: { $0.tabKey == targetKey }) else { return nil }
            reordered.insert(moved, at: to)
        } else {
            reordered.append(moved)
        }
        guard reordered != visible else { return nil }

        let liveKeys = Set(allTabs.map(\.id))
        let slots = uniqueByTabKey(storedOrder + allTabs.map(\.ref)).filter { ref in
            liveKeys.contains(ref.tabKey) || !isClosed(ref, snapshotsByEndpoint: snapshotsByEndpoint)
        }
        let visibleKeys = Set(visible.map(\.tabKey))
        var next = reordered.makeIterator()
        return slots.map { visibleKeys.contains($0.tabKey) ? (next.next() ?? $0) : $0 }
    }

    /// True only when the tab's endpoint has reported and the tab is not in that report.
    private static func isClosed(_ ref: RemoteRef, snapshotsByEndpoint: [EndpointID: BackendSnapshot]) -> Bool {
        guard let snap = snapshotsByEndpoint[ref.endpointID] else { return false }
        return !snap.tabs.contains { $0.workspaceID == ref.sessionID && $0.tabID == ref.tabID }
    }

    private static func uniqueByTabKey(_ refs: [RemoteRef]) -> [RemoteRef] {
        var seen = Set<String>()
        return refs.filter { seen.insert($0.tabKey).inserted }
    }

    private func tabs(
        in snap: BackendSnapshot,
        project: Project,
        root: WorkRoot,
        endpoint ep: EndpointConfig,
        connectivity conn: ConnectivityState
    ) -> [TabRecord] {
        let wsTabs = snap.tabs.filter { $0.workspaceID == root.remoteSessionID }
            .sorted { $0.number < $1.number }
        var result: [TabRecord] = []

        for ht in wsTabs {
            let hPanes = snap.panes.filter { $0.tabID == ht.tabID && $0.workspaceID == ht.workspaceID }
            guard !hPanes.isEmpty else { continue }

            let paneRecords: [PaneRecord] = hPanes.map { hp in
                let ref = RemoteRef(
                    endpointID: ep.id,
                    backendKind: ep.backendKind,
                    sessionID: hp.workspaceID,
                    tabID: hp.tabID,
                    paneID: hp.paneID,
                    terminalID: hp.terminalID
                )
                let act = mapHerdrAgentStatus(
                    hp.agentStatus,
                    completionSeq: hp.completionSeq,
                    seenSeq: seenCompletionSeqByPane[ref.paneKey],
                    agent: hp.agent
                )
                return PaneRecord(
                    ref: ref,
                    title: hp.title,
                    foregroundProcess: hp.agent,
                    cwd: hp.cwd,
                    agentName: hp.agent,
                    activity: act,
                    ownership: .unknown,
                    bridgeState: bridgeStateByPane[ref.paneKey] ?? .idle
                )
            }

            let layout = Self.buildLayoutTree(tabID: ht.tabID, paneRecords: paneRecords, layouts: snap.layouts)
            let tabRef = RemoteRef(
                endpointID: ep.id,
                backendKind: ep.backendKind,
                sessionID: ht.workspaceID,
                tabID: ht.tabID,
                paneID: nil,
                terminalID: nil
            )
            let label = ht.label.isEmpty ? (paneRecords.first?.title ?? ht.tabID) : ht.label
            result.append(TabRecord(
                ref: tabRef,
                workRootID: root.id,
                projectID: project.id,
                hostAlias: ep.alias,
                title: label,
                isCustomTitle: false,
                panes: paneRecords,
                layout: layout,
                isReadOnlyOffline: (conn != .online)
            ))
        }
        return result
    }

    /// Picks the tab to activate after `tab.create` in `workRoot`.
    ///
    /// Matches the backend-reported `createdTabID` within the work root's endpoint and session;
    /// falls back to the last tab of that work root when the ID is missing or not yet in the snapshot.
    static func keyForCreatedTab(in tabs: [TabRecord], workRoot: WorkRoot, createdTabID: String?) -> String? {
        if let createdTabID,
           let match = tabs.first(where: {
               $0.ref.endpointID == workRoot.endpointID
                   && $0.ref.sessionID == workRoot.remoteSessionID
                   && $0.ref.tabID == createdTabID
           }) {
            return match.id
        }
        return tabs.last(where: { $0.workRootID == workRoot.id })?.id
    }

    static func buildLayoutTree(
        tabID: String,
        paneRecords: [PaneRecord],
        layouts: [HerdrLayout]
    ) -> PaneLayoutNode {
        if paneRecords.count == 1 {
            return .leaf(paneKey: paneRecords[0].id)
        }
        // Build clean horizontal or vertical split from layout coordinates if available
        if let layout = layouts.first(where: { $0.tabID == tabID }), layout.panes.count == paneRecords.count {
            let mapByPaneID = Dictionary(uniqueKeysWithValues: paneRecords.map { ($0.ref.paneID ?? "", $0.id) })
            let sorted = layout.panes.sorted { a, b in
                if abs(a.x - b.x) > 0.01 { return a.x < b.x }
                return a.y < b.y
            }
            let keys = sorted.compactMap { mapByPaneID[$0.paneID] }
            if keys.count == paneRecords.count {
                let isVerticalSplit = Set(layout.panes.map { Int($0.x.rounded()) }).count == 1
                let axis: SplitAxis = isVerticalSplit ? .vertical : .horizontal
                return keys.dropFirst().reduce(PaneLayoutNode.leaf(paneKey: keys[0])) { acc, nextKey in
                    .split(axis: axis, ratio: 0.5, first: acc, second: .leaf(paneKey: nextKey))
                }
            }
        }
        let keys = paneRecords.map(\.id)
        return keys.dropFirst().reduce(PaneLayoutNode.leaf(paneKey: keys[0])) { acc, nextKey in
            .split(axis: .horizontal, ratio: 0.5, first: acc, second: .leaf(paneKey: nextKey))
        }
    }
}

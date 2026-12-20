import Foundation

// Pure reconciliation of backend snapshots into the project-aggregated tab model.
// Holds no UI or I/O; the app delegate feeds it current state and applies the result.

struct TabReconciler {
    struct Result {
        let tabsByProject: [ProjectID: [TabRecord]]
        let activeTabKeyByProject: [ProjectID: String]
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
    /// Returns:
    ///   New tabs per project and the repaired active-tab map.
    func reconcile(
        previousTabsByProject: [ProjectID: [TabRecord]],
        activeTabKeyByProject: [ProjectID: String]
    ) -> Result {
        let epByID = Dictionary(uniqueKeysWithValues: config.endpoints.map { ($0.id, $0) })
        var newTabsByProject: [ProjectID: [TabRecord]] = [:]
        var activeKeys = activeTabKeyByProject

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
            let orderIndex = Dictionary(
                uniqueKeysWithValues: project.tabOrder.enumerated().map { ($0.element.tabKey, $0.offset) }
            )
            discovered = discovered.enumerated().sorted { a, b in
                let ia = orderIndex[a.element.id] ?? Int.max
                let ib = orderIndex[b.element.id] ?? Int.max
                if ia != ib { return ia < ib }
                return a.offset < b.offset
            }.map(\.element)
            newTabsByProject[project.id] = discovered

            // Ensure active tab stays valid
            if let cur = activeKeys[project.id],
               !discovered.contains(where: { $0.id == cur }) {
                activeKeys[project.id] = discovered.first?.id
            } else if activeKeys[project.id] == nil {
                activeKeys[project.id] = discovered.first?.id
            }
        }

        return Result(tabsByProject: newTabsByProject, activeTabKeyByProject: activeKeys)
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

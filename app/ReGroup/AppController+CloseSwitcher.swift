import AppKit

// ⌘W pinned close-target confirmation and ⌘K quick switcher.

extension ReGroupAppDelegate {
    // MARK: - ⌘W Pinned Close-Target Confirmation

    func requestCloseTab(tabKey: String) {
        guard let window,
              let projectID = selectedProjectID,
              let tab = tabsByProject[projectID]?.first(where: { $0.id == tabKey }),
              let root = workspaceConfig.workRoots.first(where: { $0.id == tab.workRootID }) else { return }

        let isOnline = (connectivityByEndpoint[tab.ref.endpointID] ?? .offline) == .online
        let target = PinnedCloseTarget(
            ref: tab.ref,
            workRootID: tab.workRootID,
            projectID: tab.projectID,
            capturedHostAlias: tab.hostAlias,
            capturedWorkRootAlias: root.alias,
            capturedTitle: tab.title,
            capturedAt: Date(),
            scope: .tab,
            endpointIsOnline: isOnline
        )
        presentPinnedClose(in: window, target: target)
    }

    func requestCloseActivePaneOrTab() {
        guard let window,
              let projectID = selectedProjectID,
              let tabKey = activeTabKeyByProject[projectID],
              let tab = tabsByProject[projectID]?.first(where: { $0.id == tabKey }),
              let root = workspaceConfig.workRoots.first(where: { $0.id == tab.workRootID }) else { return }

        let isOnline = (connectivityByEndpoint[tab.ref.endpointID] ?? .offline) == .online
        if tab.panes.count > 1,
           let paneKey = activePaneKeyByTab[tab.id],
           let pane = tab.panes.first(where: { $0.id == paneKey }) {
            let target = PinnedCloseTarget(
                ref: pane.ref,
                workRootID: tab.workRootID,
                projectID: tab.projectID,
                capturedHostAlias: tab.hostAlias,
                capturedWorkRootAlias: root.alias,
                capturedTitle: pane.title,
                capturedAt: Date(),
                scope: .pane,
                endpointIsOnline: isOnline
            )
            presentPinnedClose(in: window, target: target)
        } else {
            requestCloseTab(tabKey: tab.id)
        }
    }

    private func presentPinnedClose(in window: NSWindow, target: PinnedCloseTarget) {
        Modals.showPinnedCloseConfirmation(in: window, target: target) { [weak self] pinned in
            guard let self else { return }
            // Pre-dispatch re-verification against live snapshot (single-shot, zero auto-retry)
            guard self.connectivityByEndpoint[pinned.ref.endpointID] == .online,
                  let client = self.clientsByEndpoint[pinned.ref.endpointID],
                  let snap = self.snapshotsByEndpoint[pinned.ref.endpointID] else {
                return
            }

            let exists: Bool
            switch pinned.scope {
            case .pane:
                exists = snap.panes.contains { $0.paneID == pinned.ref.paneID && $0.workspaceID == pinned.ref.sessionID }
            case .tab:
                exists = snap.tabs.contains { $0.tabID == pinned.ref.tabID && $0.workspaceID == pinned.ref.sessionID }
            }
            guard exists else { return }

            let epID = pinned.ref.endpointID
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    switch pinned.scope {
                    case .pane:
                        if let pid = pinned.ref.paneID { try client.closePane(paneID: pid) }
                    case .tab:
                        if let tid = pinned.ref.tabID { try client.closeTab(tabID: tid) }
                    }
                    let newSnap = try client.fetchSnapshot()
                    DispatchQueue.main.async {
                        guard let self, self.isCurrent(client, for: epID) else { return }
                        self.snapshotsByEndpoint[epID] = newSnap
                        self.reconcileAllProjects()
                        self.renderUI()
                    }
                } catch {
                    NSLog("[ReGroup] Pinned close failed (no retry): %@", error.localizedDescription)
                }
            }
        }
    }

    // MARK: - ⌘K Quick Switcher

    func showQuickSwitcher() {
        guard let window else { return }
        var entries: [QuickSwitcherEntry] = []
        for p in workspaceConfig.projects {
            entries.append(QuickSwitcherEntry(
                id: "p:\(p.id.rawValue)",
                title: p.name,
                subtitle: "Project · Option A aggregated tabs",
                badge: "project",
                target: .project(p.id)
            ))
            for r in workspaceConfig.workRoots where r.projectID == p.id {
                let conn = connectivityByEndpoint[r.endpointID] ?? .offline
                entries.append(QuickSwitcherEntry(
                    id: "r:\(r.id.rawValue)",
                    title: r.alias,
                    subtitle: "\(p.name) · \(r.workingDirectory)",
                    badge: conn == .online ? "root" : conn.displayLabel.lowercased(),
                    target: .workRoot(p.id, r.id)
                ))
            }
            for t in tabsByProject[p.id] ?? [] {
                entries.append(QuickSwitcherEntry(
                    id: "t:\(t.id)",
                    title: t.title,
                    subtitle: "\(p.name) · \(t.hostAlias)",
                    badge: t.activity.state == .unknown ? "tab" : t.activity.state.rawValue,
                    target: .tab(p.id, t.id)
                ))
            }
        }
        Modals.showQuickSwitcher(in: window, entries: entries) { [weak self] chosen in
            switch chosen.target {
            case .project(let pid):
                self?.selectProject(pid)
            case .workRoot(let pid, let wid):
                self?.selectWorkRoot(projectID: pid, workRootID: wid)
            case .tab(let pid, let tabKey):
                self?.selectedProjectID = pid
                self?.filteredWorkRootID = nil
                self?.selectTab(tabKey)
            }
        }
    }
}

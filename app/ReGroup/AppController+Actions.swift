import AppKit

// User actions: selection, bridge lifecycle, takeover, ⌘T new tab, ⌘D split.

extension ReGroupAppDelegate {
    // MARK: - User Actions

    func toggleGroup(_ id: GroupID) {
        if let idx = workspaceConfig.groups.firstIndex(where: { $0.id == id }) {
            workspaceConfig.groups[idx].isCollapsed.toggle()
            persistConfig()
            renderUI()
        }
    }

    func toggleProjectExpand(_ id: ProjectID) {
        if let idx = workspaceConfig.projects.firstIndex(where: { $0.id == id }) {
            workspaceConfig.projects[idx].isCollapsed.toggle()
            persistConfig()
            renderUI()
        }
    }

    func selectProject(_ id: ProjectID) {
        selectedProjectID = id
        filteredWorkRootID = nil
        persistConfig()
        renderUI()
    }

    func selectWorkRoot(projectID: ProjectID, workRootID: WorkRootID) {
        if selectedProjectID == projectID && filteredWorkRootID == workRootID {
            filteredWorkRootID = nil
        } else {
            selectedProjectID = projectID
            filteredWorkRootID = workRootID
            if let idx = workspaceConfig.projects.firstIndex(where: { $0.id == projectID }) {
                workspaceConfig.projects[idx].lastSelectedWorkRootID = workRootID
                persistConfig()
            }
        }
        renderUI()
    }

    func clearWorkRootFilter() {
        guard filteredWorkRootID != nil else { return }
        filteredWorkRootID = nil
        renderUI()
    }

    func selectTab(_ tabKey: String) {
        guard let projectID = selectedProjectID else { return }
        rememberActiveTab(tabKey, in: projectID)
        // Mark seen completion seq locally (client-side seen state per Herdr Gate 0 lesson)
        if let tab = tabsByProject[projectID]?.first(where: { $0.id == tabKey }) {
            for p in tab.panes {
                if let seq = p.activity.completionSeq {
                    seenCompletionSeqByPane[p.id] = seq
                }
            }
        }
        reconcileAllProjects()
        renderUI()
    }

    /// Activates a tab the user chose and saves it as the project's tab to restore on launch.
    func rememberActiveTab(_ tabKey: String, in projectID: ProjectID) {
        activeTabKeyByProject[projectID] = tabKey
        pendingRestoreTabKeyByProject[projectID] = nil
        if let idx = workspaceConfig.projects.firstIndex(where: { $0.id == projectID }),
           workspaceConfig.projects[idx].lastActiveTabKey != tabKey {
            workspaceConfig.projects[idx].lastActiveTabKey = tabKey
            persistConfig()
        }
    }

    /// Applies a tab-bar drop: saves the project's new tab order. The active tab stays the same.
    func moveTab(_ tabKey: String, before targetKey: String?) {
        guard let projectID = selectedProjectID,
              let idx = workspaceConfig.projects.firstIndex(where: { $0.id == projectID }) else { return }
        let all = tabsByProject[projectID] ?? []
        let visible = filteredWorkRootID.map { fid in all.filter { $0.workRootID == fid } } ?? all
        guard let order = TabReconciler.tabOrder(
            moving: tabKey,
            before: targetKey,
            visibleTabs: visible,
            allTabs: all,
            storedOrder: workspaceConfig.projects[idx].tabOrder,
            snapshotsByEndpoint: snapshotsByEndpoint
        ) else { return }
        workspaceConfig.projects[idx].tabOrder = order
        persistConfig()
        reconcileAllProjects()
        renderUI()
    }

    func handlePaneFocused(_ paneKey: String) {
        guard let projectID = selectedProjectID,
              let tabs = tabsByProject[projectID],
              let tab = tabs.first(where: { $0.panes.contains(where: { $0.id == paneKey }) }) else { return }
        activePaneKeyByTab[tab.id] = paneKey
        if let pane = tab.panes.first(where: { $0.id == paneKey }),
           let seq = pane.activity.completionSeq {
            seenCompletionSeqByPane[paneKey] = seq
        }
        renderUI()
    }

    func handleBridgeExit(paneKey: String, exitCode: UInt32, reason: String?) {
        let msg = reason ?? "exit \(exitCode)"
        NSLog("[ReGroup] Bridge exited on %@ (code=%u, reason=%@)", paneKey, exitCode, msg)
        switch exitCode {
        case 0:
            bridgeStateByPane[paneKey] = .detachedClean
        case 10:
            bridgeStateByPane[paneKey] = .conflict(reason: msg)
        case 11:
            bridgeStateByPane[paneKey] = .closed(reason: msg)
            refreshAllEndpoints()
        case 12:
            bridgeStateByPane[paneKey] = .disconnected(reason: msg)
        case 13:
            bridgeStateByPane[paneKey] = .protocolError(reason: msg)
        default:
            bridgeStateByPane[paneKey] = .disconnected(reason: msg)
        }
        reconcileAllProjects()
        renderUI()
    }

    func reconnectPane(_ paneKey: String) {
        bridgeStateByPane[paneKey] = .idle
        paneContainer?.reconnectSurface(paneKey: paneKey)
        reconcileAllProjects()
        renderUI()
    }

    func requestTakeOver(_ paneKey: String) {
        guard let window,
              let found = findPane(byKey: paneKey) else { return }
        Modals.showTakeOverConfirmation(in: window, hostAlias: found.tab.hostAlias, paneTitle: found.pane.title) { [weak self] in
            guard let self,
                  let ep = self.effectiveEndpoint(found.pane.ref.endpointID) else { return }
            self.bridgeStateByPane[paneKey] = .attached
            self.paneContainer?.respawnWithTakeover(pane: found.pane, endpoint: ep, bridgeBinaryPath: self.bridgeBinaryPath)
            self.reconcileAllProjects()
            self.renderUI()
        }
    }

    func findPane(byKey paneKey: String) -> (tab: TabRecord, pane: PaneRecord)? {
        for (_, tabs) in tabsByProject {
            for t in tabs {
                if let p = t.panes.first(where: { $0.id == paneKey }) {
                    return (t, p)
                }
            }
        }
        return nil
    }

    // MARK: - ⌘T New Tab (with Explicit Target Picker on Multi-Root Projects)

    func handleNewTabShortcut() {
        guard let projectID = selectedProjectID,
              let project = workspaceConfig.projects.first(where: { $0.id == projectID }) else { return }

        if let filterID = filteredWorkRootID {
            createTab(in: filterID)
            return
        }

        let roots = workspaceConfig.workRoots.filter { $0.projectID == projectID }
        if roots.count == 1 {
            createTab(in: roots[0].id)
            return
        }
        guard let window, !roots.isEmpty else { return }

        let pickerItems = roots.map { root in
            let ep = workspaceConfig.endpoints.first(where: { $0.id == root.endpointID })
            let conn = connectivityByEndpoint[root.endpointID] ?? .offline
            return (root: root, hostAlias: ep?.alias ?? root.endpointID.rawValue, connectivity: conn)
        }
        Modals.showWorkRootTargetPicker(
            in: window,
            projectName: project.name,
            roots: pickerItems,
            defaultRootID: project.lastSelectedWorkRootID
        ) { [weak self] chosenRootID in
            self?.createTab(in: chosenRootID)
        }
    }

    func createTab(in workRootID: WorkRootID) {
        guard let root = workspaceConfig.workRoots.first(where: { $0.id == workRootID }),
              connectivityByEndpoint[root.endpointID] == .online,
              let client = clientsByEndpoint[root.endpointID] else { return }

        let epID = root.endpointID
        let wsID = root.remoteSessionID
        let cwd = root.workingDirectory
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let created = try client.createTab(workspaceID: wsID, label: nil, cwd: cwd)
                let createdTabID = HerdrSocketClient.createdTabID(from: created)
                if createdTabID == nil {
                    NSLog("[ReGroup] tab.create returned no tab_id; falling back to last tab in work root")
                }
                let snap = try client.fetchSnapshot()
                DispatchQueue.main.async {
                    guard let self, self.isCurrent(client, for: epID) else { return }
                    self.snapshotsByEndpoint[epID] = snap
                    self.reconcileAllProjects()
                    if let key = TabReconciler.keyForCreatedTab(
                        in: self.tabsByProject[root.projectID] ?? [],
                        workRoot: root,
                        createdTabID: createdTabID
                    ) {
                        self.rememberActiveTab(key, in: root.projectID)
                    }
                    self.renderUI()
                }
            } catch {
                NSLog("[ReGroup] tab.create failed: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - ⌘D / ⌘⇧D Split Pane

    func splitActivePane(axis: SplitAxis) {
        guard let projectID = selectedProjectID,
              let tabKey = activeTabKeyByProject[projectID],
              let tab = tabsByProject[projectID]?.first(where: { $0.id == tabKey }),
              connectivityByEndpoint[tab.ref.endpointID] == .online,
              let client = clientsByEndpoint[tab.ref.endpointID] else { return }

        let paneKey = activePaneKeyByTab[tabKey] ?? tab.panes.first?.id
        guard let pane = tab.panes.first(where: { $0.id == paneKey }),
              let targetPaneID = pane.ref.paneID else { return }

        let epID = tab.ref.endpointID
        let cwd = pane.cwd
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                _ = try client.splitPane(targetPaneID: targetPaneID, axis: axis, cwd: cwd)
                let snap = try client.fetchSnapshot()
                DispatchQueue.main.async {
                    guard let self, self.isCurrent(client, for: epID) else { return }
                    self.snapshotsByEndpoint[epID] = snap
                    self.reconcileAllProjects()
                    self.renderUI()
                }
            } catch {
                NSLog("[ReGroup] pane.split failed: %@", error.localizedDescription)
            }
        }
    }
}

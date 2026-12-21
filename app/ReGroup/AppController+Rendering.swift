import AppKit

// Renders sidebar, tab bar, and panes from current state; persists config.

extension ReGroupAppDelegate {
    // MARK: - Rendering

    func renderUI() {
        guard let sidebarView, let tabBarView, let paneContainer else { return }
        sidebarView.reload(
            config: workspaceConfig,
            selectedProjectID: selectedProjectID,
            filteredWorkRootID: filteredWorkRootID,
            tabsByProject: tabsByProject,
            connectivityByEndpoint: connectivityByEndpoint
        )

        guard let projectID = selectedProjectID,
              let project = workspaceConfig.projects.first(where: { $0.id == projectID }) else {
            tabBarView.reload(tabs: [], activeTabKey: nil, filterAlias: nil, connectivityByEndpoint: connectivityByEndpoint)
            paneContainer.showEmptyState(title: "No project selected", primaryAction: nil, secondaryAction: nil)
            return
        }

        let allProjectTabs = tabsByProject[projectID] ?? []
        let visibleTabs: [TabRecord]
        let filterRoot = filteredWorkRootID.flatMap { rid in workspaceConfig.workRoots.first { $0.id == rid } }
        let filterAlias = filterRoot?.alias
        if let filterRoot {
            visibleTabs = allProjectTabs.filter { $0.workRootID == filterRoot.id }
        } else {
            visibleTabs = allProjectTabs
        }

        let activeKey: String?
        if let cur = activeTabKeyByProject[projectID], visibleTabs.contains(where: { $0.id == cur }) {
            activeKey = cur
        } else if let pending = pendingRestoreTabKeyByProject[projectID],
                  activeTabKeyByProject[projectID] == pending,
                  filterRoot.map({ TabReconciler.tabKey(pending, isIn: $0) }) ?? true {
            // Last launch's tab lives on an endpoint that is still connecting: wait for it.
            let host = TabReconciler.endpointID(ofTabKey: pending)
                .flatMap { id in workspaceConfig.endpoints.first { $0.id == id }?.alias } ?? "host"
            tabBarView.reload(tabs: visibleTabs, activeTabKey: nil, filterAlias: filterAlias,
                              connectivityByEndpoint: connectivityByEndpoint)
            paneContainer.showEmptyState(title: "Connecting to \(host)…", primaryAction: nil, secondaryAction: nil)
            return
        } else {
            activeKey = visibleTabs.first?.id
            if let activeKey { activeTabKeyByProject[projectID] = activeKey }
        }

        tabBarView.reload(
            tabs: visibleTabs,
            activeTabKey: activeKey,
            filterAlias: filterAlias,
            connectivityByEndpoint: connectivityByEndpoint
        )

        let roots = workspaceConfig.workRoots.filter { $0.projectID == projectID }
        if roots.isEmpty {
            paneContainer.showEmptyState(title: "No work roots configured for \(project.name)", primaryAction: nil, secondaryAction: nil)
            return
        }

        guard let activeKey, let activeTab = visibleTabs.first(where: { $0.id == activeKey }),
              let ep = effectiveEndpoint(activeTab.ref.endpointID) else {
            if let filterAlias {
                paneContainer.showEmptyState(
                    title: "No open tabs in \(filterAlias)",
                    primaryAction: "New Terminal here",
                    secondaryAction: "Show all project tabs"
                )
            } else {
                paneContainer.showEmptyState(
                    title: "No open tabs in \(project.name)",
                    primaryAction: "New Terminal",
                    secondaryAction: nil
                )
            }
            return
        }

        let activePaneKey = activePaneKeyByTab[activeTab.id] ?? activeTab.panes.first?.id
        if let activePaneKey { activePaneKeyByTab[activeTab.id] = activePaneKey }
        let conn = connectivityByEndpoint[ep.id] ?? .offline

        paneContainer.render(
            tab: activeTab,
            activePaneKey: activePaneKey,
            endpoint: ep,
            connectivity: conn,
            bridgeBinaryPath: bridgeBinaryPath
        )
    }

    // MARK: - Persistence

    func persistConfig() {
        workspaceConfig.selectedProjectID = selectedProjectID
        do {
            try configStore.save(workspaceConfig)
        } catch {
            NSLog("[ReGroup] Atomic config save failed: %@", error.localizedDescription)
        }
    }
}

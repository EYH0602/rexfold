import AppKit

// Renders sidebar, tab bar, and panes from current state; persists config.

extension ReGroupAppDelegate {
    // MARK: - Rendering

    func renderUI() {
        guard let sidebarView, let tabBarView, let paneContainer else { return }
        let presenter = connectionPresenter()
        let connectivity = presenter.shownConnectivity
        let statuses = presenter.statusByEndpoint
        sidebarView.reload(
            config: workspaceConfig,
            selectedProjectID: selectedProjectID,
            filteredWorkRootID: filteredWorkRootID,
            tabsByProject: tabsByProject,
            connectivityByEndpoint: connectivity,
            statusByEndpoint: statuses
        )

        guard let projectID = selectedProjectID,
              let project = workspaceConfig.projects.first(where: { $0.id == projectID }) else {
            tabBarView.reload(tabs: [], activeTabKey: nil, filterAlias: nil, connectivityByEndpoint: connectivity)
            paneContainer.showMessage(configProblem?.paneMessage(fileURL: configStore.fileURL)
                ?? PaneMessage(title: "No project selected"))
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

        let endpointItems = presenter.tabBarItems(projectID: projectID, filter: filterRoot?.id, visibleTabs: visibleTabs)
        let activeKey: String?
        if let cur = activeTabKeyByProject[projectID], visibleTabs.contains(where: { $0.id == cur }) {
            activeKey = cur
        } else if let pending = pendingRestoreTabKeyByProject[projectID],
                  activeTabKeyByProject[projectID] == pending,
                  filterRoot.map({ TabReconciler.tabKey(pending, isIn: $0) }) ?? true {
            // Last launch's tab lives on an endpoint that is still connecting: wait for it.
            tabBarView.reload(tabs: visibleTabs, activeTabKey: nil, filterAlias: filterAlias,
                              connectivityByEndpoint: connectivity, statusByEndpoint: statuses,
                              endpointItems: endpointItems)
            paneContainer.showMessage(presenter.paneMessage(
                project: project, filter: filterRoot?.id, restoringFrom: TabReconciler.endpointID(ofTabKey: pending)
            ))
            return
        } else {
            activeKey = visibleTabs.first?.id
            if let activeKey { activeTabKeyByProject[projectID] = activeKey }
        }

        tabBarView.reload(
            tabs: visibleTabs,
            activeTabKey: activeKey,
            filterAlias: filterAlias,
            connectivityByEndpoint: connectivity,
            statusByEndpoint: statuses,
            endpointItems: endpointItems
        )

        guard let activeKey, let activeTab = visibleTabs.first(where: { $0.id == activeKey }),
              let ep = effectiveEndpoint(activeTab.ref.endpointID) else {
            paneContainer.showMessage(presenter.paneMessage(project: project, filter: filterRoot?.id))
            return
        }

        let activePaneKey = activePaneKeyByTab[activeTab.id] ?? activeTab.panes.first?.id
        if let activePaneKey { activePaneKeyByTab[activeTab.id] = activePaneKey }

        paneContainer.render(
            tab: activeTab,
            activePaneKey: activePaneKey,
            endpoint: ep,
            connectivity: connectivity[ep.id] ?? .offline,
            status: statuses[ep.id],
            bridgeBinaryPath: bridgeBinaryPath
        )
    }

    // MARK: - Persistence

    func persistConfig() {
        workspaceConfig.selectedProjectID = selectedProjectID
        do {
            try configStore.save(workspaceConfig)
        } catch {
            NSLog("[ReGroup] Config not saved: %@", error.localizedDescription)
        }
    }
}

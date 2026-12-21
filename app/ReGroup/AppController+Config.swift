import AppKit

// Applies workspace.json to the running app, saves it, and shows when saving is not possible.

extension ReGroupAppDelegate {
    /// Loads workspace.json at launch.
    func loadConfig() {
        applyLoadedConfig(configStore.load())
    }

    /// ⌘R, "Reload" and "Retry Now": loads workspace.json if it was edited, then reconnects every
    /// endpoint and skips any pending backoff wait. Terminals of endpoints and tabs that the edit does
    /// not touch keep running. If the edit cannot be loaded, the session stays as it is.
    func retryConnections() {
        let focusedPane = paneContainer?.focusedPaneKey
        let result = configStore.reload()
        let isApplied = result.map(applyLoadedConfig) ?? false
        if result == nil, configNotice != nil { persistConfig() } // the edit was undone, or the disk has space again

        setupClients()
        refreshAllEndpoints()
        guard isApplied else { return }

        reconcileAllProjects()
        let livePanes = Set(tabsByProject.values.joined().flatMap(\.panes).map(\.id))
        paneContainer?.keepSurfaces(only: livePanes)
        bridgeStateByPane = bridgeStateByPane.filter { livePanes.contains($0.key) }
        renderUI()
        if let focusedPane { paneContainer?.focusSurface(paneKey: focusedPane) }
    }

    /// Returns whether the app now runs on another config.
    @discardableResult
    private func applyLoadedConfig(_ result: ConfigLoadResult) -> Bool {
        switch result {
        case .missing:
            adopt(ConfigStore.defaultSampleConfig())
        case .loaded(let config):
            adopt(config)
        case .failed(let problem):
            NSLog("[ReGroup] Could not load %@: %@", configStore.fileURL.path, problem.localizedDescription)
            guard workspaceConfig == nil || configProblem != nil else {
                configNotice = ConfigNotice(invalidEdit: problem, fileName: configStore.fileURL.lastPathComponent)
                return false
            }
            // No session to keep: nothing to connect to, and no menu action has a target.
            adopt(.empty)
            configProblem = problem
        }
        return true
    }

    /// Replaces the config and forgets everything that belonged only to the old one. `retryConnections`
    /// (or launch) then connects and rebuilds the tabs.
    private func adopt(_ config: WorkspaceConfig) {
        // An open sheet refers to the old config: its "Close" could hit the same tab ID on another host.
        window?.sheets.forEach { window?.endSheet($0, returnCode: .cancel) }

        let reload = ConfigReload(from: workspaceConfig ?? .empty, to: config, current: WorkspaceSelection(
            projectID: selectedProjectID, workRootFilter: filteredWorkRootID, activeTabKeyByProject: activeTabKeyByProject
        ))
        reload.droppedEndpoints.forEach(dropEndpoint)
        workspaceConfig = config
        selectedProjectID = reload.selection.projectID
        filteredWorkRootID = reload.selection.workRootFilter
        activeTabKeyByProject = reload.selection.activeTabKeyByProject
        pendingRestoreTabKeyByProject = reload.selection.activeTabKeyByProject
        tabsByProject = [:] // rebuilt from the snapshots that are still valid
        configProblem = nil
        configNotice = nil
    }

    /// Disconnects an endpoint and removes all state recorded under its ID.
    private func dropEndpoint(_ id: EndpointID) {
        if let forwarder = forwardersByEndpoint.removeValue(forKey: id) {
            forwarder.onStateChange = nil
            forwarder.stop()
        }
        clientsByEndpoint.removeValue(forKey: id)?.stopEventStream()
        snapshotsByEndpoint[id] = nil
        connectivityByEndpoint[id] = nil
        settlingByEndpoint.removeValue(forKey: id)?.timer.cancel()
        failureReasonByEndpoint[id] = nil

        let isKept = { (key: String) in TabReconciler.endpointID(ofTabKey: key) != id }
        activePaneKeyByTab = activePaneKeyByTab.filter { isKept($0.key) }
        seenCompletionSeqByPane = seenCompletionSeqByPane.filter { isKept($0.key) }
        bridgeStateByPane = bridgeStateByPane.filter { isKept($0.key) }
    }

    // MARK: - Persistence

    func persistConfig() {
        workspaceConfig.selectedProjectID = selectedProjectID
        do {
            try configStore.save(workspaceConfig)
            configNotice = nil
        } catch {
            NSLog("[ReGroup] Config not saved: %@", error.localizedDescription)
            configNotice = ConfigNotice(saveError: error, fileName: configStore.fileURL.lastPathComponent)
        }
    }
}

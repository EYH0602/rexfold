import AppKit

// Herdr endpoint clients, snapshot refresh, and live event handling.

extension ReGroupAppDelegate {
    // MARK: - Backend Lifecycle & Reconciliation

    func setupClients() {
        for (_, c) in clientsByEndpoint { c.stopEventStream() }
        clientsByEndpoint.removeAll()

        for ep in workspaceConfig.endpoints {
            if ep.simulatedOffline == true {
                connectivityByEndpoint[ep.id] = .offline
                continue
            }
            let client = HerdrSocketClient(endpoint: ep)
            clientsByEndpoint[ep.id] = client
            connectivityByEndpoint[ep.id] = .reconnecting

            let epID = ep.id
            client.startEventStream(
                onEvent: { [weak self] event in
                    DispatchQueue.main.async {
                        self?.handleBackendEvent(endpointID: epID, event: event)
                    }
                },
                onDisconnect: { [weak self] msg in
                    NSLog("[ReGroup] Endpoint %@ event stream disconnected: %@", epID.rawValue, msg)
                    DispatchQueue.main.async {
                        self?.connectivityByEndpoint[epID] = .offline
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                }
            )
        }
    }

    func refreshAllEndpoints() {
        for ep in workspaceConfig.endpoints {
            if ep.simulatedOffline == true {
                connectivityByEndpoint[ep.id] = .offline
                continue
            }
            guard let client = clientsByEndpoint[ep.id] else { continue }
            let epID = ep.id
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    let snap = try client.fetchSnapshot()
                    DispatchQueue.main.async {
                        self?.snapshotsByEndpoint[epID] = snap
                        self?.connectivityByEndpoint[epID] = .online
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                } catch {
                    DispatchQueue.main.async {
                        self?.connectivityByEndpoint[epID] = .offline
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                }
            }
        }
    }

    func handleBackendEvent(endpointID: EndpointID, event: BackendEvent) {
        switch event {
        case .snapshotNeeded:
            guard let client = clientsByEndpoint[endpointID] else { return }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                if let snap = try? client.fetchSnapshot() {
                    DispatchQueue.main.async {
                        self?.snapshotsByEndpoint[endpointID] = snap
                        self?.connectivityByEndpoint[endpointID] = .online
                        self?.reconcileAllProjects()
                        self?.renderUI()
                    }
                }
            }
        case .agentStatusChanged(let paneID, let wsID, let status, let agent):
            if var snap = snapshotsByEndpoint[endpointID] {
                if let idx = snap.panes.firstIndex(where: { $0.paneID == paneID && $0.workspaceID == wsID }) {
                    let old = snap.panes[idx]
                    snap.panes[idx] = HerdrPane(
                        paneID: old.paneID, tabID: old.tabID, workspaceID: old.workspaceID,
                        terminalID: old.terminalID, title: old.title, cwd: old.cwd,
                        agent: agent ?? old.agent, agentStatus: status, focused: old.focused,
                        completionSeq: old.completionSeq
                    )
                    snapshotsByEndpoint[endpointID] = snap
                    reconcileAllProjects()
                    renderUI()
                }
            }
        case .agentReleased(let paneID, let wsID):
            handleBackendEvent(
                endpointID: endpointID,
                event: .agentStatusChanged(paneID: paneID, workspaceID: wsID, status: "unknown", agent: nil)
            )
        }
    }

    func reconcileAllProjects() {
        let result = TabReconciler(
            config: workspaceConfig,
            connectivityByEndpoint: connectivityByEndpoint,
            snapshotsByEndpoint: snapshotsByEndpoint,
            seenCompletionSeqByPane: seenCompletionSeqByPane,
            bridgeStateByPane: bridgeStateByPane
        ).reconcile(previousTabsByProject: tabsByProject, activeTabKeyByProject: activeTabKeyByProject)
        tabsByProject = result.tabsByProject
        activeTabKeyByProject = result.activeTabKeyByProject
    }
}

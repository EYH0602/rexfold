import AppKit

// Herdr endpoint clients, snapshot refresh, and live event handling.

extension ReGroupAppDelegate {
    // MARK: - Backend Lifecycle & Reconciliation

    func setupClients() {
        for (_, c) in clientsByEndpoint { c.stopEventStream() }
        clientsByEndpoint.removeAll()
        // Set all states first: starting a forwarder reconciles the tabs, which gives up on restoring
        // the active tab of an endpoint that is not connecting.
        for ep in workspaceConfig.endpoints {
            connectivityByEndpoint[ep.id] = ep.simulatedOffline == true ? .offline : .reconnecting
        }

        for ep in workspaceConfig.endpoints where ep.simulatedOffline != true {
            guard Self.needsForward(ep) else {
                startClient(for: ep)
                continue
            }
            // Remote endpoint: talk to Herdr through one ssh -L forward (spikes/herdr-remote/REPORT.md).
            let fwd = forwarder(for: ep)
            if let local = fwd.localizedEndpoint() {
                startClient(for: local)
            } else {
                fwd.start() // no-op while already connecting; restarts after a failure (e.g. on ⌘R)
            }
        }
    }

    /// Endpoints reached over SSH without an explicit local socket.
    static func needsForward(_ ep: EndpointConfig) -> Bool {
        (ep.sshTarget?.isEmpty == false) && (ep.socketPath?.isEmpty ?? true)
    }

    /// The endpoint local clients and bridges should use (forwarded socket for remote endpoints).
    func effectiveEndpoint(_ id: EndpointID) -> EndpointConfig? {
        if let local = forwardersByEndpoint[id]?.localizedEndpoint() { return local }
        return workspaceConfig.endpoints.first { $0.id == id }
    }

    private func forwarder(for ep: EndpointConfig) -> SSHForwarder {
        if let existing = forwardersByEndpoint[ep.id] { return existing }
        let fwd = SSHForwarder(endpoint: ep)!
        let epID = ep.id
        fwd.onStateChange = { [weak self] state in self?.handleForwarderState(epID, state) }
        forwardersByEndpoint[ep.id] = fwd
        return fwd
    }

    private func handleForwarderState(_ id: EndpointID, _ state: SSHForwarder.State) {
        switch state {
        case .ready:
            if let local = forwardersByEndpoint[id]?.localizedEndpoint() {
                startClient(for: local)
                refreshAllEndpoints()
            }
            return
        case .connecting:
            connectivityByEndpoint[id] = .reconnecting
        case .failed(let failure):
            clientsByEndpoint.removeValue(forKey: id)?.stopEventStream()
            switch failure {
            case .auth(let message):
                failureReasonByEndpoint[id] = ConnectionPresenter.shortReason(message)
                connectivityByEndpoint[id] = .authFailed
            case .transient(let message):
                failureReasonByEndpoint[id] = ConnectionPresenter.shortReason(message)
                connectivityByEndpoint[id] = .offline
            }
        case .idle:
            clientsByEndpoint.removeValue(forKey: id)?.stopEventStream()
            connectivityByEndpoint[id] = .offline
        }
        reconcileAllProjects()
        renderUI()
    }

    private func startClient(for ep: EndpointConfig) {
        clientsByEndpoint.removeValue(forKey: ep.id)?.stopEventStream()
        let client = HerdrSocketClient(endpoint: ep)
        clientsByEndpoint[ep.id] = client
        connectivityByEndpoint[ep.id] = .reconnecting

        let epID = ep.id
        client.startEventStream(
            onEvent: { [weak self, weak client] event in
                DispatchQueue.main.async {
                    guard let self, self.isCurrent(client, for: epID) else { return }
                    self.handleBackendEvent(endpointID: epID, event: event)
                }
            },
            onDisconnect: { [weak self, weak client] msg in
                NSLog("[ReGroup] Endpoint %@ event stream disconnected: %@", epID.rawValue, msg)
                DispatchQueue.main.async {
                    guard let self, self.isCurrent(client, for: epID) else { return }
                    if self.failureReasonByEndpoint[epID] == nil {
                        self.noteBackendFailure(epID, "Connection to Herdr was lost")
                    }
                    self.connectivityByEndpoint[epID] = .offline
                    self.reconcileAllProjects()
                    self.renderUI()
                }
            }
        )
    }

    /// False for a client replaced since it was asked: its answer may come from a host that the
    /// endpoint no longer points to.
    func isCurrent(_ client: HerdrSocketClient?, for id: EndpointID) -> Bool {
        client != nil && clientsByEndpoint[id] === client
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
                        guard let self, self.isCurrent(client, for: epID) else { return }
                        self.snapshotsByEndpoint[epID] = snap
                        self.connectivityByEndpoint[epID] = .online
                        self.reconcileAllProjects()
                        self.renderUI()
                    }
                } catch {
                    let reason = ConnectionPresenter.shortReason(error)
                    DispatchQueue.main.async {
                        guard let self, self.isCurrent(client, for: epID) else { return }
                        self.noteBackendFailure(epID, reason)
                        self.connectivityByEndpoint[epID] = .offline
                        self.reconcileAllProjects()
                        self.renderUI()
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
                        guard let self, self.isCurrent(client, for: endpointID) else { return }
                        self.snapshotsByEndpoint[endpointID] = snap
                        self.connectivityByEndpoint[endpointID] = .online
                        self.reconcileAllProjects()
                        self.renderUI()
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
        ).reconcile(
            previousTabsByProject: tabsByProject,
            activeTabKeyByProject: activeTabKeyByProject,
            pendingRestoreByProject: pendingRestoreTabKeyByProject
        )
        tabsByProject = result.tabsByProject
        activeTabKeyByProject = result.activeTabKeyByProject
        pendingRestoreTabKeyByProject = result.pendingRestoreByProject
    }
}

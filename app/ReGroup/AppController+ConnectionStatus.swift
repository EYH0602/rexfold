import AppKit

// Tracks what the connection status UI needs beyond ConnectivityState: how long an endpoint has
// been connecting, why it failed, and whether the forwarder retries by itself.

extension ReGroupAppDelegate {
    /// Connections faster than this show no status at all (local Herdr takes a few milliseconds).
    static let connectingGraceSeconds = 0.8

    func connectionPresenter() -> ConnectionPresenter {
        ConnectionPresenter(
            config: workspaceConfig,
            connectivityByEndpoint: connectivityByEndpoint,
            settlingFrom: settlingByEndpoint.mapValues(\.from),
            autoRetrying: Set(forwardersByEndpoint.filter { _, fwd in
                switch fwd.state {
                case .connecting, .failed(.transient): return true
                case .idle, .ready, .failed(.auth): return false
                }
            }.keys),
            failureReasons: failureReasonByEndpoint
        )
    }

    /// Runs on every change of `connectivityByEndpoint`.
    func connectivityDidChange(from old: [EndpointID: ConnectivityState]) {
        for (id, state) in connectivityByEndpoint where old[id] != state {
            settlingByEndpoint.removeValue(forKey: id)?.timer.cancel()
            if state == .online { failureReasonByEndpoint[id] = nil }
            guard state == .reconnecting else { continue }
            let timer = DispatchWorkItem { [weak self] in
                self?.settlingByEndpoint[id] = nil
                self?.renderUI()
            }
            settlingByEndpoint[id] = (from: old[id] ?? .online, timer: timer)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectingGraceSeconds, execute: timer)
        }
    }

    /// Records why a Herdr call failed, unless the forwarder already gave a more precise reason.
    func noteBackendFailure(_ id: EndpointID, _ reason: String) {
        if case .failed = forwardersByEndpoint[id]?.state { return }
        failureReasonByEndpoint[id] = reason
    }

    /// ⌘R and "Retry Now": reconnects every endpoint and skips any pending backoff wait. If
    /// workspace.json could not be loaded, tries that again first.
    func retryConnections() {
        let reloading = configProblem != nil
        if reloading { loadConfig() }
        setupClients()
        refreshAllEndpoints()
        if reloading { renderUI() }
    }
}

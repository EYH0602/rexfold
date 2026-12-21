import Foundation

// Pure decision of what to tell the user about endpoints that are not online: the status items in
// the tab bar and the message in the pane area. Holds no UI or I/O; renderUI feeds it current state.

/// One endpoint that is not online, in the words shown to the user.
struct EndpointStatus: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case connecting
        case offline(willRetry: Bool)
        case signInFailed
        /// `simulatedOffline` in workspace.json: never connects, so retrying is pointless.
        case disabled
    }

    let endpointID: EndpointID
    let hostAlias: String
    let sshTarget: String?
    let kind: Kind
    /// Short cause of the last failure, when known.
    let reason: String?

    var connectivity: ConnectivityState {
        switch kind {
        case .connecting: return .reconnecting
        case .offline, .disabled: return .offline
        case .signInFailed: return .authFailed
        }
    }

    /// Whether "Retry Now" (⌘R) would start an attempt that is not already running.
    var canRetryNow: Bool {
        switch kind {
        case .offline, .signInFailed: return true
        case .connecting, .disabled: return false
        }
    }

    /// Compact state for the tab bar, shown after the host alias.
    var shortLabel: String {
        switch kind {
        case .connecting: return "connecting…"
        case .offline(willRetry: true): return "offline, retrying"
        case .offline(willRetry: false), .disabled: return "offline"
        case .signInFailed: return "sign-in failed"
        }
    }

    var headline: String {
        switch kind {
        case .connecting: return "Connecting to \(hostAlias)…"
        case .offline, .disabled: return "\(hostAlias) is offline"
        case .signInFailed: return "Sign-in to \(hostAlias) failed"
        }
    }

    /// What happens next, or what the user has to do.
    var nextStep: String {
        switch kind {
        case .connecting:
            return "Its tabs appear once it is online."
        case .offline(willRetry: true):
            return "ReGroup keeps retrying. Press ⌘R to retry now."
        case .offline(willRetry: false):
            return sshTarget == nil
                ? "Check that Herdr is running on this Mac, then press ⌘R."
                : "ReGroup is not retrying. Press ⌘R to reconnect."
        case .signInFailed:
            return "Check that “ssh \(sshTarget ?? hostAlias)” works in Terminal without a prompt, then press ⌘R."
        case .disabled:
            return "It is set to simulatedOffline in workspace.json."
        }
    }

    /// The failure reason as a sentence; while connecting it describes the previous attempt.
    var reasonText: String? {
        reason.map { kind == .connecting ? "Last attempt: \($0)" : $0 }
    }

    /// Full text for tooltips and VoiceOver.
    var detail: String {
        let title = headline.hasSuffix("…") ? headline : headline + "."
        return ["\(title) \(nextStep)", reasonText].compactMap { $0 }.joined(separator: "\n")
    }

    /// Strip above cached tabs, whose terminals are hidden while the endpoint is not online.
    var bannerText: String {
        switch kind {
        case .connecting: return "Connecting to \(hostAlias)… · Read-only · No input queued"
        case .offline(willRetry: true): return "\(hostAlias) is offline · Retrying automatically · Read-only"
        case .offline(willRetry: false), .disabled: return "\(hostAlias) is offline · Read-only · No input queued"
        case .signInFailed: return "Sign-in to \(hostAlias) failed · Not retrying · Read-only"
        }
    }
}

/// Centered message for the pane area when there is no tab to show.
struct PaneMessage: Equatable, Sendable {
    enum Action: String, Sendable {
        case newTerminal = "New Terminal"
        case newTerminalHere = "New Terminal here"
        case showAllTabs = "Show all project tabs"
        case retryNow = "Retry Now"
        case showInFinder = "Show in Finder"
    }

    /// Empty while a connection has only just started, to avoid flashing text.
    var title: String
    var detail: String?
    var reason: String?
    var actions: [Action] = []
}

struct ConnectionPresenter {
    let config: WorkspaceConfig
    let connectivityByEndpoint: [EndpointID: ConnectivityState]
    /// Endpoints that started connecting a moment ago, with the state to keep showing meanwhile
    /// (`.online` = show nothing yet), so fast connections and fast retries do not flicker.
    var settlingFrom: [EndpointID: ConnectivityState] = [:]
    /// Endpoints whose forwarder retries (or is retrying) without the user.
    var autoRetrying: Set<EndpointID> = []
    var failureReasons: [EndpointID: String] = [:]

    /// Connectivity to render: the real state, except while an endpoint is settling.
    var shownConnectivity: [EndpointID: ConnectivityState] {
        Dictionary(uniqueKeysWithValues: config.endpoints.map { ep in
            let real = connectivityByEndpoint[ep.id] ?? .offline
            return (ep.id, real == .reconnecting ? settlingFrom[ep.id] ?? real : real)
        })
    }

    /// Every configured endpoint the user should see as not online.
    var statusByEndpoint: [EndpointID: EndpointStatus] {
        let shown = shownConnectivity
        var result: [EndpointID: EndpointStatus] = [:]
        for ep in config.endpoints {
            let kind: EndpointStatus.Kind
            switch shown[ep.id] ?? .offline {
            case .online: continue
            case .reconnecting: kind = .connecting
            case .authFailed: kind = .signInFailed
            case .offline:
                kind = ep.simulatedOffline == true ? .disabled : .offline(willRetry: autoRetrying.contains(ep.id))
            }
            result[ep.id] = EndpointStatus(
                endpointID: ep.id, hostAlias: ep.alias,
                sshTarget: (ep.sshTarget?.isEmpty ?? true) ? nil : ep.sshTarget,
                kind: kind, reason: failureReasons[ep.id]
            )
        }
        return result
    }

    /// Status items for the tab bar: endpoints with work roots in scope but no visible tab, one each,
    /// in work root order. Endpoints with cached tabs show their state on those tabs instead.
    func tabBarItems(projectID: ProjectID, filter: WorkRootID?, visibleTabs: [TabRecord]) -> [EndpointStatus] {
        let withTabs = Set(visibleTabs.map(\.ref.endpointID))
        let statuses = statusByEndpoint
        return endpointsInScope(projectID: projectID, filter: filter)
            .filter { !withTabs.contains($0) }
            .compactMap { statuses[$0] }
    }

    /// Message for the pane area when no tab can be shown.
    ///
    /// Args:
    ///   restoringFrom: Endpoint of last launch's tab while it is still awaited; it is then the only
    ///     relevant endpoint, even if other hosts already have tabs.
    func paneMessage(project: Project, filter: WorkRootID?, restoringFrom: EndpointID? = nil) -> PaneMessage {
        let scope = restoringFrom.map { [$0] } ?? endpointsInScope(projectID: project.id, filter: filter)
        guard !scope.isEmpty else { return PaneMessage(title: "No work roots configured for \(project.name)") }

        let filterRoot = config.workRoots.first { $0.id == filter }
        let anyOnline = scope.contains { connectivityByEndpoint[$0] == .online }
        var actions: [PaneMessage.Action] = []
        if anyOnline { actions.append(filterRoot == nil ? .newTerminal : .newTerminalHere) }
        if filterRoot != nil, restoringFrom == nil { actions.append(.showAllTabs) }

        let all = statusByEndpoint
        let statuses = scope.compactMap { all[$0] }
        guard let first = statuses.first else {
            if scope.contains(where: { connectivityByEndpoint[$0] == .reconnecting }) { return PaneMessage(title: "") }
            if let unknown = scope.first(where: { id in !config.endpoints.contains { $0.id == id } }) {
                return PaneMessage(title: "Unknown host in \(filterRoot?.alias ?? project.name)",
                                   detail: "workspace.json has no endpoint with id “\(unknown.rawValue)”.",
                                   actions: actions)
            }
            return PaneMessage(title: "No open tabs in \(filterRoot?.alias ?? project.name)", actions: actions)
        }
        if statuses.contains(where: \.canRetryNow) { actions.insert(.retryNow, at: 0) }

        let onlineNote = anyOnline ? "The hosts that are online have no open tabs." : nil
        if statuses.count == 1 {
            return PaneMessage(title: first.headline,
                               detail: [first.nextStep, onlineNote].compactMap { $0 }.joined(separator: "\n"),
                               reason: first.reasonText, actions: actions)
        }
        // Several hosts: one line each, then the step that needs the user most.
        let lines = statuses.map { "\($0.hostAlias): \($0.shortLabel)" }
        let step = (statuses.first { $0.kind == .signInFailed } ?? statuses.first(where: \.canRetryNow))?.nextStep
        return PaneMessage(title: "\(statuses.count) hosts are not online",
                           detail: (lines + [step, onlineNote].compactMap { $0 }).joined(separator: "\n"),
                           actions: actions)
    }

    private func endpointsInScope(projectID: ProjectID, filter: WorkRootID?) -> [EndpointID] {
        var seen = Set<EndpointID>()
        return config.workRoots
            .filter { $0.projectID == projectID && (filter == nil || $0.id == filter) }
            .map(\.endpointID)
            .filter { seen.insert($0).inserted }
    }

    // MARK: - Failure reasons

    /// Turns a forwarder message (often the last line of ssh's stderr) into a short reason.
    static func shortReason(_ message: String) -> String {
        let lower = message.lowercased()
        let known: [(String, String)] = [
            ("could not resolve hostname", "Host name not found"),
            ("permission denied", "SSH key was not accepted"),
            ("too many authentication failures", "SSH key was not accepted"),
            ("host key verification failed", "Host key is unknown or has changed"),
            ("remote host identification has changed", "Host key is unknown or has changed"),
            ("connection refused", "Connection refused"),
            ("timed out", "Connection timed out"),
            ("no route to host", "No network route to the host"),
            ("network is unreachable", "Network is unreachable"),
            ("forward did not answer", "Herdr did not answer over SSH"),
        ]
        if let match = known.first(where: { lower.contains($0.0) }) { return match.1 }
        let line = message.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > 100 ? trimmed.prefix(99) + "…" : trimmed
    }

    /// Short reason for a failed Herdr call, without socket paths.
    static func shortReason(_ error: Error) -> String {
        switch error {
        case BackendError.missingSocketPath: return "Herdr socket not found"
        case BackendError.socketConnectFailed: return "Herdr is not answering"
        default: return "Connection to Herdr was lost"
        }
    }
}

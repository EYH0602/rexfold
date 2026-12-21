import Foundation

// Pure decision of what a newly loaded workspace.json changes in the running app.

/// What the window shows.
struct WorkspaceSelection: Equatable, Sendable {
    var projectID: ProjectID?
    var workRootFilter: WorkRootID?
    var activeTabKeyByProject: [ProjectID: String] = [:]
}

struct ConfigReload: Equatable, Sendable {
    /// Endpoints that were removed or now lead somewhere else. Everything known about them (forwarder,
    /// client, snapshot, terminals) belongs to the old settings and has to go.
    let droppedEndpoints: Set<EndpointID>
    let selection: WorkspaceSelection

    /// Args:
    ///   old: Config in memory, including UI changes that were not saved.
    ///   new: Config just loaded. It wins over unsaved changes.
    ///   current: What the window shows now.
    init(from old: WorkspaceConfig, to new: WorkspaceConfig, current: WorkspaceSelection) {
        droppedEndpoints = Set(old.endpoints.filter { before in
            !new.endpoints.contains { $0.id == before.id && $0.connectsLike(before) }
        }.map(\.id))

        // Where the file agrees with memory, the window stays as it is: a tab can be active without
        // having been saved, for example the first one of a project.
        let ids = new.projects.map(\.id)
        let keepsProject = new.selectedProjectID == old.selectedProjectID && current.projectID.map(ids.contains) == true
        let projectID = keepsProject ? current.projectID : new.selectedProjectID.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
        let keepsFilter = projectID == current.projectID
            && new.workRoots.contains { $0.id == current.workRootFilter && $0.projectID == projectID }

        var activeTabs: [ProjectID: String] = [:]
        for project in new.projects {
            let before = old.projects.first { $0.id == project.id }
            let shown = before?.lastActiveTabKey == project.lastActiveTabKey ? current.activeTabKeyByProject[project.id] : nil
            activeTabs[project.id] = shown ?? project.lastActiveTabKey
        }
        selection = WorkspaceSelection(projectID: projectID,
                                       workRootFilter: keepsFilter ? current.workRootFilter : nil,
                                       activeTabKeyByProject: activeTabs)
    }
}

private extension EndpointConfig {
    /// Whether both lead to the same Herdr. Every setting except the display name counts.
    func connectsLike(_ other: EndpointConfig) -> Bool {
        var renamed = self
        renamed.alias = other.alias
        return renamed == other
    }
}

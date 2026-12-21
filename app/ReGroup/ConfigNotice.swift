import Foundation

/// Notice shown while UI changes are not being saved to workspace.json. Pure; the wording is tested.
struct ConfigNotice: Equatable, Sendable {
    enum Action: String, Sendable {
        /// Loads the file from disk; same as ⌘R.
        case reload = "Reload"
        case saveAgain = "Try Again"
    }

    let text: String
    /// Every problem in the file, one per line, when `text` names only the first.
    var detail: String?
    let action: Action
    /// Offers "Show in Finder", for a file the user has to fix.
    var showsFile = false
}

extension ConfigNotice {
    /// Notice for a failed save; nil if the pane area already explains that no config is loaded.
    init?(saveError: Error, fileName: String) {
        switch saveError {
        case ConfigSaveError.notLoaded:
            return nil
        case ConfigSaveError.changedOnDisk(nil):
            self.init(text: "\(fileName) was changed outside ReGroup, so selected tabs and tab order are no longer saved. "
                + "Reload (⌘R) uses the edited file and drops the unsaved changes.", action: .reload)
        case ConfigSaveError.changedOnDisk(let problem?):
            self.init(invalidEdit: problem, fileName: fileName)
        default:
            self.init(text: "\(fileName) could not be saved: \(Self.reason(saveError)) "
                + "Selected tabs and tab order are kept only until you quit.", action: .saveAgain)
        }
    }

    /// Notice for an edited file that cannot be loaded; the running session stays as it is.
    init(invalidEdit problem: ConfigProblem, fileName: String) {
        let more = problem.issues.count - 1
        let issue = (problem.issues.first ?? "").trimmingCharacters(in: ["."])
        self.init(
            text: "\(fileName) was changed outside ReGroup and cannot be loaded: \(issue)"
                + (more > 0 ? " (and \(more) more)" : "")
                + ". ReGroup keeps running with the previous settings and saves nothing. Fix the file, then reload (⌘R).",
            detail: more > 0 ? problem.issues.joined(separator: "\n") : nil,
            action: .reload, showsFile: true
        )
    }

    /// Foundation's messages name the temporary file, which means nothing to the user.
    private static func reason(_ error: Error) -> String {
        switch (error as? CocoaError)?.code {
        case .fileWriteNoPermission?: return "ReGroup may not write to its folder."
        case .fileWriteOutOfSpace?: return "The disk is full."
        case .fileWriteVolumeReadOnly?: return "The disk is read-only."
        default:
            let text = error.localizedDescription
            return text.hasSuffix(".") ? text : text + "."
        }
    }
}

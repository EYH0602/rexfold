import Foundation

// Loads, checks and saves workspace.json. A file that cannot be used is reported, never replaced.

enum ConfigLoadResult {
    /// No file yet at the default location (first launch).
    case missing
    case loaded(WorkspaceConfig)
    case failed(ConfigProblem)
}

/// Why workspace.json cannot be used, one line per issue, in words for the user.
struct ConfigProblem: LocalizedError, Equatable, Sendable {
    let issues: [String]

    /// A file the user named with `--config` is not there.
    static let missingFile = ConfigProblem(issues: ["The file does not exist. Check the path given with --config."])

    var errorDescription: String? { issues.joined(separator: "; ") }

    func paneMessage(fileURL: URL) -> PaneMessage {
        let limit = 5
        var lines = Array(issues.prefix(limit))
        if issues.count > limit { lines.append("…and \(issues.count - limit) more") }
        let isMissing = self == .missingFile
        lines += ["", isMissing ? "ReGroup did not create it and is not connected to any host."
                      : "ReGroup left the file unchanged and is not connected to any host.",
                  isMissing ? "Create the file, then press ⌘R." : "Fix the file, then press ⌘R."]
        return PaneMessage(title: "\(fileURL.lastPathComponent) could not be loaded",
                           detail: lines.joined(separator: "\n"),
                           reason: fileURL.path, actions: isMissing ? [.retryNow] : [.retryNow, .showInFinder])
    }
}

enum ConfigSaveError: LocalizedError {
    case notLoaded
    /// The file was edited since it was last loaded or saved; `problem` is set if the edit cannot be loaded.
    case changedOnDisk(problem: ConfigProblem?)

    var errorDescription: String? {
        switch self {
        case .notLoaded: return "the file was not loaded, so it is left unchanged"
        case .changedOnDisk: return "the file was changed by another program, so it is left unchanged"
        }
    }
}

/// Atomic local JSON store. `save` only replaces contents this store itself last loaded or saved, so
/// neither a file that failed to load nor an edit made while the app runs can be overwritten.
@MainActor
final class ConfigStore {
    private enum Access {
        case locked
        /// Contents the file had last; nil if there was no file.
        case writable(lastContents: Data?)
    }

    let fileURL: URL
    /// Set for a path the user chose: a missing file is then a mistake, not a first launch.
    private let mustExist: Bool
    private var access = Access.locked

    init(fileURL: URL, mustExist: Bool = false) {
        self.fileURL = fileURL
        self.mustExist = mustExist
    }

    func load() -> ConfigLoadResult {
        access = .locked
        do {
            guard let data = try readFile() else {
                if mustExist { return .failed(.missingFile) }
                access = .writable(lastContents: nil)
                return .missing
            }
            let config = try WorkspaceConfig.parse(data)
            access = .writable(lastContents: data)
            return .loaded(config)
        } catch {
            return .failed(error)
        }
    }

    /// Loads the file again if it was edited since the last load or save; nil means there is nothing new.
    /// If the edit cannot be loaded, the config from before stays valid: saving works again as soon as
    /// the edit is undone, and is refused until then. A deleted file is not an edit; the next save
    /// writes it again.
    func reload() -> ConfigLoadResult? {
        guard case .writable = access else { return load() }
        do {
            guard let edit = try readEdit() else { return nil }
            access = .writable(lastContents: edit.contents)
            return .loaded(edit.config)
        } catch {
            return .failed(error)
        }
    }

    /// The file's contents and config if they are not what this store last loaded or saved. An edit
    /// that means the same to the app (formatting, unknown fields) is taken over without a word.
    private func readEdit() throws(ConfigProblem) -> (contents: Data, config: WorkspaceConfig)? {
        guard case .writable(let lastContents) = access,
              let contents = try readFile(), contents != lastContents else { return nil }
        let config = try WorkspaceConfig.parse(contents)
        if let lastContents, let last = try? WorkspaceConfig.parse(lastContents).encoded(), last == (try? config.encoded()) {
            access = .writable(lastContents: contents)
            return nil
        }
        return (contents, config)
    }

    func save(_ config: WorkspaceConfig) throws {
        guard case .writable = access else { throw ConfigSaveError.notLoaded }
        let isEdited: Bool
        do throws(ConfigProblem) {
            isEdited = try readEdit() != nil
        } catch {
            throw ConfigSaveError.changedOnDisk(problem: error)
        }
        if isEdited { throw ConfigSaveError.changedOnDisk(problem: nil) }
        guard case .writable(let lastContents) = access else { throw ConfigSaveError.notLoaded }

        // Replacing a link fails, so write to the file it points to.
        let fileURL = fileURL.resolvingSymlinksInPath()
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try contents(for: config, replacing: lastContents)

        let tmpURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpURL) } // only still there after an error
        try data.write(to: tmpURL)
        // Atomic replace preserving prior file on error
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmpURL)
        access = .writable(lastContents: data)
    }

    /// The new file contents: `config`, plus the fields of the old contents that the app does not know.
    private func contents(for config: WorkspaceConfig, replacing old: Data?) throws -> Data {
        let new = try JSONText(config.encoded())
        guard let old else { return new.prettyPrinted() }
        let known = try JSONText(WorkspaceConfig.parse(old).encoded())
        return try JSONText(old).carryingUnknownFields(known: known, into: new).prettyPrinted()
    }

    /// The file's contents, or nil when there is no file.
    private func readFile() throws(ConfigProblem) -> Data? {
        do {
            return try Data(contentsOf: fileURL)
        } catch {
            guard (error as? CocoaError)?.code == .fileReadNoSuchFile else {
                throw ConfigProblem(issues: [error.localizedDescription])
            }
            // A link whose target is gone (say, an unmounted volume) is not a first launch.
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path)) != nil {
                throw ConfigProblem(issues: ["The file is a link to a file that does not exist."])
            }
            return nil
        }
    }

    static func defaultConfigURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("ReGroup/workspace.json")
    }
}

// MARK: - Parsing

extension WorkspaceConfig {
    /// Stands in while workspace.json cannot be used: nothing to show, connect to or act on.
    static let empty = WorkspaceConfig(endpoints: [], groups: [], projects: [], workRoots: [])

    /// Decodes and checks the contents of workspace.json.
    static func parse(_ data: Data) throws(ConfigProblem) -> WorkspaceConfig {
        guard !data.isEmpty else { throw ConfigProblem(issues: ["The file is empty."]) }
        let config: WorkspaceConfig
        do {
            config = try JSONDecoder().decode(WorkspaceConfig.self, from: data)
        } catch {
            let issue = (error as? DecodingError).map { describe($0, in: data) } ?? error.localizedDescription
            throw ConfigProblem(issues: [issue])
        }
        let issues = config.duplicateIDs()
        guard issues.isEmpty else { throw ConfigProblem(issues: issues) }
        return config
    }

    /// Repeated IDs that crash the app (endpoints), or show tabs under the wrong entry and create them
    /// on the wrong host (projects, work roots). Repeated group IDs and references to unknown IDs only
    /// affect the entry itself, so they do not keep the rest of the config from loading.
    private func duplicateIDs() -> [String] {
        func duplicates(_ list: String, _ ids: [String]) -> [String] {
            var firstIndex: [String: Int] = [:]
            return ids.enumerated().compactMap { index, id in
                guard let first = firstIndex[id] else {
                    firstIndex[id] = index
                    return nil
                }
                return "\(list)[\(index)]: id “\(id)” is already used by \(list)[\(first)]"
            }
        }
        return duplicates("endpoints", endpoints.map(\.id.rawValue))
            + duplicates("projects", projects.map(\.id.rawValue))
            + duplicates("workRoots", workRoots.map(\.id.rawValue))
    }

    fileprivate func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    // MARK: - Error wording

    private static func describe(_ error: DecodingError, in data: Data) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            return "\(location(context)): missing field “\(key.stringValue)”"
        case .typeMismatch(let type, let context):
            return "\(location(context)): expected \(name(of: type))"
        case .valueNotFound(let type, let context):
            return "\(location(context)): expected \(name(of: type)), found null"
        case .dataCorrupted(let context):
            if let syntaxError = context.underlyingError { return "Invalid JSON: \(describe(syntaxError as NSError, in: data))" }
            // Foundation's wording for an unknown enum value.
            if let value = context.debugDescription.firstMatch(of: /invalid String value (.*)/) {
                return "\(location(context)): unknown value “\(value.1)”"
            }
            return "\(location(context)): \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }

    /// Path in the file, such as `groups[0].order`.
    private static func location(_ context: DecodingError.Context) -> String {
        let path = context.codingPath.reduce(into: "") { path, key in
            if let index = key.intValue { path += "[\(index)]" } else { path += (path.isEmpty ? "" : ".") + key.stringValue }
        }
        return path.isEmpty ? "top level" : path
    }

    private static func name(of type: Any.Type) -> String {
        switch type {
        case is String.Type: return "text in quotes"
        case is Int.Type: return "a whole number"
        case is Bool.Type: return "true or false"
        default: return "\(type)".hasPrefix("Array") ? "a list [ ]" : "an object { }"
        }
    }

    /// The parser's message with the line and column of the character it names. Foundation's own
    /// position is sometimes one character late, which can be the next line.
    private static func describe(_ syntaxError: NSError, in data: Data) -> String {
        let message = syntaxError.userInfo[NSDebugDescriptionErrorKey] as? String ?? syntaxError.localizedDescription
        guard let match = message.firstMatch(of: /^(.*?'(.)'.*?) around line/),
              var index = syntaxError.userInfo["NSJSONSerializationErrorIndex"] as? Int,
              index <= data.count else { return message }
        let bytes = [UInt8](data)
        let named = match.2.utf8.first
        if index > 0, bytes[index - 1] == named, index == bytes.count || bytes[index] != named { index -= 1 }
        let lines = bytes[..<index].split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        return "\(match.1) at line \(lines.count), column \((lines.last?.count ?? 0) + 1)"
    }
}

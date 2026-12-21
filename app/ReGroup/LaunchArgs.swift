import Foundation

/// Command-line options of the app.
struct LaunchArgs: Equatable {
    /// Explicit workspace.json; nil means the default location.
    var configPath: String?
    var bridgePath: String?

    struct UsageError: LocalizedError, Equatable {
        let errorDescription: String?
    }

    /// Unknown arguments are ignored: macOS adds its own.
    static func parse(_ arguments: [String]) throws(UsageError) -> LaunchArgs {
        var result = LaunchArgs()
        var i = 1
        while i < arguments.count {
            let value = i + 1 < arguments.count ? arguments[i + 1] : nil
            switch arguments[i] {
            case "--config":
                // Falling back to the default config here would connect to hosts the user did not ask for.
                guard let value, !value.isEmpty, !value.hasPrefix("--") else {
                    throw UsageError(errorDescription: "--config needs the path of a workspace.json file")
                }
                result.configPath = value
                i += 1
            case "--bridge":
                if let value { result.bridgePath = value; i += 1 }
            default:
                break
            }
            i += 1
        }
        return result
    }

    @MainActor
    func makeConfigStore() -> ConfigStore {
        guard let configPath else { return ConfigStore(fileURL: ConfigStore.defaultConfigURL()) }
        return ConfigStore(fileURL: URL(fileURLWithPath: configPath), mustExist: true)
    }
}

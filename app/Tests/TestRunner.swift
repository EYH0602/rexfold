import Foundation

// Minimal test harness + runner. The app is built with plain swiftc, so there is no .xctest runner.

// MARK: - Harness

nonisolated(unsafe) var failures: [String] = []
nonisolated(unsafe) var checks = 0

func expect(_ cond: @autoclosure () -> Bool, _ msg: String, file: StaticString = #fileID, line: UInt = #line) {
    checks += 1
    if !cond() { failures.append("\(file):\(line): \(msg)") }
}

func expectEqual<T: Equatable>(_ a: T, _ b: T, _ msg: String = "", file: StaticString = #fileID, line: UInt = #line) {
    expect(a == b, "\(msg) expected \(b), got \(a)", file: file, line: line)
}

// MARK: - Runner

@main
enum TestRunner {
    static func main() {
        let suites: [(String, [(String, () -> Void)])] = [
            ("TabReconciler", tabReconcilerTests()),
            ("TabOrder", tabOrderTests()),
            ("SSHForward", sshForwardTests()),
            ("TabBarView", tabBarViewTests()),
            ("ConnectionStatus", connectionStatusTests()),
            ("EndpointStatusStrip", endpointStatusStripTests()),
            ("ConfigStore", configStoreTests()),
            ("ConfigReload", configReloadTests()),
            ("LaunchArgs", launchArgsTests()),
            ("UnknownFields", unknownFieldTests()),
        ]
        var total = 0
        var failedTests = 0
        for (suite, tests) in suites {
            for (name, fn) in tests {
                total += 1
                let before = failures.count
                fn()
                if failures.count == before {
                    print("PASS  \(suite).\(name)")
                } else {
                    failedTests += 1
                    print("FAIL  \(suite).\(name)")
                    for f in failures[before...] { print("      \(f)") }
                }
            }
        }
        print("\(total - failedTests)/\(total) tests passed (\(checks) checks)")
        exit(failedTests == 0 ? 0 : 1)
    }
}

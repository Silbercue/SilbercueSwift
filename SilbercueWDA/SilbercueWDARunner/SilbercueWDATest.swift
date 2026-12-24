import XCTest

/// Hands suppressed XCTest issues from the test case over to the HTTP router.
final class XCTestIssueBox: @unchecked Sendable {
    static let shared = XCTestIssueBox()
    private let lock = NSLock()
    private var issue: String?

    /// Keeps the first issue — follow-up issues are usually consequences of it.
    func store(_ description: String) {
        lock.withLock { issue = issue ?? description }
    }

    /// Returns the stored issue and clears it.
    @discardableResult
    func take() -> String? {
        lock.withLock {
            defer { issue = nil }
            return issue
        }
    }
}

/// SilbercueWDA entry point — "one long test" pattern.
/// The test starts an async HTTP server in a Task and blocks forever.
final class SilbercueWDATest: XCTestCase {

    override class var defaultTestSuite: XCTestSuite {
        let suite = XCTestSuite(name: "SilbercueWDAServer")
        suite.addTest(SilbercueWDATest(selector: #selector(testRunServer)))
        return suite
    }

    override func setUp() {
        super.setUp()
        // Critical: XCTest assertion failures (e.g. typeText without focus)
        // must NOT kill the WDA server process.
        continueAfterFailure = true
    }

    /// XCUITest failures (ambiguous match, stale element) end the test even with
    /// continueAfterFailure = true, which takes the HTTP server down with it.
    /// Not calling super suppresses the issue; the router reports it to the client instead.
    override func record(_ issue: XCTIssue) {
        print("[SilbercueWDA] XCTest issue: \(issue.compactDescription)")
        XCTestIssueBox.shared.store(issue.compactDescription)
    }

    @objc func testRunServer() {
        let port: UInt16 = {
            if let portStr = ProcessInfo.processInfo.environment["USE_PORT"],
               let p = UInt16(portStr) {
                return p
            }
            return 8100
        }()

        Task {
            do {
                print("[SilbercueWDA] Starting server on port \(port)")
                try await SilbercueWDAServer.shared.start(port: port)
            } catch {
                print("[SilbercueWDA] Server error: \(error)")
            }
        }

        // Block forever — FlyingFox server runs in Task until process is killed
        let runLoop = RunLoop.current
        while true {
            runLoop.run(until: Date(timeIntervalSinceNow: 1.0))
        }
    }
}

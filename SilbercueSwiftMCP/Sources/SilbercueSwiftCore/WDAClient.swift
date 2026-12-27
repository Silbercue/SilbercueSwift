import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Which WDA backend to use for UI automation.
public enum WDABackend: String, Sendable {
    case silbercueWDA   // Our own lightweight WDA replacement
    case originalWDA    // Facebook's WebDriverAgent

    public var bundleId: String {
        switch self {
        case .silbercueWDA: return "com.silbercue.wda.runner.xctrunner"
        case .originalWDA:  return "com.facebook.WebDriverAgentRunner.xctrunner"
        }
    }

    public var displayName: String {
        switch self {
        case .silbercueWDA: return "SilbercueWDA"
        case .originalWDA:  return "Original WDA (Facebook)"
        }
    }
}

/// Direct HTTP client for WebDriverAgent — no Appium overhead.
/// WDA runs on http://localhost:8100 by default.
/// Supports both SilbercueWDA and Original WDA with automatic fallback.
public actor WDAClient {
    /// Legacy singleton — use WDAClientManager.client(for: udid) for multi-sim.
    public static let shared = WDAClient()

    private var baseURL: String
    /// Port of this simulator's runner (used for cleanup and deploy). Changes if the runner moves.
    public private(set) var port: UInt16
    /// UDID of the simulator this client is bound to. Nil for legacy singleton.
    public let udid: String?
    /// Asks the manager for the port of this simulator's runner. Nil for the legacy singleton.
    private let claimPort: (@Sendable () async -> (port: UInt16, hasRunner: Bool)?)?
    /// True once the runner on `port` is known to belong to this simulator. Reset on any failure.
    private var portVerified = false
    private var sessionId: String?
    private var knownSessionIds: [String] = []  // Track all created sessions

    /// Active WDA backend. Default: SilbercueWDA with fallback to Original WDA.
    public private(set) var backend: WDABackend = .silbercueWDA

    /// Info message when fallback was triggered (nil = no fallback).
    public private(set) var fallbackInfo: String?

    /// Guard against concurrent deploys.
    private var isDeploying = false

    /// Handle to the background xcodebuild test process (for cleanup).
    private var deployTask: Task<Void, Never>?

    /// Default timeout for WDA requests (fast fail instead of endless hang)
    private let requestTimeout: TimeInterval = 10
    /// Quick timeout for health-check pings
    private let healthCheckTimeout: TimeInterval = 2

    /// Create a WDAClient for a specific port and simulator UDID. Used by WDAClientManager for multi-sim.
    public init(
        port: UInt16, udid: String,
        claimPort: (@Sendable () async -> (port: UInt16, hasRunner: Bool)?)? = nil
    ) {
        self.port = port
        self.udid = udid
        self.claimPort = claimPort
        self.baseURL = "http://localhost:\(port)"
    }

    /// Legacy init — reads WDA_BASE_URL env var, defaults to port 8100.
    private init() {
        self.port = 8100
        self.udid = nil
        self.claimPort = nil
        self.baseURL = ProcessInfo.processInfo.environment["WDA_BASE_URL"] ?? "http://localhost:8100"
    }

    // MARK: - Configuration

    public func setBaseURL(_ url: String) {
        self.baseURL = url
    }

    public func getBaseURL() -> String {
        return baseURL
    }

    public func setBackend(_ newBackend: WDABackend) {
        self.backend = newBackend
        self.fallbackInfo = nil
    }

    // MARK: - Port Ownership

    /// Make sure `port` is served by this simulator's runner, never by another simulator's.
    /// Skipped for custom URLs (wda_url), where the caller decides who answers.
    private func bindToOwnRunner() async throws {
        guard let claimPort, !portVerified, baseURL == "http://localhost:\(port)" else { return }
        guard let claim = await claimPort() else { throw WDAError.wdaNotResponding }
        if claim.port != port {
            Log.warn("WDA for \(udid?.prefix(8) ?? "?")… is on port \(claim.port), not \(port)")
            port = claim.port
            baseURL = "http://localhost:\(claim.port)"
            sessionId = nil
            knownSessionIds.removeAll()
        }
        guard claim.hasRunner else { throw WDAError.wdaNotResponding }
        portVerified = true
    }

    // MARK: - HTTP Helpers

    private func request(
        method: String,
        path: String,
        body: [String: Any]? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> (Data, Int) {
        try await bindToOwnRunner()
        do {
            let result = try await send(method: method, path: path, body: body, timeout: timeout)
            // 421: another simulator's runner took over the port and refused the command.
            guard result.1 == 421, claimPort != nil else { return result }
        } catch {
            portVerified = false
            throw error
        }
        portVerified = false
        try await bindToOwnRunner()
        return try await send(method: method, path: path, body: body, timeout: timeout)
    }

    private func send(
        method: String,
        path: String,
        body: [String: Any]? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> (Data, Int) {
        let effectiveTimeout = timeout ?? requestTimeout
        let urlString = baseURL + path
        guard let url = URL(string: urlString) else {
            throw WDAError.invalidURL(urlString)
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = effectiveTimeout
        if let udid, claimPort != nil, baseURL == "http://localhost:\(port)" {
            req.setValue(udid, forHTTPHeaderField: "X-Simulator-UDID")
        }

        if let body = body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        // Freeze request as let for safe capture in task group closures
        let finalReq = req
        let finalTimeout = effectiveTimeout

        // Hard timeout wrapper — guarantees we never hang longer than effectiveTimeout.
        // URLRequest.timeoutInterval only measures idle time between packets, not total duration.
        // If WDA accepts the connection but never responds, timeoutInterval may never fire.
        return try await withThrowingTaskGroup(of: (Data, Int).self) { group in
            group.addTask {
                let (data, response) = try await URLSession.shared.data(for: finalReq)
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
                return (data, statusCode)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(finalTimeout * 1_000_000_000))
                throw WDAError.wdaNotResponding
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw WDAError.wdaNotResponding
            }
            return result
        }
    }

    private func jsonRequest(
        method: String,
        path: String,
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        let (data, statusCode) = try await request(method: method, path: path, body: body)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(data: data, encoding: .utf8) ?? "?"
            throw WDAError.invalidResponse("Status \(statusCode): \(text)")
        }

        if statusCode >= 400 {
            let errorMsg = (json["value"] as? [String: Any])?["message"] as? String ?? "\(json)"
            throw WDAError.wdaError(statusCode, errorMsg)
        }

        return json
    }

    // MARK: - Health Check & Auto-Restart

    /// Ping WDA /status with a fast 2s timeout. Returns true if WDA is responsive.
    public func isHealthy() async -> Bool {
        do {
            let (_, statusCode) = try await request(method: "GET", path: "/status", timeout: healthCheckTimeout)
            return statusCode < 400
        } catch {
            return false
        }
    }

    /// Restart current backend by terminating and relaunching the xctrunner on the given simulator.
    /// Uses bound UDID if available, falls back to explicit parameter or "booted".
    public func restartWDA(simulator: String? = nil) async throws {
        let simulator = simulator ?? udid ?? "booted"
        let bid = backend.bundleId
        // Kill any lingering WDA process
        let _ = try? await Shell.xcrun(timeout: 5, "simctl", "terminate", simulator, bid)

        // Clean up port — prevents binding conflicts when old WDA left the port occupied.
        // This was previously only done in deploySilbercueWDA, causing restartWDA to fail silently.
        await cleanupPort(port)

        // Pause for clean shutdown and port release (0.5s was too short for TIME_WAIT)
        try await Task.sleep(nanoseconds: 1_000_000_000) // 1s

        // Relaunch WDA with explicit timeout
        let result = try await Shell.run(
            "/usr/bin/xcrun", arguments: ["simctl", "launch", simulator, bid],
            environment: await Self.runnerLaunchEnvironment(port: port),
            timeout: 10
        )
        guard result.succeeded else {
            throw WDAError.wdaRestart("Failed to restart \(backend.displayName): \(result.stderr)")
        }
        // Wait for WDA to become ready (poll up to 10s)
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 500_000_000) // 0.5s
            if await isHealthy() {
                sessionId = nil
                knownSessionIds.removeAll() // All old sessions are invalid after restart
                return
            }
        }
        throw WDAError.wdaRestart("\(backend.displayName) did not become ready within 10s after restart")
    }

    /// Environment for launching an xctrunner via simctl instead of xcodebuild.
    /// Recent Xcode versions no longer embed XCTest.framework in simulator runners, so without
    /// these search paths dyld aborts at launch ("Library not loaded: @rpath/XCTest.framework").
    static func runnerLaunchEnvironment(port: UInt16) async -> [String: String] {
        var env = ["SIMCTL_CHILD_USE_PORT": "\(port)"]
        if let result = try? await Shell.run("/usr/bin/xcode-select", arguments: ["-p"], timeout: 5),
           result.succeeded, !result.stdout.isEmpty {
            let platform = result.stdout + "/Platforms/iPhoneSimulator.platform/Developer"
            env["SIMCTL_CHILD_DYLD_FRAMEWORK_PATH"] = platform + "/Library/Frameworks"
            env["SIMCTL_CHILD_DYLD_LIBRARY_PATH"] = platform + "/usr/lib"
        }
        return env
    }

    /// Kill this simulator's runner if it still holds the port.
    /// Never touches other simulators' runners or unrelated programs on that port.
    private func cleanupPort(_ port: UInt16) async {
        guard let listener = WDAPortScanner.scan()[port], let owner = listener.udid,
              udid == nil || owner == udid?.uppercased() else { return }
        kill(listener.pid, SIGKILL)
        try? await Task.sleep(nanoseconds: 300_000_000) // 0.3s for port release
    }

    /// Lock shared by all MCP server processes. Released by closing the descriptor, or by the
    /// system if the process dies. Gives up after 2 minutes, the deploy then runs unlocked.
    private static func acquireDeployLock() async -> Int32? {
        let directory = NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData"
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let fd = open(directory + "/SilbercueWDA-deploy.lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        for _ in 0..<600 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        Log.warn("deploySilbercueWDA: another deploy holds the lock for 2 minutes, continuing without it")
        close(fd)
        return nil
    }

    /// Stop the xcodebuild that hosted this simulator's previous runner, no matter which MCP
    /// server started it. After its runner dies it lingers for up to a minute and then
    /// terminates whatever runner is on the simulator, including a freshly deployed one.
    private func stopPreviousXcodebuild(simulator: String) async {
        let pattern = "xcodebuild test-without-building .*SilbercueWDA.* id=\(simulator)"
        for signal in ["-TERM", "-KILL"] {
            let _ = try? await Shell.run("/usr/bin/pkill", arguments: [signal, "-f", pattern], timeout: 5)
            for _ in 0..<10 {
                let alive = try? await Shell.run("/usr/bin/pgrep", arguments: ["-f", pattern], timeout: 5)
                if alive?.succeeded != true { return }  // pgrep exits 1 when nothing matches
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    /// Terminate known runners on the simulator and free its port.
    private func cleanupWDAProcesses(simulator: String) async {
        await stopPreviousXcodebuild(simulator: simulator)
        let _ = try? await Shell.xcrun(timeout: 5, "simctl", "terminate", simulator, WDABackend.silbercueWDA.bundleId)
        let _ = try? await Shell.xcrun(timeout: 5, "simctl", "terminate", simulator, WDABackend.originalWDA.bundleId)
        await cleanupPort(port)
    }

    /// Deploy SilbercueWDA to the simulator: build-for-testing + start via xcodebuild test.
    /// Returns true if deploy succeeded and server is healthy, false otherwise.
    /// If a deploy is already in progress, waits for it instead of starting a new one.
    /// Uses bound UDID if available, falls back to explicit parameter or "booted".
    public func deploySilbercueWDA(simulator: String? = nil) async -> Bool {
        let simulator = simulator ?? udid ?? "booted"
        // H3 fix: If another deploy is in progress, wait for it instead of triggering premature fallback.
        // Actor isolation guarantees isDeploying is checked atomically (no await before the set).
        if isDeploying {
            Log.warn("deploySilbercueWDA: concurrent call detected, waiting for existing deploy")
            for i in 1...15 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if await isHealthy() {
                    Log.warn("deploySilbercueWDA: existing deploy succeeded after \(i * 2)s wait")
                    return true
                }
            }
            Log.warn("deploySilbercueWDA: existing deploy did not succeed within 30s")
            return false
        }

        isDeploying = true
        defer { isDeploying = false }

        // Deploys share one build folder and pick the first free port, so only one MCP server
        // may deploy at a time. Another one may have started our runner while we waited.
        let lock = await Self.acquireDeployLock()
        defer { if let lock { close(lock) } }
        if await isHealthy() { return true }

        // H2 fix: Kill lingering processes before deploy (not just Task.cancel)
        deployTask?.cancel()
        deployTask = nil
        await cleanupWDAProcesses(simulator: simulator)

        guard let projectDir = Self.findProjectDir() else {
            Log.warn("deploySilbercueWDA: SilbercueWDA project not found next to the installation")
            return false
        }

        // Resolve UDID for xcodebuild destination
        let udid = await resolveSimulatorUDID(simulator)

        // Deterministic DerivedData so we know where xctestrun lands
        let derivedData = NSHomeDirectory() + "/Library/Developer/Xcode/DerivedData/SilbercueWDA-deploy"

        // Step 1: build-for-testing with -scheme (resolves SPM) + -sdk (Xcode 26
        // workaround: -scheme can't find iOS Simulator destinations for UI testing
        // bundles, but -sdk iphonesimulator without -destination/-arch works)
        let buildArgs = [
            "xcodebuild", "build-for-testing",
            "-project", "\(projectDir)/SilbercueWDA.xcodeproj",
            "-scheme", "SilbercueWDARunner",
            "-sdk", "iphonesimulator",
            "-configuration", "Debug",
            "-derivedDataPath", derivedData,
        ]
        let buildResult: ShellResult
        do {
            buildResult = try await Shell.run("/usr/bin/xcrun", arguments: buildArgs, timeout: 120)
        } catch {
            Log.warn("deploySilbercueWDA build error: \(error)")
            return false
        }
        guard buildResult.succeeded else {
            Log.warn("deploySilbercueWDA build failed: \(buildResult.stderr.prefix(500))")
            return false
        }

        // Step 2: Find xctestrun file and start test-without-building
        let xctestrun = Self.findXctestrun(derivedData: derivedData)
        guard let xctestrun else {
            Log.warn("deploySilbercueWDA: no xctestrun file found in \(derivedData)")
            return false
        }

        // Without a fixed path xcodebuild leaves a new DerivedData folder with a result bundle
        // behind on every start. One folder per simulator, replaced on each deploy, keeps only
        // the latest log. The previous xcodebuild was stopped in cleanupWDAProcesses.
        let runData = Self.runDataPath(udid: udid)
        try? FileManager.default.removeItem(atPath: runData)

        let testArgs = [
            "xcodebuild", "test-without-building",
            "-xctestrun", xctestrun,
            "-derivedDataPath", runData,
            "-destination", "id=\(udid)",
        ]
        // SilbercueWDATest reads USE_PORT. xcodebuild only forwards variables prefixed with
        // TEST_RUNNER_ (prefix stripped) — a plain USE_PORT never reaches the runner.
        let deployPort = port
        deployTask = Task.detached {
            _ = try? await Shell.run(
                "/usr/bin/xcrun", arguments: testArgs,
                environment: ["TEST_RUNNER_USE_PORT": "\(deployPort)"],
                timeout: 3600
            )
        }

        // Step 3: Poll for server readiness (up to 30s)
        for _ in 1...15 {
            try? await Task.sleep(nanoseconds: 2_000_000_000) // 2s
            if await isHealthy() {
                return true
            }
        }
        return false
    }


    /// Locate the SilbercueWDA project that ships with this installation.
    /// Never looks in the working directory: that is usually the user's current repo, and
    /// building a project found there would run code from an untrusted checkout.
    /// Development checkouts are used via SILBERCUEWDA_DIR.
    static func findProjectDir(
        executable: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        var candidates: [String] = []
        if let dir = environment["SILBERCUEWDA_DIR"], dir.hasPrefix("/") { candidates.append(dir) }
        if let executable {
            // Homebrew links bin/ into the Cellar. The link survives upgrades, its target doesn't.
            for binary in [executable, executable.resolvingSymlinksInPath()] {
                let binDir = binary.deletingLastPathComponent()
                candidates.append(binDir.deletingLastPathComponent().path + "/share/silbercueswift/SilbercueWDA")
                candidates.append(binDir.path + "/SilbercueWDA")  // MCPB bundle and release tarball
            }
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0 + "/SilbercueWDA.xcodeproj") }
    }

    /// Folder for the logs of the runner on one simulator.
    static func runDataPath(udid: String, home: String = NSHomeDirectory()) -> String {
        home + "/Library/Developer/Xcode/DerivedData/SilbercueWDA-runs/" + udid
    }

    /// Newest xctestrun file in DerivedData/Build/Products. Its name contains the SDK version,
    /// so files from before an Xcode update stay behind with outdated settings. They are removed.
    static func findXctestrun(derivedData: String) -> String? {
        let products = URL(fileURLWithPath: derivedData + "/Build/Products")
        let files = (try? FileManager.default.contentsOfDirectory(
            at: products, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        let sorted = files.filter { $0.pathExtension == "xctestrun" }.sorted { modified($0) > modified($1) }
        for outdated in sorted.dropFirst() { try? FileManager.default.removeItem(at: outdated) }
        return sorted.first?.path
    }

    /// Resolve simulator identifier to actual UDID.
    private func resolveSimulatorUDID(_ simulator: String) async -> String {
        guard simulator == "booted" else { return simulator }
        let shellResult: ShellResult
        do {
            shellResult = try await Shell.xcrun(timeout: 15, "simctl", "list", "devices", "booted", "-j")
        } catch {
            Log.warn("WDA resolveSimulatorUDID failed: \(error)")
            return simulator
        }
        guard shellResult.succeeded,
              let data = shellResult.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = json["devices"] as? [String: [[String: Any]]] else {
            return simulator
        }
        // Collect all booted sims, pick newest runtime (deterministic)
        var booted: [(udid: String, runtime: String)] = []
        for (runtime, sims) in devices {
            let runtimeName = runtime.split(separator: ".").last.map(String.init) ?? runtime
            for sim in sims {
                if let state = sim["state"] as? String, state == "Booted",
                   let udid = sim["udid"] as? String {
                    booted.append((udid, runtimeName))
                }
            }
        }
        guard let best = booted.sorted(by: { $0.runtime.localizedStandardCompare($1.runtime) == .orderedDescending }).first else {
            return simulator
        }
        return best.udid
    }

    /// Health-check with auto-restart and fallback chain.
    /// Always tries in fixed order: healthy? → deploy SilbercueWDA → fallback Original WDA.
    /// SilbercueWDA is always redeployed, never relaunched: a relaunch would keep running
    /// whatever outdated runner is still installed on the simulator.
    /// H1 fix: Backend state is only updated AFTER confirming which backend is actually running.
    public func ensureWDARunning(simulator: String? = nil) async throws {
        let simulator = simulator ?? udid ?? "booted"
        // 1. Already healthy? Done — whatever backend is active, it works.
        if await isHealthy() { return }

        // 2. Original WDA was active → try relaunching it (we can't build it ourselves)
        if backend == .originalWDA {
            do {
                try await restartWDA(simulator: simulator)
                return
            } catch {
                // Restart failed, continue with fallback chain
            }
        }

        // 3. Always try SilbercueWDA deploy (preferred backend)
        backend = .silbercueWDA
        fallbackInfo = nil
        if await deploySilbercueWDA(simulator: simulator) {
            sessionId = nil
            return
        }

        // 4. SilbercueWDA deploy failed → fallback to Original WDA
        backend = .originalWDA
        fallbackInfo = "SilbercueWDA not available — using Original WDA as fallback"
        sessionId = nil

        if await isHealthy() { return }
        do {
            try await restartWDA(simulator: simulator)
            return
        } catch {
            // Original WDA also failed
        }

        // 5. Nothing works
        throw WDAError.noBackendAvailable
    }

    // MARK: - Session Management

    /// Number of tracked sessions (for leak detection)
    public var sessionCount: Int { knownSessionIds.count }

    /// Warning message if too many sessions are open, nil otherwise.
    public var sessionWarning: String? {
        knownSessionIds.count > 2
            ? "⚠️ \(knownSessionIds.count) WDA sessions tracked. Consider deleting unused sessions to avoid resource leaks."
            : nil
    }

    public func createSession(bundleId: String? = nil) async throws -> String {
        var capabilities: [String: Any] = [:]
        if let bid = bundleId {
            capabilities["bundleId"] = bid
        }

        let body: [String: Any] = [
            "capabilities": [
                "alwaysMatch": capabilities
            ]
        ]

        let json = try await jsonRequest(method: "POST", path: "/session", body: body)

        guard let sessionId = json["sessionId"] as? String
                ?? (json["value"] as? [String: Any])?["sessionId"] as? String else {
            throw WDAError.noSession
        }

        self.sessionId = sessionId
        if !knownSessionIds.contains(sessionId) {
            knownSessionIds.append(sessionId)
        }
        return sessionId
    }

    public func deleteSession() async throws {
        guard let sid = sessionId else { return }
        do {
            _ = try await request(method: "DELETE", path: "/session/\(sid)")
        } catch {
            Log.warn("deleteSession(\(sid)) failed: \(error)")
        }
        knownSessionIds.removeAll { $0 == sid }
        sessionId = nil
    }

    public func ensureSession() async throws -> String {
        if let sid = sessionId {
            // Quick health check with fast timeout
            do {
                let (_, status) = try await request(method: "GET", path: "/session/\(sid)", timeout: healthCheckTimeout)
                if status < 400 { return sid }
            } catch {
                // Session check failed — WDA might be unresponsive
                // Try auto-restart before creating a new session
                try await ensureWDARunning()
            }
        } else {
            // No session yet — still check if WDA is alive before trying to create one
            // This prevents a 10s hang on createSession if WDA is dead
            try await ensureWDARunning()
        }
        return try await createSession()
    }

    // MARK: - Element Finding

    public func findElement(using strategy: String, value: String, scroll: Bool = false, direction: String = "auto", maxSwipes: Int = 10) async throws -> (elementId: String, swipes: Int, rect: ElementRect?, label: String?) {
        let sid = try await ensureSession()
        var body: [String: Any] = ["using": strategy, "value": value]
        if scroll {
            body["scroll"] = true
            body["direction"] = direction
            body["maxSwipes"] = maxSwipes
        }
        let json: [String: Any]
        do {
            json = try await jsonRequest(
                method: "POST",
                path: "/session/\(sid)/element",
                body: body
            )
        } catch let error as WDAError {
            // Enrich 404 errors with session context so the LLM knows the real cause
            if case .wdaError(let code, _) = error, code == 404 {
                throw WDAError.elementNotFound(strategy, "\(value) — session \(sid.prefix(8))… may target wrong app. Try wda_create_session(bundle_id:) first.")
            }
            throw error
        }

        guard let element = json["value"] as? [String: Any],
              let elementId = element["ELEMENT"] as? String ?? element.values.first as? String else {
            throw WDAError.elementNotFound(strategy, value)
        }
        let swipes = element["swipes"] as? Int ?? 0

        // Parse enriched response fields (rect + label) if present
        let rect: ElementRect?
        if let r = element["rect"] as? [String: Any],
           let x = (r["x"] as? NSNumber)?.intValue,
           let y = (r["y"] as? NSNumber)?.intValue,
           let w = (r["width"] as? NSNumber)?.intValue,
           let h = (r["height"] as? NSNumber)?.intValue {
            rect = ElementRect(x: x, y: y, width: w, height: h)
        } else {
            rect = nil
        }
        let label = element["label"] as? String

        return (elementId, swipes, rect, label)
    }

    public func findElements(using strategy: String, value: String) async throws -> [String] {
        let sid = try await ensureSession()
        let json = try await jsonRequest(
            method: "POST",
            path: "/session/\(sid)/elements",
            body: ["using": strategy, "value": value]
        )

        guard let elements = json["value"] as? [[String: Any]] else { return [] }
        return elements.compactMap { elem in
            elem["ELEMENT"] as? String ?? elem.values.first as? String
        }
    }

    // MARK: - Element Geometry

    public struct ElementRect: Sendable {
        public let x: Int
        public let y: Int
        public let width: Int
        public let height: Int

        public var centerX: Int { x + width / 2 }
        public var centerY: Int { y + height / 2 }

        public var description: String {
            "{x:\(x), y:\(y), w:\(width), h:\(height)}"
        }

        public init(x: Int, y: Int, width: Int, height: Int) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public func getElementRect(elementId: String) async throws -> ElementRect {
        let sid = try await ensureSession()
        let json = try await jsonRequest(
            method: "GET",
            path: "/session/\(sid)/element/\(elementId)/rect"
        )
        guard let value = json["value"] as? [String: Any],
              let x = (value["x"] as? NSNumber)?.intValue,
              let y = (value["y"] as? NSNumber)?.intValue,
              let width = (value["width"] as? NSNumber)?.intValue,
              let height = (value["height"] as? NSNumber)?.intValue else {
            throw WDAError.invalidResponse("Invalid rect response")
        }
        return ElementRect(x: x, y: y, width: width, height: height)
    }

    // MARK: - Element Interaction

    public func click(elementId: String) async throws {
        let sid = try await ensureSession()
        _ = try await jsonRequest(method: "POST", path: "/session/\(sid)/element/\(elementId)/click")
    }

    public func getText(elementId: String) async throws -> String {
        let sid = try await ensureSession()
        let json = try await jsonRequest(method: "GET", path: "/session/\(sid)/element/\(elementId)/text")
        return json["value"] as? String ?? ""
    }

    public func setValue(elementId: String, text: String) async throws {
        let sid = try await ensureSession()
        _ = try await jsonRequest(
            method: "POST",
            path: "/session/\(sid)/element/\(elementId)/value",
            body: ["value": Array(text).map(String.init)]
        )
    }

    public func clearElement(elementId: String) async throws {
        let sid = try await ensureSession()
        _ = try await jsonRequest(method: "POST", path: "/session/\(sid)/element/\(elementId)/clear")
    }

    public func getElementAttribute(_ attribute: String, elementId: String) async throws -> String {
        let sid = try await ensureSession()
        let json = try await jsonRequest(method: "GET", path: "/session/\(sid)/element/\(elementId)/attribute/\(attribute)")
        return json["value"] as? String ?? ""
    }

    // MARK: - Touch Actions (W3C Actions API)

    public func tap(x: Double, y: Double) async throws {
        let sid = try await ensureSession()
        let actions: [String: Any] = [
            "actions": [[
                "type": "pointer",
                "id": "finger1",
                "parameters": ["pointerType": "touch"],
                "actions": [
                    ["type": "pointerMove", "duration": 0, "x": Int(x), "y": Int(y)],
                    ["type": "pointerDown", "button": 0],
                    ["type": "pause", "duration": 50],
                    ["type": "pointerUp", "button": 0],
                ]
            ]]
        ]
        _ = try await jsonRequest(method: "POST", path: "/session/\(sid)/actions", body: actions)
    }

    public func doubleTap(x: Double, y: Double) async throws {
        let sid = try await ensureSession()
        let actions: [String: Any] = [
            "actions": [[
                "type": "pointer",
                "id": "finger1",
                "parameters": ["pointerType": "touch"],
                "actions": [
                    ["type": "pointerMove", "duration": 0, "x": Int(x), "y": Int(y)],
                    ["type": "pointerDown", "button": 0],
                    ["type": "pause", "duration": 30],
                    ["type": "pointerUp", "button": 0],
                    ["type": "pause", "duration": 50],
                    ["type": "pointerDown", "button": 0],
                    ["type": "pause", "duration": 30],
                    ["type": "pointerUp", "button": 0],
                ]
            ]]
        ]
        _ = try await jsonRequest(method: "POST", path: "/session/\(sid)/actions", body: actions)
    }

    public func longPress(x: Double, y: Double, durationMs: Int = 1000) async throws {
        let sid = try await ensureSession()
        let actions: [String: Any] = [
            "actions": [[
                "type": "pointer",
                "id": "finger1",
                "parameters": ["pointerType": "touch"],
                "actions": [
                    ["type": "pointerMove", "duration": 0, "x": Int(x), "y": Int(y)],
                    ["type": "pointerDown", "button": 0],
                    ["type": "pause", "duration": durationMs],
                    ["type": "pointerUp", "button": 0],
                ]
            ]]
        ]
        _ = try await jsonRequest(method: "POST", path: "/session/\(sid)/actions", body: actions)
    }

    public func swipe(startX: Double, startY: Double, endX: Double, endY: Double, durationMs: Int = 300) async throws {
        let sid = try await ensureSession()
        let actions: [String: Any] = [
            "actions": [[
                "type": "pointer",
                "id": "finger1",
                "parameters": ["pointerType": "touch"],
                "actions": [
                    ["type": "pointerMove", "duration": 0, "x": Int(startX), "y": Int(startY)],
                    ["type": "pointerDown", "button": 0],
                    ["type": "pointerMove", "duration": durationMs, "x": Int(endX), "y": Int(endY)],
                    ["type": "pointerUp", "button": 0],
                ]
            ]]
        ]
        _ = try await jsonRequest(method: "POST", path: "/session/\(sid)/actions", body: actions)
    }

    public func pinch(centerX: Double, centerY: Double, scale: Double, durationMs: Int = 500) async throws {
        let sid = try await ensureSession()
        let isZoomIn = scale > 1.0

        // Calculate finger offsets so the start/end distance ratio matches the requested scale.
        // Base offset = 50px (comfortable finger spacing). For zoom-in, fingers spread apart;
        // for zoom-out, fingers move closer together.
        let baseOffset = 50.0
        let startOffset = isZoomIn ? baseOffset : baseOffset * scale
        let endOffset = isZoomIn ? baseOffset * scale : baseOffset

        let finger1Start = (x: centerX, y: centerY - startOffset)
        let finger1End   = (x: centerX, y: centerY - endOffset)
        let finger2Start = (x: centerX, y: centerY + startOffset)
        let finger2End   = (x: centerX, y: centerY + endOffset)

        let actions: [String: Any] = [
            "actions": [
                [
                    "type": "pointer",
                    "id": "finger1",
                    "parameters": ["pointerType": "touch"],
                    "actions": [
                        ["type": "pointerMove", "duration": 0, "x": Int(finger1Start.x), "y": Int(finger1Start.y)],
                        ["type": "pointerDown", "button": 0],
                        ["type": "pointerMove", "duration": durationMs, "x": Int(finger1End.x), "y": Int(finger1End.y)],
                        ["type": "pointerUp", "button": 0],
                    ]
                ],
                [
                    "type": "pointer",
                    "id": "finger2",
                    "parameters": ["pointerType": "touch"],
                    "actions": [
                        ["type": "pointerMove", "duration": 0, "x": Int(finger2Start.x), "y": Int(finger2Start.y)],
                        ["type": "pointerDown", "button": 0],
                        ["type": "pointerMove", "duration": durationMs, "x": Int(finger2End.x), "y": Int(finger2End.y)],
                        ["type": "pointerUp", "button": 0],
                    ]
                ],
            ]
        ]
        _ = try await jsonRequest(method: "POST", path: "/session/\(sid)/actions", body: actions)
    }

    public func dragAndDrop(
        sourceElement: String? = nil, targetElement: String? = nil,
        fromX: Double? = nil, fromY: Double? = nil,
        toX: Double? = nil, toY: Double? = nil,
        pressDurationMs: Int = 1000, holdDurationMs: Int = 300,
        velocity: Double? = nil
    ) async throws {
        let sid = try await ensureSession()
        var body: [String: Any] = [
            "pressDuration": Double(pressDurationMs) / 1000.0,
            "holdDuration": Double(holdDurationMs) / 1000.0,
        ]
        if let se = sourceElement { body["sourceElementId"] = se }
        if let te = targetElement { body["targetElementId"] = te }
        if let x = fromX { body["fromX"] = x }
        if let y = fromY { body["fromY"] = y }
        if let x = toX { body["toX"] = x }
        if let y = toY { body["toY"] = y }
        if let v = velocity { body["velocity"] = v }
        _ = try await jsonRequest(method: "POST", path: "/session/\(sid)/wda/drag", body: body)
    }

    // MARK: - Alert Handling

    public struct AlertInfo: Sendable {
        public let text: String
        public let buttons: [String]
    }

    public struct BatchAlertResult: Sendable {
        public let count: Int
        public let alerts: [AlertDetail]

        public struct AlertDetail: Sendable {
            public let text: String
            public let buttons: [String]
            public let source: String
        }
    }

    /// Get alert text. Returns nil if no alert is visible (404 from WDA).
    public func getAlertText() async -> AlertInfo? {
        guard let sid = try? await ensureSession() else { return nil }
        do {
            let json = try await jsonRequest(method: "GET", path: "/session/\(sid)/alert/text")
            let text = json["value"] as? String ?? ""
            let buttons = json["buttons"] as? [String] ?? []
            return AlertInfo(text: text, buttons: buttons)
        } catch {
            return nil // No alert visible
        }
    }

    /// Accept the current alert or all visible alerts.
    public func acceptAlert(buttonLabel: String? = nil, all: Bool = false) async throws -> AlertInfo? {
        let sid = try await ensureSession()
        var body: [String: Any] = [:]
        if let label = buttonLabel { body["name"] = label }
        if all { body["all"] = true }

        let json = try await jsonRequest(method: "POST", path: "/session/\(sid)/alert/accept", body: body.isEmpty ? nil : body)
        let text = json["alertText"] as? String
        let buttons = json["buttons"] as? [String]
        if let text, let buttons {
            return AlertInfo(text: text, buttons: buttons)
        }
        return nil
    }

    /// Dismiss the current alert or all visible alerts.
    public func dismissAlert(buttonLabel: String? = nil, all: Bool = false) async throws -> AlertInfo? {
        let sid = try await ensureSession()
        var body: [String: Any] = [:]
        if let label = buttonLabel { body["name"] = label }
        if all { body["all"] = true }

        let json = try await jsonRequest(method: "POST", path: "/session/\(sid)/alert/dismiss", body: body.isEmpty ? nil : body)
        let text = json["alertText"] as? String
        let buttons = json["buttons"] as? [String]
        if let text, let buttons {
            return AlertInfo(text: text, buttons: buttons)
        }
        return nil
    }

    /// Accept or dismiss all visible alerts in batch. Returns count + details.
    public func handleAllAlerts(accept: Bool) async throws -> BatchAlertResult {
        let sid = try await ensureSession()
        let path = accept ? "/session/\(sid)/alert/accept" : "/session/\(sid)/alert/dismiss"
        let json = try await jsonRequest(method: "POST", path: path, body: ["all": true])

        guard let value = json["value"] as? [String: Any] else {
            return BatchAlertResult(count: 0, alerts: [])
        }
        let count = value["count"] as? Int ?? 0
        let alertDicts = value["alerts"] as? [[String: Any]] ?? []
        let alerts = alertDicts.map {
            BatchAlertResult.AlertDetail(
                text: $0["text"] as? String ?? "",
                buttons: $0["buttons"] as? [String] ?? [],
                source: $0["source"] as? String ?? ""
            )
        }
        return BatchAlertResult(count: count, alerts: alerts)
    }

    // MARK: - View Hierarchy

    public func getSource(format: String = "json") async throws -> String {
        // Health check first — getSource bypasses session management, so fail fast if WDA is dead
        guard await isHealthy() else {
            throw WDAError.wdaNotResponding
        }
        let (data, statusCode) = try await request(method: "GET", path: "/source?format=\(format)")
        guard statusCode < 400 else {
            throw WDAError.invalidResponse("Source request failed with status \(statusCode)")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Screenshot via WDA

    public func wdaScreenshot() async throws -> Data {
        let sid = try await ensureSession()
        let json = try await jsonRequest(method: "GET", path: "/session/\(sid)/screenshot")
        guard let b64 = json["value"] as? String,
              let data = Data(base64Encoded: b64) else {
            throw WDAError.invalidResponse("Invalid screenshot data")
        }
        return data
    }

    // MARK: - Device Orientation

    public func getOrientation() async throws -> String {
        let sid = try await ensureSession()
        let json = try await jsonRequest(method: "GET", path: "/session/\(sid)/orientation")
        return json["value"] as? String ?? "PORTRAIT"
    }

    public func setOrientation(_ orientation: String) async throws -> String {
        let sid = try await ensureSession()
        let json = try await jsonRequest(
            method: "POST",
            path: "/session/\(sid)/orientation",
            body: ["orientation": orientation]
        )
        return json["value"] as? String ?? orientation
    }

    // MARK: - Status

    public struct WDAStatus: Sendable {
        public let ready: Bool
        public let bundleId: String
        public let raw: String
    }

    public func status() async throws -> WDAStatus {
        let json = try await jsonRequest(method: "GET", path: "/status")
        let value = json["value"] as? [String: Any]
        let ready = value?["ready"] as? Bool ?? false
        let bundleId = (value?["build"] as? [String: Any])?["productBundleIdentifier"] as? String ?? "?"
        let raw = String(data: (try? JSONSerialization.data(withJSONObject: json, options: .prettyPrinted)) ?? Data(), encoding: .utf8) ?? ""
        return WDAStatus(ready: ready, bundleId: bundleId, raw: raw)
    }
}

// MARK: - Errors

public enum WDAError: Error, CustomStringConvertible {
    case invalidURL(String)
    case invalidResponse(String)
    case wdaError(Int, String)
    case noSession
    case elementNotFound(String, String)
    case wdaRestart(String)
    case wdaNotResponding
    case noBackendAvailable

    public var description: String {
        switch self {
        case .invalidURL(let url): return "Invalid URL: \(url)"
        case .invalidResponse(let msg): return "Invalid response: \(msg)"
        case .wdaError(let code, let msg): return "WDA error \(code): \(msg)"
        case .noSession: return "No WDA session"
        case .elementNotFound(let strategy, let value): return "Element not found: \(strategy)=\(value)"
        case .wdaRestart(let msg): return "WDA restart failed: \(msg)"
        case .wdaNotResponding: return "WDA not responding (timeout >10s). Try: wda_create_session or restart the simulator."
        case .noBackendAvailable: return "No WDA backend available. Neither SilbercueWDA nor Original WDA could be started. Install SilbercueWDA or start WebDriverAgent."
        }
    }
}

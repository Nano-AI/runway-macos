import Foundation
import Testing
@testable import AgentStatusCore

// MARK: - Offline Test Doubles

private final class MockHTTPClient: HTTPClient, @unchecked Sendable {
    struct Response: Sendable {
        let data: Data
        let statusCode: Int
        let headers: [String: String]
        let error: (any Error)?

        static func json(
            _ body: String,
            statusCode: Int = 200,
            headers: [String: String] = [:]
        ) -> Response {
            Response(data: Data(body.utf8), statusCode: statusCode, headers: headers, error: nil)
        }

        static func failure(_ error: any Error) -> Response {
            Response(data: Data(), statusCode: 0, headers: [:], error: error)
        }
    }

    private let lock = NSLock()
    private var responses: [Response]
    private var recordedRequests: [URLRequest] = []

    init(responses: [Response] = []) {
        self.responses = responses
    }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests.count
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let next: Response = {
            lock.lock()
            defer { lock.unlock() }
            recordedRequests.append(request)
            if responses.isEmpty {
                return Response.failure(URLError(.cannotConnectToHost))
            }
            if responses.count == 1 {
                return responses[0]
            }
            return responses.removeFirst()
        }()

        if let error = next.error {
            throw error
        }

        let url = request.url ?? URL(string: "https://api.anthropic.com/api/oauth/usage")!
        let http = HTTPURLResponse(
            url: url,
            statusCode: next.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: next.headers
        )!
        return (next.data, http)
    }
}

private final class MockKeychainReader: KeychainReading, @unchecked Sendable {
    enum Outcome: Sendable {
        case data(Data?)
        case error(any Error)
    }

    private let lock = NSLock()
    private var outcomes: [Outcome]
    private var recordedCalls: [(service: String, account: String?)] = []

    init(outcomes: [Outcome] = [.data(nil)]) {
        self.outcomes = outcomes
    }

    convenience init(json: String) {
        self.init(outcomes: [.data(Data(json.utf8))])
    }

    convenience init(error: any Error) {
        self.init(outcomes: [.error(error)])
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedCalls.count
    }

    var calls: [(service: String, account: String?)] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCalls
    }

    func readGenericPassword(service: String, account: String?) throws -> Data? {
        let outcome: Outcome = {
            lock.lock()
            defer { lock.unlock() }
            recordedCalls.append((service, account))
            if outcomes.isEmpty {
                return .data(nil)
            }
            if outcomes.count == 1 {
                return outcomes[0]
            }
            return outcomes.removeFirst()
        }()

        switch outcome {
        case .data(let data):
            return data
        case .error(let error):
            throw error
        }
    }
}

private final class MockProcessRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var output: ProcessOutput
    private var _invocations: [(executablePath: String, arguments: [String])] = []

    init(stdout: String, exitCode: Int32 = 0) {
        self.output = ProcessOutput(stdout: Data(stdout.utf8), exitCode: exitCode)
    }

    var callCount: Int {
        lock.withLock { _invocations.count }
    }

    var invocations: [(executablePath: String, arguments: [String])] {
        lock.withLock { _invocations }
    }

    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessOutput {
        lock.withLock {
            _invocations.append((executableURL.path, arguments))
            return output
        }
    }
}

private final class InMemoryFileSystem: FileSystemReading, @unchecked Sendable {
    struct Entry: Sendable {
        let data: Data
        let modifiedAt: Date
    }

    let homeDirectory: URL
    private let lock = NSLock()
    private var files: [String: Entry] = [:]
    private var recordedListFilesCalls: [(url: URL, ext: String?, modifiedSince: Date?, maxFiles: Int)] = []
    private var _readDataCallCount: Int = 0

    var readDataCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _readDataCallCount
    }

    init(homeDirectory: URL = URL(fileURLWithPath: "/Users/testuser", isDirectory: true)) {
        self.homeDirectory = homeDirectory
    }

    func addFile(relativePath: String, content: String, modifiedAt: Date = Date()) {
        let url = homeDirectory.appendingPathComponent(relativePath)
        lock.lock()
        files[url.standardizedFileURL.path] = Entry(data: Data(content.utf8), modifiedAt: modifiedAt)
        lock.unlock()
    }

    var firstListFilesMaxFiles: Int? {
        lock.lock()
        defer { lock.unlock() }
        return recordedListFilesCalls.first?.maxFiles
    }

    func readData(at url: URL) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        _readDataCallCount += 1
        guard let entry = files[url.standardizedFileURL.path] else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return entry.data
    }

    func fileExists(at url: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return files[url.standardizedFileURL.path] != nil
    }

    func modificationDate(at url: URL) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return files[url.standardizedFileURL.path]?.modifiedAt
    }

    func listFiles(
        under url: URL,
        matchingExtension ext: String?,
        modifiedSince: Date?,
        maxFiles: Int
    ) -> [URL] {
        lock.lock()
        recordedListFilesCalls.append((url, ext, modifiedSince, maxFiles))
        let prefix = url.standardizedFileURL.path.hasSuffix("/")
            ? url.standardizedFileURL.path
            : url.standardizedFileURL.path + "/"
        let targetExt = ext?.lowercased()

        var matched: [(URL, Date)] = []
        for (path, entry) in files {
            guard path.hasPrefix(prefix) else { continue }
            let fileURL = URL(fileURLWithPath: path)
            if let targetExt, fileURL.pathExtension.lowercased() != targetExt {
                continue
            }
            if let modifiedSince, entry.modifiedAt < modifiedSince {
                continue
            }
            matched.append((fileURL, entry.modifiedAt))
        }
        lock.unlock()

        matched.sort { $0.1 > $1.1 }
        if maxFiles > 0 && matched.count > maxFiles {
            return Array(matched.prefix(maxFiles).map(\.0))
        }
        return matched.map(\.0)
    }

    func listDirectories(
        under url: URL,
        modifiedSince: Date?,
        maxDirectories: Int
    ) -> [URL] {
        lock.lock()
        let prefix = url.standardizedFileURL.path.hasSuffix("/")
            ? url.standardizedFileURL.path
            : url.standardizedFileURL.path + "/"
        var dirDates: [String: Date] = [:]
        for (path, entry) in files {
            guard path.hasPrefix(prefix) else { continue }
            let remainder = path.dropFirst(prefix.count)
            let parts = remainder.split(separator: "/")
            guard parts.count >= 2 else { continue }
            let dirPath = prefix + String(parts[0])
            if let existing = dirDates[dirPath] {
                dirDates[dirPath] = max(existing, entry.modifiedAt)
            } else {
                dirDates[dirPath] = entry.modifiedAt
            }
        }
        lock.unlock()

        var matched: [(URL, Date)] = []
        for (dirPath, modDate) in dirDates {
            if let modifiedSince, modDate < modifiedSince {
                continue
            }
            matched.append((URL(fileURLWithPath: dirPath, isDirectory: true), modDate))
        }
        matched.sort { $0.1 > $1.1 }
        if maxDirectories > 0 && matched.count > maxDirectories {
            return Array(matched.prefix(maxDirectories).map(\.0))
        }
        return matched.map(\.0)
    }
}

// MARK: - Fixtures

private enum ClaudeTestFixtures {
    /// 2026-04-11T18:00:00Z (midday UTC — same calendar day across US/EU timezones)
    static let fixedNow = Date(timeIntervalSince1970: 1_775_930_400)

    static func credentialsJSON(
        accessToken: String = "sk-ant-oat01-test-token",
        expiresAt: Double = 1_775_966_400_000, // fixedNow + 10h in ms
        subscriptionType: String? = "max",
        rateLimitTier: String? = nil
    ) -> String {
        let subPart = subscriptionType.map { "\"subscriptionType\": \"\($0)\"," } ?? ""
        let tierPart = rateLimitTier.map { "\"rateLimitTier\": \"\($0)\"," } ?? ""
        return """
        {
          "claudeAiOauth": {
            "accessToken": "\(accessToken)",
            \(subPart)
            \(tierPart)
            "expiresAt": \(Int64(expiresAt))
          }
        }
        """
    }

    static let liveUsageJSON = """
    {
      "five_hour": {
        "utilization": 33.0,
        "resets_at": "2026-04-11T21:00:00.528743+00:00"
      },
      "seven_day": {
        "utilization": 13.0,
        "resets_at": "2026-04-17T00:59:59.951713+00:00"
      },
      "seven_day_opus": null,
      "seven_day_sonnet": {
        "utilization": 1.0,
        "resets_at": "2026-04-16T03:00:00.951719+00:00"
      },
      "extra_usage": {
        "is_enabled": true,
        "monthly_limit": 50.0,
        "used_credits": 12.5,
        "utilization": 25.0
      }
    }
    """
}

// MARK: - ClaudeProvider Tests

@Suite("ClaudeProvider")
struct ClaudeProviderTests {
    @Test("Zero-arg initializer compiles cleanly and reports claude ID")
    func zeroArgInitializer() {
        let provider = ClaudeProvider()
        #expect(provider.id == .claude)
    }

    @Test("Fetches live OAuth usage, sends required headers, maps windows/breakdowns/extraCredits, and attaches localStats")
    func liveUsageFetchAndMapping() async {
        let http = MockHTTPClient(responses: [.json(ClaudeTestFixtures.liveUsageJSON)])
        let keychain = MockKeychainReader(json: ClaudeTestFixtures.credentialsJSON())
        let fs = InMemoryFileSystem()
        fs.addFile(
            relativePath: ".claude/projects/demo/session-1.jsonl",
            content: """
            {"type":"assistant","sessionId":"s1","timestamp":"2026-04-11T17:30:00.000Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":250,"cache_read_input_tokens":500,"cache_creation_input_tokens":100}}}
            """,
            modifiedAt: ClaudeTestFixtures.fixedNow.addingTimeInterval(-1800)
        )

        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychain,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snapshot = await provider.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)

        // Verify request URL and headers
        #expect(http.requestCount == 1)
        let req = try! #require(http.requests.first)
        #expect(req.url?.absoluteString == "https://api.anthropic.com/api/oauth/usage")
        #expect(req.httpMethod == "GET")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ant-oat01-test-token")
        #expect(req.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(req.value(forHTTPHeaderField: "User-Agent") == "claude-code/2.1.0")

        // Verify Keychain query parameters
        #expect(keychain.calls.count == 1)
        #expect(keychain.calls.first?.service == "Claude Code-credentials")
        #expect(keychain.calls.first?.account == nil)

        // Verify snapshot fields
        #expect(snapshot.provider == .claude)
        #expect(snapshot.status == .healthy)
        #expect(snapshot.source == .liveAPI)
        #expect(snapshot.planName == "Max")
        #expect(snapshot.fetchedAt == ClaudeTestFixtures.fixedNow)

        let primary = try! #require(snapshot.primaryWindow)
        #expect(primary.id == "five_hour")
        #expect(primary.label == "5-Hour Session")
        #expect(primary.usedPercent == 33.0)
        #expect(primary.windowDurationSeconds == 18_000)
        #expect(primary.resetsAt != nil)
        #expect(primary.isLimitReached == false)

        let secondary = try! #require(snapshot.secondaryWindow)
        #expect(secondary.id == "seven_day")
        #expect(secondary.label == "7-Day Weekly")
        #expect(secondary.usedPercent == 13.0)
        #expect(secondary.windowDurationSeconds == 604_800)
        #expect(secondary.resetsAt != nil)

        // Only non-null model breakdowns included (seven_day_opus is null)
        #expect(snapshot.modelBreakdowns.count == 1)
        #expect(snapshot.modelBreakdowns.first?.id == "seven_day_sonnet")
        #expect(snapshot.modelBreakdowns.first?.usedPercent == 1.0)
        #expect(snapshot.modelBreakdowns.first?.resetsAt != nil)

        // Extra credits mapped
        let extra = try! #require(snapshot.extraCredits)
        #expect(extra.isEnabled == true)
        #expect(extra.limitAmount == 50.0)
        #expect(extra.usedAmount == 12.5)
        #expect(extra.utilizationPercent == 25.0)
        #expect(extra.balanceAmount == 37.5)

        // Local stats attached to live snapshot
        let local = try! #require(snapshot.localStats)
        #expect(local.sessionsToday == 1)
        #expect(local.totalTokensToday == 1850)
    }

    @Test("Maps non-null seven_day_opus and classifies warning/critical thresholds")
    func opusBreakdownAndCriticalStatus() async {
        let body = """
        {
          "five_hour": { "utilization": 94.5, "resets_at": "2026-04-11T20:00:00Z" },
          "seven_day": { "utilization": 76.0, "resets_at": "2026-04-17T00:00:00Z" },
          "seven_day_opus": { "utilization": 82.0, "resets_at": "2026-04-17T00:00:00Z" },
          "seven_day_sonnet": { "utilization": 45.0, "resets_at": "2026-04-16T00:00:00Z" },
          "extra_usage": { "is_enabled": false, "monthly_limit": null, "used_credits": null, "utilization": null }
        }
        """
        let http = MockHTTPClient(responses: [.json(body)])
        let keychain = MockKeychainReader(json: ClaudeTestFixtures.credentialsJSON(subscriptionType: "pro"))
        let fs = InMemoryFileSystem()

        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychain,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snapshot = await provider.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)
        #expect(snapshot.status == .critical)
        #expect(snapshot.planName == "Pro")
        #expect(snapshot.modelBreakdowns.count == 2)
        #expect(snapshot.modelBreakdowns.map(\.id).contains("seven_day_opus"))
        #expect(snapshot.modelBreakdowns.map(\.id).contains("seven_day_sonnet"))
        #expect(snapshot.extraCredits?.isEnabled == false)
    }

    @Test("Falls back from Keychain denial to ~/.claude/.credentials.json without re-prompting Keychain")
    func keychainDenialFallsBackToCredentialsFileWithoutLooping() async {
        let http = MockHTTPClient(responses: [.json(ClaudeTestFixtures.liveUsageJSON)])
        let keychain = MockKeychainReader(error: KeychainError.accessDenied(-128))
        let fs = InMemoryFileSystem()
        fs.addFile(
            relativePath: ".claude/.credentials.json",
            content: ClaudeTestFixtures.credentialsJSON(
                accessToken: "sk-ant-file-fallback-token",
                expiresAt: ClaudeTestFixtures.fixedNow.addingTimeInterval(1800).timeIntervalSince1970, // seconds
                subscriptionType: "team"
            )
        )

        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychain,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap1 = await provider.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)
        #expect(snap1.source == .liveAPI)
        #expect(snap1.planName == "Team")
        #expect(http.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ant-file-fallback-token")
        #expect(keychain.callCount == 1)

        // Advance past expiresAt so token cache expires; Keychain must NOT be queried again after denial
        let later = ClaudeTestFixtures.fixedNow.addingTimeInterval(3600)
        let snap2 = await provider.fetchSnapshot(now: later)
        #expect(snap2.source == .liveAPI)
        #expect(keychain.callCount == 1)
    }

    @Test("Parses expiresAt in both milliseconds (> 1e12) and seconds (<= 1e12) for token caching")
    func expiresAtMillisecondsAndSeconds() async {
        let now = ClaudeTestFixtures.fixedNow
        let expMs = now.addingTimeInterval(600).timeIntervalSince1970 * 1000.0
        let expSec = now.addingTimeInterval(600).timeIntervalSince1970

        #expect(abs(ClaudeProvider.parseExpiresAt(expMs).timeIntervalSince1970 - expSec) < 0.001)
        #expect(abs(ClaudeProvider.parseExpiresAt(expSec).timeIntervalSince1970 - expSec) < 0.001)

        // Verify in-memory caching honors millisecond expiresAt
        let keychainMs = MockKeychainReader(outcomes: [
            .data(Data(ClaudeTestFixtures.credentialsJSON(accessToken: "tok-1", expiresAt: expMs).utf8)),
            .data(Data(ClaudeTestFixtures.credentialsJSON(accessToken: "tok-2", expiresAt: expMs + 3_600_000).utf8))
        ])
        let http = MockHTTPClient(responses: [.json(ClaudeTestFixtures.liveUsageJSON)])
        let fs = InMemoryFileSystem()
        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychainMs,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        _ = await provider.fetchSnapshot(now: now)
        #expect(keychainMs.callCount == 1)
        #expect(http.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer tok-1")

        // Before expiry: uses cached token, no second Keychain call
        _ = await provider.fetchSnapshot(now: now.addingTimeInterval(300))
        #expect(keychainMs.callCount == 1)
        #expect(http.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer tok-1")

        // After expiry: re-reads Keychain and picks up new token
        _ = await provider.fetchSnapshot(now: now.addingTimeInterval(601))
        #expect(keychainMs.callCount == 2)
        #expect(http.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer tok-2")
    }

    @Test("Handles HTTP 401 and 403 as unauthenticated while preserving localStats and invalidating token cache")
    func handles401And403WithLocalStats() async {
        let http = MockHTTPClient(responses: [
            .json("{\"error\":\"unauthorized\"}", statusCode: 401),
            .json("{\"error\":\"forbidden\"}", statusCode: 403)
        ])
        let keychain = MockKeychainReader(json: ClaudeTestFixtures.credentialsJSON())
        let fs = InMemoryFileSystem()
        fs.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            {
              "totalSessions": 12,
              "totalMessages": 240,
              "lastUpdated": "2026-04-11T17:00:00Z",
              "dailyActivity": [
                { "date": "2026-04-11", "sessionCount": 2, "messageCount": 35, "totalTokens": 45000 }
              ],
              "modelUsage": {
                "claude-sonnet-4-5-20250929": {
                  "inputTokens": 30000,
                  "outputTokens": 10000,
                  "cacheReadInputTokens": 4000,
                  "cacheCreationInputTokens": 1000,
                  "totalRequests": 20
                }
              }
            }
            """,
            modifiedAt: ClaudeTestFixtures.fixedNow
        )

        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychain,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap401 = await provider.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)
        #expect(snap401.status == .unauthenticated(hint: ProviderID.claude.signInHint))
        #expect(snap401.source == .localLogs)
        #expect(snap401.localStats != nil)
        #expect(snap401.localStats?.sessionsToday == 2)
        #expect(keychain.callCount == 1)

        // Token cache must have been invalidated on 401 so 403 call re-checks Keychain
        let snap403 = await provider.fetchSnapshot(now: ClaudeTestFixtures.fixedNow.addingTimeInterval(10))
        #expect(snap403.status == .unauthenticated(hint: ProviderID.claude.signInHint))
        #expect(snap403.localStats != nil)
        #expect(keychain.callCount == 2)
    }

    @Test("Handles HTTP 429 by marking stale with Retry-After, retaining prior live snapshot, and honoring backoff window")
    func handles429WithRetryAfter() async {
        let http = MockHTTPClient(responses: [
            .json(ClaudeTestFixtures.liveUsageJSON, statusCode: 200),
            .json("{\"error\":\"rate_limited\"}", statusCode: 429, headers: ["Retry-After": "120"]),
            .json(ClaudeTestFixtures.liveUsageJSON, statusCode: 200)
        ])
        let keychain = MockKeychainReader(json: ClaudeTestFixtures.credentialsJSON())
        let fs = InMemoryFileSystem()

        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychain,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let t1 = ClaudeTestFixtures.fixedNow
        let liveSnap = await provider.fetchSnapshot(now: t1)
        #expect(liveSnap.status == .healthy)
        #expect(liveSnap.primaryWindow?.usedPercent == 33.0)

        // Second call gets 429 with Retry-After: 120
        let t2 = t1.addingTimeInterval(60)
        let staleSnap = await provider.fetchSnapshot(now: t2)
        guard case .stale(let reason) = staleSnap.status else {
            Issue.record("Expected stale status on 429, got \(staleSnap.status)")
            return
        }
        #expect(reason.contains("Retry-After") || reason.contains("120"))
        #expect(staleSnap.source == .cached)
        #expect(staleSnap.primaryWindow?.usedPercent == 33.0)
        #expect(staleSnap.fetchedAt == t1)
        #expect(http.requestCount == 2)

        // Third call within Retry-After window (t2 + 30s) should NOT hit HTTP again
        let t3 = t2.addingTimeInterval(30)
        let throttledSnap = await provider.fetchSnapshot(now: t3)
        #expect(throttledSnap.status.isStale)
        #expect(throttledSnap.primaryWindow?.usedPercent == 33.0)
        #expect(http.requestCount == 2)

        // Fourth call after Retry-After expires (t2 + 125s) resumes live polling
        let t4 = t2.addingTimeInterval(125)
        let recoveredSnap = await provider.fetchSnapshot(now: t4)
        #expect(recoveredSnap.status == .healthy)
        #expect(recoveredSnap.source == .liveAPI)
        #expect(http.requestCount == 3)
    }

    @Test("Network and decode errors fall back to localLogs when local stats exist, else unavailable")
    func networkAndDecodeFallbackBehavior() async {
        let keychain = MockKeychainReader(json: ClaudeTestFixtures.credentialsJSON())

        // 1. Network error WITH local stats -> .localLogs
        let fsWithStats = InMemoryFileSystem()
        fsWithStats.addFile(
            relativePath: ".claude/projects/app/s1.jsonl",
            content: """
            {"type":"assistant","timestamp":"2026-04-11T17:00:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":500,"output_tokens":200,"cache_read_input_tokens":300,"cache_creation_input_tokens":0}}}
            """,
            modifiedAt: ClaudeTestFixtures.fixedNow
        )
        let providerWithStats = ClaudeProvider(
            httpClient: MockHTTPClient(responses: [.failure(URLError(.notConnectedToInternet))]),
            keychain: keychain,
            fileSystem: fsWithStats,
            homeDirectory: fsWithStats.homeDirectory
        )
        let fallbackSnap = await providerWithStats.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)
        #expect(fallbackSnap.source == .localLogs)
        #expect(fallbackSnap.status == .healthy)
        #expect(fallbackSnap.localStats?.totalTokensLast7Days == 1000)
        #expect(fallbackSnap.statusMessage != nil)

        // 2. Malformed JSON WITHOUT local stats -> .unavailable
        let fsEmpty = InMemoryFileSystem()
        let providerNoStats = ClaudeProvider(
            httpClient: MockHTTPClient(responses: [.json("not valid json {{{")]),
            keychain: MockKeychainReader(json: ClaudeTestFixtures.credentialsJSON()),
            fileSystem: fsEmpty,
            homeDirectory: fsEmpty.homeDirectory
        )
        let unavailableSnap = await providerNoStats.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)
        #expect(unavailableSnap.source == .none)
        #expect(unavailableSnap.status.isUnavailable)
        #expect(unavailableSnap.localStats == nil)
    }

    @Test("Unauthenticated without credentials still attaches localStats when available")
    func unauthenticatedFallbackWithLocalStats() async {
        let http = MockHTTPClient(responses: [])
        let keychain = MockKeychainReader(outcomes: [.data(nil)])
        let fs = InMemoryFileSystem()
        fs.addFile(
            relativePath: ".claude/projects/repo/sessionA.jsonl",
            content: """
            {"type":"assistant","sessionId":"sess-A","timestamp":"2026-04-11T16:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":2000,"output_tokens":500,"cache_read_input_tokens":1000,"cache_creation_input_tokens":500}}}
            """,
            modifiedAt: ClaudeTestFixtures.fixedNow
        )

        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychain,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snapshot = await provider.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)
        #expect(http.requestCount == 0)
        #expect(snapshot.status == .unauthenticated(hint: ProviderID.claude.signInHint))
        #expect(snapshot.source == .localLogs)
        #expect(snapshot.localStats?.sessionsToday == 1)
        #expect(snapshot.localStats?.totalTokensToday == 4000)
    }

    @Test("Parses ~/.claude/stats-cache.json with dictionary dailyActivity and snake_case modelUsage")
    func parsesStatsCacheDictionaryFormat() async {
        let fs = InMemoryFileSystem()
        fs.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            {
              "totalSessions": 20,
              "totalMessages": 400,
              "lastUpdated": "2026-04-11T17:45:00Z",
              "dailyActivity": {
                "2026-04-11": { "sessions": 3, "messageCount": 50, "totalTokens": 120000 },
                "2026-04-09": { "sessionCount": 4, "messageCount": 70, "totalTokens": 200000 },
                "2026-03-01": { "sessionCount": 9, "messageCount": 100, "totalTokens": 999999 }
              },
              "modelUsage": {
                "claude-opus-4-6": {
                  "input_tokens": 100000,
                  "output_tokens": 25000,
                  "cache_read_input_tokens": 40000,
                  "cache_creation_input_tokens": 10000,
                  "total_requests": 42
                },
                "claude-sonnet-4-5-20250929": {
                  "inputTokens": 50000,
                  "outputTokens": 15000,
                  "cacheReadInputTokens": 20000,
                  "cacheCreationInputTokens": 5000,
                  "totalRequests": 30
                }
              }
            }
            """,
            modifiedAt: ClaudeTestFixtures.fixedNow
        )

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snapshot = await provider.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)
        let stats = try! #require(snapshot.localStats)
        #expect(stats.sessionsToday == 3)
        // Only 2026-04-11 (3) + 2026-04-09 (4) are within last 7 days; 2026-03-01 is excluded
        #expect(stats.sessionsLast7Days == 7)
        #expect(stats.totalTokensToday == 120_000)
        #expect(stats.inputTokensLast7Days == 150_000)
        #expect(stats.outputTokensLast7Days == 40_000)
        #expect(stats.cachedTokensLast7Days == 60_000)
        #expect(stats.cacheWriteTokensLast7Days == 15_000)
        #expect(stats.totalTokensLast7Days == 265_000)
        #expect(stats.totalInputTokensAllTime == 150_000)
        #expect(stats.totalOutputTokensAllTime == 40_000)
        #expect(stats.totalCacheReadTokensAllTime == 60_000)
        #expect(stats.totalCacheWriteTokensAllTime == 15_000)
        #expect(stats.totalSessionsAllTime == 20)
        #expect(stats.perModel.count == 2)
        // Sorted by total tokens descending (opus 175k > sonnet 90k)
        #expect(stats.perModel.first?.id == "claude-opus-4-6")
        #expect(stats.perModel.first?.requestCount == 42)
        #expect(stats.lastActivityAt != nil)
    }

    @Test("Scans bounded ~/.claude/projects/**/*.jsonl up to 180d (max 200 files) keeping 7d totals exact while populating 180d history")
    func parsesProjectsJSONLBounded() async {
        let now = ClaudeTestFixtures.fixedNow
        let fs = InMemoryFileSystem()

        // Today session with user line, malformed line, and 2 assistant lines across 2 models
        fs.addFile(
            relativePath: ".claude/projects/proj-a/session-today.jsonl",
            content: """
            {"type":"user","sessionId":"s-today","cwd":"/Users/testuser/Documents/proj-a","timestamp":"2026-04-11T15:00:00Z","message":{"content":"hi"}}
            not-json-at-all
            {"type":"assistant","sessionId":"s-today","timestamp":"2026-04-11T15:01:00.250Z","message":{"id":"msg_1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":300,"cache_read_input_tokens":2000,"cache_creation_input_tokens":200}}}
            {"type":"assistant","sessionId":"s-today","timestamp":"2026-04-11T16:30:00Z","message":{"id":"msg_2","model":"claude-opus-4-6","usage":{"input_tokens":4000,"output_tokens":1000,"cache_read_input_tokens":500,"cache_creation_input_tokens":500}}}
            """,
            modifiedAt: now.addingTimeInterval(-5400)
        )

        // 3 days ago session (inside 7d, not today)
        fs.addFile(
            relativePath: ".claude/projects/proj-b/session-3d.jsonl",
            content: """
            {"type":"assistant","sessionId":"s-3d","cwd":"/Users/testuser/Documents/proj-b","timestamp":"2026-04-08T12:00:00Z","message":{"id":"msg_3","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":2000,"output_tokens":500,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0}}}
            """,
            modifiedAt: now.addingTimeInterval(-3 * 86_400)
        )

        // 120 days ago session (inside 180d history, outside 7d totals)
        fs.addFile(
            relativePath: ".claude/projects/proj-120d/session-120d.jsonl",
            content: """
            {"type":"assistant","sessionId":"s-120d","cwd":"/Users/testuser/Documents/proj-120d","timestamp":"2025-12-12T12:00:00Z","message":{"id":"msg_120d","model":"claude-haiku-4-5-20251001","usage":{"input_tokens":3000,"output_tokens":1000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}
            """,
            modifiedAt: now.addingTimeInterval(-120 * 86_400)
        )

        // 200 days ago session (outside 180d — excluded by modifiedSince)
        fs.addFile(
            relativePath: ".claude/projects/proj-old/session-old.jsonl",
            content: """
            {"type":"assistant","sessionId":"s-old","timestamp":"2025-09-20T12:00:00Z","message":{"id":"msg_old","model":"claude-opus-4-6","usage":{"input_tokens":999999,"output_tokens":999999}}}
            """,
            modifiedAt: now.addingTimeInterval(-200 * 86_400)
        )

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snapshot = await provider.fetchSnapshot(now: now)
        let stats = try! #require(snapshot.localStats)

        #expect(fs.firstListFilesMaxFiles == 200)
        #expect(stats.sessionsToday == 1)
        #expect(stats.sessionsLast7Days == 2)

        // Today tokens: msg_1 (3500) + msg_2 (6000) = 9500
        #expect(stats.totalTokensToday == 9500)
        // 7d tokens strictly exclude 120d and 200d sessions: 9500 + msg_3 (3500) = 13000
        #expect(stats.totalTokensLast7Days == 13_000)
        #expect(stats.inputTokensLast7Days == 7000)
        #expect(stats.outputTokensLast7Days == 1800)
        #expect(stats.cachedTokensLast7Days == 3500)
        #expect(stats.cacheWriteTokensLast7Days == 700)

        // 180d all-time scanned totals include 120d session (excludes 200d)
        #expect(stats.totalSessionsAllTime == 3)
        #expect(stats.totalInputTokensAllTime == 10_000)
        #expect(stats.totalOutputTokensAllTime == 2800)
        #expect(stats.totalCacheReadTokensAllTime == 3500)
        #expect(stats.totalCacheWriteTokensAllTime == 700)

        // Longest session from session-today.jsonl: 15:00:00Z -> 16:30:00Z = 5400s
        #expect(stats.longestSessionSeconds == 5400)

        // Per-model breakdown covers full 180d scanned history (excludes 200d):
        // sonnet = 7000 (2 reqs), opus = 6000 (1 req), haiku = 4000 (1 req)
        #expect(stats.perModel.count == 3)
        #expect(stats.perModel[0].id == "claude-sonnet-4-5-20250929")
        #expect(stats.perModel[0].totalTokens == 7000)
        #expect(stats.perModel[0].requestCount == 2)
        #expect(stats.perModel[1].id == "claude-opus-4-6")
        #expect(stats.perModel[1].totalTokens == 6000)
        #expect(stats.perModel[1].requestCount == 1)
        #expect(stats.perModel[2].id == "claude-haiku-4-5-20251001")
        #expect(stats.perModel[2].totalTokens == 4000)
        #expect(stats.perModel[2].requestCount == 1)

        // Daily activity includes 3 active days within 180d (2025-12-12, 2026-04-08, 2026-04-11)
        #expect(stats.dailyActivity.map(\.id) == ["2025-12-12", "2026-04-08", "2026-04-11"])
        #expect(stats.dailyActivity.first?.tokens == 4000)
        #expect(stats.dailyActivity.last?.tokens == 9500)
        #expect(stats.dailyActivity.last?.requests == 2)
    }

    @Test("Keychain nil or expired token falls back to fresher ~/.claude/.credentials.json")
    func keychainNilAndExpiredFallbackToFile() async {
        let now = ClaudeTestFixtures.fixedNow
        let expiredMs = now.addingTimeInterval(-600).timeIntervalSince1970 * 1000.0
        let freshSec = now.addingTimeInterval(3600).timeIntervalSince1970

        let fs = InMemoryFileSystem()
        fs.addFile(
            relativePath: ".claude/.credentials.json",
            content: ClaudeTestFixtures.credentialsJSON(
                accessToken: "sk-ant-fresh-file-token",
                expiresAt: freshSec,
                subscriptionType: "enterprise"
            )
        )

        // Case 1: Keychain returns nil
        let httpNil = MockHTTPClient(responses: [.json(ClaudeTestFixtures.liveUsageJSON)])
        let providerNil = ClaudeProvider(
            httpClient: httpNil,
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )
        let snap1 = await providerNil.fetchSnapshot(now: now)
        #expect(snap1.source == .liveAPI)
        #expect(snap1.planName == "Enterprise")
        #expect(httpNil.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ant-fresh-file-token")

        // Case 2: Keychain returns expired token; file has fresher unexpired token
        let httpExp = MockHTTPClient(responses: [.json(ClaudeTestFixtures.liveUsageJSON)])
        let providerExp = ClaudeProvider(
            httpClient: httpExp,
            keychain: MockKeychainReader(json: ClaudeTestFixtures.credentialsJSON(
                accessToken: "sk-ant-expired-keychain-token",
                expiresAt: expiredMs,
                subscriptionType: "pro"
            )),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )
        let snap2 = await providerExp.fetchSnapshot(now: now)
        #expect(snap2.source == .liveAPI)
        #expect(snap2.planName == "Enterprise")
        #expect(httpExp.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer sk-ant-fresh-file-token")
    }

    @Test("HTTP 429 without Retry-After or prior snapshot returns stale with localStats attached")
    func handles429WithoutRetryAfterOrPriorSnapshot() async {
        let http = MockHTTPClient(responses: [
            .json("{\"error\":\"rate_limited\"}", statusCode: 429)
        ])
        let keychain = MockKeychainReader(json: ClaudeTestFixtures.credentialsJSON())
        let fs = InMemoryFileSystem()
        fs.addFile(
            relativePath: ".claude/projects/demo/s1.jsonl",
            content: """
            {"type":"assistant","timestamp":"2026-04-11T17:15:00Z","message":{"model":"claude-haiku-4-5-20251001","usage":{"input_tokens":400,"output_tokens":100}}}
            """,
            modifiedAt: ClaudeTestFixtures.fixedNow
        )

        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychain,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap = await provider.fetchSnapshot(now: ClaudeTestFixtures.fixedNow)
        guard case .stale(let reason) = snap.status else {
            Issue.record("Expected stale status on 429, got \(snap.status)")
            return
        }
        #expect(reason.contains("429"))
        #expect(snap.source == .localLogs)
        #expect(snap.localStats?.totalTokensToday == 500)
    }

    @Test("Deduplicates JSONL streaming chunks with identical message.id and merges with stats-cache.json")
    func deduplicatesJSONLAndMergesWithStatsCache() async {
        let now = ClaudeTestFixtures.fixedNow
        let fs = InMemoryFileSystem()

        fs.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            {
              "totalSessions": 10,
              "dailyActivity": [
                { "date": "2026-04-11", "sessionCount": 4, "messageCount": 60 },
                { "date": "2026-04-10", "sessionCount": 3, "messageCount": 40 }
              ],
              "dailyModelTokens": [
                { "date": "2026-04-11", "tokensByModel": { "claude-sonnet-4-5-20250929": 25000 } }
              ]
            }
            """,
            modifiedAt: now
        )

        // Two streaming chunks for the same message.id "msg_stream": only final (larger) usage should count
        fs.addFile(
            relativePath: ".claude/projects/demo/stream.jsonl",
            content: """
            {"type":"assistant","sessionId":"s1","timestamp":"2026-04-11T17:00:00Z","message":{"id":"msg_stream","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":10,"cache_read_input_tokens":500,"cache_creation_input_tokens":0}}}
            {"type":"assistant","sessionId":"s1","timestamp":"2026-04-11T17:00:02Z","message":{"id":"msg_stream","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":400,"cache_read_input_tokens":500,"cache_creation_input_tokens":0}}}
            """,
            modifiedAt: now
        )

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap = await provider.fetchSnapshot(now: now)
        let stats = try! #require(snap.localStats)

        // Sessions merged via max(jsonl, cache): today = max(1, 4) = 4; 7d = max(1, 7) = 7
        #expect(stats.sessionsToday == 4)
        #expect(stats.sessionsLast7Days == 7)
        // Today tokens merged via max(1900, 25000) = 25000
        #expect(stats.totalTokensToday == 25_000)
        // JSONL 7d exact tokens (deduplicated msg_stream = 1000 + 400 + 500 = 1900, 1 request)
        #expect(stats.totalTokensLast7Days == 1900)
        #expect(stats.perModel.count == 1)
        #expect(stats.perModel.first?.requestCount == 1)
        #expect(stats.perModel.first?.outputTokens == 400)
    }

    @Test("Merges multi-month stats-cache.json dailyActivity & dailyModelTokens with JSONL daily buckets without double counting")
    func mergesDailyActivityFromStatsCacheAndJSONL() async {
        let now = ClaudeTestFixtures.fixedNow
        let fs = InMemoryFileSystem()

        // stats-cache covers older history (Feb, Mar) + overlaps on Apr 11
        fs.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            {
              "totalSessions": 30,
              "dailyActivity": [
                { "date": "2026-02-14", "sessionCount": 2, "messageCount": 18, "totalTokens": 40000 },
                { "date": "2026-03-20", "sessionCount": 3, "messageCount": 25 },
                { "date": "2026-04-11", "sessionCount": 2, "messageCount": 12, "totalTokens": 5000 }
              ],
              "dailyModelTokens": [
                { "date": "2026-03-20", "tokensByModel": { "claude-sonnet-4-5-20250929": 60000, "claude-opus-4-6": 15000 } }
              ]
            }
            """,
            modifiedAt: now
        )

        // JSONL has higher tokens on Apr 11 (12,000 > 5,000) and a JSONL-only day on Apr 10
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-agentstatus/s-apr11.jsonl",
            content: """
            {"type":"assistant","sessionId":"s-apr11","cwd":"/Users/testuser/Documents/agentstatus","timestamp":"2026-04-11T16:00:00Z","message":{"id":"m1","model":"claude-opus-4-6","usage":{"input_tokens":8000,"output_tokens":2000,"cache_read_input_tokens":2000}}}
            """,
            modifiedAt: now.addingTimeInterval(-3600)
        )
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-agentstatus/s-apr10.jsonl",
            content: """
            {"type":"assistant","sessionId":"s-apr10","cwd":"/Users/testuser/Documents/agentstatus","timestamp":"2026-04-10T16:00:00Z","message":{"id":"m2","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":3000,"output_tokens":1000}}}
            """,
            modifiedAt: now.addingTimeInterval(-86_400)
        )

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap = await provider.fetchSnapshot(now: now)
        let stats = try! #require(snap.localStats)

        // All 4 distinct days sorted chronologically
        #expect(stats.dailyActivity.map(\.id) == ["2026-02-14", "2026-03-20", "2026-04-10", "2026-04-11"])
        #expect(stats.dailyActivity.allSatisfy { $0.provider == .claude })

        // Feb 14 from stats-cache
        #expect(stats.dailyActivity[0].sessions == 2)
        #expect(stats.dailyActivity[0].tokens == 40_000)
        #expect(stats.dailyActivity[0].requests == 18)

        // Mar 20 tokens populated from dailyModelTokens (60k + 15k = 75k)
        #expect(stats.dailyActivity[1].sessions == 3)
        #expect(stats.dailyActivity[1].tokens == 75_000)

        // Apr 10 from JSONL only
        #expect(stats.dailyActivity[2].sessions == 1)
        #expect(stats.dailyActivity[2].tokens == 4_000)
        #expect(stats.dailyActivity[2].requests == 1)

        // Apr 11 merged via max without double counting: sessions max(1, 2)=2, tokens max(12000, 5000)=12000, requests max(1, 12)=12
        #expect(stats.dailyActivity[3].sessions == 2)
        #expect(stats.dailyActivity[3].tokens == 12_000)
        #expect(stats.dailyActivity[3].requests == 12)
    }

    @Test("Extracts, decodes, ranks, and caps topProjects from JSONL cwd and encoded project folders")
    func extractsAndRanksTopProjects() async {
        let now = ClaudeTestFixtures.fixedNow
        let fs = InMemoryFileSystem()

        // Project 1: explicit cwd on user line, 2 sessions, 15,000 total tokens
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-agentstatus/s1.jsonl",
            content: """
            {"type":"user","sessionId":"a1","cwd":"/Users/testuser/Documents/agentstatus/","timestamp":"2026-04-11T14:00:00Z"}
            {"type":"assistant","sessionId":"a1","timestamp":"2026-04-11T14:05:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":7000,"output_tokens":3000}}}
            """,
            modifiedAt: now.addingTimeInterval(-7200)
        )
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-agentstatus/s2.jsonl",
            content: """
            {"type":"assistant","sessionId":"a2","cwd":"/Users/testuser/Documents/agentstatus","timestamp":"2026-04-11T17:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":4000,"output_tokens":1000}}}
            """,
            modifiedAt: now.addingTimeInterval(-3600)
        )

        // Project 2: NO cwd field — decoded from encoded parent directory `-Users-testuser-Documents-my-app`, 1 session, 20,000 tokens
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-my-app/s1.jsonl",
            content: """
            {"type":"assistant","sessionId":"m1","timestamp":"2026-04-10T12:00:00Z","message":{"model":"claude-opus-4-6","usage":{"input_tokens":15000,"output_tokens":5000}}}
            """,
            modifiedAt: now.addingTimeInterval(-86_400)
        )

        // Add 10 more projects with smaller token counts (including a token tie broken by session count) to verify top-10 cap
        // Tie pair at 5000 tokens: tie-two-sessions (2 sessions) must beat tie-one-session (1 session)
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-tie-one/s1.jsonl",
            content: """
            {"type":"assistant","sessionId":"t1","cwd":"/Users/testuser/Documents/tie-one","timestamp":"2026-04-09T12:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":5000,"output_tokens":0}}}
            """,
            modifiedAt: now.addingTimeInterval(-2 * 86_400)
        )
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-tie-two/s1.jsonl",
            content: """
            {"type":"assistant","sessionId":"t2a","cwd":"/Users/testuser/Documents/tie-two","timestamp":"2026-04-09T12:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":2500,"output_tokens":0}}}
            {"type":"assistant","sessionId":"t2b","cwd":"/Users/testuser/Documents/tie-two","timestamp":"2026-04-09T13:00:00Z","message":{"model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":2500,"output_tokens":0}}}
            """,
            modifiedAt: now.addingTimeInterval(-2 * 86_400)
        )

        for idx in 1...8 {
            let tokens = idx * 100
            fs.addFile(
                relativePath: ".claude/projects/-Users-testuser-Documents-extra-\(idx)/s.jsonl",
                content: """
                {"type":"assistant","sessionId":"e\(idx)","cwd":"/Users/testuser/Documents/extra-\(idx)","timestamp":"2026-04-07T12:00:00Z","message":{"model":"claude-haiku-4-5-20251001","usage":{"input_tokens":\(tokens),"output_tokens":0}}}
                """,
                modifiedAt: now.addingTimeInterval(-4 * 86_400)
            )
        }

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap = await provider.fetchSnapshot(now: now)
        let stats = try! #require(snap.localStats)

        // Capped to top 10 out of 12 total projects
        #expect(stats.topProjects.count == 10)
        #expect(stats.topProjects.allSatisfy { $0.provider == .claude })

        // Ranked primarily by sessions desc, then non-cached coding tokens desc:
        // Rank 1: agentstatus (2 sessions, 15,000 coding tokens, normalized trailing slash)
        #expect(stats.topProjects[0].name == "agentstatus")
        #expect(stats.topProjects[0].path == "/Users/testuser/Documents/agentstatus")
        #expect(stats.topProjects[0].sessions == 2)
        #expect(stats.topProjects[0].tokens == 15_000)

        // Rank 2: tie-two (2 sessions, 5,000 coding tokens)
        #expect(stats.topProjects[1].name == "tie-two")
        #expect(stats.topProjects[1].sessions == 2)
        #expect(stats.topProjects[1].tokens == 5_000)

        // Rank 3: my-app (1 session, 20,000 tokens, decoded from encoded folder name) beats tie-one (1 session, 5,000)
        #expect(stats.topProjects[2].name == "my-app")
        #expect(stats.topProjects[2].path == "/Users/testuser/Documents/my-app")
        #expect(stats.topProjects[2].sessions == 1)
        #expect(stats.topProjects[2].tokens == 20_000)

        // Rank 4: tie-one (1 session, 5,000 tokens)
        #expect(stats.topProjects[3].name == "tie-one")
        #expect(stats.topProjects[3].sessions == 1)
    }

    @Test("Extracts cacheWrite, lifetime all-time counters, longestSessionSeconds (ms & span), and hourlyActivity from stats-cache + JSONL")
    func extractsAllTimeCountersLongestSessionAndHourlyActivity() async {
        let now = ClaudeTestFixtures.fixedNow
        let fs = InMemoryFileSystem()

        // stats-cache with lifetime modelUsage, totalSessions, longestSession (duration in ms > 10_000_000), and hourCounts
        fs.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            {
              "totalSessions": 215,
              "totalMessages": 4800,
              "longestSession": {
                "sessionId": "marathon-1",
                "duration": 650820000,
                "messageCount": 420
              },
              "hourCounts": {
                "9": 15,
                "14": 64,
                "23": 8
              },
              "modelUsage": {
                "claude-opus-4-6": {
                  "inputTokens": 5000000,
                  "outputTokens": 1200000,
                  "cacheReadInputTokens": 40000000,
                  "cacheCreationInputTokens": 8000000,
                  "totalRequests": 900
                },
                "claude-sonnet-4-5-20250929": {
                  "inputTokens": 2000000,
                  "outputTokens": 800000,
                  "cacheReadInputTokens": 15000000,
                  "cacheCreationInputTokens": 3000000,
                  "totalRequests": 600
                }
              }
            }
            """,
            modifiedAt: now
        )

        // JSONL with a 2h span (7200s) and assistant entries at known local calendar hours <= now
        let calendar = Calendar.current
        let tMinus2h = now.addingTimeInterval(-7_200)
        let tMinus1h = now.addingTimeInterval(-3_600)
        let hMinus2 = calendar.component(.hour, from: tMinus2h)
        let hMinus1 = calendar.component(.hour, from: tMinus1h)
        let hNow = calendar.component(.hour, from: now)
        let fmt = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-runway/s1.jsonl",
            content: """
            {"type":"user","sessionId":"s1","cwd":"/Users/testuser/Documents/runway","timestamp":"\(fmt.format(tMinus2h))"}
            {"type":"assistant","sessionId":"s1","timestamp":"\(fmt.format(tMinus2h))","message":{"id":"a1","model":"claude-opus-4-6","usage":{"input_tokens":1000,"output_tokens":400,"cache_read_input_tokens":5000,"cache_creation_input_tokens":1500}}}
            {"type":"assistant","sessionId":"s1","timestamp":"\(fmt.format(tMinus1h))","message":{"id":"a2","model":"claude-opus-4-6","usage":{"input_tokens":2000,"output_tokens":600,"cache_read_input_tokens":7000,"cache_creation_input_tokens":2500}}}
            {"type":"assistant","sessionId":"s1","timestamp":"\(fmt.format(now))","message":{"id":"a3","model":"claude-opus-4-6","usage":{"input_tokens":500,"output_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":500}}}
            """,
            modifiedAt: now
        )

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap = await provider.fetchSnapshot(now: now)
        let stats = try! #require(snap.localStats)

        // 7d cache read vs cache write tracked separately from JSONL
        #expect(stats.inputTokensLast7Days == 3500)
        #expect(stats.outputTokensLast7Days == 1100)
        #expect(stats.cachedTokensLast7Days == 13_000)
        #expect(stats.cacheWriteTokensLast7Days == 4500)
        #expect(stats.totalTokensLast7Days == 22_100)

        // All-time lifetime counters elevated via max(jsonl, stats-cache)
        #expect(stats.totalSessionsAllTime == 215)
        #expect(stats.totalInputTokensAllTime == 7_000_000)
        #expect(stats.totalOutputTokensAllTime == 2_000_000)
        #expect(stats.totalCacheReadTokensAllTime == 55_000_000)
        #expect(stats.totalCacheWriteTokensAllTime == 11_000_000)

        // longestSessionSeconds: stats-cache 650_820_000 ms -> 650_820s beats JSONL 7200s span
        #expect(stats.longestSessionSeconds == 650_820.0)

        // hourlyActivity merged: cache hours (9, 14, 23) + JSONL local hours (hMinus2, hMinus1, hNow)
        #expect(stats.hourlyActivity[9] == 15)
        #expect(stats.hourlyActivity[14] == 64)
        #expect(stats.hourlyActivity[23] == 8)
        #expect((stats.hourlyActivity[hMinus2] ?? 0) >= 1)
        #expect((stats.hourlyActivity[hMinus1] ?? 0) >= 1)
        #expect((stats.hourlyActivity[hNow] ?? 0) >= 1)

        // Also verify JSONL span wins when larger than stats-cache longestSession (in seconds <= 10_000_000)
        let fsSpanWins = InMemoryFileSystem()
        fsSpanWins.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            {
              "longestSession": { "duration": 1800 }
            }
            """,
            modifiedAt: now
        )
        let longStart = now.addingTimeInterval(-14_400) // 4h ago
        fsSpanWins.addFile(
            relativePath: ".claude/projects/demo/long.jsonl",
            content: """
            {"type":"user","sessionId":"long1","timestamp":"\(fmt.format(longStart))"}
            {"type":"assistant","sessionId":"long1","timestamp":"\(fmt.format(now))","message":{"model":"claude-opus-4-6","usage":{"input_tokens":100,"output_tokens":50}}}
            """,
            modifiedAt: now
        )
        let provider2 = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fsSpanWins,
            homeDirectory: fsSpanWins.homeDirectory
        )
        let snap2 = await provider2.fetchSnapshot(now: now)
        #expect(snap2.localStats?.longestSessionSeconds == 14_400.0)
    }

    @Test("Caches local JSONL and stats-cache scan for 60s by file mtime and invalidates immediately on file change")
    func cachesLocalStatsWithin60SecondsAndInvalidatesOnMtimeChange() async {
        let now = ClaudeTestFixtures.fixedNow
        let fs = InMemoryFileSystem()
        fs.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            { "totalSessions": 5 }
            """,
            modifiedAt: now
        )
        fs.addFile(
            relativePath: ".claude/projects/demo/s1.jsonl",
            content: """
            {"type":"assistant","sessionId":"s1","timestamp":"2026-04-11T17:00:00Z","message":{"id":"m1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":200}}}
            """,
            modifiedAt: now
        )

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        // Call 1: cold scan reads both stats-cache.json and s1.jsonl (2 reads)
        let snap1 = await provider.fetchSnapshot(now: now)
        #expect(snap1.localStats?.totalTokensToday == 1200)
        #expect(fs.readDataCallCount == 2)

        // Call 2 (+30s, unchanged mtimes): cache hit -> zero additional disk reads!
        let snap2 = await provider.fetchSnapshot(now: now.addingTimeInterval(30))
        #expect(snap2.localStats?.totalTokensToday == 1200)
        #expect(fs.readDataCallCount == 2)

        // Call 3 (+40s, updated JSONL mtime): immediate invalidation -> re-reads & reflects new tokens
        let modifiedTime = now.addingTimeInterval(40)
        fs.addFile(
            relativePath: ".claude/projects/demo/s1.jsonl",
            content: """
            {"type":"assistant","sessionId":"s1","timestamp":"2026-04-11T17:00:00Z","message":{"id":"m1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"output_tokens":200}}}
            {"type":"assistant","sessionId":"s1","timestamp":"2026-04-11T17:10:00Z","message":{"id":"m2","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":500,"output_tokens":300}}}
            """,
            modifiedAt: modifiedTime
        )
        let snap3 = await provider.fetchSnapshot(now: modifiedTime)
        #expect(snap3.localStats?.totalTokensToday == 2000)
        #expect(fs.readDataCallCount == 4)

        // Call 4 (+105s, >60s after Call 3): TTL expired -> refreshes from disk
        let snap4 = await provider.fetchSnapshot(now: now.addingTimeInterval(105))
        #expect(snap4.localStats?.totalTokensToday == 2000)
        #expect(fs.readDataCallCount == 6)
    }

    @Test("Formats planName intelligently from subscriptionType and rateLimitTier / planTier")
    func formatsPlanNameWithRateLimitTier() {
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "max", rateLimitTier: "default_claude_max_20x") == "Max (20x)")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "max", rateLimitTier: "max_20x") == "Max (20x)")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "max", rateLimitTier: "default_claude_max_5x") == "Max (5x)")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "max", rateLimitTier: "max_5x") == "Max (5x)")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: nil, rateLimitTier: "default_claude_max_20x") == "Max (20x)")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "max", rateLimitTier: "default_claude_ultra") == "Ultra")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "ultra", rateLimitTier: nil) == "Ultra")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "max", rateLimitTier: nil) == "Max")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "pro", rateLimitTier: nil) == "Pro")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "team", rateLimitTier: nil) == "Team")
        #expect(ClaudeProvider.formatPlanName(subscriptionType: "enterprise", rateLimitTier: nil) == "Enterprise")
    }

    @Test("Caches static planName and accountIdentifier once per boot from credentials and claude auth status")
    func cachesPlanAndAccountMetadataOncePerBoot() async {
        let now = ClaudeTestFixtures.fixedNow
        let expMs = now.addingTimeInterval(300).timeIntervalSince1970 * 1000.0
        let http = MockHTTPClient(responses: [.json(ClaudeTestFixtures.liveUsageJSON)])
        // Credentials only report "max" without rateLimitTier; `claude auth status` supplies planTier: "max_20x" + email
        let keychain = MockKeychainReader(outcomes: [
            .data(Data(ClaudeTestFixtures.credentialsJSON(
                accessToken: "tok-1",
                expiresAt: expMs,
                subscriptionType: "max",
                rateLimitTier: nil
            ).utf8)),
            .data(Data(ClaudeTestFixtures.credentialsJSON(
                accessToken: "tok-2",
                expiresAt: expMs + 3_600_000,
                subscriptionType: "max",
                rateLimitTier: nil
            ).utf8))
        ])

        let fs = InMemoryFileSystem()
        fs.addFile(relativePath: ".local/bin/claude", content: "#!/bin/sh\n", modifiedAt: now)

        let runner = MockProcessRunner(stdout: """
        {
          "loggedIn": true,
          "authMethod": "claude.ai",
          "email": "dev@anthropic.com",
          "subscriptionType": "max",
          "planTier": "max_20x"
        }
        """)
        let resolver = CLIPathResolver(fileSystem: fs, environmentPATH: "")

        let provider = ClaudeProvider(
            httpClient: http,
            keychain: keychain,
            fileSystem: fs,
            homeDirectory: fs.homeDirectory,
            processRunner: runner,
            cliResolver: resolver
        )

        // First fetch: probes `claude auth status` once, resolves "Max (20x)" + email
        let snap1 = await provider.fetchSnapshot(now: now)
        #expect(snap1.planName == "Max (20x)")
        #expect(snap1.accountIdentifier == "dev@anthropic.com")
        #expect(runner.callCount == 1)
        #expect(runner.invocations.first?.arguments == ["auth", "status"])

        // Second fetch after token expiry: re-reads Keychain for new token, but NEVER re-runs `claude auth status`
        let snap2 = await provider.fetchSnapshot(now: now.addingTimeInterval(600))
        #expect(snap2.planName == "Max (20x)")
        #expect(snap2.accountIdentifier == "dev@anthropic.com")
        #expect(runner.callCount == 1)
        #expect(keychain.callCount == 2)
    }

    @Test("Merges full stats-cache.json modelUsage with JSONL perModel so lifetime billions are never dropped")
    func mergesFullStatsCacheModelUsageWithJSONL() async {
        let now = ClaudeTestFixtures.fixedNow
        let fs = InMemoryFileSystem()

        // stats-cache has 75B lifetime tokens across 3 models (including older claude-opus-5 not present in recent JSONL)
        fs.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            {
              "totalSessions": 600,
              "dailyActivity": [
                { "date": "2026-04-11", "sessionCount": 5, "toolCallCount": 320 }
              ],
              "modelUsage": {
                "claude-opus-5-5": {
                  "inputTokens": 400000,
                  "outputTokens": 200000000,
                  "cacheReadInputTokens": 40000000000,
                  "cacheCreationInputTokens": 1000000000
                },
                "claude-opus-5": {
                  "inputTokens": 700000,
                  "outputTokens": 80000000,
                  "cacheReadInputTokens": 19000000000,
                  "cacheCreationInputTokens": 400000000
                },
                "claude-sonnet-5": {
                  "inputTokens": 100000,
                  "outputTokens": 10000000,
                  "cacheReadInputTokens": 4400000000,
                  "cacheCreationInputTokens": 130000000
                }
              }
            }
            """,
            modifiedAt: now
        )

        // Recent JSONL only covers 1 small session of claude-opus-5-5 (10M) + 1 brand new model claude-haiku-5-5 (5M)
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-runway/s1.jsonl",
            content: """
            {"type":"assistant","sessionId":"s1","cwd":"/Users/testuser/Documents/runway","timestamp":"2026-04-11T17:00:00Z","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":5000,"output_tokens":5000,"cache_read_input_tokens":10000000,"cache_creation_input_tokens":100000}}}
            {"type":"assistant","sessionId":"s1","cwd":"/Users/testuser/Documents/runway","timestamp":"2026-04-11T17:05:00Z","message":{"id":"m2","model":"claude-haiku-5-5","usage":{"input_tokens":2000,"output_tokens":3000,"cache_read_input_tokens":5000000,"cache_creation_input_tokens":50000}}}
            """,
            modifiedAt: now
        )

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap = await provider.fetchSnapshot(now: now)
        let stats = try! #require(snap.localStats)

        // All 4 models present: 3 from stats-cache (preserving full 65B+ totals) + 1 new from JSONL
        #expect(stats.perModel.count == 4)
        #expect(stats.perModel[0].id == "claude-opus-5-5")
        #expect(stats.perModel[0].totalTokens == 41_200_400_000)
        #expect(stats.perModel[1].id == "claude-opus-5")
        #expect(stats.perModel[1].totalTokens == 19_480_700_000)
        #expect(stats.perModel[2].id == "claude-sonnet-5")
        #expect(stats.perModel[2].totalTokens == 4_540_100_000)
        #expect(stats.perModel[3].id == "claude-haiku-5-5")
        #expect(stats.perModel[3].totalTokens == 5_055_000)

        // Sum of perModel reconciles with lifetime tokens (~65.2B), NOT dropped to 15M!
        let modelSum = stats.perModel.compactMap(\.totalTokens).reduce(0, +)
        #expect(modelSum > 65_000_000_000)

        // toolCallCount falls back cleanly into dailyActivity.requests when messageCount is absent
        #expect(stats.dailyActivity.first?.requests == 320)
    }

    @Test("Ranks topProjects by real top-level sessions across all project directories, ignoring subagent & cache-read bloat and generic root dirs")
    func ranksTopProjectsByRealSessionsIgnoringSubagentAndCacheBloat() async {
        let now = ClaudeTestFixtures.fixedNow
        let fs = InMemoryFileSystem()

        // Project A ("kalshi-trading"): 5 real top-level sessions spread across 60 days, moderate non-cached tokens
        for idx in 1...5 {
            let ts = now.addingTimeInterval(TimeInterval(-idx * 10 * 86_400))
            let fmt = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
            fs.addFile(
                relativePath: ".claude/projects/-Users-testuser-Documents-kalshi-trading/session-\(idx).jsonl",
                content: """
                {"type":"user","sessionId":"k\(idx)","cwd":"/Users/testuser/Documents/kalshi-trading","timestamp":"\(fmt.format(ts))"}
                {"type":"assistant","sessionId":"k\(idx)","timestamp":"\(fmt.format(ts))","message":{"model":"claude-opus-5-5","usage":{"input_tokens":5000,"output_tokens":2000,"cache_read_input_tokens":100000}}}
                """,
                modifiedAt: ts
            )
        }

        // Project B ("desin"): ONLY 1 top-level session, PLUS 25 nested subagent .jsonl files with 1.4B cache_read bloat!
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-desin/main-session.jsonl",
            content: """
            {"type":"user","sessionId":"d-main","cwd":"/Users/testuser/Documents/desin","timestamp":"2026-04-11T17:00:00Z"}
            {"type":"assistant","sessionId":"d-main","timestamp":"2026-04-11T17:01:00Z","message":{"model":"claude-opus-5-5","usage":{"input_tokens":500,"output_tokens":500,"cache_read_input_tokens":900000000}}}
            """,
            modifiedAt: now.addingTimeInterval(-60)
        )
        for subIdx in 1...25 {
            fs.addFile(
                relativePath: ".claude/projects/-Users-testuser-Documents-desin/main-session/subagents/agent-\(subIdx).jsonl",
                content: """
                {"type":"assistant","sessionId":"d-sub-\(subIdx)","cwd":"/Users/testuser/Documents/desin","timestamp":"2026-04-11T17:02:00Z","message":{"model":"claude-opus-5-5","usage":{"input_tokens":100,"output_tokens":100,"cache_read_input_tokens":50000000}}}
                """,
                modifiedAt: now.addingTimeInterval(-30)
            )
        }

        // Generic root directories (~ and ~/Documents) should NOT pollute topProjects
        for idx in 1...8 {
            fs.addFile(
                relativePath: ".claude/projects/-Users-testuser-Documents/doc-\(idx).jsonl",
                content: """
                {"type":"user","sessionId":"doc\(idx)","cwd":"/Users/testuser/Documents","timestamp":"2026-04-11T16:00:00Z"}
                {"type":"assistant","sessionId":"doc\(idx)","timestamp":"2026-04-11T16:01:00Z","message":{"model":"claude-sonnet-5","usage":{"input_tokens":1000,"output_tokens":500}}}
                """,
                modifiedAt: now.addingTimeInterval(-120)
            )
            fs.addFile(
                relativePath: ".claude/projects/-Users-testuser/home-\(idx).jsonl",
                content: """
                {"type":"user","sessionId":"home\(idx)","cwd":"/Users/testuser","timestamp":"2026-04-11T16:00:00Z"}
                {"type":"assistant","sessionId":"home\(idx)","timestamp":"2026-04-11T16:01:00Z","message":{"model":"claude-sonnet-5","usage":{"input_tokens":1000,"output_tokens":500}}}
                """,
                modifiedAt: now.addingTimeInterval(-120)
            )
        }

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap = await provider.fetchSnapshot(now: now)
        let stats = try! #require(snap.localStats)

        // Generic roots (~ and ~/Documents) excluded
        #expect(!stats.topProjects.contains(where: { $0.name == "Documents" || $0.name == "testuser" }))
        #expect(stats.topProjects.count == 2)

        // Rank 1 MUST be kalshi-trading (5 real sessions), beating desin (1 top-level session despite 25 subagents & 2B cache reads)
        #expect(stats.topProjects[0].name == "kalshi-trading")
        #expect(stats.topProjects[0].sessions == 5)
        #expect(stats.topProjects[0].tokens == 35_000) // non-cached coding tokens only (5 * 7000)

        #expect(stats.topProjects[1].name == "desin")
        #expect(stats.topProjects[1].sessions == 1) // 25 subagent files NOT counted as 25 extra sessions
        #expect(stats.topProjects[1].tokens == 6_000) // non-cached coding tokens (1000 + 25*200), NOT 2B cache reads!
    }

    @Test("Populates per-day splits, modelTokens, and projectSessions for strict monotonic 7D < 30D < 180D aggregation")
    func populatesPerDayFieldsForStrictWindowing() async {
        let now = ClaudeTestFixtures.fixedNow // 2026-04-11T18:00:00Z
        let fs = InMemoryFileSystem()
        let fmt = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

        // stats-cache has 3 distinct eras:
        // - 90d ago (2026-01-11): 50B on claude-opus-5
        // - 20d ago (2026-03-22): 15B on claude-opus-5-5
        // - Today  (2026-04-11): 2B on claude-opus-5-5 + 1B on claude-fable-5-2 (total 3B in 7D)
        fs.addFile(
            relativePath: ".claude/stats-cache.json",
            content: """
            {
              "totalSessions": 200,
              "dailyActivity": [
                { "date": "2026-01-11", "sessionCount": 20, "messageCount": 5000 },
                { "date": "2026-03-22", "sessionCount": 10, "messageCount": 2500 },
                { "date": "2026-04-11", "sessionCount": 4, "messageCount": 800 }
              ],
              "dailyModelTokens": [
                { "date": "2026-01-11", "tokensByModel": { "claude-opus-5": 50000000000 } },
                { "date": "2026-03-22", "tokensByModel": { "claude-opus-5-5": 15000000000 } },
                { "date": "2026-04-11", "tokensByModel": { "claude-opus-5-5": 2000000000, "claude-fable-5-2": 1000000000 } }
              ],
              "modelUsage": {
                "claude-opus-5": {
                  "inputTokens": 500000,
                  "outputTokens": 250000000,
                  "cacheReadInputTokens": 48500000000,
                  "cacheCreationInputTokens": 1250000000
                },
                "claude-opus-5-5": {
                  "inputTokens": 170000,
                  "outputTokens": 85000000,
                  "cacheReadInputTokens": 16490000000,
                  "cacheCreationInputTokens": 425000000
                },
                "claude-fable-5-2": {
                  "inputTokens": 10000,
                  "outputTokens": 5000000,
                  "cacheReadInputTokens": 970000000,
                  "cacheCreationInputTokens": 25000000
                }
              }
            }
            """,
            modifiedAt: now
        )

        // Today JSONL session in project "active-7d" (+ nested subagent file)
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-active-7d/s-today.jsonl",
            content: """
            {"type":"user","sessionId":"s-today","cwd":"/Users/testuser/Documents/active-7d","timestamp":"\(fmt.format(now.addingTimeInterval(-3600)))"}
            {"type":"assistant","sessionId":"s-today","timestamp":"\(fmt.format(now.addingTimeInterval(-1800)))","message":{"id":"m7","model":"claude-opus-5-5","usage":{"input_tokens":10000,"output_tokens":5000000,"cache_read_input_tokens":970000000,"cache_creation_input_tokens":25000000}}}
            """,
            modifiedAt: now.addingTimeInterval(-1800)
        )
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-active-7d/s-today/subagents/sub1.jsonl",
            content: """
            {"type":"assistant","sessionId":"sub1","cwd":"/Users/testuser/Documents/active-7d","timestamp":"\(fmt.format(now.addingTimeInterval(-1200)))","message":{"id":"ms1","model":"claude-fable-5-2","usage":{"input_tokens":1000,"output_tokens":500000,"cache_read_input_tokens":100000000,"cache_creation_input_tokens":2000000}}}
            """,
            modifiedAt: now.addingTimeInterval(-1200)
        )

        // 20d-ago JSONL session in project "older-30d" (outside 7D, inside 30D)
        let t20d = now.addingTimeInterval(-20 * 86_400)
        fs.addFile(
            relativePath: ".claude/projects/-Users-testuser-Documents-older-30d/s-20d.jsonl",
            content: """
            {"type":"user","sessionId":"s-20d","cwd":"/Users/testuser/Documents/older-30d","timestamp":"\(fmt.format(t20d))"}
            {"type":"assistant","sessionId":"s-20d","timestamp":"\(fmt.format(t20d))","message":{"id":"m20","model":"claude-opus-5-5","usage":{"input_tokens":20000,"output_tokens":10000000,"cache_read_input_tokens":1900000000,"cache_creation_input_tokens":50000000}}}
            """,
            modifiedAt: t20d
        )

        let provider = ClaudeProvider(
            httpClient: MockHTTPClient(responses: []),
            keychain: MockKeychainReader(outcomes: [.data(nil)]),
            fileSystem: fs,
            homeDirectory: fs.homeDirectory
        )

        let snap = await provider.fetchSnapshot(now: now)
        let local = try! #require(snap.localStats)

        // Verify per-day fields populated cleanly on dailyActivity points
        let todayPoint = try! #require(local.dailyActivity.first(where: { $0.id == "2026-04-11" }))
        #expect(todayPoint.cacheReadTokens > 2_000_000_000)
        #expect(todayPoint.cacheWriteTokens > 50_000_000)
        #expect(todayPoint.modelTokens["Claude Opus 5.5"] == 2_000_000_000)
        #expect(todayPoint.modelTokens["Claude Fable 5.2"] == 1_000_000_000)
        #expect(todayPoint.projectSessions["/Users/testuser/Documents/active-7d"] == 1)

        let day20Point = try! #require(local.dailyActivity.first(where: { $0.id == "2026-03-22" }))
        #expect(day20Point.modelTokens["Claude Opus 5.5"] == 15_000_000_000)
        #expect(day20Point.projectSessions["/Users/testuser/Documents/older-30d"] == 1)

        // Verify end-to-end UsageAnalyticsAggregator strict monotonicity across 7D < 30D < 180D
        let agg7 = UsageAnalyticsAggregator.aggregate(snapshots: [snap], timeRange: .sevenDays, providerFilter: .claude, now: now)
        let agg30 = UsageAnalyticsAggregator.aggregate(snapshots: [snap], timeRange: .thirtyDays, providerFilter: .claude, now: now)
        let agg180 = UsageAnalyticsAggregator.aggregate(snapshots: [snap], timeRange: .oneEightyDays, providerFilter: .claude, now: now)

        #expect(agg7.totalTokens == 3_000_000_000)
        #expect(agg30.totalTokens == 18_000_000_000)
        #expect(agg180.totalTokens >= 68_000_000_000)
        #expect(agg7.totalTokens < agg30.totalTokens)
        #expect(agg30.totalTokens < agg180.totalTokens)

        // Realistic cache-read-weighted API cost: 7D (~$2k) < 30D (~$13k) < 180D (~$50k), NEVER $47k in 7D!
        #expect(agg7.estimatedAPICostUSD < 5_000.0)
        #expect(agg7.estimatedAPICostUSD < agg30.estimatedAPICostUSD)
        #expect(agg30.estimatedAPICostUSD < agg180.estimatedAPICostUSD)

        // Windowed models: 7D excludes 90d-only Claude Opus 5; 180D includes it without duplicate names
        #expect(!agg7.mostUsedModels.contains(where: { $0.name == "Claude Opus 5" }))
        #expect(agg7.mostUsedModels.map(\.name).contains("Claude Opus 5.5"))
        #expect(agg180.mostUsedModels.map(\.name).contains("Claude Opus 5"))

        // Windowed projects: 7D only shows active-7d (1 top-level session); 30D shows both
        #expect(agg7.mostEditedProjects.map(\.name) == ["active-7d"])
        #expect(agg7.mostEditedProjects.first?.sessions == 1)
        #expect(Set(agg30.mostEditedProjects.map(\.name)) == Set(["active-7d", "older-30d"]))
    }
}

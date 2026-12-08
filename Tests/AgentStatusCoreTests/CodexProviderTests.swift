import Foundation
import Testing
@testable import AgentStatusCore

// MARK: - Offline Test Doubles

private final class StubHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)
    private var _requests: [URLRequest] = []

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    var requests: [URLRequest] {
        lock.withLock { _requests }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            _requests.append(request)
        }
        return try handler(request)
    }
}

private struct InMemoryFileSystem: FileSystemReading {
    struct Entry: Sendable {
        let data: Data
        let modifiedAt: Date
    }

    let homeDirectory: URL
    let files: [String: Entry]

    init(
        homeDirectory: URL = URL(fileURLWithPath: "/Users/testuser", isDirectory: true),
        files: [String: Entry] = [:]
    ) {
        self.homeDirectory = homeDirectory
        var normalized: [String: Entry] = [:]
        for (path, entry) in files {
            normalized[URL(fileURLWithPath: path).standardizedFileURL.path] = entry
        }
        self.files = normalized
    }

    func readData(at url: URL) throws -> Data {
        let key = url.standardizedFileURL.path
        guard let entry = files[key] else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return entry.data
    }

    func listFiles(
        under url: URL,
        matchingExtension ext: String?,
        modifiedSince: Date?,
        maxFiles: Int
    ) -> [URL] {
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
        matched.sort { $0.1 > $1.1 }
        if maxFiles > 0 && matched.count > maxFiles {
            return Array(matched.prefix(maxFiles).map(\.0))
        }
        return matched.map(\.0)
    }

    func fileExists(at url: URL) -> Bool {
        files[url.standardizedFileURL.path] != nil
    }

    func modificationDate(at url: URL) -> Date? {
        files[url.standardizedFileURL.path]?.modifiedAt
    }
}

private func makeHTTPResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
}

private func isoTimestamp(_ date: Date) -> String {
    date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
}

// MARK: - CodexProvider Tests

@Suite("CodexProvider")
struct CodexProviderTests {
    private let fixedNow: Date = {
        var components = DateComponents()
        components.year = 2026
        components.month = 7
        components.day = 20
        components.hour = 14
        components.minute = 30
        components.second = 0
        return Calendar.current.date(from: components) ?? Date(timeIntervalSince1970: 1_784_557_800)
    }()

    @Test("Zero-arg initializer builds cleanly with .codex provider ID")
    func zeroArgInitializerCompiles() {
        let provider = CodexProvider()
        #expect(provider.id == .codex)
    }

    @Test("Live wham/usage decodes windows, plan, email, string credits, headers, and attaches localStats")
    func liveWhamUsageDecodesFullPayloadAndLocalStats() async throws {
        let authJSON = """
        {
          "auth_mode": "chatgpt",
          "tokens": {
            "access_token": "tok_live_abc123",
            "refresh_token": "ref_xyz",
            "id_token": "id_tok",
            "account_id": "acct_98765"
          },
          "OPENAI_API_KEY": null
        }
        """

        let t1 = isoTimestamp(fixedNow.addingTimeInterval(-600))
        let t2 = isoTimestamp(fixedNow.addingTimeInterval(-300))
        let sessionJSONL = """
        {"timestamp":"\(t1)","type":"turn_context","payload":{"model":"gpt-5-codex"}}
        {"timestamp":"\(t2)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":4000,"cached_input_tokens":1500,"output_tokens":600,"reasoning_output_tokens":120,"total_tokens":4600}}}}
        """

        let primaryResetEpoch = Int(fixedNow.addingTimeInterval(14_220).timeIntervalSince1970)
        let secondaryResetEpoch = Int(fixedNow.addingTimeInterval(450_100).timeIntervalSince1970)

        let whamJSON = """
        {
          "email": "dev@openai.com",
          "plan_type": "pro",
          "rate_limit": {
            "allowed": true,
            "limit_reached": false,
            "primary_window": {
              "used_percent": 15,
              "limit_window_seconds": 18000,
              "reset_after_seconds": 14220,
              "reset_at": \(primaryResetEpoch)
            },
            "secondary_window": {
              "used_percent": 42.5,
              "limit_window_seconds": 604800,
              "reset_after_seconds": 450100,
              "reset_at": \(secondaryResetEpoch)
            }
          },
          "credits": {
            "has_credits": true,
            "unlimited": false,
            "overage_limit_reached": false,
            "balance": "14.75"
          }
        }
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow),
            "/Users/testuser/.codex/sessions/2026/07/20/rollout-1.jsonl": .init(
                data: Data(sessionJSONL.utf8),
                modifiedAt: fixedNow.addingTimeInterval(-300)
            )
        ])

        let http = StubHTTPClient { request in
            (Data(whamJSON.utf8), makeHTTPResponse(url: request.url!, statusCode: 200))
        }

        let provider = CodexProvider(
            httpClient: http,
            fileSystem: fs,
            codexHomeDirectory: nil,
            environment: [:]
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(http.requests.count == 1)
        let req = try #require(http.requests.first)
        #expect(req.url?.absoluteString == "https://chatgpt.com/backend-api/wham/usage")
        #expect(req.httpMethod == "GET")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok_live_abc123")
        #expect(req.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "acct_98765")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")

        #expect(snapshot.provider == .codex)
        #expect(snapshot.source == .liveAPI)
        #expect(snapshot.status == .healthy)
        #expect(snapshot.planName == "Pro")
        #expect(snapshot.accountIdentifier == "dev@openai.com")

        let primary = try #require(snapshot.primaryWindow)
        #expect(primary.label == "5-Hour Session")
        #expect(primary.usedPercent == 15.0)
        #expect(primary.windowDurationSeconds == 18_000)
        #expect(primary.resetsAt == Date(timeIntervalSince1970: Double(primaryResetEpoch)))
        #expect(primary.isLimitReached == false)

        let secondary = try #require(snapshot.secondaryWindow)
        #expect(secondary.label == "7-Day Weekly")
        #expect(secondary.usedPercent == 42.5)
        #expect(secondary.windowDurationSeconds == 604_800)
        #expect(secondary.resetsAt == Date(timeIntervalSince1970: Double(secondaryResetEpoch)))

        let credits = try #require(snapshot.extraCredits)
        #expect(credits.isEnabled == true)
        #expect(credits.isUnlimited == false)
        #expect(credits.balanceAmount == 14.75)

        let local = try #require(snapshot.localStats)
        #expect(local.sessionsToday == 1)
        #expect(local.sessionsLast7Days == 1)
        #expect(local.totalTokensToday == 4_600)
        #expect(local.totalTokensLast7Days == 4_600)
        #expect(local.inputTokensLast7Days == 4_000)
        #expect(local.outputTokensLast7Days == 600)
        #expect(local.cachedTokensLast7Days == 1_500)
        #expect(local.perModel.first?.name == "gpt-5-codex")
        #expect(snapshot.modelBreakdowns.first?.name == "gpt-5-codex")
    }

    @Test("Credit balance decodes numeric Double and omits ChatGPT-Account-Id header when empty")
    func doubleCreditBalanceAndEmptyAccountID() async throws {
        let authJSON = """
        {
          "auth_mode": "chatgpt",
          "tokens": {
            "access_token": "tok_double_credit",
            "account_id": "   "
          }
        }
        """

        let whamJSON = """
        {
          "email": "plus@example.com",
          "plan_type": "plus",
          "rate_limit": {
            "allowed": true,
            "limit_reached": false,
            "primary_window": {
              "used_percent": 78,
              "limit_window_seconds": 86400,
              "reset_after_seconds": 3600
            }
          },
          "credits": {
            "has_credits": true,
            "unlimited": false,
            "balance": 22.5
          }
        }
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow)
        ])
        let http = StubHTTPClient { request in
            (Data(whamJSON.utf8), makeHTTPResponse(url: request.url!, statusCode: 200))
        }

        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        let req = try #require(http.requests.first)
        #expect(req.value(forHTTPHeaderField: "ChatGPT-Account-Id") == nil)

        #expect(snapshot.status == .warning)
        #expect(snapshot.planName == "Plus")
        #expect(snapshot.primaryWindow?.label == "24-Hour Daily")
        #expect(snapshot.primaryWindow?.resetsAt == fixedNow.addingTimeInterval(3_600))
        #expect(snapshot.extraCredits?.balanceAmount == 22.5)
        #expect(snapshot.extraCredits?.isEnabled == true)
    }

    @Test("Burst used_percent above 100 clamps to 100 and limit_reached forces critical status")
    func burstOver100ClampsAndLimitReachedIsCritical() async throws {
        let authJSON = """
        {
          "tokens": { "access_token": "tok_burst" }
        }
        """

        let whamJSON = """
        {
          "plan_type": "pro",
          "rate_limit": {
            "allowed": false,
            "limit_reached": true,
            "primary_window": {
              "used_percent": 118.4,
              "limit_window_seconds": 18000,
              "reset_at": 1784580000
            },
            "secondary_window": {
              "used_percent": -4.0,
              "limit_window_seconds": 604800,
              "reset_at": 1784980000
            }
          },
          "credits": {
            "has_credits": false,
            "unlimited": true,
            "balance": null
          }
        }
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow)
        ])
        let http = StubHTTPClient { request in
            (Data(whamJSON.utf8), makeHTTPResponse(url: request.url!, statusCode: 200))
        }

        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.status == .critical)
        #expect(snapshot.primaryWindow?.usedPercent == 100.0)
        #expect(snapshot.primaryWindow?.remainingPercent == 0.0)
        #expect(snapshot.primaryWindow?.isLimitReached == true)
        #expect(snapshot.secondaryWindow?.usedPercent == 0.0)
        #expect(snapshot.extraCredits?.isUnlimited == true)
        #expect(snapshot.extraCredits?.isEnabled == true)
        #expect(snapshot.extraCredits?.balanceAmount == nil)
    }

    @Test("CODEX_HOME environment variable overrides default ~/.codex path (including tilde expansion)")
    func codexHomeEnvironmentOverride() async throws {
        let authJSON = """
        {
          "tokens": {
            "access_token": "tok_custom_home",
            "account_id": "acct_custom"
          }
        }
        """
        let whamJSON = """
        {
          "email": "custom@codex.dev",
          "plan_type": "team",
          "rate_limit": {
            "limit_reached": false,
            "primary_window": {
              "used_percent": 20,
              "limit_window_seconds": 18000,
              "reset_at": 1784580000
            }
          }
        }
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/alt-codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow)
        ])
        let http = StubHTTPClient { request in
            (Data(whamJSON.utf8), makeHTTPResponse(url: request.url!, statusCode: 200))
        }

        let provider = CodexProvider(
            httpClient: http,
            fileSystem: fs,
            codexHomeDirectory: nil,
            environment: ["CODEX_HOME": "~/alt-codex"]
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.source == .liveAPI)
        #expect(snapshot.planName == "Team")
        #expect(snapshot.accountIdentifier == "custom@codex.dev")
        #expect(http.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer tok_custom_home")
    }

    @Test("API-key-only auth.json skips wham/usage and surfaces clean API-key mode with local logs")
    func apiKeyOnlyModeSkipsLiveCallAndSurfacesLocalStats() async throws {
        let authJSON = """
        {
          "auth_mode": "apikey",
          "OPENAI_API_KEY": "sk-proj-fake-key-123"
        }
        """
        let t1 = isoTimestamp(fixedNow.addingTimeInterval(-900))
        let t2 = isoTimestamp(fixedNow.addingTimeInterval(-600))
        let sessionJSONL = """
        {"timestamp":"\(t1)","type":"session_meta","payload":{"model":"o3-mini"}}
        {"timestamp":"\(t2)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000,"cached_input_tokens":500,"output_tokens":400,"reasoning_output_tokens":100,"total_tokens":2400}}}}
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow),
            "/Users/testuser/.codex/sessions/2026/07/20/rollout-api.jsonl": .init(
                data: Data(sessionJSONL.utf8),
                modifiedAt: fixedNow.addingTimeInterval(-600)
            )
        ])
        let http = StubHTTPClient { _ in
            Issue.record("HTTP client should not be called in API-key-only mode")
            throw URLError(.badURL)
        }

        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(http.requests.isEmpty)
        #expect(snapshot.status == .healthy)
        #expect(snapshot.source == .localLogs)
        #expect(snapshot.planName == "API Key")
        #expect(snapshot.localStats?.totalTokensToday == 2_400)
        #expect(snapshot.localStats?.sessionsToday == 1)
        #expect(snapshot.localStats?.perModel.first?.name == "o3-mini")
        #expect(snapshot.statusMessage?.localizedCaseInsensitiveContains("API key") == true)
    }

    @Test("HTTP 401 falls back to latest local JSONL rate_limits with source .localLogs")
    func http401FallsBackToLocalRateLimits() async throws {
        let authJSON = """
        {
          "auth_mode": "chatgpt",
          "tokens": { "access_token": "expired_tok" }
        }
        """

        let tOld = isoTimestamp(fixedNow.addingTimeInterval(-50_000))
        let tNew1 = isoTimestamp(fixedNow.addingTimeInterval(-900))
        let tNew2 = isoTimestamp(fixedNow.addingTimeInterval(-600))

        let olderSession = """
        {"timestamp":"\(tOld)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":200,"reasoning_output_tokens":0,"total_tokens":1200}},"rate_limits":{"plan_type":"pro","primary":{"used_percent":12.0,"window_minutes":300,"resets_at":1784510000},"secondary":{"used_percent":20.0,"window_minutes":10080,"resets_at":1784900000}}}}
        """

        let newerSession = """
        {"timestamp":"\(tNew1)","type":"turn_context","payload":{"model":"gpt-5.2-codex"}}
        {"timestamp":"\(tNew2)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"cached_input_tokens":3000,"output_tokens":900,"reasoning_output_tokens":200,"total_tokens":5900}},"rate_limits":{"plan_type":"pro","primary":{"used_percent":64.5,"window_minutes":300,"resets_at":1784575000},"secondary":{"used_percent":38.0,"window_minutes":10080,"resets_at":1784999000},"credits":{"has_credits":true,"unlimited":false,"balance":"8.25"}}}}
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow),
            "/Users/testuser/.codex/sessions/2026/07/19/rollout-old.jsonl": .init(
                data: Data(olderSession.utf8),
                modifiedAt: fixedNow.addingTimeInterval(-50_000)
            ),
            "/Users/testuser/.codex/sessions/2026/07/20/rollout-new.jsonl": .init(
                data: Data(newerSession.utf8),
                modifiedAt: fixedNow.addingTimeInterval(-600)
            )
        ])

        let http = StubHTTPClient { request in
            (Data("{\"detail\":\"unauthorized\"}".utf8), makeHTTPResponse(url: request.url!, statusCode: 401))
        }

        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.source == .localLogs)
        #expect(snapshot.status == .healthy)
        #expect(snapshot.planName == "Pro")
        #expect(snapshot.primaryWindow?.label == "5-Hour Session")
        #expect(snapshot.primaryWindow?.usedPercent == 64.5)
        #expect(snapshot.primaryWindow?.windowDurationSeconds == 18_000)
        #expect(snapshot.primaryWindow?.resetsAt == Date(timeIntervalSince1970: 1_784_575_000))
        #expect(snapshot.secondaryWindow?.label == "7-Day Weekly")
        #expect(snapshot.secondaryWindow?.usedPercent == 38.0)
        #expect(snapshot.secondaryWindow?.windowDurationSeconds == 604_800)
        #expect(snapshot.extraCredits?.balanceAmount == 8.25)
        #expect(snapshot.localStats?.sessionsLast7Days == 2)
        #expect(snapshot.localStats?.totalTokensLast7Days == 7_100)
    }

    @Test("Offline network failure falls back to local JSONL rate_limits")
    func offlineNetworkFailureFallsBackToLocalRateLimits() async throws {
        let authJSON = """
        {
          "tokens": { "access_token": "tok_offline" }
        }
        """

        let t1 = isoTimestamp(fixedNow.addingTimeInterval(-300))
        let sessionJSONL = """
        {"timestamp":"\(t1)","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"plan_type":"prolite","primary":{"used_percent":82.0,"window_minutes":10080,"resets_at":1785100000},"secondary":null}}}
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow),
            "/Users/testuser/.codex/sessions/2026/07/20/rollout-offline.jsonl": .init(
                data: Data(sessionJSONL.utf8),
                modifiedAt: fixedNow.addingTimeInterval(-300)
            )
        ])

        let http = StubHTTPClient { _ in
            throw URLError(.notConnectedToInternet)
        }

        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.source == .localLogs)
        #expect(snapshot.status == .warning)
        #expect(snapshot.planName == "Pro Lite")
        #expect(snapshot.primaryWindow?.label == "7-Day Weekly")
        #expect(snapshot.primaryWindow?.usedPercent == 82.0)
        #expect(snapshot.primaryWindow?.windowDurationSeconds == 604_800)
        #expect(snapshot.secondaryWindow == nil)
    }

    @Test("HTTP 401 with no local rate_limits returns unauthenticated while preserving localStats")
    func http401WithoutLocalRateLimitsReturnsUnauthenticated() async throws {
        let authJSON = """
        {
          "tokens": { "access_token": "expired_tok" }
        }
        """
        let t1 = isoTimestamp(fixedNow.addingTimeInterval(-1200))
        let sessionJSONL = """
        {"timestamp":"\(t1)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":800,"cached_input_tokens":100,"output_tokens":200,"reasoning_output_tokens":0,"total_tokens":1000}}}}
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow),
            "/Users/testuser/.codex/sessions/2026/07/20/rollout-no-rl.jsonl": .init(
                data: Data(sessionJSONL.utf8),
                modifiedAt: fixedNow.addingTimeInterval(-1200)
            )
        ])

        let http = StubHTTPClient { request in
            (Data(), makeHTTPResponse(url: request.url!, statusCode: 401))
        }

        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.status == .unauthenticated(hint: ProviderID.codex.signInHint))
        #expect(snapshot.localStats?.totalTokensToday == 1_000)
    }

    @Test("Cumulative per-file token deduplication counts ONLY final token_count event per JSONL file")
    func cumulativePerFileTokenDeduplication() async throws {
        let authJSON = """
        {
          "auth_mode": "apikey",
          "OPENAI_API_KEY": "sk-test"
        }
        """

        let t1a = isoTimestamp(fixedNow.addingTimeInterval(-3_600))
        let t1b = isoTimestamp(fixedNow.addingTimeInterval(-3_000))
        let t1c = isoTimestamp(fixedNow.addingTimeInterval(-2_400))
        let t1d = isoTimestamp(fixedNow.addingTimeInterval(-1_800))
        let t1e = isoTimestamp(fixedNow.addingTimeInterval(-1_700))

        // File 1 (today): 3 cumulative snapshots (1000 -> 3500 -> 7000) plus a malformed line and a trailing info:null event.
        // MUST count ONLY 7000 (never 1000 + 3500 + 7000 = 11500).
        let file1 = """
        {"timestamp":"\(t1a)","type":"session_meta","payload":{"model":"gpt-5-codex"}}
        {"timestamp":"\(t1b)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":800,"cached_input_tokens":200,"output_tokens":200,"reasoning_output_tokens":50,"total_tokens":1000}}}}
        {corrupted partial line
        {"timestamp":"\(t1c)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2800,"cached_input_tokens":1200,"output_tokens":700,"reasoning_output_tokens":150,"total_tokens":3500}}}}
        {"timestamp":"\(t1d)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5800,"cached_input_tokens":3000,"output_tokens":1200,"reasoning_output_tokens":300,"total_tokens":7000}}}}
        {"timestamp":"\(t1e)","type":"event_msg","payload":{"type":"token_count","info":null}}
        """

        // File 2 (2 days ago): 2 cumulative snapshots (500 -> 2500). MUST count ONLY 2500.
        let twoDaysAgo = fixedNow.addingTimeInterval(-2 * 86_400)
        let t2a = isoTimestamp(twoDaysAgo.addingTimeInterval(-600))
        let t2b = isoTimestamp(twoDaysAgo.addingTimeInterval(-300))
        let t2c = isoTimestamp(twoDaysAgo)
        let file2 = """
        {"timestamp":"\(t2a)","type":"turn_context","payload":{"model":"gpt-5-codex"}}
        {"timestamp":"\(t2b)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":400,"cached_input_tokens":0,"output_tokens":100,"reasoning_output_tokens":0,"total_tokens":500}}}}
        {"timestamp":"\(t2c)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000,"cached_input_tokens":1000,"output_tokens":500,"reasoning_output_tokens":100,"total_tokens":2500}}}}
        """

        // File 3 (95 days ago — outside 90d history window, excluded from both 7d and dailyActivity)
        let ninetyFiveDaysAgo = fixedNow.addingTimeInterval(-95 * 86_400)
        let t3 = isoTimestamp(ninetyFiveDaysAgo)
        let file3 = """
        {"timestamp":"\(t3)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":99999,"cached_input_tokens":0,"output_tokens":1,"reasoning_output_tokens":0,"total_tokens":100000}}}}
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow),
            "/Users/testuser/.codex/sessions/2026/07/20/rollout-a.jsonl": .init(data: Data(file1.utf8), modifiedAt: fixedNow.addingTimeInterval(-1_700)),
            "/Users/testuser/.codex/sessions/2026/07/18/rollout-b.jsonl": .init(data: Data(file2.utf8), modifiedAt: twoDaysAgo),
            "/Users/testuser/.codex/sessions/2026/04/16/rollout-old.jsonl": .init(data: Data(file3.utf8), modifiedAt: ninetyFiveDaysAgo)
        ])

        let http = StubHTTPClient { _ in throw URLError(.badURL) }
        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        let stats = try #require(snapshot.localStats)
        #expect(stats.sessionsToday == 1)
        #expect(stats.sessionsLast7Days == 2)
        #expect(stats.totalTokensToday == 7_000)
        #expect(stats.totalTokensLast7Days == 9_500) // 7000 + 2500 (never 11500 + 3000!)
        #expect(stats.inputTokensLast7Days == 7_800) // 5800 + 2000
        #expect(stats.outputTokensLast7Days == 1_700) // 1200 + 500
        #expect(stats.cachedTokensLast7Days == 4_000) // 3000 + 1000
        #expect(stats.dailyActivity.count == 2)

        let model = try #require(stats.perModel.first(where: { $0.name == "gpt-5-codex" }))
        #expect(model.name == "gpt-5-codex")
        #expect(model.inputTokens == 7_800)
        #expect(model.outputTokens == 1_700)
        #expect(model.cachedTokens == 4_000)
        #expect(model.reasoningTokens == 400) // 300 + 100
    }

    @Test("Missing auth.json and no local logs reports unauthenticated with codex login hint")
    func missingAuthAndNoLogsReturnsUnauthenticated() async {
        let fs = InMemoryFileSystem(files: [:])
        let http = StubHTTPClient { _ in throw URLError(.badURL) }
        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.status == .unauthenticated(hint: ProviderID.codex.signInHint))
        #expect(snapshot.source == .none)
        #expect(snapshot.localStats == nil)
        #expect(http.requests.isEmpty)
    }

    @Test("Window duration seconds map to clean human-readable labels")
    func windowLabelMapping() {
        #expect(CodexProvider.windowLabel(durationSeconds: 18_000, fallback: "Primary") == "5-Hour Session")
        #expect(CodexProvider.windowLabel(durationSeconds: 604_800, fallback: "Secondary") == "7-Day Weekly")
        #expect(CodexProvider.windowLabel(durationSeconds: 86_400, fallback: "Primary") == "24-Hour Daily")
        #expect(CodexProvider.windowLabel(durationSeconds: 3_600, fallback: "Primary") == "1-Hour Session")
        #expect(CodexProvider.windowLabel(durationSeconds: nil, fallback: "Primary Window") == "Primary Window")
    }

    @Test("Explicit codexHomeDirectory takes precedence over CODEX_HOME env var")
    func explicitCodexHomeDirectoryPrecedence() async throws {
        let authJSON = """
        { "tokens": { "access_token": "tok_explicit_dir" } }
        """
        let whamJSON = """
        {
          "plan_type": "enterprise",
          "rate_limit": {
            "limit_reached": false,
            "primary_window": { "used_percent": 10, "limit_window_seconds": 18000 }
          }
        }
        """

        let fs = InMemoryFileSystem(files: [
            "/explicit/codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow),
            "/env/codex/auth.json": .init(data: Data("{\"tokens\":{\"access_token\":\"wrong\"}}".utf8), modifiedAt: fixedNow)
        ])
        let http = StubHTTPClient { request in
            (Data(whamJSON.utf8), makeHTTPResponse(url: request.url!, statusCode: 200))
        }

        let provider = CodexProvider(
            httpClient: http,
            fileSystem: fs,
            codexHomeDirectory: URL(fileURLWithPath: "/explicit/codex", isDirectory: true),
            environment: ["CODEX_HOME": "/env/codex"]
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)
        #expect(snapshot.source == .liveAPI)
        #expect(snapshot.planName == "Enterprise")
        #expect(http.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer tok_explicit_dir")
    }

    @Test("HTTP 429 without local rate_limits returns unavailable so UsageStore retains cached snapshot")
    func http429WithoutLocalRateLimitsReturnsUnavailable() async {
        let authJSON = """
        { "tokens": { "access_token": "tok_429" } }
        """
        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow)
        ])
        let http = StubHTTPClient { request in
            (Data(), makeHTTPResponse(url: request.url!, statusCode: 429))
        }

        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.status == .unavailable(reason: "Rate limited by Codex API (HTTP 429)"))
        #expect(snapshot.source == .none)
    }

    @Test("90-day scan populates dailyActivity buckets while keeping today and 7d totals strictly accurate")
    func dailyActivityBucketsUpTo90DaysWhileKeeping7DayTotalsAccurate() async throws {
        let authJSON = """
        { "auth_mode": "apikey", "OPENAI_API_KEY": "sk-test" }
        """

        let calendar = Calendar.current
        let todayKey = DailyActivityPoint.dateKey(for: fixedNow, calendar: calendar)
        let threeDaysAgo = fixedNow.addingTimeInterval(-3 * 86_400)
        let threeDaysKey = DailyActivityPoint.dateKey(for: threeDaysAgo, calendar: calendar)
        let twentyDaysAgo = fixedNow.addingTimeInterval(-20 * 86_400)
        let twentyDaysKey = DailyActivityPoint.dateKey(for: twentyDaysAgo, calendar: calendar)
        let sixtyFiveDaysAgo = fixedNow.addingTimeInterval(-65 * 86_400)
        let sixtyFiveDaysKey = DailyActivityPoint.dateKey(for: sixtyFiveDaysAgo, calendar: calendar)
        let hundredDaysAgo = fixedNow.addingTimeInterval(-100 * 86_400)

        // Two sessions on today -> should aggregate into 1 DailyActivityPoint with 2 sessions, 5000 tokens, 3 requests
        let todayA = """
        {"timestamp":"\(isoTimestamp(fixedNow.addingTimeInterval(-1_800)))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"output_tokens":200,"total_tokens":1200}}}}
        {"timestamp":"\(isoTimestamp(fixedNow.addingTimeInterval(-1_200)))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2500,"output_tokens":500,"total_tokens":3000}}}}
        """
        let todayB = """
        {"timestamp":"\(isoTimestamp(fixedNow.addingTimeInterval(-600)))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1600,"output_tokens":400,"total_tokens":2000}}}}
        """

        // Session 3 days ago (inside 7d)
        let day3 = """
        {"timestamp":"\(isoTimestamp(threeDaysAgo))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":3200,"output_tokens":800,"total_tokens":4000}}}}
        """

        // Session 20 days ago (outside 7d, inside 90d) — no timestamp field, relies on YYYY/MM/DD path fallback
        let twentyComps = calendar.dateComponents([.year, .month, .day], from: twentyDaysAgo)
        let twentyPath = String(
            format: "/Users/testuser/.codex/sessions/%04d/%02d/%02d/rollout-pathdate.jsonl",
            twentyComps.year!, twentyComps.month!, twentyComps.day!
        )
        let day20 = """
        {"type":"session_meta","payload":{"cwd":"/Users/testuser/repos/legacy-app"}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":8000,"output_tokens":2000,"total_tokens":10000}}}}
        """

        // Session 65 days ago (outside 30d, inside 90d)
        let day65 = """
        {"timestamp":"\(isoTimestamp(sixtyFiveDaysAgo))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":4500,"output_tokens":500,"total_tokens":5000}}}}
        """

        // Session 100 days ago (outside 90d -> excluded completely)
        let day100 = """
        {"timestamp":"\(isoTimestamp(hundredDaysAgo))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":90000,"output_tokens":10000,"total_tokens":100000}}}}
        """

        let fs = InMemoryFileSystem(files: [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow),
            "/Users/testuser/.codex/sessions/2026/07/20/rollout-today-a.jsonl": .init(data: Data(todayA.utf8), modifiedAt: fixedNow.addingTimeInterval(-1_200)),
            "/Users/testuser/.codex/sessions/2026/07/20/rollout-today-b.jsonl": .init(data: Data(todayB.utf8), modifiedAt: fixedNow.addingTimeInterval(-600)),
            "/Users/testuser/.codex/sessions/2026/07/17/rollout-3d.jsonl": .init(data: Data(day3.utf8), modifiedAt: threeDaysAgo),
            twentyPath: .init(data: Data(day20.utf8), modifiedAt: twentyDaysAgo),
            "/Users/testuser/.codex/sessions/2026/05/16/rollout-65d.jsonl": .init(data: Data(day65.utf8), modifiedAt: sixtyFiveDaysAgo),
            "/Users/testuser/.codex/sessions/2026/04/11/rollout-100d.jsonl": .init(data: Data(day100.utf8), modifiedAt: hundredDaysAgo)
        ])

        let http = StubHTTPClient { _ in throw URLError(.badURL) }
        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        let stats = try #require(snapshot.localStats)
        // Today & 7d metrics MUST remain strictly scoped to today and 7 days
        #expect(stats.sessionsToday == 2)
        #expect(stats.sessionsLast7Days == 3)
        #expect(stats.totalTokensToday == 5_000)      // 3000 + 2000 (deduplicated)
        #expect(stats.totalTokensLast7Days == 9_000)  // 5000 + 4000 (excludes 20d, 65d, 100d)
        #expect(stats.inputTokensLast7Days == 7_300)  // 2500 + 1600 + 3200
        #expect(stats.outputTokensLast7Days == 1_700) // 500 + 400 + 800

        // 90-day dailyActivity includes 4 distinct active days (excludes 100d)
        #expect(stats.dailyActivity.count == 4)
        let byKey = Dictionary(uniqueKeysWithValues: stats.dailyActivity.map { ($0.id, $0) })

        let todayPoint = try #require(byKey[todayKey])
        #expect(todayPoint.provider == .codex)
        #expect(todayPoint.sessions == 2)
        #expect(todayPoint.tokens == 5_000)
        #expect(todayPoint.requests == 3)

        let threeDayPoint = try #require(byKey[threeDaysKey])
        #expect(threeDayPoint.sessions == 1)
        #expect(threeDayPoint.tokens == 4_000)
        #expect(threeDayPoint.requests == 1)

        let twentyDayPoint = try #require(byKey[twentyDaysKey])
        #expect(twentyDayPoint.sessions == 1)
        #expect(twentyDayPoint.tokens == 10_000)

        let sixtyFiveDayPoint = try #require(byKey[sixtyFiveDaysKey])
        #expect(sixtyFiveDayPoint.sessions == 1)
        #expect(sixtyFiveDayPoint.tokens == 5_000)

        // Chronological order ascending
        let dates = stats.dailyActivity.map(\.date)
        #expect(dates == dates.sorted())
    }

    @Test("topProjects extracts cwd from session_meta and turn_context, merges paths, sorts by tokens, and caps at 10")
    func topProjectsExtractedSortedAndCapped() async throws {
        let authJSON = """
        { "auth_mode": "apikey", "OPENAI_API_KEY": "sk-test" }
        """

        var files: [String: InMemoryFileSystem.Entry] = [
            "/Users/testuser/.codex/auth.json": .init(data: Data(authJSON.utf8), modifiedAt: fixedNow)
        ]

        // Project "runway": 2 sessions — one via session_meta.cwd (with trailing slash), one via turn_context.cwd
        let tRunway1 = fixedNow.addingTimeInterval(-3_600)
        let tRunway2 = fixedNow.addingTimeInterval(-300)
        let runway1 = """
        {"timestamp":"\(isoTimestamp(tRunway1))","type":"session_meta","payload":{"cwd":"/Users/testuser/Documents/runway/"}}
        {"timestamp":"\(isoTimestamp(tRunway1))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"output_tokens":500,"total_tokens":1500}}}}
        {"timestamp":"\(isoTimestamp(tRunway1.addingTimeInterval(60)))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":4000,"output_tokens":1000,"total_tokens":5000}}}}
        """
        let runway2 = """
        {"timestamp":"\(isoTimestamp(tRunway2))","type":"turn_context","payload":{"cwd":"/Users/testuser/Documents/runway","model":"gpt-5-codex"}}
        {"timestamp":"\(isoTimestamp(tRunway2))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":6000,"output_tokens":1000,"total_tokens":7000}}}}
        """
        files["/Users/testuser/.codex/sessions/2026/07/20/rollout-runway-1.jsonl"] = .init(data: Data(runway1.utf8), modifiedAt: tRunway1)
        files["/Users/testuser/.codex/sessions/2026/07/20/rollout-runway-2.jsonl"] = .init(data: Data(runway2.utf8), modifiedAt: tRunway2)

        // Add 11 additional distinct projects so total = 12 projects -> must cap to top 10
        for idx in 1...11 {
            let ts = fixedNow.addingTimeInterval(-Double(idx) * 86_400)
            let tokens = idx * 1_000 // proj-11 has 11,000 (2nd place behind runway's 12,000), proj-1 has 1,000 (excluded by cap)
            let jsonl = """
            {"timestamp":"\(isoTimestamp(ts))","type":"session_meta","payload":{"cwd":"/Users/testuser/work/proj-\(idx)"}}
            {"timestamp":"\(isoTimestamp(ts))","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(tokens),"output_tokens":0,"total_tokens":\(tokens)}}}}
            """
            files["/Users/testuser/.codex/sessions/2026/07/10/rollout-p\(idx).jsonl"] = .init(data: Data(jsonl.utf8), modifiedAt: ts)
        }

        let fs = InMemoryFileSystem(files: files)
        let http = StubHTTPClient { _ in throw URLError(.badURL) }
        let provider = CodexProvider(httpClient: http, fileSystem: fs, environment: [:])
        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        let stats = try #require(snapshot.localStats)
        #expect(stats.topProjects.count == 10)

        let top = try #require(stats.topProjects.first)
        #expect(top.name == "runway")
        #expect(top.path == "/Users/testuser/Documents/runway")
        #expect(top.provider == .codex)
        #expect(top.sessions == 2)
        #expect(top.tokens == 12_000) // 5000 (final of file1) + 7000 (file2)
        #expect(top.lastActiveAt != nil)
        if let lastActive = top.lastActiveAt {
            #expect(abs(lastActive.timeIntervalSince(tRunway2)) < 1.0)
        }

        // Second place is proj-11 (11,000 tokens) and lowest-ranked projects (proj-1, proj-2) are excluded by top-10 cap
        #expect(stats.topProjects[1].name == "proj-11")
        #expect(stats.topProjects[1].tokens == 11_000)
        #expect(stats.topProjects.contains(where: { $0.name == "proj-1" }) == false)
        #expect(stats.topProjects.contains(where: { $0.name == "proj-2" }) == false)
    }
}

import Foundation
import Testing
@testable import AgentStatusCore

// MARK: - Offline Test Doubles

private final class MockProcessRunner: ProcessRunning, @unchecked Sendable {
    struct Invocation: Equatable, Sendable {
        let executablePath: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private var recordedInvocations: [Invocation] = []
    private let handler: @Sendable (URL, [String], TimeInterval) throws -> ProcessOutput

    init(handler: @escaping @Sendable (URL, [String], TimeInterval) throws -> ProcessOutput) {
        self.handler = handler
    }

    var invocations: [Invocation] {
        lock.withLock { recordedInvocations }
    }

    private func record(_ invocation: Invocation) {
        lock.withLock {
            recordedInvocations.append(invocation)
        }
    }

    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessOutput {
        record(Invocation(executablePath: executableURL.path, arguments: arguments, timeout: timeout))
        return try handler(executableURL, arguments, timeout)
    }
}

private struct InMemoryFileSystem: FileSystemReading {
    struct Entry: Sendable {
        let data: Data
        let modifiedAt: Date
        let isDirectory: Bool
        let isExecutable: Bool
    }

    let homeDirectory: URL
    let entries: [String: Entry]

    init(
        homeDirectory: URL = URL(fileURLWithPath: "/Users/tester", isDirectory: true),
        entries: [String: Entry] = [:]
    ) {
        self.homeDirectory = homeDirectory
        var normalized: [String: Entry] = [:]
        for (path, entry) in entries {
            normalized[URL(fileURLWithPath: path).standardizedFileURL.path] = entry
        }
        self.entries = normalized
    }

    private func normalizedPath(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    func readData(at url: URL) throws -> Data {
        let path = normalizedPath(url)
        guard let entry = entries[path], !entry.isDirectory else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)
        }
        return entry.data
    }

    func fileExists(at url: URL) -> Bool {
        entries[normalizedPath(url)] != nil
    }

    func isExecutableFile(at url: URL) -> Bool {
        entries[normalizedPath(url)]?.isExecutable == true
    }

    func modificationDate(at url: URL) -> Date? {
        entries[normalizedPath(url)]?.modifiedAt
    }

    func listFiles(
        under url: URL,
        matchingExtension ext: String?,
        modifiedSince: Date?,
        maxFiles: Int
    ) -> [URL] {
        let prefix = normalizedPath(url) + "/"
        let targetExt = ext?.lowercased()
        var matched: [(URL, Date)] = []

        for (path, entry) in entries where !entry.isDirectory && path.hasPrefix(prefix) {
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

    func listDirectories(
        under url: URL,
        modifiedSince: Date?,
        maxDirectories: Int
    ) -> [URL] {
        let parentPath = normalizedPath(url)
        var matched: [(URL, Date)] = []

        for (path, entry) in entries where entry.isDirectory {
            let dirURL = URL(fileURLWithPath: path, isDirectory: true)
            let directParent = dirURL.deletingLastPathComponent().standardizedFileURL.path
            guard directParent == parentPath else { continue }
            if let modifiedSince, entry.modifiedAt < modifiedSince {
                continue
            }
            matched.append((dirURL, entry.modifiedAt))
        }

        matched.sort { $0.1 > $1.1 }
        if maxDirectories > 0 && matched.count > maxDirectories {
            return Array(matched.prefix(maxDirectories).map(\.0))
        }
        return matched.map(\.0)
    }
}

// MARK: - AntigravityProvider Tests

@Suite("AntigravityProvider")
struct AntigravityProviderTests {
    private let fixedNow = Date(timeIntervalSince1970: 1_796_742_000) // 2026-12-08T15:00:00Z
    private let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    private let agyPath = "/Users/tester/.local/bin/agy"

    private func makeFSWithAgy(extraEntries: [String: InMemoryFileSystem.Entry] = [:]) -> InMemoryFileSystem {
        var entries = extraEntries
        entries[agyPath] = InMemoryFileSystem.Entry(
            data: Data(),
            modifiedAt: fixedNow,
            isDirectory: false,
            isExecutable: true
        )
        return InMemoryFileSystem(homeDirectory: home, entries: entries)
    }

    @Test("Parses standard wrapped agy usage --json output and guards 1970 sentinel")
    func parsesWrappedUsageJSONAndGuardsSentinel() async {
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "data": {
              "plan": "Google AI Ultra",
              "email": "dev@antigravity.google",
              "groups": [
                {
                  "name": "Gemini Models",
                  "description": "Pool for primary Gemini model tiers",
                  "buckets": [
                    {
                      "id": "gemini-5h-window",
                      "window": "5h",
                      "remaining_fraction": 0.85,
                      "reset_time": "2026-12-08T16:30:00Z"
                    },
                    {
                      "id": "gemini-weekly",
                      "window": "7d",
                      "remaining_fraction": 0.62,
                      "reset_time": "2026-12-12T10:00:00Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "description": "Pool for external/partner model tiers",
                  "buckets": [
                    {
                      "id": "partner-weekly",
                      "window": "7d",
                      "remaining_fraction": 1.0,
                      "reset_time": "1970-01-01T00:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let fs = makeFSWithAgy()
        let runner = MockProcessRunner { _, args, _ in
            #expect(args == ["usage", "--json"])
            return ProcessOutput(stdout: Data(json.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.provider == .antigravity)
        #expect(snapshot.source == .liveCLI)
        #expect(snapshot.status == .healthy)
        #expect(snapshot.planName == "Google AI Ultra")
        #expect(snapshot.accountIdentifier == "dev@antigravity.google")

        // Primary window: Gemini 5h (1 - 0.85 = 15% used)
        #expect(snapshot.primaryWindow?.id == "gemini-5h-window")
        #expect(snapshot.primaryWindow?.label == "5-Hour Session")
        #expect(abs((snapshot.primaryWindow?.usedPercent ?? -1) - 15.0) < 0.001)
        #expect(snapshot.primaryWindow?.windowDurationSeconds == 18_000)
        #expect(snapshot.primaryWindow?.resetsAt != nil)

        // Secondary window: Gemini 7d (1 - 0.62 = 38% used)
        #expect(snapshot.secondaryWindow?.id == "gemini-weekly")
        #expect(snapshot.secondaryWindow?.label == "7-Day Weekly")
        #expect(abs((snapshot.secondaryWindow?.usedPercent ?? -1) - 38.0) < 0.001)
        #expect(snapshot.secondaryWindow?.windowDurationSeconds == 604_800)
        #expect(snapshot.secondaryWindow?.resetsAt != nil)

        // All 3 buckets flattened into modelBreakdowns, with 1970 sentinel sanitized to nil
        #expect(snapshot.modelBreakdowns.count == 3)
        let partner = snapshot.modelBreakdowns.first { $0.id == "partner-weekly" }
        #expect(partner != nil)
        #expect(abs((partner?.usedPercent ?? -1) - 0.0) < 0.001)
        #expect(partner?.resetsAt == nil)
    }

    @Test("Parses top-level groups JSON format")
    func parsesTopLevelGroupsJSON() async {
        let json = """
        {
          "groups": [
            {
              "name": "Gemini Pro",
              "buckets": [
                {
                  "id": "pro-5h",
                  "window": "5h",
                  "remaining_fraction": 0.20,
                  "reset_time": "2026-12-08T18:00:00.500Z"
                }
              ]
            },
            {
              "name": "Partner Pool",
              "buckets": [
                {
                  "id": "partner-7d",
                  "window": "7d",
                  "remaining_fraction": 0.45,
                  "reset_time": "2026-12-14T00:00:00Z"
                }
              ]
            }
          ]
        }
        """

        let fs = makeFSWithAgy()
        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(json.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.source == .liveCLI)
        #expect(snapshot.status == .warning) // 80% used -> warning
        #expect(abs((snapshot.primaryWindow?.usedPercent ?? -1) - 80.0) < 0.001)
        #expect(snapshot.primaryWindow?.resetsAt != nil)
        #expect(snapshot.secondaryWindow?.id == "partner-7d")
        #expect(abs((snapshot.secondaryWindow?.usedPercent ?? -1) - 55.0) < 0.001)
        #expect(snapshot.modelBreakdowns.count == 2)
    }

    @Test("Parses NDJSON stdout by selecting last valid JSON object with groups")
    func parsesNDJSONStdout() async {
        let ndjson = """
        {"event":"init","version":"1.5.22"}
        {"event":"progress","message":"fetching quota"}
        {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"g-5h","window":"5h","remaining_fraction":0.30,"reset_time":"2026-12-08T19:00:00Z"}]}]}}}
        {"event":"done"}
        """

        let fs = makeFSWithAgy()
        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(ndjson.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.source == .liveCLI)
        #expect(snapshot.status == .healthy) // 70% used
        #expect(snapshot.primaryWindow?.id == "g-5h")
        #expect(abs((snapshot.primaryWindow?.usedPercent ?? -1) - 70.0) < 0.001)
    }

    @Test("Falls back to agy -p /usage --output-format json when usage subcommand fails")
    func fallsBackToLegacyPrintCommand() async {
        let legacyJSON = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "remaining_fraction": 0.0,
                      "reset_time": "2026-12-08T17:15:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let fs = makeFSWithAgy()
        let runner = MockProcessRunner { _, args, _ in
            if args == ["usage", "--json"] {
                return ProcessOutput(
                    stdout: Data(),
                    stderr: Data("error: unknown subcommand 'usage'".utf8),
                    exitCode: 2
                )
            }
            #expect(args == ["-p", "/usage", "--output-format", "json"])
            return ProcessOutput(stdout: Data(legacyJSON.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(runner.invocations.count == 2)
        #expect(runner.invocations[0].arguments == ["usage", "--json"])
        #expect(runner.invocations[1].arguments == ["-p", "/usage", "--output-format", "json"])
        #expect(snapshot.source == .liveCLI)
        #expect(snapshot.status == .critical)
        #expect(snapshot.primaryWindow?.usedPercent == 100.0)
        #expect(snapshot.primaryWindow?.isLimitReached == true)
    }

    @Test("Selects most-constrained 5h bucket as primary and 7d bucket as secondary")
    func selectsMostConstrainedPrimaryBucket() async {
        let json = """
        {
          "groups": [
            {
              "name": "Gemini Flash",
              "buckets": [
                {
                  "id": "flash-5h",
                  "window": "5h",
                  "remaining_fraction": 0.90,
                  "reset_time": "2026-12-08T18:00:00Z"
                },
                {
                  "id": "flash-7d",
                  "window": "7d",
                  "remaining_fraction": 0.70,
                  "reset_time": "2026-12-13T00:00:00Z"
                }
              ]
            },
            {
              "name": "Gemini Pro",
              "buckets": [
                {
                  "id": "pro-5h",
                  "window": "5h",
                  "remaining_fraction": 0.08,
                  "reset_time": "2026-12-08T17:00:00Z"
                }
              ]
            }
          ]
        }
        """

        let fs = makeFSWithAgy()
        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(json.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.primaryWindow?.id == "pro-5h")
        #expect(abs((snapshot.primaryWindow?.usedPercent ?? -1) - 92.0) < 0.001)
        #expect(snapshot.status == .critical)
        #expect(snapshot.secondaryWindow?.id == "flash-7d")
        #expect(abs((snapshot.secondaryWindow?.usedPercent ?? -1) - 30.0) < 0.001)
        #expect(snapshot.modelBreakdowns.count == 3)
    }

    @Test("Missing agy CLI returns unavailable and still attaches local brain stats")
    func missingCLIAttachesLocalBrainStats() async {
        let brainRoot = "/Users/tester/.gemini/antigravity/brain"
        let todayConv = "\(brainRoot)/conv-today"
        let weekConv = "\(brainRoot)/conv-week"
        let oldConv = "\(brainRoot)/conv-old"
        let transcript = "\(todayConv)/.system_generated/logs/transcript.jsonl"

        let transcriptContent = """
        {"role":"user","timestamp":"2026-12-08T14:30:00Z"}
        {"role":"assistant","model":"gemini-2.5-pro","usage":{"input_tokens":1200,"output_tokens":300,"cached_tokens":500}}
        """

        let fs = InMemoryFileSystem(
            homeDirectory: home,
            entries: [
                brainRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false),
                todayConv: .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-600), isDirectory: true, isExecutable: false),
                weekConv: .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-3 * 86_400), isDirectory: true, isExecutable: false),
                oldConv: .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-14 * 86_400), isDirectory: true, isExecutable: false),
                transcript: .init(data: Data(transcriptContent.utf8), modifiedAt: fixedNow.addingTimeInterval(-300), isDirectory: false, isExecutable: false)
            ]
        )

        let runner = MockProcessRunner { _, _, _ in
            Issue.record("ProcessRunner should not be invoked when agy binary is missing")
            return ProcessOutput(stdout: Data(), exitCode: 1)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.status == .unavailable(reason: "Install agy CLI"))
        #expect(snapshot.source == .localLogs)
        #expect(snapshot.localStats?.sessionsToday == 1)
        #expect(snapshot.localStats?.sessionsLast7Days == 2)
        #expect(snapshot.localStats?.totalTokensToday == 2_000)
        #expect(snapshot.localStats?.totalTokensLast7Days == 2_000)
        #expect(snapshot.localStats?.inputTokensLast7Days == 1_200)
        #expect(snapshot.localStats?.outputTokensLast7Days == 300)
        #expect(snapshot.localStats?.cachedTokensLast7Days == 500)
        #expect(snapshot.localStats?.lastActivityAt == fixedNow.addingTimeInterval(-300))
    }

    @Test("Unauthenticated CLI surfaces sign-in hint without invoking fallback command")
    func unauthenticatedCLISurfacesSignInHint() async {
        let brainRoot = "/Users/tester/.gemini/antigravity/brain"
        let todayConv = "\(brainRoot)/conv-1"
        let fs = makeFSWithAgy(extraEntries: [
            brainRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false),
            todayConv: .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-120), isDirectory: true, isExecutable: false)
        ])

        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(
                stdout: Data(),
                stderr: Data("Error: Not logged in. Please run `agy` to sign in.".utf8),
                exitCode: 1
            )
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(runner.invocations.count == 1)
        #expect(snapshot.status == .unauthenticated(hint: ProviderID.antigravity.signInHint))
        #expect(snapshot.source == .localLogs)
        #expect(snapshot.localStats?.sessionsToday == 1)
        #expect(snapshot.localStats?.sessionsLast7Days == 1)
    }

    @Test("Transient CLI timeout returns unavailable and preserves local brain stats")
    func transientTimeoutPreservesLocalStats() async {
        let brainRoot = "/Users/tester/.gemini/antigravity/brain"
        let todayConv = "\(brainRoot)/conv-active"
        let fs = makeFSWithAgy(extraEntries: [
            brainRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false),
            todayConv: .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-60), isDirectory: true, isExecutable: false)
        ])

        let runner = MockProcessRunner { _, _, _ in
            throw ProcessRunnerError.timedOut(8.0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.status.isUnavailable)
        #expect(snapshot.source == .localLogs)
        #expect(snapshot.localStats?.sessionsToday == 1)
    }

    @Test("Respects custom overrideCLIPath when resolving agy binary")
    func respectsOverrideCLIPath() async {
        let customPath = "/opt/custom/bin/agy-custom"
        let fs = InMemoryFileSystem(
            homeDirectory: home,
            entries: [
                customPath: .init(data: Data(), modifiedAt: fixedNow, isDirectory: false, isExecutable: true)
            ]
        )

        let json = """
        {"groups":[{"name":"Gemini","buckets":[{"id":"g5","window":"5h","remaining_fraction":0.5,"reset_time":"2026-12-08T18:00:00Z"}]}]}
        """
        let runner = MockProcessRunner { url, _, _ in
            #expect(url.path == customPath)
            return ProcessOutput(stdout: Data(json.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            overrideCLIPath: customPath,
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(runner.invocations.first?.executablePath == customPath)
        #expect(snapshot.source == .liveCLI)
        #expect(abs((snapshot.primaryWindow?.usedPercent ?? -1) - 50.0) < 0.001)
    }

    @Test("Clamps out-of-bounds fractions, guards numeric 0 sentinel, and attaches local brain stats to live snapshots")
    func clampsFractionsAndAttachesLocalStatsToLiveSnapshot() async {
        let brainRoot = "/Users/tester/.gemini/antigravity/brain"
        let convToday = "\(brainRoot)/conv-live-today"
        let fs = makeFSWithAgy(extraEntries: [
            brainRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false),
            convToday: .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-180), isDirectory: true, isExecutable: false)
        ])

        let json = """
        {
          "groups": [
            {
              "name": "Gemini Models",
              "buckets": [
                {
                  "id": "over-used-5h",
                  "window": "5h",
                  "remaining_fraction": -0.15,
                  "reset_time": 0
                },
                {
                  "id": "unused-7d",
                  "window": "7d",
                  "remaining_fraction": 1.25,
                  "reset_time": "1970-01-01T00:00:00Z"
                }
              ]
            }
          ]
        }
        """

        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(json.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.source == .liveCLI)
        #expect(snapshot.status == .critical)
        #expect(snapshot.primaryWindow?.usedPercent == 100.0)
        #expect(snapshot.primaryWindow?.resetsAt == nil)
        #expect(snapshot.secondaryWindow?.usedPercent == 0.0)
        #expect(snapshot.secondaryWindow?.resetsAt == nil)
        #expect(snapshot.localStats?.sessionsToday == 1)
        #expect(snapshot.localStats?.sessionsLast7Days == 1)

        // Ensure default zero-arg init compiles cleanly for UsageStore.
        let defaultProvider = AntigravityProvider()
        #expect(defaultProvider.id == .antigravity)
    }

    @Test("Detects antigravity-cli settings.json when agy binary is missing and no brain dirs exist")
    func detectsCLISettingsWhenBinaryMissing() async {
        let settingsPath = "/Users/tester/.gemini/antigravity-cli/settings.json"
        let fs = InMemoryFileSystem(
            homeDirectory: home,
            entries: [
                settingsPath: .init(data: Data("{}".utf8), modifiedAt: fixedNow, isDirectory: false, isExecutable: false)
            ]
        )

        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(), exitCode: 1)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)

        #expect(snapshot.status == .unavailable(reason: "Install agy CLI"))
        #expect(snapshot.source == .none)
        #expect(snapshot.localStats == nil)
        #expect(snapshot.statusMessage?.contains("settings detected") == true)
    }

    @Test("Evaluates dynamic overrideCLIPathProvider on each fetch and supports clearing back to auto-detect")
    func evaluatesDynamicOverrideCLIPathProviderAcrossFetches() async {
        let customPathA = "/opt/custom-a/bin/agy"
        let customPathB = "/opt/custom-b/bin/agy"
        let fs = makeFSWithAgy(extraEntries: [
            customPathA: .init(data: Data(), modifiedAt: fixedNow, isDirectory: false, isExecutable: true),
            customPathB: .init(data: Data(), modifiedAt: fixedNow, isDirectory: false, isExecutable: true)
        ])

        final class DynamicPathBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?
            init(_ initial: String?) { self.value = initial }
            func get() -> String? { lock.withLock { value } }
            func set(_ next: String?) { lock.withLock { value = next } }
        }

        let pathBox = DynamicPathBox(customPathA)
        let json = """
        {"groups":[{"name":"Gemini","buckets":[{"id":"g5","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-08T18:00:00Z"}]}]}
        """
        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(json.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            overrideCLIPathProvider: { pathBox.get() },
            homeDirectory: home
        )

        // First fetch uses customPathA
        let first = await provider.fetchSnapshot(now: fixedNow)
        #expect(first.source == .liveCLI)
        #expect(runner.invocations.last?.executablePath == customPathA)

        // Dynamic update switches to customPathB on next fetch
        pathBox.set(customPathB)
        let second = await provider.fetchSnapshot(now: fixedNow)
        #expect(second.source == .liveCLI)
        #expect(runner.invocations.last?.executablePath == customPathB)

        // Clearing override falls back to auto-detected ~/.local/bin/agy
        pathBox.set(nil)
        let third = await provider.fetchSnapshot(now: fixedNow)
        #expect(third.source == .liveCLI)
        #expect(runner.invocations.last?.executablePath == agyPath)
    }

    @Test("Buckets 90-day dailyActivity accurately while preserving strict today and 7d session counters")
    func bucketsNinetyDayDailyActivity() async {
        let brainRoot = "/Users/tester/.gemini/antigravity/brain"
        let todayA = "\(brainRoot)/conv-today-a"
        let todayB = "\(brainRoot)/conv-today-b"
        let threeDaysAgo = "\(brainRoot)/conv-3d"
        let twentyFiveDaysAgo = "\(brainRoot)/conv-25d"
        let ancient = "\(brainRoot)/conv-110d"

        let dateTodayA = fixedNow.addingTimeInterval(-1_800)
        let dateTodayB = fixedNow.addingTimeInterval(-300)
        let date3d = fixedNow.addingTimeInterval(-3 * 86_400)
        let date25d = fixedNow.addingTimeInterval(-25 * 86_400)
        let date110d = fixedNow.addingTimeInterval(-110 * 86_400)

        let isoFormatter = ISO8601DateFormatter()
        let tTodayA = """
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: dateTodayA))","model":"gemini-2.5-pro","usage":{"input_tokens":1000,"output_tokens":500}}
        """
        let tTodayB = """
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: dateTodayB))","model":"gemini-2.5-pro","usage":{"input_tokens":400,"output_tokens":100}}
        """
        let t25d = """
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: date25d))","model":"gemini-2.5-flash","usage":{"input_tokens":3000,"output_tokens":1000}}
        """

        let fs = makeFSWithAgy(extraEntries: [
            brainRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false),
            todayA: .init(data: Data(), modifiedAt: dateTodayA, isDirectory: true, isExecutable: false),
            "\(todayA)/.system_generated/logs/transcript.jsonl": .init(data: Data(tTodayA.utf8), modifiedAt: dateTodayA, isDirectory: false, isExecutable: false),
            todayB: .init(data: Data(), modifiedAt: dateTodayB, isDirectory: true, isExecutable: false),
            "\(todayB)/.system_generated/logs/transcript.jsonl": .init(data: Data(tTodayB.utf8), modifiedAt: dateTodayB, isDirectory: false, isExecutable: false),
            threeDaysAgo: .init(data: Data(), modifiedAt: date3d, isDirectory: true, isExecutable: false),
            twentyFiveDaysAgo: .init(data: Data(), modifiedAt: date25d, isDirectory: true, isExecutable: false),
            "\(twentyFiveDaysAgo)/.system_generated/logs/transcript.jsonl": .init(data: Data(t25d.utf8), modifiedAt: date25d, isDirectory: false, isExecutable: false),
            ancient: .init(data: Data(), modifiedAt: date110d, isDirectory: true, isExecutable: false)
        ])

        let json = """
        {"groups":[{"name":"Gemini","buckets":[{"id":"g5","window":"5h","remaining_fraction":0.8,"reset_time":"2026-12-08T18:00:00Z"}]}]}
        """
        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(json.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)
        let stats = snapshot.localStats

        // Today & 7d counters stay strictly scoped
        #expect(stats?.sessionsToday == 2)
        #expect(stats?.sessionsLast7Days == 3)
        #expect(stats?.totalTokensToday == 2_000)
        #expect(stats?.totalTokensLast7Days == 2_000)

        // Daily activity includes 25d ago, 3d ago, and merged today (excludes 110d ago)
        let daily = stats?.dailyActivity ?? []
        #expect(daily.count == 3)
        #expect(daily.allSatisfy { $0.provider == .antigravity })

        let calendar = Calendar.current
        let todayKey = DailyActivityPoint.dateKey(for: fixedNow, calendar: calendar)
        let key3d = DailyActivityPoint.dateKey(for: date3d, calendar: calendar)
        let key25d = DailyActivityPoint.dateKey(for: date25d, calendar: calendar)

        let todayPoint = daily.first { $0.id == todayKey }
        #expect(todayPoint?.sessions == 2)
        #expect(todayPoint?.tokens == 2_000)
        #expect(todayPoint?.requests == 2)

        let point3d = daily.first { $0.id == key3d }
        #expect(point3d?.sessions == 1)

        let point25d = daily.first { $0.id == key25d }
        #expect(point25d?.sessions == 1)
        #expect(point25d?.tokens == 4_000)
        #expect(point25d?.requests == 1)
    }

    @Test("Extracts topProjects from JSONL metadata and workspace headers, excludes internal paths, ranks and caps to 10")
    func extractsAndRanksTopProjects() async {
        let brainRoot = "/Users/tester/.gemini/antigravity/brain"
        var entries: [String: InMemoryFileSystem.Entry] = [
            brainRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false)
        ]

        // 2 conversations on "runway" (one via JSON cwd with trailing slash, one via Command Working Directory text)
        let runway1 = "\(brainRoot)/conv-runway-1"
        let runway2 = "\(brainRoot)/conv-runway-2"
        let runwayT1 = """
        {"type":"session","metadata":{"cwd":"/Users/tester/Documents/runway/"}}
        {"role":"assistant","usage":{"input_tokens":5000,"output_tokens":1000}}
        """
        let runwayT2 = """
        {"role":"system","content":"Active Workspaces:\\n- /Users/tester/Documents/runway\\nCommand Working Directory: /Users/tester/Documents/runway"}
        {"role":"assistant","usage":{"input_tokens":2000,"output_tokens":500}}
        """
        entries[runway1] = .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-3_600), isDirectory: true, isExecutable: false)
        entries["\(runway1)/.system_generated/logs/transcript.jsonl"] = .init(data: Data(runwayT1.utf8), modifiedAt: fixedNow.addingTimeInterval(-3_600), isDirectory: false, isExecutable: false)
        entries[runway2] = .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-600), isDirectory: true, isExecutable: false)
        entries["\(runway2)/.system_generated/logs/transcript.jsonl"] = .init(data: Data(runwayT2.utf8), modifiedAt: fixedNow.addingTimeInterval(-600), isDirectory: false, isExecutable: false)

        // Internal ~/.gemini path should be ignored
        let internalConv = "\(brainRoot)/conv-internal"
        let internalTranscript = """
        {"workspace_path":"/Users/tester/.gemini/antigravity/brain/conv-internal"}
        {"role":"assistant","usage":{"input_tokens":99999,"output_tokens":1}}
        """
        entries[internalConv] = .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-900), isDirectory: true, isExecutable: false)
        entries["\(internalConv)/.system_generated/logs/transcript.jsonl"] = .init(data: Data(internalTranscript.utf8), modifiedAt: fixedNow.addingTimeInterval(-900), isDirectory: false, isExecutable: false)

        // Add 11 more distinct projects so we verify capping at top 10
        for idx in 1...11 {
            let conv = "\(brainRoot)/conv-proj-\(idx)"
            let tokens = idx * 100
            let mod = fixedNow.addingTimeInterval(-Double(idx) * 86_400)
            let transcript = """
            {"workspacePath":"/Users/tester/Code/project-\(idx)"}
            {"role":"assistant","usage":{"input_tokens":\(tokens),"output_tokens":0}}
            """
            entries[conv] = .init(data: Data(), modifiedAt: mod, isDirectory: true, isExecutable: false)
            entries["\(conv)/.system_generated/logs/transcript.jsonl"] = .init(data: Data(transcript.utf8), modifiedAt: mod, isDirectory: false, isExecutable: false)
        }

        let fs = makeFSWithAgy(extraEntries: entries)
        let json = """
        {"groups":[{"name":"Gemini","buckets":[{"id":"g5","window":"5h","remaining_fraction":0.6,"reset_time":"2026-12-08T18:00:00Z"}]}]}
        """
        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(json.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)
        let projects = snapshot.localStats?.topProjects ?? []

        // Capped to top 10, internal ~/.gemini path excluded
        #expect(projects.count == 10)
        #expect(!projects.contains(where: { $0.path.contains(".gemini") }))

        // Top project is deduplicated "runway" with 2 sessions & 8,500 tokens
        #expect(projects.first?.name == "runway")
        #expect(projects.first?.path == "/Users/tester/Documents/runway")
        #expect(projects.first?.provider == .antigravity)
        #expect(projects.first?.sessions == 2)
        #expect(projects.first?.tokens == 8_500)
        #expect(projects.first?.lastActiveAt == fixedNow.addingTimeInterval(-600))

        // Second is project-11 (1,100 tokens)
        #expect(projects[1].name == "project-11")
        #expect(projects[1].tokens == 1_100)

        // Aggregator integration check
        let aggregated = UsageAnalyticsAggregator.aggregate(
            snapshots: [snapshot],
            timeRange: .thirtyDays,
            providerFilter: .antigravity,
            now: fixedNow
        )
        #expect(aggregated.mostEditedProjects.first?.name == "runway")
        #expect(aggregated.totalSessions >= 14)
        #expect(aggregated.activeDays >= 11)
    }
}

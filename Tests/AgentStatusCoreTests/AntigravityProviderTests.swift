import Foundation
import SQLite3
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
        #expect(snapshot.planName == "AI Ultra")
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

    @Test("Buckets 180-day dailyActivity and all-time totals while preserving strict today and 7d counters")
    func bucketsOneEightyDayDailyActivityAndAllTimeTotals() async {
        let brainRoot = "/Users/tester/.gemini/antigravity/brain"
        let todayA = "\(brainRoot)/conv-today-a"
        let todayB = "\(brainRoot)/conv-today-b"
        let threeDaysAgo = "\(brainRoot)/conv-3d"
        let twentyFiveDaysAgo = "\(brainRoot)/conv-25d"
        let oneHundredTenDaysAgo = "\(brainRoot)/conv-110d"
        let ancient = "\(brainRoot)/conv-200d"

        let dateTodayA = fixedNow.addingTimeInterval(-1_800)
        let dateTodayB = fixedNow.addingTimeInterval(-300)
        let date3d = fixedNow.addingTimeInterval(-3 * 86_400)
        let date25d = fixedNow.addingTimeInterval(-25 * 86_400)
        let date110d = fixedNow.addingTimeInterval(-110 * 86_400)
        let date200d = fixedNow.addingTimeInterval(-200 * 86_400)

        let isoFormatter = ISO8601DateFormatter()
        let tTodayA = """
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: dateTodayA))","model":"gemini-2.5-pro","usage":{"input_tokens":1000,"output_tokens":500,"cached_tokens":200,"cache_creation_input_tokens":100}}
        """
        let tTodayB = """
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: dateTodayB))","model":"gemini-2.5-pro","usage":{"input_tokens":400,"output_tokens":100}}
        """
        let t25d = """
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: date25d))","model":"gemini-2.5-flash","usage":{"input_tokens":3000,"output_tokens":1000,"cached_tokens":500,"cache_creation_input_tokens":250}}
        """
        let t110d = """
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: date110d))","model":"gemini-2.5-pro","usage":{"input_tokens":2000,"output_tokens":400}}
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
            oneHundredTenDaysAgo: .init(data: Data(), modifiedAt: date110d, isDirectory: true, isExecutable: false),
            "\(oneHundredTenDaysAgo)/.system_generated/logs/transcript.jsonl": .init(data: Data(t110d.utf8), modifiedAt: date110d, isDirectory: false, isExecutable: false),
            ancient: .init(data: Data(), modifiedAt: date200d, isDirectory: true, isExecutable: false)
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
        #expect(stats?.totalTokensToday == 2_300)
        #expect(stats?.totalTokensLast7Days == 2_300)
        #expect(stats?.inputTokensLast7Days == 1_400)
        #expect(stats?.outputTokensLast7Days == 600)
        #expect(stats?.cachedTokensLast7Days == 200)
        #expect(stats?.cacheWriteTokensLast7Days == 100)

        // 180d all-time counters include 25d & 110d sessions (exclude 200d)
        #expect(stats?.totalSessionsAllTime == 5)
        #expect(stats?.totalInputTokensAllTime == 6_400)
        #expect(stats?.totalOutputTokensAllTime == 2_000)
        #expect(stats?.totalCacheReadTokensAllTime == 700)
        #expect(stats?.totalCacheWriteTokensAllTime == 350)

        // Daily activity includes 110d, 25d, 3d, and merged today (excludes 200d)
        let daily = stats?.dailyActivity ?? []
        #expect(daily.count == 4)
        #expect(daily.allSatisfy { $0.provider == .antigravity })

        let calendar = Calendar.current
        let todayKey = DailyActivityPoint.dateKey(for: fixedNow, calendar: calendar)
        let key3d = DailyActivityPoint.dateKey(for: date3d, calendar: calendar)
        let key25d = DailyActivityPoint.dateKey(for: date25d, calendar: calendar)
        let key110d = DailyActivityPoint.dateKey(for: date110d, calendar: calendar)

        let todayPoint = daily.first { $0.id == todayKey }
        #expect(todayPoint?.sessions == 2)
        #expect(todayPoint?.tokens == 2_300)
        #expect(todayPoint?.requests == 2)
        #expect(todayPoint?.inputTokens == 1_400)
        #expect(todayPoint?.outputTokens == 600)
        #expect(todayPoint?.cacheReadTokens == 200)
        #expect(todayPoint?.cacheWriteTokens == 100)
        #expect(todayPoint?.modelTokens["gemini-2.5-pro"] == 2_300)

        #expect(daily.first { $0.id == key3d }?.sessions == 1)

        let point25d = daily.first { $0.id == key25d }
        #expect(point25d?.tokens == 4_750)
        #expect(point25d?.inputTokens == 3_000)
        #expect(point25d?.outputTokens == 1_000)
        #expect(point25d?.cacheReadTokens == 500)
        #expect(point25d?.cacheWriteTokens == 250)
        #expect(point25d?.modelTokens["gemini-2.5-flash"] == 4_750)

        let point110d = daily.first { $0.id == key110d }
        #expect(point110d?.tokens == 2_400)
        #expect(point110d?.inputTokens == 2_000)
        #expect(point110d?.outputTokens == 400)
        #expect(point110d?.modelTokens["gemini-2.5-pro"] == 2_400)

        // Verify strict monotonic windowing through UsageAnalyticsAggregator (7D < 30D < 180D)
        let agg7 = UsageAnalyticsAggregator.aggregate(snapshots: [snapshot], timeRange: .sevenDays, providerFilter: .antigravity, now: fixedNow, calendar: calendar)
        let agg30 = UsageAnalyticsAggregator.aggregate(snapshots: [snapshot], timeRange: .thirtyDays, providerFilter: .antigravity, now: fixedNow, calendar: calendar)
        let agg180 = UsageAnalyticsAggregator.aggregate(snapshots: [snapshot], timeRange: .oneEightyDays, providerFilter: .antigravity, now: fixedNow, calendar: calendar)
        #expect(agg7.totalTokens == 2_300)
        #expect(agg30.totalTokens == 7_050)
        #expect(agg180.totalTokens == 9_450)
        #expect(agg7.totalTokens < agg30.totalTokens && agg30.totalTokens < agg180.totalTokens)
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

        // Internal ~/.gemini path and generic root ~/Documents should be ignored
        let internalConv = "\(brainRoot)/conv-internal"
        let internalTranscript = """
        {"workspace_path":"/Users/tester/.gemini/antigravity/brain/conv-internal"}
        {"role":"assistant","usage":{"input_tokens":99999,"output_tokens":1}}
        """
        entries[internalConv] = .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-900), isDirectory: true, isExecutable: false)
        entries["\(internalConv)/.system_generated/logs/transcript.jsonl"] = .init(data: Data(internalTranscript.utf8), modifiedAt: fixedNow.addingTimeInterval(-900), isDirectory: false, isExecutable: false)

        let genericRootConv = "\(brainRoot)/conv-generic-root"
        let genericRootTranscript = """
        {"cwd":"/Users/tester/Documents"}
        {"role":"assistant","usage":{"input_tokens":50000,"output_tokens":0}}
        """
        entries[genericRootConv] = .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-950), isDirectory: true, isExecutable: false)
        entries["\(genericRootConv)/.system_generated/logs/transcript.jsonl"] = .init(data: Data(genericRootTranscript.utf8), modifiedAt: fixedNow.addingTimeInterval(-950), isDirectory: false, isExecutable: false)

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

        // Capped to top 10, internal ~/.gemini and generic ~/Documents excluded
        #expect(projects.count == 10)
        #expect(!projects.contains(where: { $0.path.contains(".gemini") }))
        #expect(!projects.contains(where: { $0.path == "/Users/tester/Documents" }))

        // Top project is deduplicated "runway" with 2 sessions & 8,500 tokens
        #expect(projects.first?.name == "runway")
        #expect(projects.first?.path == "/Users/tester/Documents/runway")
        #expect(projects.first?.provider == .antigravity)
        #expect(projects.first?.sessions == 2)
        #expect(projects.first?.tokens == 8_500)
        #expect(projects.first?.lastActiveAt == fixedNow.addingTimeInterval(-600))

        // DailyActivityPoint records per-day projectSessions (excluding internal & generic roots)
        let todayKey = DailyActivityPoint.dateKey(for: fixedNow)
        let todayActivity = snapshot.localStats?.dailyActivity.first { $0.id == todayKey }
        #expect(todayActivity?.projectSessions["/Users/tester/Documents/runway"] == 2)
        #expect(todayActivity?.projectSessions["/Users/tester/Documents"] == nil)

        // Second is project-11 (1 session, highest tie-break tokens: 1,100)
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

    @Test("Computes longestSessionSeconds from transcript span and buckets hourlyActivity with dir fallback")
    func computesLongestSessionAndHourlyActivity() async {
        let brainRoot = "/Users/tester/.gemini/antigravity/brain"
        let calendar = Calendar.current
        let isoFormatter = ISO8601DateFormatter()

        // Session 1: 3h 30m span (12,600s) with 3 events at hour1
        let s1Start = fixedNow.addingTimeInterval(-5 * 3_600)
        let s1Mid = s1Start.addingTimeInterval(3_600)
        let s1End = s1Start.addingTimeInterval(3 * 3_600 + 30 * 60) // 12,600s span
        let conv1 = "\(brainRoot)/conv-long"
        let t1 = """
        {"role":"user","timestamp":"\(isoFormatter.string(from: s1Start))"}
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: s1Mid))","usage":{"input_tokens":500,"output_tokens":100}}
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: s1End))","usage":{"input_tokens":700,"output_tokens":200}}
        """

        // Session 2: shorter 20m span (1,200s) with 2 events at s1End's hour so s1End's hour becomes the peak hour
        let s2Start = s1End.addingTimeInterval(60)
        let s2End = s1End.addingTimeInterval(1_260) // 1,200s span
        let conv2 = "\(brainRoot)/conv-short"
        let t2 = """
        {"role":"user","timestamp":"\(isoFormatter.string(from: s2Start))"}
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: s2End))","usage":{"input_tokens":300,"output_tokens":50}}
        """

        // Session 3: no transcript file -> falls back to brain dir modification hour
        let s3Mod = fixedNow.addingTimeInterval(-2 * 86_400)
        let conv3 = "\(brainRoot)/conv-dir-only"

        // Session 4: implausible 45-day timestamp span -> ignored by plausibility guard
        let s4Start = fixedNow.addingTimeInterval(-50 * 86_400)
        let s4End = fixedNow.addingTimeInterval(-5 * 86_400)
        let conv4 = "\(brainRoot)/conv-corrupt-span"
        let t4 = """
        {"role":"user","timestamp":"\(isoFormatter.string(from: s4Start))"}
        {"role":"assistant","timestamp":"\(isoFormatter.string(from: s4End))"}
        """

        let fs = makeFSWithAgy(extraEntries: [
            brainRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false),
            conv1: .init(data: Data(), modifiedAt: s1End, isDirectory: true, isExecutable: false),
            "\(conv1)/.system_generated/logs/transcript.jsonl": .init(data: Data(t1.utf8), modifiedAt: s1End, isDirectory: false, isExecutable: false),
            conv2: .init(data: Data(), modifiedAt: s2End, isDirectory: true, isExecutable: false),
            "\(conv2)/.system_generated/logs/transcript.jsonl": .init(data: Data(t2.utf8), modifiedAt: s2End, isDirectory: false, isExecutable: false),
            conv3: .init(data: Data(), modifiedAt: s3Mod, isDirectory: true, isExecutable: false),
            conv4: .init(data: Data(), modifiedAt: s4End, isDirectory: true, isExecutable: false),
            "\(conv4)/.system_generated/logs/transcript.jsonl": .init(data: Data(t4.utf8), modifiedAt: s4End, isDirectory: false, isExecutable: false)
        ])

        let json = """
        {"groups":[{"name":"Gemini","buckets":[{"id":"g5","window":"5h","remaining_fraction":0.5,"reset_time":"2026-12-08T18:00:00Z"}]}]}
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

        #expect(stats?.longestSessionSeconds == 12_600)
        #expect(stats?.totalSessionsAllTime == 4)

        let peakHourExpected = calendar.component(.hour, from: s1End)
        let dirFallbackHour = calendar.component(.hour, from: s3Mod)
        #expect((stats?.hourlyActivity[peakHourExpected] ?? 0) >= 2)
        #expect((stats?.hourlyActivity[dirFallbackHour] ?? 0) >= 1)

        // Verify UsageAnalyticsAggregator picks up longestSessionSeconds & peakHour
        let aggregated = UsageAnalyticsAggregator.aggregate(
            snapshots: [snapshot],
            timeRange: .oneEightyDays,
            providerFilter: .antigravity,
            now: fixedNow,
            calendar: calendar
        )
        #expect(aggregated.longestSessionSeconds == 12_600)
        #expect(aggregated.peakHour != nil)
    }

    @Test("Normalizes Antigravity tier slugs and prioritizes userTier over legacy planInfo")
    func normalizesPlanTiersAndPrioritizesUserTier() async {
        #expect(AntigravityProvider.normalizePlanName("g1-ultra-tier") == "AI Ultra")
        #expect(AntigravityProvider.normalizePlanName("google_ai_ultra") == "AI Ultra")
        #expect(AntigravityProvider.normalizePlanName("ai_ultra") == "AI Ultra")
        #expect(AntigravityProvider.normalizePlanName("Google AI Ultra") == "AI Ultra")
        #expect(AntigravityProvider.normalizePlanName("google_ai_ultra_20x") == "AI Ultra (20x)")
        #expect(AntigravityProvider.normalizePlanName("ultra_5x") == "AI Ultra (5x)")
        #expect(AntigravityProvider.normalizePlanName("g1-pro-tier") == "AI Pro")
        #expect(AntigravityProvider.normalizePlanName("pro") == "AI Pro")
        #expect(AntigravityProvider.normalizePlanName("g1-standard-tier") == "Free")
        #expect(AntigravityProvider.normalizePlanName("g1-free-tier") == "Free")

        // userTier must win over legacy planStatus.planInfo ("Pro")
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "data": {
              "planStatus": {
                "planInfo": {
                  "planName": "Pro"
                }
              },
              "userTier": {
                "id": "g1-ultra-tier",
                "name": "Google AI Ultra"
              },
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "remaining_fraction": 0.66,
                      "reset_time": "2026-12-08T18:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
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
        #expect(snapshot.planName == "AI Ultra")
    }

    @Test("Boot-cached tier and account probe reads language_server.log and cli log only once across fetches")
    func bootCachesLocalTierAndAccountProbeOncePerSession() async {
        let langServerLog = "/Users/tester/Library/Logs/Antigravity/language_server.log"
        let cliLog = "/Users/tester/.gemini/antigravity-cli/log/cli-20261207_182831.log"

        let logContent = """
        I1207 17:05:20.862 [AuthProvider] SetUserTier called with userTier: "", tierDisplayName: ""
        I1207 17:06:10.120 [AuthProvider] SetUserTier called with userTier: "g1-ultra-tier", tierDisplayName: "Google AI Ultra"
        """
        let cliLogContent = """
        I1207 18:28:32.007 server_oauth.go:221] applyAuthResult: email=ultra@antigravity.google, authMethod=consumer, quotaProject=
        """

        final class CountingFileSystem: FileSystemReading, @unchecked Sendable {
            private let base: InMemoryFileSystem
            private let lock = NSLock()
            private var counts: [String: Int] = [:]

            init(base: InMemoryFileSystem) { self.base = base }
            var homeDirectory: URL { base.homeDirectory }

            func readCount(for path: String) -> Int {
                let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
                return lock.withLock { counts[normalized] ?? 0 }
            }

            func readData(at url: URL) throws -> Data {
                let normalized = url.standardizedFileURL.path
                lock.withLock { counts[normalized, default: 0] += 1 }
                return try base.readData(at: url)
            }

            func listFiles(under url: URL, matchingExtension ext: String?, modifiedSince: Date?, maxFiles: Int) -> [URL] {
                base.listFiles(under: url, matchingExtension: ext, modifiedSince: modifiedSince, maxFiles: maxFiles)
            }
            func listDirectories(under url: URL, modifiedSince: Date?, maxDirectories: Int) -> [URL] {
                base.listDirectories(under: url, modifiedSince: modifiedSince, maxDirectories: maxDirectories)
            }
            func fileExists(at url: URL) -> Bool { base.fileExists(at: url) }
            func isExecutableFile(at url: URL) -> Bool { base.isExecutableFile(at: url) }
            func modificationDate(at url: URL) -> Date? { base.modificationDate(at: url) }
        }

        let baseFS = makeFSWithAgy(extraEntries: [
            langServerLog: .init(data: Data(logContent.utf8), modifiedAt: fixedNow, isDirectory: false, isExecutable: false),
            cliLog: .init(data: Data(cliLogContent.utf8), modifiedAt: fixedNow, isDirectory: false, isExecutable: false)
        ])
        let countingFS = CountingFileSystem(base: baseFS)

        // Exact real-world `agy usage --json` structure (no top-level plan field)
        let realAgyJSON = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.70,
                      "reset_time": "2026-12-13T00:51:55Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 0.66,
                      "reset_time": "2026-12-08T18:41:18Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.75,
                      "reset_time": "2026-12-13T00:47:50Z"
                    },
                    {
                      "id": "3p-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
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

        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(realAgyJSON.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: countingFS,
            cliResolver: CLIPathResolver(fileSystem: countingFS, environmentPATH: ""),
            homeDirectory: home
        )

        // Fetch 3 times consecutively
        let s1 = await provider.fetchSnapshot(now: fixedNow)
        let s2 = await provider.fetchSnapshot(now: fixedNow.addingTimeInterval(60))
        let s3 = await provider.fetchSnapshot(now: fixedNow.addingTimeInterval(120))

        for snapshot in [s1, s2, s3] {
            #expect(snapshot.source == .liveCLI)
            #expect(snapshot.planName == "AI Ultra")
            #expect(snapshot.accountIdentifier == "ultra@antigravity.google")
            #expect(snapshot.primaryWindow?.id == "gemini-5h")
            #expect(snapshot.secondaryWindow?.id == "gemini-weekly")
            #expect(snapshot.modelBreakdowns.count == 4)
        }

        // Boot probe ran strictly ONCE across all 3 fetches
        #expect(countingFS.readCount(for: langServerLog) == 1)
        #expect(countingFS.readCount(for: cliLog) == 1)
    }

    @Test("Boot-cached settings.json tier fallback resolves Ultra when CLI output omits plan")
    func bootCachedSettingsJSONResolvesPlan() async {
        let settingsPath = "/Users/tester/.gemini/antigravity-cli/settings.json"
        let settingsJSON = """
        {
          "model": "Gemini 4 Neon (High)",
          "tier": "google_ai_ultra"
        }
        """

        let fs = makeFSWithAgy(extraEntries: [
            settingsPath: .init(data: Data(settingsJSON.utf8), modifiedAt: fixedNow, isDirectory: false, isExecutable: false)
        ])
        let agyJSON = """
        {"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.8,"reset_time":"2026-12-08T18:00:00Z"}]}]}
        """
        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(agyJSON.utf8), exitCode: 0)
        }

        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)
        #expect(snapshot.planName == "AI Ultra")
    }

    @Test("Counts real flat transcript tokens across desktop and CLI brains, including >64KB transcripts")
    func countsRealFlatTranscriptTokensAcrossBothBrains() async {
        // Shape copied from real ~/.gemini/antigravity{,-cli}/brain/*/.system_generated/logs/transcript.jsonl:
        // token fields are flat on PLANNER_RESPONSE steps, not nested under `usage`.
        let desktopRoot = "/Users/tester/.gemini/antigravity/brain"
        let cliRoot = "/Users/tester/.gemini/antigravity-cli/brain"
        let desktopConv = "\(desktopRoot)/desk-1"
        let cliConv = "\(cliRoot)/cli-1"
        let padding = String(repeating: "x", count: 70_000)

        let desktopTranscript = """
        {"step_index":0,"type":"USER_INPUT","created_at":"2026-12-08T14:00:00Z","content":"hi"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-12-08T14:00:05Z","model":"gemini-4-neon-high","input_tokens":1000,"cache_read_tokens":0,"output_tokens":100}
        {"step_index":2,"source":"MODEL","type":"GENERIC","created_at":"2026-12-08T14:00:06Z","content":"\(padding)"}
        {"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-12-08T14:00:10Z","model":"gemini-4-neon-high","input_tokens":200,"cache_read_tokens":1000,"output_tokens":50}
        """
        let cliTranscript = """
        {"step_index":0,"type":"USER_INPUT","created_at":"2026-12-08T14:30:00Z","content":"hey"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","created_at":"2026-12-08T14:30:05Z","model":"gemini-4-hydrogen-high","input_tokens":300,"cache_read_tokens":0,"output_tokens":30}
        """

        let fs = InMemoryFileSystem(
            homeDirectory: home,
            entries: [
                desktopRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false),
                cliRoot: .init(data: Data(), modifiedAt: fixedNow, isDirectory: true, isExecutable: false),
                desktopConv: .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-3_600), isDirectory: true, isExecutable: false),
                cliConv: .init(data: Data(), modifiedAt: fixedNow.addingTimeInterval(-1_800), isDirectory: true, isExecutable: false),
                "\(desktopConv)/.system_generated/logs/transcript.jsonl": .init(data: Data(desktopTranscript.utf8), modifiedAt: fixedNow.addingTimeInterval(-3_590), isDirectory: false, isExecutable: false),
                "\(cliConv)/.system_generated/logs/transcript.jsonl": .init(data: Data(cliTranscript.utf8), modifiedAt: fixedNow.addingTimeInterval(-1_795), isDirectory: false, isExecutable: false)
            ]
        )
        let provider = AntigravityProvider(
            processRunner: MockProcessRunner { _, _, _ in ProcessOutput(stdout: Data(), exitCode: 1) },
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let stats = await provider.fetchSnapshot(now: fixedNow).localStats
        // 1100 + 1250 (desktop, first line sits before the 64KB tail) + 330 (CLI)
        #expect(stats?.totalTokensLast7Days == 2_680)
        #expect(stats?.inputTokensLast7Days == 1_500)
        #expect(stats?.outputTokensLast7Days == 180)
        #expect(stats?.cachedTokensLast7Days == 1_000)
        #expect(stats?.sessionsLast7Days == 2)
        #expect(stats?.perModel.first?.name == "gemini-4-neon-high")
        #expect(stats?.perModel.first?.requestCount == 2)
        #expect(stats?.dailyActivity.reduce(0) { $0 + $1.requests } == 3)
    }

    @Test("Reads conversation workspaces from conversation_summaries.db")
    func readsWorkspaceURIsFromSummariesDatabase() throws {
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: dbURL) }
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        let sql = """
        CREATE TABLE conversation_summaries (conversation_id text, workspace_uris text NOT NULL);
        INSERT INTO conversation_summaries VALUES ('a', '["file:///Users/tester/Documents/My%20App"]');
        INSERT INTO conversation_summaries VALUES ('b', '');
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let map = AntigravityProvider.loadWorkspaceURIs(databaseURL: dbURL)
        #expect(map == ["a": "file:///Users/tester/Documents/My%20App"])
        #expect(AntigravityProvider.loadWorkspaceURIs(databaseURL: URL(fileURLWithPath: "/nonexistent.db")).isEmpty)
    }

    @Test("Valid usage JSON wins over transient 'not logged in' log chatter on stderr")
    func validJSONWinsOverTransientAuthChatter() async {
        // Real agy startup logs this before OAuth finishes loading, then authenticates fine.
        let stderr = "W1208 cache.go:269] Cache(userInfo): Singleflight refresh failed: error getting token source: You are not logged into Antigravity."
        let json = #"{"groups":[{"name":"Gemini Models","buckets":[{"id":"g-5h","window":"5h","remaining_fraction":0.75}]}]}"#
        let fs = makeFSWithAgy()
        let runner = MockProcessRunner { _, _, _ in
            ProcessOutput(stdout: Data(json.utf8), stderr: Data(stderr.utf8), exitCode: 0)
        }
        let provider = AntigravityProvider(
            processRunner: runner,
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)
        #expect(snapshot.source == .liveCLI)
        #expect(abs((snapshot.primaryWindow?.usedPercent ?? -1) - 25.0) < 0.001)
    }

    @Test("Parses real agy usage --json payload (no plan field; weekly is the binding limit)")
    func parsesRealAgyUsagePayload() async {
        // Verbatim shape of `agy usage --json` captured 2026-12-08 (the "response" text and descriptions trimmed).
        let json = #"""
        {"conversation_id":"","status":"SUCCESS","response":"","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"","groups":[{"name":"Gemini Models","description":"","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.07911641895771027,"reset_time":"2026-12-13T00:51:55Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"2026-12-09T04:07:33Z"}]},{"name":"Claude and GPT models","description":"","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.7502696514129639,"reset_time":"2026-12-13T00:47:50Z"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
        """#
        let fs = makeFSWithAgy()
        let provider = AntigravityProvider(
            processRunner: MockProcessRunner { _, _, _ in ProcessOutput(stdout: Data(json.utf8), exitCode: 0) },
            fileSystem: fs,
            cliResolver: CLIPathResolver(fileSystem: fs, environmentPATH: ""),
            homeDirectory: home
        )

        let snapshot = await provider.fetchSnapshot(now: fixedNow)
        #expect(snapshot.source == .liveCLI)
        #expect(snapshot.primaryWindow?.id == "gemini-5h")
        #expect(snapshot.primaryWindow?.label == "5-Hour Session")
        #expect(snapshot.primaryWindow?.usedPercent == 0)
        #expect(snapshot.secondaryWindow?.id == "gemini-weekly")
        #expect(snapshot.secondaryWindow?.label == "7-Day Weekly")
        #expect(abs((snapshot.headlineUsedPercent ?? -1) - 92.088) < 0.01)
        #expect(snapshot.status == .critical)
        #expect(snapshot.planName == nil) // agy exposes no tier anywhere
        #expect(snapshot.modelBreakdowns.count == 4)
        #expect(snapshot.modelBreakdowns.first { $0.id == "3p-5h" }?.resetsAt == nil) // 1970 sentinel
    }
}

import Foundation
import Testing
@testable import AgentStatusCore

@Suite("UsageFormatters & Models")
struct UsageFormattersTests {
    @Test("Percentage formatting supports used and remaining modes with clamping")
    func percentageFormatting() {
        #expect(UsageFormatters.formatPercent(usedPercent: 64.0, mode: .used) == "64%")
        #expect(UsageFormatters.formatPercent(usedPercent: 64.0, mode: .used, includeSuffix: true) == "64% used")
        #expect(UsageFormatters.formatPercent(usedPercent: 64.0, mode: .remaining) == "36%")
        #expect(UsageFormatters.formatPercent(usedPercent: 64.0, mode: .remaining, includeSuffix: true) == "36% left")

        #expect(UsageFormatters.formatPercent(usedPercent: -15.0, mode: .used) == "0%")
        #expect(UsageFormatters.formatPercent(usedPercent: 125.0, mode: .used) == "100%")
        #expect(UsageFormatters.formatPercent(usedPercent: 125.0, mode: .remaining) == "0%")
    }

    @Test("Reset countdown handles nil, soon, minutes, hours, and days")
    func resetCountdowns() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        #expect(UsageFormatters.formatResetCountdown(to: nil, now: now) == nil)
        #expect(UsageFormatters.formatResetCountdown(to: now.addingTimeInterval(-30), now: now) == "Resetting soon")
        #expect(UsageFormatters.formatResetCountdown(to: now.addingTimeInterval(45), now: now) == "Resetting soon")
        #expect(UsageFormatters.formatResetCountdown(to: now.addingTimeInterval(18 * 60), now: now) == "Resets in 18m")
        #expect(UsageFormatters.formatResetCountdown(to: now.addingTimeInterval(2 * 3_600), now: now) == "Resets in 2h")
        #expect(UsageFormatters.formatResetCountdown(to: now.addingTimeInterval(2 * 3_600 + 14 * 60), now: now) == "Resets in 2h 14m")
        #expect(UsageFormatters.formatResetCountdown(to: now.addingTimeInterval(3 * 86_400), now: now) == "Resets in 3d")
        #expect(UsageFormatters.formatResetCountdown(to: now.addingTimeInterval(3 * 86_400 + 4 * 3_600), now: now) == "Resets in 3d 4h")
    }

    @Test("Relative updated formatting covers never, just now, seconds, minutes, hours, days")
    func relativeUpdatedFormatting() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        #expect(UsageFormatters.formatRelativeUpdated(from: nil, now: now) == "Never")
        #expect(UsageFormatters.formatRelativeUpdated(from: now.addingTimeInterval(-4), now: now) == "Just now")
        #expect(UsageFormatters.formatRelativeUpdated(from: now.addingTimeInterval(-25), now: now) == "25s ago")
        #expect(UsageFormatters.formatRelativeUpdated(from: now.addingTimeInterval(-125), now: now) == "2m ago")
        #expect(UsageFormatters.formatRelativeUpdated(from: now.addingTimeInterval(-3 * 3_600), now: now) == "3h ago")
        #expect(UsageFormatters.formatRelativeUpdated(from: now.addingTimeInterval(-2 * 86_400), now: now) == "2d ago")
    }

    @Test("Token count formatting scales cleanly across units")
    func tokenCountFormatting() {
        #expect(UsageFormatters.formatTokenCount(-5) == "0")
        #expect(UsageFormatters.formatTokenCount(0) == "0")
        #expect(UsageFormatters.formatTokenCount(842) == "842")
        #expect(UsageFormatters.formatTokenCount(1_500) == "1.5K")
        #expect(UsageFormatters.formatTokenCount(12_000) == "12K")
        #expect(UsageFormatters.formatTokenCount(150_400) == "150K")
        #expect(UsageFormatters.formatTokenCount(1_400_000) == "1.4M")
        #expect(UsageFormatters.formatTokenCount(2_500_000_000) == "2.5B")
    }

    @Test("Compact menu bar text formats glyphs, percentages, and dashes")
    func compactMenuBarText() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let snapshots = [
            ProviderUsageSnapshot(
                provider: .antigravity,
                status: .healthy,
                source: .liveCLI,
                primaryWindow: UsageWindow(id: "a", label: "5h", usedPercent: 42),
                fetchedAt: now
            ),
            ProviderUsageSnapshot(
                provider: .codex,
                status: .unavailable(reason: "offline"),
                source: .none,
                fetchedAt: now
            ),
            ProviderUsageSnapshot(
                provider: .claude,
                status: .warning,
                source: .liveAPI,
                primaryWindow: UsageWindow(id: "c", label: "5h", usedPercent: 82),
                fetchedAt: now
            )
        ]

        #expect(UsageFormatters.compactMenuBarText(snapshots: snapshots, mode: .used) == "A 42 · X – · C 82")
        #expect(UsageFormatters.compactMenuBarText(snapshots: snapshots, mode: .remaining) == "A 58 · X – · C 18")

        let a11y = UsageFormatters.accessibilityMenuBarSummary(snapshots: snapshots, mode: .used)
        #expect(a11y == "Runway: Antigravity 42% used, Codex unavailable, Claude 82% used")
    }

    @Test("Clipboard summaries include windows, reset times, and status notes")
    func clipboardSummaries() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let claude = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            planName: "Max",
            primaryWindow: UsageWindow(
                id: "five_hour",
                label: "5-Hour Session",
                usedPercent: 33,
                resetsAt: now.addingTimeInterval(2 * 3_600 + 15 * 60)
            ),
            localStats: LocalUsageStats(sessionsToday: 4, totalTokensToday: 250_000),
            fetchedAt: now
        )

        let single = UsageFormatters.providerClipboardSummary(claude, mode: .used, now: now)
        #expect(single.contains("Claude (Max) [Live Quota]"))
        #expect(single.contains("5-Hour Session: 33% used · Resets in 2h 15m"))
        #expect(single.contains("Local today: 250K tokens · 4 sessions"))

        let unauth = ProviderUsageSnapshot(
            provider: .codex,
            status: .unauthenticated(hint: ProviderID.codex.signInHint),
            source: .none,
            fetchedAt: now
        )
        let all = UsageFormatters.allProvidersClipboardSummary([claude, unauth], mode: .remaining, now: now)
        #expect(all.contains("Runway Usage Summary (Just now)"))
        #expect(all.contains("67% left"))
        #expect(all.contains("Not signed in (Run `codex login` to sign in)"))
    }

    @Test("UsageModels classify severity, clamp percents, and sanitize 1970 sentinel reset dates")
    func modelsInvariants() {
        #expect(ProviderStatus.classify(usedPercent: 74.9) == .healthy)
        #expect(ProviderStatus.classify(usedPercent: 75.0) == .warning)
        #expect(ProviderStatus.classify(usedPercent: 89.9) == .warning)
        #expect(ProviderStatus.classify(usedPercent: 90.0) == .critical)
        #expect(ProviderStatus.classify(usedPercent: 10.0, isLimitReached: true) == .critical)

        let epochSentinel = Date(timeIntervalSince1970: 0)
        let window = UsageWindow(
            id: "w1",
            label: "5h",
            usedPercent: 112.5,
            resetsAt: epochSentinel
        )
        #expect(window.usedPercent == 100.0)
        #expect(window.remainingPercent == 0.0)
        #expect(window.resetsAt == nil)

        let breakdown = ModelBreakdown(
            id: "m1",
            name: "Sonnet",
            usedPercent: -5.0,
            resetsAt: epochSentinel,
            inputTokens: 1_000,
            outputTokens: 250,
            cachedTokens: 500
        )
        #expect(breakdown.usedPercent == 0.0)
        #expect(breakdown.remainingPercent == 100.0)
        #expect(breakdown.resetsAt == nil)
        #expect(breakdown.totalTokens == 1_750)
    }

    @Test("CLIPathResolver honors override path and searches ~/.local/bin")
    func cliPathResolver() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let fakeFS = InMemoryExecutableFS(
            homeDirectory: home,
            executables: [
                "/Users/tester/.local/bin/agy",
                "/custom/bin/agy-custom"
            ]
        )
        let resolver = CLIPathResolver(fileSystem: fakeFS, environmentPATH: "/usr/bin:/bin")

        #expect(resolver.resolve(executableName: "agy")?.path == "/Users/tester/.local/bin/agy")
        #expect(
            resolver.resolve(executableName: "agy", overridePath: "/custom/bin/agy-custom")?.path
                == "/custom/bin/agy-custom"
        )
        #expect(resolver.resolve(executableName: "missing") == nil)
    }
}

private struct InMemoryExecutableFS: FileSystemReading {
    let homeDirectory: URL
    let executables: Set<String>

    func readData(at url: URL) throws -> Data { Data() }
    func listFiles(under url: URL, matchingExtension ext: String?, modifiedSince: Date?, maxFiles: Int) -> [URL] { [] }
    func fileExists(at url: URL) -> Bool { executables.contains(url.path) }
    func isExecutableFile(at url: URL) -> Bool { executables.contains(url.path) }
    func modificationDate(at url: URL) -> Date? { nil }
}

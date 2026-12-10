import Foundation
import Testing
@testable import AgentStatusCore

private final class ScriptedProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    private let lock = NSLock()
    private var responses: [(Date) -> ProviderUsageSnapshot]
    private var callCount: Int = 0

    init(id: ProviderID, responses: [(Date) -> ProviderUsageSnapshot]) {
        self.id = id
        self.responses = responses
    }

    var invocations: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCount
    }

    func fetchSnapshot(now: Date) async -> ProviderUsageSnapshot {
        let handler: (Date) -> ProviderUsageSnapshot = {
            lock.lock()
            defer { lock.unlock() }
            let idx = min(callCount, max(0, responses.count - 1))
            callCount += 1
            return responses[idx]
        }()
        return handler(now)
    }
}

/// Blocks until `release()` so a test can observe the store mid-refresh.
private final class GatedProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    private let gate = AsyncStream<Void>.makeStream()
    init(id: ProviderID) { self.id = id }
    func release() { gate.continuation.yield(); gate.continuation.finish() }
    func fetchSnapshot(now: Date) async -> ProviderUsageSnapshot {
        for await _ in gate.stream { break }
        return ProviderUsageSnapshot(provider: id, status: .healthy, source: .liveCLI, fetchedAt: now)
    }
}

private final class ScriptedActiveAgentMonitor: ActiveAgentMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: ActiveAgentSnapshot
    private var callCount: Int = 0

    init(snapshot: ActiveAgentSnapshot) {
        self.snapshot = snapshot
    }

    var invocations: Int {
        lock.lock()
        defer { lock.unlock() }
        return callCount
    }

    func setSnapshot(_ next: ActiveAgentSnapshot) {
        lock.lock()
        snapshot = next
        lock.unlock()
    }

    func sampleActiveAgents(now: Date) async -> ActiveAgentSnapshot {
        lock.withLock {
            callCount += 1
            return snapshot
        }
    }
}

private final class FakeLaunchAtLoginController: LaunchAtLoginControlling, @unchecked Sendable {
    let isAvailable: Bool
    private let lock = NSLock()
    private var _isEnabled: Bool
    private let shouldThrow: Bool

    init(isAvailable: Bool = true, isEnabled: Bool = false, shouldThrow: Bool = false) {
        self.isAvailable = isAvailable
        self._isEnabled = isEnabled
        self.shouldThrow = shouldThrow
    }

    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isEnabled
    }

    func setEnabled(_ enabled: Bool) throws {
        if shouldThrow {
            throw NSError(domain: "LaunchTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Registration failed"])
        }
        lock.lock()
        _isEnabled = enabled
        lock.unlock()
    }
}

@MainActor
private func makeIsolatedDefaults() -> UserDefaults {
    let suite = "com.runway.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

@Suite("UsageStore & AppSettings")
struct UsageStoreTests {
    @Test("refreshAll polls enabled providers concurrently in canonical order and samples active agents")
    @MainActor
    func refreshAllPollsEnabledProvidersAndActiveAgents() async {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.setProvider(.codex, enabled: false)

        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)
        let monitor = ScriptedActiveAgentMonitor(
            snapshot: ActiveAgentSnapshot(perProvider: [.antigravity: 2, .claude: 1], sampledAt: fixedNow)
        )

        let agy = ScriptedProvider(id: .antigravity, responses: [{ now in
            ProviderUsageSnapshot(
                provider: .antigravity,
                status: .healthy,
                source: .liveCLI,
                primaryWindow: UsageWindow(id: "g5", label: "5h", usedPercent: 25),
                fetchedAt: now
            )
        }])
        let codex = ScriptedProvider(id: .codex, responses: [{ now in
            ProviderUsageSnapshot(
                provider: .codex,
                status: .healthy,
                source: .liveAPI,
                primaryWindow: UsageWindow(id: "x5", label: "5h", usedPercent: 50),
                fetchedAt: now
            )
        }])
        let claude = ScriptedProvider(id: .claude, responses: [{ now in
            ProviderUsageSnapshot(
                provider: .claude,
                status: .warning,
                source: .liveAPI,
                primaryWindow: UsageWindow(id: "c5", label: "5h", usedPercent: 80),
                fetchedAt: now
            )
        }])

        let store = UsageStore(
            settings: settings,
            providers: [claude, codex, agy],
            activeAgentMonitor: monitor,
            nowProvider: { fixedNow }
        )

        #expect(store.overallHealth == .loading)

        await store.refreshAll()

        #expect(agy.invocations == 1)
        #expect(codex.invocations == 0)
        #expect(claude.invocations == 1)
        #expect(monitor.invocations == 1)
        #expect(store.activeAgents.totalRunning == 3)
        #expect(store.activeAgents.count(for: .antigravity) == 2)
        // Sorted most used -> least used (Claude 80% before Antigravity 25%)
        #expect(store.orderedSnapshots.map(\.provider) == [.claude, .antigravity])
        #expect(store.snapshot(for: .antigravity).headlineUsedPercent == 25)
        #expect(store.snapshot(for: .claude).headlineUsedPercent == 80)
        #expect(store.lastUpdatedAt == fixedNow)
        #expect(store.overallHealth == .live)
    }

    @Test("Transient failure retains last-known-good snapshot marked stale")
    @MainActor
    func retainsLastKnownGoodAsStale() async {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.enabledProviders = [.claude]

        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let t2 = t1.addingTimeInterval(300)
        let box = SendableDateBox(t1)

        let claude = ScriptedProvider(id: .claude, responses: [
            { now in
                ProviderUsageSnapshot(
                    provider: .claude,
                    status: .healthy,
                    source: .liveAPI,
                    planName: "Max",
                    primaryWindow: UsageWindow(id: "five_hour", label: "5h", usedPercent: 44),
                    fetchedAt: now
                )
            },
            { now in
                ProviderUsageSnapshot(
                    provider: .claude,
                    status: .unavailable(reason: "HTTP 429 rate limited"),
                    source: .none,
                    fetchedAt: now
                )
            }
        ])

        let store = UsageStore(
            settings: settings,
            providers: [claude],
            activeAgentMonitor: NoopActiveAgentMonitor(),
            nowProvider: { box.get() }
        )

        await store.refreshAll()
        #expect(store.snapshot(for: .claude).status == .healthy)
        #expect(store.snapshot(for: .claude).headlineUsedPercent == 44)

        box.set(t2)
        await store.refreshAll()

        let retained = store.snapshot(for: .claude)
        #expect(retained.status == .stale(reason: "HTTP 429 rate limited"))
        #expect(retained.source == .cached)
        #expect(retained.headlineUsedPercent == 44)
        #expect(retained.fetchedAt == t1)
        #expect(store.overallHealth == .stale)
    }

    @Test("Unauthenticated response replaces prior live snapshot so sign-in hint surfaces")
    @MainActor
    func unauthenticatedReplacesPriorSnapshot() async {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        settings.enabledProviders = [.claude]

        let claude = ScriptedProvider(id: .claude, responses: [
            { now in
                ProviderUsageSnapshot(
                    provider: .claude,
                    status: .healthy,
                    source: .liveAPI,
                    primaryWindow: UsageWindow(id: "five_hour", label: "5h", usedPercent: 20),
                    fetchedAt: now
                )
            },
            { now in
                ProviderUsageSnapshot(
                    provider: .claude,
                    status: .unauthenticated(hint: ProviderID.claude.signInHint),
                    source: .none,
                    fetchedAt: now
                )
            }
        ])

        let store = UsageStore(
            settings: settings,
            providers: [claude],
            activeAgentMonitor: NoopActiveAgentMonitor()
        )
        await store.refreshAll()
        #expect(store.snapshot(for: .claude).status == .healthy)

        await store.refresh(provider: .claude)
        #expect(store.snapshot(for: .claude).status == .unauthenticated(hint: ProviderID.claude.signInHint))
        #expect(store.overallHealth == .offline)
    }

    @Test("orderedSnapshots sorts dynamically from most used to least used with token/session tie-breakers")
    @MainActor
    func orderedSnapshotsSortsMostUsedFirst() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)

        let store = UsageStore(
            settings: settings,
            providers: [],
            activeAgentMonitor: NoopActiveAgentMonitor(),
            nowProvider: { fixedNow }
        )

        // Scenario 1: Distinct headline usage % -> highest % first, disconnected/no-quota last
        store.injectSnapshotsForPreview([
            ProviderUsageSnapshot(
                provider: .antigravity,
                status: .unauthenticated(hint: ProviderID.antigravity.signInHint),
                source: .none,
                localStats: LocalUsageStats(sessionsLast7Days: 99, totalTokensLast7Days: 9_000_000),
                fetchedAt: fixedNow
            ),
            ProviderUsageSnapshot(
                provider: .codex,
                status: .healthy,
                source: .liveAPI,
                primaryWindow: UsageWindow(id: "x5", label: "5h", usedPercent: 45),
                fetchedAt: fixedNow
            ),
            ProviderUsageSnapshot(
                provider: .claude,
                status: .critical,
                source: .liveAPI,
                primaryWindow: UsageWindow(id: "c5", label: "5h", usedPercent: 92),
                fetchedAt: fixedNow
            )
        ], lastUpdatedAt: fixedNow)

        #expect(store.orderedSnapshots.map(\.provider) == [.claude, .codex, .antigravity])

        // Scenario 2: Equal headline usage % -> tie-break by 7d tokens desc, then 7d sessions desc
        store.injectSnapshotsForPreview([
            ProviderUsageSnapshot(
                provider: .antigravity,
                status: .healthy,
                source: .liveCLI,
                primaryWindow: UsageWindow(id: "a5", label: "5h", usedPercent: 50),
                localStats: LocalUsageStats(sessionsLast7Days: 20, totalTokensLast7Days: 1_000_000),
                fetchedAt: fixedNow
            ),
            ProviderUsageSnapshot(
                provider: .codex,
                status: .healthy,
                source: .liveAPI,
                primaryWindow: UsageWindow(id: "x5", label: "5h", usedPercent: 50),
                localStats: LocalUsageStats(sessionsLast7Days: 5, totalTokensLast7Days: 3_000_000),
                fetchedAt: fixedNow
            ),
            ProviderUsageSnapshot(
                provider: .claude,
                status: .healthy,
                source: .liveAPI,
                primaryWindow: UsageWindow(id: "c5", label: "5h", usedPercent: 50),
                localStats: LocalUsageStats(sessionsLast7Days: 35, totalTokensLast7Days: 1_000_000),
                fetchedAt: fixedNow
            )
        ], lastUpdatedAt: fixedNow)

        #expect(store.orderedSnapshots.map(\.provider) == [.codex, .claude, .antigravity])

        // Scenario 3: No quota windows -> sort by local 7d tokens desc, then 7d sessions desc
        store.injectSnapshotsForPreview([
            ProviderUsageSnapshot(
                provider: .antigravity,
                status: .unavailable(reason: "offline"),
                source: .localLogs,
                localStats: LocalUsageStats(sessionsLast7Days: 12, totalTokensLast7Days: 200_000),
                fetchedAt: fixedNow
            ),
            ProviderUsageSnapshot(
                provider: .codex,
                status: .unavailable(reason: "offline"),
                source: .none,
                fetchedAt: fixedNow
            ),
            ProviderUsageSnapshot(
                provider: .claude,
                status: .unavailable(reason: "offline"),
                source: .localLogs,
                localStats: LocalUsageStats(sessionsLast7Days: 4, totalTokensLast7Days: 800_000),
                fetchedAt: fixedNow
            )
        ], lastUpdatedAt: fixedNow)

        #expect(store.orderedSnapshots.map(\.provider) == [.claude, .antigravity, .codex])
    }

    @Test("injectSnapshotsForPreview populates store, activeAgents, and aggregatedStats cleanly")
    @MainActor
    func previewInjectionAndAggregatedStats() async {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)

        let store = UsageStore(
            settings: settings,
            providers: [],
            activeAgentMonitor: NoopActiveAgentMonitor(),
            nowProvider: { fixedNow }
        )

        store.injectSnapshotsForPreview(
            PreviewDataFactory.snapshots(now: fixedNow),
            activeAgents: PreviewDataFactory.activeAgents(now: fixedNow),
            lastUpdatedAt: fixedNow
        )

        #expect(store.overallHealth == .live)
        #expect(store.snapshot(for: .antigravity).source == .liveCLI)
        #expect(store.snapshot(for: .codex).source == .liveAPI)
        #expect(store.snapshot(for: .claude).source == .liveAPI)
        #expect(store.activeAgents.totalRunning == 4)

        let allStats = store.aggregatedStats
        #expect(allStats.timeRange == .oneEightyDays)
        #expect(allStats.contributionGrid.count == 180)
        #expect(allStats.totalTokens > 0)
        #expect(allStats.longestSessionSeconds != nil)
        #expect(allStats.peakHour == 14)
        #expect(!allStats.funFact.isEmpty)
        #expect(!allStats.mostUsedModels.isEmpty)
        #expect(!allStats.mostEditedProjects.isEmpty)

        store.statsTimeRange = .sevenDays
        store.statsProviderFilter = .claude
        let claude7d = store.aggregatedStats
        #expect(claude7d.contributionGrid.count == 7)
        #expect(claude7d.mostUsedProvider == .claude)
        #expect(claude7d.totalTokens < allStats.totalTokens)
    }

    @Test("refreshActiveAgents updates running counts independently")
    @MainActor
    func refreshActiveAgentsUpdatesCount() async {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        let fixedNow = Date(timeIntervalSince1970: 1_760_000_000)

        let monitor = ScriptedActiveAgentMonitor(
            snapshot: ActiveAgentSnapshot(perProvider: [.codex: 1], sampledAt: fixedNow)
        )
        let store = UsageStore(
            settings: settings,
            providers: [],
            activeAgentMonitor: monitor,
            nowProvider: { fixedNow }
        )

        await store.refreshActiveAgents()
        #expect(store.activeAgents.totalRunning == 1)

        monitor.setSnapshot(ActiveAgentSnapshot(perProvider: [.codex: 2, .claude: 3], sampledAt: fixedNow))
        await store.refreshActiveAgents()
        #expect(store.activeAgents.totalRunning == 5)
        #expect(store.activeAgents.count(for: .claude) == 3)
    }

    @Test("AppSettings persists preferences and handles LaunchAtLoginController")
    @MainActor
    func appSettingsPersistence() {
        let defaults = makeIsolatedDefaults()
        let loginController = FakeLaunchAtLoginController(isAvailable: true, isEnabled: false)

        let settings = AppSettings(userDefaults: defaults, launchAtLoginController: loginController)
        #expect(settings.menuBarDisplayMode == .iconAndBars)
        #expect(settings.percentageDisplayMode == .used)
        #expect(settings.refreshCadence == .fiveMinutes)
        #expect(settings.orderedEnabledProviders == [.antigravity, .codex, .claude])

        settings.menuBarDisplayMode = .compactPercentages
        settings.percentageDisplayMode = .remaining
        settings.refreshCadence = .oneMinute
        settings.setProvider(.codex, enabled: false)
        settings.setCLIPathOverride("/opt/custom/agy", for: .antigravity)
        settings.setLaunchAtLogin(true)

        #expect(settings.launchAtLoginEnabled == true)
        #expect(settings.launchAtLoginError == nil)

        // Reload from same UserDefaults suite.
        let reloaded = AppSettings(userDefaults: defaults, launchAtLoginController: loginController)
        #expect(reloaded.menuBarDisplayMode == .compactPercentages)
        #expect(reloaded.percentageDisplayMode == .remaining)
        #expect(reloaded.refreshCadence == .oneMinute)
        #expect(reloaded.orderedEnabledProviders == [.antigravity, .claude])
        #expect(reloaded.cliPathOverride(for: .antigravity) == "/opt/custom/agy")

        // Unavailable launch controller surfaces friendly message without crashing.
        let nonBundled = AppSettings(
            userDefaults: makeIsolatedDefaults(),
            launchAtLoginController: NoopLaunchAtLoginController(isAvailable: false)
        )
        nonBundled.setLaunchAtLogin(true)
        #expect(nonBundled.launchAtLoginEnabled == false)
        #expect(nonBundled.launchAtLoginError?.contains("Runway.app") == true)
    }

    @Test("refreshAll shows each provider as soon as it answers, without waiting for the slowest")
    @MainActor
    func refreshAllPublishesProgressively() async throws {
        let settings = AppSettings(userDefaults: makeIsolatedDefaults())
        let slow = GatedProvider(id: .antigravity)
        let fast = ScriptedProvider(id: .claude, responses: [{ now in
            ProviderUsageSnapshot(provider: .claude, status: .healthy, source: .liveAPI, fetchedAt: now)
        }])
        let store = UsageStore(
            settings: settings,
            providers: [slow, fast],
            activeAgentMonitor: ScriptedActiveAgentMonitor(snapshot: ActiveAgentSnapshot(perProvider: [:], totalRunning: 0, sampledAt: Date(), details: [:]))
        )

        let refresh = Task { await store.refreshAll() }
        for _ in 0..<200 where store.snapshot(for: .claude).source != .liveAPI {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(store.snapshot(for: .claude).source == .liveAPI)       // fast one is in
        #expect(store.refreshingProviders.contains(.antigravity))       // slow one still pending
        #expect(!store.refreshingProviders.contains(.claude))

        slow.release()
        await refresh.value
        #expect(store.snapshot(for: .antigravity).source == .liveCLI)
        #expect(store.refreshingProviders.isEmpty)
    }

    @Test("Interface size defaults to 100% and persists")
    @MainActor
    func uiScalePersists() {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)
        #expect(settings.uiScale == .standard)
        settings.uiScale = .large
        #expect(AppSettings(userDefaults: defaults).uiScale == .large)
        #expect(UIScale.large.label == "115%")
    }

    @Test("Launch at Login defaults on, re-registers a dropped registration, and respects opt-out")
    @MainActor
    func launchAtLoginReconcilesOnStartup() {
        // Fresh install: registers itself.
        let defaults = makeIsolatedDefaults()
        let controller = FakeLaunchAtLoginController(isAvailable: true, isEnabled: false)
        let settings = AppSettings(userDefaults: defaults, launchAtLoginController: controller)
        #expect(controller.isEnabled)
        #expect(settings.launchAtLoginEnabled)

        // Rebuilt bundle lost its registration: next launch restores it.
        let rebuilt = FakeLaunchAtLoginController(isAvailable: true, isEnabled: false)
        _ = AppSettings(userDefaults: defaults, launchAtLoginController: rebuilt)
        #expect(rebuilt.isEnabled)

        // User turned it off: stays off.
        AppSettings(userDefaults: defaults, launchAtLoginController: rebuilt).setLaunchAtLogin(false)
        let afterOptOut = FakeLaunchAtLoginController(isAvailable: true, isEnabled: false)
        _ = AppSettings(userDefaults: defaults, launchAtLoginController: afterOptOut)
        #expect(!afterOptOut.isEnabled)
    }

    @Test("MacKeychainReader returns nil for a missing item via /usr/bin/security")
    func keychainReaderMissingItem() throws {
        let reader = MacKeychainReader()
        #expect(try reader.readGenericPassword(service: "runway-test-missing-\(UUID().uuidString)", account: nil) == nil)
    }

    @Test("currentCLIPathOverride is thread-safe from nonisolated contexts and tracks updates")
    @MainActor
    func currentCLIPathOverrideMirror() async {
        let defaults = makeIsolatedDefaults()
        let settings = AppSettings(userDefaults: defaults)

        #expect(settings.currentCLIPathOverride(for: .antigravity) == nil)

        settings.setCLIPathOverride("  /opt/custom/bin/agy  ", for: .antigravity)
        let readFromBackground = await Task.detached {
            settings.currentCLIPathOverride(for: .antigravity)
        }.value
        #expect(readFromBackground == "/opt/custom/bin/agy")

        // Reloading from UserDefaults also populates the nonisolated mirror in init.
        let reloaded = AppSettings(userDefaults: defaults)
        let reloadedRead = await Task.detached {
            reloaded.currentCLIPathOverride(for: .antigravity)
        }.value
        #expect(reloadedRead == "/opt/custom/bin/agy")

        // Clearing via whitespace removes the override from the mirror.
        settings.setCLIPathOverride("   ", for: .antigravity)
        let clearedRead = await Task.detached {
            settings.currentCLIPathOverride(for: .antigravity)
        }.value
        #expect(clearedRead == nil)
    }
}

private final class SendableDateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }

    func get() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Date) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

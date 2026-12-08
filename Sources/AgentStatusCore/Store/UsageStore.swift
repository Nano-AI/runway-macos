import Foundation
import Observation

public enum OverallHealth: Sendable, Equatable {
    case live
    case stale
    case offline
    case loading
}

private final class CancellableTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func replace(with newTask: Task<Void, Never>?) {
        lock.lock()
        let old = task
        task = newTask
        lock.unlock()
        old?.cancel()
    }

    func cancel() {
        replace(with: nil)
    }
}

@Observable
@MainActor
public final class UsageStore {
    public let settings: AppSettings

    @ObservationIgnored private let providers: [ProviderID: any UsageProvider]
    @ObservationIgnored private let activeAgentMonitor: any ActiveAgentMonitoring
    @ObservationIgnored private let nowProvider: @Sendable () -> Date
    @ObservationIgnored private let activeAgentPollIntervalSeconds: TimeInterval
    @ObservationIgnored private let autoRefreshBox = CancellableTaskBox()
    @ObservationIgnored private let activeAgentPollBox = CancellableTaskBox()

    public private(set) var snapshots: [ProviderID: ProviderUsageSnapshot] = [:]
    public private(set) var activeAgents: ActiveAgentSnapshot = .empty()
    public private(set) var isRefreshing: Bool = false
    public private(set) var refreshingProviders: Set<ProviderID> = []
    public private(set) var lastUpdatedAt: Date?

    public var statsTimeRange: StatsTimeRange = .oneEightyDays
    public var statsProviderFilter: StatsProviderFilter = .all

    public init(
        settings: AppSettings,
        providers: [any UsageProvider]? = nil,
        activeAgentMonitor: (any ActiveAgentMonitoring)? = nil,
        activeAgentPollIntervalSeconds: TimeInterval = 15.0,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.settings = settings
        self.activeAgentMonitor = activeAgentMonitor ?? MacActiveAgentMonitor()
        self.activeAgentPollIntervalSeconds = max(1.0, activeAgentPollIntervalSeconds)
        self.nowProvider = nowProvider

        let resolvedProviders: [any UsageProvider] = providers ?? [
            AntigravityProvider(overrideCLIPathProvider: { [weak settings] in
                settings?.currentCLIPathOverride(for: .antigravity)
            }),
            CodexProvider(),
            ClaudeProvider()
        ]
        var map: [ProviderID: any UsageProvider] = [:]
        for provider in resolvedProviders {
            map[provider.id] = provider
        }
        self.providers = map
    }

    deinit {
        autoRefreshBox.cancel()
        activeAgentPollBox.cancel()
    }

    /// Enabled provider snapshots sorted dynamically from most used -> least used.
    public var orderedSnapshots: [ProviderUsageSnapshot] {
        let enabled = settings.orderedEnabledProviders.map { snapshot(for: $0) }
        return enabled.sorted(by: Self.compareMostUsedFirst)
    }

    private static func compareMostUsedFirst(
        _ lhs: ProviderUsageSnapshot,
        _ rhs: ProviderUsageSnapshot
    ) -> Bool {
        let lhsPercent = lhs.headlineUsedPercent
        let rhsPercent = rhs.headlineUsedPercent

        // 1. Quota-bearing snapshots always sort before snapshots without quota data.
        switch (lhsPercent, rhsPercent) {
        case let (.some(lp), .some(rp)):
            if lp != rp {
                return lp > rp
            }
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case (.none, .none):
            break
        }

        // 2. Tie-break by 7-day local tokens descending.
        let lhsTokens = lhs.localStats?.totalTokensLast7Days ?? 0
        let rhsTokens = rhs.localStats?.totalTokensLast7Days ?? 0
        if lhsTokens != rhsTokens {
            return lhsTokens > rhsTokens
        }

        // 3. Tie-break by 7-day local sessions descending.
        let lhsSessions = lhs.localStats?.sessionsLast7Days ?? 0
        let rhsSessions = rhs.localStats?.sessionsLast7Days ?? 0
        if lhsSessions != rhsSessions {
            return lhsSessions > rhsSessions
        }

        // 4. Final deterministic canonical ProviderID order.
        return canonicalOrder(lhs.provider) < canonicalOrder(rhs.provider)
    }

    private static func canonicalOrder(_ provider: ProviderID) -> Int {
        switch provider {
        case .antigravity: 0
        case .codex: 1
        case .claude: 2
        }
    }

    public func snapshot(for provider: ProviderID) -> ProviderUsageSnapshot {
        if let existing = snapshots[provider] {
            return existing
        }
        return ProviderUsageSnapshot.loading(provider: provider, now: nowProvider())
    }

    public var aggregatedStats: AggregatedUsageStats {
        UsageAnalyticsAggregator.aggregate(
            snapshots: orderedSnapshots,
            timeRange: statsTimeRange,
            providerFilter: statsProviderFilter,
            now: nowProvider()
        )
    }

    public var overallHealth: OverallHealth {
        let active = orderedSnapshots
        guard !active.isEmpty else { return .offline }

        if active.allSatisfy({ $0.status.isLoading }) {
            return .loading
        }
        if active.contains(where: { $0.status.isStale }) {
            return .stale
        }
        if active.contains(where: { $0.status.isHealthyOrActive }) {
            return .live
        }
        return .offline
    }

    public func refreshAll() async {
        let targetIDs = settings.orderedEnabledProviders
        let targetProviders: [any UsageProvider] = targetIDs.compactMap { providers[$0] }

        isRefreshing = true
        refreshingProviders.formUnion(targetIDs)
        defer {
            refreshingProviders.subtract(targetIDs)
            isRefreshing = !refreshingProviders.isEmpty
        }

        let now = nowProvider()
        let monitor = activeAgentMonitor

        async let sampledAgents = Task.detached(priority: .utility) {
            await monitor.sampleActiveAgents(now: now)
        }.value

        let fetched: [ProviderUsageSnapshot] = await withTaskGroup(
            of: ProviderUsageSnapshot.self,
            returning: [ProviderUsageSnapshot].self
        ) { group in
            for provider in targetProviders {
                group.addTask(priority: .utility) {
                    await Task.detached(priority: .utility) {
                        await provider.fetchSnapshot(now: now)
                    }.value
                }
            }
            var results: [ProviderUsageSnapshot] = []
            for await snapshot in group {
                results.append(snapshot)
            }
            return results
        }

        for incoming in fetched {
            applyIncomingSnapshot(incoming)
        }
        activeAgents = await sampledAgents
        lastUpdatedAt = now
    }

    public func refresh(provider providerID: ProviderID) async {
        guard let provider = providers[providerID] else { return }

        refreshingProviders.insert(providerID)
        isRefreshing = true
        defer {
            refreshingProviders.remove(providerID)
            isRefreshing = !refreshingProviders.isEmpty
        }

        let now = nowProvider()
        let incoming = await Task.detached(priority: .utility) {
            await provider.fetchSnapshot(now: now)
        }.value
        applyIncomingSnapshot(incoming)
        lastUpdatedAt = now
    }

    public func refreshActiveAgents() async {
        let now = nowProvider()
        let monitor = activeAgentMonitor
        activeAgents = await Task.detached(priority: .utility) {
            await monitor.sampleActiveAgents(now: now)
        }.value
    }

    /// Injects deterministic snapshots for headless `--render-preview` CLI captures and unit tests.
    public func injectSnapshotsForPreview(
        _ previewSnapshots: [ProviderUsageSnapshot],
        activeAgents: ActiveAgentSnapshot? = nil,
        lastUpdatedAt: Date? = nil
    ) {
        var map: [ProviderID: ProviderUsageSnapshot] = [:]
        for item in previewSnapshots {
            map[item.provider] = item
        }
        self.snapshots = map
        if let activeAgents {
            self.activeAgents = activeAgents
        }
        self.lastUpdatedAt = lastUpdatedAt ?? previewSnapshots.map(\.fetchedAt).max() ?? nowProvider()
    }

    public func startAutoRefresh() {
        restartAutoRefresh()
        startActiveAgentPolling()
    }

    public func stopAutoRefresh() {
        autoRefreshBox.cancel()
        activeAgentPollBox.cancel()
    }

    public func restartAutoRefresh() {
        guard let interval = settings.refreshCadence.interval, interval > 0 else {
            autoRefreshBox.cancel()
            return
        }

        let sleepNanos = UInt64(interval * 1_000_000_000)
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: sleepNanos)
                } catch {
                    break
                }
                guard !Task.isCancelled, let self else { break }
                await self.refreshAll()
            }
        }
        autoRefreshBox.replace(with: task)
    }

    public func startActiveAgentPolling() {
        let sleepNanos = UInt64(activeAgentPollIntervalSeconds * 1_000_000_000)
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: sleepNanos)
                } catch {
                    break
                }
                guard !Task.isCancelled, let self else { break }
                await self.refreshActiveAgents()
            }
        }
        activeAgentPollBox.replace(with: task)
    }

    private func applyIncomingSnapshot(_ incoming: ProviderUsageSnapshot) {
        let previous = snapshots[incoming.provider]
        snapshots[incoming.provider] = Self.merge(incoming: incoming, previous: previous)
    }

    static func merge(
        incoming: ProviderUsageSnapshot,
        previous: ProviderUsageSnapshot?
    ) -> ProviderUsageSnapshot {
        guard let previous, previous.hasUsableContent else {
            return incoming
        }

        switch incoming.status {
        case .unavailable(let reason):
            return previous.markedStale(reason: reason)
        case .stale(let reason) where !incoming.hasUsableContent:
            return previous.markedStale(reason: reason)
        default:
            return incoming
        }
    }
}

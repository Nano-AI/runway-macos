import Foundation

public enum ProviderID: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case antigravity
    case codex
    case claude

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .antigravity: "Antigravity"
        case .codex: "Codex"
        case .claude: "Claude"
        }
    }

    public var shortCode: String {
        switch self {
        case .antigravity: "AGY"
        case .codex: "CDX"
        case .claude: "CLD"
        }
    }

    public var compactGlyph: String {
        switch self {
        case .antigravity: "A"
        case .codex: "X"
        case .claude: "C"
        }
    }

    public var dashboardURL: URL {
        switch self {
        case .antigravity:
            URL(string: "https://antigravity.google")!
        case .codex:
            URL(string: "https://chatgpt.com/codex/settings/usage")!
        case .claude:
            URL(string: "https://claude.ai/settings/usage")!
        }
    }

    public var signInHint: String {
        switch self {
        case .antigravity: "Run `agy` to sign in"
        case .codex: "Run `codex login` to sign in"
        case .claude: "Run `claude` to sign in"
        }
    }
}

public enum DataSourceKind: String, Codable, Sendable, Equatable, Hashable {
    case liveAPI
    case liveCLI
    case localLogs
    case cached
    case none

    public var displayLabel: String {
        switch self {
        case .liveAPI: "Live Quota"
        case .liveCLI: "Live CLI"
        case .localLogs: "Local Logs"
        case .cached: "Cached"
        case .none: "Unavailable"
        }
    }
}

public enum ProviderStatus: Codable, Sendable, Equatable, Hashable {
    case healthy
    case warning
    case critical
    case stale(reason: String)
    case unauthenticated(hint: String)
    case unavailable(reason: String)
    case loading

    public static func classify(usedPercent: Double?, isLimitReached: Bool = false) -> ProviderStatus {
        if isLimitReached {
            return .critical
        }
        guard let usedPercent else {
            return .healthy
        }
        let clamped = max(0, min(100, usedPercent))
        if clamped >= 90.0 {
            return .critical
        } else if clamped >= 75.0 {
            return .warning
        } else {
            return .healthy
        }
    }

    public var isHealthyOrActive: Bool {
        switch self {
        case .healthy, .warning, .critical:
            true
        case .stale, .unauthenticated, .unavailable, .loading:
            false
        }
    }

    public var isStale: Bool {
        if case .stale = self { return true }
        return false
    }

    public var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    public var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }

    public var isUnauthenticated: Bool {
        if case .unauthenticated = self { return true }
        return false
    }
}

public struct UsageWindow: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let usedPercent: Double
    public let windowDurationSeconds: Int?
    public let resetsAt: Date?
    public let isLimitReached: Bool

    public init(
        id: String,
        label: String,
        usedPercent: Double,
        windowDurationSeconds: Int? = nil,
        resetsAt: Date? = nil,
        isLimitReached: Bool = false
    ) {
        self.id = id
        self.label = label
        self.usedPercent = max(0.0, min(100.0, usedPercent))
        self.windowDurationSeconds = windowDurationSeconds
        if let resetsAt, resetsAt.timeIntervalSince1970 > 0 {
            self.resetsAt = resetsAt
        } else {
            self.resetsAt = nil
        }
        self.isLimitReached = isLimitReached
    }

    public var remainingPercent: Double {
        max(0.0, min(100.0, 100.0 - usedPercent))
    }
}

public struct ModelBreakdown: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let usedPercent: Double?
    public let resetsAt: Date?
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cachedTokens: Int?
    public let reasoningTokens: Int?
    public let requestCount: Int?

    public init(
        id: String,
        name: String,
        usedPercent: Double? = nil,
        resetsAt: Date? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cachedTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        requestCount: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.usedPercent = usedPercent.map { max(0.0, min(100.0, $0)) }
        if let resetsAt, resetsAt.timeIntervalSince1970 > 0 {
            self.resetsAt = resetsAt
        } else {
            self.resetsAt = nil
        }
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.reasoningTokens = reasoningTokens
        self.requestCount = requestCount
    }

    public var remainingPercent: Double? {
        usedPercent.map { max(0.0, min(100.0, 100.0 - $0)) }
    }

    public var totalTokens: Int? {
        let components = [inputTokens, outputTokens, cachedTokens, reasoningTokens].compactMap { $0 }
        guard !components.isEmpty else { return nil }
        return components.reduce(0, +)
    }
}

public struct ExtraCreditsInfo: Codable, Sendable, Equatable {
    public let isEnabled: Bool
    public let isUnlimited: Bool
    public let usedAmount: Double?
    public let limitAmount: Double?
    public let balanceAmount: Double?
    public let utilizationPercent: Double?
    public let unitLabel: String?

    public init(
        isEnabled: Bool,
        isUnlimited: Bool = false,
        usedAmount: Double? = nil,
        limitAmount: Double? = nil,
        balanceAmount: Double? = nil,
        utilizationPercent: Double? = nil,
        unitLabel: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.isUnlimited = isUnlimited
        self.usedAmount = usedAmount
        self.limitAmount = limitAmount
        self.balanceAmount = balanceAmount
        self.utilizationPercent = utilizationPercent.map { max(0.0, min(100.0, $0)) }
        self.unitLabel = unitLabel
    }
}

public struct DailyActivityPoint: Codable, Sendable, Equatable, Identifiable {
    /// Day key in `YYYY-MM-DD` format.
    public let id: String
    public let date: Date
    public let provider: ProviderID
    public let sessions: Int
    public let tokens: Int
    public let requests: Int

    public init(
        id: String,
        date: Date,
        provider: ProviderID,
        sessions: Int = 0,
        tokens: Int = 0,
        requests: Int = 0
    ) {
        self.id = id
        self.date = date
        self.provider = provider
        self.sessions = max(0, sessions)
        self.tokens = max(0, tokens)
        self.requests = max(0, requests)
    }

    public static func dateKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}

public struct ProjectActivityStat: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let path: String
    public let provider: ProviderID
    public let sessions: Int
    public let tokens: Int
    public let lastActiveAt: Date?

    public init(
        id: String? = nil,
        name: String,
        path: String,
        provider: ProviderID,
        sessions: Int = 0,
        tokens: Int = 0,
        lastActiveAt: Date? = nil
    ) {
        let normalizedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id ?? "\(provider.rawValue):\(normalizedPath.isEmpty ? name : normalizedPath)"
        self.name = name
        self.path = normalizedPath
        self.provider = provider
        self.sessions = max(0, sessions)
        self.tokens = max(0, tokens)
        self.lastActiveAt = lastActiveAt
    }
}

public struct LocalUsageStats: Codable, Sendable, Equatable {
    public let sessionsToday: Int
    public let sessionsLast7Days: Int
    public let totalTokensToday: Int
    public let totalTokensLast7Days: Int
    public let inputTokensLast7Days: Int
    public let outputTokensLast7Days: Int
    public let cachedTokensLast7Days: Int
    public let lastActivityAt: Date?
    public let perModel: [ModelBreakdown]
    public let dailyActivity: [DailyActivityPoint]
    public let topProjects: [ProjectActivityStat]

    public init(
        sessionsToday: Int = 0,
        sessionsLast7Days: Int = 0,
        totalTokensToday: Int = 0,
        totalTokensLast7Days: Int = 0,
        inputTokensLast7Days: Int = 0,
        outputTokensLast7Days: Int = 0,
        cachedTokensLast7Days: Int = 0,
        lastActivityAt: Date? = nil,
        perModel: [ModelBreakdown] = [],
        dailyActivity: [DailyActivityPoint] = [],
        topProjects: [ProjectActivityStat] = []
    ) {
        self.sessionsToday = max(0, sessionsToday)
        self.sessionsLast7Days = max(0, sessionsLast7Days)
        self.totalTokensToday = max(0, totalTokensToday)
        self.totalTokensLast7Days = max(0, totalTokensLast7Days)
        self.inputTokensLast7Days = max(0, inputTokensLast7Days)
        self.outputTokensLast7Days = max(0, outputTokensLast7Days)
        self.cachedTokensLast7Days = max(0, cachedTokensLast7Days)
        self.lastActivityAt = lastActivityAt
        self.perModel = perModel
        self.dailyActivity = dailyActivity
        self.topProjects = topProjects
    }
}

public struct ActiveAgentSnapshot: Codable, Sendable, Equatable {
    public let perProvider: [ProviderID: Int]
    public let totalRunning: Int
    public let sampledAt: Date
    public let details: [ProviderID: [String]]

    public init(
        perProvider: [ProviderID: Int] = [:],
        totalRunning: Int? = nil,
        sampledAt: Date = Date(),
        details: [ProviderID: [String]] = [:]
    ) {
        var sanitized: [ProviderID: Int] = [:]
        for (provider, count) in perProvider {
            let clamped = max(0, count)
            if clamped > 0 {
                sanitized[provider] = clamped
            }
        }
        self.perProvider = sanitized
        self.totalRunning = max(0, totalRunning ?? sanitized.values.reduce(0, +))
        self.sampledAt = sampledAt
        self.details = details
    }

    public func count(for provider: ProviderID) -> Int {
        perProvider[provider] ?? 0
    }

    public static func empty(now: Date = Date()) -> ActiveAgentSnapshot {
        ActiveAgentSnapshot(perProvider: [:], totalRunning: 0, sampledAt: now, details: [:])
    }
}

public enum StatsTimeRange: String, CaseIterable, Codable, Sendable, Identifiable {
    case sevenDays
    case thirtyDays
    case allTime

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sevenDays: "7D"
        case .thirtyDays: "30D"
        case .allTime: "All"
        }
    }

    public var gridDayCount: Int {
        switch self {
        case .sevenDays: 7
        case .thirtyDays: 30
        case .allTime: 84
        }
    }
}

public enum StatsProviderFilter: String, CaseIterable, Codable, Sendable, Identifiable {
    case all
    case antigravity
    case codex
    case claude

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all: "All"
        case .antigravity: "AGY"
        case .codex: "Codex"
        case .claude: "Claude"
        }
    }

    public var providerID: ProviderID? {
        switch self {
        case .all: nil
        case .antigravity: .antigravity
        case .codex: .codex
        case .claude: .claude
        }
    }

    public func matches(_ provider: ProviderID) -> Bool {
        guard let target = providerID else { return true }
        return target == provider
    }
}

public struct ProviderShareStat: Codable, Sendable, Equatable, Identifiable {
    public var id: ProviderID { provider }
    public let provider: ProviderID
    public let tokens: Int
    public let sessions: Int
    public let sharePercent: Double

    public init(
        provider: ProviderID,
        tokens: Int,
        sessions: Int,
        sharePercent: Double
    ) {
        self.provider = provider
        self.tokens = max(0, tokens)
        self.sessions = max(0, sessions)
        self.sharePercent = max(0.0, min(100.0, sharePercent))
    }
}

public struct ContributionCell: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let date: Date
    public let totalTokens: Int
    public let totalSessions: Int
    public let dominantProvider: ProviderID?
    public let intensityLevel: Int

    public init(
        id: String,
        date: Date,
        totalTokens: Int,
        totalSessions: Int,
        dominantProvider: ProviderID?,
        intensityLevel: Int
    ) {
        self.id = id
        self.date = date
        self.totalTokens = max(0, totalTokens)
        self.totalSessions = max(0, totalSessions)
        self.dominantProvider = dominantProvider
        self.intensityLevel = max(0, min(4, intensityLevel))
    }
}

public struct AggregatedUsageStats: Sendable, Equatable {
    public let timeRange: StatsTimeRange
    public let providerFilter: StatsProviderFilter
    public let totalTokens: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let cachedTokens: Int
    public let totalSessions: Int
    public let activeDays: Int
    public let currentStreakDays: Int
    public let longestStreakDays: Int
    public let providerShares: [ProviderShareStat]
    public let mostUsedProvider: ProviderID?
    public let mostUsedModels: [ModelBreakdown]
    public let mostEditedProjects: [ProjectActivityStat]
    public let contributionGrid: [ContributionCell]
    public let favoriteModel: ModelBreakdown?
    public let peakDay: ContributionCell?
    public let averageTokensPerActiveDay: Int
    public let totalWindowDays: Int

    public init(
        timeRange: StatsTimeRange,
        providerFilter: StatsProviderFilter,
        totalTokens: Int,
        inputTokens: Int,
        outputTokens: Int,
        cachedTokens: Int,
        totalSessions: Int,
        activeDays: Int,
        currentStreakDays: Int,
        longestStreakDays: Int,
        providerShares: [ProviderShareStat],
        mostUsedProvider: ProviderID?,
        mostUsedModels: [ModelBreakdown],
        mostEditedProjects: [ProjectActivityStat],
        contributionGrid: [ContributionCell],
        favoriteModel: ModelBreakdown? = nil,
        peakDay: ContributionCell? = nil,
        averageTokensPerActiveDay: Int = 0,
        totalWindowDays: Int = 0
    ) {
        self.timeRange = timeRange
        self.providerFilter = providerFilter
        self.totalTokens = max(0, totalTokens)
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.cachedTokens = max(0, cachedTokens)
        self.totalSessions = max(0, totalSessions)
        self.activeDays = max(0, activeDays)
        self.currentStreakDays = max(0, currentStreakDays)
        self.longestStreakDays = max(0, longestStreakDays)
        self.providerShares = providerShares
        self.mostUsedProvider = mostUsedProvider
        self.mostUsedModels = mostUsedModels
        self.mostEditedProjects = mostEditedProjects
        self.contributionGrid = contributionGrid
        self.favoriteModel = favoriteModel
        self.peakDay = peakDay
        self.averageTokensPerActiveDay = max(0, averageTokensPerActiveDay)
        self.totalWindowDays = max(0, totalWindowDays)
    }
}

public struct ProviderUsageSnapshot: Codable, Sendable, Equatable, Identifiable {
    public var id: ProviderID { provider }
    public let provider: ProviderID
    public let status: ProviderStatus
    public let source: DataSourceKind
    public let planName: String?
    public let accountIdentifier: String?
    public let primaryWindow: UsageWindow?
    public let secondaryWindow: UsageWindow?
    public let modelBreakdowns: [ModelBreakdown]
    public let extraCredits: ExtraCreditsInfo?
    public let localStats: LocalUsageStats?
    public let fetchedAt: Date
    public let statusMessage: String?

    public init(
        provider: ProviderID,
        status: ProviderStatus,
        source: DataSourceKind,
        planName: String? = nil,
        accountIdentifier: String? = nil,
        primaryWindow: UsageWindow? = nil,
        secondaryWindow: UsageWindow? = nil,
        modelBreakdowns: [ModelBreakdown] = [],
        extraCredits: ExtraCreditsInfo? = nil,
        localStats: LocalUsageStats? = nil,
        fetchedAt: Date = Date(),
        statusMessage: String? = nil
    ) {
        self.provider = provider
        self.status = status
        self.source = source
        self.planName = planName
        self.accountIdentifier = accountIdentifier
        self.primaryWindow = primaryWindow
        self.secondaryWindow = secondaryWindow
        self.modelBreakdowns = modelBreakdowns
        self.extraCredits = extraCredits
        self.localStats = localStats
        self.fetchedAt = fetchedAt
        self.statusMessage = statusMessage
    }

    /// Primary window used %, falling back to secondary if primary is absent.
    public var headlineUsedPercent: Double? {
        primaryWindow?.usedPercent ?? secondaryWindow?.usedPercent
    }

    public var headlineRemainingPercent: Double? {
        headlineUsedPercent.map { max(0.0, min(100.0, 100.0 - $0)) }
    }

    public var hasQuotaData: Bool {
        primaryWindow != nil || secondaryWindow != nil
    }

    public var hasUsableContent: Bool {
        hasQuotaData || localStats != nil || !modelBreakdowns.isEmpty
    }

    public func markedStale(reason: String) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(
            provider: provider,
            status: .stale(reason: reason),
            source: .cached,
            planName: planName,
            accountIdentifier: accountIdentifier,
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            modelBreakdowns: modelBreakdowns,
            extraCredits: extraCredits,
            localStats: localStats,
            fetchedAt: fetchedAt,
            statusMessage: reason
        )
    }

    public static func loading(provider: ProviderID, now: Date = Date()) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(
            provider: provider,
            status: .loading,
            source: .none,
            fetchedAt: now
        )
    }
}

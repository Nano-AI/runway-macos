import Foundation

public final class ClaudeProvider: UsageProvider, Sendable {
    public let id: ProviderID = .claude

    private static let usageEndpointURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let keychainService = "Claude Code-credentials"
    private static let betaHeaderValue = "oauth-2025-04-20"
    private static let userAgentValue = "claude-code/2.1.0"
    private static let maxProjectJSONLFiles = 150
    private static let maxTopProjects = 10
    private static let sevenDaysInterval: TimeInterval = 7 * 86_400
    private static let ninetyDaysInterval: TimeInterval = 90 * 86_400

    private let httpClient: any HTTPClient
    private let keychain: any KeychainReading
    private let fileSystem: any FileSystemReading
    private let homeDirectory: URL
    private let state = StateBox()

    public init(
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        keychain: any KeychainReading = MacKeychainReader(),
        fileSystem: any FileSystemReading = LocalFileSystemReader(),
        homeDirectory: URL? = nil
    ) {
        self.httpClient = httpClient
        self.keychain = keychain
        self.fileSystem = fileSystem
        self.homeDirectory = homeDirectory ?? fileSystem.homeDirectory
    }

    public func fetchSnapshot(now: Date) async -> ProviderUsageSnapshot {
        let localStats = loadLocalStats(now: now)

        guard let credentials = loadCredentials(now: now) else {
            let reason = state.isKeychainDenied()
                ? "Keychain access denied and no ~/.claude/.credentials.json found"
                : "No Claude OAuth credentials found"
            return ProviderUsageSnapshot(
                provider: .claude,
                status: .unauthenticated(hint: ProviderID.claude.signInHint),
                source: localStats != nil ? .localLogs : .none,
                modelBreakdowns: [],
                localStats: localStats,
                fetchedAt: now,
                statusMessage: reason
            )
        }

        if let activeReason = state.activeRateLimitReason(at: now) {
            return makeRateLimitedSnapshot(
                reason: activeReason,
                planName: credentials.planName,
                localStats: localStats,
                now: now
            )
        }

        var request = URLRequest(url: Self.usageEndpointURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.betaHeaderValue, forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.userAgentValue, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await httpClient.data(for: request)
        } catch {
            return makeFallbackSnapshot(
                reason: "Network error: \(error.localizedDescription)",
                planName: credentials.planName,
                localStats: localStats,
                now: now
            )
        }

        switch response.statusCode {
        case 200:
            guard let payload = try? JSONDecoder().decode(ClaudeUsageResponse.self, from: data) else {
                return makeFallbackSnapshot(
                    reason: "Failed to decode Claude usage response",
                    planName: credentials.planName,
                    localStats: localStats,
                    now: now
                )
            }
            let snapshot = buildLiveSnapshot(
                from: payload,
                planName: credentials.planName,
                localStats: localStats,
                now: now
            )
            state.recordLiveSnapshot(snapshot)
            return snapshot

        case 401, 403:
            state.invalidateCachedCredentials()
            return ProviderUsageSnapshot(
                provider: .claude,
                status: .unauthenticated(hint: ProviderID.claude.signInHint),
                source: localStats != nil ? .localLogs : .none,
                planName: credentials.planName,
                modelBreakdowns: [],
                localStats: localStats,
                fetchedAt: now,
                statusMessage: "Authentication expired (HTTP \(response.statusCode))"
            )

        case 429:
            let retryAfterHeader = response.value(forHTTPHeaderField: "Retry-After")
            let parsedRetry = Self.parseRetryAfter(retryAfterHeader, now: now)
            let reason: String
            if let parsedRetry {
                reason = "Rate limited (429) — Retry-After \(parsedRetry.display)"
                if let seconds = parsedRetry.seconds, seconds > 0 {
                    let bounded = min(seconds, 3_600)
                    state.recordRateLimit(until: now.addingTimeInterval(bounded), reason: reason)
                }
            } else {
                reason = "Rate limited (HTTP 429)"
            }
            return makeRateLimitedSnapshot(
                reason: reason,
                planName: credentials.planName,
                localStats: localStats,
                now: now
            )

        default:
            return makeFallbackSnapshot(
                reason: "Claude API error (HTTP \(response.statusCode))",
                planName: credentials.planName,
                localStats: localStats,
                now: now
            )
        }
    }

    // MARK: - Static Parsing Helpers

    /// Parses Claude OAuth `expiresAt` timestamps which may be encoded in
    /// milliseconds (`> 1e12`) or seconds (`<= 1e12`).
    public static func parseExpiresAt(_ raw: Double) -> Date {
        if raw > 1_000_000_000_000 {
            return Date(timeIntervalSince1970: raw / 1_000.0)
        }
        return Date(timeIntervalSince1970: raw)
    }

    static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let parsed = try? fractionalStyle.parse(trimmed) {
            return parsed
        }
        let standardStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        if let parsed = try? standardStyle.parse(trimmed) {
            return parsed
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = formatter.date(from: trimmed) {
            return parsed
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: trimmed)
    }

    static func parseRetryAfter(
        _ headerValue: String?,
        now: Date
    ) -> (seconds: TimeInterval?, display: String)? {
        guard let headerValue else { return nil }
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let seconds = Double(trimmed), seconds >= 0 {
            return (seconds, "\(Int(ceil(seconds)))s")
        }

        let httpDateFormatter = DateFormatter()
        httpDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        httpDateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        httpDateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = httpDateFormatter.date(from: trimmed) {
            let delta = max(0, date.timeIntervalSince(now))
            return (delta, "\(Int(ceil(delta)))s")
        }

        return (nil, trimmed)
    }

    static func formatPlanName(_ subscriptionType: String?) -> String? {
        guard let subscriptionType else { return nil }
        let trimmed = subscriptionType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        switch trimmed.lowercased() {
        case "max": return "Max"
        case "pro": return "Pro"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        default:
            if trimmed == trimmed.lowercased() {
                return trimmed.replacingOccurrences(of: "_", with: " ").capitalized
            }
            return trimmed
        }
    }

    static func formatLocalModelName(_ modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Claude" }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("claude-") {
            var parts = lower.dropFirst("claude-".count).split(separator: "-").map(String.init)
            // Strip trailing 8-digit release date suffix (e.g. 20250929)
            if let last = parts.last, last.count == 8, last.allSatisfy(\.isNumber) {
                parts.removeLast()
            }
            // Merge adjacent numeric version components (e.g. ["4", "5"] -> "4.5")
            var merged: [String] = []
            var idx = 0
            while idx < parts.count {
                let current = parts[idx]
                if current.allSatisfy(\.isNumber),
                   idx + 1 < parts.count,
                   parts[idx + 1].allSatisfy(\.isNumber) {
                    merged.append("\(current).\(parts[idx + 1])")
                    idx += 2
                } else {
                    merged.append(current.capitalized)
                    idx += 1
                }
            }
            if !merged.isEmpty {
                return "Claude " + merged.joined(separator: " ")
            }
        }
        return trimmed
    }

    // MARK: - Snapshot Construction

    private func buildLiveSnapshot(
        from payload: ClaudeUsageResponse,
        planName: String?,
        localStats: LocalUsageStats?,
        now: Date
    ) -> ProviderUsageSnapshot {
        let primaryWindow = payload.fiveHour.map { bucket in
            UsageWindow(
                id: "five_hour",
                label: "5-Hour Session",
                usedPercent: bucket.utilization,
                windowDurationSeconds: 18_000,
                resetsAt: Self.parseISO8601Date(bucket.resetsAt),
                isLimitReached: bucket.utilization >= 100.0
            )
        }

        let secondaryWindow = payload.sevenDay.map { bucket in
            UsageWindow(
                id: "seven_day",
                label: "7-Day Weekly",
                usedPercent: bucket.utilization,
                windowDurationSeconds: 604_800,
                resetsAt: Self.parseISO8601Date(bucket.resetsAt),
                isLimitReached: bucket.utilization >= 100.0
            )
        }

        var breakdowns: [ModelBreakdown] = []
        if let opus = payload.sevenDayOpus {
            breakdowns.append(
                ModelBreakdown(
                    id: "seven_day_opus",
                    name: "Opus · 7d",
                    usedPercent: opus.utilization,
                    resetsAt: Self.parseISO8601Date(opus.resetsAt)
                )
            )
        }
        if let sonnet = payload.sevenDaySonnet {
            breakdowns.append(
                ModelBreakdown(
                    id: "seven_day_sonnet",
                    name: "Sonnet · 7d",
                    usedPercent: sonnet.utilization,
                    resetsAt: Self.parseISO8601Date(sonnet.resetsAt)
                )
            )
        }
        if let haiku = payload.sevenDayHaiku {
            breakdowns.append(
                ModelBreakdown(
                    id: "seven_day_haiku",
                    name: "Haiku · 7d",
                    usedPercent: haiku.utilization,
                    resetsAt: Self.parseISO8601Date(haiku.resetsAt)
                )
            )
        }

        let extraCredits = payload.extraUsage.map { extra -> ExtraCreditsInfo in
            let balance: Double?
            if let limit = extra.monthlyLimit, let used = extra.usedCredits {
                balance = max(0.0, limit - used)
            } else {
                balance = nil
            }
            let hasAmounts = extra.monthlyLimit != nil || extra.usedCredits != nil
            return ExtraCreditsInfo(
                isEnabled: extra.isEnabled,
                isUnlimited: false,
                usedAmount: extra.usedCredits,
                limitAmount: extra.monthlyLimit,
                balanceAmount: balance,
                utilizationPercent: extra.utilization,
                unitLabel: extra.currency ?? (hasAmounts ? "USD" : nil)
            )
        }

        let headlineUsed = primaryWindow?.usedPercent ?? secondaryWindow?.usedPercent
        let limitReached = (primaryWindow?.isLimitReached ?? false) || (secondaryWindow?.isLimitReached ?? false)
        let status = ProviderStatus.classify(usedPercent: headlineUsed, isLimitReached: limitReached)

        return ProviderUsageSnapshot(
            provider: .claude,
            status: status,
            source: .liveAPI,
            planName: planName,
            accountIdentifier: nil,
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            modelBreakdowns: breakdowns,
            extraCredits: extraCredits,
            localStats: localStats,
            fetchedAt: now,
            statusMessage: nil
        )
    }

    private func makeRateLimitedSnapshot(
        reason: String,
        planName: String?,
        localStats: LocalUsageStats?,
        now: Date
    ) -> ProviderUsageSnapshot {
        if let previous = state.lastLiveSnapshot() {
            return ProviderUsageSnapshot(
                provider: .claude,
                status: .stale(reason: reason),
                source: .cached,
                planName: previous.planName ?? planName,
                accountIdentifier: previous.accountIdentifier,
                primaryWindow: previous.primaryWindow,
                secondaryWindow: previous.secondaryWindow,
                modelBreakdowns: previous.modelBreakdowns,
                extraCredits: previous.extraCredits,
                localStats: localStats ?? previous.localStats,
                fetchedAt: previous.fetchedAt,
                statusMessage: reason
            )
        }

        return ProviderUsageSnapshot(
            provider: .claude,
            status: .stale(reason: reason),
            source: localStats != nil ? .localLogs : .none,
            planName: planName,
            modelBreakdowns: localStats?.perModel ?? [],
            localStats: localStats,
            fetchedAt: now,
            statusMessage: reason
        )
    }

    private func makeFallbackSnapshot(
        reason: String,
        planName: String?,
        localStats: LocalUsageStats?,
        now: Date
    ) -> ProviderUsageSnapshot {
        if let localStats {
            return ProviderUsageSnapshot(
                provider: .claude,
                status: .healthy,
                source: .localLogs,
                planName: planName,
                modelBreakdowns: localStats.perModel,
                localStats: localStats,
                fetchedAt: now,
                statusMessage: reason
            )
        }

        return ProviderUsageSnapshot(
            provider: .claude,
            status: .unavailable(reason: reason),
            source: .none,
            planName: planName,
            localStats: nil,
            fetchedAt: now,
            statusMessage: reason
        )
    }

    // MARK: - Credentials Lookup

    private func loadCredentials(now: Date) -> OAuthCredentials? {
        if let cached = state.validCachedCredentials(at: now) {
            return cached
        }

        var expiredFallback: OAuthCredentials?

        if !state.isKeychainDenied() {
            do {
                if let data = try keychain.readGenericPassword(
                    service: Self.keychainService,
                    account: nil
                ), let creds = Self.decodeCredentials(from: data) {
                    if creds.isUnexpired(at: now) {
                        state.cacheCredentials(creds)
                        return creds
                    }
                    expiredFallback = creds
                }
            } catch KeychainError.accessDenied {
                state.markKeychainDenied()
            } catch {
                // Fall back to ~/.claude/.credentials.json on any Keychain error.
            }
        }

        let credentialsURL = homeDirectory
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent(".credentials.json")

        if fileSystem.fileExists(at: credentialsURL),
           let data = try? fileSystem.readData(at: credentialsURL),
           let creds = Self.decodeCredentials(from: data) {
            if creds.isUnexpired(at: now) {
                state.cacheCredentials(creds)
                return creds
            }
            if expiredFallback == nil {
                expiredFallback = creds
            }
        }

        return expiredFallback
    }

    private static func decodeCredentials(from data: Data) -> OAuthCredentials? {
        guard let container = try? JSONDecoder().decode(CredentialsContainer.self, from: data),
              let oauth = container.resolvedOAuth,
              let rawToken = oauth.resolvedAccessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawToken.isEmpty else {
            return nil
        }

        let expiresAt: Date? = oauth.resolvedExpiresAt.flatMap { raw -> Date? in
            switch raw {
            case .number(let num):
                return parseExpiresAt(num)
            case .string(let str):
                if let num = Double(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    return parseExpiresAt(num)
                }
                return parseISO8601Date(str)
            }
        }

        return OAuthCredentials(
            accessToken: rawToken,
            expiresAt: expiresAt,
            planName: formatPlanName(oauth.resolvedSubscriptionType),
            rateLimitTier: oauth.resolvedRateLimitTier
        )
    }

    // MARK: - Local Stats & JSONL Parsing

    private func loadLocalStats(now: Date) -> LocalUsageStats? {
        let claudeDir = homeDirectory.appendingPathComponent(".claude", isDirectory: true)
        let cacheStats = loadStatsCache(at: claudeDir.appendingPathComponent("stats-cache.json"), now: now)
        let jsonlStats = loadProjectsJSONLStats(
            under: claudeDir.appendingPathComponent("projects", isDirectory: true),
            now: now
        )

        switch (jsonlStats, cacheStats) {
        case (nil, nil):
            return nil
        case (let jsonl?, nil):
            return jsonl
        case (nil, let cache?):
            return cache
        case (let jsonl?, let cache?):
            let useJSONLTokens = jsonl.totalTokensLast7Days > 0
            let mergedDaily = Self.mergeDailyActivity(
                jsonl: jsonl.dailyActivity,
                cache: cache.dailyActivity
            )
            return LocalUsageStats(
                sessionsToday: max(jsonl.sessionsToday, cache.sessionsToday),
                sessionsLast7Days: max(jsonl.sessionsLast7Days, cache.sessionsLast7Days),
                totalTokensToday: max(jsonl.totalTokensToday, cache.totalTokensToday),
                totalTokensLast7Days: useJSONLTokens ? jsonl.totalTokensLast7Days : cache.totalTokensLast7Days,
                inputTokensLast7Days: useJSONLTokens ? jsonl.inputTokensLast7Days : cache.inputTokensLast7Days,
                outputTokensLast7Days: useJSONLTokens ? jsonl.outputTokensLast7Days : cache.outputTokensLast7Days,
                cachedTokensLast7Days: useJSONLTokens ? jsonl.cachedTokensLast7Days : cache.cachedTokensLast7Days,
                lastActivityAt: [jsonl.lastActivityAt, cache.lastActivityAt].compactMap { $0 }.max(),
                perModel: !jsonl.perModel.isEmpty ? jsonl.perModel : cache.perModel,
                dailyActivity: mergedDaily,
                topProjects: jsonl.topProjects
            )
        }
    }

    private static func mergeDailyActivity(
        jsonl: [DailyActivityPoint],
        cache: [DailyActivityPoint]
    ) -> [DailyActivityPoint] {
        var merged: [String: DailyActivityPoint] = [:]
        for point in cache {
            merged[point.id] = point
        }
        for point in jsonl {
            if let existing = merged[point.id] {
                merged[point.id] = DailyActivityPoint(
                    id: point.id,
                    date: point.date,
                    provider: .claude,
                    sessions: max(existing.sessions, point.sessions),
                    tokens: max(existing.tokens, point.tokens),
                    requests: max(existing.requests, point.requests)
                )
            } else {
                merged[point.id] = point
            }
        }
        return merged.values.sorted { $0.id < $1.id }
    }

    private func loadStatsCache(at url: URL, now: Date) -> LocalUsageStats? {
        guard fileSystem.fileExists(at: url),
              let data = try? fileSystem.readData(at: url),
              let cache = try? JSONDecoder().decode(ClaudeStatsCache.self, from: data) else {
            return nil
        }

        let calendar = Calendar.current
        let todayKey = DailyActivityPoint.dateKey(for: now, calendar: calendar)
        let startOfToday = calendar.startOfDay(for: now)
        let sevenDayCutoff = calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? now.addingTimeInterval(-Self.sevenDaysInterval)

        struct CacheDayAccumulator {
            var date: Date
            var sessions: Int = 0
            var tokens: Int = 0
            var requests: Int = 0
        }

        var dailyMap: [String: CacheDayAccumulator] = [:]
        var sessionsToday = 0
        var sessionsLast7Days = 0
        var tokensToday = 0
        var tokensFromDaily7d = 0
        var latestDailyDate: Date?

        for entry in cache.dailyActivities {
            guard let dateStr = entry.date else { continue }
            let parsedDay = Self.parseDayKey(dateStr, calendar: calendar)
            let canonicalKey = parsedDay.map { DailyActivityPoint.dateKey(for: $0, calendar: calendar) } ?? dateStr
            let isToday = canonicalKey == todayKey
            let isWithin7d: Bool
            if isToday {
                isWithin7d = true
            } else if let parsedDay {
                isWithin7d = parsedDay >= sevenDayCutoff && parsedDay <= now.addingTimeInterval(86_400)
            } else {
                isWithin7d = false
            }

            if let parsedDay {
                var acc = dailyMap[canonicalKey] ?? CacheDayAccumulator(date: parsedDay)
                acc.sessions += entry.resolvedSessions
                acc.tokens += entry.resolvedTokens
                acc.requests += entry.resolvedMessages
                dailyMap[canonicalKey] = acc
                latestDailyDate = maxDate(latestDailyDate, parsedDay)
            }

            if isToday {
                sessionsToday += entry.resolvedSessions
                tokensToday += entry.resolvedTokens
            }
            if isWithin7d {
                sessionsLast7Days += entry.resolvedSessions
                tokensFromDaily7d += entry.resolvedTokens
            }
        }

        // Optional dailyModelTokens (used by some Claude Code versions for per-day token totals)
        for dayEntry in cache.dailyModelTokens ?? [] {
            guard let dateStr = dayEntry.date else { continue }
            let dayTotal = dayEntry.tokensByModel?.values.reduce(0, +) ?? 0
            let parsedDay = Self.parseDayKey(dateStr, calendar: calendar)
            let canonicalKey = parsedDay.map { DailyActivityPoint.dateKey(for: $0, calendar: calendar) } ?? dateStr

            if let parsedDay, dayTotal > 0 {
                var acc = dailyMap[canonicalKey] ?? CacheDayAccumulator(date: parsedDay)
                acc.tokens = max(acc.tokens, dayTotal)
                dailyMap[canonicalKey] = acc
                latestDailyDate = maxDate(latestDailyDate, parsedDay)
            }

            if canonicalKey == todayKey {
                tokensToday = max(tokensToday, dayTotal)
            }
            if let parsedDay,
               parsedDay >= sevenDayCutoff && parsedDay <= now.addingTimeInterval(86_400) {
                tokensFromDaily7d += dayTotal
            }
        }

        if cache.dailyActivities.isEmpty, let totalSessions = cache.totalSessions, totalSessions > 0 {
            sessionsLast7Days = totalSessions
        }

        var totalInput = 0
        var totalOutput = 0
        var totalCached = 0
        var perModel: [ModelBreakdown] = []

        for (modelID, usage) in cache.resolvedModelUsage {
            let input = max(0, usage.resolvedInputTokens)
            let output = max(0, usage.resolvedOutputTokens)
            let cached = max(0, usage.resolvedCacheReadTokens + usage.resolvedCacheCreationTokens)
            let requests = usage.resolvedTotalRequests
            totalInput += input
            totalOutput += output
            totalCached += cached

            if input + output + cached > 0 || (requests ?? 0) > 0 {
                perModel.append(
                    ModelBreakdown(
                        id: modelID,
                        name: Self.formatLocalModelName(modelID),
                        usedPercent: nil,
                        resetsAt: nil,
                        inputTokens: input,
                        outputTokens: output,
                        cachedTokens: cached,
                        reasoningTokens: nil,
                        requestCount: requests
                    )
                )
            }
        }

        perModel.sort { lhs, rhs in
            let lTotal = lhs.totalTokens ?? 0
            let rTotal = rhs.totalTokens ?? 0
            if lTotal != rTotal { return lTotal > rTotal }
            return lhs.id < rhs.id
        }

        let dailyPoints: [DailyActivityPoint] = dailyMap
            .compactMap { key, acc -> DailyActivityPoint? in
                guard acc.sessions > 0 || acc.tokens > 0 || acc.requests > 0 else { return nil }
                return DailyActivityPoint(
                    id: key,
                    date: acc.date,
                    provider: .claude,
                    sessions: acc.sessions,
                    tokens: acc.tokens,
                    requests: acc.requests
                )
            }
            .sorted { $0.id < $1.id }

        let modelTotalTokens = totalInput + totalOutput + totalCached
        let totalTokens7d = modelTotalTokens > 0 ? modelTotalTokens : tokensFromDaily7d

        let lastActivity: Date? = cache.resolvedLastUpdatedDate
            ?? latestDailyDate
            ?? fileSystem.modificationDate(at: url)

        let hasAnyData = sessionsToday > 0
            || sessionsLast7Days > 0
            || tokensToday > 0
            || totalTokens7d > 0
            || !perModel.isEmpty
            || !dailyPoints.isEmpty
            || (cache.totalMessages ?? 0) > 0

        guard hasAnyData else { return nil }

        return LocalUsageStats(
            sessionsToday: sessionsToday,
            sessionsLast7Days: sessionsLast7Days,
            totalTokensToday: tokensToday,
            totalTokensLast7Days: totalTokens7d,
            inputTokensLast7Days: totalInput,
            outputTokensLast7Days: totalOutput,
            cachedTokensLast7Days: totalCached,
            lastActivityAt: lastActivity,
            perModel: perModel,
            dailyActivity: dailyPoints,
            topProjects: []
        )
    }

    private func loadProjectsJSONLStats(under projectsDirectory: URL, now: Date) -> LocalUsageStats? {
        let sevenDaysAgo = now.addingTimeInterval(-Self.sevenDaysInterval)
        let ninetyDaysAgo = now.addingTimeInterval(-Self.ninetyDaysInterval)
        let files = fileSystem.listFiles(
            under: projectsDirectory,
            matchingExtension: "jsonl",
            modifiedSince: ninetyDaysAgo,
            maxFiles: Self.maxProjectJSONLFiles
        )
        guard !files.isEmpty else { return nil }

        let calendar = Calendar.current
        let decoder = JSONDecoder()

        struct DayBucket {
            var date: Date
            var sessions: Set<String> = []
            var tokens: Int = 0
            var requests: Int = 0
        }

        struct ProjectAccumulator {
            var name: String
            var path: String
            var sessions: Set<String> = []
            var tokens: Int = 0
            var lastActiveAt: Date?
        }

        var sessionsToday: Set<String> = []
        var sessionsLast7Days: Set<String> = []
        var totalTokensToday = 0
        var inputLast7Days = 0
        var outputLast7Days = 0
        var cachedLast7Days = 0
        var lastActivityAt: Date?
        var modelTotals: [String: ModelAccumulator] = [:]
        var dailyBuckets: [String: DayBucket] = [:]
        var projectTotals: [String: ProjectAccumulator] = [:]
        var foundAnyEntry = false

        for fileURL in files {
            guard let data = try? fileSystem.readData(at: fileURL), !data.isEmpty else {
                continue
            }
            let fileFallbackDate = fileSystem.modificationDate(at: fileURL)
            let defaultSessionKey = fileURL.standardizedFileURL.path
            let folderProject = Self.decodeProjectFolder(
                from: fileURL,
                projectsRoot: projectsDirectory,
                homeDirectory: homeDirectory
            )

            // Deduplicate streaming chunks that share the same non-empty message.id within a file.
            var dedupedByMessageID: [String: ParsedAssistantEntry] = [:]
            var unkeyedEntries: [ParsedAssistantEntry] = []
            var discoveredFileCwd: String?

            let rawText = String(decoding: data, as: UTF8.self)
            for rawLine in rawText.split(whereSeparator: \.isNewline) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.first == "{",
                      let lineData = trimmed.data(using: .utf8),
                      let entry = try? decoder.decode(ClaudeJSONLLine.self, from: lineData) else {
                    continue
                }

                let lineCwd = Self.normalizeProjectPath(entry.cwd)
                if discoveredFileCwd == nil, let lineCwd {
                    discoveredFileCwd = lineCwd
                }

                guard entry.type == "assistant",
                      let message = entry.message,
                      let usage = message.usage else {
                    continue
                }

                let timestamp = Self.parseISO8601Date(entry.timestamp) ?? fileFallbackDate
                if let timestamp {
                    guard timestamp >= ninetyDaysAgo, timestamp <= now.addingTimeInterval(300) else {
                        continue
                    }
                }

                let input = max(0, usage.inputTokens ?? 0)
                let output = max(0, usage.outputTokens ?? 0)
                let cacheRead = max(0, usage.cacheReadInputTokens ?? 0)
                let cacheCreate = max(0, usage.cacheCreationInputTokens ?? 0)
                let cached = cacheRead + cacheCreate
                let total = input + output + cached
                guard total > 0 else { continue }

                let sessionKey = (entry.sessionId?.isEmpty == false ? entry.sessionId! : defaultSessionKey)
                let modelKey = (message.model?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "claude"
                let parsed = ParsedAssistantEntry(
                    sessionKey: sessionKey,
                    modelID: modelKey,
                    projectCwd: lineCwd,
                    timestamp: timestamp,
                    inputTokens: input,
                    outputTokens: output,
                    cachedTokens: cached
                )

                if let msgID = message.id, !msgID.isEmpty {
                    if let existing = dedupedByMessageID[msgID] {
                        if parsed.totalTokens >= existing.totalTokens {
                            dedupedByMessageID[msgID] = parsed
                        }
                    } else {
                        dedupedByMessageID[msgID] = parsed
                    }
                } else {
                    unkeyedEntries.append(parsed)
                }
            }

            let allFileEntries = unkeyedEntries + Array(dedupedByMessageID.values)
            for item in allFileEntries {
                foundAnyEntry = true

                // Strict 7-day and today counters
                let isWithin7d: Bool
                if let timestamp = item.timestamp {
                    lastActivityAt = maxDate(lastActivityAt, timestamp)
                    isWithin7d = timestamp >= sevenDaysAgo
                    if calendar.isDate(timestamp, inSameDayAs: now) {
                        sessionsToday.insert(item.sessionKey)
                        totalTokensToday += item.totalTokens
                    }

                    // Daily activity bucketing across full 90d window
                    let dayStart = calendar.startOfDay(for: timestamp)
                    let dayKey = DailyActivityPoint.dateKey(for: dayStart, calendar: calendar)
                    var bucket = dailyBuckets[dayKey] ?? DayBucket(date: dayStart)
                    bucket.sessions.insert(item.sessionKey)
                    bucket.tokens += item.totalTokens
                    bucket.requests += 1
                    dailyBuckets[dayKey] = bucket
                } else {
                    isWithin7d = true
                }

                if isWithin7d {
                    sessionsLast7Days.insert(item.sessionKey)
                    inputLast7Days += item.inputTokens
                    outputLast7Days += item.outputTokens
                    cachedLast7Days += item.cachedTokens
                }

                // Per-model breakdown across full scanned 90d history
                var acc = modelTotals[item.modelID] ?? ModelAccumulator()
                acc.inputTokens += item.inputTokens
                acc.outputTokens += item.outputTokens
                acc.cachedTokens += item.cachedTokens
                acc.requestCount += 1
                modelTotals[item.modelID] = acc

                // Project activity attribution across full scanned 90d history
                let resolvedProject: (name: String, path: String)?
                if let cwd = item.projectCwd ?? discoveredFileCwd {
                    let name = URL(fileURLWithPath: cwd).lastPathComponent
                    resolvedProject = (name.isEmpty ? cwd : name, cwd)
                } else {
                    resolvedProject = folderProject
                }

                if let resolvedProject, !resolvedProject.name.isEmpty {
                    let key = (resolvedProject.path.isEmpty ? resolvedProject.name : resolvedProject.path).lowercased()
                    var proj = projectTotals[key] ?? ProjectAccumulator(
                        name: resolvedProject.name,
                        path: resolvedProject.path
                    )
                    proj.sessions.insert(item.sessionKey)
                    proj.tokens += item.totalTokens
                    if let timestamp = item.timestamp {
                        proj.lastActiveAt = maxDate(proj.lastActiveAt, timestamp)
                    }
                    projectTotals[key] = proj
                }
            }
        }

        guard foundAnyEntry else { return nil }

        let perModel = modelTotals
            .map { modelID, acc in
                ModelBreakdown(
                    id: modelID,
                    name: Self.formatLocalModelName(modelID),
                    usedPercent: nil,
                    resetsAt: nil,
                    inputTokens: acc.inputTokens,
                    outputTokens: acc.outputTokens,
                    cachedTokens: acc.cachedTokens,
                    reasoningTokens: nil,
                    requestCount: acc.requestCount
                )
            }
            .sorted { lhs, rhs in
                let lTotal = lhs.totalTokens ?? 0
                let rTotal = rhs.totalTokens ?? 0
                if lTotal != rTotal { return lTotal > rTotal }
                return lhs.id < rhs.id
            }

        let dailyPoints = dailyBuckets
            .map { key, bucket in
                DailyActivityPoint(
                    id: key,
                    date: bucket.date,
                    provider: .claude,
                    sessions: bucket.sessions.count,
                    tokens: bucket.tokens,
                    requests: bucket.requests
                )
            }
            .sorted { $0.id < $1.id }

        let topProjects = projectTotals.values
            .map { proj in
                ProjectActivityStat(
                    name: proj.name,
                    path: proj.path,
                    provider: .claude,
                    sessions: proj.sessions.count,
                    tokens: proj.tokens,
                    lastActiveAt: proj.lastActiveAt
                )
            }
            .sorted { lhs, rhs in
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                if lhs.sessions != rhs.sessions { return lhs.sessions > rhs.sessions }
                let ld = lhs.lastActiveAt ?? .distantPast
                let rd = rhs.lastActiveAt ?? .distantPast
                if ld != rd { return ld > rd }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            .prefix(Self.maxTopProjects)

        let totalLast7Days = inputLast7Days + outputLast7Days + cachedLast7Days
        return LocalUsageStats(
            sessionsToday: sessionsToday.count,
            sessionsLast7Days: sessionsLast7Days.count,
            totalTokensToday: totalTokensToday,
            totalTokensLast7Days: totalLast7Days,
            inputTokensLast7Days: inputLast7Days,
            outputTokensLast7Days: outputLast7Days,
            cachedTokensLast7Days: cachedLast7Days,
            lastActivityAt: lastActivityAt,
            perModel: perModel,
            dailyActivity: dailyPoints,
            topProjects: Array(topProjects)
        )
    }

    private static func normalizeProjectPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    private static func decodeProjectFolder(
        from fileURL: URL,
        projectsRoot: URL,
        homeDirectory: URL
    ) -> (name: String, path: String)? {
        let rootPath = projectsRoot.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard filePath.hasPrefix(prefix) else { return nil }

        let relative = filePath.dropFirst(prefix.count)
        guard let firstComponent = relative.split(separator: "/").first else { return nil }
        let folderName = String(firstComponent)
        guard !folderName.isEmpty, !folderName.hasSuffix(".jsonl") else { return nil }

        guard folderName.hasPrefix("-") else {
            return (folderName, folderName)
        }

        let commonContainers = [
            "Documents", "Desktop", "Projects", "Developer", "Code", "Downloads",
            "Workspace", "Work", "dev", "src", "repos", "workspace", "work", "github", "git"
        ]

        let homePath = normalizeProjectPath(homeDirectory.standardizedFileURL.path) ?? homeDirectory.standardizedFileURL.path
        let homeEncoded = homePath.replacingOccurrences(of: "/", with: "-")
        if !homeEncoded.isEmpty, folderName.hasPrefix(homeEncoded) {
            let suffix = String(folderName.dropFirst(homeEncoded.count))
            if suffix.isEmpty {
                let name = URL(fileURLWithPath: homePath).lastPathComponent
                return (name.isEmpty ? homePath : name, homePath)
            }
            if suffix.hasPrefix("-") {
                for container in commonContainers {
                    let marker = "-\(container)-"
                    if suffix.hasPrefix(marker) {
                        let projectName = String(suffix.dropFirst(marker.count))
                        if !projectName.isEmpty {
                            return (projectName, "\(homePath)/\(container)/\(projectName)")
                        }
                    }
                }
                let rest = String(suffix.dropFirst())
                if !rest.isEmpty {
                    return (rest, "\(homePath)/\(rest)")
                }
            }
        }

        if folderName.hasPrefix("-Users-") {
            let afterUsers = String(folderName.dropFirst("-Users-".count))
            if let dashIndex = afterUsers.firstIndex(of: "-") {
                let user = String(afterUsers[..<dashIndex])
                let remainder = String(afterUsers[dashIndex...])
                for container in commonContainers {
                    let marker = "-\(container)-"
                    if remainder.hasPrefix(marker) {
                        let projectName = String(remainder.dropFirst(marker.count))
                        if !projectName.isEmpty {
                            return (projectName, "/Users/\(user)/\(container)/\(projectName)")
                        }
                    }
                }
            }
        }

        let decodedPath = "/" + folderName.dropFirst().replacingOccurrences(of: "-", with: "/")
        let name = URL(fileURLWithPath: decodedPath).lastPathComponent
        return (name.isEmpty ? folderName : name, decodedPath)
    }

    private static func parseDayKey(_ value: String, calendar: Calendar) -> Date? {
        let parts = value.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        return calendar.date(from: comps)
    }

    private func maxDate(_ lhs: Date?, _ rhs: Date) -> Date {
        guard let lhs else { return rhs }
        return max(lhs, rhs)
    }
}

// MARK: - Internal State & Wire Models

private extension ClaudeProvider {
    struct OAuthCredentials: Sendable {
        let accessToken: String
        let expiresAt: Date?
        let planName: String?
        let rateLimitTier: String?

        func isUnexpired(at now: Date) -> Bool {
            guard let expiresAt else { return true }
            return expiresAt > now
        }
    }

    final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedCredentials: OAuthCredentials?
        private var keychainDenied = false
        private var cachedLiveSnapshot: ProviderUsageSnapshot?
        private var rateLimitedUntil: Date?
        private var rateLimitReason: String?

        func isKeychainDenied() -> Bool {
            lock.withLock { keychainDenied }
        }

        func markKeychainDenied() {
            lock.withLock { keychainDenied = true }
        }

        func validCachedCredentials(at now: Date) -> OAuthCredentials? {
            lock.withLock {
                guard let cached = cachedCredentials else { return nil }
                if cached.isUnexpired(at: now) {
                    return cached
                }
                cachedCredentials = nil
                return nil
            }
        }

        func cacheCredentials(_ credentials: OAuthCredentials) {
            lock.withLock {
                cachedCredentials = credentials
            }
        }

        func invalidateCachedCredentials() {
            lock.withLock {
                cachedCredentials = nil
            }
        }

        func recordLiveSnapshot(_ snapshot: ProviderUsageSnapshot) {
            lock.withLock {
                cachedLiveSnapshot = snapshot
                rateLimitedUntil = nil
                rateLimitReason = nil
            }
        }

        func lastLiveSnapshot() -> ProviderUsageSnapshot? {
            lock.withLock { cachedLiveSnapshot }
        }

        func recordRateLimit(until: Date, reason: String) {
            lock.withLock {
                rateLimitedUntil = until
                rateLimitReason = reason
            }
        }

        func activeRateLimitReason(at now: Date) -> String? {
            lock.withLock {
                guard let until = rateLimitedUntil else { return nil }
                if now < until {
                    return rateLimitReason ?? "Rate limited (HTTP 429)"
                }
                rateLimitedUntil = nil
                rateLimitReason = nil
                return nil
            }
        }
    }

    enum FlexibleTimestamp: Decodable {
        case number(Double)
        case string(String)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let num = try? container.decode(Double.self) {
                self = .number(num)
            } else if let str = try? container.decode(String.self) {
                self = .string(str)
            } else {
                throw DecodingError.typeMismatch(
                    FlexibleTimestamp.self,
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Expected numeric or string timestamp"
                    )
                )
            }
        }
    }

    struct CredentialsContainer: Decodable {
        let claudeAiOauth: OAuthPayload?
        let claudeAiOauthSnake: OAuthPayload?
        let accessToken: String?
        let accessTokenSnake: String?
        let expiresAt: FlexibleTimestamp?
        let expiresAtSnake: FlexibleTimestamp?
        let subscriptionType: String?
        let subscriptionTypeSnake: String?
        let rateLimitTier: String?
        let rateLimitTierSnake: String?

        enum CodingKeys: String, CodingKey {
            case claudeAiOauth
            case claudeAiOauthSnake = "claude_ai_oauth"
            case accessToken
            case accessTokenSnake = "access_token"
            case expiresAt
            case expiresAtSnake = "expires_at"
            case subscriptionType
            case subscriptionTypeSnake = "subscription_type"
            case rateLimitTier
            case rateLimitTierSnake = "rate_limit_tier"
        }

        var resolvedOAuth: OAuthPayload? {
            if let nested = claudeAiOauth ?? claudeAiOauthSnake {
                return nested
            }
            if accessToken != nil || accessTokenSnake != nil {
                return OAuthPayload(
                    accessToken: accessToken,
                    accessTokenSnake: accessTokenSnake,
                    expiresAt: expiresAt,
                    expiresAtSnake: expiresAtSnake,
                    subscriptionType: subscriptionType,
                    subscriptionTypeSnake: subscriptionTypeSnake,
                    rateLimitTier: rateLimitTier,
                    rateLimitTierSnake: rateLimitTierSnake
                )
            }
            return nil
        }
    }

    struct OAuthPayload: Decodable {
        let accessToken: String?
        let accessTokenSnake: String?
        let expiresAt: FlexibleTimestamp?
        let expiresAtSnake: FlexibleTimestamp?
        let subscriptionType: String?
        let subscriptionTypeSnake: String?
        let rateLimitTier: String?
        let rateLimitTierSnake: String?

        enum CodingKeys: String, CodingKey {
            case accessToken
            case accessTokenSnake = "access_token"
            case expiresAt
            case expiresAtSnake = "expires_at"
            case subscriptionType
            case subscriptionTypeSnake = "subscription_type"
            case rateLimitTier
            case rateLimitTierSnake = "rate_limit_tier"
        }

        var resolvedAccessToken: String? { accessToken ?? accessTokenSnake }
        var resolvedExpiresAt: FlexibleTimestamp? { expiresAt ?? expiresAtSnake }
        var resolvedSubscriptionType: String? { subscriptionType ?? subscriptionTypeSnake }
        var resolvedRateLimitTier: String? { rateLimitTier ?? rateLimitTierSnake }
    }

    struct ClaudeUsageResponse: Decodable {
        let fiveHour: UsageBucket?
        let sevenDay: UsageBucket?
        let sevenDayOpus: UsageBucket?
        let sevenDaySonnet: UsageBucket?
        let sevenDayHaiku: UsageBucket?
        let extraUsage: ExtraUsagePayload?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
            case sevenDaySonnet = "seven_day_sonnet"
            case sevenDayHaiku = "seven_day_haiku"
            case extraUsage = "extra_usage"
        }
    }

    struct UsageBucket: Decodable {
        let utilization: Double
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }
    }

    struct ExtraUsagePayload: Decodable {
        let isEnabled: Bool
        let monthlyLimit: Double?
        let usedCredits: Double?
        let utilization: Double?
        let currency: String?

        enum CodingKeys: String, CodingKey {
            case isEnabled = "is_enabled"
            case monthlyLimit = "monthly_limit"
            case usedCredits = "used_credits"
            case utilization
            case currency
        }
    }

    struct ClaudeStatsCache: Decodable {
        let totalSessions: Int?
        let totalMessages: Int?
        let lastUpdated: FlexibleTimestamp?
        let lastComputedDate: String?
        let dailyActivities: [DailyActivityEntry]
        let dailyModelTokens: [DailyModelTokensEntry]?
        let resolvedModelUsage: [String: ModelUsageEntry]

        enum CodingKeys: String, CodingKey {
            case totalSessions
            case totalMessages
            case lastUpdated
            case lastComputedDate
            case dailyActivity
            case dailyModelTokens
            case modelUsage
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.totalSessions = try container.decodeIfPresent(Int.self, forKey: .totalSessions)
            self.totalMessages = try container.decodeIfPresent(Int.self, forKey: .totalMessages)
            self.lastUpdated = try container.decodeIfPresent(FlexibleTimestamp.self, forKey: .lastUpdated)
            self.lastComputedDate = try container.decodeIfPresent(String.self, forKey: .lastComputedDate)
            self.dailyModelTokens = try container.decodeIfPresent([DailyModelTokensEntry].self, forKey: .dailyModelTokens)

            if let array = try? container.decodeIfPresent([DailyActivityEntry].self, forKey: .dailyActivity) {
                self.dailyActivities = array
            } else if let dict = try? container.decodeIfPresent([String: DailyActivityEntry].self, forKey: .dailyActivity) {
                self.dailyActivities = dict.map { key, value in
                    value.withDateIfMissing(key)
                }
            } else {
                self.dailyActivities = []
            }

            if let dict = try? container.decodeIfPresent([String: ModelUsageEntry].self, forKey: .modelUsage) {
                self.resolvedModelUsage = dict
            } else if let array = try? container.decodeIfPresent([ModelUsageEntry].self, forKey: .modelUsage) {
                var mapped: [String: ModelUsageEntry] = [:]
                for entry in array {
                    if let key = entry.model, !key.isEmpty {
                        mapped[key] = entry
                    }
                }
                self.resolvedModelUsage = mapped
            } else {
                self.resolvedModelUsage = [:]
            }
        }

        var resolvedLastUpdatedDate: Date? {
            if let lastUpdated {
                switch lastUpdated {
                case .number(let num):
                    return ClaudeProvider.parseExpiresAt(num)
                case .string(let str):
                    return ClaudeProvider.parseISO8601Date(str)
                        ?? ClaudeProvider.parseDayKey(str, calendar: Calendar.current)
                }
            }
            if let lastComputedDate {
                return ClaudeProvider.parseISO8601Date(lastComputedDate)
                    ?? ClaudeProvider.parseDayKey(lastComputedDate, calendar: Calendar.current)
            }
            return nil
        }
    }

    struct DailyActivityEntry: Decodable {
        let date: String?
        let sessionCount: Int?
        let sessions: Int?
        let messageCount: Int?
        let totalTokens: Int?
        let tokens: Int?

        var resolvedSessions: Int { max(0, sessionCount ?? sessions ?? 0) }
        var resolvedTokens: Int { max(0, totalTokens ?? tokens ?? 0) }
        var resolvedMessages: Int { max(0, messageCount ?? 0) }

        func withDateIfMissing(_ key: String) -> DailyActivityEntry {
            DailyActivityEntry(
                date: date ?? key,
                sessionCount: sessionCount,
                sessions: sessions,
                messageCount: messageCount,
                totalTokens: totalTokens,
                tokens: tokens
            )
        }
    }

    struct DailyModelTokensEntry: Decodable {
        let date: String?
        let tokensByModel: [String: Int]?
    }

    struct ModelUsageEntry: Decodable {
        let model: String?
        let inputTokens: Int?
        let inputTokensSnake: Int?
        let outputTokens: Int?
        let outputTokensSnake: Int?
        let cacheReadInputTokens: Int?
        let cacheReadInputTokensSnake: Int?
        let cacheCreationInputTokens: Int?
        let cacheCreationInputTokensSnake: Int?
        let totalRequests: Int?
        let totalRequestsSnake: Int?
        let requests: Int?
        let requestCount: Int?

        enum CodingKeys: String, CodingKey {
            case model
            case inputTokens
            case inputTokensSnake = "input_tokens"
            case outputTokens
            case outputTokensSnake = "output_tokens"
            case cacheReadInputTokens
            case cacheReadInputTokensSnake = "cache_read_input_tokens"
            case cacheCreationInputTokens
            case cacheCreationInputTokensSnake = "cache_creation_input_tokens"
            case totalRequests
            case totalRequestsSnake = "total_requests"
            case requests
            case requestCount
        }

        var resolvedInputTokens: Int { inputTokens ?? inputTokensSnake ?? 0 }
        var resolvedOutputTokens: Int { outputTokens ?? outputTokensSnake ?? 0 }
        var resolvedCacheReadTokens: Int { cacheReadInputTokens ?? cacheReadInputTokensSnake ?? 0 }
        var resolvedCacheCreationTokens: Int { cacheCreationInputTokens ?? cacheCreationInputTokensSnake ?? 0 }
        var resolvedTotalRequests: Int? { totalRequests ?? totalRequestsSnake ?? requests ?? requestCount }
    }

    struct ClaudeJSONLLine: Decodable {
        let type: String?
        let sessionId: String?
        let cwd: String?
        let timestamp: String?
        let message: AssistantMessage?
    }

    struct AssistantMessage: Decodable {
        let id: String?
        let model: String?
        let usage: AssistantUsage?
    }

    struct AssistantUsage: Decodable {
        let inputTokens: Int?
        let outputTokens: Int?
        let cacheReadInputTokens: Int?
        let cacheCreationInputTokens: Int?

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case cacheReadInputTokens = "cache_read_input_tokens"
            case cacheCreationInputTokens = "cache_creation_input_tokens"
        }
    }

    struct ParsedAssistantEntry {
        let sessionKey: String
        let modelID: String
        let projectCwd: String?
        let timestamp: Date?
        let inputTokens: Int
        let outputTokens: Int
        let cachedTokens: Int

        var totalTokens: Int { inputTokens + outputTokens + cachedTokens }
    }

    struct ModelAccumulator {
        var inputTokens = 0
        var outputTokens = 0
        var cachedTokens = 0
        var requestCount = 0
    }
}

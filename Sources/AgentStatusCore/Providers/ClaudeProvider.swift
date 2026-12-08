import Foundation

public final class ClaudeProvider: UsageProvider, Sendable {
    public let id: ProviderID = .claude

    private static let usageEndpointURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let keychainService = "Claude Code-credentials"
    private static let betaHeaderValue = "oauth-2025-04-20"
    private static let userAgentValue = "claude-code/2.1.0"
    private static let maxProjectJSONLFiles = 200
    private static let maxTopProjects = 10
    private static let localStatsCacheTTL: TimeInterval = 60.0
    private static let sevenDaysInterval: TimeInterval = 7 * 86_400
    private static let oneEightyDaysInterval: TimeInterval = 180 * 86_400

    private let httpClient: any HTTPClient
    private let keychain: any KeychainReading
    private let fileSystem: any FileSystemReading
    private let homeDirectory: URL
    private let processRunner: (any ProcessRunning)?
    private let cliResolver: CLIPathResolver
    private let state = StateBox()

    public convenience init() {
        let fs = LocalFileSystemReader()
        self.init(
            httpClient: URLSessionHTTPClient(),
            keychain: MacKeychainReader(),
            fileSystem: fs,
            homeDirectory: nil,
            processRunner: FoundationProcessRunner(),
            cliResolver: CLIPathResolver(fileSystem: fs)
        )
    }

    public init(
        httpClient: any HTTPClient,
        keychain: any KeychainReading = MacKeychainReader(),
        fileSystem: any FileSystemReading = LocalFileSystemReader(),
        homeDirectory: URL? = nil,
        processRunner: (any ProcessRunning)? = nil,
        cliResolver: CLIPathResolver? = nil
    ) {
        self.httpClient = httpClient
        self.keychain = keychain
        self.fileSystem = fileSystem
        self.homeDirectory = homeDirectory ?? fileSystem.homeDirectory
        self.processRunner = processRunner
        self.cliResolver = cliResolver ?? CLIPathResolver(fileSystem: fileSystem)
    }

    public func fetchSnapshot(now: Date) async -> ProviderUsageSnapshot {
        let localStats = loadLocalStats(now: now)
        let credentials = loadCredentials(now: now)
        let bootMeta = await resolveBootMetadata(credentials: credentials)
        let resolvedPlanName = bootMeta.planName ?? credentials?.planName
        let resolvedAccount = bootMeta.accountIdentifier

        guard let credentials else {
            let reason = state.isKeychainDenied()
                ? "Keychain access denied and no ~/.claude/.credentials.json found"
                : "No Claude OAuth credentials found"
            return ProviderUsageSnapshot(
                provider: .claude,
                status: .unauthenticated(hint: ProviderID.claude.signInHint),
                source: localStats != nil ? .localLogs : .none,
                planName: resolvedPlanName,
                accountIdentifier: resolvedAccount,
                modelBreakdowns: [],
                localStats: localStats,
                fetchedAt: now,
                statusMessage: reason
            )
        }

        if let activeReason = state.activeRateLimitReason(at: now) {
            return makeRateLimitedSnapshot(
                reason: activeReason,
                planName: resolvedPlanName,
                accountIdentifier: resolvedAccount,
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
                planName: resolvedPlanName,
                accountIdentifier: resolvedAccount,
                localStats: localStats,
                now: now
            )
        }

        switch response.statusCode {
        case 200:
            guard let payload = try? JSONDecoder().decode(ClaudeUsageResponse.self, from: data) else {
                return makeFallbackSnapshot(
                    reason: "Failed to decode Claude usage response",
                    planName: resolvedPlanName,
                    accountIdentifier: resolvedAccount,
                    localStats: localStats,
                    now: now
                )
            }
            let snapshot = buildLiveSnapshot(
                from: payload,
                planName: resolvedPlanName,
                accountIdentifier: resolvedAccount,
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
                planName: resolvedPlanName,
                accountIdentifier: resolvedAccount,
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
                planName: resolvedPlanName,
                accountIdentifier: resolvedAccount,
                localStats: localStats,
                now: now
            )

        default:
            return makeFallbackSnapshot(
                reason: "Claude API error (HTTP \(response.statusCode))",
                planName: resolvedPlanName,
                accountIdentifier: resolvedAccount,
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
        formatPlanName(subscriptionType: subscriptionType, rateLimitTier: nil)
    }

    static func formatPlanName(
        subscriptionType: String?,
        rateLimitTier: String?
    ) -> String? {
        let sub = subscriptionType?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tier = rateLimitTier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let subLower = sub.lowercased()
        let tierLower = tier.lowercased()

        guard !subLower.isEmpty || !tierLower.isEmpty else { return nil }

        if subLower.contains("ultra") || tierLower.contains("ultra") {
            return "Ultra"
        }

        if let multiplier = extractMultiplier(from: tierLower) ?? extractMultiplier(from: subLower) {
            if subLower.contains("pro") && !tierLower.contains("max") {
                return "Pro (\(multiplier)x)"
            }
            return "Max (\(multiplier)x)"
        }

        if !subLower.isEmpty {
            switch subLower {
            case "max": return "Max"
            case "pro": return "Pro"
            case "team": return "Team"
            case "enterprise": return "Enterprise"
            case "free": return "Free"
            default:
                if sub == subLower {
                    return sub.replacingOccurrences(of: "_", with: " ").capitalized
                }
                return sub
            }
        }

        if tierLower.contains("max") { return "Max" }
        if tierLower.contains("pro") { return "Pro" }
        if tierLower.contains("team") { return "Team" }
        if tierLower.contains("enterprise") { return "Enterprise" }
        if tierLower.contains("free") { return "Free" }
        return tier.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private static func extractMultiplier(from text: String) -> Int? {
        guard !text.isEmpty else { return nil }
        let tokens = text.split { !$0.isLetter && !$0.isNumber }
        for token in tokens {
            guard token.count >= 2, token.last == "x" else { continue }
            let digits = token.dropLast()
            if let value = Int(digits), value > 1 {
                return value
            }
        }
        return nil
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
        accountIdentifier: String?,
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

        let headlineUsed = ProviderUsageSnapshot.mostConstrainedPercent(primaryWindow, secondaryWindow)
        let limitReached = (primaryWindow?.isLimitReached ?? false) || (secondaryWindow?.isLimitReached ?? false)
        let status = ProviderStatus.classify(usedPercent: headlineUsed, isLimitReached: limitReached)

        return ProviderUsageSnapshot(
            provider: .claude,
            status: status,
            source: .liveAPI,
            planName: planName,
            accountIdentifier: accountIdentifier,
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
        accountIdentifier: String?,
        localStats: LocalUsageStats?,
        now: Date
    ) -> ProviderUsageSnapshot {
        if let previous = state.lastLiveSnapshot() {
            return ProviderUsageSnapshot(
                provider: .claude,
                status: .stale(reason: reason),
                source: .cached,
                planName: previous.planName ?? planName,
                accountIdentifier: previous.accountIdentifier ?? accountIdentifier,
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
            accountIdentifier: accountIdentifier,
            modelBreakdowns: localStats?.perModel ?? [],
            localStats: localStats,
            fetchedAt: now,
            statusMessage: reason
        )
    }

    private func makeFallbackSnapshot(
        reason: String,
        planName: String?,
        accountIdentifier: String?,
        localStats: LocalUsageStats?,
        now: Date
    ) -> ProviderUsageSnapshot {
        if let localStats {
            return ProviderUsageSnapshot(
                provider: .claude,
                status: .healthy,
                source: .localLogs,
                planName: planName,
                accountIdentifier: accountIdentifier,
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
            accountIdentifier: accountIdentifier,
            localStats: nil,
            fetchedAt: now,
            statusMessage: reason
        )
    }

    // MARK: - Once-Per-Boot Static Plan & Account Metadata

    private func resolveBootMetadata(
        credentials: OAuthCredentials?
    ) async -> (planName: String?, accountIdentifier: String?) {
        let existing = state.bootMetadata()
        if existing.didProbe {
            return (existing.planName ?? credentials?.planName, existing.accountIdentifier)
        }

        var resolvedPlan = existing.planName ?? credentials?.planName
        var resolvedAccount = existing.accountIdentifier

        if let processRunner,
           let executable = cliResolver.resolve(executableName: "claude") {
            if let output = try? await processRunner.run(
                executableURL: executable,
                arguments: ["auth", "status"],
                timeout: 4.0
            ), output.exitCode == 0,
               let authStatus = try? JSONDecoder().decode(ClaudeAuthStatusPayload.self, from: output.stdout) {
                let cliTier = authStatus.planTier ?? authStatus.rateLimitTier
                let mergedTier = cliTier ?? credentials?.rateLimitTier
                let mergedSub = authStatus.subscriptionType ?? credentials?.subscriptionType
                if let formatted = Self.formatPlanName(subscriptionType: mergedSub, rateLimitTier: mergedTier) {
                    resolvedPlan = formatted
                }
                if let email = authStatus.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                    resolvedAccount = email
                }
            }
        }

        state.recordBootMetadata(planName: resolvedPlan, accountIdentifier: resolvedAccount)
        return (resolvedPlan, resolvedAccount)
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
            subscriptionType: oauth.resolvedSubscriptionType,
            planName: formatPlanName(
                subscriptionType: oauth.resolvedSubscriptionType,
                rateLimitTier: oauth.resolvedRateLimitTier
            ),
            rateLimitTier: oauth.resolvedRateLimitTier
        )
    }

    // MARK: - Local Stats & JSONL Parsing

    private func loadLocalStats(now: Date) -> LocalUsageStats? {
        let claudeDir = homeDirectory.appendingPathComponent(".claude", isDirectory: true)
        let statsCacheURL = claudeDir.appendingPathComponent("stats-cache.json")
        let projectsDir = claudeDir.appendingPathComponent("projects", isDirectory: true)

        let oneEightyDaysAgo = now.addingTimeInterval(-Self.oneEightyDaysInterval)
        let jsonlFiles = fileSystem.listFiles(
            under: projectsDir,
            matchingExtension: "jsonl",
            modifiedSince: oneEightyDaysAgo,
            maxFiles: Self.maxProjectJSONLFiles
        )
        let statsCacheMtime = fileSystem.fileExists(at: statsCacheURL)
            ? fileSystem.modificationDate(at: statsCacheURL)
            : nil
        let fileSignature = jsonlFiles.map { url in
            FileStamp(
                path: url.standardizedFileURL.path,
                modifiedAt: fileSystem.modificationDate(at: url)
            )
        }
        let dayKey = DailyActivityPoint.dateKey(for: now, calendar: Calendar.current)

        if let hit = state.cachedLocalStats(
            at: now,
            dayKey: dayKey,
            statsCacheMtime: statsCacheMtime,
            fileSignature: fileSignature,
            ttl: Self.localStatsCacheTTL
        ) {
            return hit
        }

        let cacheStats = loadStatsCache(at: statsCacheURL, now: now)
        let jsonlStats = loadProjectsJSONLStats(
            files: jsonlFiles,
            projectsDirectory: projectsDir,
            now: now
        )

        let resolved: LocalUsageStats?
        switch (jsonlStats, cacheStats) {
        case (nil, nil):
            resolved = nil
        case (let jsonl?, nil):
            resolved = jsonl
        case (nil, let cache?):
            resolved = cache
        case (let jsonl?, let cache?):
            let useJSONLTokens = jsonl.totalTokensLast7Days > 0
            let mergedDaily = Self.mergeDailyActivity(
                jsonl: jsonl.dailyActivity,
                cache: cache.dailyActivity
            )
            let mergedHourly = Self.mergeHourlyActivity(
                jsonl: jsonl.hourlyActivity,
                cache: cache.hourlyActivity
            )
            let mergedModels = Self.mergeModelBreakdowns(
                jsonl: jsonl.perModel,
                cache: cache.perModel
            )
            let mergedLongestSession = [jsonl.longestSessionSeconds, cache.longestSessionSeconds]
                .compactMap { $0 }
                .max()
            resolved = LocalUsageStats(
                sessionsToday: max(jsonl.sessionsToday, cache.sessionsToday),
                sessionsLast7Days: max(jsonl.sessionsLast7Days, cache.sessionsLast7Days),
                totalTokensToday: max(jsonl.totalTokensToday, cache.totalTokensToday),
                totalTokensLast7Days: useJSONLTokens ? jsonl.totalTokensLast7Days : cache.totalTokensLast7Days,
                inputTokensLast7Days: useJSONLTokens ? jsonl.inputTokensLast7Days : cache.inputTokensLast7Days,
                outputTokensLast7Days: useJSONLTokens ? jsonl.outputTokensLast7Days : cache.outputTokensLast7Days,
                cachedTokensLast7Days: useJSONLTokens ? jsonl.cachedTokensLast7Days : cache.cachedTokensLast7Days,
                lastActivityAt: [jsonl.lastActivityAt, cache.lastActivityAt].compactMap { $0 }.max(),
                perModel: mergedModels,
                dailyActivity: mergedDaily,
                topProjects: jsonl.topProjects,
                cacheWriteTokensLast7Days: useJSONLTokens ? jsonl.cacheWriteTokensLast7Days : cache.cacheWriteTokensLast7Days,
                totalInputTokensAllTime: Self.maxOptional(jsonl.totalInputTokensAllTime, cache.totalInputTokensAllTime),
                totalOutputTokensAllTime: Self.maxOptional(jsonl.totalOutputTokensAllTime, cache.totalOutputTokensAllTime),
                totalCacheReadTokensAllTime: Self.maxOptional(jsonl.totalCacheReadTokensAllTime, cache.totalCacheReadTokensAllTime),
                totalCacheWriteTokensAllTime: Self.maxOptional(jsonl.totalCacheWriteTokensAllTime, cache.totalCacheWriteTokensAllTime),
                totalSessionsAllTime: Self.maxOptional(jsonl.totalSessionsAllTime, cache.totalSessionsAllTime),
                longestSessionSeconds: mergedLongestSession,
                hourlyActivity: mergedHourly
            )
        }

        state.storeCachedLocalStats(
            CachedLocalStats(
                computedAt: now,
                dayKey: dayKey,
                statsCacheMtime: statsCacheMtime,
                fileSignature: fileSignature,
                stats: resolved
            )
        )
        return resolved
    }

    private static func maxOptional(_ lhs: Int?, _ rhs: Int?) -> Int? {
        switch (lhs, rhs) {
        case let (.some(a), .some(b)): max(a, b)
        case let (.some(a), .none): a
        case let (.none, .some(b)): b
        case (.none, .none): nil
        }
    }

    private static func mergeModelBreakdowns(
        jsonl: [ModelBreakdown],
        cache: [ModelBreakdown]
    ) -> [ModelBreakdown] {
        var merged: [String: ModelBreakdown] = [:]
        for model in cache {
            let key = model.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            merged[key] = model
        }
        for model in jsonl {
            let key = model.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            if let existing = merged[key] {
                merged[key] = ModelBreakdown(
                    id: existing.id,
                    name: existing.name,
                    usedPercent: existing.usedPercent ?? model.usedPercent,
                    resetsAt: existing.resetsAt ?? model.resetsAt,
                    inputTokens: maxOptional(existing.inputTokens, model.inputTokens),
                    outputTokens: maxOptional(existing.outputTokens, model.outputTokens),
                    cachedTokens: maxOptional(existing.cachedTokens, model.cachedTokens),
                    reasoningTokens: maxOptional(existing.reasoningTokens, model.reasoningTokens),
                    requestCount: maxOptional(existing.requestCount, model.requestCount)
                )
            } else {
                merged[key] = model
            }
        }
        return merged.values.sorted { lhs, rhs in
            let lTotal = lhs.totalTokens ?? 0
            let rTotal = rhs.totalTokens ?? 0
            if lTotal != rTotal { return lTotal > rTotal }
            return lhs.id < rhs.id
        }
    }

    private static func mergeHourlyActivity(
        jsonl: [Int: Int],
        cache: [Int: Int]
    ) -> [Int: Int] {
        var merged: [Int: Int] = [:]
        for (hour, count) in cache where (0...23).contains(hour) && count > 0 {
            merged[hour] = count
        }
        for (hour, count) in jsonl where (0...23).contains(hour) && count > 0 {
            merged[hour] = max(merged[hour] ?? 0, count)
        }
        return merged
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
                let mergedTokens = max(existing.tokens, point.tokens)

                let cacheSplitSum = existing.inputTokens + existing.outputTokens + existing.cacheReadTokens + existing.cacheWriteTokens
                let jsonlSplitSum = point.inputTokens + point.outputTokens + point.cacheReadTokens + point.cacheWriteTokens

                var mergedIn: Int
                var mergedOut: Int
                var mergedCR: Int
                var mergedCW: Int
                if jsonlSplitSum >= cacheSplitSum && jsonlSplitSum > 0 {
                    mergedIn = point.inputTokens
                    mergedOut = point.outputTokens
                    mergedCR = point.cacheReadTokens
                    mergedCW = point.cacheWriteTokens
                } else if cacheSplitSum > 0 {
                    mergedIn = existing.inputTokens
                    mergedOut = existing.outputTokens
                    mergedCR = existing.cacheReadTokens
                    mergedCW = existing.cacheWriteTokens
                } else {
                    mergedIn = 0
                    mergedOut = 0
                    mergedCR = 0
                    mergedCW = 0
                }

                let chosenSplit = mergedIn + mergedOut + mergedCR + mergedCW
                if mergedTokens > chosenSplit && chosenSplit > 0 {
                    let scale = Double(mergedTokens) / Double(chosenSplit)
                    mergedIn = Int((Double(mergedIn) * scale).rounded())
                    mergedOut = Int((Double(mergedOut) * scale).rounded())
                    mergedCW = Int((Double(mergedCW) * scale).rounded())
                    mergedCR = max(0, mergedTokens - mergedIn - mergedOut - mergedCW)
                }

                var mergedModels = existing.modelTokens
                for (modelName, count) in point.modelTokens {
                    mergedModels[modelName] = max(mergedModels[modelName] ?? 0, count)
                }

                var mergedProjects = existing.projectSessions
                for (projectPath, count) in point.projectSessions {
                    mergedProjects[projectPath] = max(mergedProjects[projectPath] ?? 0, count)
                }

                merged[point.id] = DailyActivityPoint(
                    id: point.id,
                    date: point.date,
                    provider: .claude,
                    sessions: max(existing.sessions, point.sessions),
                    tokens: mergedTokens,
                    requests: max(existing.requests, point.requests),
                    inputTokens: mergedIn,
                    outputTokens: mergedOut,
                    cacheReadTokens: mergedCR,
                    cacheWriteTokens: mergedCW,
                    modelTokens: mergedModels,
                    projectSessions: mergedProjects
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

        struct TokenSplitRatio {
            let inputFrac: Double
            let outputFrac: Double
            let cacheWriteFrac: Double
        }

        struct CacheDayAccumulator {
            var date: Date
            var sessions: Int = 0
            var tokens: Int = 0
            var requests: Int = 0
            var inputTokens: Int = 0
            var outputTokens: Int = 0
            var cacheReadTokens: Int = 0
            var cacheWriteTokens: Int = 0
            var modelTokens: [String: Int] = [:]
        }

        // Precompute per-model and blended 4-part token split ratios from modelUsage
        // so dailyModelTokens days have exact cache_read / cache_write / output / input attribution.
        var totalInput = 0
        var totalOutput = 0
        var totalCacheRead = 0
        var totalCacheWrite = 0
        var perModel: [ModelBreakdown] = []
        var modelSplitRatios: [String: TokenSplitRatio] = [:]

        for (modelID, usage) in cache.resolvedModelUsage {
            let input = max(0, usage.resolvedInputTokens)
            let output = max(0, usage.resolvedOutputTokens)
            let cacheRead = max(0, usage.resolvedCacheReadTokens)
            let cacheWrite = max(0, usage.resolvedCacheCreationTokens)
            let cachedCombined = cacheRead + cacheWrite
            let modelSum = input + output + cachedCombined
            let requests = usage.resolvedTotalRequests
            totalInput += input
            totalOutput += output
            totalCacheRead += cacheRead
            totalCacheWrite += cacheWrite

            if modelSum > 0 {
                let denom = Double(modelSum)
                modelSplitRatios[modelID.lowercased()] = TokenSplitRatio(
                    inputFrac: Double(input) / denom,
                    outputFrac: Double(output) / denom,
                    cacheWriteFrac: Double(cacheWrite) / denom
                )
            }

            if modelSum > 0 || (requests ?? 0) > 0 {
                perModel.append(
                    ModelBreakdown(
                        id: modelID,
                        name: Self.formatLocalModelName(modelID),
                        usedPercent: nil,
                        resetsAt: nil,
                        inputTokens: input,
                        outputTokens: output,
                        cachedTokens: cachedCombined,
                        reasoningTokens: nil,
                        requestCount: requests
                    )
                )
            }
        }

        let modelTotalTokens = totalInput + totalOutput + totalCacheRead + totalCacheWrite
        let blendedRatio: TokenSplitRatio? = modelTotalTokens > 0
            ? TokenSplitRatio(
                inputFrac: Double(totalInput) / Double(modelTotalTokens),
                outputFrac: Double(totalOutput) / Double(modelTotalTokens),
                cacheWriteFrac: Double(totalCacheWrite) / Double(modelTotalTokens)
            )
            : nil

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
                acc.requests += entry.resolvedRequests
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

        // Optional dailyModelTokens (used by Claude Code for per-day, per-model token totals)
        for dayEntry in cache.dailyModelTokens ?? [] {
            guard let dateStr = dayEntry.date else { continue }
            let tokensByModel = dayEntry.tokensByModel ?? [:]
            let dayTotal = tokensByModel.values.reduce(0, +)
            let parsedDay = Self.parseDayKey(dateStr, calendar: calendar)
            let canonicalKey = parsedDay.map { DailyActivityPoint.dateKey(for: $0, calendar: calendar) } ?? dateStr

            if let parsedDay, dayTotal > 0 {
                var acc = dailyMap[canonicalKey] ?? CacheDayAccumulator(date: parsedDay)
                acc.tokens = max(acc.tokens, dayTotal)
                var dayIn = 0
                var dayOut = 0
                var dayCR = 0
                var dayCW = 0
                var hasSplit = false

                for (rawModel, count) in tokensByModel where count > 0 {
                    let displayName = Self.formatLocalModelName(rawModel)
                    acc.modelTokens[displayName, default: 0] += count
                    if let ratio = modelSplitRatios[rawModel.lowercased()] ?? blendedRatio {
                        hasSplit = true
                        let mIn = Int((Double(count) * ratio.inputFrac).rounded())
                        let mOut = Int((Double(count) * ratio.outputFrac).rounded())
                        let mCW = Int((Double(count) * ratio.cacheWriteFrac).rounded())
                        let mCR = max(0, count - mIn - mOut - mCW)
                        dayIn += mIn
                        dayOut += mOut
                        dayCR += mCR
                        dayCW += mCW
                    }
                }

                if hasSplit {
                    acc.inputTokens = max(acc.inputTokens, dayIn)
                    acc.outputTokens = max(acc.outputTokens, dayOut)
                    acc.cacheReadTokens = max(acc.cacheReadTokens, dayCR)
                    acc.cacheWriteTokens = max(acc.cacheWriteTokens, dayCW)
                }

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

        perModel.sort { lhs, rhs in
            let lTotal = lhs.totalTokens ?? 0
            let rTotal = rhs.totalTokens ?? 0
            if lTotal != rTotal { return lTotal > rTotal }
            return lhs.id < rhs.id
        }

        let dailyPoints: [DailyActivityPoint] = dailyMap
            .compactMap { key, acc -> DailyActivityPoint? in
                guard acc.sessions > 0 || acc.tokens > 0 || acc.requests > 0 else { return nil }
                var pIn = acc.inputTokens
                var pOut = acc.outputTokens
                var pCR = acc.cacheReadTokens
                var pCW = acc.cacheWriteTokens
                if pIn + pOut + pCR + pCW == 0, acc.tokens > 0, let ratio = blendedRatio {
                    pIn = Int((Double(acc.tokens) * ratio.inputFrac).rounded())
                    pOut = Int((Double(acc.tokens) * ratio.outputFrac).rounded())
                    pCW = Int((Double(acc.tokens) * ratio.cacheWriteFrac).rounded())
                    pCR = max(0, acc.tokens - pIn - pOut - pCW)
                }
                return DailyActivityPoint(
                    id: key,
                    date: acc.date,
                    provider: .claude,
                    sessions: acc.sessions,
                    tokens: acc.tokens,
                    requests: acc.requests,
                    inputTokens: pIn,
                    outputTokens: pOut,
                    cacheReadTokens: pCR,
                    cacheWriteTokens: pCW,
                    modelTokens: acc.modelTokens,
                    projectSessions: [:]
                )
            }
            .sorted { $0.id < $1.id }

        let totalTokens7d = modelTotalTokens > 0 ? modelTotalTokens : tokensFromDaily7d
        let allDailySessions = dailyPoints.reduce(0) { $0 + $1.sessions }
        let allTimeSessionsCandidate = max(cache.totalSessions ?? 0, allDailySessions)
        let totalSessionsAllTime: Int? = allTimeSessionsCandidate > 0 ? allTimeSessionsCandidate : nil
        let longestSessionSeconds = cache.longestSession?.resolvedDurationSeconds
        let hourlyActivity = cache.resolvedHourCounts

        let lastActivity: Date? = cache.resolvedLastUpdatedDate
            ?? latestDailyDate
            ?? fileSystem.modificationDate(at: url)

        let hasAnyData = sessionsToday > 0
            || sessionsLast7Days > 0
            || tokensToday > 0
            || totalTokens7d > 0
            || !perModel.isEmpty
            || !dailyPoints.isEmpty
            || longestSessionSeconds != nil
            || !hourlyActivity.isEmpty
            || (cache.totalMessages ?? 0) > 0

        guard hasAnyData else { return nil }

        return LocalUsageStats(
            sessionsToday: sessionsToday,
            sessionsLast7Days: sessionsLast7Days,
            totalTokensToday: tokensToday,
            totalTokensLast7Days: totalTokens7d,
            inputTokensLast7Days: totalInput,
            outputTokensLast7Days: totalOutput,
            cachedTokensLast7Days: totalCacheRead,
            lastActivityAt: lastActivity,
            perModel: perModel,
            dailyActivity: dailyPoints,
            topProjects: [],
            cacheWriteTokensLast7Days: totalCacheWrite,
            totalInputTokensAllTime: modelTotalTokens > 0 ? totalInput : nil,
            totalOutputTokensAllTime: modelTotalTokens > 0 ? totalOutput : nil,
            totalCacheReadTokensAllTime: modelTotalTokens > 0 ? totalCacheRead : nil,
            totalCacheWriteTokensAllTime: modelTotalTokens > 0 ? totalCacheWrite : nil,
            totalSessionsAllTime: totalSessionsAllTime,
            longestSessionSeconds: longestSessionSeconds,
            hourlyActivity: hourlyActivity
        )
    }

    private func loadProjectsJSONLStats(
        files: [URL],
        projectsDirectory: URL,
        now: Date
    ) -> LocalUsageStats? {
        guard !files.isEmpty else { return nil }
        let sevenDaysAgo = now.addingTimeInterval(-Self.sevenDaysInterval)
        let oneEightyDaysAgo = now.addingTimeInterval(-Self.oneEightyDaysInterval)

        let calendar = Calendar.current
        let decoder = JSONDecoder()

        struct DayBucket {
            var date: Date
            var sessions: Set<String> = []
            var tokens: Int = 0
            var requests: Int = 0
            var inputTokens: Int = 0
            var outputTokens: Int = 0
            var cacheReadTokens: Int = 0
            var cacheWriteTokens: Int = 0
            var modelTokens: [String: Int] = [:]
            var projectSessions: [String: Set<String>] = [:]
            var dirProjectSessions: [String: Int] = [:]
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
        var sessionsAllScanned: Set<String> = []
        var totalTokensToday = 0
        var inputLast7Days = 0
        var outputLast7Days = 0
        var cacheReadLast7Days = 0
        var cacheWriteLast7Days = 0
        var inputAllScanned = 0
        var outputAllScanned = 0
        var cacheReadAllScanned = 0
        var cacheWriteAllScanned = 0
        var longestSessionSeconds: TimeInterval?
        var hourlyActivity: [Int: Int] = [:]
        var lastActivityAt: Date?
        var modelTotals: [String: ModelAccumulator] = [:]
        var dailyBuckets: [String: DayBucket] = [:]
        var projectTotals: [String: ProjectAccumulator] = [:]
        var scannedProjectFolders: Set<String> = []
        var discoveredCwdByFolder: [String: String] = [:]
        var foundAnyEntry = false

        for fileURL in files {
            guard let data = try? fileSystem.readData(at: fileURL), !data.isEmpty else {
                continue
            }
            let fileFallbackDate = fileSystem.modificationDate(at: fileURL)
            let defaultSessionKey = fileURL.standardizedFileURL.path
            let isSubagentFile = defaultSessionKey.contains("/subagents/")
            let projectFolderName = Self.projectFolderName(from: fileURL, projectsRoot: projectsDirectory)
            if let projectFolderName {
                scannedProjectFolders.insert(projectFolderName)
            }
            let folderProject = Self.decodeProjectFolder(
                from: fileURL,
                projectsRoot: projectsDirectory,
                homeDirectory: homeDirectory
            )

            // Deduplicate streaming chunks that share the same non-empty message.id within a file.
            var dedupedByMessageID: [String: ParsedAssistantEntry] = [:]
            var unkeyedEntries: [ParsedAssistantEntry] = []
            var discoveredFileCwd: String?
            var fileFirstTimestamp: Date?
            var fileLastTimestamp: Date?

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

                let explicitTimestamp = Self.parseISO8601Date(entry.timestamp)
                if let explicitTimestamp,
                   explicitTimestamp >= oneEightyDaysAgo,
                   explicitTimestamp <= now.addingTimeInterval(300) {
                    if let first = fileFirstTimestamp {
                        fileFirstTimestamp = min(first, explicitTimestamp)
                    } else {
                        fileFirstTimestamp = explicitTimestamp
                    }
                    if let last = fileLastTimestamp {
                        fileLastTimestamp = max(last, explicitTimestamp)
                    } else {
                        fileLastTimestamp = explicitTimestamp
                    }
                }

                guard entry.type == "assistant",
                      let message = entry.message,
                      let usage = message.usage else {
                    continue
                }

                let timestamp = explicitTimestamp ?? fileFallbackDate
                if let timestamp {
                    guard timestamp >= oneEightyDaysAgo, timestamp <= now.addingTimeInterval(300) else {
                        continue
                    }
                }

                let input = max(0, usage.inputTokens ?? 0)
                let output = max(0, usage.outputTokens ?? 0)
                let cacheRead = max(0, usage.cacheReadInputTokens ?? 0)
                let cacheCreate = max(0, usage.cacheCreationInputTokens ?? 0)
                let total = input + output + cacheRead + cacheCreate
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
                    cacheReadTokens: cacheRead,
                    cacheWriteTokens: cacheCreate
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

            if let projectFolderName, let discoveredFileCwd, discoveredCwdByFolder[projectFolderName] == nil {
                discoveredCwdByFolder[projectFolderName] = discoveredFileCwd
            }

            if let first = fileFirstTimestamp, let last = fileLastTimestamp {
                let span = last.timeIntervalSince(first)
                if span > 0 && span <= 90 * 86_400 {
                    longestSessionSeconds = longestSessionSeconds.map { max($0, span) } ?? span
                }
            }

            let allFileEntries = unkeyedEntries + Array(dedupedByMessageID.values)
            for item in allFileEntries {
                foundAnyEntry = true
                sessionsAllScanned.insert(item.sessionKey)
                inputAllScanned += item.inputTokens
                outputAllScanned += item.outputTokens
                cacheReadAllScanned += item.cacheReadTokens
                cacheWriteAllScanned += item.cacheWriteTokens

                // Resolve project once per entry (for both topProjects and per-day projectSessions)
                let resolvedProject: (name: String, path: String)?
                if let cwd = item.projectCwd ?? discoveredFileCwd {
                    let name = URL(fileURLWithPath: cwd).lastPathComponent
                    resolvedProject = (name.isEmpty ? cwd : name, cwd)
                } else {
                    resolvedProject = folderProject
                }
                let validProject: (name: String, path: String)? = {
                    guard let resolvedProject,
                          !resolvedProject.name.isEmpty,
                          !Self.isGenericRootProject(path: resolvedProject.path, homeDirectory: homeDirectory) else {
                        return nil
                    }
                    return resolvedProject
                }()

                // Strict 7-day and today counters
                let isWithin7d: Bool
                if let timestamp = item.timestamp {
                    lastActivityAt = maxDate(lastActivityAt, timestamp)
                    isWithin7d = timestamp >= sevenDaysAgo
                    if calendar.isDate(timestamp, inSameDayAs: now) {
                        sessionsToday.insert(item.sessionKey)
                        totalTokensToday += item.totalTokens
                    }

                    // Hourly activity (local calendar hour 0...23)
                    let hour = calendar.component(.hour, from: timestamp)
                    if (0...23).contains(hour) {
                        hourlyActivity[hour, default: 0] += 1
                    }

                    // Daily activity bucketing across full 180d window
                    let dayStart = calendar.startOfDay(for: timestamp)
                    let dayKey = DailyActivityPoint.dateKey(for: dayStart, calendar: calendar)
                    var bucket = dailyBuckets[dayKey] ?? DayBucket(date: dayStart)
                    if !isSubagentFile {
                        bucket.sessions.insert(item.sessionKey)
                        if let validProject {
                            bucket.projectSessions[validProject.path, default: []].insert(item.sessionKey)
                        }
                    } else if bucket.sessions.isEmpty {
                        // Ensure a day with only subagent entries still records activity
                        bucket.sessions.insert(item.sessionKey)
                    }
                    bucket.tokens += item.totalTokens
                    bucket.requests += 1
                    bucket.inputTokens += item.inputTokens
                    bucket.outputTokens += item.outputTokens
                    bucket.cacheReadTokens += item.cacheReadTokens
                    bucket.cacheWriteTokens += item.cacheWriteTokens
                    let modelDisplayName = Self.formatLocalModelName(item.modelID)
                    bucket.modelTokens[modelDisplayName, default: 0] += item.totalTokens
                    dailyBuckets[dayKey] = bucket
                } else {
                    isWithin7d = true
                }

                if isWithin7d {
                    sessionsLast7Days.insert(item.sessionKey)
                    inputLast7Days += item.inputTokens
                    outputLast7Days += item.outputTokens
                    cacheReadLast7Days += item.cacheReadTokens
                    cacheWriteLast7Days += item.cacheWriteTokens
                }

                // Per-model breakdown across full scanned 180d history
                var acc = modelTotals[item.modelID] ?? ModelAccumulator()
                acc.inputTokens += item.inputTokens
                acc.outputTokens += item.outputTokens
                acc.cachedTokens += item.cacheReadTokens + item.cacheWriteTokens
                acc.requestCount += 1
                modelTotals[item.modelID] = acc

                // Project activity attribution: track non-cached coding tokens (input + output)
                // and only top-level sessions (never inflating session count from /subagents/ files).
                if let validProject {
                    let key = (validProject.path.isEmpty ? validProject.name : validProject.path).lowercased()
                    var proj = projectTotals[key] ?? ProjectAccumulator(
                        name: validProject.name,
                        path: validProject.path
                    )
                    if !isSubagentFile {
                        proj.sessions.insert(item.sessionKey)
                    }
                    proj.tokens += item.inputTokens + item.outputTokens
                    if let timestamp = item.timestamp {
                        proj.lastActiveAt = maxDate(proj.lastActiveAt, timestamp)
                    }
                    projectTotals[key] = proj
                }
            }
        }

        // Fast directory-level scan across ALL project directories under ~/.claude/projects/
        // so projects outside the newest 200 JSONL files are still accurately counted by top-level sessions.
        let projectDirs = fileSystem.listDirectories(
            under: projectsDirectory,
            modifiedSince: nil,
            maxDirectories: 300
        )
        var mergedProjects: [String: (name: String, path: String, sessions: Int, tokens: Int, lastActiveAt: Date?)] = [:]
        for (key, acc) in projectTotals {
            mergedProjects[key] = (
                name: acc.name,
                path: acc.path,
                sessions: acc.sessions.count,
                tokens: acc.tokens,
                lastActiveAt: acc.lastActiveAt
            )
        }

        for dir in projectDirs {
            let folderName = dir.lastPathComponent
            let dirFiles = fileSystem.listFiles(
                under: dir,
                matchingExtension: "jsonl",
                modifiedSince: oneEightyDaysAgo,
                maxFiles: 500
            )
            let dirStandardPath = dir.standardizedFileURL.path
            let topLevelFiles = dirFiles.filter {
                $0.deletingLastPathComponent().standardizedFileURL.path == dirStandardPath
            }
            guard let newestTopFile = topLevelFiles.first else { continue }

            let resolvedProject: (name: String, path: String)?
            if let cachedCwd = discoveredCwdByFolder[folderName] {
                let name = URL(fileURLWithPath: cachedCwd).lastPathComponent
                resolvedProject = (name.isEmpty ? cachedCwd : name, cachedCwd)
            } else if !scannedProjectFolders.contains(folderName),
                      let sniffedCwd = sniffCwd(from: newestTopFile, decoder: decoder) {
                let name = URL(fileURLWithPath: sniffedCwd).lastPathComponent
                resolvedProject = (name.isEmpty ? sniffedCwd : name, sniffedCwd)
            } else {
                resolvedProject = Self.decodeProjectFolder(
                    from: newestTopFile,
                    projectsRoot: projectsDirectory,
                    homeDirectory: homeDirectory
                )
            }

            guard let resolvedProject,
                  !resolvedProject.name.isEmpty,
                  !Self.isGenericRootProject(path: resolvedProject.path, homeDirectory: homeDirectory) else {
                continue
            }

            let key = (resolvedProject.path.isEmpty ? resolvedProject.name : resolvedProject.path).lowercased()
            let newestModDate = fileSystem.modificationDate(at: newestTopFile)
            if var existing = mergedProjects[key] {
                existing.sessions = max(existing.sessions, topLevelFiles.count)
                if let newestModDate {
                    existing.lastActiveAt = maxDate(existing.lastActiveAt, newestModDate)
                }
                mergedProjects[key] = existing
            } else {
                mergedProjects[key] = (
                    name: resolvedProject.name,
                    path: resolvedProject.path,
                    sessions: topLevelFiles.count,
                    tokens: 0,
                    lastActiveAt: newestModDate
                )
            }

            // Attribute every top-level session file to its day in dailyBuckets.dirProjectSessions
            // so 7D / 30D / 180D windowed project rankings are exact across all project directories.
            for topFile in topLevelFiles {
                guard let modDate = fileSystem.modificationDate(at: topFile),
                      modDate >= oneEightyDaysAgo,
                      modDate <= now.addingTimeInterval(300) else {
                    continue
                }
                let dayStart = calendar.startOfDay(for: modDate)
                let dayKey = DailyActivityPoint.dateKey(for: dayStart, calendar: calendar)
                var bucket = dailyBuckets[dayKey] ?? DayBucket(date: dayStart)
                bucket.dirProjectSessions[resolvedProject.path, default: 0] += 1
                dailyBuckets[dayKey] = bucket
            }
        }

        guard foundAnyEntry || !mergedProjects.isEmpty else { return nil }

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
            .map { key, bucket -> DailyActivityPoint in
                var mergedProjectSessions: [String: Int] = bucket.dirProjectSessions
                for (path, sessSet) in bucket.projectSessions {
                    mergedProjectSessions[path] = max(mergedProjectSessions[path] ?? 0, sessSet.count)
                }
                let dirSessionSum = bucket.dirProjectSessions.values.reduce(0, +)
                let effectiveSessions = max(bucket.sessions.count, dirSessionSum)
                return DailyActivityPoint(
                    id: key,
                    date: bucket.date,
                    provider: .claude,
                    sessions: effectiveSessions,
                    tokens: bucket.tokens,
                    requests: bucket.requests,
                    inputTokens: bucket.inputTokens,
                    outputTokens: bucket.outputTokens,
                    cacheReadTokens: bucket.cacheReadTokens,
                    cacheWriteTokens: bucket.cacheWriteTokens,
                    modelTokens: bucket.modelTokens,
                    projectSessions: mergedProjectSessions
                )
            }
            .sorted { $0.id < $1.id }

        let topProjects = mergedProjects.values
            .filter { $0.sessions > 0 || $0.tokens > 0 }
            .map { proj in
                ProjectActivityStat(
                    name: proj.name,
                    path: proj.path,
                    provider: .claude,
                    sessions: proj.sessions,
                    tokens: proj.tokens,
                    lastActiveAt: proj.lastActiveAt
                )
            }
            .sorted { lhs, rhs in
                if lhs.sessions != rhs.sessions { return lhs.sessions > rhs.sessions }
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                let ld = lhs.lastActiveAt ?? .distantPast
                let rd = rhs.lastActiveAt ?? .distantPast
                if ld != rd { return ld > rd }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            .prefix(Self.maxTopProjects)

        let totalLast7Days = inputLast7Days + outputLast7Days + cacheReadLast7Days + cacheWriteLast7Days
        let totalAllScanned = inputAllScanned + outputAllScanned + cacheReadAllScanned + cacheWriteAllScanned
        return LocalUsageStats(
            sessionsToday: sessionsToday.count,
            sessionsLast7Days: sessionsLast7Days.count,
            totalTokensToday: totalTokensToday,
            totalTokensLast7Days: totalLast7Days,
            inputTokensLast7Days: inputLast7Days,
            outputTokensLast7Days: outputLast7Days,
            cachedTokensLast7Days: cacheReadLast7Days,
            lastActivityAt: lastActivityAt,
            perModel: perModel,
            dailyActivity: dailyPoints,
            topProjects: Array(topProjects),
            cacheWriteTokensLast7Days: cacheWriteLast7Days,
            totalInputTokensAllTime: totalAllScanned > 0 ? inputAllScanned : nil,
            totalOutputTokensAllTime: totalAllScanned > 0 ? outputAllScanned : nil,
            totalCacheReadTokensAllTime: totalAllScanned > 0 ? cacheReadAllScanned : nil,
            totalCacheWriteTokensAllTime: totalAllScanned > 0 ? cacheWriteAllScanned : nil,
            totalSessionsAllTime: sessionsAllScanned.isEmpty ? nil : sessionsAllScanned.count,
            longestSessionSeconds: longestSessionSeconds,
            hourlyActivity: hourlyActivity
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

    private static func projectFolderName(from fileURL: URL, projectsRoot: URL) -> String? {
        let rootPath = projectsRoot.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard filePath.hasPrefix(prefix) else { return nil }
        let relative = filePath.dropFirst(prefix.count)
        guard let firstComponent = relative.split(separator: "/").first else { return nil }
        let folderName = String(firstComponent)
        guard !folderName.isEmpty, !folderName.hasSuffix(".jsonl") else { return nil }
        return folderName
    }

    private static func isGenericRootProject(path: String, homeDirectory: URL) -> Bool {
        let normalized = (normalizeProjectPath(path) ?? path).lowercased()
        guard !normalized.isEmpty else { return true }
        let home = (normalizeProjectPath(homeDirectory.standardizedFileURL.path) ?? homeDirectory.standardizedFileURL.path).lowercased()
        let blocked: Set<String> = [
            "/",
            "/tmp",
            "/private/tmp",
            "/var",
            "/users",
            home,
            "\(home)/documents",
            "\(home)/desktop",
            "\(home)/downloads",
            "\(home)/.claude"
        ]
        return blocked.contains(normalized)
    }

    private func sniffCwd(from fileURL: URL, decoder: JSONDecoder) -> String? {
        guard let data = try? fileSystem.readData(at: fileURL), !data.isEmpty else {
            return nil
        }
        let slice = data.count > 16_384 ? data.prefix(16_384) : data[...]
        let text = String(decoding: slice, as: UTF8.self)
        var inspected = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            inspected += 1
            if inspected > 32 { break }
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.first == "{",
                  let lineData = trimmed.data(using: .utf8),
                  let entry = try? decoder.decode(ClaudeJSONLLine.self, from: lineData),
                  let cwd = Self.normalizeProjectPath(entry.cwd) else {
                continue
            }
            return cwd
        }
        return nil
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
        let subscriptionType: String?
        let planName: String?
        let rateLimitTier: String?

        func isUnexpired(at now: Date) -> Bool {
            guard let expiresAt else { return true }
            return expiresAt > now
        }
    }

    struct ClaudeAuthStatusPayload: Decodable {
        let loggedIn: Bool?
        let email: String?
        let subscriptionType: String?
        let planTier: String?
        let rateLimitTier: String?
    }

    struct FileStamp: Sendable, Equatable {
        let path: String
        let modifiedAt: Date?
    }

    struct CachedLocalStats: Sendable {
        let computedAt: Date
        let dayKey: String
        let statsCacheMtime: Date?
        let fileSignature: [FileStamp]
        let stats: LocalUsageStats?
    }

    final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedCredentials: OAuthCredentials?
        private var keychainDenied = false
        private var cachedLiveSnapshot: ProviderUsageSnapshot?
        private var rateLimitedUntil: Date?
        private var rateLimitReason: String?
        private var localStatsCache: CachedLocalStats?
        private var cachedPlanName: String?
        private var cachedAccountIdentifier: String?
        private var didProbeBootMetadata = false

        func bootMetadata() -> (didProbe: Bool, planName: String?, accountIdentifier: String?) {
            lock.withLock {
                (didProbeBootMetadata, cachedPlanName, cachedAccountIdentifier)
            }
        }

        func recordBootMetadata(planName: String?, accountIdentifier: String?) {
            lock.withLock {
                didProbeBootMetadata = true
                if let planName, !planName.isEmpty {
                    cachedPlanName = planName
                }
                if let accountIdentifier, !accountIdentifier.isEmpty {
                    cachedAccountIdentifier = accountIdentifier
                }
            }
        }

        func cachedLocalStats(
            at now: Date,
            dayKey: String,
            statsCacheMtime: Date?,
            fileSignature: [FileStamp],
            ttl: TimeInterval
        ) -> LocalUsageStats?? {
            lock.withLock {
                guard let cached = localStatsCache else { return nil }
                let age = now.timeIntervalSince(cached.computedAt)
                guard age >= 0,
                      age < ttl,
                      cached.dayKey == dayKey,
                      cached.statsCacheMtime == statsCacheMtime,
                      cached.fileSignature == fileSignature else {
                    return nil
                }
                return .some(cached.stats)
            }
        }

        func storeCachedLocalStats(_ entry: CachedLocalStats) {
            lock.withLock {
                localStatsCache = entry
            }
        }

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
        let longestSession: LongestSessionEntry?
        let resolvedHourCounts: [Int: Int]

        enum CodingKeys: String, CodingKey {
            case totalSessions
            case totalMessages
            case lastUpdated
            case lastComputedDate
            case dailyActivity
            case dailyModelTokens
            case modelUsage
            case longestSession
            case hourCounts
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.totalSessions = try container.decodeIfPresent(Int.self, forKey: .totalSessions)
            self.totalMessages = try container.decodeIfPresent(Int.self, forKey: .totalMessages)
            self.lastUpdated = try container.decodeIfPresent(FlexibleTimestamp.self, forKey: .lastUpdated)
            self.lastComputedDate = try container.decodeIfPresent(String.self, forKey: .lastComputedDate)
            self.dailyModelTokens = try container.decodeIfPresent([DailyModelTokensEntry].self, forKey: .dailyModelTokens)
            self.longestSession = try? container.decodeIfPresent(LongestSessionEntry.self, forKey: .longestSession)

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

            var parsedHours: [Int: Int] = [:]
            if let strDict = try? container.decodeIfPresent([String: Int].self, forKey: .hourCounts) {
                for (rawHour, count) in strDict where count > 0 {
                    if let hour = Int(rawHour.trimmingCharacters(in: .whitespacesAndNewlines)),
                       (0...23).contains(hour) {
                        parsedHours[hour] = max(parsedHours[hour] ?? 0, count)
                    }
                }
            }
            self.resolvedHourCounts = parsedHours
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

    struct LongestSessionEntry: Decodable {
        let duration: Double?
        let durationMs: Double?
        let durationMsSnake: Double?
        let durationSeconds: Double?
        let durationSecondsSnake: Double?

        enum CodingKeys: String, CodingKey {
            case duration
            case durationMs
            case durationMsSnake = "duration_ms"
            case durationSeconds
            case durationSecondsSnake = "duration_seconds"
        }

        var resolvedDurationSeconds: TimeInterval? {
            if let ms = durationMs ?? durationMsSnake, ms > 0 {
                let secs = ms / 1_000.0
                return secs <= 365 * 86_400 ? secs : nil
            }
            if let secs = durationSeconds ?? durationSecondsSnake, secs > 0 {
                return secs <= 365 * 86_400 ? secs : nil
            }
            if let raw = duration, raw > 0 {
                let secs = raw > 10_000_000 ? raw / 1_000.0 : raw
                return secs <= 365 * 86_400 ? secs : nil
            }
            return nil
        }
    }

    struct DailyActivityEntry: Decodable {
        let date: String?
        let sessionCount: Int?
        let sessions: Int?
        let messageCount: Int?
        let toolCallCount: Int?
        let totalTokens: Int?
        let tokens: Int?

        var resolvedSessions: Int { max(0, sessionCount ?? sessions ?? 0) }
        var resolvedTokens: Int { max(0, totalTokens ?? tokens ?? 0) }
        var resolvedRequests: Int {
            let msgs = max(0, messageCount ?? 0)
            return msgs > 0 ? msgs : max(0, toolCallCount ?? 0)
        }

        func withDateIfMissing(_ key: String) -> DailyActivityEntry {
            DailyActivityEntry(
                date: date ?? key,
                sessionCount: sessionCount,
                sessions: sessions,
                messageCount: messageCount,
                toolCallCount: toolCallCount,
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
        let cacheReadTokens: Int
        let cacheWriteTokens: Int

        var totalTokens: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }
    }

    struct ModelAccumulator {
        var inputTokens = 0
        var outputTokens = 0
        var cachedTokens = 0
        var requestCount = 0
    }
}

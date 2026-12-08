import Foundation

/// Fetches OpenAI Codex usage from the live ChatGPT Codex quota endpoint
/// (`GET https://chatgpt.com/backend-api/wham/usage`) and enriches / falls back
/// using bounded local session logs (`<CODEX_HOME>/sessions/**/*.jsonl`).
public final class CodexProvider: UsageProvider {
    public let id: ProviderID = .codex

    private static let whamUsageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    private static let maxSessionFiles = 250
    private static let sevenDayLookbackSeconds: TimeInterval = 7 * 86_400
    private static let historyLookbackSeconds: TimeInterval = 180 * 86_400
    private static let maxRealisticSessionDurationSeconds: TimeInterval = 30 * 86_400
    private static let maxTopProjects = 10

    private let httpClient: any HTTPClient
    private let fileSystem: any FileSystemReading
    private let codexHomeDirectory: URL?
    private let environment: [String: String]

    public init(
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        fileSystem: any FileSystemReading = LocalFileSystemReader(),
        codexHomeDirectory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.httpClient = httpClient
        self.fileSystem = fileSystem
        self.codexHomeDirectory = codexHomeDirectory
        self.environment = environment
    }

    public func fetchSnapshot(now: Date) async -> ProviderUsageSnapshot {
        let codexHome = resolvedCodexHome()
        let auth = loadAuthFile(codexHome: codexHome)
        let localScan = scanLocalSessions(codexHome: codexHome, now: now)

        // 1. Primary path: ChatGPT OAuth access token present -> live wham/usage API.
        if let accessToken = auth?.trimmedAccessToken {
            return await fetchLiveQuota(
                accessToken: accessToken,
                accountID: auth?.trimmedAccountID,
                fallbackEmail: auth?.decodedIDTokenEmail,
                localScan: localScan,
                now: now
            )
        }

        // 2. API-key-only mode: do not call ChatGPT OAuth endpoint; surface clean API-key mode + local stats.
        if auth?.isAPIKeyOnlyMode == true {
            return makeAPIKeySnapshot(localScan: localScan, now: now)
        }

        // 3. No auth credentials found: surface local JSONL rate limits if available, else unauthenticated.
        if let localFallback = makeLocalRateLimitSnapshot(
            localScan: localScan,
            accountIdentifier: auth?.decodedIDTokenEmail,
            statusMessage: "Showing local Codex session logs. \(ProviderID.codex.signInHint)",
            now: now
        ) {
            return localFallback
        }

        return ProviderUsageSnapshot(
            provider: .codex,
            status: .unauthenticated(hint: ProviderID.codex.signInHint),
            source: localScan.stats != nil ? .localLogs : .none,
            modelBreakdowns: localScan.stats?.perModel ?? [],
            localStats: localScan.stats,
            fetchedAt: now
        )
    }

    // MARK: - Live API Fetch

    private func fetchLiveQuota(
        accessToken: String,
        accountID: String?,
        fallbackEmail: String?,
        localScan: LocalSessionScanResult,
        now: Date
    ) async -> ProviderUsageSnapshot {
        var request = URLRequest(url: Self.whamUsageURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        do {
            let (data, response) = try await httpClient.data(for: request)
            let code = response.statusCode

            if code == 401 || code == 403 {
                if let fallback = makeLocalRateLimitSnapshot(
                    localScan: localScan,
                    accountIdentifier: fallbackEmail,
                    statusMessage: "Session token expired (HTTP \(code)) — showing recent local logs. \(ProviderID.codex.signInHint)",
                    now: now
                ) {
                    return fallback
                }
                return ProviderUsageSnapshot(
                    provider: .codex,
                    status: .unauthenticated(hint: ProviderID.codex.signInHint),
                    source: localScan.stats != nil ? .localLogs : .none,
                    accountIdentifier: fallbackEmail,
                    modelBreakdowns: localScan.stats?.perModel ?? [],
                    localStats: localScan.stats,
                    fetchedAt: now,
                    statusMessage: "Codex authentication expired (HTTP \(code))"
                )
            }

            guard (200..<300).contains(code) else {
                let reason = code == 429
                    ? "Rate limited by Codex API (HTTP 429)"
                    : "Codex API returned HTTP \(code)"
                if let fallback = makeLocalRateLimitSnapshot(
                    localScan: localScan,
                    accountIdentifier: fallbackEmail,
                    statusMessage: "\(reason) — showing recent local logs",
                    now: now
                ) {
                    return fallback
                }
                return ProviderUsageSnapshot(
                    provider: .codex,
                    status: .unavailable(reason: reason),
                    source: localScan.stats != nil ? .localLogs : .none,
                    accountIdentifier: fallbackEmail,
                    modelBreakdowns: localScan.stats?.perModel ?? [],
                    localStats: localScan.stats,
                    fetchedAt: now,
                    statusMessage: reason
                )
            }

            let decoded = try JSONDecoder().decode(WhamUsageResponse.self, from: data)
            return buildLiveSnapshot(
                response: decoded,
                fallbackEmail: fallbackEmail,
                localScan: localScan,
                now: now
            )
        } catch {
            let reason = "Offline or unable to reach Codex API"
            if let fallback = makeLocalRateLimitSnapshot(
                localScan: localScan,
                accountIdentifier: fallbackEmail,
                statusMessage: "\(reason) — showing recent local logs",
                now: now
            ) {
                return fallback
            }
            return ProviderUsageSnapshot(
                provider: .codex,
                status: .unavailable(reason: reason),
                source: localScan.stats != nil ? .localLogs : .none,
                accountIdentifier: fallbackEmail,
                modelBreakdowns: localScan.stats?.perModel ?? [],
                localStats: localScan.stats,
                fetchedAt: now,
                statusMessage: reason
            )
        }
    }

    private func buildLiveSnapshot(
        response: WhamUsageResponse,
        fallbackEmail: String?,
        localScan: LocalSessionScanResult,
        now: Date
    ) -> ProviderUsageSnapshot {
        let rateLimit = response.rateLimit
        let overallLimitReached = (rateLimit?.limitReached == true) || (rateLimit?.allowed == false)

        let rawPrimary = rateLimit?.primaryWindow
        let rawSecondary = rateLimit?.secondaryWindow

        let primaryIsLimitReached: Bool = {
            guard let rawPrimary else { return false }
            if (rawPrimary.usedPercent ?? 0) >= 100 { return true }
            if overallLimitReached && ((rawSecondary?.usedPercent ?? 0) < 100) { return true }
            return false
        }()

        let secondaryIsLimitReached: Bool = {
            guard let rawSecondary else { return false }
            if (rawSecondary.usedPercent ?? 0) >= 100 { return true }
            if overallLimitReached && rawPrimary == nil { return true }
            return false
        }()

        let primaryWindow = rawPrimary.flatMap { window in
            makeUsageWindow(
                id: "primary",
                rawUsedPercent: window.usedPercent,
                durationSeconds: window.limitWindowSeconds.map { Int($0.rounded()) },
                resetAtEpoch: window.resetAt,
                resetAfterSeconds: window.resetAfterSeconds,
                isLimitReached: primaryIsLimitReached,
                fallbackLabel: "Primary Window",
                now: now
            )
        }

        let secondaryWindow = rawSecondary.flatMap { window in
            makeUsageWindow(
                id: "secondary",
                rawUsedPercent: window.usedPercent,
                durationSeconds: window.limitWindowSeconds.map { Int($0.rounded()) },
                resetAtEpoch: window.resetAt,
                resetAfterSeconds: window.resetAfterSeconds,
                isLimitReached: secondaryIsLimitReached,
                fallbackLabel: "Secondary Window",
                now: now
            )
        }

        let headline = ProviderUsageSnapshot.mostConstrainedPercent(primaryWindow, secondaryWindow)
        let status = ProviderStatus.classify(usedPercent: headline, isLimitReached: overallLimitReached)
        let extraCredits = response.credits.map(Self.mapCredits)

        let email = response.email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedEmail = (email?.isEmpty == false ? email : nil) ?? fallbackEmail
        let planName = Self.formatPlanName(response.planType) ?? Self.formatPlanName(localScan.latestRateLimit?.planType)

        return ProviderUsageSnapshot(
            provider: .codex,
            status: status,
            source: .liveAPI,
            planName: planName,
            accountIdentifier: resolvedEmail,
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            modelBreakdowns: localScan.stats?.perModel ?? [],
            extraCredits: extraCredits,
            localStats: localScan.stats,
            fetchedAt: now
        )
    }

    // MARK: - API-Key & Local Fallback Snapshots

    private func makeAPIKeySnapshot(
        localScan: LocalSessionScanResult,
        now: Date
    ) -> ProviderUsageSnapshot {
        let localWindows = buildLocalRateLimitWindows(from: localScan.latestRateLimit, now: now)
        let hasLocalData = localScan.stats != nil || localWindows.primary != nil || localWindows.secondary != nil
        let headline = ProviderUsageSnapshot.mostConstrainedPercent(localWindows.primary, localWindows.secondary)
        let status: ProviderStatus = headline != nil
            ? ProviderStatus.classify(usedPercent: headline, isLimitReached: localWindows.isLimitReached)
            : .healthy

        let message = localScan.stats != nil
            ? "API key mode · local session activity"
            : "API key mode — pay-as-you-go usage (no ChatGPT quota windows)"

        return ProviderUsageSnapshot(
            provider: .codex,
            status: status,
            source: hasLocalData ? .localLogs : .none,
            planName: "API Key",
            primaryWindow: localWindows.primary,
            secondaryWindow: localWindows.secondary,
            modelBreakdowns: localScan.stats?.perModel ?? [],
            extraCredits: localScan.latestRateLimit?.credits.map(Self.mapCredits),
            localStats: localScan.stats,
            fetchedAt: now,
            statusMessage: message
        )
    }

    private func makeLocalRateLimitSnapshot(
        localScan: LocalSessionScanResult,
        accountIdentifier: String?,
        statusMessage: String,
        now: Date
    ) -> ProviderUsageSnapshot? {
        guard let rateLimit = localScan.latestRateLimit else {
            return nil
        }

        let windows = buildLocalRateLimitWindows(from: rateLimit, now: now)
        guard windows.primary != nil || windows.secondary != nil else {
            return nil
        }

        let headline = ProviderUsageSnapshot.mostConstrainedPercent(windows.primary, windows.secondary)
        let status = ProviderStatus.classify(usedPercent: headline, isLimitReached: windows.isLimitReached)

        return ProviderUsageSnapshot(
            provider: .codex,
            status: status,
            source: .localLogs,
            planName: Self.formatPlanName(rateLimit.planType),
            accountIdentifier: accountIdentifier,
            primaryWindow: windows.primary,
            secondaryWindow: windows.secondary,
            modelBreakdowns: localScan.stats?.perModel ?? [],
            extraCredits: rateLimit.credits.map(Self.mapCredits),
            localStats: localScan.stats,
            fetchedAt: now,
            statusMessage: statusMessage
        )
    }

    private func buildLocalRateLimitWindows(
        from rateLimit: LocalRateLimits?,
        now: Date
    ) -> (primary: UsageWindow?, secondary: UsageWindow?, isLimitReached: Bool) {
        guard let rateLimit else {
            return (nil, nil, false)
        }

        let reachedType = rateLimit.rateLimitReachedType?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitLimitReached = (reachedType?.isEmpty == false)

        let primary = rateLimit.primary.flatMap { window in
            let durationSeconds = window.windowMinutes.map { Int(($0 * 60.0).rounded()) }
            let isReached = (window.usedPercent ?? 0) >= 100 || (explicitLimitReached && (rateLimit.secondary?.usedPercent ?? 0) < 100)
            return makeUsageWindow(
                id: "primary",
                rawUsedPercent: window.usedPercent,
                durationSeconds: durationSeconds,
                resetAtEpoch: window.resolvedResetAt,
                resetAfterSeconds: nil,
                isLimitReached: isReached,
                fallbackLabel: "Primary Window",
                now: now
            )
        }

        let secondary = rateLimit.secondary.flatMap { window in
            let durationSeconds = window.windowMinutes.map { Int(($0 * 60.0).rounded()) }
            let isReached = (window.usedPercent ?? 0) >= 100 || (explicitLimitReached && rateLimit.primary == nil)
            return makeUsageWindow(
                id: "secondary",
                rawUsedPercent: window.usedPercent,
                durationSeconds: durationSeconds,
                resetAtEpoch: window.resolvedResetAt,
                resetAfterSeconds: nil,
                isLimitReached: isReached,
                fallbackLabel: "Secondary Window",
                now: now
            )
        }

        let overallLimitReached = explicitLimitReached
            || (primary?.isLimitReached == true)
            || (secondary?.isLimitReached == true)

        return (primary, secondary, overallLimitReached)
    }

    // MARK: - Codex Home & Auth Loading

    private func resolvedCodexHome() -> URL {
        if let codexHomeDirectory {
            return codexHomeDirectory
        }
        if let rawEnv = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawEnv.isEmpty {
            if rawEnv == "~" {
                return fileSystem.homeDirectory
            }
            if rawEnv.hasPrefix("~/") {
                let relative = String(rawEnv.dropFirst(2))
                return fileSystem.homeDirectory.appendingPathComponent(relative, isDirectory: true)
            }
            return URL(fileURLWithPath: rawEnv, isDirectory: true)
        }
        return fileSystem.homeDirectory.appendingPathComponent(".codex", isDirectory: true)
    }

    private func loadAuthFile(codexHome: URL) -> CodexAuthFile? {
        let authURL = codexHome.appendingPathComponent("auth.json", isDirectory: false)
        guard fileSystem.fileExists(at: authURL),
              let data = try? fileSystem.readData(at: authURL) else {
            return nil
        }
        return try? JSONDecoder().decode(CodexAuthFile.self, from: data)
    }

    // MARK: - Local Session JSONL Scanner

    private struct LocalSessionScanResult {
        let stats: LocalUsageStats?
        let latestRateLimit: LocalRateLimits?
    }

    private struct ModelAccumulator {
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var cachedTokens: Int = 0
        var reasoningTokens: Int = 0
        var requestCount: Int = 0
    }

    private struct DayAccumulator {
        let date: Date
        var sessions: Int = 0
        var tokens: Int = 0
        var requests: Int = 0
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var cacheReadTokens: Int = 0
        var cacheWriteTokens: Int = 0
        var modelTokens: [String: Int] = [:]
        var projectSessions: [String: Int] = [:]
    }

    private struct ProjectAccumulator {
        let name: String
        let path: String
        var sessions: Int = 0
        var tokens: Int = 0
        var lastActiveAt: Date?
    }

    private func scanLocalSessions(codexHome: URL, now: Date) -> LocalSessionScanResult {
        let sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        let cutoff7d = now.addingTimeInterval(-Self.sevenDayLookbackSeconds)
        let cutoff180d = now.addingTimeInterval(-Self.historyLookbackSeconds)
        let files = fileSystem.listFiles(
            under: sessionsDir,
            matchingExtension: "jsonl",
            modifiedSince: cutoff180d,
            maxFiles: Self.maxSessionFiles
        )

        guard !files.isEmpty else {
            return LocalSessionScanResult(stats: nil, latestRateLimit: nil)
        }

        let decoder = JSONDecoder()
        let calendar = Calendar.current
        let homePath = fileSystem.homeDirectory.standardizedFileURL.path

        var sessionsToday = 0
        var sessionsLast7Days = 0
        var sessionsLast180Days = 0
        var totalTokensToday = 0
        var totalTokensLast7Days = 0
        var inputTokensLast7Days = 0
        var outputTokensLast7Days = 0
        var cachedTokensLast7Days = 0
        var cacheWriteTokensLast7Days = 0
        var totalInputTokensAllTime = 0
        var totalOutputTokensAllTime = 0
        var totalCacheReadTokensAllTime = 0
        var totalCacheWriteTokensAllTime = 0
        var longestSessionSeconds: TimeInterval?
        var hourlyActivity: [Int: Int] = [:]
        var lastActivityAt: Date?
        var perModelMap: [String: ModelAccumulator] = [:]
        var dailyMap: [String: DayAccumulator] = [:]
        var projectMap: [String: ProjectAccumulator] = [:]

        var bestRateLimit: (timestamp: Date, value: LocalRateLimits)?

        for fileURL in files {
            guard let data = try? fileSystem.readData(at: fileURL), !data.isEmpty else {
                continue
            }

            let fileModDate = fileSystem.modificationDate(at: fileURL)
            let content = String(decoding: data, as: UTF8.self)

            var sessionModel: String?
            var sessionCwd: String?
            var finalTokenUsage: CodexTokenUsage?
            var tokenEventCount = 0
            var fileEarliestTimestamp: Date?
            var fileLatestTimestamp: Date?
            var fileHourlyCounts: [Int: Int] = [:]
            var sawValidEvent = false

            for rawLine in content.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, line.hasPrefix("{") else { continue }
                guard let lineData = line.data(using: .utf8),
                      let entry = try? decoder.decode(SessionJSONLEntry.self, from: lineData) else {
                    continue
                }

                sawValidEvent = true
                let eventDate = Self.parseISO8601Date(entry.timestamp)
                if let eventDate {
                    if let currentEarliest = fileEarliestTimestamp {
                        if eventDate < currentEarliest { fileEarliestTimestamp = eventDate }
                    } else {
                        fileEarliestTimestamp = eventDate
                    }
                    if let currentLatest = fileLatestTimestamp {
                        if eventDate > currentLatest { fileLatestTimestamp = eventDate }
                    } else {
                        fileLatestTimestamp = eventDate
                    }
                }

                switch entry.type {
                case "session_meta":
                    if sessionModel == nil,
                       let model = entry.payload?.model?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !model.isEmpty {
                        sessionModel = model
                    }
                    if let cwd = entry.payload?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !cwd.isEmpty {
                        sessionCwd = cwd
                    }

                case "turn_context":
                    if let model = entry.payload?.model?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !model.isEmpty {
                        sessionModel = model
                    }
                    if sessionCwd == nil,
                       let cwd = entry.payload?.cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !cwd.isEmpty {
                        sessionCwd = cwd
                    }

                case "event_msg":
                    guard entry.payload?.type == "token_count" else { continue }

                    // IMPORTANT: total_token_usage is cumulative per rollout file — overwrite so only
                    // the final non-nil token_count event in this file is counted.
                    if let usage = entry.payload?.info?.totalTokenUsage {
                        finalTokenUsage = usage
                        tokenEventCount += 1
                        if let eventDate {
                            let hour = calendar.component(.hour, from: eventDate)
                            fileHourlyCounts[hour, default: 0] += 1
                        }
                    }

                    if let rateLimits = entry.payload?.rateLimits,
                       rateLimits.primary != nil || rateLimits.secondary != nil {
                        let candidateTimestamp = eventDate ?? fileModDate ?? .distantPast
                        if let existing = bestRateLimit {
                            if candidateTimestamp > existing.timestamp {
                                bestRateLimit = (candidateTimestamp, rateLimits)
                            }
                        } else {
                            bestRateLimit = (candidateTimestamp, rateLimits)
                        }
                    }

                default:
                    continue
                }
            }

            guard sawValidEvent else { continue }

            let effectiveDate = fileLatestTimestamp
                ?? Self.parseSessionPathDate(from: fileURL, calendar: calendar)
                ?? fileModDate

            if let effectiveDate, effectiveDate < cutoff180d {
                continue
            }

            sessionsLast180Days += 1
            let isWithin7Days = effectiveDate.map { $0 >= cutoff7d } ?? true
            let isToday = effectiveDate.map { calendar.isDate($0, inSameDayAs: now) } ?? false

            if isWithin7Days {
                sessionsLast7Days += 1
            }
            if isToday {
                sessionsToday += 1
            }

            if let effectiveDate {
                if let existing = lastActivityAt {
                    if effectiveDate > existing { lastActivityAt = effectiveDate }
                } else {
                    lastActivityAt = effectiveDate
                }
            }

            // Track realistic session duration (guarding against negative or corrupted multi-month spans)
            if let earliest = fileEarliestTimestamp, let latest = fileLatestTimestamp {
                let duration = latest.timeIntervalSince(earliest)
                if duration > 0 && duration <= Self.maxRealisticSessionDurationSeconds {
                    if let existing = longestSessionSeconds {
                        if duration > existing { longestSessionSeconds = duration }
                    } else {
                        longestSessionSeconds = duration
                    }
                }
            }

            // Merge local-calendar hourly activity buckets (fallback to effectiveDate hour if no token_count timestamps)
            if fileHourlyCounts.isEmpty, let effectiveDate {
                let hour = calendar.component(.hour, from: effectiveDate)
                hourlyActivity[hour, default: 0] += 1
            } else {
                for (hour, count) in fileHourlyCounts {
                    hourlyActivity[hour, default: 0] += count
                }
            }

            var fileTotalTokens = 0
            var fileInputTokens = 0
            var fileOutputTokens = 0
            var fileCacheReadTokens = 0
            var fileCacheWriteTokens = 0
            var fileModelKey: String?
            if let usage = finalTokenUsage {
                let input = max(0, usage.inputTokens ?? 0)
                let cached = max(0, usage.cachedInputTokens ?? 0)
                let cacheWrite = max(0, usage.cacheWriteInputTokens ?? 0)
                let output = max(0, usage.outputTokens ?? 0)
                let reasoning = max(0, usage.reasoningOutputTokens ?? 0)
                let total = max(0, usage.totalTokens ?? (input + output))
                fileTotalTokens = total
                fileInputTokens = input
                fileOutputTokens = output
                fileCacheReadTokens = cached
                fileCacheWriteTokens = cacheWrite

                totalInputTokensAllTime += input
                totalOutputTokensAllTime += output
                totalCacheReadTokensAllTime += cached
                totalCacheWriteTokensAllTime += cacheWrite

                if isWithin7Days {
                    inputTokensLast7Days += input
                    outputTokensLast7Days += output
                    cachedTokensLast7Days += cached
                    cacheWriteTokensLast7Days += cacheWrite
                    totalTokensLast7Days += total
                }
                if isToday {
                    totalTokensToday += total
                }

                let modelKey = sessionModel ?? "Codex"
                fileModelKey = modelKey
                var acc = perModelMap[modelKey, default: ModelAccumulator()]
                acc.inputTokens += input
                acc.outputTokens += output
                acc.cachedTokens += cached
                acc.reasoningTokens += reasoning
                acc.requestCount += max(1, tokenEventCount)
                perModelMap[modelKey] = acc
            }

            // Normalize project path (excluding generic root directories like ~, ~/Documents, /tmp, /)
            var normalizedProjectPath: String?
            if let rawCwd = sessionCwd {
                let normalizedURL = URL(fileURLWithPath: rawCwd).standardizedFileURL
                let candidatePath = normalizedURL.path
                if !candidatePath.isEmpty && !Self.isGenericRootDirectory(candidatePath, homePath: homePath) {
                    normalizedProjectPath = candidatePath
                    let candidateName = normalizedURL.lastPathComponent
                    let projectName = (candidateName.isEmpty || candidateName == "/") ? candidatePath : candidateName
                    var projAcc = projectMap[candidatePath] ?? ProjectAccumulator(name: projectName, path: candidatePath)
                    projAcc.sessions += 1
                    projAcc.tokens += fileTotalTokens
                    if let effectiveDate {
                        if let existing = projAcc.lastActiveAt {
                            if effectiveDate > existing { projAcc.lastActiveAt = effectiveDate }
                        } else {
                            projAcc.lastActiveAt = effectiveDate
                        }
                    }
                    projectMap[candidatePath] = projAcc
                }
            }

            // Bucket daily activity by session day (using effective timestamp or YYYY/MM/DD path date)
            let dayReference = effectiveDate ?? now
            let dayStart = calendar.startOfDay(for: dayReference)
            let dayKey = DailyActivityPoint.dateKey(for: dayStart, calendar: calendar)
            var dayAcc = dailyMap[dayKey] ?? DayAccumulator(date: dayStart)
            dayAcc.sessions += 1
            dayAcc.tokens += fileTotalTokens
            dayAcc.requests += tokenEventCount
            dayAcc.inputTokens += fileInputTokens
            dayAcc.outputTokens += fileOutputTokens
            dayAcc.cacheReadTokens += fileCacheReadTokens
            dayAcc.cacheWriteTokens += fileCacheWriteTokens
            if let fileModelKey, fileTotalTokens > 0 {
                dayAcc.modelTokens[fileModelKey, default: 0] += fileTotalTokens
            }
            if let normalizedProjectPath {
                dayAcc.projectSessions[normalizedProjectPath, default: 0] += 1
            }
            dailyMap[dayKey] = dayAcc
        }

        let perModel: [ModelBreakdown] = perModelMap
            .map { name, acc in
                ModelBreakdown(
                    id: name.lowercased().replacingOccurrences(of: " ", with: "-"),
                    name: name,
                    usedPercent: nil,
                    resetsAt: nil,
                    inputTokens: acc.inputTokens,
                    outputTokens: acc.outputTokens,
                    cachedTokens: acc.cachedTokens,
                    reasoningTokens: acc.reasoningTokens,
                    requestCount: acc.requestCount
                )
            }
            .filter { ($0.totalTokens ?? 0) > 0 } // zero-usage sessions otherwise surface as a "Codex · 0 tok" row
            .sorted { lhs, rhs in
                let lhsTotal = lhs.totalTokens ?? 0
                let rhsTotal = rhs.totalTokens ?? 0
                if lhsTotal != rhsTotal {
                    return lhsTotal > rhsTotal
                }
                return lhs.name < rhs.name
            }

        let dailyActivity: [DailyActivityPoint] = dailyMap
            .map { key, acc in
                DailyActivityPoint(
                    id: key,
                    date: acc.date,
                    provider: .codex,
                    sessions: acc.sessions,
                    tokens: acc.tokens,
                    requests: acc.requests,
                    inputTokens: acc.inputTokens,
                    outputTokens: acc.outputTokens,
                    cacheReadTokens: acc.cacheReadTokens,
                    cacheWriteTokens: acc.cacheWriteTokens,
                    modelTokens: acc.modelTokens,
                    projectSessions: acc.projectSessions
                )
            }
            .sorted { $0.date < $1.date }

        let topProjects: [ProjectActivityStat] = Array(
            projectMap.values
                .map { acc in
                    ProjectActivityStat(
                        name: acc.name,
                        path: acc.path,
                        provider: .codex,
                        sessions: acc.sessions,
                        tokens: acc.tokens,
                        lastActiveAt: acc.lastActiveAt
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.sessions != rhs.sessions {
                        return lhs.sessions > rhs.sessions
                    }
                    if lhs.tokens != rhs.tokens {
                        return lhs.tokens > rhs.tokens
                    }
                    let ld = lhs.lastActiveAt ?? .distantPast
                    let rd = rhs.lastActiveAt ?? .distantPast
                    if ld != rd {
                        return ld > rd
                    }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                .prefix(Self.maxTopProjects)
        )

        let stats: LocalUsageStats? = sessionsLast180Days > 0
            ? LocalUsageStats(
                sessionsToday: sessionsToday,
                sessionsLast7Days: sessionsLast7Days,
                totalTokensToday: totalTokensToday,
                totalTokensLast7Days: totalTokensLast7Days,
                inputTokensLast7Days: inputTokensLast7Days,
                outputTokensLast7Days: outputTokensLast7Days,
                cachedTokensLast7Days: cachedTokensLast7Days,
                lastActivityAt: lastActivityAt,
                perModel: perModel,
                dailyActivity: dailyActivity,
                topProjects: topProjects,
                cacheWriteTokensLast7Days: cacheWriteTokensLast7Days,
                totalInputTokensAllTime: totalInputTokensAllTime,
                totalOutputTokensAllTime: totalOutputTokensAllTime,
                totalCacheReadTokensAllTime: totalCacheReadTokensAllTime,
                totalCacheWriteTokensAllTime: totalCacheWriteTokensAllTime,
                totalSessionsAllTime: sessionsLast180Days,
                longestSessionSeconds: longestSessionSeconds,
                hourlyActivity: hourlyActivity
            )
            : nil

        return LocalSessionScanResult(
            stats: stats,
            latestRateLimit: bestRateLimit?.value
        )
    }

    private static func isGenericRootDirectory(_ normalizedPath: String, homePath: String) -> Bool {
        let lower = normalizedPath.lowercased()
        let lowerHome = homePath.lowercased()
        let genericDirs: Set<String> = [
            "/",
            "/tmp",
            "/private/tmp",
            "/var",
            "/users",
            lowerHome,
            "\(lowerHome)/documents",
            "\(lowerHome)/desktop",
            "\(lowerHome)/downloads"
        ]
        return genericDirs.contains(lower)
    }

    private static func parseSessionPathDate(from url: URL, calendar: Calendar) -> Date? {
        let components = url.pathComponents
        guard components.count >= 4 else { return nil }
        let count = components.count
        guard let year = Int(components[count - 4]), (2020...2100).contains(year),
              let month = Int(components[count - 3]), (1...12).contains(month),
              let day = Int(components[count - 2]), (1...31).contains(day) else {
            return nil
        }
        var dateComps = DateComponents()
        dateComps.year = year
        dateComps.month = month
        dateComps.day = day
        dateComps.hour = 12
        return calendar.date(from: dateComps)
    }

    // MARK: - Mapping Helpers

    private func makeUsageWindow(
        id: String,
        rawUsedPercent: Double?,
        durationSeconds: Int?,
        resetAtEpoch: Double?,
        resetAfterSeconds: Double?,
        isLimitReached: Bool,
        fallbackLabel: String,
        now: Date
    ) -> UsageWindow? {
        guard let rawUsedPercent else { return nil }
        let clamped = max(0.0, min(100.0, rawUsedPercent))
        let resetDate: Date? = {
            if let epochDate = Self.epochDate(from: resetAtEpoch) {
                return epochDate
            }
            if let resetAfterSeconds, resetAfterSeconds > 0 {
                return now.addingTimeInterval(resetAfterSeconds)
            }
            return nil
        }()

        return UsageWindow(
            id: id,
            label: Self.windowLabel(durationSeconds: durationSeconds, fallback: fallbackLabel),
            usedPercent: clamped,
            windowDurationSeconds: durationSeconds,
            resetsAt: resetDate,
            isLimitReached: isLimitReached
        )
    }

    private static func mapCredits(_ raw: CodexCreditsPayload) -> ExtraCreditsInfo {
        let isUnlimited = raw.unlimited ?? false
        let balance = raw.balance?.value
        let isEnabled = (raw.hasCredits ?? false) || isUnlimited
        return ExtraCreditsInfo(
            isEnabled: isEnabled,
            isUnlimited: isUnlimited,
            usedAmount: nil,
            limitAmount: nil,
            balanceAmount: balance,
            utilizationPercent: nil,
            unitLabel: balance != nil ? "USD" : nil
        )
    }

    static func windowLabel(durationSeconds: Int?, fallback: String) -> String {
        guard let seconds = durationSeconds, seconds > 0 else {
            return fallback
        }
        switch seconds {
        case 18_000:
            return "5-Hour Session"
        case 604_800:
            return "7-Day Weekly"
        case 86_400:
            return "24-Hour Daily"
        default:
            if seconds % 86_400 == 0 {
                let days = seconds / 86_400
                return days == 7 ? "7-Day Weekly" : "\(days)-Day Window"
            }
            if seconds % 3_600 == 0 {
                let hours = seconds / 3_600
                return "\(hours)-Hour Session"
            }
            if seconds % 60 == 0 {
                let minutes = seconds / 60
                return "\(minutes)-Minute Window"
            }
            return "\(seconds)s Window"
        }
    }

    static func formatPlanName(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        switch trimmed.lowercased() {
        case "pro": return "Pro (20x)" // $200 tier; "prolite" is the $100 5x tier
        case "plus": return "Plus"
        case "free": return "Free"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "edu": return "Edu"
        case "go": return "Go"
        case "prolite", "pro_lite", "pro-lite": return "Pro (5x)"
        default:
            let parts = trimmed
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
                .split(whereSeparator: \.isWhitespace)
            guard !parts.isEmpty else { return nil }
            return parts
                .map { word in
                    word.prefix(1).uppercased() + word.dropFirst()
                }
                .joined(separator: " ")
        }
    }

    private static func epochDate(from raw: Double?) -> Date? {
        guard let raw, raw > 0 else { return nil }
        let seconds = raw > 1_000_000_000_000 ? raw / 1_000.0 : raw
        return Date(timeIntervalSince1970: seconds)
    }

    private static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
            return date
        }
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw) {
            return date
        }
        return nil
    }
}

// MARK: - Private Decodable DTOs

private struct FlexibleDouble: Decodable, Sendable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.value = nil
        } else if let doubleVal = try? container.decode(Double.self) {
            self.value = doubleVal
        } else if let intVal = try? container.decode(Int.self) {
            self.value = Double(intVal)
        } else if let stringVal = try? container.decode(String.self) {
            let trimmed = stringVal.trimmingCharacters(in: .whitespacesAndNewlines)
            self.value = trimmed.isEmpty ? nil : Double(trimmed)
        } else {
            self.value = nil
        }
    }
}

private struct CodexAuthFile: Decodable {
    struct Tokens: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let idToken: String?
        let accountID: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case idToken = "id_token"
            case accountID = "account_id"
        }
    }

    let authMode: String?
    let tokens: Tokens?
    let openAIAPIKey: String?

    enum CodingKeys: String, CodingKey {
        case authMode = "auth_mode"
        case tokens
        case openAIAPIKey = "OPENAI_API_KEY"
    }

    var trimmedAccessToken: String? {
        guard let value = tokens?.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    var trimmedAccountID: String? {
        guard let value = tokens?.accountID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    var isAPIKeyOnlyMode: Bool {
        guard trimmedAccessToken == nil else { return false }
        if let key = openAIAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            return true
        }
        if let mode = authMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           mode.contains("api") {
            return true
        }
        return false
    }

    var decodedIDTokenEmail: String? {
        guard let idToken = tokens?.idToken else { return nil }
        let parts = idToken.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let payloadData = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let email = json["email"] as? String else {
            return nil
        }
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct CodexCreditsPayload: Decodable {
    let hasCredits: Bool?
    let unlimited: Bool?
    let overageLimitReached: Bool?
    let balance: FlexibleDouble?

    enum CodingKeys: String, CodingKey {
        case hasCredits = "has_credits"
        case unlimited
        case overageLimitReached = "overage_limit_reached"
        case balance
    }
}

private struct WhamUsageResponse: Decodable {
    struct RateLimit: Decodable {
        struct Window: Decodable {
            let usedPercent: Double?
            let limitWindowSeconds: Double?
            let resetAfterSeconds: Double?
            let resetAt: Double?

            enum CodingKeys: String, CodingKey {
                case usedPercent = "used_percent"
                case limitWindowSeconds = "limit_window_seconds"
                case resetAfterSeconds = "reset_after_seconds"
                case resetAt = "reset_at"
            }
        }

        let allowed: Bool?
        let limitReached: Bool?
        let primaryWindow: Window?
        let secondaryWindow: Window?

        enum CodingKeys: String, CodingKey {
            case allowed
            case limitReached = "limit_reached"
            case primaryWindow = "primary_window"
            case secondaryWindow = "secondary_window"
        }
    }

    let email: String?
    let planType: String?
    let rateLimit: RateLimit?
    let credits: CodexCreditsPayload?

    enum CodingKeys: String, CodingKey {
        case email
        case planType = "plan_type"
        case rateLimit = "rate_limit"
        case credits
    }
}

private struct CodexTokenUsage: Decodable {
    let inputTokens: Int?
    let cachedInputTokens: Int?
    let cacheWriteInputTokens: Int?
    let outputTokens: Int?
    let reasoningOutputTokens: Int?
    let totalTokens: Int?

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case cacheWriteInputTokens = "cache_write_input_tokens"
        case outputTokens = "output_tokens"
        case reasoningOutputTokens = "reasoning_output_tokens"
        case totalTokens = "total_tokens"
    }
}

private struct LocalRateLimits: Decodable {
    struct Window: Decodable {
        let usedPercent: Double?
        let windowMinutes: Double?
        let resetsAt: Double?
        let resetAt: Double?

        enum CodingKeys: String, CodingKey {
            case usedPercent = "used_percent"
            case windowMinutes = "window_minutes"
            case resetsAt = "resets_at"
            case resetAt = "reset_at"
        }

        var resolvedResetAt: Double? {
            resetsAt ?? resetAt
        }
    }

    let planType: String?
    let primary: Window?
    let secondary: Window?
    let credits: CodexCreditsPayload?
    let rateLimitReachedType: String?

    enum CodingKeys: String, CodingKey {
        case planType = "plan_type"
        case primary
        case secondary
        case credits
        case rateLimitReachedType = "rate_limit_reached_type"
    }
}

private struct SessionJSONLEntry: Decodable {
    struct Payload: Decodable {
        struct Info: Decodable {
            let totalTokenUsage: CodexTokenUsage?

            enum CodingKeys: String, CodingKey {
                case totalTokenUsage = "total_token_usage"
            }
        }

        let type: String?
        let model: String?
        let cwd: String?
        let info: Info?
        let rateLimits: LocalRateLimits?

        enum CodingKeys: String, CodingKey {
            case type
            case model
            case cwd
            case info
            case rateLimits = "rate_limits"
        }
    }

    let timestamp: String?
    let type: String?
    let payload: Payload?
}

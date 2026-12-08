import Foundation

/// Pure deterministic analytics aggregator computing contribution heatmaps, streaks,
/// provider share breakdowns, top models, and top edited projects across providers.
public enum UsageAnalyticsAggregator {
    public static func aggregate(
        snapshots: [ProviderUsageSnapshot],
        timeRange: StatsTimeRange,
        providerFilter: StatsProviderFilter,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> AggregatedUsageStats {
        let filteredSnapshots = snapshots.filter { providerFilter.matches($0.provider) }
        let todayStart = calendar.startOfDay(for: now)
        let gridDays = timeRange.gridDayCount
        let gridStartDate = calendar.date(byAdding: .day, value: -(gridDays - 1), to: todayStart) ?? todayStart

        let rangeCutoffDate: Date? = {
            switch timeRange {
            case .sevenDays:
                return calendar.date(byAdding: .day, value: -6, to: todayStart)
            case .thirtyDays:
                return calendar.date(byAdding: .day, value: -29, to: todayStart)
            case .allTime:
                return nil
            }
        }()

        // Per-day accumulation keyed by YYYY-MM-DD
        struct DayAccumulator {
            var date: Date
            var tokensByProvider: [ProviderID: Int] = [:]
            var sessionsByProvider: [ProviderID: Int] = [:]
            var totalTokens: Int = 0
            var totalSessions: Int = 0
        }

        var dayMap: [String: DayAccumulator] = [:]
        var providerTokens: [ProviderID: Int] = [:]
        var providerSessions: [ProviderID: Int] = [:]

        var totalInputTokens = 0
        var totalOutputTokens = 0
        var totalCachedTokens = 0

        for snapshot in filteredSnapshots {
            guard let local = snapshot.localStats else { continue }
            let provider = snapshot.provider

            totalInputTokens += local.inputTokensLast7Days
            totalOutputTokens += local.outputTokensLast7Days
            totalCachedTokens += local.cachedTokensLast7Days

            var points = local.dailyActivity
            if points.isEmpty && (local.totalTokensToday > 0 || local.sessionsToday > 0) {
                let todayKey = DailyActivityPoint.dateKey(for: todayStart, calendar: calendar)
                points = [
                    DailyActivityPoint(
                        id: todayKey,
                        date: todayStart,
                        provider: provider,
                        sessions: local.sessionsToday,
                        tokens: local.totalTokensToday
                    )
                ]
            }

            var summedProviderTokens = 0
            var summedProviderSessions = 0

            for point in points {
                let pointDay = calendar.startOfDay(for: point.date)
                if let cutoff = rangeCutoffDate, pointDay < cutoff {
                    continue
                }
                if pointDay > todayStart {
                    continue
                }

                let key = DailyActivityPoint.dateKey(for: pointDay, calendar: calendar)
                var acc = dayMap[key] ?? DayAccumulator(date: pointDay)
                acc.totalTokens += point.tokens
                acc.totalSessions += point.sessions
                acc.tokensByProvider[provider, default: 0] += point.tokens
                acc.sessionsByProvider[provider, default: 0] += point.sessions
                dayMap[key] = acc

                summedProviderTokens += point.tokens
                summedProviderSessions += point.sessions
            }

            // Fallback when dailyActivity points are absent/empty for the window but aggregate 7d totals exist.
            if local.dailyActivity.isEmpty && summedProviderTokens == 0 && local.totalTokensLast7Days > 0 {
                summedProviderTokens = local.totalTokensLast7Days
            }
            if local.dailyActivity.isEmpty && summedProviderSessions == 0 && local.sessionsLast7Days > 0 {
                summedProviderSessions = local.sessionsLast7Days
            }

            providerTokens[provider, default: 0] += summedProviderTokens
            providerSessions[provider, default: 0] += summedProviderSessions
        }

        let totalTokens = providerTokens.values.reduce(0, +)
        let totalSessions = providerSessions.values.reduce(0, +)

        // Build contiguous contribution grid for `gridDays` ending today
        var rawGrid: [(id: String, date: Date, tokens: Int, sessions: Int, dominant: ProviderID?)] = []
        rawGrid.reserveCapacity(gridDays)

        for offset in 0..<gridDays {
            let dayDate = calendar.date(byAdding: .day, value: offset, to: gridStartDate) ?? todayStart
            let key = DailyActivityPoint.dateKey(for: dayDate, calendar: calendar)
            if let acc = dayMap[key], acc.totalTokens > 0 || acc.totalSessions > 0 {
                let dominant = dominantProvider(
                    tokensByProvider: acc.tokensByProvider,
                    sessionsByProvider: acc.sessionsByProvider
                )
                rawGrid.append((key, dayDate, acc.totalTokens, acc.totalSessions, dominant))
            } else {
                rawGrid.append((key, dayDate, 0, 0, nil))
            }
        }

        let maxGridTokens = rawGrid.map(\.tokens).max() ?? 0
        let maxGridSessions = rawGrid.map(\.sessions).max() ?? 0
        let useTokensForIntensity = maxGridTokens > 0

        let contributionGrid: [ContributionCell] = rawGrid.map { item in
            let level = intensityLevel(
                tokens: item.tokens,
                sessions: item.sessions,
                maxTokens: maxGridTokens,
                maxSessions: maxGridSessions,
                useTokens: useTokensForIntensity
            )
            return ContributionCell(
                id: item.id,
                date: item.date,
                totalTokens: item.tokens,
                totalSessions: item.sessions,
                dominantProvider: item.dominant,
                intensityLevel: level
            )
        }

        // Active days and streaks across all active dates within selected range
        let activeDates: Set<Date> = Set(
            dayMap.values
                .filter { $0.totalTokens > 0 || $0.totalSessions > 0 }
                .map(\.date)
        )
        let activeDays = activeDates.count
        let (currentStreak, longestStreak) = computeStreaks(
            activeDates: activeDates,
            todayStart: todayStart,
            calendar: calendar
        )

        // Provider shares
        let shareCandidates: [ProviderID] = {
            if let single = providerFilter.providerID {
                return [single]
            }
            return ProviderID.allCases
        }()

        let providerShares: [ProviderShareStat] = shareCandidates.map { provider in
            let tokens = providerTokens[provider] ?? 0
            let sessions = providerSessions[provider] ?? 0
            let share: Double
            if totalTokens > 0 {
                share = (Double(tokens) / Double(totalTokens)) * 100.0
            } else if totalSessions > 0 {
                share = (Double(sessions) / Double(totalSessions)) * 100.0
            } else {
                share = 0.0
            }
            return ProviderShareStat(
                provider: provider,
                tokens: tokens,
                sessions: sessions,
                sharePercent: share
            )
        }
        .sorted { lhs, rhs in
            if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
            if lhs.sessions != rhs.sessions { return lhs.sessions > rhs.sessions }
            return canonicalOrder(lhs.provider) < canonicalOrder(rhs.provider)
        }

        let mostUsedProvider = providerShares.first(where: { $0.tokens > 0 || $0.sessions > 0 })?.provider

        // Most used models (merged across filtered providers)
        let mostUsedModels = mergeModels(from: filteredSnapshots)

        // Most edited projects (merged across filtered providers)
        let mostEditedProjects = mergeProjects(from: filteredSnapshots)

        let favoriteModel = mostUsedModels.first
        let peakDay = contributionGrid
            .filter { $0.totalTokens > 0 || $0.totalSessions > 0 }
            .max { lhs, rhs in
                if lhs.totalTokens != rhs.totalTokens {
                    return lhs.totalTokens < rhs.totalTokens
                }
                if lhs.totalSessions != rhs.totalSessions {
                    return lhs.totalSessions < rhs.totalSessions
                }
                return lhs.date < rhs.date
            }
        let averageTokensPerActiveDay = activeDays > 0 ? totalTokens / activeDays : 0

        return AggregatedUsageStats(
            timeRange: timeRange,
            providerFilter: providerFilter,
            totalTokens: totalTokens,
            inputTokens: totalInputTokens,
            outputTokens: totalOutputTokens,
            cachedTokens: totalCachedTokens,
            totalSessions: totalSessions,
            activeDays: activeDays,
            currentStreakDays: currentStreak,
            longestStreakDays: longestStreak,
            providerShares: providerShares,
            mostUsedProvider: mostUsedProvider,
            mostUsedModels: mostUsedModels,
            mostEditedProjects: mostEditedProjects,
            contributionGrid: contributionGrid,
            favoriteModel: favoriteModel,
            peakDay: peakDay,
            averageTokensPerActiveDay: averageTokensPerActiveDay,
            totalWindowDays: gridDays
        )
    }

    // MARK: - Helpers

    private static func dominantProvider(
        tokensByProvider: [ProviderID: Int],
        sessionsByProvider: [ProviderID: Int]
    ) -> ProviderID? {
        let candidates = Set(tokensByProvider.keys).union(sessionsByProvider.keys)
        return candidates.sorted { lhs, rhs in
            let lt = tokensByProvider[lhs] ?? 0
            let rt = tokensByProvider[rhs] ?? 0
            if lt != rt { return lt > rt }
            let ls = sessionsByProvider[lhs] ?? 0
            let rs = sessionsByProvider[rhs] ?? 0
            if ls != rs { return ls > rs }
            return canonicalOrder(lhs) < canonicalOrder(rhs)
        }.first
    }

    private static func intensityLevel(
        tokens: Int,
        sessions: Int,
        maxTokens: Int,
        maxSessions: Int,
        useTokens: Bool
    ) -> Int {
        guard tokens > 0 || sessions > 0 else { return 0 }
        let ratio: Double
        if useTokens, maxTokens > 0 {
            ratio = Double(tokens) / Double(maxTokens)
        } else if maxSessions > 0 {
            ratio = Double(sessions) / Double(maxSessions)
        } else {
            return 0
        }

        if ratio <= 0 { return 0 }
        if ratio <= 0.25 { return 1 }
        if ratio <= 0.50 { return 2 }
        if ratio <= 0.75 { return 3 }
        return 4
    }

    private static func computeStreaks(
        activeDates: Set<Date>,
        todayStart: Date,
        calendar: Calendar
    ) -> (current: Int, longest: Int) {
        guard !activeDates.isEmpty else { return (0, 0) }

        // Current streak: count backwards from today (or yesterday if today isn't active yet)
        var current = 0
        let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        var cursor: Date? = activeDates.contains(todayStart)
            ? todayStart
            : (activeDates.contains(yesterdayStart) ? yesterdayStart : nil)

        while let day = cursor, activeDates.contains(day) {
            current += 1
            cursor = calendar.date(byAdding: .day, value: -1, to: day)
        }

        // Longest streak across sorted active dates
        let sorted = activeDates.sorted()
        var longest = 0
        var run = 0
        var previous: Date?

        for day in sorted {
            if let prev = previous,
               let expectedNext = calendar.date(byAdding: .day, value: 1, to: prev),
               calendar.isDate(day, inSameDayAs: expectedNext) {
                run += 1
            } else {
                run = 1
            }
            if run > longest {
                longest = run
            }
            previous = day
        }

        return (current, longest)
    }

    private static func mergeModels(from snapshots: [ProviderUsageSnapshot]) -> [ModelBreakdown] {
        struct ModelAcc {
            var id: String
            var name: String
            var usedPercent: Double?
            var resetsAt: Date?
            var inputTokens: Int?
            var outputTokens: Int?
            var cachedTokens: Int?
            var reasoningTokens: Int?
            var requestCount: Int?
        }

        var map: [String: ModelAcc] = [:]

        for snapshot in snapshots {
            let sourceModels: [ModelBreakdown] = {
                if let localModels = snapshot.localStats?.perModel, !localModels.isEmpty {
                    return localModels
                }
                return snapshot.modelBreakdowns
            }()

            for model in sourceModels {
                let normalizedKey = model.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !normalizedKey.isEmpty else { continue }

                if var existing = map[normalizedKey] {
                    if let pct = model.usedPercent {
                        existing.usedPercent = max(existing.usedPercent ?? 0, pct)
                    }
                    existing.inputTokens = addOptional(existing.inputTokens, model.inputTokens)
                    existing.outputTokens = addOptional(existing.outputTokens, model.outputTokens)
                    existing.cachedTokens = addOptional(existing.cachedTokens, model.cachedTokens)
                    existing.reasoningTokens = addOptional(existing.reasoningTokens, model.reasoningTokens)
                    existing.requestCount = addOptional(existing.requestCount, model.requestCount)
                    if let reset = model.resetsAt {
                        existing.resetsAt = existing.resetsAt.map { min($0, reset) } ?? reset
                    }
                    map[normalizedKey] = existing
                } else {
                    map[normalizedKey] = ModelAcc(
                        id: normalizedKey,
                        name: model.name.trimmingCharacters(in: .whitespacesAndNewlines),
                        usedPercent: model.usedPercent,
                        resetsAt: model.resetsAt,
                        inputTokens: model.inputTokens,
                        outputTokens: model.outputTokens,
                        cachedTokens: model.cachedTokens,
                        reasoningTokens: model.reasoningTokens,
                        requestCount: model.requestCount
                    )
                }
            }
        }

        return map.values.map { acc in
            ModelBreakdown(
                id: acc.id,
                name: acc.name,
                usedPercent: acc.usedPercent,
                resetsAt: acc.resetsAt,
                inputTokens: acc.inputTokens,
                outputTokens: acc.outputTokens,
                cachedTokens: acc.cachedTokens,
                reasoningTokens: acc.reasoningTokens,
                requestCount: acc.requestCount
            )
        }
        .sorted { lhs, rhs in
            let lt = lhs.totalTokens ?? -1
            let rt = rhs.totalTokens ?? -1
            if lt != rt { return lt > rt }
            let lr = lhs.requestCount ?? -1
            let rr = rhs.requestCount ?? -1
            if lr != rr { return lr > rr }
            let lp = lhs.usedPercent ?? -1
            let rp = rhs.usedPercent ?? -1
            if lp != rp { return lp > rp }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func mergeProjects(from snapshots: [ProviderUsageSnapshot]) -> [ProjectActivityStat] {
        struct ProjectAcc {
            var name: String
            var path: String
            var sessions: Int = 0
            var tokens: Int = 0
            var lastActiveAt: Date?
            var tokensByProvider: [ProviderID: Int] = [:]
            var sessionsByProvider: [ProviderID: Int] = [:]
        }

        var map: [String: ProjectAcc] = [:]

        for snapshot in snapshots {
            guard let projects = snapshot.localStats?.topProjects else { continue }
            for project in projects {
                let normalizedPath = project.path.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = (normalizedPath.isEmpty ? project.name : normalizedPath).lowercased()
                guard !key.isEmpty else { continue }

                var acc = map[key] ?? ProjectAcc(name: project.name, path: normalizedPath)
                acc.sessions += project.sessions
                acc.tokens += project.tokens
                acc.tokensByProvider[project.provider, default: 0] += project.tokens
                acc.sessionsByProvider[project.provider, default: 0] += project.sessions
                if let active = project.lastActiveAt {
                    acc.lastActiveAt = acc.lastActiveAt.map { max($0, active) } ?? active
                }
                map[key] = acc
            }
        }

        return map.values.compactMap { acc -> ProjectActivityStat? in
            guard let provider = dominantProvider(
                tokensByProvider: acc.tokensByProvider,
                sessionsByProvider: acc.sessionsByProvider
            ) else {
                return nil
            }
            return ProjectActivityStat(
                id: acc.path.isEmpty ? acc.name.lowercased() : acc.path.lowercased(),
                name: acc.name,
                path: acc.path,
                provider: provider,
                sessions: acc.sessions,
                tokens: acc.tokens,
                lastActiveAt: acc.lastActiveAt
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
    }

    private static func addOptional(_ lhs: Int?, _ rhs: Int?) -> Int? {
        switch (lhs, rhs) {
        case let (.some(a), .some(b)): a + b
        case let (.some(a), .none): a
        case let (.none, .some(b)): b
        case (.none, .none): nil
        }
    }

    private static func canonicalOrder(_ provider: ProviderID) -> Int {
        switch provider {
        case .antigravity: 0
        case .codex: 1
        case .claude: 2
        }
    }
}

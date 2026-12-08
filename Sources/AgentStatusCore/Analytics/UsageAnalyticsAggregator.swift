import Foundation

/// Pure deterministic analytics aggregator computing contribution heatmaps, streaks,
/// provider share breakdowns, top models, top edited projects, peak hour, longest session,
/// cache breakdown, and playful fun facts across providers.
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
            case .oneEightyDays:
                return calendar.date(byAdding: .day, value: -179, to: todayStart)
            case .allTime:
                return nil
            }
        }()

        let useAllTimeTotals = (timeRange == .oneEightyDays || timeRange == .allTime)

        struct DayAccumulator {
            var date: Date
            var tokensByProvider: [ProviderID: Int] = [:]
            var sessionsByProvider: [ProviderID: Int] = [:]
            var requestsByProvider: [ProviderID: Int] = [:]
            var totalTokens: Int = 0
            var totalSessions: Int = 0
            var totalRequests: Int = 0
        }

        var dayMap: [String: DayAccumulator] = [:]
        var providerTokens: [ProviderID: Int] = [:]
        var providerSessions: [ProviderID: Int] = [:]

        var totalInputTokens = 0
        var totalOutputTokens = 0
        var totalCacheReadTokens = 0
        var totalCacheWriteTokens = 0
        var longestSessionSeconds: TimeInterval?
        var combinedHourlyActivity: [Int: Int] = [:]

        for snapshot in filteredSnapshots {
            guard let local = snapshot.localStats else { continue }
            let provider = snapshot.provider

            let providerInput = useAllTimeTotals
                ? (local.totalInputTokensAllTime ?? local.inputTokensLast7Days)
                : local.inputTokensLast7Days
            let providerOutput = useAllTimeTotals
                ? (local.totalOutputTokensAllTime ?? local.outputTokensLast7Days)
                : local.outputTokensLast7Days
            let providerCacheRead = useAllTimeTotals
                ? (local.totalCacheReadTokensAllTime ?? local.cachedTokensLast7Days)
                : local.cachedTokensLast7Days
            let providerCacheWrite = useAllTimeTotals
                ? (local.totalCacheWriteTokensAllTime ?? local.cacheWriteTokensLast7Days)
                : local.cacheWriteTokensLast7Days

            totalInputTokens += providerInput
            totalOutputTokens += providerOutput
            totalCacheReadTokens += providerCacheRead
            totalCacheWriteTokens += providerCacheWrite

            if let duration = local.longestSessionSeconds, duration > 0 {
                longestSessionSeconds = longestSessionSeconds.map { max($0, duration) } ?? duration
            }

            for (hour, count) in local.hourlyActivity where (0...23).contains(hour) && count > 0 {
                combinedHourlyActivity[hour, default: 0] += count
            }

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
                acc.totalRequests += point.requests
                acc.tokensByProvider[provider, default: 0] += point.tokens
                acc.sessionsByProvider[provider, default: 0] += point.sessions
                acc.requestsByProvider[provider, default: 0] += point.requests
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

            // For 180D / 1Y, elevate with lifetime all-time totals when larger than daily activity sums
            // (e.g. multi-month stats-cache.json lifetime token/session counters).
            if useAllTimeTotals {
                let allTimeTokenSum = (local.totalInputTokensAllTime ?? 0)
                    + (local.totalOutputTokensAllTime ?? 0)
                    + (local.totalCacheReadTokensAllTime ?? 0)
                    + (local.totalCacheWriteTokensAllTime ?? 0)
                if allTimeTokenSum > summedProviderTokens {
                    summedProviderTokens = allTimeTokenSum
                }
                if let allTimeSessions = local.totalSessionsAllTime, allTimeSessions > summedProviderSessions {
                    summedProviderSessions = allTimeSessions
                }
            }

            providerTokens[provider, default: 0] += summedProviderTokens
            providerSessions[provider, default: 0] += summedProviderSessions
        }

        let totalTokens = providerTokens.values.reduce(0, +)
        let totalSessions = providerSessions.values.reduce(0, +)
        let totalCachedTokens = totalCacheReadTokens + totalCacheWriteTokens

        // Build contiguous contribution grid for `gridDays` ending today
        struct RawGridDay {
            let id: String
            let date: Date
            let tokens: Int
            let sessions: Int
            let requests: Int
            let dominant: ProviderID?
            var isActive: Bool { tokens > 0 || sessions > 0 || requests > 0 }
        }

        var rawGrid: [RawGridDay] = []
        rawGrid.reserveCapacity(gridDays)

        for offset in 0..<gridDays {
            let dayDate = calendar.date(byAdding: .day, value: offset, to: gridStartDate) ?? todayStart
            let key = DailyActivityPoint.dateKey(for: dayDate, calendar: calendar)
            if let acc = dayMap[key], acc.totalTokens > 0 || acc.totalSessions > 0 || acc.totalRequests > 0 {
                let dominant = dominantProvider(
                    tokensByProvider: acc.tokensByProvider,
                    sessionsByProvider: acc.sessionsByProvider
                )
                rawGrid.append(RawGridDay(
                    id: key,
                    date: dayDate,
                    tokens: acc.totalTokens,
                    sessions: acc.totalSessions,
                    requests: acc.totalRequests,
                    dominant: dominant
                ))
            } else {
                rawGrid.append(RawGridDay(
                    id: key,
                    date: dayDate,
                    tokens: 0,
                    sessions: 0,
                    requests: 0,
                    dominant: nil
                ))
            }
        }

        // Choose a consistent, non-skewed daily activity metric across the window:
        // prefer requests (messages/turns) when populated across >= half of active days,
        // else sessions when populated across >= half of active days, else tokens.
        let activeGridDays = rawGrid.filter(\.isActive)
        let daysWithRequests = activeGridDays.filter { $0.requests > 0 }.count
        let daysWithSessions = activeGridDays.filter { $0.sessions > 0 }.count
        let halfActive = max(1, (activeGridDays.count + 1) / 2)

        enum GridMetric {
            case requests
            case sessions
            case tokens
        }

        let chosenMetric: GridMetric
        if daysWithRequests >= halfActive && daysWithRequests > 0 {
            chosenMetric = .requests
        } else if daysWithSessions >= halfActive && daysWithSessions > 0 {
            chosenMetric = .sessions
        } else {
            chosenMetric = .tokens
        }

        func activityScore(for day: RawGridDay) -> Double {
            guard day.isActive else { return 0.0 }
            switch chosenMetric {
            case .requests:
                if day.requests > 0 { return Double(day.requests) }
                if day.sessions > 0 { return Double(day.sessions) }
                return 1.0
            case .sessions:
                if day.sessions > 0 { return Double(day.sessions) }
                if day.requests > 0 { return Double(day.requests) }
                return 1.0
            case .tokens:
                if day.tokens > 0 { return Double(day.tokens) }
                return Double(max(day.sessions, max(day.requests, 1)))
            }
        }

        let positiveScores = rawGrid.map(activityScore).filter { $0 > 0 }.sorted()
        let quartiles = computeQuartiles(sortedPositive: positiveScores)

        let scoredGrid: [(cell: ContributionCell, score: Double)] = rawGrid.map { item in
            let score = activityScore(for: item)
            let level = quartileIntensityLevel(score: score, quartiles: quartiles)
            let cell = ContributionCell(
                id: item.id,
                date: item.date,
                totalTokens: item.tokens,
                totalSessions: item.sessions,
                dominantProvider: item.dominant,
                intensityLevel: level
            )
            return (cell, score)
        }
        let contributionGrid: [ContributionCell] = scoredGrid.map(\.cell)

        // Active days and streaks across active dates within selected range
        let activeDates: Set<Date> = Set(
            dayMap.values
                .filter { $0.totalTokens > 0 || $0.totalSessions > 0 || $0.totalRequests > 0 }
                .map(\.date)
        )
        let activeDays = activeDates.count
        let (currentStreak, longestStreak) = computeStreaks(
            activeDates: activeDates,
            todayStart: todayStart,
            calendar: calendar
        )

        // Provider shares (most used -> least used)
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

        // Most used models & projects (most used -> least used)
        let mostUsedModels = mergeModels(from: filteredSnapshots)
        let mostEditedProjects = mergeProjects(from: filteredSnapshots)

        let favoriteModel = mostUsedModels.first
        let peakDay = scoredGrid
            .filter { $0.score > 0 }
            .max { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score < rhs.score
                }
                if lhs.cell.totalTokens != rhs.cell.totalTokens {
                    return lhs.cell.totalTokens < rhs.cell.totalTokens
                }
                if lhs.cell.totalSessions != rhs.cell.totalSessions {
                    return lhs.cell.totalSessions < rhs.cell.totalSessions
                }
                return lhs.cell.date < rhs.cell.date
            }?
            .cell
        let averageTokensPerActiveDay = activeDays > 0 ? totalTokens / activeDays : 0

        let peakHour: Int? = combinedHourlyActivity
            .max { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value < rhs.value }
                return lhs.key > rhs.key
            }?
            .key

        let funFact = makeFunFact(
            longestSessionSeconds: longestSessionSeconds,
            totalTokens: totalTokens
        )

        let estimatedAPICostUSD = estimateAPICostUSD(
            mostUsedModels: mostUsedModels,
            mostUsedProvider: mostUsedProvider,
            totalTokens: totalTokens,
            inputTokens: totalInputTokens,
            outputTokens: totalOutputTokens,
            cacheReadTokens: totalCacheReadTokens,
            cacheWriteTokens: totalCacheWriteTokens
        )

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
            totalWindowDays: gridDays,
            cacheReadTokens: totalCacheReadTokens,
            cacheWriteTokens: totalCacheWriteTokens,
            longestSessionSeconds: longestSessionSeconds,
            peakHour: peakHour,
            funFact: funFact,
            estimatedAPICostUSD: estimatedAPICostUSD
        )
    }

    // MARK: - API Cost Estimation (O(1) arithmetic)

    private struct ModelAPIRate {
        let inputPerM: Double
        let outputPerM: Double
        let cacheReadPerM: Double
        let cacheWritePerM: Double

        static let blendedFallback = ModelAPIRate(
            inputPerM: 2.0,
            outputPerM: 10.0,
            cacheReadPerM: 0.30,
            cacheWritePerM: 3.75
        )
    }

    private static func apiRate(forModelName name: String) -> ModelAPIRate {
        let lower = name.lowercased()
        if lower.contains("opus") {
            if lower.contains("4.5") || lower.contains("4-5")
                || lower.contains("4.6") || lower.contains("4-6")
                || lower.contains("opus-5") || lower.contains("opus 5") {
                return ModelAPIRate(inputPerM: 5.0, outputPerM: 25.0, cacheReadPerM: 0.50, cacheWritePerM: 6.25)
            }
            return ModelAPIRate(inputPerM: 15.0, outputPerM: 75.0, cacheReadPerM: 1.50, cacheWritePerM: 18.75)
        }
        if lower.contains("sonnet") || lower.contains("fable") {
            return ModelAPIRate(inputPerM: 3.0, outputPerM: 15.0, cacheReadPerM: 0.30, cacheWritePerM: 3.75)
        }
        if lower.contains("haiku") {
            return ModelAPIRate(inputPerM: 0.80, outputPerM: 4.0, cacheReadPerM: 0.08, cacheWritePerM: 1.0)
        }
        if lower.contains("codex") || lower.contains("gpt-6") || lower.contains("gpt-5") || lower.contains("o3") || lower.contains("o4") || lower.contains("gpt-4") {
            return ModelAPIRate(inputPerM: 2.0, outputPerM: 8.0, cacheReadPerM: 0.50, cacheWritePerM: 2.0)
        }
        if lower.contains("gemini") {
            if lower.contains("flash") {
                return ModelAPIRate(inputPerM: 0.15, outputPerM: 0.60, cacheReadPerM: 0.0375, cacheWritePerM: 0.15)
            }
            return ModelAPIRate(inputPerM: 1.25, outputPerM: 10.0, cacheReadPerM: 0.31, cacheWritePerM: 1.25)
        }
        return .blendedFallback
    }

    private static func fallbackRate(for provider: ProviderID?) -> ModelAPIRate {
        switch provider {
        case .claude:
            return ModelAPIRate(inputPerM: 3.0, outputPerM: 15.0, cacheReadPerM: 0.30, cacheWritePerM: 3.75)
        case .codex:
            return ModelAPIRate(inputPerM: 2.0, outputPerM: 8.0, cacheReadPerM: 0.50, cacheWritePerM: 2.0)
        case .antigravity:
            return ModelAPIRate(inputPerM: 1.25, outputPerM: 10.0, cacheReadPerM: 0.31, cacheWritePerM: 1.25)
        case nil:
            return .blendedFallback
        }
    }

    private static func estimateAPICostUSD(
        mostUsedModels: [ModelBreakdown],
        mostUsedProvider: ProviderID?,
        totalTokens: Int,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int
    ) -> Double {
        let perMillion = 1_000_000.0
        var cost = 0.0
        var attributedInput = 0
        var attributedOutput = 0
        var attributedCacheRead = 0

        for model in mostUsedModels {
            let rate = apiRate(forModelName: model.name)
            let mIn = max(0, model.inputTokens ?? 0)
            let mOut = max(0, (model.outputTokens ?? 0) + (model.reasoningTokens ?? 0))
            let mCache = max(0, model.cachedTokens ?? 0)
            guard mIn > 0 || mOut > 0 || mCache > 0 else { continue }

            cost += (Double(mIn) / perMillion) * rate.inputPerM
            cost += (Double(mOut) / perMillion) * rate.outputPerM
            cost += (Double(mCache) / perMillion) * rate.cacheReadPerM

            attributedInput += mIn
            attributedOutput += mOut
            attributedCacheRead += mCache
        }

        let remainderRate = mostUsedModels.first.map { apiRate(forModelName: $0.name) }
            ?? fallbackRate(for: mostUsedProvider)

        let extraInput = max(0, inputTokens - attributedInput)
        let extraOutput = max(0, outputTokens - attributedOutput)
        let extraCacheRead = max(0, cacheReadTokens - attributedCacheRead)
        let extraCacheWrite = max(0, cacheWriteTokens)

        cost += (Double(extraInput) / perMillion) * remainderRate.inputPerM
        cost += (Double(extraOutput) / perMillion) * remainderRate.outputPerM
        cost += (Double(extraCacheRead) / perMillion) * remainderRate.cacheReadPerM
        cost += (Double(extraCacheWrite) / perMillion) * remainderRate.cacheWritePerM

        // If totalTokens comes from dailyActivity without in/out/cache split, price the unsplit remainder cleanly.
        let accountedTotal = max(attributedInput, inputTokens)
            + max(attributedOutput, outputTokens)
            + max(attributedCacheRead, cacheReadTokens)
            + extraCacheWrite
        let unsplitTokens = max(0, totalTokens - accountedTotal)
        if unsplitTokens > 0 {
            let unsplitInput = Double(unsplitTokens) * 0.80
            let unsplitOutput = Double(unsplitTokens) * 0.20
            cost += (unsplitInput / perMillion) * remainderRate.inputPerM
            cost += (unsplitOutput / perMillion) * remainderRate.outputPerM
        }

        return max(0.0, cost)
    }

    // MARK: - Fun Fact

    private static func makeFunFact(
        longestSessionSeconds: TimeInterval?,
        totalTokens: Int
    ) -> String {
        if let longest = longestSessionSeconds, longest >= 1_800 {
            let abbeyRoadSeconds = 2_820.0   // 47m
            let inceptionSeconds = 8_880.0   // 148m

            if longest >= 28_200.0 {
                let multiple = formatMultiple(longest / abbeyRoadSeconds)
                return "Your longest session is \(multiple) longer than listening to Abbey Road"
            } else if longest >= inceptionSeconds {
                let multiple = formatMultiple(longest / inceptionSeconds)
                return "Your longest session is \(multiple) longer than watching Inception"
            } else if longest >= abbeyRoadSeconds {
                let multiple = formatMultiple(longest / abbeyRoadSeconds)
                return "Your longest session is \(multiple) longer than listening to Abbey Road"
            } else {
                return "Your longest session ran \(UsageFormatters.formatSessionDuration(longest)) straight"
            }
        }

        if totalTokens >= 100_000 {
            let warAndPeaceTokens = 750_000.0
            let ratio = Double(totalTokens) / warAndPeaceTokens
            if ratio >= 1.0 {
                return "You've processed \(formatMultiple(ratio)) the length of War and Peace"
            } else {
                let percent = max(1, Int((ratio * 100.0).rounded()))
                return "You've processed ~\(percent)% the length of War and Peace"
            }
        }

        return "Every token counts — keep your coding streak alive"
    }

    private static func formatMultiple(_ ratio: Double) -> String {
        if ratio >= 10.0 {
            return "~\(Int(ratio.rounded()))x"
        }
        let rounded = (ratio * 10.0).rounded() / 10.0
        if rounded.truncatingRemainder(dividingBy: 1.0) == 0 {
            return "~\(Int(rounded))x"
        }
        return String(format: "~%.1fx", rounded)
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

    private struct ScoreQuartiles {
        let q1: Double
        let q2: Double
        let q3: Double
        let minVal: Double
        let maxVal: Double
        let count: Int
    }

    private static func computeQuartiles(sortedPositive: [Double]) -> ScoreQuartiles? {
        guard let first = sortedPositive.first, let last = sortedPositive.last else {
            return nil
        }
        return ScoreQuartiles(
            q1: percentile(sortedPositive, p: 0.25),
            q2: percentile(sortedPositive, p: 0.50),
            q3: percentile(sortedPositive, p: 0.75),
            minVal: first,
            maxVal: last,
            count: sortedPositive.count
        )
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        if sorted.count == 1 { return sorted[0] }
        let clampedP = max(0.0, min(1.0, p))
        let pos = clampedP * Double(sorted.count - 1)
        let lower = Int(floor(pos))
        let upper = Int(ceil(pos))
        if lower == upper {
            return sorted[lower]
        }
        let weight = pos - Double(lower)
        return sorted[lower] * (1.0 - weight) + sorted[upper] * weight
    }

    private static func quartileIntensityLevel(score: Double, quartiles: ScoreQuartiles?) -> Int {
        guard score > 0, let q = quartiles else { return 0 }
        if q.count == 1 { return 4 }
        if q.minVal == q.maxVal { return 2 }
        if score >= q.maxVal { return 4 }
        if score > q.q3 { return 4 }
        if score > q.q2 { return 3 }
        if score > q.q1 { return 2 }
        return 1
    }

    private static func computeStreaks(
        activeDates: Set<Date>,
        todayStart: Date,
        calendar: Calendar
    ) -> (current: Int, longest: Int) {
        guard !activeDates.isEmpty else { return (0, 0) }

        var current = 0
        let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart) ?? todayStart
        var cursor: Date? = activeDates.contains(todayStart)
            ? todayStart
            : (activeDates.contains(yesterdayStart) ? yesterdayStart : nil)

        while let day = cursor, activeDates.contains(day) {
            current += 1
            cursor = calendar.date(byAdding: .day, value: -1, to: day)
        }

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
            guard let provider = dominantProviderBySessionsFirst(
                sessionsByProvider: acc.sessionsByProvider,
                tokensByProvider: acc.tokensByProvider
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
            if lhs.sessions != rhs.sessions { return lhs.sessions > rhs.sessions }
            if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
            let ld = lhs.lastActiveAt ?? .distantPast
            let rd = rhs.lastActiveAt ?? .distantPast
            if ld != rd { return ld > rd }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func dominantProviderBySessionsFirst(
        sessionsByProvider: [ProviderID: Int],
        tokensByProvider: [ProviderID: Int]
    ) -> ProviderID? {
        let candidates = Set(sessionsByProvider.keys).union(tokensByProvider.keys)
        return candidates.sorted { lhs, rhs in
            let ls = sessionsByProvider[lhs] ?? 0
            let rs = sessionsByProvider[rhs] ?? 0
            if ls != rs { return ls > rs }
            let lt = tokensByProvider[lhs] ?? 0
            let rt = tokensByProvider[rhs] ?? 0
            if lt != rt { return lt > rt }
            return canonicalOrder(lhs) < canonicalOrder(rhs)
        }.first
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

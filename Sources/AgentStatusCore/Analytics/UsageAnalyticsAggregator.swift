import Foundation

/// Pure deterministic analytics aggregator computing strictly time-windowed contribution
/// heatmaps, streaks, provider shares, top models, top edited projects, peak hour,
/// longest session, cache breakdown, estimated API value, and playful fun facts.
public enum UsageAnalyticsAggregator {
    private struct ProviderWindowSlice {
        let snapshot: ProviderUsageSnapshot
        let local: LocalUsageStats
        let inRangePoints: [DailyActivityPoint]
        let windowTokens: Int
        let windowSessions: Int
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let cacheWriteTokens: Int
    }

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

        let useAllTimeElevation = (timeRange == .oneEightyDays || timeRange == .allTime)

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
        var slices: [ProviderWindowSlice] = []

        var totalInputTokens = 0
        var totalOutputTokens = 0
        var totalCacheReadTokens = 0
        var totalCacheWriteTokens = 0
        var longestSessionSeconds: TimeInterval?
        var combinedHourlyActivity: [Int: Int] = [:]

        for snapshot in filteredSnapshots {
            guard let local = snapshot.localStats else { continue }
            let provider = snapshot.provider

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

            var inRangePoints: [DailyActivityPoint] = []
            var wTokens = 0
            var wSessions = 0
            var wInput = 0
            var wOutput = 0
            var wCacheRead = 0
            var wCacheWrite = 0

            for point in points {
                let pointDay = calendar.startOfDay(for: point.date)
                if let cutoff = rangeCutoffDate, pointDay < cutoff {
                    continue
                }
                if pointDay > todayStart {
                    continue
                }

                inRangePoints.append(point)

                let pointSplitTotal = point.inputTokens + point.outputTokens + point.cacheReadTokens + point.cacheWriteTokens
                let effectivePointTokens = max(point.tokens, pointSplitTotal)

                let key = DailyActivityPoint.dateKey(for: pointDay, calendar: calendar)
                var acc = dayMap[key] ?? DayAccumulator(date: pointDay)
                acc.totalTokens += effectivePointTokens
                acc.totalSessions += point.sessions
                acc.totalRequests += point.requests
                acc.tokensByProvider[provider, default: 0] += effectivePointTokens
                acc.sessionsByProvider[provider, default: 0] += point.sessions
                acc.requestsByProvider[provider, default: 0] += point.requests
                dayMap[key] = acc

                wTokens += effectivePointTokens
                wSessions += point.sessions
                wInput += point.inputTokens
                wOutput += point.outputTokens
                wCacheRead += point.cacheReadTokens
                wCacheWrite += point.cacheWriteTokens
            }

            let wSplitSum = wInput + wOutput + wCacheRead + wCacheWrite
            let split7dSum = local.inputTokensLast7Days
                + local.outputTokensLast7Days
                + local.cachedTokensLast7Days
                + local.cacheWriteTokensLast7Days

            var pInput = 0
            var pOutput = 0
            var pCacheRead = 0
            var pCacheWrite = 0
            var pTokens = wTokens
            var pSessions = wSessions

            switch timeRange {
            case .sevenDays:
                // Strictly 7-day scoped: never consult total*AllTime.
                if wSplitSum > 0 {
                    pInput = wInput
                    pOutput = wOutput
                    pCacheRead = wCacheRead
                    pCacheWrite = wCacheWrite
                    pTokens = max(wTokens, wSplitSum)
                } else {
                    pInput = local.inputTokensLast7Days
                    pOutput = local.outputTokensLast7Days
                    pCacheRead = local.cachedTokensLast7Days
                    pCacheWrite = local.cacheWriteTokensLast7Days
                    if local.dailyActivity.isEmpty && pTokens == 0 {
                        pTokens = max(local.totalTokensLast7Days, split7dSum)
                    }
                }
                if local.dailyActivity.isEmpty && pSessions == 0 {
                    pSessions = local.sessionsLast7Days
                }

            case .thirtyDays:
                // Strictly 30-day scoped: never consult total*AllTime.
                if wSplitSum > 0 {
                    if wTokens > wSplitSum {
                        // Some older days in the 30d window had total tokens without a per-day split.
                        // Proportionally attribute the remainder using the known windowed split ratios.
                        let extra = Double(wTokens - wSplitSum)
                        let denom = Double(wSplitSum)
                        pInput = wInput + Int((extra * (Double(wInput) / denom)).rounded())
                        pOutput = wOutput + Int((extra * (Double(wOutput) / denom)).rounded())
                        pCacheRead = wCacheRead + Int((extra * (Double(wCacheRead) / denom)).rounded())
                        pCacheWrite = wCacheWrite + Int((extra * (Double(wCacheWrite) / denom)).rounded())
                    } else {
                        pInput = wInput
                        pOutput = wOutput
                        pCacheRead = wCacheRead
                        pCacheWrite = wCacheWrite
                    }
                    pTokens = max(wTokens, pInput + pOutput + pCacheRead + pCacheWrite)
                } else if wTokens > 0 && split7dSum > 0 {
                    // Extrapolate 7d split proportions strictly to the 30d daily token sum so 30D != 7D.
                    let target = Double(max(wTokens, local.totalTokensLast7Days))
                    let denom = Double(split7dSum)
                    pInput = Int((target * (Double(local.inputTokensLast7Days) / denom)).rounded())
                    pOutput = Int((target * (Double(local.outputTokensLast7Days) / denom)).rounded())
                    pCacheRead = Int((target * (Double(local.cachedTokensLast7Days) / denom)).rounded())
                    pCacheWrite = Int((target * (Double(local.cacheWriteTokensLast7Days) / denom)).rounded())
                    pTokens = max(wTokens, local.totalTokensLast7Days)
                } else {
                    pInput = local.inputTokensLast7Days
                    pOutput = local.outputTokensLast7Days
                    pCacheRead = local.cachedTokensLast7Days
                    pCacheWrite = local.cacheWriteTokensLast7Days
                    if local.dailyActivity.isEmpty && pTokens == 0 {
                        pTokens = max(local.totalTokensLast7Days, split7dSum)
                    } else if wTokens > 0 {
                        pTokens = wTokens
                    }
                }
                if pSessions == 0 && local.dailyActivity.isEmpty {
                    pSessions = local.sessionsLast7Days
                } else if local.sessionsLast7Days > pSessions && wSessions > 0 && wTokens < local.totalTokensLast7Days {
                    pSessions = local.sessionsLast7Days
                }

            case .oneEightyDays, .allTime:
                let allIn = local.totalInputTokensAllTime ?? 0
                let allOut = local.totalOutputTokensAllTime ?? 0
                let allCacheRead = local.totalCacheReadTokensAllTime ?? 0
                let allCacheWrite = local.totalCacheWriteTokensAllTime ?? 0
                let allTimeSplitSum = allIn + allOut + allCacheRead + allCacheWrite

                if allTimeSplitSum > wSplitSum {
                    pInput = max(wInput, allIn)
                    pOutput = max(wOutput, allOut)
                    pCacheRead = max(wCacheRead, allCacheRead)
                    pCacheWrite = max(wCacheWrite, allCacheWrite)
                } else if wSplitSum > 0 {
                    pInput = wInput
                    pOutput = wOutput
                    pCacheRead = wCacheRead
                    pCacheWrite = wCacheWrite
                } else {
                    pInput = local.totalInputTokensAllTime ?? local.inputTokensLast7Days
                    pOutput = local.totalOutputTokensAllTime ?? local.outputTokensLast7Days
                    pCacheRead = local.totalCacheReadTokensAllTime ?? local.cachedTokensLast7Days
                    pCacheWrite = local.totalCacheWriteTokensAllTime ?? local.cacheWriteTokensLast7Days
                }

                if local.dailyActivity.isEmpty && pTokens == 0 {
                    pTokens = local.totalTokensLast7Days
                }
                let effectiveAllTime = max(allTimeSplitSum, pInput + pOutput + pCacheRead + pCacheWrite)
                if effectiveAllTime > pTokens {
                    pTokens = effectiveAllTime
                }

                if local.dailyActivity.isEmpty && pSessions == 0 {
                    pSessions = local.sessionsLast7Days
                }
                if let allTimeSessions = local.totalSessionsAllTime, allTimeSessions > pSessions {
                    pSessions = allTimeSessions
                }
            }

            totalInputTokens += pInput
            totalOutputTokens += pOutput
            totalCacheReadTokens += pCacheRead
            totalCacheWriteTokens += pCacheWrite

            providerTokens[provider, default: 0] += pTokens
            providerSessions[provider, default: 0] += pSessions

            slices.append(ProviderWindowSlice(
                snapshot: snapshot,
                local: local,
                inRangePoints: inRangePoints,
                windowTokens: pTokens,
                windowSessions: pSessions,
                inputTokens: pInput,
                outputTokens: pOutput,
                cacheReadTokens: pCacheRead,
                cacheWriteTokens: pCacheWrite
            ))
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

        // Outlier-resistant quartile heatmap metric selection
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

        // Strictly windowed Most Used Models & Most Edited Projects
        let mostUsedModels = mergeWindowedModels(
            slices: slices,
            allFilteredSnapshots: filteredSnapshots,
            useAllTimeElevation: useAllTimeElevation
        )
        let mostEditedProjects = mergeWindowedProjects(
            slices: slices,
            rangeCutoffDate: rangeCutoffDate,
            todayStart: todayStart,
            calendar: calendar
        )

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

        let estimatedAPICostUSD = estimateWindowedAPICostUSD(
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

    // MARK: - Windowed API Cost Estimation (O(1) arithmetic, strictly bounded to selected window)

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

    /// Computes estimated API cost strictly from the selected window's token totals,
    /// weighted by the selected window's model distribution. Lifetime/unwindowed model
    /// totals can never inflate a 7D or 30D window's cost.
    private static func estimateWindowedAPICostUSD(
        mostUsedModels: [ModelBreakdown],
        mostUsedProvider: ProviderID?,
        totalTokens: Int,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int
    ) -> Double {
        let accountedTotal = inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens
        let effectiveTotal = max(totalTokens, accountedTotal)
        guard effectiveTotal > 0 else { return 0.0 }

        // Weighted blended rate from windowed model shares
        let modelWeightSum = mostUsedModels.reduce(0) { acc, model in
            acc + max(0, model.totalTokens ?? 0)
        }

        let blendedRate: ModelAPIRate
        if modelWeightSum > 0 {
            var wIn = 0.0
            var wOut = 0.0
            var wCacheRead = 0.0
            var wCacheWrite = 0.0
            let denom = Double(modelWeightSum)
            for model in mostUsedModels {
                let weight = Double(max(0, model.totalTokens ?? 0)) / denom
                guard weight > 0 else { continue }
                let r = apiRate(forModelName: model.name)
                wIn += weight * r.inputPerM
                wOut += weight * r.outputPerM
                wCacheRead += weight * r.cacheReadPerM
                wCacheWrite += weight * r.cacheWritePerM
            }
            blendedRate = ModelAPIRate(
                inputPerM: wIn,
                outputPerM: wOut,
                cacheReadPerM: wCacheRead,
                cacheWritePerM: wCacheWrite
            )
        } else {
            blendedRate = fallbackRate(for: mostUsedProvider)
        }

        let perMillion = 1_000_000.0
        var cost = 0.0
        cost += (Double(max(0, inputTokens)) / perMillion) * blendedRate.inputPerM
        cost += (Double(max(0, outputTokens)) / perMillion) * blendedRate.outputPerM
        cost += (Double(max(0, cacheReadTokens)) / perMillion) * blendedRate.cacheReadPerM
        cost += (Double(max(0, cacheWriteTokens)) / perMillion) * blendedRate.cacheWritePerM

        let unsplitTokens = max(0, totalTokens - accountedTotal)
        if unsplitTokens > 0 {
            let unsplitInput = Double(unsplitTokens) * 0.80
            let unsplitOutput = Double(unsplitTokens) * 0.20
            cost += (unsplitInput / perMillion) * blendedRate.inputPerM
            cost += (unsplitOutput / perMillion) * blendedRate.outputPerM
        }

        return max(0.0, cost)
    }

    // MARK: - Windowed Models & Projects

    private static func mergeWindowedModels(
        slices: [ProviderWindowSlice],
        allFilteredSnapshots: [ProviderUsageSnapshot],
        useAllTimeElevation: Bool
    ) -> [ModelBreakdown] {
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

        func accumulate(_ model: ModelBreakdown, mode: MergeMode) {
            let trimmed = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            guard !key.isEmpty else { return }

            if var existing = map[key] {
                if let pct = model.usedPercent {
                    existing.usedPercent = max(existing.usedPercent ?? 0, pct)
                }
                switch mode {
                case .add:
                    existing.inputTokens = addOptional(existing.inputTokens, model.inputTokens)
                    existing.outputTokens = addOptional(existing.outputTokens, model.outputTokens)
                    existing.cachedTokens = addOptional(existing.cachedTokens, model.cachedTokens)
                    existing.reasoningTokens = addOptional(existing.reasoningTokens, model.reasoningTokens)
                    existing.requestCount = addOptional(existing.requestCount, model.requestCount)
                case .takeMax:
                    existing.inputTokens = maxOptional(existing.inputTokens, model.inputTokens)
                    existing.outputTokens = maxOptional(existing.outputTokens, model.outputTokens)
                    existing.cachedTokens = maxOptional(existing.cachedTokens, model.cachedTokens)
                    existing.reasoningTokens = maxOptional(existing.reasoningTokens, model.reasoningTokens)
                    existing.requestCount = maxOptional(existing.requestCount, model.requestCount)
                }
                if let reset = model.resetsAt {
                    existing.resetsAt = existing.resetsAt.map { min($0, reset) } ?? reset
                }
                map[key] = existing
            } else {
                map[key] = ModelAcc(
                    id: key,
                    name: trimmed,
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

        enum MergeMode {
            case add
            case takeMax
        }

        let slicedProviderIDs = Set(slices.map { $0.snapshot.provider })

        for slice in slices {
            // 1. Aggregate per-day modelTokens strictly inside the selected time range
            var dailyModelTotals: [String: (displayName: String, tokens: Int)] = [:]
            for point in slice.inRangePoints {
                for (rawName, count) in point.modelTokens where count > 0 {
                    let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = trimmed.lowercased()
                    guard !key.isEmpty else { continue }
                    if var cur = dailyModelTotals[key] {
                        cur.tokens += count
                        dailyModelTotals[key] = cur
                    } else {
                        dailyModelTotals[key] = (trimmed, count)
                    }
                }
            }

            let splitDenom = slice.inputTokens + slice.outputTokens + slice.cacheReadTokens + slice.cacheWriteTokens
            let inRatio: Double = splitDenom > 0 ? Double(slice.inputTokens) / Double(splitDenom) : 0.80
            let outRatio: Double = splitDenom > 0 ? Double(slice.outputTokens) / Double(splitDenom) : 0.20

            var providerModels: [String: ModelBreakdown] = [:]

            if !dailyModelTotals.isEmpty {
                // Build windowed breakdowns directly from in-range daily model tokens
                // (preserving realistic in/out/cached proportions so cost estimation is exact).
                let sumDailyModelTokens = dailyModelTotals.values.reduce(0) { $0 + $1.tokens }
                let capScale: Double = (!useAllTimeElevation && slice.windowTokens > 0 && sumDailyModelTokens > slice.windowTokens)
                    ? Double(slice.windowTokens) / Double(sumDailyModelTokens)
                    : 1.0

                for (key, entry) in dailyModelTotals {
                    let scaledTotal = max(1, Int((Double(entry.tokens) * capScale).rounded()))
                    let mIn = Int((Double(scaledTotal) * inRatio).rounded())
                    let mOut = Int((Double(scaledTotal) * outRatio).rounded())
                    let mCache = max(0, scaledTotal - mIn - mOut)
                    providerModels[key] = ModelBreakdown(
                        id: key,
                        name: entry.displayName,
                        inputTokens: mIn,
                        outputTokens: mOut,
                        cachedTokens: mCache > 0 ? mCache : nil
                    )
                }

                if useAllTimeElevation {
                    // For 180D / 1Y, merge lifetime localStats.perModel via max per normalized model name
                    // so stats-cache.json lifetime billions reconcile cleanly with totalTokens.
                    for model in slice.local.perModel {
                        let trimmed = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let key = trimmed.lowercased()
                        guard !key.isEmpty else { continue }
                        if let existing = providerModels[key] {
                            let existingTotal = existing.totalTokens ?? 0
                            let lifetimeTotal = model.totalTokens ?? 0
                            if lifetimeTotal >= existingTotal {
                                providerModels[key] = model
                            }
                        } else {
                            providerModels[key] = model
                        }
                    }
                }
            } else if !slice.local.perModel.isEmpty {
                if useAllTimeElevation {
                    for model in slice.local.perModel {
                        let key = model.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !key.isEmpty {
                            providerModels[key] = model
                        }
                    }
                } else if slice.windowTokens > 0 {
                    // Provider did not emit per-day modelTokens: proportionally scale localStats.perModel
                    // down so sum(models) NEVER exceeds the provider's actual 7D/30D windowTokens!
                    let sumPerModel = slice.local.perModel.compactMap(\.totalTokens).reduce(0, +)
                    let scale: Double = sumPerModel > slice.windowTokens
                        ? Double(slice.windowTokens) / Double(sumPerModel)
                        : 1.0

                    for model in slice.local.perModel {
                        let key = model.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        guard !key.isEmpty else { continue }
                        if scale < 1.0 {
                            let scaledIn = model.inputTokens.map { Int((Double($0) * scale).rounded()) }
                            let scaledOut = model.outputTokens.map { Int((Double($0) * scale).rounded()) }
                            let scaledCache = model.cachedTokens.map { Int((Double($0) * scale).rounded()) }
                            let scaledReasoning = model.reasoningTokens.map { Int((Double($0) * scale).rounded()) }
                            let scaledReqs = model.requestCount.map { max(1, Int((Double($0) * scale).rounded())) }
                            let scaled = ModelBreakdown(
                                id: model.id,
                                name: model.name,
                                usedPercent: model.usedPercent,
                                resetsAt: model.resetsAt,
                                inputTokens: scaledIn,
                                outputTokens: scaledOut,
                                cachedTokens: scaledCache,
                                reasoningTokens: scaledReasoning,
                                requestCount: scaledReqs
                            )
                            if (scaled.totalTokens ?? 0) > 0 {
                                providerModels[key] = scaled
                            }
                        } else {
                            providerModels[key] = model
                        }
                    }
                }
            } else if !slice.snapshot.modelBreakdowns.isEmpty && slice.windowTokens > 0 {
                for model in slice.snapshot.modelBreakdowns {
                    let key = model.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !key.isEmpty {
                        providerModels[key] = model
                    }
                }
            }

            // Sum across distinct providers into global `map`
            for model in providerModels.values {
                accumulate(model, mode: .add)
            }
        }

        // Also include quota-only snapshots without localStats if no local models existed
        for snapshot in allFilteredSnapshots where !slicedProviderIDs.contains(snapshot.provider) {
            for model in snapshot.modelBreakdowns {
                accumulate(model, mode: .add)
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

    private static func mergeWindowedProjects(
        slices: [ProviderWindowSlice],
        rangeCutoffDate: Date?,
        todayStart: Date,
        calendar: Calendar
    ) -> [ProjectActivityStat] {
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

        func addProject(
            name: String,
            path: String,
            provider: ProviderID,
            sessions: Int,
            tokens: Int,
            lastActiveAt: Date?
        ) {
            let normalizedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = (normalizedPath.isEmpty ? name : normalizedPath).lowercased()
            guard !key.isEmpty else { return }

            var acc = map[key] ?? ProjectAcc(name: name, path: normalizedPath)
            acc.sessions += max(0, sessions)
            acc.tokens += max(0, tokens)
            acc.sessionsByProvider[provider, default: 0] += max(0, sessions)
            acc.tokensByProvider[provider, default: 0] += max(0, tokens)
            if let active = lastActiveAt {
                acc.lastActiveAt = acc.lastActiveAt.map { max($0, active) } ?? active
            }
            map[key] = acc
        }

        for slice in slices {
            let provider = slice.snapshot.provider
            var lookupByKey: [String: ProjectActivityStat] = [:]
            for project in slice.local.topProjects {
                let normalizedPath = project.path.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = (normalizedPath.isEmpty ? project.name : normalizedPath).lowercased()
                lookupByKey[key] = project
            }

            // Check if any dailyActivity point for this provider carries projectSessions
            let providerHasDailyProjects = slice.local.dailyActivity.contains { !$0.projectSessions.isEmpty }

            if providerHasDailyProjects {
                var windowedSessions: [String: (path: String, sessions: Int, lastDate: Date)] = [:]
                for point in slice.inRangePoints {
                    for (rawPath, count) in point.projectSessions where count > 0 {
                        let normalizedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        let key = normalizedPath.lowercased()
                        guard !key.isEmpty else { continue }
                        if var cur = windowedSessions[key] {
                            cur.sessions += count
                            if point.date > cur.lastDate {
                                cur.lastDate = point.date
                            }
                            windowedSessions[key] = cur
                        } else {
                            windowedSessions[key] = (normalizedPath, count, point.date)
                        }
                    }
                }

                for (key, entry) in windowedSessions {
                    let meta = lookupByKey[key]
                    let displayName: String
                    if let metaName = meta?.name, !metaName.isEmpty {
                        displayName = metaName
                    } else {
                        let lastComp = URL(fileURLWithPath: entry.path).lastPathComponent
                        displayName = lastComp.isEmpty ? entry.path : lastComp
                    }
                    let scaledTokens: Int = {
                        guard let meta, meta.sessions > 0, meta.tokens > 0 else { return 0 }
                        let ratio = min(1.0, Double(entry.sessions) / Double(meta.sessions))
                        return Int((Double(meta.tokens) * ratio).rounded())
                    }()
                    addProject(
                        name: displayName,
                        path: entry.path,
                        provider: provider,
                        sessions: entry.sessions,
                        tokens: scaledTokens,
                        lastActiveAt: maxOptionalDate(meta?.lastActiveAt, entry.lastDate)
                    )
                }
            } else {
                // Fallback when provider has not emitted daily projectSessions:
                // for 7D/30D filter strictly to projects active inside the window!
                for project in slice.local.topProjects {
                    if let cutoff = rangeCutoffDate {
                        if let activeAt = project.lastActiveAt {
                            let activeDay = calendar.startOfDay(for: activeAt)
                            if activeDay < cutoff || activeDay > todayStart {
                                continue
                            }
                        }
                    }
                    addProject(
                        name: project.name,
                        path: project.path,
                        provider: project.provider,
                        sessions: project.sessions,
                        tokens: project.tokens,
                        lastActiveAt: project.lastActiveAt
                    )
                }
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

    private static func maxOptional(_ lhs: Int?, _ rhs: Int?) -> Int? {
        switch (lhs, rhs) {
        case let (.some(a), .some(b)): max(a, b)
        case let (.some(a), .none): a
        case let (.none, .some(b)): b
        case (.none, .none): nil
        }
    }

    private static func maxOptionalDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (.some(a), .some(b)): max(a, b)
        case let (.some(a), .none): a
        case let (.none, .some(b)): b
        case (.none, .none): nil
        }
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

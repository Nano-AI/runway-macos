import Foundation
import Testing
@testable import AgentStatusCore

@Suite("UsageAnalyticsAggregator")
struct UsageAnalyticsAggregatorTests {
    private static func makeUTCDate(year: Int, month: Int, day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    @Test("Aggregates contribution grid, streaks, provider shares, models, and projects across providers")
    func aggregatesCrossProviderStats() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)
        let day0 = calendar.startOfDay(for: now)
        let day1 = calendar.date(byAdding: .day, value: -1, to: day0)!
        let day2 = calendar.date(byAdding: .day, value: -2, to: day0)!
        let day5 = calendar.date(byAdding: .day, value: -5, to: day0)!
        let day6 = calendar.date(byAdding: .day, value: -6, to: day0)!

        let claudeSnap = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                sessionsToday: 3,
                sessionsLast7Days: 8,
                totalTokensToday: 1_000_000,
                totalTokensLast7Days: 2_500_000,
                inputTokensLast7Days: 1_500_000,
                outputTokensLast7Days: 400_000,
                cachedTokensLast7Days: 600_000,
                perModel: [
                    ModelBreakdown(
                        id: "opus",
                        name: "Claude Opus 4",
                        inputTokens: 1_200_000,
                        outputTokens: 300_000,
                        requestCount: 40
                    )
                ],
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .claude, sessions: 3, tokens: 1_000_000),
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day1, calendar: calendar), date: day1, provider: .claude, sessions: 2, tokens: 500_000),
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day5, calendar: calendar), date: day5, provider: .claude, sessions: 1, tokens: 200_000),
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day6, calendar: calendar), date: day6, provider: .claude, sessions: 2, tokens: 800_000)
                ],
                topProjects: [
                    ProjectActivityStat(name: "runway-macos", path: "/Users/dev/runway-macos", provider: .claude, sessions: 5, tokens: 1_800_000, lastActiveAt: now)
                ]
            ),
            fetchedAt: now
        )

        let codexSnap = ProviderUsageSnapshot(
            provider: .codex,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                sessionsToday: 1,
                sessionsLast7Days: 4,
                totalTokensToday: 250_000,
                totalTokensLast7Days: 1_000_000,
                inputTokensLast7Days: 600_000,
                outputTokensLast7Days: 200_000,
                cachedTokensLast7Days: 200_000,
                perModel: [
                    ModelBreakdown(
                        id: "gpt5",
                        name: "GPT-5 Codex",
                        inputTokens: 600_000,
                        outputTokens: 200_000,
                        requestCount: 25
                    )
                ],
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .codex, sessions: 1, tokens: 250_000),
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day2, calendar: calendar), date: day2, provider: .codex, sessions: 3, tokens: 750_000)
                ],
                topProjects: [
                    ProjectActivityStat(name: "runway-macos", path: "/Users/dev/runway-macos", provider: .codex, sessions: 2, tokens: 600_000, lastActiveAt: day1),
                    ProjectActivityStat(name: "core-api", path: "/Users/dev/core-api", provider: .codex, sessions: 2, tokens: 400_000, lastActiveAt: day2)
                ]
            ),
            fetchedAt: now
        )

        let result = UsageAnalyticsAggregator.aggregate(
            snapshots: [claudeSnap, codexSnap],
            timeRange: .sevenDays,
            providerFilter: .all,
            now: now,
            calendar: calendar
        )

        #expect(result.timeRange == .sevenDays)
        #expect(result.providerFilter == .all)
        #expect(result.contributionGrid.count == 7)
        #expect(result.totalTokens == 3_500_000)
        #expect(result.totalSessions == 12)
        #expect(result.inputTokens == 2_100_000)
        #expect(result.outputTokens == 600_000)
        #expect(result.cachedTokens == 800_000)
        #expect(result.activeDays == 5)
        // Active on day0, day1, day2 -> current streak 3; day5, day6 -> run of 2 -> longest 3
        #expect(result.currentStreakDays == 3)
        #expect(result.longestStreakDays == 3)
        #expect(result.mostUsedProvider == .claude)

        // Merged runway-macos project combines Claude (1.8M) + Codex (0.6M) = 2.4M, dominant = Claude
        #expect(result.mostEditedProjects.count == 2)
        #expect(result.mostEditedProjects.first?.name == "runway-macos")
        #expect(result.mostEditedProjects.first?.tokens == 2_400_000)
        #expect(result.mostEditedProjects.first?.sessions == 7)
        #expect(result.mostEditedProjects.first?.provider == .claude)

        // Models ranked by totalTokens descending
        #expect(result.mostUsedModels.map(\.name) == ["Claude Opus 4", "GPT-5 Codex"])

        // Claude Code /stats derived metrics
        #expect(result.favoriteModel?.name == "Claude Opus 4")
        #expect(result.totalWindowDays == 7)
        #expect(result.averageTokensPerActiveDay == 3_500_000 / 5)
        #expect(result.peakDay?.id == DailyActivityPoint.dateKey(for: day0, calendar: calendar))
        #expect(result.peakDay?.totalTokens == 1_250_000)

        // Contribution grid intensity levels: today has max (1.25M -> level 4), day3/day4 inactive -> level 0
        let todayCell = result.contributionGrid.last
        #expect(todayCell?.totalTokens == 1_250_000)
        #expect(todayCell?.dominantProvider == .claude)
        #expect(todayCell?.intensityLevel == 4)

        let day3Key = DailyActivityPoint.dateKey(for: calendar.date(byAdding: .day, value: -3, to: day0)!, calendar: calendar)
        let emptyCell = result.contributionGrid.first(where: { $0.id == day3Key })
        #expect(emptyCell?.intensityLevel == 0)
        #expect(emptyCell?.dominantProvider == nil)
    }

    @Test("Provider filter and time range filter slice activity accurately")
    func filtersByProviderAndTimeRange() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)
        let day0 = calendar.startOfDay(for: now)
        let day20 = calendar.date(byAdding: .day, value: -20, to: day0)!

        let agy = ProviderUsageSnapshot(
            provider: .antigravity,
            status: .healthy,
            source: .liveCLI,
            localStats: LocalUsageStats(
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .antigravity, sessions: 2, tokens: 100_000),
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day20, calendar: calendar), date: day20, provider: .antigravity, sessions: 4, tokens: 400_000)
                ]
            ),
            fetchedAt: now
        )
        let claude = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .claude, sessions: 5, tokens: 900_000)
                ]
            ),
            fetchedAt: now
        )

        let sevenDayAgy = UsageAnalyticsAggregator.aggregate(
            snapshots: [agy, claude],
            timeRange: .sevenDays,
            providerFilter: .antigravity,
            now: now,
            calendar: calendar
        )
        #expect(sevenDayAgy.contributionGrid.count == 7)
        #expect(sevenDayAgy.totalTokens == 100_000)
        #expect(sevenDayAgy.totalSessions == 2)
        #expect(sevenDayAgy.mostUsedProvider == .antigravity)

        let thirtyDayAgy = UsageAnalyticsAggregator.aggregate(
            snapshots: [agy, claude],
            timeRange: .thirtyDays,
            providerFilter: .antigravity,
            now: now,
            calendar: calendar
        )
        #expect(thirtyDayAgy.contributionGrid.count == 30)
        #expect(thirtyDayAgy.totalTokens == 500_000)
        #expect(thirtyDayAgy.totalSessions == 6)

        let allTime = UsageAnalyticsAggregator.aggregate(
            snapshots: [agy, claude],
            timeRange: .allTime,
            providerFilter: .all,
            now: now,
            calendar: calendar
        )
        #expect(allTime.contributionGrid.count == 365)
        #expect(allTime.totalWindowDays == 365)
        #expect(allTime.totalTokens == 1_400_000)

        let oneEighty = UsageAnalyticsAggregator.aggregate(
            snapshots: [agy, claude],
            timeRange: .oneEightyDays,
            providerFilter: .all,
            now: now,
            calendar: calendar
        )
        #expect(oneEighty.contributionGrid.count == 180)
        #expect(oneEighty.totalWindowDays == 180)
    }

    @Test("Aggregates cache read/write, lifetime totals, longest session, peak hour, and playful fun facts")
    func aggregatesExtendedShareCardMetrics() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)
        let day0 = calendar.startOfDay(for: now)

        let expectedLongest: TimeInterval = 7 * 86_400 + 12 * 3_600 + 47 * 60 // ~230x Abbey Road

        let claude = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                sessionsToday: 4,
                sessionsLast7Days: 20,
                totalTokensToday: 1_000_000,
                totalTokensLast7Days: 8_000_000,
                inputTokensLast7Days: 2_000_000,
                outputTokensLast7Days: 500_000,
                cachedTokensLast7Days: 4_500_000,
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .claude, sessions: 4, tokens: 1_000_000)
                ],
                cacheWriteTokensLast7Days: 1_000_000,
                totalInputTokensAllTime: 2_000_000_000,
                totalOutputTokensAllTime: 500_000_000,
                totalCacheReadTokensAllTime: 70_000_000_000,
                totalCacheWriteTokensAllTime: 6_000_000_000,
                totalSessionsAllTime: 1_420,
                longestSessionSeconds: expectedLongest,
                hourlyActivity: [10: 15, 14: 40, 22: 20]
            ),
            fetchedAt: now
        )

        let codex = ProviderUsageSnapshot(
            provider: .codex,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                longestSessionSeconds: 4 * 3_600,
                hourlyActivity: [14: 25, 22: 10]
            ),
            fetchedAt: now
        )

        let stats180 = UsageAnalyticsAggregator.aggregate(
            snapshots: [claude, codex],
            timeRange: .oneEightyDays,
            providerFilter: .all,
            now: now,
            calendar: calendar
        )

        #expect(stats180.totalTokens == 78_500_000_000)
        #expect(stats180.cacheReadTokens == 70_000_000_000)
        #expect(stats180.cacheWriteTokens == 6_000_000_000)
        #expect(stats180.cachedTokens == 76_000_000_000)
        #expect(stats180.totalSessions == 1_420)
        #expect(stats180.longestSessionSeconds == expectedLongest)
        #expect(stats180.peakHour == 14)
        #expect(stats180.funFact.contains("~231x longer than listening to Abbey Road"))

        // Medium session (4h) -> Inception fun fact
        let codexOnly = UsageAnalyticsAggregator.aggregate(
            snapshots: [codex],
            timeRange: .thirtyDays,
            providerFilter: .codex,
            now: now,
            calendar: calendar
        )
        #expect(codexOnly.funFact.contains("watching Inception"))

        // Token-only (no longestSessionSeconds) -> War and Peace fun fact
        let tokenOnly = ProviderUsageSnapshot(
            provider: .antigravity,
            status: .healthy,
            source: .liveCLI,
            localStats: LocalUsageStats(
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .antigravity, sessions: 3, tokens: 3_000_000)
                ]
            ),
            fetchedAt: now
        )
        let warAndPeace = UsageAnalyticsAggregator.aggregate(
            snapshots: [tokenOnly],
            timeRange: .sevenDays,
            providerFilter: .all,
            now: now,
            calendar: calendar
        )
        #expect(warAndPeace.funFact.contains("War and Peace"))

        // Empty fallback fun fact
        let empty = UsageAnalyticsAggregator.aggregate(
            snapshots: [],
            timeRange: .sevenDays,
            providerFilter: .all,
            now: now,
            calendar: calendar
        )
        #expect(empty.funFact == "Every token counts — keep your coding streak alive")
        #expect(empty.estimatedAPICostUSD == 0.0)
    }

    @Test("Estimates API dollar cost accurately across model tiers and lifetime cache scaling")
    func estimatesAPICostUSD() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)
        let day0 = calendar.startOfDay(for: now)

        // Exact check: 1M in ($3) + 1M out ($15) + 10M cache read ($3) + 2M cache write ($7.50) = $28.50 on Sonnet
        let sonnetSnap = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                inputTokensLast7Days: 1_000_000,
                outputTokensLast7Days: 1_000_000,
                cachedTokensLast7Days: 10_000_000,
                perModel: [
                    ModelBreakdown(
                        id: "sonnet",
                        name: "Claude Sonnet 4.5",
                        inputTokens: 1_000_000,
                        outputTokens: 1_000_000,
                        cachedTokens: 10_000_000
                    )
                ],
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .claude, sessions: 2, tokens: 14_000_000)
                ],
                cacheWriteTokensLast7Days: 2_000_000
            ),
            fetchedAt: now
        )
        let sonnetStats = UsageAnalyticsAggregator.aggregate(
            snapshots: [sonnetSnap],
            timeRange: .sevenDays,
            providerFilter: .claude,
            now: now,
            calendar: calendar
        )
        #expect(abs(sonnetStats.estimatedAPICostUSD - 28.50) < 0.01)

        // Opus 4.5 rate check: 2M in ($10) + 1M out ($25) + 10M cache read ($5) = $40.00
        let opus45Snap = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                inputTokensLast7Days: 2_000_000,
                outputTokensLast7Days: 1_000_000,
                cachedTokensLast7Days: 10_000_000,
                perModel: [
                    ModelBreakdown(
                        id: "opus45",
                        name: "Claude Opus 4.5",
                        inputTokens: 2_000_000,
                        outputTokens: 1_000_000,
                        cachedTokens: 10_000_000
                    )
                ],
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .claude, sessions: 1, tokens: 13_000_000)
                ]
            ),
            fetchedAt: now
        )
        let opus45Stats = UsageAnalyticsAggregator.aggregate(
            snapshots: [opus45Snap],
            timeRange: .sevenDays,
            providerFilter: .claude,
            now: now,
            calendar: calendar
        )
        #expect(abs(opus45Stats.estimatedAPICostUSD - 40.0) < 0.01)

        // Codex rate check: 5M in ($10) + 1M out ($8) + 4M cache read ($2) = $20.00
        let codexSnap = ProviderUsageSnapshot(
            provider: .codex,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                inputTokensLast7Days: 5_000_000,
                outputTokensLast7Days: 1_000_000,
                cachedTokensLast7Days: 4_000_000,
                perModel: [
                    ModelBreakdown(
                        id: "gpt5",
                        name: "GPT-5 Codex",
                        inputTokens: 5_000_000,
                        outputTokens: 1_000_000,
                        cachedTokens: 4_000_000
                    )
                ],
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .codex, sessions: 1, tokens: 10_000_000)
                ]
            ),
            fetchedAt: now
        )
        let codexStats = UsageAnalyticsAggregator.aggregate(
            snapshots: [codexSnap],
            timeRange: .sevenDays,
            providerFilter: .codex,
            now: now,
            calendar: calendar
        )
        #expect(abs(codexStats.estimatedAPICostUSD - 20.0) < 0.01)
    }

    @Test("Quartile heatmap normalization prevents a single outlier day from crushing normal coding days")
    func quartileHeatmapResistsOutliers() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)
        let day0 = calendar.startOfDay(for: now)

        // 12 active days: 11 normal days (requests 10..60, tokens 1M..6M) + 1 giant outlier day (500M tokens, 800 requests)
        let values: [(offset: Int, reqs: Int, tokens: Int)] = [
            (0, 800, 500_000_000),
            (1, 60, 6_000_000),
            (2, 55, 5_500_000),
            (3, 45, 4_500_000),
            (4, 40, 4_000_000),
            (5, 35, 3_500_000),
            (6, 30, 3_000_000),
            (7, 25, 2_500_000),
            (8, 20, 2_000_000),
            (9, 15, 1_500_000),
            (10, 12, 1_200_000),
            (11, 10, 1_000_000)
        ]

        let daily = values.map { entry -> DailyActivityPoint in
            let date = calendar.date(byAdding: .day, value: -entry.offset, to: day0)!
            return DailyActivityPoint(
                id: DailyActivityPoint.dateKey(for: date, calendar: calendar),
                date: date,
                provider: .claude,
                sessions: max(1, entry.reqs / 10),
                tokens: entry.tokens,
                requests: entry.reqs
            )
        }

        let snap = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(dailyActivity: daily),
            fetchedAt: now
        )

        let stats = UsageAnalyticsAggregator.aggregate(
            snapshots: [snap],
            timeRange: .thirtyDays,
            providerFilter: .claude,
            now: now,
            calendar: calendar
        )

        let activeCells = stats.contributionGrid.filter { $0.intensityLevel > 0 }
        #expect(activeCells.count == 12)
        // Normal high-activity days (55, 60 requests) MUST NOT be crushed to Level 1 by the 800-request / 500M outlier!
        let levelCounts = Dictionary(grouping: activeCells, by: \.intensityLevel).mapValues(\.count)
        #expect((levelCounts[4] ?? 0) >= 2)
        #expect((levelCounts[3] ?? 0) >= 2)
        #expect((levelCounts[2] ?? 0) >= 2)
        #expect((levelCounts[1] ?? 0) >= 2)
        #expect(stats.peakDay?.id == DailyActivityPoint.dateKey(for: day0, calendar: calendar))
    }

    @Test("mostUsedModels totalTokens reconciles accurately with lifetime totalTokens including cache tokens")
    func mostUsedModelsReconcilesWithTotalTokens() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)
        let day0 = calendar.startOfDay(for: now)

        let opus = ModelBreakdown(
            id: "claude-opus-5.5",
            name: "Claude Opus 5.5",
            inputTokens: 1_500_000_000,
            outputTokens: 300_000_000,
            cachedTokens: 58_200_000_000,
            requestCount: 12_000
        )
        let sonnet = ModelBreakdown(
            id: "claude-sonnet-4.5",
            name: "Claude Sonnet 4.5",
            inputTokens: 500_000_000,
            outputTokens: 200_000_000,
            cachedTokens: 17_800_000_000,
            requestCount: 8_000
        )

        let snap = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                perModel: [opus, sonnet],
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day0, calendar: calendar), date: day0, provider: .claude, sessions: 5, tokens: 10_000_000, requests: 80)
                ],
                totalInputTokensAllTime: 2_000_000_000,
                totalOutputTokensAllTime: 500_000_000,
                totalCacheReadTokensAllTime: 70_000_000_000,
                totalCacheWriteTokensAllTime: 6_000_000_000,
                totalSessionsAllTime: 900
            ),
            fetchedAt: now
        )

        let stats = UsageAnalyticsAggregator.aggregate(
            snapshots: [snap],
            timeRange: .oneEightyDays,
            providerFilter: .claude,
            now: now,
            calendar: calendar
        )

        let sumModels = stats.mostUsedModels.compactMap(\.totalTokens).reduce(0, +)
        #expect(stats.totalTokens == 78_500_000_000)
        #expect(sumModels == 78_500_000_000)
        #expect(stats.mostUsedModels.first?.name == "Claude Opus 5.5")
        #expect(stats.mostUsedModels.first?.totalTokens == 60_000_000_000)
    }

    @Test("mostEditedProjects ranks real high-session projects above 1-session cache-bloated scratch folders")
    func mostEditedProjectsRanksBySessionsFirst() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)

        let claude = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                topProjects: [
                    ProjectActivityStat(
                        name: "2026-12-07-scratch-live",
                        path: "/Users/dev/2026-12-07-scratch-live",
                        provider: .claude,
                        sessions: 1,
                        tokens: 1_400_000_000,
                        lastActiveAt: now
                    ),
                    ProjectActivityStat(
                        name: "main-product",
                        path: "/Users/dev/main-product",
                        provider: .claude,
                        sessions: 80,
                        tokens: 95_000_000,
                        lastActiveAt: now.addingTimeInterval(-3_600)
                    ),
                    ProjectActivityStat(
                        name: "backend-api",
                        path: "/Users/dev/backend-api",
                        provider: .claude,
                        sessions: 35,
                        tokens: 40_000_000,
                        lastActiveAt: now.addingTimeInterval(-7_200)
                    )
                ]
            ),
            fetchedAt: now
        )

        let codex = ProviderUsageSnapshot(
            provider: .codex,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                topProjects: [
                    ProjectActivityStat(
                        name: "backend-api",
                        path: "/Users/dev/backend-api",
                        provider: .codex,
                        sessions: 50,
                        tokens: 30_000_000,
                        lastActiveAt: now
                    )
                ]
            ),
            fetchedAt: now
        )

        let stats = UsageAnalyticsAggregator.aggregate(
            snapshots: [claude, codex],
            timeRange: .oneEightyDays,
            providerFilter: .all,
            now: now,
            calendar: calendar
        )

        // Merged backend-api has 35+50=85 sessions (#1, dominant Codex), main-product has 80 sessions (#2), scratch folder has 1 session (#3)
        #expect(stats.mostEditedProjects.map(\.name) == ["backend-api", "main-product", "2026-12-07-scratch-live"])
        #expect(stats.mostEditedProjects[0].sessions == 85)
        #expect(stats.mostEditedProjects[0].provider == .codex)
        #expect(stats.mostEditedProjects[1].sessions == 80)
        #expect(stats.mostEditedProjects[2].sessions == 1)
    }

    @Test("Strict windowing enforces monotonic tokens, API cost, models, and projects across 7D < 30D < 180D")
    func strictWindowingEnforcesMonotonicity() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)
        let day0 = calendar.startOfDay(for: now)
        let day2 = calendar.date(byAdding: .day, value: -2, to: day0)!    // inside 7D
        let day15 = calendar.date(byAdding: .day, value: -15, to: day0)!  // inside 30D, outside 7D
        let day90 = calendar.date(byAdding: .day, value: -90, to: day0)!  // inside 180D, outside 30D

        // Massive 78.5B lifetime stats-cache history ($47k+ API value), while last 7D only used 50M tokens (~$15-$50)
        let claude = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .liveAPI,
            localStats: LocalUsageStats(
                sessionsToday: 2,
                sessionsLast7Days: 5,
                totalTokensToday: 20_000_000,
                totalTokensLast7Days: 50_000_000,
                inputTokensLast7Days: 2_000_000,
                outputTokensLast7Days: 500_000,
                cachedTokensLast7Days: 45_000_000,
                perModel: [
                    ModelBreakdown(
                        id: "claude-opus-5-5",
                        name: "Claude Opus 5.5",
                        inputTokens: 1_500_000_000,
                        outputTokens: 300_000_000,
                        cachedTokens: 58_200_000_000
                    ),
                    ModelBreakdown(
                        id: "claude-sonnet-4-5",
                        name: "Claude Sonnet 4.5",
                        inputTokens: 500_000_000,
                        outputTokens: 200_000_000,
                        cachedTokens: 17_800_000_000
                    )
                ],
                dailyActivity: [
                    // 7D day: only Sonnet on recent-app (50M total)
                    DailyActivityPoint(
                        id: DailyActivityPoint.dateKey(for: day2, calendar: calendar),
                        date: day2,
                        provider: .claude,
                        sessions: 5,
                        tokens: 50_000_000,
                        requests: 80,
                        inputTokens: 2_000_000,
                        outputTokens: 500_000,
                        cacheReadTokens: 45_000_000,
                        cacheWriteTokens: 2_500_000,
                        modelTokens: ["Claude Sonnet 4.5": 50_000_000],
                        projectSessions: ["/Users/dev/recent-app": 5]
                    ),
                    // 30D-only day: Opus on mid-month-repo (300M total)
                    DailyActivityPoint(
                        id: DailyActivityPoint.dateKey(for: day15, calendar: calendar),
                        date: day15,
                        provider: .claude,
                        sessions: 12,
                        tokens: 300_000_000,
                        requests: 220,
                        inputTokens: 10_000_000,
                        outputTokens: 2_000_000,
                        cacheReadTokens: 270_000_000,
                        cacheWriteTokens: 18_000_000,
                        modelTokens: ["Claude Opus 5.5": 300_000_000],
                        projectSessions: ["/Users/dev/mid-month-repo": 12]
                    ),
                    // 180D-only day: old-legacy-repo (2B total)
                    DailyActivityPoint(
                        id: DailyActivityPoint.dateKey(for: day90, calendar: calendar),
                        date: day90,
                        provider: .claude,
                        sessions: 40,
                        tokens: 2_000_000_000,
                        requests: 900,
                        inputTokens: 50_000_000,
                        outputTokens: 10_000_000,
                        cacheReadTokens: 1_840_000_000,
                        cacheWriteTokens: 100_000_000,
                        modelTokens: ["Claude Opus 5.5": 2_000_000_000],
                        projectSessions: ["/Users/dev/old-legacy-repo": 40]
                    )
                ],
                topProjects: [
                    ProjectActivityStat(name: "old-legacy-repo", path: "/Users/dev/old-legacy-repo", provider: .claude, sessions: 40, tokens: 60_000_000, lastActiveAt: day90),
                    ProjectActivityStat(name: "mid-month-repo", path: "/Users/dev/mid-month-repo", provider: .claude, sessions: 12, tokens: 12_000_000, lastActiveAt: day15),
                    ProjectActivityStat(name: "recent-app", path: "/Users/dev/recent-app", provider: .claude, sessions: 5, tokens: 2_500_000, lastActiveAt: day2)
                ],
                cacheWriteTokensLast7Days: 2_500_000,
                totalInputTokensAllTime: 2_000_000_000,
                totalOutputTokensAllTime: 500_000_000,
                totalCacheReadTokensAllTime: 70_000_000_000,
                totalCacheWriteTokensAllTime: 6_000_000_000,
                totalSessionsAllTime: 900
            ),
            fetchedAt: now
        )

        let stats7 = UsageAnalyticsAggregator.aggregate(
            snapshots: [claude],
            timeRange: .sevenDays,
            providerFilter: .claude,
            now: now,
            calendar: calendar
        )
        let stats30 = UsageAnalyticsAggregator.aggregate(
            snapshots: [claude],
            timeRange: .thirtyDays,
            providerFilter: .claude,
            now: now,
            calendar: calendar
        )
        let stats180 = UsageAnalyticsAggregator.aggregate(
            snapshots: [claude],
            timeRange: .oneEightyDays,
            providerFilter: .claude,
            now: now,
            calendar: calendar
        )

        // 1. Strictly monotonic token totals: 7D (50M) < 30D (350M) < 180D (78.5B)
        #expect(stats7.totalTokens == 50_000_000)
        #expect(stats30.totalTokens == 350_000_000)
        #expect(stats180.totalTokens == 78_500_000_000)
        #expect(stats7.totalTokens < stats30.totalTokens)
        #expect(stats30.totalTokens < stats180.totalTokens)

        // 2. Strictly monotonic API costs — lifetime $47k+ NEVER leaks into 7D or 30D!
        #expect(stats7.estimatedAPICostUSD < 100.0)
        #expect(stats7.estimatedAPICostUSD < stats30.estimatedAPICostUSD)
        #expect(stats30.estimatedAPICostUSD < stats180.estimatedAPICostUSD)
        #expect(stats180.estimatedAPICostUSD > 10_000.0)

        // 3. Strictly windowed models: 7D only shows Sonnet summing to 50M (never 78B!)
        #expect(stats7.mostUsedModels.map(\.name) == ["Claude Sonnet 4.5"])
        #expect(stats7.mostUsedModels.compactMap(\.totalTokens).reduce(0, +) == 50_000_000)
        #expect(stats30.mostUsedModels.compactMap(\.totalTokens).reduce(0, +) == 350_000_000)
        #expect(stats180.mostUsedModels.compactMap(\.totalTokens).reduce(0, +) == 78_500_000_000)

        // 4. Strictly windowed projects: 7D only shows recent-app, 30D shows mid-month-repo & recent-app, 180D includes old-legacy-repo
        #expect(stats7.mostEditedProjects.map(\.name) == ["recent-app"])
        #expect(stats30.mostEditedProjects.map(\.name) == ["mid-month-repo", "recent-app"])
        #expect(stats180.mostEditedProjects.map(\.name) == ["old-legacy-repo", "mid-month-repo", "recent-app"])
    }

    @Test("Current streak continues from yesterday when today has no activity yet")
    func currentStreakCountsFromYesterday() {
        let calendar = Self.utcCalendar
        let now = Self.makeUTCDate(year: 2026, month: 12, day: 8)
        let day0 = calendar.startOfDay(for: now)
        let day1 = calendar.date(byAdding: .day, value: -1, to: day0)!
        let day2 = calendar.date(byAdding: .day, value: -2, to: day0)!

        let snap = ProviderUsageSnapshot(
            provider: .claude,
            status: .healthy,
            source: .localLogs,
            localStats: LocalUsageStats(
                dailyActivity: [
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day1, calendar: calendar), date: day1, provider: .claude, sessions: 2, tokens: 50_000),
                    DailyActivityPoint(id: DailyActivityPoint.dateKey(for: day2, calendar: calendar), date: day2, provider: .claude, sessions: 1, tokens: 30_000)
                ]
            ),
            fetchedAt: now
        )

        let stats = UsageAnalyticsAggregator.aggregate(
            snapshots: [snap],
            timeRange: .sevenDays,
            providerFilter: .all,
            now: now,
            calendar: calendar
        )
        #expect(stats.currentStreakDays == 2)
        #expect(stats.longestStreakDays == 2)
    }
}

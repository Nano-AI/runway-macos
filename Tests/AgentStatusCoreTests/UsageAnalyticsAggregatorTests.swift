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

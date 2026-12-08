import Foundation

public enum UsageFormatters {
    public static func displayPercent(
        usedPercent: Double,
        mode: PercentageDisplayMode
    ) -> Double {
        let clampedUsed = max(0.0, min(100.0, usedPercent))
        switch mode {
        case .used:
            return clampedUsed
        case .remaining:
            return max(0.0, min(100.0, 100.0 - clampedUsed))
        }
    }

    public static func formatPercent(
        usedPercent: Double,
        mode: PercentageDisplayMode,
        includeSuffix: Bool = false
    ) -> String {
        let value = Int(displayPercent(usedPercent: usedPercent, mode: mode).rounded())
        guard includeSuffix else {
            return "\(value)%"
        }
        switch mode {
        case .used:
            return "\(value)% used"
        case .remaining:
            return "\(value)% left"
        }
    }

    public static func formatResetCountdown(
        to resetsAt: Date?,
        now: Date = Date()
    ) -> String? {
        guard let resetsAt else { return nil }
        let delta = resetsAt.timeIntervalSince(now)
        if delta <= 60 {
            return "Resetting soon"
        }

        let totalMinutes = Int(delta / 60)
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            if hours > 0 {
                return "Resets in \(days)d \(hours)h"
            }
            return "Resets in \(days)d"
        }

        if hours > 0 {
            if minutes > 0 {
                return "Resets in \(hours)h \(minutes)m"
            }
            return "Resets in \(hours)h"
        }

        return "Resets in \(minutes)m"
    }

    public static func formatRelativeUpdated(
        from date: Date?,
        now: Date = Date()
    ) -> String {
        guard let date else { return "Never" }
        let delta = max(0, now.timeIntervalSince(date))
        if delta < 10 {
            return "Just now"
        }
        if delta < 60 {
            return "\(Int(delta))s ago"
        }
        if delta < 3_600 {
            return "\(Int(delta / 60))m ago"
        }
        if delta < 86_400 {
            return "\(Int(delta / 3_600))h ago"
        }
        return "\(Int(delta / 86_400))d ago"
    }

    public static func formatTokenCount(_ count: Int, lowercaseUnit: Bool = false) -> String {
        let safe = max(0, count)
        if safe < 1_000 {
            return "\(safe)"
        }
        if safe < 1_000_000 {
            return formatScaled(Double(safe) / 1_000.0, suffix: lowercaseUnit ? "k" : "K")
        }
        if safe < 1_000_000_000 {
            return formatScaled(Double(safe) / 1_000_000.0, suffix: lowercaseUnit ? "m" : "M")
        }
        return formatScaled(Double(safe) / 1_000_000_000.0, suffix: lowercaseUnit ? "b" : "B")
    }

    public static func formatSessionDuration(_ seconds: TimeInterval) -> String {
        guard seconds >= 60 else {
            return "<1m"
        }
        let totalMinutes = Int(seconds / 60)
        let days = totalMinutes / 1_440
        let hours = (totalMinutes % 1_440) / 60
        let minutes = totalMinutes % 60

        var parts: [String] = []
        if days > 0 { parts.append("\(days)d") }
        if hours > 0 { parts.append("\(hours)h") }
        if minutes > 0 { parts.append("\(minutes)m") }
        return parts.isEmpty ? "<1m" : parts.joined(separator: " ")
    }

    public static func formatPeakHourRange(_ hour: Int) -> String {
        let normalized = ((hour % 24) + 24) % 24
        let next = (normalized + 1) % 24
        return String(format: "%02d:00-%02d:00", normalized, next)
    }

    public static func formatRunwayForecast(_ forecast: WeeklyRunwayForecast) -> String {
        if forecast.pace == .exhausted {
            return "Limit reached"
        }
        guard let burn = forecast.avgBurnPercentPerDay,
              let daysLeft = forecast.daysOfRunwayLeft else {
            return "Fresh cycle · on track"
        }

        let rate: String
        if burn < 10.0 {
            let rounded = (burn * 10.0).rounded() / 10.0
            if rounded.truncatingRemainder(dividingBy: 1.0) == 0 {
                rate = "\(Int(rounded))%/day"
            } else {
                rate = String(format: "%.1f%%/day", rounded)
            }
        } else {
            rate = "\(Int(burn.rounded()))%/day"
        }

        if forecast.pace == .burningHot {
            return "\(rate) · ~\(formatRunwayDays(daysLeft)) runway"
        }
        return "\(rate) · lasts past reset"
    }

    private static func formatRunwayDays(_ days: Double) -> String {
        let safe = max(0.0, days)
        if safe < 1.0 {
            let hours = max(1, Int((safe * 24.0).rounded()))
            return "\(hours)h"
        }
        if safe >= 10.0 {
            return "\(Int(safe.rounded()))d"
        }
        let rounded = (safe * 10.0).rounded() / 10.0
        if rounded.truncatingRemainder(dividingBy: 1.0) == 0 {
            return "\(Int(rounded))d"
        }
        return String(format: "%.1fd", rounded)
    }

    public static func formatUSD(_ amount: Double) -> String {
        let safe = amount.isFinite ? max(0.0, amount) : 0.0
        if safe < 100.0 {
            return String(format: "$%.2f", safe)
        }
        let whole = Int(safe.rounded())
        return "$\(formatWithCommas(whole))"
    }

    private static func formatWithCommas(_ value: Int) -> String {
        let digits = String(value)
        guard digits.count > 3 else { return digits }
        var result = ""
        result.reserveCapacity(digits.count + (digits.count - 1) / 3)
        let count = digits.count
        for (index, ch) in digits.enumerated() {
            if index > 0 && (count - index) % 3 == 0 {
                result.append(",")
            }
            result.append(ch)
        }
        return result
    }

    public static func statsClipboardTextSummary(_ stats: AggregatedUsageStats) -> String {
        var lines: [String] = []
        let scope = stats.providerFilter == .all ? "All Providers" : stats.providerFilter.displayName
        lines.append("Runway Stats — \(scope) (\(stats.timeRange.compactLabel))")
        lines.append(stats.timeRange.footerDescription)
        lines.append("")

        if let favorite = stats.favoriteModel {
            lines.append("Favorite model: \(favorite.name)")
        }
        lines.append("Total tokens: \(formatTokenCount(stats.totalTokens, lowercaseUnit: true)) (in \(formatTokenCount(stats.inputTokens, lowercaseUnit: true)) · out \(formatTokenCount(stats.outputTokens, lowercaseUnit: true)) · cache read \(formatTokenCount(stats.cacheReadTokens, lowercaseUnit: true)) · cache write \(formatTokenCount(stats.cacheWriteTokens, lowercaseUnit: true)))")
        if stats.estimatedAPICostUSD > 0 {
            lines.append("Est. API value: \(formatUSD(stats.estimatedAPICostUSD))")
        }
        lines.append("Sessions: \(stats.totalSessions)")
        lines.append("Active days: \(stats.activeDays)/\(stats.totalWindowDays)")
        lines.append("Streaks: \(stats.currentStreakDays)d current · \(stats.longestStreakDays)d longest")
        if let longest = stats.longestSessionSeconds {
            lines.append("Longest session: \(formatSessionDuration(longest))")
        }
        if let peakHour = stats.peakHour {
            lines.append("Peak hour: \(formatPeakHourRange(peakHour))")
        }
        if !stats.mostUsedModels.isEmpty {
            let topModels = stats.mostUsedModels.prefix(3).map { model -> String in
                if let tokens = model.totalTokens {
                    return "\(model.name) (\(formatTokenCount(tokens, lowercaseUnit: true)))"
                }
                return model.name
            }.joined(separator: ", ")
            lines.append("Top models: \(topModels)")
        }
        if !stats.mostEditedProjects.isEmpty {
            let topProjects = stats.mostEditedProjects.prefix(3).map { project in
                "\(project.name) (\(formatTokenCount(project.tokens, lowercaseUnit: true)))"
            }.joined(separator: ", ")
            lines.append("Top projects: \(topProjects)")
        }
        if !stats.funFact.isEmpty {
            lines.append("")
            lines.append(stats.funFact)
        }
        return lines.joined(separator: "\n")
    }

    public static func compactMenuBarText(
        snapshots: [ProviderUsageSnapshot],
        mode: PercentageDisplayMode
    ) -> String {
        snapshots.map { snapshot in
            let glyph = snapshot.provider.compactGlyph
            if let used = snapshot.headlineUsedPercent {
                let value = Int(displayPercent(usedPercent: used, mode: mode).rounded())
                return "\(glyph) \(value)"
            }
            return "\(glyph) –"
        }
        .joined(separator: " · ")
    }

    public static func accessibilityMenuBarSummary(
        snapshots: [ProviderUsageSnapshot],
        mode: PercentageDisplayMode
    ) -> String {
        guard !snapshots.isEmpty else {
            return "Runway: no providers enabled"
        }
        let parts = snapshots.map { snapshot -> String in
            let name = snapshot.provider.displayName
            if let used = snapshot.headlineUsedPercent {
                let formatted = formatPercent(usedPercent: used, mode: mode, includeSuffix: true)
                return "\(name) \(formatted)"
            }
            switch snapshot.status {
            case .unauthenticated:
                return "\(name) not signed in"
            case .loading:
                return "\(name) loading"
            default:
                return "\(name) unavailable"
            }
        }
        return "Runway: " + parts.joined(separator: ", ")
    }

    public static func providerClipboardSummary(
        _ snapshot: ProviderUsageSnapshot,
        mode: PercentageDisplayMode,
        now: Date = Date()
    ) -> String {
        var lines: [String] = []
        var header = snapshot.provider.displayName
        if let plan = snapshot.planName, !plan.isEmpty {
            header += " (\(plan))"
        }
        header += " [\(snapshot.source.displayLabel)]"
        lines.append(header)

        if let primary = snapshot.primaryWindow {
            var line = "  \(primary.label): \(formatPercent(usedPercent: primary.usedPercent, mode: mode, includeSuffix: true))"
            if let reset = formatResetCountdown(to: primary.resetsAt, now: now) {
                line += " · \(reset)"
            }
            lines.append(line)
        }

        if let secondary = snapshot.secondaryWindow {
            var line = "  \(secondary.label): \(formatPercent(usedPercent: secondary.usedPercent, mode: mode, includeSuffix: true))"
            if let reset = formatResetCountdown(to: secondary.resetsAt, now: now) {
                line += " · \(reset)"
            }
            lines.append(line)
        }

        if !snapshot.hasQuotaData {
            switch snapshot.status {
            case .unauthenticated(let hint):
                lines.append("  Status: Not signed in (\(hint))")
            case .unavailable(let reason):
                lines.append("  Status: Unavailable (\(reason))")
            case .stale(let reason):
                lines.append("  Status: Stale (\(reason))")
            case .loading:
                lines.append("  Status: Loading")
            default:
                if let stats = snapshot.localStats {
                    lines.append("  Local: \(formatTokenCount(stats.totalTokensToday)) tokens today (\(stats.sessionsToday) sessions)")
                } else {
                    lines.append("  Status: No quota data")
                }
            }
        } else if let stats = snapshot.localStats, stats.totalTokensToday > 0 || stats.sessionsToday > 0 {
            lines.append("  Local today: \(formatTokenCount(stats.totalTokensToday)) tokens · \(stats.sessionsToday) sessions")
        }

        if case .stale(let reason) = snapshot.status, snapshot.hasQuotaData {
            lines.append("  Note: Stale (\(reason))")
        }

        return lines.joined(separator: "\n")
    }

    public static func allProvidersClipboardSummary(
        _ snapshots: [ProviderUsageSnapshot],
        mode: PercentageDisplayMode,
        now: Date = Date()
    ) -> String {
        let updated = snapshots.map(\.fetchedAt).max()
        let header = "Runway Usage Summary (\(formatRelativeUpdated(from: updated, now: now)))"
        let body = snapshots
            .map { providerClipboardSummary($0, mode: mode, now: now) }
            .joined(separator: "\n\n")
        return body.isEmpty ? header : "\(header)\n\n\(body)"
    }

    private static func formatScaled(_ value: Double, suffix: String) -> String {
        if value >= 100.0 {
            return "\(Int(value.rounded()))\(suffix)"
        }
        let rounded = (value * 10.0).rounded() / 10.0
        if rounded.truncatingRemainder(dividingBy: 1.0) == 0 {
            return "\(Int(rounded))\(suffix)"
        }
        return String(format: "%.1f%@", rounded, suffix)
    }
}

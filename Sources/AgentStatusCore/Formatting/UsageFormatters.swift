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

    public static func formatTokenCount(_ count: Int) -> String {
        let safe = max(0, count)
        if safe < 1_000 {
            return "\(safe)"
        }
        if safe < 1_000_000 {
            return formatScaled(Double(safe) / 1_000.0, suffix: "K")
        }
        if safe < 1_000_000_000 {
            return formatScaled(Double(safe) / 1_000_000.0, suffix: "M")
        }
        return formatScaled(Double(safe) / 1_000_000_000.0, suffix: "B")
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

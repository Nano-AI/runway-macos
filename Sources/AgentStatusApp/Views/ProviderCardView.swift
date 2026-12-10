import AgentStatusCore
import SwiftUI

struct ProviderCardView: View {
    let snapshot: ProviderUsageSnapshot
    let percentageMode: PercentageDisplayMode
    let activeAgentCount: Int
    let isExpanded: Bool
    let isRefreshing: Bool
    let now: Date
    let onToggleExpand: () -> Void
    let onRefresh: () -> Void
    let onCopySummary: () -> Void
    let onOpenDashboard: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isExportingImage) private var isExportingImage

    @State private var isHovered = false
    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            headerButton

            if snapshot.status.isLoading && !snapshot.hasUsableContent {
                coldLoadingBody
            } else if snapshot.hasQuotaData {
                quotaMetersBody
            } else if let stats = snapshot.localStats {
                localOnlyBody(stats: stats)
            } else {
                emptyOrErrorBody
            }

            if isExpanded {
                // Opacity only: the popover resizes itself, and a vertical move on top of that
                // slides content against the moving frame (reads as chop).
                expandedDetailsSection
                    .transition(.opacity)
            }
        }
        .padding(DesignTokens.cardPadding)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
                .fill(DesignTokens.cardFill(
                    colorScheme: colorScheme,
                    reduceTransparency: reduceTransparency,
                    isHovered: isHovered
                ))
        }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(
                    DesignTokens.cardBorderColor(
                        colorScheme: colorScheme,
                        contrast: contrast,
                        isHovered: isHovered
                    ),
                    lineWidth: DesignTokens.cardBorderWidth(contrast: contrast)
                )
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            Button(isExpanded ? "Collapse Details" : "Expand Details") {
                onToggleExpand()
            }
            Divider()
            Button("Refresh \(snapshot.provider.displayName)") {
                onRefresh()
            }
            Button("Copy Card") {
                triggerCopy()
            }
            Button("Open Usage Page") {
                onOpenDashboard()
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
        }
    }

    // MARK: - Header Row

    private var headerButton: some View {
        Button(action: onToggleExpand) {
            HStack(spacing: 8) {
                ProviderIconBadge(provider: snapshot.provider, size: 24)

                HStack(spacing: 5) {
                    Text(snapshot.provider.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let plan = snapshot.planName, !plan.isEmpty {
                        PlanPill(title: plan)
                    } else if snapshot.source == .localLogs {
                        PlanPill(title: "Local")
                    }

                    if activeAgentCount > 0 {
                        ActiveCountPill(count: activeAgentCount)
                    }
                }

                Spacer(minLength: 6)

                headlineStatusView

                if !isExportingImage {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(
                        DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion),
                        value: isExpanded
                    )
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(CardHeaderButtonStyle())
        .accessibilityLabel(headerAccessibilityLabel)
        .accessibilityHint(isExpanded ? "Collapse usage details" : "Expand usage details")
    }

    @ViewBuilder
    private var headlineStatusView: some View {
        if let used = snapshot.headlineUsedPercent {
            let formatted = UsageFormatters.formatPercent(
                usedPercent: used,
                mode: percentageMode,
                includeSuffix: true
            )
            let isLimitReached = snapshot.isAnyLimitReached
            Text(formatted)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(DesignTokens.headlinePercentColor(
                    usedPercent: used,
                    isLimitReached: isLimitReached,
                    colorScheme: colorScheme
                ))
                .contentTransition(.numericText())
                .animation(
                    DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion),
                    value: formatted
                )
        } else if snapshot.status.isLoading {
            Text("Checking…")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        } else if snapshot.status.isUnauthenticated {
            Text("Sign in")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
        } else if let stats = snapshot.localStats {
            Text("\(UsageFormatters.formatTokenCount(stats.totalTokensToday)) today")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
        } else {
            Text("Unavailable")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private var headerAccessibilityLabel: String {
        let name = snapshot.provider.displayName
        var parts: [String] = [name]
        if let used = snapshot.headlineUsedPercent {
            parts.append(UsageFormatters.formatPercent(usedPercent: used, mode: percentageMode, includeSuffix: true))
        } else {
            switch snapshot.status {
            case .loading: parts.append("checking usage")
            case .unauthenticated: parts.append("not signed in")
            case .unavailable: parts.append("unavailable")
            case .stale: parts.append("stale data")
            default: break
            }
        }
        if activeAgentCount > 0 {
            parts.append("\(activeAgentCount) active")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Collapsed Body Variants

    private var coldLoadingBody: some View {
        VStack(alignment: .leading, spacing: 7) {
            SkeletonBar(widthRatio: 1.0, height: 5)
            HStack {
                SkeletonBar(widthRatio: 0.34, height: 4)
                Spacer()
                SkeletonBar(widthRatio: 0.28, height: 4)
            }
            SkeletonBar(widthRatio: 0.85, height: 4)
        }
        .padding(.top, 2)
    }

    private var quotaMetersBody: some View {
        // The window driving the headline (most constrained, or the only one) gets the main bar,
        // so a red "92% used" never sits next to an empty 5-hour bar.
        let swapWindows = (snapshot.secondaryWindow?.usedPercent ?? -1) > (snapshot.primaryWindow?.usedPercent ?? -1)
        let mainWindow = swapWindows ? snapshot.secondaryWindow : snapshot.primaryWindow
        let otherWindow = swapWindows ? snapshot.primaryWindow : snapshot.secondaryWindow
        return VStack(alignment: .leading, spacing: 10) {
            if let primary = mainWindow {
                let primaryForecast = primary.weeklyRunwayForecast(now: now)
                VStack(alignment: .leading, spacing: 3.5) {
                    UsageProgressBar(
                        usedPercent: primary.usedPercent,
                        displayMode: percentageMode,
                        isLimitReached: primary.isLimitReached,
                        height: 5.5,
                        dimmed: snapshot.status.isStale,
                        paceMarkerFraction: paceMarker(primary, primaryForecast)
                    )
                    .help(paceTooltip(for: primaryForecast))

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(primary.label)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if let reset = UsageFormatters.formatResetCountdown(to: primary.resetsAt, now: now) {
                            Text(reset)
                                .font(.system(size: 11, weight: .regular).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if let primaryForecast {
                        runwayForecastRow(primaryForecast)
                    }
                }
            }

            if let secondary = otherWindow {
                let secondaryForecast = secondary.weeklyRunwayForecast(now: now)
                VStack(alignment: .leading, spacing: 3) {
                    UsageProgressBar(
                        usedPercent: secondary.usedPercent,
                        displayMode: percentageMode,
                        isLimitReached: secondary.isLimitReached,
                        height: 4,
                        dimmed: snapshot.status.isStale,
                        paceMarkerFraction: paceMarker(secondary, secondaryForecast)
                    )
                    .help(paceTooltip(for: secondaryForecast))

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(secondary.label) · \(UsageFormatters.formatPercent(usedPercent: secondary.usedPercent, mode: percentageMode))")
                            .font(.system(size: 11, weight: .regular).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if let reset = UsageFormatters.formatResetCountdown(to: secondary.resetsAt, now: now) {
                            Text(reset)
                                .font(.system(size: 11, weight: .regular).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if let secondaryForecast {
                        runwayForecastRow(secondaryForecast)
                    }
                }
            }

            if let stats = snapshot.localStats, hasDailyOrWeeklyLocalActivity(stats) {
                dailyVsWeeklyRow(stats: stats)
            }

            if case .stale(let reason) = snapshot.status {
                staleInlineBanner(reason: reason)
            }
        }
    }

    /// Pace tick only when usage is ahead of elapsed time (burning too fast); otherwise it's noise.
    private func paceMarker(_ window: UsageWindow, _ forecast: WeeklyRunwayForecast?) -> Double? {
        guard let forecast, window.usedPercent / 100.0 > forecast.elapsedFraction else { return nil }
        return forecast.elapsedFraction
    }

    private func runwayForecastRow(_ forecast: WeeklyRunwayForecast) -> some View {
        let text = UsageFormatters.formatRunwayForecast(forecast)
        let color = runwayPaceColor(forecast.pace)

        return HStack(spacing: 4) {
            if forecast.pace == .burningHot || forecast.pace == .exhausted {
                Image(systemName: "flame.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(color)
            }
            Text(text)
                .font(.system(size: 10, weight: (forecast.pace == .burningHot || forecast.pace == .exhausted) ? .medium : .regular).monospacedDigit())
                .foregroundStyle(color)
                .lineLimit(1)
            Spacer(minLength: 4)
        }
        .help(paceTooltip(for: forecast))
    }

    private func runwayPaceColor(_ pace: RunwayPace) -> Color {
        switch pace {
        case .exhausted:
            return colorScheme == .dark
                ? Color(red: 1.0, green: 0.43, blue: 0.41)
                : Color(red: 0.76, green: 0.14, blue: 0.14)
        case .burningHot:
            return colorScheme == .dark
                ? Color(red: 0.98, green: 0.70, blue: 0.25)
                : Color(red: 0.72, green: 0.41, blue: 0.03)
        case .onPace:
            return .secondary
        case .underPace:
            return .secondary.opacity(0.85)
        }
    }

    private func paceTooltip(for forecast: WeeklyRunwayForecast?) -> String {
        guard let forecast else { return "" }
        let elapsedPct = Int((forecast.elapsedFraction * 100.0).rounded())
        return "Vertical tick marks \(elapsedPct)% elapsed in this cycle. Usage past the tick is burning faster than linear weekly pace."
    }

    private func hasDailyOrWeeklyLocalActivity(_ stats: LocalUsageStats) -> Bool {
        stats.totalTokensToday > 0
            || stats.totalTokensLast7Days > 0
            || stats.sessionsToday > 0
            || stats.sessionsLast7Days > 0
    }

    private func dailyVsWeeklyRow(stats: LocalUsageStats) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if stats.totalTokensToday > 0 || stats.totalTokensLast7Days > 0 {
                let todayTok = UsageFormatters.formatTokenCount(stats.totalTokensToday)
                let weekTok = UsageFormatters.formatTokenCount(stats.totalTokensLast7Days)
                Text("Today \(todayTok) · 7d \(weekTok) tokens")
                    .font(.system(size: 10, weight: .regular).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if stats.sessionsToday > 0 || stats.sessionsLast7Days > 0 {
                    Text("Sessions \(stats.sessionsToday) · \(stats.sessionsLast7Days)")
                        .font(.system(size: 10, weight: .regular).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Text("Today \(stats.sessionsToday) · 7d \(stats.sessionsLast7Days) sessions")
                    .font(.system(size: 10, weight: .regular).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
        }
        .padding(.top, 1)
    }

    private func staleInlineBanner(reason: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "clock.badge.exclamationmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
            Text("Stale · \(UsageFormatters.formatRelativeUpdated(from: snapshot.fetchedAt, now: now))")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("Retry", action: onRefresh)
                .buttonStyle(SubtleActionButtonStyle())
        }
        .padding(.top, 2)
        .help(reason)
    }

    private func localOnlyBody(stats: LocalUsageStats) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            localMetricsGrid(stats: stats)

            HStack(spacing: 6) {
                markdownCaption(localNoteText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
        }
    }

    private var localNoteText: String {
        switch snapshot.status {
        case .unauthenticated(let hint):
            return "\(hint) for live quota"
        case .stale(let reason):
            return reason
        case .unavailable(let reason):
            return reason
        default:
            return snapshot.statusMessage ?? "Showing local session logs"
        }
    }

    private var emptyOrErrorBody: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: snapshot.status.isUnauthenticated ? "person.crop.circle.badge.exclamationmark" : "wifi.slash")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(snapshot.status.isUnauthenticated ? .orange : .secondary)

                markdownCaption(emptyHeadlineText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 6) {
                Button("Check Again", action: onRefresh)
                    .buttonStyle(SubtleActionButtonStyle())

                Button(action: onOpenDashboard) {
                    HStack(spacing: 3) {
                        Text("Usage Page")
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(SubtleActionButtonStyle())

                Spacer()
            }
        }
        .padding(.top, 1)
    }

    private var emptyHeadlineText: String {
        switch snapshot.status {
        case .unauthenticated(let hint):
            return hint
        case .unavailable(let reason):
            return reason
        case .stale(let reason):
            return reason
        default:
            return snapshot.statusMessage ?? snapshot.provider.signInHint
        }
    }

    // MARK: - Expanded Disclosure Section

    private var expandedDetailsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Rectangle()
                .fill(DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast))
                .frame(height: 0.5)

            if !sortedModelBreakdowns.isEmpty {
                modelBreakdownsSection
            }

            if let credits = snapshot.extraCredits, credits.isEnabled {
                extraCreditsRow(credits)
            }

            if let stats = snapshot.localStats, snapshot.hasQuotaData {
                VStack(alignment: .leading, spacing: 4) {
                    sectionMicroLabel("LOCAL ACTIVITY")
                    localMetricsGrid(stats: stats)
                }
            }

            if let account = snapshot.accountIdentifier, !account.isEmpty {
                HStack(spacing: 4) {
                    Text("Account")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(account)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            footerActionRow
        }
        .padding(.top, 1)
    }

    private var sortedModelBreakdowns: [ModelBreakdown] {
        snapshot.modelBreakdowns.sorted { lhs, rhs in
            let lp = lhs.usedPercent ?? -1
            let rp = rhs.usedPercent ?? -1
            if lp != rp { return lp > rp }
            let lt = lhs.totalTokens ?? -1
            let rt = rhs.totalTokens ?? -1
            if lt != rt { return lt > rt }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private var modelBreakdownsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Quota groups (Claude/Antigravity) vs local per-model token totals (Codex, 180-day scan).
            sectionMicroLabel(snapshot.modelBreakdowns.contains { $0.usedPercent != nil }
                ? "QUOTA BY MODEL"
                : "TOKENS BY MODEL · 180 DAYS")

            VStack(alignment: .leading, spacing: 5) {
                ForEach(sortedModelBreakdowns) { model in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(model.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if let used = model.usedPercent {
                                Text(UsageFormatters.formatPercent(
                                    usedPercent: used,
                                    mode: percentageMode
                                ))
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                            } else if let total = model.totalTokens {
                                Text("\(UsageFormatters.formatTokenCount(total)) tok")
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if let used = model.usedPercent {
                            UsageProgressBar(
                                usedPercent: used,
                                displayMode: percentageMode,
                                height: 3.5,
                                dimmed: snapshot.status.isStale
                            )
                        }
                    }
                }
            }
        }
    }

    private func extraCreditsRow(_ credits: ExtraCreditsInfo) -> some View {
        HStack(spacing: 6) {
            Text("Extra Credits")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Text(formatCredits(credits))
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.innerCornerRadius, style: .continuous)
                .fill(DesignTokens.insetTileFill(colorScheme: colorScheme))
        }
    }

    private func formatCredits(_ credits: ExtraCreditsInfo) -> String {
        if credits.isUnlimited {
            return "Unlimited"
        }
        let unit = credits.unitLabel ?? "USD"
        let prefix = unit == "USD" ? "$" : ""
        let suffix = unit == "USD" ? "" : " \(unit)"
        if let used = credits.usedAmount, let limit = credits.limitAmount {
            return String(format: "%@%.2f / %@%.2f%@", prefix, used, prefix, limit, suffix)
        }
        if let balance = credits.balanceAmount {
            return String(format: "%@%.2f%@ left", prefix, balance, suffix)
        }
        if let utilization = credits.utilizationPercent {
            return UsageFormatters.formatPercent(usedPercent: utilization, mode: percentageMode)
        }
        return "Enabled"
    }

    private func localMetricsGrid(stats: LocalUsageStats) -> some View {
        HStack(spacing: 6) {
            metricTile(
                label: "Today",
                value: stats.totalTokensToday > 0
                    ? UsageFormatters.formatTokenCount(stats.totalTokensToday)
                    : "\(stats.sessionsToday) sess"
            )
            metricTile(
                label: "7 Days",
                value: stats.totalTokensLast7Days > 0
                    ? UsageFormatters.formatTokenCount(stats.totalTokensLast7Days)
                    : "\(stats.sessionsLast7Days) sess"
            )
            metricTile(
                label: "Active",
                value: UsageFormatters.formatRelativeUpdated(from: stats.lastActivityAt, now: now)
            )
        }
    }

    private func metricTile(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.innerCornerRadius, style: .continuous)
                .fill(DesignTokens.insetTileFill(colorScheme: colorScheme))
        }
    }

    private var footerActionRow: some View {
        HStack(spacing: 6) {
            DataSourceBadge(source: snapshot.source, isStale: snapshot.status.isStale)

            Spacer(minLength: 4)

            Button(action: triggerCopy) {
                HStack(spacing: 3.5) {
                    Image(systemName: didCopy ? "checkmark" : "photo.on.rectangle")
                        .font(.system(size: 10, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                    Text(didCopy ? "Copied" : "Copy Card")
                }
            }
            .buttonStyle(SubtleActionButtonStyle())
            .accessibilityLabel("Copy \(snapshot.provider.displayName) usage card as an image")

            Button(action: onOpenDashboard) {
                HStack(spacing: 3) {
                    Text("Open")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .buttonStyle(SubtleActionButtonStyle())
            .accessibilityLabel("Open \(snapshot.provider.displayName) usage page")
        }
    }

    private func sectionMicroLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(.secondary)
    }

    private func markdownCaption(_ text: String) -> Text {
        if let attributed = try? AttributedString(markdown: text) {
            return Text(attributed)
        }
        return Text(text)
    }

    private func triggerCopy() {
        onCopySummary()
        copyResetTask?.cancel()
        withAnimation(DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion)) {
            didCopy = true
        }
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion)) {
                didCopy = false
            }
        }
    }
}

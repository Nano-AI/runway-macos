import AgentStatusCore
import SwiftUI

struct StatsView: View {
    @Bindable var store: UsageStore
    let now: Date

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let stats = store.aggregatedStats
        VStack(alignment: .leading, spacing: DesignTokens.cardSpacing) {
            filterRow

            if stats.totalTokens == 0 && stats.totalSessions == 0 {
                emptyStatsCard(stats: stats)
            } else {
                contributionHeatmapCard(stats: stats)
                summaryMetricsStrip(stats: stats)

                if !stats.mostUsedModels.isEmpty {
                    mostUsedModelsCard(stats: stats)
                }

                if !stats.mostEditedProjects.isEmpty {
                    mostEditedProjectsCard(stats: stats)
                }
            }
        }
        .padding(DesignTokens.outerPadding)
    }

    // MARK: - Filter Bar

    private var filterRow: some View {
        HStack(spacing: 6) {
            pillGroup {
                ForEach(StatsTimeRange.allCases) { range in
                    filterPill(
                        title: range.displayName,
                        isSelected: store.statsTimeRange == range
                    ) {
                        withAnimation(DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion)) {
                            store.statsTimeRange = range
                        }
                    }
                }
            }

            Spacer(minLength: 4)

            pillGroup {
                ForEach(StatsProviderFilter.allCases) { filter in
                    filterPill(
                        title: filter.displayName,
                        isSelected: store.statsProviderFilter == filter
                    ) {
                        withAnimation(DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion)) {
                            store.statsProviderFilter = filter
                        }
                    }
                }
            }
        }
    }

    private func pillGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 2) {
            content()
        }
        .padding(2)
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast),
                    lineWidth: 0.5
                )
        }
    }

    private func filterPill(
        title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color.white)
                            .shadow(
                                color: Color.black.opacity(colorScheme == .light ? 0.08 : 0.0),
                                radius: 1,
                                y: 0.5
                            )
                    }
                }
                .contentShape(.rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Contribution Heatmap Card

    private func contributionHeatmapCard(stats: AggregatedUsageStats) -> some View {
        statsCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .center) {
                    sectionMicroLabel("ACTIVITY")
                    Spacer()
                    heatmapLegend
                }

                heatmapGrid(for: stats)

                Rectangle()
                    .fill(DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast))
                    .frame(height: 0.5)

                HStack(spacing: 0) {
                    inlineStat(label: "Active days", value: "\(stats.activeDays)d")
                    Spacer()
                    inlineStat(label: "Streak", value: "\(stats.currentStreakDays)d")
                    Spacer()
                    inlineStat(label: "Best", value: "\(stats.longestStreakDays)d")
                }
            }
        }
    }

    private var heatmapLegend: some View {
        HStack(spacing: 3) {
            Text("Less")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(DesignTokens.heatmapColor(level: level, colorScheme: colorScheme))
                    .frame(width: 8, height: 8)
            }
            Text("More")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private func heatmapGrid(for stats: AggregatedUsageStats) -> some View {
        let cells = stats.contributionGrid
        switch stats.timeRange {
        case .sevenDays:
            HStack(spacing: 6) {
                ForEach(cells) { cell in
                    VStack(spacing: 4) {
                        Text(Self.shortWeekdayFormatter.string(from: cell.date))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.tertiary)

                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(DesignTokens.heatmapColor(level: cell.intensityLevel, colorScheme: colorScheme))
                            .frame(height: 28)
                            .overlay {
                                if cell.totalTokens > 0 || cell.totalSessions > 0 {
                                    Text(
                                        cell.totalTokens > 0
                                            ? UsageFormatters.formatTokenCount(cell.totalTokens)
                                            : "\(cell.totalSessions)"
                                    )
                                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(cell.intensityLevel >= 3 ? Color.white : .primary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .padding(.horizontal, 2)
                                }
                            }
                    }
                    .frame(maxWidth: .infinity)
                    .help(cellTooltip(cell))
                }
            }

        case .thirtyDays:
            let columns = Array(repeating: GridItem(.flexible(), spacing: 5), count: 10)
            LazyVGrid(columns: columns, spacing: 5) {
                ForEach(cells) { cell in
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .fill(DesignTokens.heatmapColor(level: cell.intensityLevel, colorScheme: colorScheme))
                        .aspectRatio(1.0, contentMode: .fit)
                        .help(cellTooltip(cell))
                }
            }

        case .allTime:
            // Classic 12-week x 7-day GitHub / Claude Code square contribution grid
            let weekCount = max(1, (cells.count + 6) / 7)
            let cellSize: CGFloat = 15
            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .trailing, spacing: 4) {
                    ForEach(0..<7, id: \.self) { row in
                        Text(weekdayLabel(forRow: row))
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .frame(width: 11, height: cellSize, alignment: .trailing)
                    }
                }

                HStack(spacing: 4) {
                    ForEach(0..<weekCount, id: \.self) { week in
                        VStack(spacing: 4) {
                            ForEach(0..<7, id: \.self) { day in
                                let index = week * 7 + day
                                if index < cells.count {
                                    let cell = cells[index]
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .fill(DesignTokens.heatmapColor(level: cell.intensityLevel, colorScheme: colorScheme))
                                        .frame(width: cellSize, height: cellSize)
                                        .help(cellTooltip(cell))
                                } else {
                                    Color.clear
                                        .frame(width: cellSize, height: cellSize)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private func weekdayLabel(forRow row: Int) -> String {
        switch row {
        case 1: "M"
        case 3: "W"
        case 5: "F"
        default: ""
        }
    }

    private func cellTooltip(_ cell: ContributionCell) -> String {
        if cell.totalTokens == 0 && cell.totalSessions == 0 {
            return "\(cell.id): No recorded activity"
        }
        var parts: [String] = [cell.id]
        if cell.totalTokens > 0 {
            parts.append("\(UsageFormatters.formatTokenCount(cell.totalTokens)) tokens")
        }
        if cell.totalSessions > 0 {
            parts.append("\(cell.totalSessions) sessions")
        }
        if let dominant = cell.dominantProvider {
            parts.append("top: \(dominant.displayName)")
        }
        return parts.joined(separator: " · ")
    }

    private func inlineStat(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
        }
    }

    // MARK: - Summary Metrics Strip & Token Mix

    private func summaryMetricsStrip(stats: AggregatedUsageStats) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                summaryTile(
                    label: "Total Tokens",
                    value: stats.totalTokens > 0
                        ? UsageFormatters.formatTokenCount(stats.totalTokens)
                        : "–"
                )

                summaryTile(
                    label: "Sessions",
                    value: "\(stats.totalSessions)"
                )

                mostUsedToolTile(stats: stats)
            }

            let mixTotal = stats.inputTokens + stats.outputTokens + stats.cachedTokens
            if mixTotal > 0 {
                tokenMixStrip(
                    input: stats.inputTokens,
                    output: stats.outputTokens,
                    cached: stats.cachedTokens,
                    total: mixTotal
                )
            }
        }
    }

    private func summaryTile(label: String, value: String) -> some View {
        statsCard(padding: 9) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                Text(value)
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .contentTransition(.numericText())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func mostUsedToolTile(stats: AggregatedUsageStats) -> some View {
        statsCard(padding: 9) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Top Tool")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                if let top = stats.providerShares.first(where: { $0.tokens > 0 || $0.sessions > 0 }) {
                    HStack(spacing: 4) {
                        ProviderIconBadge(provider: top.provider, size: 15)
                        Text("\(Int(top.sharePercent.rounded()))%")
                            .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .contentTransition(.numericText())
                    }
                } else {
                    Text("–")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func tokenMixStrip(input: Int, output: Int, cached: Int, total: Int) -> some View {
        statsCard(padding: 9) {
            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { proxy in
                    let width = max(1, proxy.size.width)
                    let inW = width * CGFloat(input) / CGFloat(total)
                    let outW = width * CGFloat(output) / CGFloat(total)
                    let cacheW = max(0, width - inW - outW)

                    HStack(spacing: 1.5) {
                        if inW > 0 {
                            Capsule(style: .continuous)
                                .fill(DesignTokens.neutralMeterFill(colorScheme: colorScheme))
                                .frame(width: max(3, inW))
                        }
                        if outW > 0 {
                            Capsule(style: .continuous)
                                .fill(DesignTokens.neutralMeterFill(colorScheme: colorScheme).opacity(0.55))
                                .frame(width: max(3, outW))
                        }
                        if cacheW > 0 {
                            Capsule(style: .continuous)
                                .fill(DesignTokens.activeGreen(colorScheme: colorScheme).opacity(0.80))
                                .frame(width: max(3, cacheW))
                        }
                    }
                }
                .frame(height: 4)

                HStack(spacing: 8) {
                    tokenMixLabel(title: "In", value: UsageFormatters.formatTokenCount(input), opacity: 1.0, isCache: false)
                    tokenMixLabel(title: "Out", value: UsageFormatters.formatTokenCount(output), opacity: 0.55, isCache: false)
                    Spacer()
                    tokenMixLabel(title: "Cached", value: UsageFormatters.formatTokenCount(cached), opacity: 0.85, isCache: true)
                }
            }
        }
    }

    private func tokenMixLabel(title: String, value: String, opacity: Double, isCache: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(
                    isCache
                        ? DesignTokens.activeGreen(colorScheme: colorScheme).opacity(opacity)
                        : DesignTokens.neutralMeterFill(colorScheme: colorScheme).opacity(opacity)
                )
                .frame(width: 5, height: 5)
            Text("\(title) \(value)")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Most Used Models Card

    private func mostUsedModelsCard(stats: AggregatedUsageStats) -> some View {
        let topModels = Array(stats.mostUsedModels.prefix(4))
        let totalModelTokens = topModels.compactMap(\.totalTokens).reduce(0, +)
        let maxModelTokens = topModels.compactMap(\.totalTokens).max() ?? 0

        return statsCard {
            VStack(alignment: .leading, spacing: 7) {
                sectionMicroLabel("MOST USED MODELS")

                VStack(alignment: .leading, spacing: 7) {
                    ForEach(topModels) { model in
                        let tokens = model.totalTokens ?? 0
                        let barFraction: CGFloat = {
                            if maxModelTokens > 0 && tokens > 0 {
                                return CGFloat(tokens) / CGFloat(maxModelTokens)
                            }
                            if let pct = model.usedPercent {
                                return CGFloat(pct / 100.0)
                            }
                            return 0
                        }()
                        let shareText: String = {
                            if totalModelTokens > 0 && tokens > 0 {
                                let share = Int((Double(tokens) / Double(totalModelTokens) * 100.0).rounded())
                                return "\(UsageFormatters.formatTokenCount(tokens)) · \(share)%"
                            }
                            if let reqs = model.requestCount, reqs > 0 {
                                return "\(reqs) req"
                            }
                            if let pct = model.usedPercent {
                                return "\(Int(pct.rounded()))%"
                            }
                            return "–"
                        }()

                        VStack(alignment: .leading, spacing: 3.5) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(model.name)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(shareText)
                                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            GeometryReader { proxy in
                                let width = max(0, proxy.size.width)
                                ZStack(alignment: .leading) {
                                    Capsule(style: .continuous)
                                        .fill(DesignTokens.meterTrackFill(colorScheme: colorScheme, contrast: contrast))
                                    if barFraction > 0.005 {
                                        Capsule(style: .continuous)
                                            .fill(DesignTokens.neutralMeterFill(colorScheme: colorScheme))
                                            .frame(width: min(width, max(4, width * barFraction)))
                                    }
                                }
                            }
                            .frame(height: 3.5)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Most Edited Projects Card

    private func mostEditedProjectsCard(stats: AggregatedUsageStats) -> some View {
        let topProjects = Array(stats.mostEditedProjects.prefix(4))

        return statsCard {
            VStack(alignment: .leading, spacing: 7) {
                sectionMicroLabel("MOST EDITED PROJECTS")

                VStack(spacing: 6) {
                    ForEach(topProjects) { project in
                        HStack(spacing: 7) {
                            Image(systemName: "folder")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 14)

                            Text(project.name)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 4)

                            ProviderIconBadge(provider: project.provider, size: 14)

                            Text("\(project.sessions)s")
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(minWidth: 24, alignment: .trailing)

                            if project.tokens > 0 {
                                Text(UsageFormatters.formatTokenCount(project.tokens))
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 38, alignment: .trailing)
                            }
                        }
                        .help(project.path.isEmpty ? project.name : project.path)
                    }
                }
            }
        }
    }

    // MARK: - Empty State

    private func emptyStatsCard(stats: AggregatedUsageStats) -> some View {
        statsCard(padding: 20) {
            VStack(spacing: 8) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.tertiary)

                Text("No local activity yet")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("Run Claude Code, Codex, or Antigravity sessions and Runway will aggregate your heatmap, models, and projects here.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Helpers

    private func statsCard<Content: View>(
        padding: CGFloat = DesignTokens.cardPadding,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
                    .fill(DesignTokens.cardFill(
                        colorScheme: colorScheme,
                        reduceTransparency: reduceTransparency
                    ))
            }
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
                    .strokeBorder(
                        DesignTokens.cardBorderColor(colorScheme: colorScheme, contrast: contrast),
                        lineWidth: DesignTokens.cardBorderWidth(contrast: contrast)
                    )
            }
    }

    private func sectionMicroLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 9.5, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(.tertiary)
    }

    private static let shortWeekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "E"
        return formatter
    }()
}

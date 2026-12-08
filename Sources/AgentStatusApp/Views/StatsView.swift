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
                emptyStatsCard
            } else {
                contributionHeatmapCard(stats: stats)
                keyStatsGrid(stats: stats)
                toolShareStrip(stats: stats)

                if !stats.mostUsedModels.isEmpty || !stats.mostEditedProjects.isEmpty {
                    bottomTwoColumnSection(stats: stats)
                }
            }
        }
        .padding(DesignTokens.outerPadding)
    }

    // MARK: - Top Filter Bar (Last 7d | Last 30d | All  +  All | AGY | Codex | Claude)

    private var filterRow: some View {
        HStack(spacing: 6) {
            pillGroup {
                ForEach(StatsTimeRange.allCases) { range in
                    filterPill(
                        title: timeRangeLabel(range),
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

    private func timeRangeLabel(_ range: StatsTimeRange) -> String {
        switch range {
        case .sevenDays: "Last 7d"
        case .thirtyDays: "Last 30d"
        case .allTime: "All"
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

    // MARK: - Activity Contribution Graph (Claude Code `/stats` Style)

    private func contributionHeatmapCard(stats: AggregatedUsageStats) -> some View {
        statsCard(padding: 10) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center) {
                    sectionMicroLabel("ACTIVITY")
                    Spacer()
                    heatmapLegend
                }

                heatmapGrid(for: stats)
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
            VStack(alignment: .leading, spacing: 5) {
                if let first = cells.first?.date, let last = cells.last?.date {
                    HStack {
                        Text(Self.shortDateFormatter.string(from: first))
                        Spacer()
                        Text(Self.shortDateFormatter.string(from: last))
                    }
                    .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
                }

                let columns = Array(repeating: GridItem(.flexible(), spacing: 5), count: 10)
                LazyVGrid(columns: columns, spacing: 5) {
                    ForEach(cells) { cell in
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(DesignTokens.heatmapColor(level: cell.intensityLevel, colorScheme: colorScheme))
                            .aspectRatio(1.45, contentMode: .fit)
                            .help(cellTooltip(cell))
                    }
                }
            }

        case .allTime:
            calendarContributionGrid(cells: cells)
        }
    }

    /// Classic Claude Code `/stats` calendar grid: month headers across top, Mon/Wed/Fri
    /// weekday labels on left, and crisp square emerald cells organized by week column.
    private func calendarContributionGrid(cells: [ContributionCell]) -> some View {
        let weeks = buildWeekColumns(from: cells)
        let monthHeaders = monthHeadersForWeeks(weeks)
        let cellSize: CGFloat = 13.5
        let cellGap: CGFloat = 3.5

        return VStack(alignment: .leading, spacing: 4) {
            // Month headers row aligned with week columns
            HStack(spacing: 6) {
                Color.clear
                    .frame(width: 24, height: 11)

                HStack(spacing: cellGap) {
                    ForEach(0..<weeks.count, id: \.self) { weekIndex in
                        Text(monthHeaders[weekIndex] ?? "")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(width: cellSize, alignment: .leading)
                    }
                }
            }

            // Weekday labels + 7-row square grid
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .trailing, spacing: cellGap) {
                    ForEach(0..<7, id: \.self) { row in
                        Text(weekdayLabel(forRow: row))
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .frame(width: 24, height: cellSize, alignment: .trailing)
                    }
                }

                HStack(spacing: cellGap) {
                    ForEach(0..<weeks.count, id: \.self) { weekIndex in
                        let column = weeks[weekIndex]
                        VStack(spacing: cellGap) {
                            ForEach(0..<7, id: \.self) { dayRow in
                                if let cell = column[dayRow] {
                                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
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
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func buildWeekColumns(from cells: [ContributionCell]) -> [[ContributionCell?]] {
        guard let firstDate = cells.first?.date else { return [] }
        let calendar = Calendar.current
        // 0 = Sunday .. 6 = Saturday
        let leadingPad = max(0, calendar.component(.weekday, from: firstDate) - 1)

        var padded: [ContributionCell?] = Array(repeating: nil, count: leadingPad)
        padded.append(contentsOf: cells.map { Optional($0) })
        while padded.count % 7 != 0 {
            padded.append(nil)
        }

        var columns: [[ContributionCell?]] = []
        var idx = 0
        while idx < padded.count {
            columns.append(Array(padded[idx..<min(idx + 7, padded.count)]))
            idx += 7
        }
        return columns
    }

    private func monthHeadersForWeeks(_ weeks: [[ContributionCell?]]) -> [Int: String] {
        let calendar = Calendar.current
        var headers: [Int: String] = [:]
        var lastMonth: Int?
        var lastLabeledWeek = -3

        for (weekIdx, column) in weeks.enumerated() {
            guard let firstCell = column.compactMap({ $0 }).first else { continue }
            let month = calendar.component(.month, from: firstCell.date)
            if month != lastMonth {
                if weekIdx - lastLabeledWeek >= 2 {
                    headers[weekIdx] = Self.shortMonthFormatter.string(from: firstCell.date)
                    lastLabeledWeek = weekIdx
                }
                lastMonth = month
            }
        }
        return headers
    }

    private func weekdayLabel(forRow row: Int) -> String {
        switch row {
        case 1: "Mon"
        case 3: "Wed"
        case 5: "Fri"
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

    // MARK: - Claude Code `/stats` Key Stats 3×2 Grid

    private func keyStatsGrid(stats: AggregatedUsageStats) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

        return LazyVGrid(columns: columns, spacing: 6) {
            statTile(
                label: "Favorite model",
                value: shortModelName(stats.favoriteModel?.name) ?? "–",
                subtitle: stats.favoriteModel?.totalTokens.map { "\(UsageFormatters.formatTokenCount($0)) tok" } ?? "No model data"
            )

            statTile(
                label: "Total tokens",
                value: stats.totalTokens > 0
                    ? UsageFormatters.formatTokenCount(stats.totalTokens)
                    : "–",
                subtitle: tokenMixCaption(stats: stats)
            )

            statTile(
                label: "Sessions",
                value: "\(stats.totalSessions)",
                subtitle: stats.averageTokensPerActiveDay > 0
                    ? "\(UsageFormatters.formatTokenCount(stats.averageTokensPerActiveDay)) / day"
                    : "0 / active day"
            )

            statTile(
                label: "Active days",
                value: "\(stats.activeDays) / \(stats.totalWindowDays)",
                subtitle: activeDaysPercentCaption(stats: stats)
            )

            statTile(
                label: "Streak",
                value: "\(stats.currentStreakDays)d",
                subtitle: "Best \(stats.longestStreakDays)d"
            )

            statTile(
                label: "Peak day",
                value: stats.peakDay.map { Self.shortDateFormatter.string(from: $0.date) } ?? "–",
                subtitle: peakDayCaption(stats.peakDay)
            )
        }
    }

    private func statTile(label: String, value: String, subtitle: String) -> some View {
        statsCard(padding: 8.5) {
            VStack(alignment: .leading, spacing: 2.5) {
                Text(label)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                Text(value)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .contentTransition(.numericText())

                Text(subtitle)
                    .font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func shortModelName(_ name: String?) -> String? {
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
            .replacingOccurrences(of: "Claude ", with: "")
            .replacingOccurrences(of: "Gemini ", with: "Gemini ")
    }

    private func tokenMixCaption(stats: AggregatedUsageStats) -> String {
        if stats.inputTokens + stats.outputTokens + stats.cachedTokens == 0 {
            return "All tools"
        }
        return "In \(UsageFormatters.formatTokenCount(stats.inputTokens)) · Out \(UsageFormatters.formatTokenCount(stats.outputTokens))"
    }

    private func activeDaysPercentCaption(stats: AggregatedUsageStats) -> String {
        guard stats.totalWindowDays > 0 else { return "0% of window" }
        let pct = Int((Double(min(stats.activeDays, stats.totalWindowDays)) / Double(stats.totalWindowDays) * 100.0).rounded())
        return "\(pct)% of window"
    }

    private func peakDayCaption(_ peak: ContributionCell?) -> String {
        guard let peak else { return "No activity" }
        if peak.totalTokens > 0 {
            return "\(UsageFormatters.formatTokenCount(peak.totalTokens)) tok"
        }
        return "\(peak.totalSessions) sessions"
    }

    // MARK: - Tool Usage Share Strip (Most Used → Least Used)

    private func toolShareStrip(stats: AggregatedUsageStats) -> some View {
        let activeShares = stats.providerShares.filter { $0.tokens > 0 || $0.sessions > 0 }
        let orderedShares = activeShares.isEmpty ? stats.providerShares : activeShares

        return statsCard(padding: 9) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    sectionMicroLabel("TOOL SHARE")
                    Spacer()
                    if stats.cachedTokens > 0 {
                        Text("Cached \(UsageFormatters.formatTokenCount(stats.cachedTokens))")
                            .font(.system(size: 9.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }

                GeometryReader { proxy in
                    let totalWidth = max(1, proxy.size.width)
                    let totalShare = max(1.0, orderedShares.map(\.sharePercent).reduce(0, +))
                    let segmentCount = orderedShares.filter { $0.sharePercent > 0 }.count
                    let gapTotal = CGFloat(max(0, segmentCount - 1)) * 2.0
                    let usableWidth = max(1, totalWidth - gapTotal)

                    HStack(spacing: 2) {
                        ForEach(Array(orderedShares.enumerated()), id: \.element.id) { index, share in
                            if share.sharePercent > 0 {
                                let w = usableWidth * CGFloat(share.sharePercent / totalShare)
                                Capsule(style: .continuous)
                                    .fill(shareSegmentColor(rank: index))
                                    .frame(width: max(4, w))
                            }
                        }
                    }
                }
                .frame(height: 5)

                HStack(spacing: 10) {
                    ForEach(Array(orderedShares.enumerated()), id: \.element.id) { index, share in
                        HStack(spacing: 4) {
                            ProviderIconBadge(provider: share.provider, size: 14)
                            Text(share.provider.displayName)
                                .font(.system(size: 10.5, weight: index == 0 ? .semibold : .medium))
                                .foregroundStyle(index == 0 ? .primary : .secondary)
                                .lineLimit(1)
                            Text("\(Int(share.sharePercent.rounded()))%")
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .opacity(share.tokens > 0 || share.sessions > 0 ? 1.0 : 0.45)

                        if index < orderedShares.count - 1 {
                            Spacer(minLength: 2)
                        }
                    }
                }
            }
        }
    }

    private func shareSegmentColor(rank: Int) -> Color {
        let base = DesignTokens.neutralMeterFill(colorScheme: colorScheme)
        switch rank {
        case 0: return base
        case 1: return base.opacity(0.55)
        default: return base.opacity(0.28)
        }
    }

    // MARK: - Side-by-Side 2-Column Bottom Section (Models | Projects)

    private func bottomTwoColumnSection(stats: AggregatedUsageStats) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.cardSpacing) {
            mostUsedModelsCard(stats: stats)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            mostEditedProjectsCard(stats: stats)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func mostUsedModelsCard(stats: AggregatedUsageStats) -> some View {
        let topModels = Array(stats.mostUsedModels.prefix(4))
        let maxModelTokens = topModels.compactMap(\.totalTokens).max() ?? 0

        return statsCard(padding: 9.5) {
            VStack(alignment: .leading, spacing: 6) {
                sectionMicroLabel("MOST USED MODELS")

                if topModels.isEmpty {
                    Text("No model history")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 8)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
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
                            let rightLabel: String = {
                                if tokens > 0 {
                                    return UsageFormatters.formatTokenCount(tokens)
                                }
                                if let reqs = model.requestCount, reqs > 0 {
                                    return "\(reqs)r"
                                }
                                if let pct = model.usedPercent {
                                    return "\(Int(pct.rounded()))%"
                                }
                                return "–"
                            }()

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text(shortModelName(model.name) ?? model.name)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    Text(rightLabel)
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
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
                                .frame(height: 3)
                            }
                        }
                    }
                }
            }
        }
    }

    private func mostEditedProjectsCard(stats: AggregatedUsageStats) -> some View {
        let topProjects = Array(stats.mostEditedProjects.prefix(4))

        return statsCard(padding: 9.5) {
            VStack(alignment: .leading, spacing: 6) {
                sectionMicroLabel("MOST EDITED PROJECTS")

                if topProjects.isEmpty {
                    Text("No project history")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 8)
                } else {
                    VStack(spacing: 8.5) {
                        ForEach(topProjects) { project in
                            HStack(spacing: 5) {
                                ProviderIconBadge(provider: project.provider, size: 13)

                                Text(project.name)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer(minLength: 2)

                                Text(
                                    project.tokens > 0
                                        ? UsageFormatters.formatTokenCount(project.tokens)
                                        : "\(project.sessions)s"
                                )
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                            .help(projectTooltip(project))
                        }
                    }
                }
            }
        }
    }

    private func projectTooltip(_ project: ProjectActivityStat) -> String {
        let pathPart = project.path.isEmpty ? project.name : project.path
        var details = ["\(project.sessions) sessions"]
        if project.tokens > 0 {
            details.append("\(UsageFormatters.formatTokenCount(project.tokens)) tokens")
        }
        return "\(pathPart) (\(details.joined(separator: " · ")))"
    }

    // MARK: - Empty State

    private var emptyStatsCard: some View {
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
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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

    private static let shortMonthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM"
        return formatter
    }()

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return formatter
    }()
}

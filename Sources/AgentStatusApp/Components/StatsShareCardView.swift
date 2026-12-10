import AgentStatusCore
import AppKit
import SwiftUI

/// Reusable Claude Code `/stats`-style visual hero cards + dot-matrix heatmap + monospace metrics panel.
/// Used both interactively inside `StatsView` (adaptive Light/Dark) and in the standalone
/// `StatsShareCardView` PNG exporter (`580pt` dark obsidian share card).
struct ClaudeStatsPanelContent: View {
    let stats: AggregatedUsageStats
    let activeProviders: [ProviderID]
    let isShareCard: Bool
    let trailingLegendAccessory: AnyView?

    @Environment(\.colorScheme) private var colorScheme

    init(
        stats: AggregatedUsageStats,
        activeProviders: [ProviderID],
        isShareCard: Bool = false,
        trailingLegendAccessory: AnyView? = nil
    ) {
        self.stats = stats
        self.activeProviders = activeProviders
        self.isShareCard = isShareCard
        self.trailingLegendAccessory = trailingLegendAccessory
    }

    private var coral: Color {
        DesignTokens.claudeCoralAccent(colorScheme: colorScheme)
    }

    private var primaryInk: Color {
        isShareCard ? Color(white: 0.92) : .primary
    }

    private var mutedInk: Color {
        isShareCard ? Color(white: 0.50) : .secondary
    }

    private var metricFontSize: CGFloat {
        isShareCard ? 12.0 : 10.5
    }

    private var labelColumnWidthLeft: CGFloat {
        isShareCard ? 130 : 106
    }

    private var labelColumnWidthRight: CGFloat {
        isShareCard ? 114 : 92
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isShareCard ? 13 : 9) {
            heroVisualCardsRow

            heatmapSection

            legendRow

            metricsBlock

            // In-app the hero card already shows In/Out/Cache; the full split is kept for the export.
            if isShareCard {
                tokenBreakdownLine
            }

            if !stats.funFact.isEmpty {
                Text(stats.funFact)
                    .font(.system(size: isShareCard ? 12.0 : 10.5, weight: .regular, design: isShareCard ? .monospaced : .default))
                    .foregroundStyle(isShareCard ? coral : mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, isShareCard ? 2 : 0)
            }

            cardFooter
        }
    }

    // MARK: - Rich Atmospheric Visual Hero Cards (Tokens Burned + Coding Streak)

    private var heroVisualCardsRow: some View {
        HStack(spacing: isShareCard ? 10 : 8) {
            TokensBurnedHeroCard(
                stats: stats,
                isShareCard: isShareCard
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            CodingStreakHeroCard(
                stats: stats,
                isShareCard: isShareCard
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Dot-Matrix Activity Heatmap

    @ViewBuilder
    private var heatmapSection: some View {
        let cells = stats.contributionGrid
        switch stats.timeRange {
        case .sevenDays:
            sevenDayDotMatrix(cells: cells)
        case .thirtyDays:
            thirtyDayDotMatrix(cells: cells)
        case .oneEightyDays, .allTime:
            calendarDotMatrix(cells: cells)
        }
    }

    private func calendarDotMatrix(cells: [ContributionCell]) -> some View {
        let weeks = buildWeekColumns(from: cells)
        let monthHeaders = monthHeadersForWeeks(weeks)
        let weekCount = max(1, weeks.count)
        let isYear = stats.timeRange == .allTime

        let weekdayWidth: CGFloat = isShareCard ? 32 : 24
        let availableGridWidth: CGFloat = isShareCard ? 496 : 344
        let colGap: CGFloat = isYear ? (isShareCard ? 1.5 : 0.75) : (isShareCard ? 2.5 : 1.5)
        let rawCellWidth = (availableGridWidth - CGFloat(max(0, weekCount - 1)) * colGap) / CGFloat(weekCount)
        let cellWidth = max(isYear ? 4.5 : 8.0, min(isShareCard ? 16.0 : 12.0, rawCellWidth))
        let cellHeight: CGFloat = isShareCard ? 14.5 : 11.0
        let rowGap: CGFloat = isShareCard ? 1.5 : 1.0
        let dotDiameter: CGFloat = isShareCard ? 2.2 : 1.8

        return VStack(alignment: .leading, spacing: isShareCard ? 4.5 : 3) {
            HStack(spacing: 6) {
                Color.clear
                    .frame(width: weekdayWidth, height: isShareCard ? 13 : 11)

                HStack(spacing: colGap) {
                    ForEach(0..<weeks.count, id: \.self) { weekIndex in
                        Text(monthHeaders[weekIndex] ?? "")
                            .font(.system(size: isShareCard ? 10.5 : 9, weight: .regular, design: isShareCard ? .monospaced : .default))
                            .foregroundStyle(isShareCard ? Color(white: 0.84) : .secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(width: cellWidth, alignment: .leading)
                    }
                }
            }

            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: rowGap) {
                    ForEach(0..<7, id: \.self) { row in
                        Text(weekdayLabel(forRow: row))
                            .font(.system(size: isShareCard ? 10.5 : 8.5, weight: .regular, design: isShareCard ? .monospaced : .default))
                            .foregroundStyle(isShareCard ? Color(white: 0.84) : .secondary)
                            .frame(width: weekdayWidth, height: cellHeight, alignment: .leading)
                    }
                }

                HStack(spacing: colGap) {
                    ForEach(0..<weeks.count, id: \.self) { weekIndex in
                        let column = weeks[weekIndex]
                        VStack(spacing: rowGap) {
                            ForEach(0..<7, id: \.self) { dayRow in
                                if let cell = column[dayRow] {
                                    dotMatrixCell(
                                        cell: cell,
                                        width: cellWidth,
                                        height: cellHeight,
                                        dotSize: dotDiameter
                                    )
                                } else {
                                    Color.clear
                                        .frame(width: cellWidth, height: cellHeight)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func thirtyDayDotMatrix(cells: [ContributionCell]) -> some View {
        let cellHeight: CGFloat = isShareCard ? 20 : 15
        return VStack(alignment: .leading, spacing: 4) {
            if let first = cells.first?.date, let last = cells.last?.date {
                HStack {
                    Text(Self.shortDateFormatter.string(from: first))
                    Spacer()
                    Text(Self.shortDateFormatter.string(from: last))
                }
                .font(.system(size: isShareCard ? 10.5 : 9, design: isShareCard ? .monospaced : .default))
                .foregroundStyle(mutedInk)
            }

            let columns = Array(repeating: GridItem(.flexible(), spacing: 3), count: 10)
            LazyVGrid(columns: columns, spacing: 3) {
                ForEach(cells) { cell in
                    ZStack {
                        if cell.intensityLevel > 0 {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(DesignTokens.claudeHeatmapColor(level: cell.intensityLevel, colorScheme: colorScheme))
                        } else {
                            Circle()
                                .fill(DesignTokens.emptyDotColor(colorScheme: colorScheme))
                                .frame(width: 2.5, height: 2.5)
                        }
                    }
                    .frame(height: cellHeight)
                    .help(cellTooltip(cell))
                }
            }
        }
    }

    private func sevenDayDotMatrix(cells: [ContributionCell]) -> some View {
        HStack(spacing: 6) {
            ForEach(cells) { cell in
                VStack(spacing: 4) {
                    Text(Self.shortWeekdayFormatter.string(from: cell.date))
                        .font(.system(size: isShareCard ? 10.5 : 9, design: isShareCard ? .monospaced : .default))
                        .foregroundStyle(mutedInk)

                    ZStack {
                        if cell.intensityLevel > 0 {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(DesignTokens.claudeHeatmapColor(level: cell.intensityLevel, colorScheme: colorScheme))
                                .overlay {
                                    Text(
                                        cell.totalTokens > 0
                                            ? UsageFormatters.formatTokenCount(cell.totalTokens)
                                            : "\(cell.totalSessions)"
                                    )
                                    .font(.system(size: isShareCard ? 10 : 8.5, weight: .semibold, design: isShareCard ? .monospaced : .default))
                                    .foregroundStyle(cell.intensityLevel >= 3 ? Color.white : primaryInk)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                    .padding(.horizontal, 2)
                                }
                        } else {
                            Circle()
                                .fill(DesignTokens.emptyDotColor(colorScheme: colorScheme))
                                .frame(width: 3, height: 3)
                        }
                    }
                    .frame(height: isShareCard ? 28 : 22)
                }
                .frame(maxWidth: .infinity)
                .help(cellTooltip(cell))
            }
        }
    }

    private func dotMatrixCell(
        cell: ContributionCell,
        width: CGFloat,
        height: CGFloat,
        dotSize: CGFloat
    ) -> some View {
        ZStack {
            if cell.intensityLevel > 0 {
                Rectangle()
                    .fill(DesignTokens.claudeHeatmapColor(level: cell.intensityLevel, colorScheme: colorScheme))
            } else {
                Circle()
                    .fill(DesignTokens.emptyDotColor(colorScheme: colorScheme))
                    .frame(width: dotSize, height: dotSize)
            }
        }
        .frame(width: width, height: height)
        .help(cellTooltip(cell))
    }

    // MARK: - Legend Row (Less [1][2][3][4] More)

    private var legendRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: isShareCard ? 6 : 4.5) {
                Text("Less")
                    .font(.system(size: isShareCard ? 11 : 9.5, design: isShareCard ? .monospaced : .default))
                    .foregroundStyle(isShareCard ? Color(white: 0.82) : .secondary)

                HStack(spacing: isShareCard ? 5 : 3.5) {
                    ForEach(1...4, id: \.self) { level in
                        Rectangle()
                            .fill(DesignTokens.claudeHeatmapColor(level: level, colorScheme: colorScheme))
                            .frame(width: isShareCard ? 8 : 6.5, height: isShareCard ? 13 : 10.5)
                    }
                }

                Text("More")
                    .font(.system(size: isShareCard ? 11 : 9.5, design: isShareCard ? .monospaced : .default))
                    .foregroundStyle(isShareCard ? Color(white: 0.82) : .secondary)
            }
            .padding(.leading, (stats.timeRange == .oneEightyDays || stats.timeRange == .allTime) ? (isShareCard ? 38 : 30) : 0)

            Spacer(minLength: 4)

            if let trailingLegendAccessory {
                trailingLegendAccessory
            }
        }
    }

    // MARK: - Streamlined 2-Column Monospace Metric Block (Zero Duplication with Hero Cards)

    private var metricsBlock: some View {
        VStack(alignment: .leading, spacing: isShareCard ? 4 : 2.5) {
            HStack(alignment: .firstTextBaseline, spacing: isShareCard ? 20 : 12) {
                metricRow(
                    label: "Favorite model:",
                    value: shortModelName(stats.favoriteModel?.name) ?? "–",
                    labelWidth: labelColumnWidthLeft
                )
                metricRow(
                    label: "Sessions:",
                    value: "\(stats.totalSessions)",
                    labelWidth: labelColumnWidthRight
                )
            }

            HStack(alignment: .firstTextBaseline, spacing: isShareCard ? 20 : 12) {
                metricRow(
                    label: "Longest session:",
                    value: stats.longestSessionSeconds.map(UsageFormatters.formatSessionDuration) ?? "–",
                    labelWidth: labelColumnWidthLeft
                )
                metricRow(
                    label: "Peak hour:",
                    value: stats.peakHour.map(UsageFormatters.formatPeakHourRange) ?? "–",
                    labelWidth: labelColumnWidthRight
                )
            }

            HStack(alignment: .firstTextBaseline, spacing: isShareCard ? 20 : 12) {
                metricRow(
                    label: "Avg / active:",
                    value: stats.averageTokensPerActiveDay > 0
                        ? UsageFormatters.formatTokenCount(stats.averageTokensPerActiveDay)
                        : "–",
                    labelWidth: labelColumnWidthLeft
                )
                metricRow(
                    label: "Peak day:",
                    value: stats.peakDay.map { Self.shortDateFormatter.string(from: $0.date) } ?? "–",
                    labelWidth: labelColumnWidthRight
                )
            }
        }
    }

    private func metricRow(label: String, value: String, labelWidth: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label)
                .font(.system(size: metricFontSize, weight: .regular, design: isShareCard ? .monospaced : .default))
                .foregroundStyle(primaryInk)
                .frame(width: labelWidth, alignment: .leading)
                .lineLimit(1)

            Text(value)
                .font(.system(size: metricFontSize, weight: .medium, design: isShareCard ? .monospaced : .default))
                .foregroundStyle(coral)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 4-Part Token Breakdown Line

    private var tokenBreakdownLine: some View {
        let inputStr = UsageFormatters.formatTokenCount(stats.inputTokens)
        let outputStr = UsageFormatters.formatTokenCount(stats.outputTokens)
        let cacheReadStr = UsageFormatters.formatTokenCount(stats.cacheReadTokens)
        let cacheWriteStr = UsageFormatters.formatTokenCount(stats.cacheWriteTokens)

        return Text("Input \(inputStr) · Output \(outputStr) · Cache read \(cacheReadStr) · Cache write \(cacheWriteStr)")
            .font(.system(size: isShareCard ? 11.0 : 9.5, weight: .regular, design: isShareCard ? .monospaced : .default))
            .foregroundStyle(mutedInk)
            .lineLimit(1)
            .minimumScaleFactor(0.82)
    }

    // MARK: - Card Footer

    private var cardFooter: some View {
        HStack(spacing: 8) {
            Text(stats.timeRange.footerDescription)
                .font(.system(size: isShareCard ? 11.0 : 9.5, weight: .regular, design: isShareCard ? .monospaced : .default))
                .foregroundStyle(mutedInk)
                .lineLimit(1)

            Spacer(minLength: 6)

            HStack(spacing: 4) {
                ForEach(displayedFooterProviders) { provider in
                    ProviderIconBadge(provider: provider, size: isShareCard ? 14 : 12)
                }
                Text("Runway · /stats")
                    .font(.system(size: isShareCard ? 11.0 : 9.5, weight: .regular, design: isShareCard ? .monospaced : .default))
                    .foregroundStyle(mutedInk)
                    .lineLimit(1)
            }
        }
    }

    private var displayedFooterProviders: [ProviderID] {
        if let single = stats.providerFilter.providerID {
            return [single]
        }
        let ranked = stats.providerShares
            .filter { $0.tokens > 0 || $0.sessions > 0 }
            .map(\.provider)
        return ranked.isEmpty ? activeProviders : ranked
    }

    // MARK: - Calendar Grid Helpers

    private func buildWeekColumns(from cells: [ContributionCell]) -> [[ContributionCell?]] {
        guard let firstDate = cells.first?.date else { return [] }
        let calendar = Calendar.current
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
        let minSpacing = stats.timeRange == .allTime ? 3 : 2
        var lastLabeledWeek = -minSpacing

        for (weekIdx, column) in weeks.enumerated() {
            guard let firstCell = column.compactMap({ $0 }).first else { continue }
            let month = calendar.component(.month, from: firstCell.date)
            if month != lastMonth {
                if weekIdx - lastLabeledWeek >= minSpacing {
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

    private func shortModelName(_ name: String?) -> String? {
        guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw.replacingOccurrences(of: "Claude ", with: "")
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

// MARK: - Hero Card 1: Total Tokens Burned (Live Sparkline Area Backdrop)

private struct TokensBurnedHeroCard: View {
    let stats: AggregatedUsageStats
    let isShareCard: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var isDark: Bool {
        isShareCard || colorScheme == .dark
    }

    private var coral: Color {
        DesignTokens.claudeCoralAccent(colorScheme: isDark ? .dark : .light)
    }

    private var sparklineValues: [Double] {
        let recent = Array(stats.contributionGrid.suffix(28))
        guard !recent.isEmpty else { return [] }
        let useTokens = recent.contains(where: { $0.totalTokens > 0 })
        let raw: [Double] = recent.map { cell in
            useTokens ? Double(cell.totalTokens) : Double(cell.totalSessions)
        }
        let peak = raw.max() ?? 0
        guard peak > 0 else { return Array(repeating: 0.08, count: raw.count) }
        return raw.map { max(0.06, $0 / peak) }
    }

    var body: some View {
        let totalCache = stats.cacheReadTokens + stats.cacheWriteTokens

        ZStack(alignment: .bottom) {
            // 1. Atmospheric radial glow base
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: isDark
                            ? [Color(red: 0.145, green: 0.132, blue: 0.132), Color(red: 0.112, green: 0.110, blue: 0.114)]
                            : [Color(red: 1.0, green: 0.972, blue: 0.960), Color(red: 0.985, green: 0.978, blue: 0.976)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            RadialGradient(
                colors: [
                    coral.opacity(isDark ? 0.24 : 0.14),
                    coral.opacity(0.0)
                ],
                center: .topTrailing,
                startRadius: 4,
                endRadius: isShareCard ? 165 : 118
            )

            // 2. Crisp foreground typography + dedicated non-overlapping sparkline wave band
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: isShareCard ? 4 : 3) {
                    HStack(alignment: .center, spacing: 4) {
                        Text("TOKENS BURNED")
                            .font(.system(size: isShareCard ? 9.5 : 8.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(isDark ? Color(white: 0.62) : .secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if stats.estimatedAPICostUSD > 0 {
                            Text("\(UsageFormatters.formatUSD(stats.estimatedAPICostUSD)) API")
                                .font(.system(size: isShareCard ? 9.5 : 8.5, weight: .semibold, design: isShareCard ? .monospaced : .default))
                                .foregroundStyle(coral)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background {
                                    Capsule(style: .continuous)
                                        .fill(coral.opacity(isDark ? 0.17 : 0.11))
                                }
                                .overlay {
                                    Capsule(style: .continuous)
                                        .strokeBorder(coral.opacity(isDark ? 0.34 : 0.24), lineWidth: 0.5)
                                }
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }

                    Text(stats.totalTokens > 0
                        ? UsageFormatters.formatTokenCount(stats.totalTokens)
                        : "0")
                        .font(.system(size: isShareCard ? 23 : 19, weight: .bold, design: isShareCard ? .monospaced : .default))
                        .foregroundStyle(isDark ? Color(white: 0.96) : .primary)
                        .contentTransition(.numericText())
                        .lineLimit(1)

                    Text("In \(UsageFormatters.formatTokenCount(stats.inputTokens)) · Out \(UsageFormatters.formatTokenCount(stats.outputTokens)) · Cache \(UsageFormatters.formatTokenCount(totalCache))")
                        .font(.system(size: isShareCard ? 9.5 : 8.5, weight: .regular, design: isShareCard ? .monospaced : .default))
                        .foregroundStyle(isDark ? Color(white: 0.66) : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.76)
                }
                .padding(.horizontal, isShareCard ? 12 : 9.5)
                .padding(.top, isShareCard ? 10 : 8)
                .padding(.bottom, isShareCard ? 6 : 4)

                SparklineAreaBackdrop(
                    values: sparklineValues,
                    tint: coral,
                    isDark: isDark
                )
                .frame(height: isShareCard ? 26 : 20)
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .clipShape(.rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            coral.opacity(contrast == .increased ? 0.65 : (isDark ? 0.36 : 0.26)),
                            isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
                        ],
                        startPoint: .topTrailing,
                        endPoint: .bottomLeading
                    ),
                    lineWidth: contrast == .increased ? 1.0 : 0.75
                )
        }
    }
}

private struct SparklineAreaBackdrop: View {
    let values: [Double]
    let tint: Color
    let isDark: Bool

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            if values.count >= 2, w > 4, h > 4 {
                let points: [CGPoint] = values.enumerated().map { idx, val in
                    let x = w * CGFloat(idx) / CGFloat(values.count - 1)
                    let y = h * (1.0 - CGFloat(val) * 0.80) - 2
                    return CGPoint(x: x, y: max(2, min(h - 1, y)))
                }

                let linePath = smoothPath(through: points)
                let areaPath = buildAreaPath(linePath: linePath, width: w, height: h)

                ZStack {
                    areaPath.fill(
                        LinearGradient(
                            colors: [
                                tint.opacity(isDark ? 0.34 : 0.22),
                                tint.opacity(isDark ? 0.05 : 0.02)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    linePath.stroke(
                        tint.opacity(isDark ? 0.72 : 0.55),
                        style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
    }

    private func buildAreaPath(linePath: Path, width: CGFloat, height: CGFloat) -> Path {
        var area = linePath
        area.addLine(to: CGPoint(x: width, y: height))
        area.addLine(to: CGPoint(x: 0, y: height))
        area.closeSubpath()
        return area
    }

    private func smoothPath(through points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        for index in 1..<points.count {
            let prev = points[index - 1]
            let curr = points[index]
            let mid = CGPoint(x: (prev.x + curr.x) / 2.0, y: (prev.y + curr.y) / 2.0)
            path.addQuadCurve(to: mid, control: prev)
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }
}

// MARK: - Hero Card 2: Coding Streak (Ember Glow + 14-Day Glowing Pulse Bars Backdrop)

private struct CodingStreakHeroCard: View {
    let stats: AggregatedUsageStats
    let isShareCard: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var isDark: Bool {
        isShareCard || colorScheme == .dark
    }

    private var amber: Color {
        isDark
            ? Color(red: 0.96, green: 0.65, blue: 0.24)
            : Color(red: 0.82, green: 0.45, blue: 0.08)
    }

    private var coral: Color {
        DesignTokens.claudeCoralAccent(colorScheme: isDark ? .dark : .light)
    }

    private var last14Days: [ContributionCell] {
        Array(stats.contributionGrid.suffix(14))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // 1. Warm ember atmospheric base
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: isDark
                            ? [Color(red: 0.148, green: 0.130, blue: 0.116), Color(red: 0.112, green: 0.108, blue: 0.106)]
                            : [Color(red: 1.0, green: 0.978, blue: 0.945), Color(red: 0.990, green: 0.980, blue: 0.968)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            RadialGradient(
                colors: [
                    amber.opacity(isDark ? 0.22 : 0.15),
                    coral.opacity(isDark ? 0.08 : 0.04),
                    Color.clear
                ],
                center: .bottomTrailing,
                startRadius: 4,
                endRadius: isShareCard ? 160 : 114
            )

            // 2. Crisp foreground typography + dedicated non-overlapping 14-day pulse strip
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: isShareCard ? 4 : 3) {
                    HStack(alignment: .center, spacing: 4) {
                        Text("CODING STREAK")
                            .font(.system(size: isShareCard ? 9.5 : 8.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(isDark ? Color(white: 0.62) : .secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Image(systemName: "flame.fill")
                            .font(.system(size: isShareCard ? 11.5 : 10, weight: .semibold))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [amber, coral],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("\(stats.currentStreakDays)")
                            .font(.system(size: isShareCard ? 23 : 19, weight: .bold, design: isShareCard ? .monospaced : .default))
                            .foregroundStyle(isDark ? Color(white: 0.96) : .primary)
                            .contentTransition(.numericText())
                        Text(stats.currentStreakDays == 1 ? "day" : "days")
                            .font(.system(size: isShareCard ? 12.5 : 11, weight: .medium, design: isShareCard ? .monospaced : .default))
                            .foregroundStyle(coral)
                    }
                    .lineLimit(1)

                    Text("Best \(stats.longestStreakDays)d · \(stats.activeDays)/\(stats.totalWindowDays) active")
                        .font(.system(size: isShareCard ? 9.5 : 8.5, weight: .regular, design: isShareCard ? .monospaced : .default))
                        .foregroundStyle(isDark ? Color(white: 0.66) : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                }
                .padding(.horizontal, isShareCard ? 12 : 9.5)
                .padding(.top, isShareCard ? 10 : 8)
                .padding(.bottom, isShareCard ? 6 : 4)

                StreakPulseBackdrop(
                    cells: last14Days,
                    amber: amber,
                    coral: coral,
                    isDark: isDark
                )
                .frame(height: isShareCard ? 22 : 17)
                .padding(.horizontal, isShareCard ? 12 : 9.5)
                .padding(.bottom, isShareCard ? 6 : 4)
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .clipShape(.rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            amber.opacity(contrast == .increased ? 0.65 : (isDark ? 0.36 : 0.28)),
                            isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
                        ],
                        startPoint: .topTrailing,
                        endPoint: .bottomLeading
                    ),
                    lineWidth: contrast == .increased ? 1.0 : 0.75
                )
        }
    }
}

private struct StreakPulseBackdrop: View {
    let cells: [ContributionCell]
    let amber: Color
    let coral: Color
    let isDark: Bool

    var body: some View {
        GeometryReader { proxy in
            let maxH = max(4, proxy.size.height)
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(cells.enumerated()), id: \.element.id) { index, cell in
                    let recencyBoost = 0.55 + 0.45 * (Double(index + 1) / Double(max(1, cells.count)))
                    if cell.intensityLevel > 0 {
                        let fraction = CGFloat(cell.intensityLevel) / 4.0
                        let barHeight = max(4, maxH * (0.28 + 0.72 * fraction))
                        RoundedRectangle(cornerRadius: 1.75, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        amber.opacity((isDark ? 0.72 : 0.62) * recencyBoost),
                                        coral.opacity((isDark ? 0.34 : 0.28) * recencyBoost)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(maxWidth: .infinity)
                            .frame(height: barHeight)
                    } else {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.06))
                            .frame(maxWidth: .infinity)
                            .frame(height: 2.5)
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}

// MARK: - Standalone Share Card View (`580pt` Obsidian Export Card)

struct StatsShareCardView: View {
    let stats: AggregatedUsageStats
    let activeProviders: [ProviderID]

    var body: some View {
        let activeShares = stats.providerShares.filter { $0.tokens > 0 || $0.sessions > 0 }

        VStack(alignment: .leading, spacing: 12) {
            ClaudeStatsPanelContent(
                stats: stats,
                activeProviders: activeProviders,
                isShareCard: true
            )

            if activeShares.count > 1 && stats.providerFilter == .all {
                HStack(spacing: 12) {
                    ForEach(Array(activeShares.enumerated()), id: \.element.id) { index, share in
                        HStack(spacing: 5) {
                            ProviderIconBadge(provider: share.provider, size: 14)
                            Text("\(share.provider.displayName) \(Int(share.sharePercent.rounded()))%")
                                .font(.system(size: 10.5, weight: index == 0 ? .semibold : .regular, design: .monospaced))
                                .foregroundStyle(index == 0 ? Color(white: 0.88) : Color(white: 0.56))
                        }
                    }
                    Spacer()
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .frame(width: 580, alignment: .leading)
        .background(Color(red: 0.102, green: 0.102, blue: 0.102))
        .clipShape(.rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
        }
        .environment(\.colorScheme, .dark)
        .environment(\.isSnapshotRendering, true)
    }
}

// MARK: - Offscreen `@2x` PNG Share Card Renderer & Clipboard Exporter

@MainActor
enum StatsShareCardExporter {
    static func renderPNG(
        stats: AggregatedUsageStats,
        activeProviders: [ProviderID]
    ) -> Data? {
        let view = StatsShareCardView(stats: stats, activeProviders: activeProviders)
            .padding(10)
            .background(Color.clear)
        return ImageExporter.renderPNG(view, appearance: .darkAqua)
    }

    @discardableResult
    static func copyToClipboard(
        stats: AggregatedUsageStats,
        activeProviders: [ProviderID]
    ) -> Bool {
        ImageExporter.copy(
            png: renderPNG(stats: stats, activeProviders: activeProviders),
            textFallback: UsageFormatters.statsClipboardTextSummary(stats)
        )
    }
}

/// Offscreen `@2x` PNG rendering of any SwiftUI view, and image+text clipboard writes.
@MainActor
enum ImageExporter {
    static func renderPNG(_ view: some View, appearance appearanceName: NSAppearance.Name) -> Data? {
        let hostingView = NSHostingView(rootView: view.environment(\.isSnapshotRendering, true))
        let appearance = NSAppearance(named: appearanceName)
        hostingView.appearance = appearance

        let fittingSize = hostingView.fittingSize
        let width = max(1, ceil(fittingSize.width))
        let height = max(1, ceil(fittingSize.height))
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        hostingView.frame = bounds

        let window = NSWindow(
            contentRect: bounds,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()

        let scale = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(width) * scale,
            pixelsHigh: Int(height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: width, height: height)
        hostingView.cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    /// Writes the image (PNG + TIFF) with a plain-text fallback for apps that can't paste images.
    @discardableResult
    static func copy(png: Data?, textFallback: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard let png else {
            pasteboard.setString(textFallback, forType: .string)
            return false
        }
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let tiff = NSImage(data: png)?.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        item.setString(textFallback, forType: .string)
        return pasteboard.writeObjects([item])
    }
}

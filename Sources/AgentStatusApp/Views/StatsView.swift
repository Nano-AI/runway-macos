import AgentStatusCore
import AppKit
import SwiftUI

struct StatsView: View {
    @Bindable var store: UsageStore
    let now: Date

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var copiedCard = false
    @State private var copiedText = false
    @State private var feedbackTask: Task<Void, Never>?

    var body: some View {
        let stats = store.aggregatedStats
        VStack(alignment: .leading, spacing: DesignTokens.cardSpacing) {
            filterRow(stats: stats)

            if stats.totalTokens == 0 && stats.totalSessions == 0 {
                emptyStatsCard
            } else {
                claudeStatsPanel(stats: stats)
                toolShareStrip(stats: stats)

                if !stats.mostUsedModels.isEmpty || !stats.mostEditedProjects.isEmpty {
                    bottomTwoColumnSection(stats: stats)
                }
            }
        }
        .padding(DesignTokens.outerPadding)
        .onDisappear {
            feedbackTask?.cancel()
        }
    }

    // MARK: - Top Filter Row (7D | 30D | 180D | 1Y  +  All | AGY | Codex | Claude)

    private func filterRow(stats: AggregatedUsageStats) -> some View {
        HStack(spacing: 6) {
            pillGroup {
                ForEach(StatsTimeRange.allCases) { range in
                    filterPill(
                        title: range.compactLabel,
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

    // MARK: - Signature Claude Code `/stats` Panel

    private func claudeStatsPanel(stats: AggregatedUsageStats) -> some View {
        let shareActions = AnyView(
            HStack(spacing: 5) {
                Button {
                    triggerCopyCard(stats: stats)
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: copiedCard ? "checkmark" : "photo.on.rectangle")
                            .font(.system(size: 10, weight: .medium))
                            .contentTransition(.symbolEffect(.replace))
                        Text(copiedCard ? "Copied" : "Copy Card")
                    }
                    .foregroundStyle(copiedCard ? DesignTokens.claudeCoralAccent(colorScheme: colorScheme) : .primary)
                }
                .buttonStyle(SubtleActionButtonStyle(prominent: true))
                .help("Copy visual @2x PNG stats card to clipboard")
                .accessibilityLabel("Copy visual stats card image to clipboard")

                Button {
                    triggerCopyText(stats: stats)
                } label: {
                    Image(systemName: copiedText ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(copiedText ? DesignTokens.claudeCoralAccent(colorScheme: colorScheme) : .secondary)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(CompactIconButtonStyle())
                .help("Copy stats as plain text")
                .accessibilityLabel("Copy stats as plain text")
            }
        )

        return ClaudeStatsPanelContent(
            stats: stats,
            activeProviders: store.settings.orderedEnabledProviders,
            isShareCard: false,
            trailingLegendAccessory: shareActions
        )
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.cardCornerRadius, style: .continuous)
                .fill(DesignTokens.claudeStatsCardFill(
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

    // MARK: - Tool Usage Share Strip (Most Used → Least Used)

    private func toolShareStrip(stats: AggregatedUsageStats) -> some View {
        let activeShares = stats.providerShares.filter { $0.tokens > 0 || $0.sessions > 0 }
        let orderedShares = activeShares.isEmpty ? stats.providerShares : activeShares

        return statsCard(padding: 9) {
            VStack(alignment: .leading, spacing: 5.5) {
                HStack {
                    sectionMicroLabel("TOOL SHARE")
                    Spacer()
                    if stats.averageTokensPerActiveDay > 0 {
                        Text("\(UsageFormatters.formatTokenCount(stats.averageTokensPerActiveDay, lowercaseUnit: true)) / active day")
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
                .frame(height: 4.5)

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

    // MARK: - Equal-Height Side-by-Side 2-Column Bottom Section (Models | Projects)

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

        return statsCard(padding: 9) {
            VStack(alignment: .leading, spacing: 5.5) {
                sectionMicroLabel("MOST USED MODELS")

                if topModels.isEmpty {
                    Text("No model history")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 8)
                } else {
                    VStack(alignment: .leading, spacing: 5.5) {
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
                                    return UsageFormatters.formatTokenCount(tokens, lowercaseUnit: true)
                                }
                                if let reqs = model.requestCount, reqs > 0 {
                                    return "\(reqs)r"
                                }
                                if let pct = model.usedPercent {
                                    return "\(Int(pct.rounded()))%"
                                }
                                return "–"
                            }()

                            VStack(alignment: .leading, spacing: 2.5) {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text(shortModelName(model.name))
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    Text(rightLabel)
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .layoutPriority(1)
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

        return statsCard(padding: 9) {
            VStack(alignment: .leading, spacing: 5.5) {
                sectionMicroLabel("MOST EDITED PROJECTS")

                if topProjects.isEmpty {
                    Text("No project history")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, 8)
                } else {
                    VStack(spacing: 7.5) {
                        ForEach(topProjects) { project in
                            HStack(spacing: 5) {
                                ProviderIconBadge(provider: project.provider, size: 13)

                                Text(project.name)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer(minLength: 2)

                                Text(
                                    project.sessions > 0
                                        ? "\(project.sessions) sess"
                                        : (project.tokens > 0
                                            ? UsageFormatters.formatTokenCount(project.tokens, lowercaseUnit: true)
                                            : "0 sess")
                                )
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .layoutPriority(1)
                            }
                            .help(projectTooltip(project))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func triggerCopyCard(stats: AggregatedUsageStats) {
        StatsShareCardExporter.copyToClipboard(
            stats: stats,
            activeProviders: store.settings.orderedEnabledProviders
        )
        feedbackTask?.cancel()
        withAnimation(DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion)) {
            copiedCard = true
            copiedText = false
        }
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion)) {
                copiedCard = false
            }
        }
    }

    private func triggerCopyText(stats: AggregatedUsageStats) {
        let text = UsageFormatters.statsClipboardTextSummary(stats)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)

        feedbackTask?.cancel()
        withAnimation(DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion)) {
            copiedText = true
            copiedCard = false
        }
        feedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion)) {
                copiedText = false
            }
        }
    }

    // MARK: - Empty State & Helpers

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

    private func shortModelName(_ name: String) -> String {
        name.replacingOccurrences(of: "Claude ", with: "")
    }

    private func projectTooltip(_ project: ProjectActivityStat) -> String {
        let pathPart = project.path.isEmpty ? project.name : project.path
        var details = ["\(project.sessions) sessions"]
        if project.tokens > 0 {
            details.append("\(UsageFormatters.formatTokenCount(project.tokens, lowercaseUnit: true)) tokens")
        }
        return "\(pathPart) (\(details.joined(separator: " · ")))"
    }
}

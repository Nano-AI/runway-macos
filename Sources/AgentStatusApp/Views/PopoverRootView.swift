import AgentStatusCore
import AppKit
import SwiftUI

enum PopoverTab: String, CaseIterable, Identifiable {
    case usage
    case stats

    var id: String { rawValue }

    var title: String {
        switch self {
        case .usage: "Usage"
        case .stats: "Stats"
        }
    }
}

struct PopoverRootView: View {
    let store: UsageStore
    @Bindable var settings: AppSettings
    let fixedNow: Date?
    /// Closes the popover (Esc outside Settings). Nil in previews.
    let onClose: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @State private var selectedTab: PopoverTab
    @State private var showSettings: Bool
    @State private var expandedProviders: Set<ProviderID>
    @State private var didCopyAll = false
    @State private var copyAllTask: Task<Void, Never>?

    init(
        store: UsageStore,
        settings: AppSettings,
        initialTab: PopoverTab = .usage,
        initialExpandedProviders: Set<ProviderID> = [],
        initialShowSettings: Bool = false,
        fixedNow: Date? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.store = store
        self.settings = settings
        self.fixedNow = fixedNow
        self.onClose = onClose
        _selectedTab = State(initialValue: initialTab)
        _expandedProviders = State(initialValue: initialExpandedProviders)
        _showSettings = State(initialValue: initialShowSettings)
    }

    var body: some View {
        Group {
            if let fixedNow {
                popoverBody(now: fixedNow)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    popoverBody(now: context.date)
                }
            }
        }
        .frame(width: DesignTokens.popoverWidth)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(UIScaleModifier(scale: settings.uiScale.factor))
        .popoverChromeBackground()
        .onKeyPress(.escape) {
            if showSettings {
                toggleSettings(false)
                return .handled
            }
            guard let onClose else { return .ignored }
            onClose()
            return .handled
        }
        .onDisappear {
            copyAllTask?.cancel()
        }
    }

    @ViewBuilder
    private func popoverBody(now: Date) -> some View {
        ZStack {
            if showSettings {
                SettingsView(
                    settings: settings,
                    store: store,
                    onBack: { toggleSettings(false) },
                    onQuit: quitApp
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .trailing)))
            } else {
                mainView(now: now)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .leading)))
            }
        }
        .animation(
            DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion),
            value: showSettings
        )
        .background {
            keyboardShortcutBridge
        }
    }

    // MARK: - Main (Usage | Stats)

    private func mainView(now: Date) -> some View {
        VStack(spacing: 0) {
            mainHeader(now: now)

            Rectangle()
                .fill(DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast))
                .frame(height: 0.5)

            // Hugs its content (no scrollbar) until the popover would run past the bottom of the
            // screen; then the tab content scrolls and the header/footer stay put.
            ScrollView {
                switch selectedTab {
                case .usage:
                    usageTabContent(now: now)
                case .stats:
                    statsTabContent(now: now)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: maxTabContentHeight)

            Rectangle()
                .fill(DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast))
                .frame(height: 0.5)

            dashboardFooter(now: now)
        }
    }

    /// Screen height left for tab content after header, footer, popover arrow and a bottom margin.
    private var maxTabContentHeight: CGFloat {
        guard fixedNow == nil, let screen = NSScreen.main else { return .infinity } // previews: full height
        return max(240, screen.visibleFrame.height / settings.uiScale.factor - 150)
    }

    private func mainHeader(now: Date) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Runway")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)

                Text(headerSubtitle(now: now))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            tabSwitcher

            HStack(spacing: 2) {
                Button {
                    Task {
                        await store.refreshAll()
                    }
                } label: {
                    RefreshSymbolView(isRefreshing: store.isRefreshing, size: 12)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(CompactIconButtonStyle())
                .keyboardShortcut("r", modifiers: .command)
                .help("Refresh All (⌘R)")
                .accessibilityLabel("Refresh all providers")

                Button {
                    toggleSettings(!showSettings)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(CompactIconButtonStyle(isActive: showSettings))
                .help("Settings (⌘,)")
                .accessibilityLabel("Open Settings")
            }
        }
        .padding(.horizontal, DesignTokens.outerPadding)
        .frame(height: 44)
    }

    private var tabSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(PopoverTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    withAnimation(DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion)) {
                        selectedTab = tab
                    }
                } label: {
                    Text(tab.title)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .padding(.horizontal, 9)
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
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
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

    private func headerSubtitle(now: Date) -> String {
        if store.isRefreshing && store.lastUpdatedAt == nil {
            return "Checking providers…"
        }
        let relative = UsageFormatters.formatRelativeUpdated(from: store.lastUpdatedAt, now: now)
        let updated: String
        switch relative {
        case "Just now": updated = "Updated just now"
        case "Never": updated = "Not yet updated"
        default: updated = "Updated \(relative)"
        }
        // Per-provider counts live on each card's "N active" pill; the header carries the total.
        let running = store.activeAgents.totalRunning
        return running > 0 ? "\(updated) · \(running) running" : updated
    }

    // MARK: - Usage Tab (Zero Internal Scrolling — Auto-Sizes Cleanly)

    private func usageTabContent(now: Date) -> some View {
        VStack(spacing: DesignTokens.cardSpacing) {
            if store.orderedSnapshots.isEmpty {
                allProvidersHiddenView
            } else {
                ForEach(store.orderedSnapshots) { snapshot in
                    ProviderCardView(
                        snapshot: snapshot,
                        percentageMode: settings.percentageDisplayMode,
                        activeAgentCount: store.activeAgents.count(for: snapshot.provider),
                        isExpanded: expandedProviders.contains(snapshot.provider),
                        isRefreshing: store.refreshingProviders.contains(snapshot.provider),
                        now: now,
                        onToggleExpand: { toggleExpanded(snapshot.provider) },
                        onRefresh: {
                            Task {
                                await store.refresh(provider: snapshot.provider)
                            }
                        },
                        onCopySummary: {
                            copyCardsImage(
                                [snapshot],
                                textFallback: UsageFormatters.providerClipboardSummary(
                                    snapshot,
                                    mode: settings.percentageDisplayMode,
                                    now: now
                                ),
                                now: now
                            )
                        },
                        onOpenDashboard: {
                            openURL(snapshot.provider.dashboardURL)
                        }
                    )
                }
            }
        }
        .padding(DesignTokens.outerPadding)
        .animation(
            DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion),
            value: store.orderedSnapshots.map(\.provider)
        )
    }

    // MARK: - Stats Tab (Zero Internal Scrolling — Auto-Sizes Cleanly)

    private func statsTabContent(now: Date) -> some View {
        StatsView(store: store, now: now)
    }

    private var allProvidersHiddenView: some View {
        VStack(spacing: 10) {
            Image(systemName: "eye.slash")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.tertiary)

            Text("All providers are hidden")
                .font(.system(size: 13, weight: .semibold))

            Text("Enable Antigravity, Codex, or Claude to monitor usage from the menu bar.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 8) {
                Button("Enable All") {
                    for provider in ProviderID.allCases {
                        settings.setProvider(provider, enabled: true)
                    }
                    Task {
                        await store.refreshAll()
                    }
                }
                .buttonStyle(SubtleActionButtonStyle(prominent: true))

                Button("Settings") {
                    toggleSettings(true)
                }
                .buttonStyle(SubtleActionButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 22)
    }

    // MARK: - Footer

    private func dashboardFooter(now: Date) -> some View {
        HStack(spacing: 8) {
            // Usage tab only: on Stats it would copy the usage cards, next to the stats "Copy Card".
            if selectedTab == .usage {
            Button {
                copyAllSummary(now: now)
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: didCopyAll ? "checkmark" : "photo.on.rectangle")
                        .font(.system(size: 10, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                    Text(didCopyAll ? "Copied" : "Copy All")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Copy all provider cards to the clipboard as an image")
            }

            Spacer()

            Button("Quit Runway", action: quitApp)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
                .keyboardShortcut("q", modifiers: .command)
                .help("Quit Runway (⌘Q)")
        }
        .padding(.horizontal, DesignTokens.outerPadding)
        .frame(height: 32)
    }

    // MARK: - Keyboard Shortcuts (⌘, / ⌘[ / ⌘] / ⌘1 / ⌘2 / ⌘3)

    private var keyboardShortcutBridge: some View {
        Group {
            Button("") { toggleSettings(!showSettings) }
                .keyboardShortcut(",", modifiers: .command)
            Button("") {
                withAnimation(DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion)) {
                    selectedTab = .usage
                }
            }
            .keyboardShortcut("[", modifiers: .command)
            Button("") {
                withAnimation(DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion)) {
                    selectedTab = .stats
                }
            }
            .keyboardShortcut("]", modifiers: .command)
            Button("") { toggleExpanded(.antigravity) }
                .keyboardShortcut("1", modifiers: .command)
            Button("") { toggleExpanded(.codex) }
                .keyboardShortcut("2", modifiers: .command)
            Button("") { toggleExpanded(.claude) }
                .keyboardShortcut("3", modifiers: .command)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: - Actions

    private func toggleExpanded(_ provider: ProviderID) {
        // Accordion: one open card at a time, so the popover can't outgrow the screen.
        withAnimation(DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion)) {
            expandedProviders = expandedProviders.contains(provider) ? [] : [provider]
        }
    }

    private func toggleSettings(_ show: Bool) {
        withAnimation(DesignTokens.animation(DesignTokens.layoutSpring, reduceMotion: reduceMotion)) {
            showSettings = show
        }
    }

    private func copyAllSummary(now: Date) {
        let text = UsageFormatters.allProvidersClipboardSummary(
            store.orderedSnapshots,
            mode: settings.percentageDisplayMode,
            now: now
        )
        copyCardsImage(store.orderedSnapshots, textFallback: text, now: now)
        copyAllTask?.cancel()
        withAnimation(DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion)) {
            didCopyAll = true
        }
        copyAllTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(DesignTokens.animation(DesignTokens.numericSpring, reduceMotion: reduceMotion)) {
                didCopyAll = false
            }
        }
    }

    /// Copies collapsed provider cards as an image (what you see), with the text summary as fallback.
    private func copyCardsImage(_ snapshots: [ProviderUsageSnapshot], textFallback: String, now: Date) {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let cards = VStack(spacing: DesignTokens.cardSpacing) {
            ForEach(snapshots, id: \.provider) { snapshot in
                ProviderCardView(
                    snapshot: snapshot,
                    percentageMode: settings.percentageDisplayMode,
                    activeAgentCount: store.activeAgents.count(for: snapshot.provider),
                    isExpanded: false,
                    isRefreshing: false,
                    now: now,
                    onToggleExpand: {},
                    onRefresh: {},
                    onCopySummary: {},
                    onOpenDashboard: {}
                )
            }
            Text("Runway · \(now.formatted(date: .abbreviated, time: .shortened))")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .environment(\.isExportingImage, true)
        .padding(DesignTokens.outerPadding)
        .frame(width: DesignTokens.popoverWidth)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.rect(cornerRadius: 12))
        .environment(\.colorScheme, isDark ? .dark : .light)

        ImageExporter.copy(
            png: ImageExporter.renderPNG(cards, appearance: isDark ? .darkAqua : .aqua),
            textFallback: textFallback
        )
    }

    private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - Refresh Symbol with macOS 15+ Native Rotate + macOS 14 Fallback

struct RefreshSymbolView: View {
    let isRefreshing: Bool
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshotRendering) private var isSnapshotRendering

    var body: some View {
        if #available(macOS 15.0, *) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: size, weight: .medium))
                .symbolEffect(
                    .rotate.byLayer,
                    options: .repeating,
                    isActive: isRefreshing && !reduceMotion && !isSnapshotRendering
                )
                .symbolEffectsRemoved(reduceMotion)
        } else {
            // Per-frame angle, not `withAnimation(.repeatForever)`, which also loops any layout change in that transaction.
            let spinning = isRefreshing && !reduceMotion && !isSnapshotRendering
            TimelineView(.animation(paused: !spinning)) { context in
                let angle = spinning ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360 : 0
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: size, weight: .medium))
                    .rotationEffect(.degrees(angle))
            }
        }
    }
}

// MARK: - Interface Size

/// Scales the whole popover uniformly (fonts, icons, spacing). A Layout reports the content's
/// natural size × scale on the first pass, so NSPopover sizes correctly with no measure-then-resize flash.
private struct UIScaleModifier: ViewModifier {
    let scale: CGFloat

    func body(content: Content) -> some View {
        ScaledLayout(scale: scale) {
            content.scaleEffect(scale, anchor: .topLeading)
        }
    }
}

private struct ScaledLayout: Layout {
    let scale: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let natural = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: natural.width * scale, height: natural.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(child.sizeThatFits(.unspecified)))
    }
}

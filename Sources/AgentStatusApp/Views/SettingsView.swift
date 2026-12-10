import AgentStatusCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let store: UsageStore
    let onBack: () -> Void
    let onQuit: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var agyPathText: String = ""
    @FocusState private var isAgyPathFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast))
                .frame(height: 0.5)

            VStack(spacing: 10) {
                displaySection
                updatesSection
                providersSection
            }
            .padding(DesignTokens.outerPadding)

            Rectangle()
                .fill(DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast))
                .frame(height: 0.5)

            footerBar
        }
        .onAppear {
            agyPathText = settings.cliPathOverride(for: .antigravity) ?? ""
        }
        .onChange(of: settings.refreshCadence) {
            store.restartAutoRefresh()
        }
        .onDisappear {
            commitAgyCLIPath(refreshAfter: false)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Back")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Back to Runway (Esc)")
            .accessibilityLabel("Back to Runway")

            Spacer()

            Text("Settings")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer()

            Text("Back")
                .font(.system(size: 12, weight: .medium))
                .hidden()
        }
        .padding(.horizontal, DesignTokens.outerPadding)
        .frame(height: 40)
    }

    // MARK: - Sections

    private var displaySection: some View {
        settingsCard(title: "APPEARANCE") {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("Display Style")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("Display Style", selection: $settings.menuBarDisplayMode) {
                        ForEach(MenuBarDisplayMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 196, alignment: .trailing)
                }

                HStack {
                    Text("Quota Metric")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("Quota Metric", selection: $settings.percentageDisplayMode) {
                        ForEach(PercentageDisplayMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 196, alignment: .trailing)
                }

                HStack {
                    Text("Interface Size")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("Interface Size", selection: $settings.uiScale) {
                        ForEach(UIScale.allCases, id: \.self) { scale in
                            Text(scale.label).tag(scale)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 196, alignment: .trailing)
                }
            }
        }
    }

    private var updatesSection: some View {
        settingsCard(title: "UPDATES & SYSTEM") {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("Refresh")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("Refresh Cadence", selection: $settings.refreshCadence) {
                        ForEach(RefreshCadence.allCases) { cadence in
                            Text(cadence.displayName).tag(cadence)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 196, alignment: .trailing)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("Launch at Login")
                            .font(.system(size: 12))
                        Spacer()
                        Toggle(
                            "Launch at Login",
                            isOn: Binding(
                                get: { settings.launchAtLoginEnabled },
                                set: { settings.setLaunchAtLogin($0) }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .disabled(!settings.launchAtLoginAvailable)
                    }

                    if let error = settings.launchAtLoginError {
                        HStack(spacing: 6) {
                            Text(error)
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                            Button("Open Login Items") {
                                SMAppService.openSystemSettingsLoginItems()
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 11))
                        }
                    } else if !settings.launchAtLoginAvailable {
                        Text("Available when launched from Runway.app")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var providersSection: some View {
        settingsCard(title: "PROVIDERS") {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(ProviderID.allCases) { provider in
                    HStack(spacing: 8) {
                        ProviderIconBadge(provider: provider, size: 20)
                        Text(provider.displayName)
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Toggle(
                            provider.displayName,
                            isOn: Binding(
                                get: { settings.isProviderEnabled(provider) },
                                set: { enabled in
                                    settings.setProvider(provider, enabled: enabled)
                                    if enabled {
                                        Task {
                                            await store.refresh(provider: provider)
                                        }
                                    }
                                }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                    }
                }

                Rectangle()
                    .fill(DesignTokens.hairlineColor(colorScheme: colorScheme, contrast: contrast))
                    .frame(height: 0.5)
                    .padding(.vertical, 2)

                HStack(spacing: 8) {
                    Text("Antigravity CLI Path")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        TextField("Auto-detect (agy)", text: $agyPathText)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.system(size: 11, design: .monospaced))
                            .autocorrectionDisabled(true)
                            .focused($isAgyPathFocused)
                            .frame(width: 196)
                            .onSubmit {
                                commitAgyCLIPath(refreshAfter: true)
                            }
                            .onChange(of: isAgyPathFocused) { _, focused in
                                if !focused {
                                    commitAgyCLIPath(refreshAfter: false)
                                }
                            }
                            .accessibilityLabel("Custom Antigravity CLI path override")

                        if !agyPathText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button {
                                agyPathText = ""
                                commitAgyCLIPath(refreshAfter: true)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Reset to auto-detect")
                            .accessibilityLabel("Clear custom Antigravity CLI path")
                        }
                    }
                }
            }
        }
    }

    private func commitAgyCLIPath(refreshAfter: Bool) {
        let trimmed = agyPathText.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = settings.cliPathOverride(for: .antigravity) ?? ""
        let changed = trimmed != current
        settings.setCLIPathOverride(trimmed.isEmpty ? nil : trimmed, for: .antigravity)
        if (refreshAfter || changed) && settings.isProviderEnabled(.antigravity) {
            Task {
                await store.refresh(provider: .antigravity)
            }
        }
    }

    private func settingsCard<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(.secondary)
                .padding(.leading, 2)

            content()
                .padding(10)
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
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 8) {
            Text("Runway v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–")")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)

            Spacer()

            Button(action: onQuit) {
                Text("Quit Runway")
                    .foregroundStyle(.primary)
            }
            .buttonStyle(SubtleActionButtonStyle())
            .keyboardShortcut("q", modifiers: .command)
            .help("Quit Runway (⌘Q)")
        }
        .padding(.horizontal, DesignTokens.outerPadding)
        .frame(height: 36)
    }
}

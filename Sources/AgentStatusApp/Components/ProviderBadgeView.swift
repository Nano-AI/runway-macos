import AgentStatusCore
import AppKit
import SwiftUI

/// Loads and caches the official full-color provider PNG icons bundled with `AgentStatusApp`.
/// Searches `Bundle.main.resourceURL` (`Contents/Resources/*.bundle`) FIRST so standalone
/// `Runway.app` bundles installed in `/Applications` never touch SwiftPM's `Bundle.module`
/// (which `fatalError`s if the build directory is absent).
@MainActor
enum ProviderLogoLoader {
    private static var cache: [ProviderID: NSImage] = [:]

    static func image(for provider: ProviderID) -> NSImage? {
        if let cached = cache[provider] {
            return cached
        }
        guard let url = resolveURL(for: provider.rawValue),
              let loaded = NSImage(contentsOf: url) else {
            return nil
        }
        cache[provider] = loaded
        return loaded
    }

    private static func resolveURL(for name: String) -> URL? {
        // 1. Inside a bundled `.app`, SwiftPM resource bundles live in `Contents/Resources/*.bundle`.
        if let resourceRoot = Bundle.main.resourceURL,
           let url = findIcon(named: name, inNestedBundlesUnder: resourceRoot) {
            return url
        }

        // 2. Direct resources in `Bundle.main`.
        if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Icons") {
            return url
        }
        if let url = Bundle.main.url(forResource: name, withExtension: "png") {
            return url
        }

        // 3. Adjacent `.bundle` beside bare executables (e.g. `.build/debug/Runway`).
        let executableDir = Bundle.main.bundleURL
        if executableDir.pathExtension != "app",
           let url = findIcon(named: name, inNestedBundlesUnder: executableDir) {
            return url
        }

        // 4. Fall back to `Bundle.module` ONLY outside `.app` bundles (`swift run` / tests)
        // so standalone `.app` installs can never hit SwiftPM's fatalError accessor.
        if Bundle.main.bundleURL.pathExtension != "app" {
            if let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Icons") {
                return url
            }
            if let url = Bundle.module.url(forResource: name, withExtension: "png") {
                return url
            }
        }
        return nil
    }

    private static func findIcon(named name: String, inNestedBundlesUnder directory: URL) -> URL? {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for item in items where item.pathExtension == "bundle" {
            guard let bundle = Bundle(url: item) else { continue }
            if let url = bundle.url(forResource: name, withExtension: "png", subdirectory: "Icons") {
                return url
            }
            if let url = bundle.url(forResource: name, withExtension: "png") {
                return url
            }
        }
        return nil
    }
}

struct ProviderIconBadge: View {
    let provider: ProviderID
    let size: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    init(provider: ProviderID, size: CGFloat = DesignTokens.providerBadgeSize) {
        self.provider = provider
        self.size = size
    }

    var body: some View {
        Group {
            if let nsImage = ProviderLogoLoader.image(for: provider) {
                Image(nsImage: nsImage)
                    .renderingMode(.original)
                    .interpolation(.high)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .shadow(
                        color: Color.black.opacity(colorScheme == .light ? 0.10 : 0.22),
                        radius: 1.0,
                        x: 0,
                        y: 0.5
                    )
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                    Text(provider.compactGlyph)
                        .font(.system(size: size * 0.48, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

struct PlanPill: View {
    let title: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background {
                Capsule(style: .continuous)
                    .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.055))
            }
            .overlay {
                if contrast == .increased {
                    Capsule(style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.28), lineWidth: 0.5)
                }
            }
            .lineLimit(1)
    }
}

struct ActiveCountPill: View {
    let count: Int

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let tint = DesignTokens.activeGreen(colorScheme: colorScheme)
        HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 5, height: 5)
            Text("\(count) active")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background {
            Capsule(style: .continuous)
                .fill(tint.opacity(colorScheme == .dark ? 0.14 : 0.10))
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(tint.opacity(contrast == .increased ? 0.55 : 0.22), lineWidth: 0.5)
        }
        .lineLimit(1)
    }
}

struct DataSourceBadge: View {
    let source: DataSourceKind
    let isStale: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var label: String {
        isStale ? "Stale" : source.displayLabel
    }

    var body: some View {
        let tint = DesignTokens.sourceColor(for: source, isStale: isStale, colorScheme: colorScheme)
        HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 5, height: 5)
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2.5)
        .background {
            Capsule(style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.045))
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(
                    contrast == .increased ? Color.primary.opacity(0.32) : Color.primary.opacity(0.08),
                    lineWidth: 0.5
                )
        }
        .lineLimit(1)
    }
}

struct ActiveAgentsStripView: View {
    let snapshot: ActiveAgentSnapshot

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var sortedProviders: [ProviderID] {
        let canonical = ProviderID.allCases
        return canonical.sorted { lhs, rhs in
            let lc = snapshot.count(for: lhs)
            let rc = snapshot.count(for: rhs)
            if lc != rc { return lc > rc }
            return (canonical.firstIndex(of: lhs) ?? 0) < (canonical.firstIndex(of: rhs) ?? 0)
        }
    }

    var body: some View {
        let isRunning = snapshot.totalRunning > 0
        let green = DesignTokens.activeGreen(colorScheme: colorScheme)

        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isRunning ? green : Color.secondary.opacity(0.38))
                    .frame(width: 6, height: 6)

                Text("Active Agents")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)

                Text(isRunning ? "\(snapshot.totalRunning) running" : "Idle")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isRunning ? green : .secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background {
                        Capsule(style: .continuous)
                            .fill(
                                isRunning
                                    ? green.opacity(colorScheme == .dark ? 0.15 : 0.10)
                                    : Color.primary.opacity(0.05)
                            )
                    }
            }

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                ForEach(sortedProviders) { provider in
                    let count = snapshot.count(for: provider)
                    HStack(spacing: 3.5) {
                        ProviderIconBadge(provider: provider, size: 15)
                        Text("\(count)")
                            .font(.system(size: 11, weight: count > 0 ? .semibold : .regular).monospacedDigit())
                            .foregroundStyle(count > 0 ? .primary : .tertiary)
                    }
                    .opacity(count > 0 ? 1.0 : 0.45)
                    .help(providerTooltip(provider: provider, count: count))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private func providerTooltip(provider: ProviderID, count: Int) -> String {
        guard count > 0 else { return "\(provider.displayName): idle" }
        if let entries = snapshot.details[provider], !entries.isEmpty {
            return "\(provider.displayName) (\(count)): " + entries.prefix(4).joined(separator: ", ")
        }
        return "\(provider.displayName): \(count) running"
    }

    private var accessibilitySummary: String {
        if snapshot.totalRunning == 0 {
            return "Active Agents: idle"
        }
        let parts = ProviderID.allCases.compactMap { provider -> String? in
            let count = snapshot.count(for: provider)
            return count > 0 ? "\(provider.displayName) \(count)" : nil
        }
        return "Active Agents: \(snapshot.totalRunning) running. " + parts.joined(separator: ", ")
    }
}

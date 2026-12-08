import AgentStatusCore
import AppKit
import ServiceManagement
import SwiftUI

// MARK: - Entry Point (Supports --render-preview <dir> for Deterministic Visual Verification)

@main
enum AgentStatusEntryPoint {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        if let flagIndex = args.firstIndex(of: "--render-preview") {
            let outputDir: String
            if flagIndex + 1 < args.count {
                outputDir = args[flagIndex + 1]
            } else {
                outputDir = FileManager.default.currentDirectoryPath + "/preview-snapshots"
            }
            let exitCode = PreviewSnapshotRenderer.renderAll(to: outputDir)
            exit(exitCode)
        }

        AgentStatusApp.main()
    }
}

// MARK: - Native Menu Bar Application

struct AgentStatusApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate

    @State private var settings: AppSettings
    @State private var store: UsageStore

    init() {
        let loginController = SMAppServiceLaunchAtLoginController()
        let appSettings = AppSettings(launchAtLoginController: loginController)
        let usageStore = UsageStore(settings: appSettings)
        _settings = State(initialValue: appSettings)
        _store = State(initialValue: usageStore)

        // Start live polling immediately so the menu bar gauge updates before first click.
        usageStore.startAutoRefresh()
        Task { @MainActor in
            await usageStore.refreshAll()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverRootView(store: store, settings: settings)
        } label: {
            MenuBarLabelView(
                snapshots: store.orderedSnapshots,
                displayMode: settings.menuBarDisplayMode,
                percentageMode: settings.percentageDisplayMode,
                overallHealth: store.overallHealth
            )
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - App Lifecycle Delegate (Defensive Accessory Policy for swift run & .app)

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

// MARK: - SMAppService Launch at Login Adapter

struct SMAppServiceLaunchAtLoginController: LaunchAtLoginControlling {
    var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    var isEnabled: Bool {
        guard isAvailable else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    func setEnabled(_ enabled: Bool) throws {
        guard isAvailable else { return }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

// MARK: - Deterministic Headless Preview Renderer (CLI Verification Only)

@MainActor
enum PreviewSnapshotRenderer {
    static func renderAll(to directoryPath: String) -> Int32 {
        let _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            fputs("Failed to create preview directory: \(error.localizedDescription)\n", stderr)
            return 1
        }

        let referenceDate = Date(timeIntervalSince1970: 1_776_000_000)

        let suiteName = "com.runway.preview.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(
            userDefaults: defaults,
            launchAtLoginController: NoopLaunchAtLoginController(isAvailable: true, isEnabled: true)
        )
        let store = UsageStore(
            settings: settings,
            providers: [],
            activeAgentMonitor: NoopActiveAgentMonitor(),
            nowProvider: { referenceDate }
        )
        store.injectSnapshotsForPreview(
            PreviewDataFactory.snapshots(now: referenceDate),
            activeAgents: PreviewDataFactory.activeAgents(now: referenceDate),
            lastUpdatedAt: referenceDate
        )
        store.statsTimeRange = .oneEightyDays
        store.statsProviderFilter = .all

        var failures = 0

        // 1. Usage Collapsed (Light & Dark)
        failures += writePopover(
            PopoverRootView(
                store: store,
                settings: settings,
                initialTab: .usage,
                fixedNow: referenceDate
            ),
            colorScheme: .light,
            to: dirURL.appendingPathComponent("usage-light-collapsed.png")
        )
        failures += writePopover(
            PopoverRootView(
                store: store,
                settings: settings,
                initialTab: .usage,
                fixedNow: referenceDate
            ),
            colorScheme: .dark,
            to: dirURL.appendingPathComponent("usage-dark-collapsed.png")
        )

        // 2. Usage Expanded (Light & Dark)
        failures += writePopover(
            PopoverRootView(
                store: store,
                settings: settings,
                initialTab: .usage,
                initialExpandedProviders: [.claude],
                fixedNow: referenceDate
            ),
            colorScheme: .light,
            to: dirURL.appendingPathComponent("usage-light-expanded.png")
        )
        failures += writePopover(
            PopoverRootView(
                store: store,
                settings: settings,
                initialTab: .usage,
                initialExpandedProviders: [.claude, .codex],
                fixedNow: referenceDate
            ),
            colorScheme: .dark,
            to: dirURL.appendingPathComponent("usage-dark-expanded.png")
        )

        // 3. Stats Tab (Light & Dark)
        failures += writePopover(
            PopoverRootView(
                store: store,
                settings: settings,
                initialTab: .stats,
                fixedNow: referenceDate
            ),
            colorScheme: .light,
            to: dirURL.appendingPathComponent("stats-light.png")
        )
        failures += writePopover(
            PopoverRootView(
                store: store,
                settings: settings,
                initialTab: .stats,
                fixedNow: referenceDate
            ),
            colorScheme: .dark,
            to: dirURL.appendingPathComponent("stats-dark.png")
        )

        // 4. Settings Pane (Light & Dark)
        failures += writePopover(
            PopoverRootView(
                store: store,
                settings: settings,
                initialShowSettings: true,
                fixedNow: referenceDate
            ),
            colorScheme: .light,
            to: dirURL.appendingPathComponent("settings-light.png")
        )
        failures += writePopover(
            PopoverRootView(
                store: store,
                settings: settings,
                initialShowSettings: true,
                fixedNow: referenceDate
            ),
            colorScheme: .dark,
            to: dirURL.appendingPathComponent("settings-dark.png")
        )

        // 5. Standalone Share Card PNG (`@2x` `1160px` wide obsidian export)
        if let sharePNG = StatsShareCardExporter.renderPNG(
            stats: store.aggregatedStats,
            activeProviders: settings.orderedEnabledProviders
        ) {
            let shareURL = dirURL.appendingPathComponent("stats-share-card.png")
            do {
                try sharePNG.write(to: shareURL)
                print("Rendered: \(shareURL.path) (\(sharePNG.count) bytes)")
            } catch {
                fputs("Failed to write \(shareURL.path): \(error.localizedDescription)\n", stderr)
                failures += 1
            }
        } else {
            fputs("Failed to render stats-share-card.png\n", stderr)
            failures += 1
        }

        // 6. Compact 3-Icon Menu Bar Strip Previews (Light & Dark Menu Bars)
        failures += writeMenuBarPreview(
            snapshots: store.orderedSnapshots,
            mode: settings.percentageDisplayMode,
            colorScheme: .dark,
            to: dirURL.appendingPathComponent("menubar-compact-dark.png")
        )
        failures += writeMenuBarPreview(
            snapshots: store.orderedSnapshots,
            mode: settings.percentageDisplayMode,
            colorScheme: .light,
            to: dirURL.appendingPathComponent("menubar-compact-light.png")
        )

        return failures == 0 ? 0 : 1
    }

    private static func writeMenuBarPreview(
        snapshots: [ProviderUsageSnapshot],
        mode: PercentageDisplayMode,
        colorScheme: ColorScheme,
        to url: URL
    ) -> Int {
        let stripView = MenuBarLabelView(
            snapshots: snapshots,
            displayMode: .compactPercentages,
            percentageMode: mode,
            overallHealth: .live
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(
            colorScheme == .dark
                ? Color(red: 0.14, green: 0.145, blue: 0.16)
                : Color(red: 0.92, green: 0.93, blue: 0.95)
        )
        .clipShape(.rect(cornerRadius: 6))
        .padding(6)
        .background(
            colorScheme == .dark
                ? Color(red: 0.07, green: 0.075, blue: 0.085)
                : Color(red: 0.84, green: 0.85, blue: 0.88)
        )
        .environment(\.colorScheme, colorScheme)

        let hostingView = NSHostingView(rootView: stripView)
        let appearanceName: NSAppearance.Name = colorScheme == .dark ? .darkAqua : .aqua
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
        let pixelWidth = Int(width) * scale
        let pixelHeight = Int(height) * scale
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return 1
        }
        rep.size = NSSize(width: width, height: height)
        hostingView.cacheDisplay(in: bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            return 1
        }
        do {
            try pngData.write(to: url)
            print("Rendered: \(url.path) (\(pixelWidth)x\(pixelHeight))")
            return 0
        } catch {
            fputs("Failed to write \(url.path): \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    private static func writePopover<V: View>(
        _ view: V,
        colorScheme: ColorScheme,
        to url: URL
    ) -> Int {
        let framed = view
            .clipShape(.rect(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12),
                        lineWidth: 0.5
                    )
            }
            .padding(12)
            .background(
                colorScheme == .dark
                    ? Color(red: 0.065, green: 0.068, blue: 0.078)
                    : Color(red: 0.875, green: 0.885, blue: 0.905)
            )
            .environment(\.colorScheme, colorScheme)
            .environment(\.isSnapshotRendering, true)

        let hostingView = NSHostingView(rootView: framed)
        let appearanceName: NSAppearance.Name = colorScheme == .dark ? .darkAqua : .aqua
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
        let pixelWidth = Int(width) * scale
        let pixelHeight = Int(height) * scale
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            fputs("Failed to allocate bitmap rep for \(url.lastPathComponent)\n", stderr)
            return 1
        }
        rep.size = NSSize(width: width, height: height)
        hostingView.cacheDisplay(in: bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            fputs("Failed to encode PNG for \(url.lastPathComponent)\n", stderr)
            return 1
        }
        do {
            try pngData.write(to: url)
            print("Rendered: \(url.path) (\(pixelWidth)x\(pixelHeight))")
            return 0
        } catch {
            fputs("Failed to write \(url.path): \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
}

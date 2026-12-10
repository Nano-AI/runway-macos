import Foundation
import Observation

public enum MenuBarDisplayMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case iconAndBars
    case compactPercentages
    case iconOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .iconAndBars: "Bars"
        case .compactPercentages: "Compact"
        case .iconOnly: "Icon"
        }
    }
}

public enum PercentageDisplayMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case used
    case remaining

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .used: "Used %"
        case .remaining: "Remaining %"
        }
    }
}

public enum RefreshCadence: Int, CaseIterable, Codable, Sendable, Identifiable {
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case manual = 0

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .oneMinute: "1m"
        case .fiveMinutes: "5m"
        case .fifteenMinutes: "15m"
        case .manual: "Manual"
        }
    }

    public var interval: TimeInterval? {
        rawValue > 0 ? TimeInterval(rawValue) : nil
    }
}

/// Popover interface size. Applied as a uniform scale so every font, icon and spacing grows together.
public enum UIScale: Double, CaseIterable, Sendable {
    case small = 0.9
    case standard = 1.0
    case large = 1.15
    case larger = 1.3

    public var factor: CGFloat { CGFloat(rawValue) }
    public var label: String { "\(Int((rawValue * 100).rounded()))%" }
}

public protocol LaunchAtLoginControlling: Sendable {
    var isAvailable: Bool { get }
    var isEnabled: Bool { get }
    func setEnabled(_ enabled: Bool) throws
}

public struct NoopLaunchAtLoginController: LaunchAtLoginControlling {
    public let isAvailable: Bool
    public let isEnabled: Bool

    public init(isAvailable: Bool = false, isEnabled: Bool = false) {
        self.isAvailable = isAvailable
        self.isEnabled = isEnabled
    }

    public func setEnabled(_ enabled: Bool) throws {}
}

private final class LockedCLIPathOverrides: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ProviderID: String] = [:]

    func setAll(_ newValues: [ProviderID: String]) {
        var sanitized: [ProviderID: String] = [:]
        for (provider, path) in newValues {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                sanitized[provider] = trimmed
            }
        }
        lock.lock()
        values = sanitized
        lock.unlock()
    }

    func value(for provider: ProviderID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[provider]
    }
}

@Observable
@MainActor
public final class AppSettings {
    private enum Keys {
        static let menuBarDisplayMode = "agentstatus.menuBarDisplayMode"
        static let percentageDisplayMode = "agentstatus.percentageDisplayMode"
        static let refreshCadence = "agentstatus.refreshCadence"
        static let enabledProviders = "agentstatus.enabledProviders"
        static let cliPathOverrides = "agentstatus.cliPathOverrides"
        static let launchAtLogin = "agentstatus.launchAtLogin"
        static let uiScale = "agentstatus.uiScale"
    }

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let launchAtLoginController: any LaunchAtLoginControlling
    @ObservationIgnored private let cliPathOverridesMirror = LockedCLIPathOverrides()

    public var menuBarDisplayMode: MenuBarDisplayMode {
        didSet {
            userDefaults.set(menuBarDisplayMode.rawValue, forKey: Keys.menuBarDisplayMode)
        }
    }

    public var percentageDisplayMode: PercentageDisplayMode {
        didSet {
            userDefaults.set(percentageDisplayMode.rawValue, forKey: Keys.percentageDisplayMode)
        }
    }

    public var refreshCadence: RefreshCadence {
        didSet {
            userDefaults.set(refreshCadence.rawValue, forKey: Keys.refreshCadence)
        }
    }

    public var uiScale: UIScale {
        didSet {
            userDefaults.set(uiScale.rawValue, forKey: Keys.uiScale)
        }
    }

    public var enabledProviders: Set<ProviderID> {
        didSet {
            let rawValues = ProviderID.allCases
                .filter { enabledProviders.contains($0) }
                .map(\.rawValue)
            userDefaults.set(rawValues, forKey: Keys.enabledProviders)
        }
    }

    public var cliPathOverrides: [ProviderID: String] {
        didSet {
            var encoded: [String: String] = [:]
            for (provider, path) in cliPathOverrides {
                let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    encoded[provider.rawValue] = trimmed
                }
            }
            userDefaults.set(encoded, forKey: Keys.cliPathOverrides)
            cliPathOverridesMirror.setAll(cliPathOverrides)
        }
    }

    public private(set) var launchAtLoginEnabled: Bool
    public let launchAtLoginAvailable: Bool
    public private(set) var launchAtLoginError: String?

    public init(
        userDefaults: UserDefaults = .standard,
        launchAtLoginController: any LaunchAtLoginControlling = NoopLaunchAtLoginController()
    ) {
        self.userDefaults = userDefaults
        self.launchAtLoginController = launchAtLoginController

        if let raw = userDefaults.string(forKey: Keys.menuBarDisplayMode),
           let mode = MenuBarDisplayMode(rawValue: raw) {
            self.menuBarDisplayMode = mode
        } else {
            self.menuBarDisplayMode = .iconAndBars
        }

        if let raw = userDefaults.string(forKey: Keys.percentageDisplayMode),
           let mode = PercentageDisplayMode(rawValue: raw) {
            self.percentageDisplayMode = mode
        } else {
            self.percentageDisplayMode = .used
        }

        if userDefaults.object(forKey: Keys.refreshCadence) != nil,
           let cadence = RefreshCadence(rawValue: userDefaults.integer(forKey: Keys.refreshCadence)) {
            self.refreshCadence = cadence
        } else {
            self.refreshCadence = .fiveMinutes
        }

        self.uiScale = UIScale(rawValue: userDefaults.double(forKey: Keys.uiScale)) ?? .standard

        if let rawList = userDefaults.stringArray(forKey: Keys.enabledProviders) {
            self.enabledProviders = Set(rawList.compactMap(ProviderID.init(rawValue:)))
        } else {
            self.enabledProviders = Set(ProviderID.allCases)
        }

        if let rawDict = userDefaults.dictionary(forKey: Keys.cliPathOverrides) as? [String: String] {
            var decoded: [ProviderID: String] = [:]
            for (key, value) in rawDict {
                if let provider = ProviderID(rawValue: key), !value.isEmpty {
                    decoded[provider] = value
                }
            }
            self.cliPathOverrides = decoded
        } else {
            self.cliPathOverrides = [:]
        }

        self.launchAtLoginAvailable = launchAtLoginController.isAvailable
        self.launchAtLoginEnabled = launchAtLoginController.isEnabled
        self.launchAtLoginError = nil
        self.cliPathOverridesMirror.setAll(self.cliPathOverrides)

        // On by default, and re-asserted every launch: rebuilding or moving the (ad-hoc signed)
        // bundle silently invalidates the previous login-item registration.
        let wantsLaunchAtLogin = userDefaults.object(forKey: Keys.launchAtLogin) as? Bool ?? true
        if launchAtLoginAvailable, wantsLaunchAtLogin, !launchAtLoginEnabled {
            setLaunchAtLogin(true)
        }
    }

    public var orderedEnabledProviders: [ProviderID] {
        ProviderID.allCases.filter { enabledProviders.contains($0) }
    }

    public func isProviderEnabled(_ provider: ProviderID) -> Bool {
        enabledProviders.contains(provider)
    }

    public func setProvider(_ provider: ProviderID, enabled: Bool) {
        if enabled {
            enabledProviders.insert(provider)
        } else {
            enabledProviders.remove(provider)
        }
    }

    public func cliPathOverride(for provider: ProviderID) -> String? {
        guard let value = cliPathOverrides[provider]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    public nonisolated func currentCLIPathOverride(for provider: ProviderID) -> String? {
        cliPathOverridesMirror.value(for: provider)
    }

    public func setCLIPathOverride(_ path: String?, for provider: ProviderID) {
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            cliPathOverrides.removeValue(forKey: provider)
        } else {
            cliPathOverrides[provider] = trimmed
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        guard launchAtLoginAvailable else {
            launchAtLoginError = "Launch at Login requires running the bundled Runway.app."
            return
        }
        userDefaults.set(enabled, forKey: Keys.launchAtLogin)
        do {
            try launchAtLoginController.setEnabled(enabled)
            launchAtLoginEnabled = launchAtLoginController.isEnabled
            launchAtLoginError = nil
        } catch {
            launchAtLoginEnabled = launchAtLoginController.isEnabled
            launchAtLoginError = error.localizedDescription
        }
    }
}

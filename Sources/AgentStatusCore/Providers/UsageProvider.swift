import Foundation
import Security

// MARK: - Injectable I/O Protocols

public protocol UsageProvider: Sendable {
    var id: ProviderID { get }
    func fetchSnapshot(now: Date) async -> ProviderUsageSnapshot
}

public extension UsageProvider {
    func fetchSnapshot() async -> ProviderUsageSnapshot {
        await fetchSnapshot(now: Date())
    }
}

public protocol HTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public enum HTTPClientError: Error, Sendable, Equatable {
    case nonHTTPResponse
}

public enum KeychainError: Error, Sendable, Equatable {
    case accessDenied(OSStatus)
    case unexpectedStatus(OSStatus)
}

public protocol KeychainReading: Sendable {
    func readGenericPassword(service: String, account: String?) throws -> Data?
}

public struct ProcessOutput: Sendable, Equatable {
    public let stdout: Data
    public let stderr: Data
    public let exitCode: Int32
    public let timedOut: Bool

    public init(
        stdout: Data,
        stderr: Data = Data(),
        exitCode: Int32 = 0,
        timedOut: Bool = false
    ) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.timedOut = timedOut
    }

    public var stdoutString: String {
        String(decoding: stdout, as: UTF8.self)
    }

    public var stderrString: String {
        String(decoding: stderr, as: UTF8.self)
    }
}

public enum ProcessRunnerError: Error, Sendable, Equatable {
    case executableNotFound(String)
    case timedOut(TimeInterval)
    case launchFailed(String)
}

public protocol ProcessRunning: Sendable {
    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessOutput
}

public protocol FileSystemReading: Sendable {
    var homeDirectory: URL { get }
    func readData(at url: URL) throws -> Data
    func listFiles(
        under url: URL,
        matchingExtension ext: String?,
        modifiedSince: Date?,
        maxFiles: Int
    ) -> [URL]
    func listDirectories(
        under url: URL,
        modifiedSince: Date?,
        maxDirectories: Int
    ) -> [URL]
    func fileExists(at url: URL) -> Bool
    func isExecutableFile(at url: URL) -> Bool
    func modificationDate(at url: URL) -> Date?
}

public extension FileSystemReading {
    var homeDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    func listDirectories(
        under url: URL,
        modifiedSince: Date?,
        maxDirectories: Int
    ) -> [URL] {
        []
    }

    func isExecutableFile(at url: URL) -> Bool {
        fileExists(at: url)
    }
}

// MARK: - Concrete macOS Implementations

public struct URLSessionHTTPClient: HTTPClient {
    private let session: URLSession

    public init(timeout: TimeInterval = 12.0) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    public init(session: URLSession) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw HTTPClientError.nonHTTPResponse
        }
        return (data, http)
    }
}

/// macOS Keychain reader (via `/usr/bin/security`) that caches session-level access denials so the
/// user is never prompted repeatedly after cancelling or denying Keychain access.
public final class MacKeychainReader: KeychainReading, @unchecked Sendable {
    private let lock = NSLock()
    private var deniedServices: Set<String> = []

    public init() {}

    public func isDeniedForSession(service: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return deniedServices.contains(service)
    }

    public func resetSessionDenials() {
        lock.lock()
        defer { lock.unlock() }
        deniedServices.removeAll()
    }

    public func readGenericPassword(service: String, account: String? = nil) throws -> Data? {
        if isDeniedForSession(service: service) {
            throw KeychainError.accessDenied(errSecUserCanceled)
        }

        // Read through /usr/bin/security, not SecItemCopyMatching. Claude Code writes its credentials
        // with the `security` tool, so that binary is already trusted by the item's ACL. Reading directly
        // made macOS ask for the login password after every rebuild (ad-hoc signature = "new app").
        var arguments = ["find-generic-password", "-s", service, "-w"]
        if let account, !account.isEmpty {
            arguments += ["-a", account]
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw KeychainError.unexpectedStatus(errSecIO)
        }
        var data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        switch process.terminationStatus {
        case 0:
            while data.last == UInt8(ascii: "\n") { data.removeLast() }
            return data
        case 44: // errSecItemNotFound
            return nil
        default:
            lock.lock()
            deniedServices.insert(service)
            lock.unlock()
            throw KeychainError.accessDenied(OSStatus(process.terminationStatus))
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool = false) {
        self.value = initial
    }

    func setTrueIfFalse() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }

    var current: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ newData: Data) {
        lock.lock()
        defer { lock.unlock() }
        data = newData
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

private final class ProcessHandle: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    func terminateIfRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard process.isRunning else { return false }
        process.terminate()
        return true
    }
}

public struct FoundationProcessRunner: ProcessRunning {
    public init() {}

    public func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessOutput {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw ProcessRunnerError.executableNotFound(executableURL.path)
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments

            // Ensure LaunchServices-launched GUI apps still see common CLI directories in PATH.
            var env = ProcessInfo.processInfo.environment
            let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let extraPaths = [
                "\(home)/.local/bin",
                "\(home)/.gemini/bin",
                "/opt/homebrew/bin",
                "/usr/local/bin"
            ]
            let mergedPath = (extraPaths + existingPath.split(separator: ":").map(String.init))
                .reduce(into: [String]()) { acc, dir in
                    if !dir.isEmpty && !acc.contains(dir) {
                        acc.append(dir)
                    }
                }
                .joined(separator: ":")
            env["PATH"] = mergedPath
            process.environment = env

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let stdoutBox = LockedData()
            let stderrBox = LockedData()
            let timedOutFlag = LockedFlag(false)
            let finishedFlag = LockedFlag(false)
            let handle = ProcessHandle(process)
            let ioGroup = DispatchGroup()

            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                stdoutBox.set(data)
                ioGroup.leave()
            }

            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                stderrBox.set(data)
                ioGroup.leave()
            }

            let timeoutTask: Task<Void, Never>? = timeout > 0 ? Task.detached(priority: .utility) {
                let nanos = UInt64(timeout * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled else { return }
                if handle.terminateIfRunning() {
                    _ = timedOutFlag.setTrueIfFalse()
                }
            } : nil

            process.terminationHandler = { proc in
                timeoutTask?.cancel()
                let status = proc.terminationStatus
                ioGroup.notify(queue: DispatchQueue.global(qos: .utility)) {
                    guard finishedFlag.setTrueIfFalse() else { return }
                    if timedOutFlag.current {
                        continuation.resume(throwing: ProcessRunnerError.timedOut(timeout))
                    } else {
                        continuation.resume(returning: ProcessOutput(
                            stdout: stdoutBox.get(),
                            stderr: stderrBox.get(),
                            exitCode: status,
                            timedOut: false
                        ))
                    }
                }
            }

            do {
                try process.run()
            } catch {
                timeoutTask?.cancel()
                if finishedFlag.setTrueIfFalse() {
                    continuation.resume(throwing: ProcessRunnerError.launchFailed(error.localizedDescription))
                }
            }
        }
    }
}

public struct LocalFileSystemReader: FileSystemReading {
    public let homeDirectory: URL

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
    }

    public func readData(at url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    public func fileExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func isExecutableFile(at url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: url.path)
    }

    public func modificationDate(at url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate
    }

    public func listFiles(
        under url: URL,
        matchingExtension ext: String? = nil,
        modifiedSince: Date? = nil,
        maxFiles: Int = 200
    ) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]
        ) else {
            return []
        }

        var matched: [(URL, Date)] = []
        let targetExt = ext?.lowercased()

        while let item = enumerator.nextObject() as? URL {
            if let targetExt, item.pathExtension.lowercased() != targetExt {
                continue
            }
            guard let values = try? item.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else {
                continue
            }
            let modDate = values.contentModificationDate ?? .distantPast
            if let modifiedSince, modDate < modifiedSince {
                continue
            }
            matched.append((item, modDate))
        }

        matched.sort { $0.1 > $1.1 }
        if maxFiles > 0 && matched.count > maxFiles {
            return Array(matched.prefix(maxFiles).map(\.0))
        }
        return matched.map(\.0)
    }

    public func listDirectories(
        under url: URL,
        modifiedSince: Date? = nil,
        maxDirectories: Int = 200
    ) -> [URL] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        guard let items = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var matched: [(URL, Date)] = []
        for item in items {
            guard let values = try? item.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true else {
                continue
            }
            let modDate = values.contentModificationDate ?? .distantPast
            if let modifiedSince, modDate < modifiedSince {
                continue
            }
            matched.append((item, modDate))
        }

        matched.sort { $0.1 > $1.1 }
        if maxDirectories > 0 && matched.count > maxDirectories {
            return Array(matched.prefix(maxDirectories).map(\.0))
        }
        return matched.map(\.0)
    }
}

/// Resolves CLI executables even when launched as a macOS `.app` bundle with minimal PATH.
public struct CLIPathResolver: Sendable {
    private let fileSystem: any FileSystemReading
    private let environmentPATH: String

    public init(
        fileSystem: any FileSystemReading = LocalFileSystemReader(),
        environmentPATH: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) {
        self.fileSystem = fileSystem
        self.environmentPATH = environmentPATH
    }

    public func resolve(executableName: String, overridePath: String? = nil) -> URL? {
        if let overridePath {
            let trimmed = overridePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let expanded = NSString(string: trimmed).expandingTildeInPath
                let url = URL(fileURLWithPath: expanded)
                if fileSystem.isExecutableFile(at: url) {
                    return url
                }
            }
        }

        let home = fileSystem.homeDirectory
        var searchDirectories: [URL] = [
            home.appendingPathComponent(".local/bin", isDirectory: true),
            home.appendingPathComponent(".gemini/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/bin", isDirectory: true)
        ]

        for entry in environmentPATH.split(separator: ":") {
            let dir = URL(fileURLWithPath: String(entry), isDirectory: true)
            if !searchDirectories.contains(dir) {
                searchDirectories.append(dir)
            }
        }

        for dir in searchDirectories {
            let candidate = dir.appendingPathComponent(executableName)
            if fileSystem.isExecutableFile(at: candidate) {
                return candidate
            }
        }
        return nil
    }
}

// MARK: - Preview Fixtures (CLI `--render-preview` and unit tests only)

public enum PreviewDataFactory {
    public static func snapshots(now: Date = Date()) -> [ProviderUsageSnapshot] {
        ProviderID.allCases.map { snapshot(for: $0, now: now) }
    }

    public static func activeAgents(now: Date = Date()) -> ActiveAgentSnapshot {
        ActiveAgentSnapshot(
            perProvider: [
                .antigravity: 2,
                .codex: 1,
                .claude: 1
            ],
            sampledAt: now,
            details: [
                .antigravity: ["Active session 9aff8f90", "Active session 4bbe96f8"],
                .codex: ["codex (pid 48210)"],
                .claude: ["claude (pid 49104)"]
            ]
        )
    }

    public static func snapshot(for provider: ProviderID, now: Date = Date()) -> ProviderUsageSnapshot {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)

        func makeDenseSeries(
            provider: ProviderID,
            daysBack: Int,
            baseTokens: Int,
            seedOffset: Int,
            primaryModel: String,
            secondaryModel: String? = nil,
            projectPaths: [String]
        ) -> [DailyActivityPoint] {
            var points: [DailyActivityPoint] = []
            for daysAgo in 0..<daysBack {
                guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: today) else {
                    continue
                }
                // Deterministic realistic coding cadence: strong recent streak + clustered bursts across 180d
                let phase = (daysAgo * 7 + seedOffset * 13) % 19
                let isRecentStreak = daysAgo <= 18
                let isActive: Bool
                if isRecentStreak {
                    isActive = true
                } else if daysAgo < 95 {
                    isActive = phase % 3 != 0
                } else {
                    isActive = phase % 4 == 1 || phase % 5 == 2
                }
                guard isActive else { continue }

                let multiplier = Double((daysAgo * 5 + seedOffset * 3) % 11 + 3) / 6.0
                let boost = daysAgo == 2 ? 2.4 : (daysAgo < 35 ? 1.35 : 0.75)
                let tokens = Int(Double(baseTokens) * multiplier * boost)
                let sessions = max(1, Int((multiplier * 4.0 * boost).rounded()))

                let inTok = Int(Double(tokens) * 0.14)
                let outTok = Int(Double(tokens) * 0.04)
                let cacheWriteTok = Int(Double(tokens) * 0.10)
                let cacheReadTok = max(0, tokens - inTok - outTok - cacheWriteTok)

                var modelMap: [String: Int] = [:]
                if let secondary = secondaryModel {
                    let primaryShare = Int(Double(tokens) * 0.65)
                    modelMap[primaryModel] = primaryShare
                    modelMap[secondary] = max(0, tokens - primaryShare)
                } else {
                    modelMap[primaryModel] = tokens
                }

                var projectMap: [String: Int] = [:]
                if !projectPaths.isEmpty {
                    let primaryPath = projectPaths[0]
                    if projectPaths.count > 1 && sessions >= 2 {
                        let secondaryIdx = 1 + (daysAgo % (projectPaths.count - 1))
                        let primarySessions = max(1, (sessions + 1) / 2)
                        let secondarySessions = max(0, sessions - primarySessions)
                        projectMap[primaryPath] = primarySessions
                        if secondarySessions > 0 {
                            projectMap[projectPaths[secondaryIdx]] = secondarySessions
                        }
                    } else {
                        projectMap[primaryPath] = sessions
                    }
                }

                points.append(DailyActivityPoint(
                    id: DailyActivityPoint.dateKey(for: day, calendar: calendar),
                    date: day,
                    provider: provider,
                    sessions: sessions,
                    tokens: tokens,
                    requests: sessions * 14,
                    inputTokens: inTok,
                    outputTokens: outTok,
                    cacheReadTokens: cacheReadTok,
                    cacheWriteTokens: cacheWriteTok,
                    modelTokens: modelMap,
                    projectSessions: projectMap
                ))
            }
            return points
        }

        switch provider {
        case .antigravity:
            let primary = UsageWindow(
                id: "gemini-5h-window",
                label: "5-Hour Session",
                usedPercent: 34.0,
                windowDurationSeconds: 18_000,
                resetsAt: now.addingTimeInterval(3 * 3_600 + 22 * 60)
            )
            let secondary = UsageWindow(
                id: "gemini-weekly",
                label: "7-Day Weekly",
                usedPercent: 28.0,
                windowDurationSeconds: 604_800,
                resetsAt: now.addingTimeInterval(4 * 86_400 + 5 * 3_600)
            )
            let daily = makeDenseSeries(
                provider: .antigravity,
                daysBack: 190,
                baseTokens: 320_000,
                seedOffset: 1,
                primaryModel: "Gemini 2.5 Pro",
                projectPaths: ["/Users/dev/runway-macos", "/Users/dev/atlas-web"]
            )
            return ProviderUsageSnapshot(
                provider: .antigravity,
                status: ProviderStatus.classify(usedPercent: primary.usedPercent),
                source: .liveCLI,
                planName: nil, // agy exposes no plan/tier
                accountIdentifier: "dev@antigravity.google",
                primaryWindow: primary,
                secondaryWindow: secondary,
                modelBreakdowns: [
                    ModelBreakdown(
                        id: "gemini-pro-5h",
                        name: "Gemini 2.5 Pro · 5h",
                        usedPercent: 34.0,
                        resetsAt: primary.resetsAt
                    ),
                    ModelBreakdown(
                        id: "partner-weekly",
                        name: "Claude & GPT Pool · 7d",
                        usedPercent: 18.0,
                        resetsAt: secondary.resetsAt
                    )
                ],
                localStats: LocalUsageStats(
                    sessionsToday: 5,
                    sessionsLast7Days: 29,
                    totalTokensToday: 412_000,
                    totalTokensLast7Days: 3_180_000,
                    inputTokensLast7Days: 2_310_000,
                    outputTokensLast7Days: 420_000,
                    cachedTokensLast7Days: 450_000,
                    lastActivityAt: now.addingTimeInterval(-4 * 60),
                    perModel: [
                        ModelBreakdown(
                            id: "gemini-2.5-pro",
                            name: "Gemini 2.5 Pro",
                            inputTokens: 2_310_000,
                            outputTokens: 420_000,
                            cachedTokens: 450_000,
                            requestCount: 164
                        )
                    ],
                    dailyActivity: daily,
                    topProjects: [
                        ProjectActivityStat(
                            name: "runway-macos",
                            path: "/Users/dev/runway-macos",
                            provider: .antigravity,
                            sessions: 14,
                            tokens: 1_920_000,
                            lastActiveAt: now.addingTimeInterval(-4 * 60)
                        ),
                        ProjectActivityStat(
                            name: "atlas-web",
                            path: "/Users/dev/atlas-web",
                            provider: .antigravity,
                            sessions: 8,
                            tokens: 940_000,
                            lastActiveAt: now.addingTimeInterval(-6 * 3_600)
                        )
                    ],
                    cacheWriteTokensLast7Days: 140_000,
                    totalInputTokensAllTime: 18_400_000,
                    totalOutputTokensAllTime: 3_600_000,
                    totalCacheReadTokensAllTime: 96_000_000,
                    totalCacheWriteTokensAllTime: 14_500_000,
                    totalSessionsAllTime: 192,
                    longestSessionSeconds: 3 * 3_600 + 15 * 60,
                    hourlyActivity: [10: 14, 11: 18, 14: 26, 15: 22, 16: 19]
                ),
                fetchedAt: now
            )

        case .codex:
            let primary = UsageWindow(
                id: "primary",
                label: "5-Hour Session",
                usedPercent: 78.0,
                windowDurationSeconds: 18_000,
                resetsAt: now.addingTimeInterval(1 * 3_600 + 48 * 60)
            )
            let secondary = UsageWindow(
                id: "secondary",
                label: "7-Day Weekly",
                usedPercent: 52.0,
                windowDurationSeconds: 604_800,
                resetsAt: now.addingTimeInterval(2 * 86_400 + 11 * 3_600)
            )
            let daily = makeDenseSeries(
                provider: .codex,
                daysBack: 190,
                baseTokens: 680_000,
                seedOffset: 2,
                primaryModel: "GPT-5 Codex",
                projectPaths: ["/Users/dev/runway-macos", "/Users/dev/core-api"]
            )
            return ProviderUsageSnapshot(
                provider: .codex,
                status: ProviderStatus.classify(usedPercent: primary.usedPercent),
                source: .liveAPI,
                planName: "Pro (5x)",
                accountIdentifier: "dev@openai.com",
                primaryWindow: primary,
                secondaryWindow: secondary,
                modelBreakdowns: [
                    ModelBreakdown(
                        id: "gpt-5-codex",
                        name: "GPT-5 Codex",
                        usedPercent: 78.0,
                        resetsAt: primary.resetsAt,
                        inputTokens: 1_840_000,
                        outputTokens: 390_000,
                        cachedTokens: 920_000,
                        reasoningTokens: 165_000
                    )
                ],
                extraCredits: ExtraCreditsInfo(
                    isEnabled: true,
                    isUnlimited: false,
                    balanceAmount: 14.50,
                    unitLabel: "USD"
                ),
                localStats: LocalUsageStats(
                    sessionsToday: 7,
                    sessionsLast7Days: 41,
                    totalTokensToday: 965_000,
                    totalTokensLast7Days: 6_420_000,
                    inputTokensLast7Days: 4_120_000,
                    outputTokensLast7Days: 880_000,
                    cachedTokensLast7Days: 1_420_000,
                    lastActivityAt: now.addingTimeInterval(-90),
                    perModel: [
                        ModelBreakdown(
                            id: "gpt-5-codex",
                            name: "GPT-5 Codex",
                            inputTokens: 4_120_000,
                            outputTokens: 880_000,
                            cachedTokens: 1_420_000,
                            reasoningTokens: 165_000,
                            requestCount: 284
                        )
                    ],
                    dailyActivity: daily,
                    topProjects: [
                        ProjectActivityStat(
                            name: "runway-macos",
                            path: "/Users/dev/runway-macos",
                            provider: .codex,
                            sessions: 16,
                            tokens: 2_860_000,
                            lastActiveAt: now.addingTimeInterval(-90)
                        ),
                        ProjectActivityStat(
                            name: "core-api",
                            path: "/Users/dev/core-api",
                            provider: .codex,
                            sessions: 12,
                            tokens: 2_140_000,
                            lastActiveAt: now.addingTimeInterval(-3 * 3_600)
                        )
                    ],
                    cacheWriteTokensLast7Days: 360_000,
                    totalInputTokensAllTime: 44_000_000,
                    totalOutputTokensAllTime: 9_800_000,
                    totalCacheReadTokensAllTime: 410_000_000,
                    totalCacheWriteTokensAllTime: 38_000_000,
                    totalSessionsAllTime: 348,
                    longestSessionSeconds: 6 * 3_600 + 40 * 60,
                    hourlyActivity: [11: 22, 13: 31, 14: 44, 15: 38, 17: 25]
                ),
                fetchedAt: now
            )

        case .claude:
            let primary = UsageWindow(
                id: "five_hour",
                label: "5-Hour Session",
                usedPercent: 92.0,
                windowDurationSeconds: 18_000,
                resetsAt: now.addingTimeInterval(42 * 60)
            )
            let secondary = UsageWindow(
                id: "seven_day",
                label: "7-Day Weekly",
                usedPercent: 68.0,
                windowDurationSeconds: 604_800,
                resetsAt: now.addingTimeInterval(3 * 86_400 + 6 * 3_600)
            )
            let daily = makeDenseSeries(
                provider: .claude,
                daysBack: 190,
                baseTokens: 1_240_000,
                seedOffset: 3,
                primaryModel: "Claude Opus 4",
                secondaryModel: "Claude Sonnet 4",
                projectPaths: ["/Users/dev/runway-macos", "/Users/dev/design-system", "/Users/dev/core-api"]
            )
            return ProviderUsageSnapshot(
                provider: .claude,
                status: ProviderStatus.classify(usedPercent: primary.usedPercent),
                source: .liveAPI,
                planName: "Max (20x)",
                accountIdentifier: "dev@anthropic.com",
                primaryWindow: primary,
                secondaryWindow: secondary,
                modelBreakdowns: [
                    ModelBreakdown(
                        id: "seven_day_opus",
                        name: "Opus · 7d",
                        usedPercent: 84.0,
                        resetsAt: secondary.resetsAt
                    ),
                    ModelBreakdown(
                        id: "seven_day_sonnet",
                        name: "Sonnet · 7d",
                        usedPercent: 51.0,
                        resetsAt: secondary.resetsAt
                    )
                ],
                extraCredits: ExtraCreditsInfo(
                    isEnabled: true,
                    isUnlimited: false,
                    usedAmount: 6.40,
                    limitAmount: 25.0,
                    utilizationPercent: 25.6,
                    unitLabel: "USD"
                ),
                localStats: LocalUsageStats(
                    sessionsToday: 9,
                    sessionsLast7Days: 54,
                    totalTokensToday: 1_480_000,
                    totalTokensLast7Days: 11_250_000,
                    inputTokensLast7Days: 6_900_000,
                    outputTokensLast7Days: 1_150_000,
                    cachedTokensLast7Days: 3_200_000,
                    lastActivityAt: now.addingTimeInterval(-35),
                    perModel: [
                        ModelBreakdown(
                            id: "claude-opus-4",
                            name: "Claude Opus 4",
                            inputTokens: 4_100_000,
                            outputTokens: 690_000,
                            cachedTokens: 2_100_000,
                            requestCount: 310
                        ),
                        ModelBreakdown(
                            id: "claude-sonnet-4",
                            name: "Claude Sonnet 4",
                            inputTokens: 2_800_000,
                            outputTokens: 460_000,
                            cachedTokens: 1_100_000,
                            requestCount: 412
                        )
                    ],
                    dailyActivity: daily,
                    topProjects: [
                        ProjectActivityStat(
                            name: "runway-macos",
                            path: "/Users/dev/runway-macos",
                            provider: .claude,
                            sessions: 21,
                            tokens: 4_650_000,
                            lastActiveAt: now.addingTimeInterval(-35)
                        ),
                        ProjectActivityStat(
                            name: "design-system",
                            path: "/Users/dev/design-system",
                            provider: .claude,
                            sessions: 14,
                            tokens: 3_120_000,
                            lastActiveAt: now.addingTimeInterval(-2 * 3_600)
                        ),
                        ProjectActivityStat(
                            name: "core-api",
                            path: "/Users/dev/core-api",
                            provider: .claude,
                            sessions: 11,
                            tokens: 2_380_000,
                            lastActiveAt: now.addingTimeInterval(-8 * 3_600)
                        )
                    ],
                    cacheWriteTokensLast7Days: 820_000,
                    totalInputTokensAllTime: 86_000_000,
                    totalOutputTokensAllTime: 24_000_000,
                    totalCacheReadTokensAllTime: 1_920_000_000,
                    totalCacheWriteTokensAllTime: 165_000_000,
                    totalSessionsAllTime: 814,
                    longestSessionSeconds: 4 * 86_400 + 6 * 3_600 + 22 * 60,
                    hourlyActivity: [10: 36, 13: 54, 14: 82, 15: 68, 16: 49, 21: 31]
                ),
                fetchedAt: now
            )
        }
    }
}

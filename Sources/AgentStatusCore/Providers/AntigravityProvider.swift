import Foundation
import SQLite3

/// Live CLI (`agy usage --json` with legacy `agy -p "/usage" --output-format json` fallback)
/// and local brain session/transcript usage provider for Google Antigravity (AGY).
public final class AntigravityProvider: UsageProvider {
    public let id: ProviderID = .antigravity

    private let processRunner: any ProcessRunning
    private let fileSystem: any FileSystemReading
    private let cliResolver: CLIPathResolver
    private let overrideCLIPath: String?
    private let overrideCLIPathProvider: (@Sendable () -> String?)?
    private let homeDirectory: URL
    private let cliTimeout: TimeInterval
    private let bootMetadataCache = BootMetadataCache()

    private static let maxBrainDirectories = 300
    private static let maxTranscriptFilesToParse = 300
    private static let maxTranscriptHeadBytes = 16_384
    private static let maxBootLogTailBytes = 131_072
    private static let maxTopProjects = 10
    private static let historyLookbackDays: TimeInterval = 180 * 86_400
    private static let maxPlausibleSessionSeconds: TimeInterval = 30 * 86_400

    private struct BootMetadata: Sendable, Equatable {
        let planName: String?
        let accountIdentifier: String?
    }

    /// Thread-safe once-per-boot cache for static subscription tier & account metadata.
    private final class BootMetadataCache: @unchecked Sendable {
        private let lock = NSLock()
        private var hasProbedLocalFiles = false
        private var cached = BootMetadata(planName: nil, accountIdentifier: nil)

        func snapshot() -> (hasProbedLocalFiles: Bool, metadata: BootMetadata) {
            lock.withLock { (hasProbedLocalFiles, cached) }
        }

        func storeLocalProbeResult(_ metadata: BootMetadata) {
            lock.withLock {
                hasProbedLocalFiles = true
                cached = BootMetadata(
                    planName: cached.planName ?? metadata.planName,
                    accountIdentifier: cached.accountIdentifier ?? metadata.accountIdentifier
                )
            }
        }

        func mergeCLIResult(planName: String?, accountIdentifier: String?) -> BootMetadata {
            lock.withLock {
                if let planName, !planName.isEmpty {
                    cached = BootMetadata(planName: planName, accountIdentifier: cached.accountIdentifier)
                }
                if let accountIdentifier, !accountIdentifier.isEmpty {
                    cached = BootMetadata(planName: cached.planName, accountIdentifier: accountIdentifier)
                }
                return cached
            }
        }
    }

    public init(
        processRunner: any ProcessRunning = FoundationProcessRunner(),
        fileSystem: any FileSystemReading = LocalFileSystemReader(),
        cliResolver: CLIPathResolver? = nil,
        overrideCLIPath: String? = nil,
        overrideCLIPathProvider: (@Sendable () -> String?)? = nil,
        homeDirectory: URL? = nil,
        cliTimeout: TimeInterval = 8.0
    ) {
        self.processRunner = processRunner
        self.fileSystem = fileSystem
        self.cliResolver = cliResolver ?? CLIPathResolver(fileSystem: fileSystem)
        self.overrideCLIPath = overrideCLIPath
        self.overrideCLIPathProvider = overrideCLIPathProvider
        self.homeDirectory = homeDirectory ?? fileSystem.homeDirectory
        self.cliTimeout = cliTimeout
    }

    public func fetchSnapshot(now: Date) async -> ProviderUsageSnapshot {
        let localInspection = inspectLocalState(now: now)
        let localStats = localInspection.stats
        let effectiveOverridePath: String? = {
            if let dynamic = overrideCLIPathProvider?()?.trimmingCharacters(in: .whitespacesAndNewlines),
               !dynamic.isEmpty {
                return dynamic
            }
            return overrideCLIPath
        }()

        guard let agyURL = cliResolver.resolve(executableName: "agy", overridePath: effectiveOverridePath) else {
            let detail = localInspection.hasCLISettings
                ? "agy CLI not found in PATH (CLI settings detected). Set custom path in Settings."
                : "Install agy CLI or set a custom path in Settings."
            return ProviderUsageSnapshot(
                provider: .antigravity,
                status: .unavailable(reason: "Install agy CLI"),
                source: localStats != nil ? .localLogs : .none,
                localStats: localStats,
                fetchedAt: now,
                statusMessage: detail
            )
        }

        // Primary official command: `agy usage --json`
        let primaryResult = await executeCLI(executableURL: agyURL, arguments: ["usage", "--json"])
        switch primaryResult {
        case .parsed(let payload):
            return buildLiveSnapshot(from: payload, localStats: localStats, now: now)

        case .unauthenticated(let message):
            return ProviderUsageSnapshot(
                provider: .antigravity,
                status: .unauthenticated(hint: ProviderID.antigravity.signInHint),
                source: localStats != nil ? .localLogs : .none,
                localStats: localStats,
                fetchedAt: now,
                statusMessage: message
            )

        case .failed(let primaryReason, let shouldTryLegacyFallback):
            if shouldTryLegacyFallback {
                let fallbackResult = await executeCLI(
                    executableURL: agyURL,
                    arguments: ["-p", "/usage", "--output-format", "json"]
                )
                switch fallbackResult {
                case .parsed(let payload):
                    return buildLiveSnapshot(from: payload, localStats: localStats, now: now)
                case .unauthenticated(let message):
                    return ProviderUsageSnapshot(
                        provider: .antigravity,
                        status: .unauthenticated(hint: ProviderID.antigravity.signInHint),
                        source: localStats != nil ? .localLogs : .none,
                        localStats: localStats,
                        fetchedAt: now,
                        statusMessage: message
                    )
                case .failed(let fallbackReason, _):
                    return makeFailureSnapshot(reason: fallbackReason, localStats: localStats, now: now)
                }
            }
            return makeFailureSnapshot(reason: primaryReason, localStats: localStats, now: now)
        }
    }

    // MARK: - CLI Execution

    private enum CLIExecutionResult {
        case parsed(ParsedCLIResponse)
        case unauthenticated(String)
        case failed(reason: String, shouldTryLegacyFallback: Bool)
    }

    private func executeCLI(executableURL: URL, arguments: [String]) async -> CLIExecutionResult {
        let output: ProcessOutput
        do {
            output = try await processRunner.run(
                executableURL: executableURL,
                arguments: arguments,
                timeout: cliTimeout
            )
        } catch let error as ProcessRunnerError {
            switch error {
            case .timedOut:
                return .failed(reason: "agy CLI timed out", shouldTryLegacyFallback: false)
            case .executableNotFound:
                return .failed(reason: "Install agy CLI", shouldTryLegacyFallback: false)
            case .launchFailed(let message):
                return .failed(reason: "Failed to run agy CLI: \(message)", shouldTryLegacyFallback: false)
            }
        } catch {
            return .failed(reason: "Failed to run agy CLI: \(error.localizedDescription)", shouldTryLegacyFallback: false)
        }

        // Parse first: agy logs a transient "not logged into Antigravity" on every startup before OAuth loads.
        if let parsed = Self.parseUsageJSON(data: output.stdout), !parsed.buckets.isEmpty {
            return .parsed(parsed)
        }

        let combinedText = "\(output.stderrString)\n\(output.stdoutString)"
        if Self.looksUnauthenticated(combinedText) {
            return .unauthenticated(ProviderID.antigravity.signInHint)
        }

        if output.exitCode != 0 {
            let trimmedError = output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = trimmedError.isEmpty
                ? "agy CLI exited with status \(output.exitCode)"
                : trimmedError
            return .failed(reason: reason, shouldTryLegacyFallback: true)
        }

        return .failed(reason: "Unable to parse agy usage output", shouldTryLegacyFallback: true)
    }

    private func makeFailureSnapshot(
        reason: String,
        localStats: LocalUsageStats?,
        now: Date
    ) -> ProviderUsageSnapshot {
        ProviderUsageSnapshot(
            provider: .antigravity,
            status: .unavailable(reason: reason),
            source: localStats != nil ? .localLogs : .none,
            localStats: localStats,
            fetchedAt: now,
            statusMessage: reason
        )
    }

    private static func looksUnauthenticated(_ text: String) -> Bool {
        let lower = text.lowercased()
        let directMarkers = [
            "not logged in",
            "unauthenticated",
            "unauthorized",
            "login required",
            "authentication required",
            "please authenticate",
            "please sign in",
            "run `agy` to sign in",
            "run agy to sign in",
            "no credentials",
            "invalid_grant",
            "token expired",
            "session expired"
        ]
        if directMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        return lower.contains("auth") && (lower.contains("required") || lower.contains("expired") || lower.contains("sign in"))
    }

    // MARK: - Snapshot Mapping

    private func buildLiveSnapshot(
        from response: ParsedCLIResponse,
        localStats: LocalUsageStats?,
        now: Date
    ) -> ProviderUsageSnapshot {
        let buckets = response.buckets
        let primaryBucket = Self.selectPrimaryBucket(from: buckets)
        let secondaryBucket = Self.selectSecondaryBucket(from: buckets, excluding: primaryBucket)

        let primaryWindow = primaryBucket.map { Self.makeUsageWindow(from: $0, role: .primary) }
        let secondaryWindow = secondaryBucket.map { Self.makeUsageWindow(from: $0, role: .secondary) }

        let breakdowns: [ModelBreakdown] = buckets.map { bucket in
            ModelBreakdown(
                id: bucket.id,
                name: bucket.breakdownName,
                usedPercent: bucket.usedPercent,
                resetsAt: bucket.resetsAt
            )
        }

        let headlineUsed = ProviderUsageSnapshot.mostConstrainedPercent(primaryWindow, secondaryWindow)
        let limitReached = (primaryWindow?.isLimitReached ?? false) || (secondaryWindow?.isLimitReached ?? false)
        let status = ProviderStatus.classify(usedPercent: headlineUsed, isLimitReached: limitReached)

        let resolvedMetadata = resolveBootCachedMetadata(
            cliPlanName: response.planName,
            cliAccountIdentifier: response.accountIdentifier
        )

        return ProviderUsageSnapshot(
            provider: .antigravity,
            status: status,
            source: .liveCLI,
            planName: resolvedMetadata.planName,
            accountIdentifier: resolvedMetadata.accountIdentifier,
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            modelBreakdowns: breakdowns,
            extraCredits: nil,
            localStats: localStats,
            fetchedAt: now
        )
    }

    // MARK: - Boot-Cached Plan/Tier Resolution (Once Per Session)

    private func resolveBootCachedMetadata(
        cliPlanName: String?,
        cliAccountIdentifier: String?
    ) -> BootMetadata {
        let normalizedCLIPlan = cliPlanName.flatMap { Self.normalizePlanName($0) }
        var merged = bootMetadataCache.mergeCLIResult(
            planName: normalizedCLIPlan,
            accountIdentifier: cliAccountIdentifier
        )

        if merged.planName != nil && merged.accountIdentifier != nil {
            return merged
        }

        let state = bootMetadataCache.snapshot()
        guard !state.hasProbedLocalFiles else {
            return state.metadata
        }

        let probed = probeLocalAccountMetadata()
        bootMetadataCache.storeLocalProbeResult(probed)
        merged = bootMetadataCache.snapshot().metadata
        return merged
    }

    private func probeLocalAccountMetadata() -> BootMetadata {
        var foundPlan: String?
        var foundAccount: String?

        // 1. Check user settings files (`~/.gemini/antigravity-cli/settings.json`, `~/.gemini/antigravity/settings.json`)
        let settingsCandidates = [
            homeDirectory
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("antigravity-cli", isDirectory: true)
                .appendingPathComponent("settings.json", isDirectory: false),
            homeDirectory
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("antigravity", isDirectory: true)
                .appendingPathComponent("settings.json", isDirectory: false)
        ]

        for url in settingsCandidates where fileSystem.fileExists(at: url) {
            if let data = try? fileSystem.readData(at: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if foundPlan == nil, let raw = Self.extractPlanString(from: obj) {
                    foundPlan = Self.normalizePlanName(raw)
                }
                if foundAccount == nil {
                    foundAccount = Self.firstNonEmptyString(
                        obj["email"],
                        obj["account"],
                        obj["account_email"],
                        obj["accountEmail"]
                    )
                }
            }
        }

        // 2. Check Antigravity desktop `language_server.log` and newest CLI log for `SetUserTier` / `applyAuthResult`
        if foundPlan == nil || foundAccount == nil {
            var logCandidates: [URL] = [
                homeDirectory
                    .appendingPathComponent("Library", isDirectory: true)
                    .appendingPathComponent("Logs", isDirectory: true)
                    .appendingPathComponent("Antigravity", isDirectory: true)
                    .appendingPathComponent("language_server.log", isDirectory: false)
            ]

            let cliLogDir = homeDirectory
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("antigravity-cli", isDirectory: true)
                .appendingPathComponent("log", isDirectory: true)
            let recentCLILogs = fileSystem.listFiles(
                under: cliLogDir,
                matchingExtension: "log",
                modifiedSince: nil,
                maxFiles: 2
            )
            logCandidates.append(contentsOf: recentCLILogs)

            for logURL in logCandidates where fileSystem.fileExists(at: logURL) {
                guard let rawData = try? fileSystem.readData(at: logURL), !rawData.isEmpty else {
                    continue
                }
                let tail = rawData.count > Self.maxBootLogTailBytes
                    ? rawData.suffix(Self.maxBootLogTailBytes)
                    : rawData
                let parsed = Self.parseLogAccountMetadata(data: tail)
                if foundPlan == nil { foundPlan = parsed.planName }
                if foundAccount == nil { foundAccount = parsed.accountIdentifier }
                if foundPlan != nil && foundAccount != nil {
                    break
                }
            }
        }

        return BootMetadata(planName: foundPlan, accountIdentifier: foundAccount)
    }

    private static func parseLogAccountMetadata(data: Data) -> BootMetadata {
        let text = String(decoding: data, as: UTF8.self)
        var foundPlan: String?
        var foundAccount: String?

        // Scan newest lines first so the latest auth/tier event wins.
        for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
            let line = String(rawLine)

            if foundPlan == nil, line.contains("SetUserTier") {
                let displayName = extractQuotedField(named: "tierDisplayName", in: line)
                let userTier = extractQuotedField(named: "userTier", in: line)
                if let candidate = firstNonEmptyString(displayName, userTier),
                   let normalized = normalizePlanName(candidate) {
                    foundPlan = normalized
                }
            }

            if foundAccount == nil, let range = line.range(of: "applyAuthResult: email=") {
                let remainder = line[range.upperBound...]
                let email = remainder.prefix(while: { $0 != "," && $0 != " " && $0 != "\t" })
                let trimmed = String(email).trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, trimmed.contains("@") {
                    foundAccount = trimmed
                }
            }

            if foundPlan != nil && foundAccount != nil {
                break
            }
        }

        return BootMetadata(planName: foundPlan, accountIdentifier: foundAccount)
    }

    private static func extractQuotedField(named fieldName: String, in line: String) -> String? {
        guard let markerRange = line.range(of: "\(fieldName): \"") else { return nil }
        let afterOpenQuote = line[markerRange.upperBound...]
        guard let closeQuote = afterOpenQuote.firstIndex(of: "\"") else { return nil }
        let value = String(afterOpenQuote[..<closeQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func normalizePlanName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        let compact = lower
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        if compact.contains("ultra") {
            if compact.contains("20x") { return "AI Ultra (20x)" }
            if compact.contains("5x") { return "AI Ultra (5x)" }
            return "AI Ultra"
        }

        if compact == "g1 pro tier" || compact == "google ai pro" || compact == "ai pro" || compact == "pro" {
            return "AI Pro"
        }

        if compact.contains("enterprise") {
            return "Enterprise"
        }
        if compact.contains("team") || compact.contains("business") {
            return "Team"
        }
        if compact == "g1 standard tier" || compact == "g1 free tier" || compact == "free" || compact == "free tier" || compact == "starter" || compact == "standard" {
            return "Free"
        }

        return trimmed
    }

    private static func extractPlanString(from container: [String: Any]) -> String? {
        // Prefer `userTier` / `user_tier` over legacy `planStatus.planInfo` (which can misreport Ultra as Pro).
        for tierKey in ["userTier", "user_tier"] {
            if let tierDict = container[tierKey] as? [String: Any],
               let value = firstNonEmptyString(
                   tierDict["name"],
                   tierDict["displayName"],
                   tierDict["display_name"],
                   tierDict["id"],
                   tierDict["tier"]
               ) {
                return value
            }
            if let tierStr = container[tierKey] as? String,
               !tierStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return tierStr
            }
        }

        if let direct = firstNonEmptyString(
            container["subscription_tier"],
            container["subscriptionTier"],
            container["tier_display_name"],
            container["tierDisplayName"],
            container["plan"],
            container["plan_name"],
            container["planName"],
            container["tier"]
        ) {
            return direct
        }

        if let planStatus = (container["planStatus"] ?? container["plan_status"]) as? [String: Any] {
            if let planInfo = (planStatus["planInfo"] ?? planStatus["plan_info"]) as? [String: Any],
               let infoName = firstNonEmptyString(planInfo["planName"], planInfo["plan_name"], planInfo["tier"]) {
                return infoName
            }
            if let statusName = firstNonEmptyString(planStatus["planName"], planStatus["plan_name"], planStatus["tier"]) {
                return statusName
            }
        }

        return nil
    }

    private enum WindowRole {
        case primary
        case secondary
    }

    private static func selectPrimaryBucket(from buckets: [ParsedBucket]) -> ParsedBucket? {
        guard !buckets.isEmpty else { return nil }

        let primaryGroupShortTerm = buckets.filter { $0.isPrimaryGroup && $0.isShortTerm }
        if let chosen = mostConstrained(in: primaryGroupShortTerm) {
            return chosen
        }

        let anyShortTerm = buckets.filter { $0.isShortTerm }
        if let chosen = mostConstrained(in: anyShortTerm) {
            return chosen
        }

        let primaryGroupAll = buckets.filter { $0.isPrimaryGroup }
        if let chosen = mostConstrained(in: primaryGroupAll) {
            return chosen
        }

        return mostConstrained(in: buckets)
    }

    private static func selectSecondaryBucket(
        from buckets: [ParsedBucket],
        excluding primary: ParsedBucket?
    ) -> ParsedBucket? {
        let remaining = buckets.filter { candidate in
            guard let primary else { return true }
            return candidate.sequenceIndex != primary.sequenceIndex
        }
        guard !remaining.isEmpty else { return nil }

        let primaryGroupWeekly = remaining.filter { $0.isPrimaryGroup && $0.isWeekly }
        if let chosen = mostConstrained(in: primaryGroupWeekly) {
            return chosen
        }

        let anyWeekly = remaining.filter { $0.isWeekly }
        if let chosen = mostConstrained(in: anyWeekly) {
            return chosen
        }

        if let primary {
            let distinctGroup = remaining.filter { $0.groupName != primary.groupName }
            if let chosen = mostConstrained(in: distinctGroup) {
                return chosen
            }
        }

        return mostConstrained(in: remaining)
    }

    private static func mostConstrained(in buckets: [ParsedBucket]) -> ParsedBucket? {
        buckets.max { lhs, rhs in
            if lhs.usedPercent != rhs.usedPercent {
                return lhs.usedPercent < rhs.usedPercent
            }
            // Prefer earlier bucket on tie.
            return lhs.sequenceIndex > rhs.sequenceIndex
        }
    }

    private static func makeUsageWindow(from bucket: ParsedBucket, role: WindowRole) -> UsageWindow {
        let label: String
        if bucket.durationSeconds == 18_000 || bucket.normalizedWindowTag == "5h" {
            label = "5-Hour Session"
        } else if bucket.durationSeconds == 604_800 || bucket.normalizedWindowTag == "7d" {
            label = bucket.isPrimaryGroup ? "7-Day Weekly" : "\(bucket.groupName) · 7d"
        } else if let explicit = bucket.explicitLabel, !explicit.isEmpty {
            label = explicit
        } else if let tag = bucket.normalizedWindowTag {
            label = "\(bucket.groupName) · \(tag)"
        } else {
            label = role == .primary ? "Active Quota" : bucket.groupName
        }

        return UsageWindow(
            id: bucket.id,
            label: label,
            usedPercent: bucket.usedPercent,
            windowDurationSeconds: bucket.durationSeconds,
            resetsAt: bucket.resetsAt,
            isLimitReached: bucket.isLimitReached
        )
    }

    // MARK: - JSON Parsing (Wrapped, Top-Level, NDJSON)

    private struct ParsedCLIResponse {
        let planName: String?
        let accountIdentifier: String?
        let buckets: [ParsedBucket]
    }

    private struct ParsedBucket {
        let sequenceIndex: Int
        let id: String
        let groupName: String
        let explicitLabel: String?
        let normalizedWindowTag: String?
        let durationSeconds: Int?
        let isShortTerm: Bool
        let isWeekly: Bool
        let isPrimaryGroup: Bool
        let usedPercent: Double
        let resetsAt: Date?
        let isLimitReached: Bool

        var breakdownName: String {
            if let tag = normalizedWindowTag,
               !groupName.lowercased().contains(tag.lowercased()) {
                return "\(groupName) · \(tag)"
            }
            if let explicitLabel, !explicitLabel.isEmpty, explicitLabel != groupName {
                return "\(groupName) · \(explicitLabel)"
            }
            return groupName
        }
    }

    private static func parseUsageJSON(data: Data) -> ParsedCLIResponse? {
        guard !data.isEmpty else { return nil }

        // 1. Direct single JSON object
        if let response = decodeSingleJSONObject(from: data) {
            return response
        }

        let text = String(decoding: data, as: UTF8.self)

        // 2. NDJSON / stream-json: scan lines in reverse for last valid JSON object containing groups
        let lines = text.split(whereSeparator: \.isNewline)
        for line in lines.reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{") else { continue }
            if let response = decodeSingleJSONObject(from: Data(trimmed.utf8)) {
                return response
            }
        }

        // 3. Multi-line JSON wrapped in non-JSON log chatter
        if let firstBrace = text.firstIndex(of: "{"),
           let lastBrace = text.lastIndex(of: "}"),
           firstBrace < lastBrace {
            let slice = String(text[firstBrace...lastBrace])
            if let response = decodeSingleJSONObject(from: Data(slice.utf8)) {
                return response
            }
        }

        return nil
    }

    private static func decodeSingleJSONObject(from data: Data) -> ParsedCLIResponse? {
        guard let rawObject = try? JSONSerialization.jsonObject(with: data),
              let root = rawObject as? [String: Any] else {
            return nil
        }

        // Locate container holding `groups`
        let commandDict = root["command"] as? [String: Any]
        let commandData = commandDict?["data"] as? [String: Any]
        let topData = root["data"] as? [String: Any]

        let dataContainer: [String: Any]
        let rawGroups: [[String: Any]]

        if let groups = commandData?["groups"] as? [[String: Any]] {
            dataContainer = commandData ?? root
            rawGroups = groups
        } else if let groups = topData?["groups"] as? [[String: Any]] {
            dataContainer = topData ?? root
            rawGroups = groups
        } else if let groups = root["groups"] as? [[String: Any]] {
            dataContainer = root
            rawGroups = groups
        } else {
            return nil
        }

        let rawPlanName = extractPlanString(from: dataContainer)
            ?? extractPlanString(from: root)
        let planName = rawPlanName.flatMap { normalizePlanName($0) }

        let accountIdentifier = firstNonEmptyString(
            dataContainer["email"],
            dataContainer["account"],
            dataContainer["account_email"],
            root["email"],
            root["account"]
        )

        var parsedBuckets: [ParsedBucket] = []
        var sequence = 0

        for (groupIndex, group) in rawGroups.enumerated() {
            let groupName = firstNonEmptyString(group["name"], group["label"], group["id"]) ?? "Antigravity Pool \(groupIndex + 1)"
            let lowerGroup = groupName.lowercased()
            let isPrimaryGroup = lowerGroup.contains("gemini") || groupIndex == 0

            guard let rawBuckets = group["buckets"] as? [[String: Any]] else { continue }
            for (bucketIndex, bucket) in rawBuckets.enumerated() {
                guard let usedPercent = extractUsedPercent(from: bucket) else { continue }

                let bucketID = firstNonEmptyString(bucket["id"]) ?? "\(groupName.lowercased().replacingOccurrences(of: " ", with: "-"))-\(bucketIndex)"
                let explicitLabel = firstNonEmptyString(bucket["label"], bucket["name"])
                let rawWindow = firstNonEmptyString(bucket["window"], bucket["window_type"], bucket["period"])

                let durationSeconds = extractWindowDurationSeconds(
                    bucket: bucket,
                    rawWindow: rawWindow,
                    id: bucketID,
                    label: explicitLabel
                )
                let normalizedTag = normalizeWindowTag(
                    rawWindow: rawWindow,
                    durationSeconds: durationSeconds,
                    id: bucketID,
                    label: explicitLabel
                )

                let isWeekly = durationSeconds == 604_800
                    || normalizedTag == "7d"
                    || bucketID.lowercased().contains("week")
                    || (rawWindow?.lowercased().contains("week") ?? false)

                let isShortTerm: Bool
                if isWeekly {
                    isShortTerm = false
                } else if let durationSeconds {
                    isShortTerm = durationSeconds <= 86_400
                } else {
                    let hint = "\(rawWindow ?? "") \(bucketID) \(explicitLabel ?? "")".lowercased()
                    isShortTerm = hint.contains("5h") || hint.contains("hour") || hint.contains("session") || hint.contains("short")
                }

                let resetsAt = parseSanitizedDate(
                    bucket["reset_time"]
                        ?? bucket["resetTime"]
                        ?? bucket["resets_at"]
                        ?? bucket["resetsAt"]
                )

                let explicitLimitReached = (bucket["limit_reached"] as? Bool)
                    ?? (bucket["is_limit_reached"] as? Bool)
                    ?? false
                let isLimitReached = explicitLimitReached || usedPercent >= 100.0

                parsedBuckets.append(
                    ParsedBucket(
                        sequenceIndex: sequence,
                        id: bucketID,
                        groupName: groupName,
                        explicitLabel: explicitLabel,
                        normalizedWindowTag: normalizedTag,
                        durationSeconds: durationSeconds,
                        isShortTerm: isShortTerm,
                        isWeekly: isWeekly,
                        isPrimaryGroup: isPrimaryGroup,
                        usedPercent: usedPercent,
                        resetsAt: resetsAt,
                        isLimitReached: isLimitReached
                    )
                )
                sequence += 1
            }
        }

        return ParsedCLIResponse(
            planName: planName,
            accountIdentifier: accountIdentifier,
            buckets: parsedBuckets
        )
    }

    private static func extractUsedPercent(from bucket: [String: Any]) -> Double? {
        if let remainingFraction = doubleValue(bucket["remaining_fraction"] ?? bucket["remainingFraction"]) {
            return clampPercent((1.0 - remainingFraction) * 100.0)
        }
        if let usedFraction = doubleValue(bucket["used_fraction"] ?? bucket["usedFraction"]) {
            return clampPercent(usedFraction * 100.0)
        }
        if let usedPercent = doubleValue(bucket["used_percent"] ?? bucket["usedPercent"] ?? bucket["utilization"]) {
            return clampPercent(usedPercent)
        }
        if let remainingPercent = doubleValue(bucket["remaining_percent"] ?? bucket["remainingPercent"]) {
            return clampPercent(100.0 - remainingPercent)
        }
        return nil
    }

    private static func clampPercent(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return max(0.0, min(100.0, value))
    }

    private static func extractWindowDurationSeconds(
        bucket: [String: Any],
        rawWindow: String?,
        id: String,
        label: String?
    ) -> Int? {
        if let seconds = intValue(bucket["window_seconds"] ?? bucket["limit_window_seconds"] ?? bucket["duration_seconds"]),
           seconds > 0 {
            return seconds
        }
        if let minutes = intValue(bucket["window_minutes"]), minutes > 0 {
            return minutes * 60
        }

        let combined = "\(rawWindow ?? "") \(id) \(label ?? "")".lowercased()
        if combined.contains("5h") || combined.contains("5_hour") || combined.contains("five_hour") {
            return 18_000
        }
        if combined.contains("7d") || combined.contains("weekly") || combined.contains("seven_day") || combined.contains("week") {
            return 604_800
        }
        if combined.contains("24h") || combined.contains("1d") || combined.contains("daily") {
            return 86_400
        }
        return nil
    }

    private static func normalizeWindowTag(
        rawWindow: String?,
        durationSeconds: Int?,
        id: String,
        label: String?
    ) -> String? {
        if let rawWindow {
            let trimmed = rawWindow.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let lower = trimmed.lowercased()
                if lower == "weekly" || lower == "7_days" || lower == "7days" { return "7d" }
                if lower == "5_hours" || lower == "5hours" { return "5h" }
                return trimmed
            }
        }
        if let durationSeconds {
            if durationSeconds == 18_000 { return "5h" }
            if durationSeconds == 604_800 { return "7d" }
            if durationSeconds == 86_400 { return "24h" }
            if durationSeconds % 3_600 == 0 { return "\(durationSeconds / 3_600)h" }
        }
        let hint = "\(id) \(label ?? "")".lowercased()
        if hint.contains("5h") { return "5h" }
        if hint.contains("7d") || hint.contains("week") { return "7d" }
        return nil
    }

    private static func parseSanitizedDate(_ raw: Any?) -> Date? {
        guard let raw else { return nil }
        let parsed: Date?
        if let string = raw as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            parsed = parseISO8601(trimmed)
        } else if let number = doubleValue(raw) {
            let seconds = number > 1_000_000_000_000 ? number / 1_000.0 : number
            parsed = Date(timeIntervalSince1970: seconds)
        } else {
            parsed = nil
        }

        // Guard 1970 epoch sentinel (e.g. "1970-01-01T00:00:00Z" on unused buckets)
        guard let date = parsed, date.timeIntervalSince1970 > 0 else {
            return nil
        }
        return date
    }

    private static func parseISO8601(_ string: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) {
            return date
        }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }

    private static func firstNonEmptyString(_ values: Any?...) -> String? {
        for value in values {
            if let str = value as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        switch raw {
        case let d as Double: return d
        case let i as Int: return Double(i)
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    private static func intValue(_ raw: Any?) -> Int? {
        switch raw {
        case let i as Int: return i
        case let d as Double: return Int(d)
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    // MARK: - Local Brain & Settings Inspection

    private struct LocalInspection {
        let stats: LocalUsageStats?
        let hasCLISettings: Bool
    }

    private struct ModelTokenTotals {
        var input: Int = 0
        var output: Int = 0
        var cached: Int = 0
        var reasoning: Int = 0
        var requests: Int = 0
    }

    private struct DayBucket {
        let date: Date
        var sessions: Int = 0
        var tokens: Int = 0
        var requests: Int = 0
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var cacheReadTokens: Int = 0
        var cacheWriteTokens: Int = 0
        var modelTokens: [String: Int] = [:]
        var projectSessions: [String: Int] = [:]
    }

    private struct ProjectAccumulator {
        let name: String
        let path: String
        var sessions: Int = 0
        var tokens: Int = 0
        var lastActiveAt: Date?
    }

    private func inspectLocalState(now: Date) -> LocalInspection {
        let settingsURL = homeDirectory
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity-cli", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
        let hasCLISettings = fileSystem.fileExists(at: settingsURL)

        // Desktop app and `agy` CLI keep separate (disjoint) conversation stores.
        let geminiDir = homeDirectory.appendingPathComponent(".gemini", isDirectory: true)
        let brainDirs = ["antigravity", "antigravity-cli"].map {
            geminiDir
                .appendingPathComponent($0, isDirectory: true)
                .appendingPathComponent("brain", isDirectory: true)
        }

        let sevenDaysAgo = now.addingTimeInterval(-7 * 86_400)
        let historyCutoff = now.addingTimeInterval(-Self.historyLookbackDays)
        let recentDirs = brainDirs
            .flatMap {
                fileSystem.listDirectories(
                    under: $0,
                    modifiedSince: historyCutoff,
                    maxDirectories: Self.maxBrainDirectories
                )
            }
            .map { ($0, fileSystem.modificationDate(at: $0) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
            .prefix(Self.maxBrainDirectories)
            .map(\.0)

        // Conversation IDs are UUIDs, disjoint across the two stores, so one merged map is safe.
        let workspaceByConversation = brainDirs.reduce(into: [String: String]()) { map, brain in
            let db = brain.deletingLastPathComponent().appendingPathComponent("conversation_summaries.db")
            map.merge(Self.loadWorkspaceURIs(databaseURL: db)) { current, _ in current }
        }

        guard !recentDirs.isEmpty else {
            return LocalInspection(stats: nil, hasCLISettings: hasCLISettings)
        }

        let calendar = Calendar.current
        var sessionsToday = 0
        var sessionsLast7Days = 0
        var sessionsAllTime = 0
        var totalTokensToday = 0
        var totalTokensLast7Days = 0
        var inputTokensLast7Days = 0
        var outputTokensLast7Days = 0
        var cachedTokensLast7Days = 0
        var cacheWriteTokensLast7Days = 0
        var inputTokensAllTime = 0
        var outputTokensAllTime = 0
        var cacheReadTokensAllTime = 0
        var cacheWriteTokensAllTime = 0
        var longestSessionSeconds: TimeInterval = 0
        var hourlyActivity: [Int: Int] = [:]
        var lastActivityAt: Date?
        var perModelTotals: [String: ModelTokenTotals] = [:]
        var dailyBuckets: [String: DayBucket] = [:]
        var projectTotals: [String: ProjectAccumulator] = [:]

        for (index, convDir) in recentDirs.enumerated() {
            let dirMod = fileSystem.modificationDate(at: convDir)
            let transcriptURL = convDir
                .appendingPathComponent(".system_generated", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
                .appendingPathComponent("transcript.jsonl", isDirectory: false)

            let transcriptMod = fileSystem.fileExists(at: transcriptURL)
                ? fileSystem.modificationDate(at: transcriptURL)
                : nil

            let activityDate = [dirMod, transcriptMod].compactMap { $0 }.max()
            guard let activityDate, activityDate >= historyCutoff else {
                continue
            }

            sessionsAllTime += 1
            if activityDate >= sevenDaysAgo {
                sessionsLast7Days += 1
            }
            if calendar.isDate(activityDate, inSameDayAs: now) {
                sessionsToday += 1
            }

            if let existing = lastActivityAt {
                if activityDate > existing {
                    lastActivityAt = activityDate
                }
            } else {
                lastActivityAt = activityDate
            }

            let sessionDayStart = calendar.startOfDay(for: activityDate)
            let sessionDayKey = DailyActivityPoint.dateKey(for: sessionDayStart, calendar: calendar)
            var sessionDayBucket = dailyBuckets[sessionDayKey] ?? DayBucket(date: sessionDayStart)
            sessionDayBucket.sessions += 1
            dailyBuckets[sessionDayKey] = sessionDayBucket

            var conversationTokens = 0
            var detectedProjectPath = workspaceByConversation[convDir.lastPathComponent]
                .flatMap { Self.normalizeProjectPath($0, homeDirectory: homeDirectory) }
            var recordedTranscriptHours = false
            var sessionDuration: TimeInterval?

            // Bounded scan of recent transcript.jsonl files for activity, tokens, models, duration, hours, and project attribution.
            if index < Self.maxTranscriptFilesToParse,
               fileSystem.fileExists(at: transcriptURL),
               let rawData = try? fileSystem.readData(at: transcriptURL),
               !rawData.isEmpty {
                let headSlice = rawData.count > Self.maxTranscriptHeadBytes
                    ? rawData.prefix(Self.maxTranscriptHeadBytes)
                    : rawData
                if detectedProjectPath == nil {
                    detectedProjectPath = Self.extractProjectPath(from: headSlice, homeDirectory: homeDirectory)
                }

                // Whole file: token-bearing steps are spread throughout, and real transcripts run to several MB.
                let parsed = Self.parseTranscriptTokens(
                    data: rawData,
                    fallbackDate: activityDate,
                    now: now,
                    sevenDaysAgo: sevenDaysAgo,
                    historyCutoff: historyCutoff,
                    calendar: calendar
                )
                totalTokensToday += parsed.tokensToday
                totalTokensLast7Days += parsed.tokensLast7Days
                inputTokensLast7Days += parsed.inputTokensLast7Days
                outputTokensLast7Days += parsed.outputTokensLast7Days
                cachedTokensLast7Days += parsed.cachedTokensLast7Days
                cacheWriteTokensLast7Days += parsed.cacheWriteTokensLast7Days
                inputTokensAllTime += parsed.inputTokensAllTime
                outputTokensAllTime += parsed.outputTokensAllTime
                cacheReadTokensAllTime += parsed.cacheReadTokensAllTime
                cacheWriteTokensAllTime += parsed.cacheWriteTokensAllTime
                conversationTokens = parsed.totalTokens

                if let earliest = parsed.earliestExplicitTimestamp, let latest = parsed.latestExplicitTimestamp {
                    let span = latest.timeIntervalSince(earliest)
                    if span > 0 && span <= Self.maxPlausibleSessionSeconds {
                        sessionDuration = span
                    }
                }

                if !parsed.hourlyCounts.isEmpty {
                    recordedTranscriptHours = true
                    for (hour, count) in parsed.hourlyCounts where (0...23).contains(hour) && count > 0 {
                        hourlyActivity[hour, default: 0] += count
                    }
                }

                if let transcriptTimestamp = parsed.latestTimestamp {
                    if let existing = lastActivityAt {
                        if transcriptTimestamp > existing {
                            lastActivityAt = transcriptTimestamp
                        }
                    } else {
                        lastActivityAt = transcriptTimestamp
                    }
                }

                // Merge per-day token/request/model counts from transcript into dailyBuckets
                let allParsedDayKeys = Set(parsed.dailyDates.keys)
                    .union(parsed.dailyTokens.keys)
                    .union(parsed.dailyRequests.keys)
                    .union(parsed.dailyModelTokens.keys)
                for dayKey in allParsedDayKeys {
                    let dayDate = parsed.dailyDates[dayKey] ?? sessionDayStart
                    var bucket = dailyBuckets[dayKey] ?? DayBucket(date: dayDate)
                    bucket.tokens += parsed.dailyTokens[dayKey] ?? 0
                    bucket.requests += parsed.dailyRequests[dayKey] ?? 0
                    bucket.inputTokens += parsed.dailyInputTokens[dayKey] ?? 0
                    bucket.outputTokens += parsed.dailyOutputTokens[dayKey] ?? 0
                    bucket.cacheReadTokens += parsed.dailyCacheReadTokens[dayKey] ?? 0
                    bucket.cacheWriteTokens += parsed.dailyCacheWriteTokens[dayKey] ?? 0
                    if let dayModels = parsed.dailyModelTokens[dayKey] {
                        for (modelName, modelToks) in dayModels {
                            bucket.modelTokens[modelName, default: 0] += modelToks
                        }
                    }
                    dailyBuckets[dayKey] = bucket
                }

                for (modelName, totals) in parsed.perModel {
                    var current = perModelTotals[modelName] ?? ModelTokenTotals()
                    current.input += totals.input
                    current.output += totals.output
                    current.cached += totals.cached
                    current.reasoning += totals.reasoning
                    current.requests += totals.requests
                    perModelTotals[modelName] = current
                }
            }

            if sessionDuration == nil,
               let createdAt = (try? convDir.resourceValues(forKeys: [.creationDateKey]))?.creationDate {
                let span = activityDate.timeIntervalSince(createdAt)
                if span > 0 && span <= Self.maxPlausibleSessionSeconds {
                    sessionDuration = span
                }
            }
            if let duration = sessionDuration, duration > longestSessionSeconds {
                longestSessionSeconds = duration
            }

            if !recordedTranscriptHours {
                let fallbackHour = calendar.component(.hour, from: activityDate)
                if (0...23).contains(fallbackHour) {
                    hourlyActivity[fallbackHour, default: 0] += 1
                }
            }

            if let projectPath = detectedProjectPath {
                var dayBucketForProject = dailyBuckets[sessionDayKey] ?? DayBucket(date: sessionDayStart)
                dayBucketForProject.projectSessions[projectPath, default: 0] += 1
                dailyBuckets[sessionDayKey] = dayBucketForProject

                let projectKey = projectPath.lowercased()
                let projectName = URL(fileURLWithPath: projectPath).lastPathComponent
                var acc = projectTotals[projectKey] ?? ProjectAccumulator(name: projectName, path: projectPath)
                acc.sessions += 1
                acc.tokens += conversationTokens
                if let existing = acc.lastActiveAt {
                    if activityDate > existing { acc.lastActiveAt = activityDate }
                } else {
                    acc.lastActiveAt = activityDate
                }
                projectTotals[projectKey] = acc
            }
        }

        let dailyActivity: [DailyActivityPoint] = dailyBuckets
            .values
            .sorted { $0.date < $1.date }
            .map { bucket in
                DailyActivityPoint(
                    id: DailyActivityPoint.dateKey(for: bucket.date, calendar: calendar),
                    date: bucket.date,
                    provider: .antigravity,
                    sessions: bucket.sessions,
                    tokens: bucket.tokens,
                    requests: bucket.requests,
                    inputTokens: bucket.inputTokens,
                    outputTokens: bucket.outputTokens,
                    cacheReadTokens: bucket.cacheReadTokens,
                    cacheWriteTokens: bucket.cacheWriteTokens,
                    modelTokens: bucket.modelTokens,
                    projectSessions: bucket.projectSessions
                )
            }

        let topProjects: [ProjectActivityStat] = projectTotals
            .values
            .sorted { lhs, rhs in
                if lhs.sessions != rhs.sessions { return lhs.sessions > rhs.sessions }
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                let ld = lhs.lastActiveAt ?? .distantPast
                let rd = rhs.lastActiveAt ?? .distantPast
                if ld != rd { return ld > rd }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            .prefix(Self.maxTopProjects)
            .map { acc in
                ProjectActivityStat(
                    name: acc.name,
                    path: acc.path,
                    provider: .antigravity,
                    sessions: acc.sessions,
                    tokens: acc.tokens,
                    lastActiveAt: acc.lastActiveAt
                )
            }

        guard sessionsAllTime > 0 || !dailyActivity.isEmpty || totalTokensLast7Days > 0 || lastActivityAt != nil else {
            return LocalInspection(stats: nil, hasCLISettings: hasCLISettings)
        }

        let modelBreakdowns: [ModelBreakdown] = perModelTotals
            .sorted { ($0.value.input + $0.value.output + $0.value.cached) > ($1.value.input + $1.value.output + $1.value.cached) }
            .map { name, totals in
                ModelBreakdown(
                    id: "local-\(name)",
                    name: name,
                    inputTokens: totals.input > 0 ? totals.input : nil,
                    outputTokens: totals.output > 0 ? totals.output : nil,
                    cachedTokens: totals.cached > 0 ? totals.cached : nil,
                    reasoningTokens: totals.reasoning > 0 ? totals.reasoning : nil,
                    requestCount: totals.requests > 0 ? totals.requests : nil
                )
            }

        let stats = LocalUsageStats(
            sessionsToday: sessionsToday,
            sessionsLast7Days: sessionsLast7Days,
            totalTokensToday: totalTokensToday,
            totalTokensLast7Days: totalTokensLast7Days,
            inputTokensLast7Days: inputTokensLast7Days,
            outputTokensLast7Days: outputTokensLast7Days,
            cachedTokensLast7Days: cachedTokensLast7Days,
            lastActivityAt: lastActivityAt,
            perModel: modelBreakdowns,
            dailyActivity: dailyActivity,
            topProjects: topProjects,
            cacheWriteTokensLast7Days: cacheWriteTokensLast7Days,
            totalInputTokensAllTime: inputTokensAllTime > 0 ? inputTokensAllTime : nil,
            totalOutputTokensAllTime: outputTokensAllTime > 0 ? outputTokensAllTime : nil,
            totalCacheReadTokensAllTime: cacheReadTokensAllTime > 0 ? cacheReadTokensAllTime : nil,
            totalCacheWriteTokensAllTime: cacheWriteTokensAllTime > 0 ? cacheWriteTokensAllTime : nil,
            totalSessionsAllTime: sessionsAllTime > 0 ? sessionsAllTime : nil,
            longestSessionSeconds: longestSessionSeconds > 0 ? longestSessionSeconds : nil,
            hourlyActivity: hourlyActivity
        )

        return LocalInspection(stats: stats, hasCLISettings: hasCLISettings)
    }

    private struct TranscriptParseResult {
        var tokensToday: Int = 0
        var tokensLast7Days: Int = 0
        var inputTokensLast7Days: Int = 0
        var outputTokensLast7Days: Int = 0
        var cachedTokensLast7Days: Int = 0
        var cacheWriteTokensLast7Days: Int = 0
        var inputTokensAllTime: Int = 0
        var outputTokensAllTime: Int = 0
        var cacheReadTokensAllTime: Int = 0
        var cacheWriteTokensAllTime: Int = 0
        var totalTokens: Int = 0
        var latestTimestamp: Date?
        var earliestExplicitTimestamp: Date?
        var latestExplicitTimestamp: Date?
        var hourlyCounts: [Int: Int] = [:]
        var perModel: [String: ModelTokenTotals] = [:]
        var dailyTokens: [String: Int] = [:]
        var dailyInputTokens: [String: Int] = [:]
        var dailyOutputTokens: [String: Int] = [:]
        var dailyCacheReadTokens: [String: Int] = [:]
        var dailyCacheWriteTokens: [String: Int] = [:]
        var dailyModelTokens: [String: [String: Int]] = [:]
        var dailyRequests: [String: Int] = [:]
        var dailyDates: [String: Date] = [:]
    }

    private static func parseTranscriptTokens(
        data: Data,
        fallbackDate: Date,
        now: Date,
        sevenDaysAgo: Date,
        historyCutoff: Date,
        calendar: Calendar
    ) -> TranscriptParseResult {
        var result = TranscriptParseResult()
        let text = String(decoding: data, as: UTF8.self)

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else {
                continue
            }

            let explicitDate = parseSanitizedDate(obj["timestamp"] ?? obj["created_at"])
            if let explicitDate {
                if let earliest = result.earliestExplicitTimestamp {
                    if explicitDate < earliest { result.earliestExplicitTimestamp = explicitDate }
                } else {
                    result.earliestExplicitTimestamp = explicitDate
                }
                if let latest = result.latestExplicitTimestamp {
                    if explicitDate > latest { result.latestExplicitTimestamp = explicitDate }
                } else {
                    result.latestExplicitTimestamp = explicitDate
                }
            }

            let eventDate = explicitDate ?? fallbackDate
            if let existing = result.latestTimestamp {
                if eventDate > existing { result.latestTimestamp = eventDate }
            } else {
                result.latestTimestamp = eventDate
            }

            guard eventDate >= historyCutoff else { continue }

            if let explicitDate {
                let hour = calendar.component(.hour, from: explicitDate)
                if (0...23).contains(hour) {
                    result.hourlyCounts[hour, default: 0] += 1
                }
            }

            let dayStart = calendar.startOfDay(for: eventDate)
            let dayKey = DailyActivityPoint.dateKey(for: dayStart, calendar: calendar)
            result.dailyDates[dayKey] = dayStart

            // Count turn/request activity for assistant or user/model turns
            let role = (obj["role"] as? String)?.lowercased()
            let lineType = (obj["type"] as? String)?.lowercased()
            if role == "assistant" || role == "model" || lineType == "assistant" || lineType == "model_response"
                || lineType == "planner_response" {
                result.dailyRequests[dayKey, default: 0] += 1
            }

            let messageDict = obj["message"] as? [String: Any]
            // Real Antigravity transcripts put token counts flat on the step (`input_tokens`, `cache_read_tokens`, ...).
            let hasFlatTokens = obj["input_tokens"] != nil || obj["output_tokens"] != nil
            let usageDict = (obj["usage"] as? [String: Any])
                ?? (messageDict?["usage"] as? [String: Any])
                ?? (obj["token_usage"] as? [String: Any])
                ?? (hasFlatTokens ? obj : nil)

            guard let usageDict else { continue }

            let input = max(0, intValue(
                usageDict["input_tokens"]
                    ?? usageDict["prompt_tokens"]
                    ?? usageDict["inputTokens"]
            ) ?? 0)
            let output = max(0, intValue(
                usageDict["output_tokens"]
                    ?? usageDict["completion_tokens"]
                    ?? usageDict["outputTokens"]
            ) ?? 0)
            let cached = max(0, intValue(
                usageDict["cached_tokens"]
                    ?? usageDict["cache_read_tokens"]
                    ?? usageDict["cache_read_input_tokens"]
                    ?? usageDict["cachedInputTokens"]
            ) ?? 0)
            let cacheWrite = max(0, intValue(
                usageDict["cache_creation_input_tokens"]
                    ?? usageDict["cacheCreationInputTokens"]
                    ?? usageDict["cache_write_tokens"]
            ) ?? 0)
            let reasoning = max(0, intValue(
                usageDict["reasoning_tokens"]
                    ?? usageDict["thinking_tokens"]
                    ?? usageDict["reasoningTokens"]
            ) ?? 0)
            let explicitTotal = intValue(usageDict["total_tokens"] ?? usageDict["totalTokens"])
            let lineTotal = explicitTotal ?? (input + output + cached + cacheWrite + reasoning)
            guard lineTotal > 0 else { continue }

            result.totalTokens += lineTotal
            result.inputTokensAllTime += input
            result.outputTokensAllTime += output
            result.cacheReadTokensAllTime += cached
            result.cacheWriteTokensAllTime += cacheWrite
            result.dailyTokens[dayKey, default: 0] += lineTotal
            result.dailyInputTokens[dayKey, default: 0] += input
            result.dailyOutputTokens[dayKey, default: 0] += output
            result.dailyCacheReadTokens[dayKey, default: 0] += cached
            result.dailyCacheWriteTokens[dayKey, default: 0] += cacheWrite

            if eventDate >= sevenDaysAgo {
                result.inputTokensLast7Days += input
                result.outputTokensLast7Days += output
                result.cachedTokensLast7Days += cached
                result.cacheWriteTokensLast7Days += cacheWrite
                result.tokensLast7Days += lineTotal
            }
            if calendar.isDate(eventDate, inSameDayAs: now) {
                result.tokensToday += lineTotal
            }

            if let modelName = firstNonEmptyString(
                obj["model"],
                messageDict?["model"],
                usageDict["model"]
            ) {
                var dayModels = result.dailyModelTokens[dayKey] ?? [:]
                dayModels[modelName, default: 0] += lineTotal
                result.dailyModelTokens[dayKey] = dayModels

                var totals = result.perModel[modelName] ?? ModelTokenTotals()
                totals.input += input
                totals.output += output
                totals.cached += cached + cacheWrite
                totals.reasoning += reasoning
                totals.requests += 1
                result.perModel[modelName] = totals
            }
        }

        return result
    }

    // MARK: - Bounded Project Path Attribution

    /// `conversation_id -> first workspace URI` from Antigravity's `conversation_summaries.db`.
    /// Transcripts carry no workspace path, so this is the authoritative source.
    static func loadWorkspaceURIs(databaseURL: URL) -> [String: String] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(databaseURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return [:] }

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT conversation_id, workspace_uris FROM conversation_summaries"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }

        var map: [String: String] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let idText = sqlite3_column_text(statement, 0),
                  let urisText = sqlite3_column_text(statement, 1),
                  let uris = try? JSONSerialization.jsonObject(with: Data(String(cString: urisText).utf8)) as? [String],
                  let first = uris.first else { continue }
            map[String(cString: idText)] = first
        }
        return map
    }

    private static func extractProjectPath(from headData: Data, homeDirectory: URL) -> String? {
        let text = String(decoding: headData, as: UTF8.self)
        var textBlocksToScan: [String] = []

        // 1. Check structured JSONL metadata keys first, collecting embedded text blocks for fallback
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else {
                continue
            }
            if let candidate = extractWorkspaceFromJSONObject(obj),
               let normalized = normalizeProjectPath(candidate, homeDirectory: homeDirectory) {
                return normalized
            }
            if let content = obj["content"] as? String {
                textBlocksToScan.append(content)
            } else if let textField = obj["text"] as? String {
                textBlocksToScan.append(textField)
            }
            if let message = obj["message"] as? [String: Any],
               let content = message["content"] as? String {
                textBlocksToScan.append(content)
            }
        }

        // 2. Fallback: scan embedded JSON string blocks, then raw text for Antigravity workspace headers
        textBlocksToScan.append(text)
        for block in textBlocksToScan {
            let lines = block.split(whereSeparator: \.isNewline).map(String.init)
            for (idx, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if let range = trimmed.range(of: "Command Working Directory:") {
                    let rawPath = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let normalized = normalizeProjectPath(rawPath, homeDirectory: homeDirectory) {
                        return normalized
                    }
                }
                if trimmed.contains("Active Workspaces:") && idx + 1 < lines.count {
                    let nextLine = lines[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleaned = nextLine.hasPrefix("- ") ? String(nextLine.dropFirst(2)) : nextLine
                    if let normalized = normalizeProjectPath(cleaned, homeDirectory: homeDirectory) {
                        return normalized
                    }
                }
            }
        }

        return nil
    }

    private static func extractWorkspaceFromJSONObject(_ dict: [String: Any]) -> String? {
        let keys = [
            "cwd",
            "workspace",
            "workspace_path",
            "workspacePath",
            "workspace_root",
            "workspaceRoot",
            "project_path",
            "projectPath",
            "repo_path",
            "repoPath",
            "working_directory",
            "workingDirectory"
        ]
        for key in keys {
            if let value = dict[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }

        let arrayKeys = ["workspaces", "active_workspaces", "activeWorkspaces", "workspace_roots", "workspaceRoots"]
        for key in arrayKeys {
            if let array = dict[key] as? [String],
               let first = array.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return first
            }
        }

        let nestedContainers = ["metadata", "context", "payload", "session", "environment"]
        for containerKey in nestedContainers {
            if let nested = dict[containerKey] as? [String: Any],
               let found = extractWorkspaceFromJSONObject(nested) {
                return found
            }
        }
        return nil
    }

    private static func normalizeProjectPath(_ raw: String, homeDirectory: URL) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`,;()<>"))
        guard !cleaned.isEmpty else { return nil }

        if cleaned.hasPrefix("file://"), let fileURL = URL(string: cleaned) {
            cleaned = fileURL.path
        }
        if cleaned.hasPrefix("~/") {
            let suffix = String(cleaned.dropFirst(2))
            cleaned = homeDirectory.appendingPathComponent(suffix).path
        }

        guard cleaned.hasPrefix("/") else { return nil }
        let standardized = URL(fileURLWithPath: cleaned).standardizedFileURL.path
        guard standardized.count > 1 else { return nil }

        // Exclude home root itself, generic parent folders, hidden app data dirs, and system directories.
        let homePath = homeDirectory.standardizedFileURL.path
        let excludedExactPaths: Set<String> = [
            "/",
            "/Users",
            homePath,
            "\(homePath)/Documents",
            "\(homePath)/Desktop",
            "\(homePath)/Downloads",
            "\(homePath)/Projects",
            "\(homePath)/Code",
            "\(homePath)/Developer"
        ]
        if excludedExactPaths.contains(standardized) { return nil }

        let excludedPrefixes = [
            "\(homePath)/.gemini",
            "\(homePath)/.claude",
            "\(homePath)/.codex",
            "\(homePath)/Library",
            "/tmp",
            "/private/tmp",
            "/var",
            "/usr",
            "/bin",
            "/sbin",
            "/System",
            "/Applications"
        ]
        for prefix in excludedPrefixes {
            if standardized == prefix || standardized.hasPrefix(prefix + "/") {
                return nil
            }
        }

        let name = URL(fileURLWithPath: standardized).lastPathComponent
        guard !name.isEmpty, name != "/", !name.hasPrefix(".") else { return nil }
        return standardized
    }
}

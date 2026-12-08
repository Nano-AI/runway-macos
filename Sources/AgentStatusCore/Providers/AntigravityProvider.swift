import Foundation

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

    private static let maxBrainDirectories = 200
    private static let maxTranscriptFilesToParse = 80
    private static let maxTranscriptHeadBytes = 16_384
    private static let maxTranscriptTailBytes = 65_536
    private static let maxTopProjects = 10
    private static let historyLookbackDays: TimeInterval = 90 * 86_400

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

        let combinedText = "\(output.stderrString)\n\(output.stdoutString)"
        if Self.looksUnauthenticated(combinedText) {
            return .unauthenticated(ProviderID.antigravity.signInHint)
        }

        if let parsed = Self.parseUsageJSON(data: output.stdout), !parsed.buckets.isEmpty {
            return .parsed(parsed)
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

        let headlineUsed = primaryWindow?.usedPercent ?? secondaryWindow?.usedPercent
        let limitReached = (primaryWindow?.isLimitReached ?? false) || (secondaryWindow?.isLimitReached ?? false)
        let status = ProviderStatus.classify(usedPercent: headlineUsed, isLimitReached: limitReached)

        return ProviderUsageSnapshot(
            provider: .antigravity,
            status: status,
            source: .liveCLI,
            planName: response.planName,
            accountIdentifier: response.accountIdentifier,
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            modelBreakdowns: breakdowns,
            extraCredits: nil,
            localStats: localStats,
            fetchedAt: now
        )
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

        let planName = firstNonEmptyString(
            dataContainer["plan"],
            dataContainer["plan_name"],
            dataContainer["planName"],
            dataContainer["tier"],
            root["plan"],
            root["plan_name"],
            root["tier"]
        )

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

        let brainDir = homeDirectory
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)

        let sevenDaysAgo = now.addingTimeInterval(-7 * 86_400)
        let ninetyDaysAgo = now.addingTimeInterval(-Self.historyLookbackDays)
        let recentDirs = fileSystem.listDirectories(
            under: brainDir,
            modifiedSince: ninetyDaysAgo,
            maxDirectories: Self.maxBrainDirectories
        )

        guard !recentDirs.isEmpty else {
            return LocalInspection(stats: nil, hasCLISettings: hasCLISettings)
        }

        let calendar = Calendar.current
        var sessionsToday = 0
        var sessionsLast7Days = 0
        var totalTokensToday = 0
        var totalTokensLast7Days = 0
        var inputTokensLast7Days = 0
        var outputTokensLast7Days = 0
        var cachedTokensLast7Days = 0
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
            guard let activityDate, activityDate >= ninetyDaysAgo else {
                continue
            }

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
            var detectedProjectPath: String?

            // Bounded scan of recent transcript.jsonl files for activity, tokens, models, and project attribution.
            if index < Self.maxTranscriptFilesToParse,
               fileSystem.fileExists(at: transcriptURL),
               let rawData = try? fileSystem.readData(at: transcriptURL),
               !rawData.isEmpty {
                let headSlice = rawData.count > Self.maxTranscriptHeadBytes
                    ? rawData.prefix(Self.maxTranscriptHeadBytes)
                    : rawData
                detectedProjectPath = Self.extractProjectPath(from: headSlice, homeDirectory: homeDirectory)

                let tailSlice = rawData.count > Self.maxTranscriptTailBytes
                    ? rawData.suffix(Self.maxTranscriptTailBytes)
                    : rawData
                let parsed = Self.parseTranscriptTokens(
                    data: tailSlice,
                    fallbackDate: activityDate,
                    now: now,
                    sevenDaysAgo: sevenDaysAgo,
                    ninetyDaysAgo: ninetyDaysAgo,
                    calendar: calendar
                )
                totalTokensToday += parsed.tokensToday
                totalTokensLast7Days += parsed.tokensLast7Days
                inputTokensLast7Days += parsed.inputTokensLast7Days
                outputTokensLast7Days += parsed.outputTokensLast7Days
                cachedTokensLast7Days += parsed.cachedTokensLast7Days
                conversationTokens = parsed.totalTokens

                if let transcriptTimestamp = parsed.latestTimestamp {
                    if let existing = lastActivityAt {
                        if transcriptTimestamp > existing {
                            lastActivityAt = transcriptTimestamp
                        }
                    } else {
                        lastActivityAt = transcriptTimestamp
                    }
                }

                // Merge per-day token/request counts from transcript into dailyBuckets
                if parsed.dailyTokens.isEmpty && parsed.dailyRequests.isEmpty {
                    // Fallback: attribute any request activity on session day
                } else {
                    for (dayKey, dayTokens) in parsed.dailyTokens {
                        let dayDate = parsed.dailyDates[dayKey] ?? sessionDayStart
                        var bucket = dailyBuckets[dayKey] ?? DayBucket(date: dayDate)
                        bucket.tokens += dayTokens
                        dailyBuckets[dayKey] = bucket
                    }
                    for (dayKey, dayRequests) in parsed.dailyRequests {
                        let dayDate = parsed.dailyDates[dayKey] ?? sessionDayStart
                        var bucket = dailyBuckets[dayKey] ?? DayBucket(date: dayDate)
                        bucket.requests += dayRequests
                        dailyBuckets[dayKey] = bucket
                    }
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

            if let projectPath = detectedProjectPath {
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
                    requests: bucket.requests
                )
            }

        let topProjects: [ProjectActivityStat] = projectTotals
            .values
            .sorted { lhs, rhs in
                if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
                if lhs.sessions != rhs.sessions { return lhs.sessions > rhs.sessions }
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

        guard sessionsLast7Days > 0 || !dailyActivity.isEmpty || totalTokensLast7Days > 0 || lastActivityAt != nil else {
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
            topProjects: topProjects
        )

        return LocalInspection(stats: stats, hasCLISettings: hasCLISettings)
    }

    private struct TranscriptParseResult {
        var tokensToday: Int = 0
        var tokensLast7Days: Int = 0
        var inputTokensLast7Days: Int = 0
        var outputTokensLast7Days: Int = 0
        var cachedTokensLast7Days: Int = 0
        var totalTokens: Int = 0
        var latestTimestamp: Date?
        var perModel: [String: ModelTokenTotals] = [:]
        var dailyTokens: [String: Int] = [:]
        var dailyRequests: [String: Int] = [:]
        var dailyDates: [String: Date] = [:]
    }

    private static func parseTranscriptTokens(
        data: Data,
        fallbackDate: Date,
        now: Date,
        sevenDaysAgo: Date,
        ninetyDaysAgo: Date,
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

            let eventDate = parseSanitizedDate(obj["timestamp"] ?? obj["created_at"]) ?? fallbackDate
            if let existing = result.latestTimestamp {
                if eventDate > existing { result.latestTimestamp = eventDate }
            } else {
                result.latestTimestamp = eventDate
            }

            guard eventDate >= ninetyDaysAgo else { continue }

            let dayStart = calendar.startOfDay(for: eventDate)
            let dayKey = DailyActivityPoint.dateKey(for: dayStart, calendar: calendar)
            result.dailyDates[dayKey] = dayStart

            // Count turn/request activity for assistant or user/model turns
            let role = (obj["role"] as? String)?.lowercased()
            let lineType = (obj["type"] as? String)?.lowercased()
            if role == "assistant" || role == "model" || lineType == "assistant" || lineType == "model_response" {
                result.dailyRequests[dayKey, default: 0] += 1
            }

            let messageDict = obj["message"] as? [String: Any]
            let usageDict = (obj["usage"] as? [String: Any])
                ?? (messageDict?["usage"] as? [String: Any])
                ?? (obj["token_usage"] as? [String: Any])

            guard let usageDict else { continue }

            let input = intValue(
                usageDict["input_tokens"]
                    ?? usageDict["prompt_tokens"]
                    ?? usageDict["inputTokens"]
            ) ?? 0
            let output = intValue(
                usageDict["output_tokens"]
                    ?? usageDict["completion_tokens"]
                    ?? usageDict["outputTokens"]
            ) ?? 0
            let cached = intValue(
                usageDict["cached_tokens"]
                    ?? usageDict["cache_read_input_tokens"]
                    ?? usageDict["cachedInputTokens"]
            ) ?? 0
            let reasoning = intValue(
                usageDict["reasoning_tokens"]
                    ?? usageDict["thinking_tokens"]
                    ?? usageDict["reasoningTokens"]
            ) ?? 0
            let explicitTotal = intValue(usageDict["total_tokens"] ?? usageDict["totalTokens"])
            let lineTotal = explicitTotal ?? (input + output + cached + reasoning)
            guard lineTotal > 0 else { continue }

            result.totalTokens += lineTotal
            result.dailyTokens[dayKey, default: 0] += lineTotal

            if eventDate >= sevenDaysAgo {
                result.inputTokensLast7Days += max(0, input)
                result.outputTokensLast7Days += max(0, output)
                result.cachedTokensLast7Days += max(0, cached)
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
                var totals = result.perModel[modelName] ?? ModelTokenTotals()
                totals.input += max(0, input)
                totals.output += max(0, output)
                totals.cached += max(0, cached)
                totals.reasoning += max(0, reasoning)
                totals.requests += 1
                result.perModel[modelName] = totals
            }
        }

        return result
    }

    // MARK: - Bounded Project Path Attribution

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

        // Exclude home root itself, hidden app data dirs (~/.gemini, ~/.claude, ~/.codex), and system directories.
        let homePath = homeDirectory.standardizedFileURL.path
        if standardized == homePath { return nil }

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

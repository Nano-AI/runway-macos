import Foundation

public protocol ActiveAgentMonitoring: Sendable {
    func sampleActiveAgents(now: Date) async -> ActiveAgentSnapshot
}

public extension ActiveAgentMonitoring {
    func sampleActiveAgents() async -> ActiveAgentSnapshot {
        await sampleActiveAgents(now: Date())
    }
}

public struct NoopActiveAgentMonitor: ActiveAgentMonitoring {
    private let snapshot: ActiveAgentSnapshot?

    public init(snapshot: ActiveAgentSnapshot? = nil) {
        self.snapshot = snapshot
    }

    public func sampleActiveAgents(now: Date) async -> ActiveAgentSnapshot {
        snapshot ?? .empty(now: now)
    }
}

/// Samples currently running coding agent processes (Claude Code, Codex CLI, Antigravity CLI/sessions)
/// using `/bin/ps` and recent Antigravity brain transcript activity.
public struct MacActiveAgentMonitor: ActiveAgentMonitoring {
    public struct PSRow: Sendable, Equatable {
        public let pid: Int
        public let ppid: Int
        public let comm: String
        public let args: String

        public init(pid: Int, ppid: Int, comm: String, args: String) {
            self.pid = pid
            self.ppid = ppid
            self.comm = comm
            self.args = args
        }
    }

    private let processRunner: any ProcessRunning
    private let fileSystem: any FileSystemReading
    private let homeDirectory: URL
    private let activeBrainWindowSeconds: TimeInterval
    private let psTimeout: TimeInterval

    private static let maxBrainDirectoriesToCheck = 80

    public init(
        processRunner: any ProcessRunning = FoundationProcessRunner(),
        fileSystem: any FileSystemReading = LocalFileSystemReader(),
        homeDirectory: URL? = nil,
        activeBrainWindowSeconds: TimeInterval = 120,
        psTimeout: TimeInterval = 3.0
    ) {
        self.processRunner = processRunner
        self.fileSystem = fileSystem
        self.homeDirectory = homeDirectory ?? fileSystem.homeDirectory
        self.activeBrainWindowSeconds = max(10, activeBrainWindowSeconds)
        self.psTimeout = psTimeout
    }

    public func sampleActiveAgents(now: Date) async -> ActiveAgentSnapshot {
        var perProvider: [ProviderID: Int] = [:]
        var details: [ProviderID: [String]] = [:]

        let rows = await fetchProcessRows()
        let classified = classifyProcessRows(rows)

        for provider in [ProviderID.claude, .codex] {
            let matched = classified[provider] ?? []
            if !matched.isEmpty {
                perProvider[provider] = matched.count
                details[provider] = matched.map { formatProcessDetail($0, provider: provider) }
            }
        }

        // Antigravity: combine running `agy` CLI coding processes + live active brain sessions
        let agyProcesses = classified[.antigravity] ?? []
        let activeBrainSessions = detectActiveAntigravityBrainSessions(now: now)

        let agyCount = max(agyProcesses.count, activeBrainSessions.count)
        if agyCount > 0 {
            perProvider[.antigravity] = agyCount
            var agyDetails: [String] = []
            for row in agyProcesses {
                agyDetails.append(formatProcessDetail(row, provider: .antigravity))
            }
            for sessionID in activeBrainSessions {
                let shortID = String(sessionID.prefix(8))
                agyDetails.append("Active session \(shortID)")
            }
            details[.antigravity] = agyDetails
        }

        return ActiveAgentSnapshot(
            perProvider: perProvider,
            sampledAt: now,
            details: details
        )
    }

    // MARK: - PS Parsing & Classification

    private func fetchProcessRows() async -> [PSRow] {
        let psURL = URL(fileURLWithPath: "/bin/ps")
        guard let output = try? await processRunner.run(
            executableURL: psURL,
            arguments: ["-eo", "pid=,ppid=,comm=,args="],
            timeout: psTimeout
        ), output.exitCode == 0 else {
            return []
        }
        return Self.parsePSOutput(output.stdoutString)
    }

    public static func parsePSOutput(_ output: String) -> [PSRow] {
        var rows: [PSRow] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            // Format: <pid> <ppid> <comm> <args...>
            // Note: on macOS `comm=` can be an executable path without spaces or occasionally with spaces in `.app` paths.
            let scanner = line.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard scanner.count >= 3,
                  let pid = Int(scanner[0]),
                  let ppid = Int(scanner[1]) else {
                continue
            }

            let remainder = String(scanner[2])
            let parts = remainder.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            let comm = parts.first.map(String.init) ?? remainder
            let args = parts.count > 1 ? String(parts[1]) : comm
            rows.append(PSRow(pid: pid, ppid: ppid, comm: comm, args: args))
        }
        return rows
    }

    private func classifyProcessRows(_ rows: [PSRow]) -> [ProviderID: [PSRow]] {
        var rawMatches: [ProviderID: [PSRow]] = [:]

        for row in rows {
            if isIgnoredProcess(row) {
                continue
            }
            if let provider = matchProvider(for: row) {
                rawMatches[provider, default: []].append(row)
            }
        }

        // Deduplicate wrapper parent processes (e.g. `env claude` -> child `claude`)
        var deduplicated: [ProviderID: [PSRow]] = [:]
        for (provider, matched) in rawMatches {
            let parentIDs = Set(matched.map(\.ppid))
            let leafProcesses = matched.filter { row in
                // Keep if no other matched process for the same provider has this row as its parent.
                !parentIDs.contains(row.pid)
            }
            deduplicated[provider] = leafProcesses.isEmpty ? matched : leafProcesses
        }

        return deduplicated
    }

    private func isIgnoredProcess(_ row: PSRow) -> Bool {
        let lowerComm = row.comm.lowercased()
        let lowerArgs = row.args.lowercased()
        let base = URL(fileURLWithPath: lowerComm).lastPathComponent

        let ignoredBases: Set<String> = [
            "ps", "grep", "egrep", "fgrep", "rg", "awk", "sed", "which", "whereis",
            "runway", "agentstatus", "mdworker", "mdworker_shared", "spotlight",
            "launchd", "crashreporter", "reportcrash", "tail", "less", "cat"
        ]
        if ignoredBases.contains(base) {
            return true
        }

        // Ignore Runway's own quota polling invocations of `agy`
        if lowerArgs.contains("agy usage") || lowerArgs.contains("/usage") && lowerArgs.contains("--output-format") {
            return true
        }

        // Ignore shell inspection one-liners (`command -v claude`, `which codex`, etc.)
        if lowerArgs.contains("command -v ") || lowerArgs.contains("ps -eo") {
            return true
        }

        return false
    }

    private func matchProvider(for row: PSRow) -> ProviderID? {
        let tokens = tokenizeCommand(row.args)
        let commBase = URL(fileURLWithPath: row.comm).lastPathComponent.lowercased()
        let firstArg = tokens.first ?? ""
        let firstBase = URL(fileURLWithPath: firstArg).lastPathComponent.lowercased()
        let lowerArgs = row.args.lowercased()

        // Exclude macOS GUI / Electron app helpers for Claude.app and Codex.app
        if lowerArgs.contains("/claude.app/") || row.comm.contains("/Claude.app/") {
            return nil
        }
        if lowerArgs.contains("/codex.app/contents/frameworks/") || row.comm.contains("/Codex.app/Contents/Frameworks/") {
            return nil
        }
        if lowerArgs.contains("/antigravity.app/") || row.comm.contains("/Antigravity.app/") {
            return nil
        }

        // Claude Code CLI
        if isClaudeProcess(commBase: commBase, firstBase: firstBase, tokens: tokens, lowerArgs: lowerArgs) {
            return .claude
        }

        // OpenAI Codex CLI / codex-rs / app-server
        if isCodexProcess(commBase: commBase, firstBase: firstBase, tokens: tokens, lowerArgs: lowerArgs) {
            return .codex
        }

        // Antigravity CLI (`agy`)
        if isAntigravityCLIProcess(commBase: commBase, firstBase: firstBase, tokens: tokens) {
            return .antigravity
        }

        return nil
    }

    private func isClaudeProcess(
        commBase: String,
        firstBase: String,
        tokens: [String],
        lowerArgs: String
    ) -> Bool {
        if commBase == "claude" || firstBase == "claude" {
            return true
        }
        if isScriptRuntime(commBase) || isScriptRuntime(firstBase) {
            if lowerArgs.contains("@anthropic-ai/claude-code") || lowerArgs.contains("/claude-code/") {
                return true
            }
            for token in tokens.dropFirst().prefix(3) {
                let base = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                if base == "claude" || base == "claude-code" {
                    return true
                }
            }
        }
        return false
    }

    private func isCodexProcess(
        commBase: String,
        firstBase: String,
        tokens: [String],
        lowerArgs: String
    ) -> Bool {
        let codexBinaries: Set<String> = ["codex", "codex-rs", "codex-cli"]
        if codexBinaries.contains(commBase) || codexBinaries.contains(firstBase) {
            return true
        }
        if isScriptRuntime(commBase) || isScriptRuntime(firstBase) {
            if lowerArgs.contains("@openai/codex") {
                return true
            }
            for token in tokens.dropFirst().prefix(3) {
                let base = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                if codexBinaries.contains(base) {
                    return true
                }
            }
        }
        return false
    }

    private func isAntigravityCLIProcess(
        commBase: String,
        firstBase: String,
        tokens: [String]
    ) -> Bool {
        if commBase == "agy" || firstBase == "agy" {
            return true
        }
        if isScriptRuntime(commBase) || isScriptRuntime(firstBase) {
            for token in tokens.dropFirst().prefix(3) {
                let base = URL(fileURLWithPath: token).lastPathComponent.lowercased()
                if base == "agy" {
                    return true
                }
            }
        }
        return false
    }

    private func isScriptRuntime(_ binary: String) -> Bool {
        let runtimes: Set<String> = ["node", "bun", "deno", "env", "npx", "pnpm"]
        return runtimes.contains(binary)
    }

    private func tokenizeCommand(_ args: String) -> [String] {
        args.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    }

    private func formatProcessDetail(_ row: PSRow, provider: ProviderID) -> String {
        let label: String
        switch provider {
        case .claude: label = "claude"
        case .codex: label = "codex"
        case .antigravity: label = "agy"
        }
        return "\(label) (pid \(row.pid))"
    }

    // MARK: - Antigravity Active Brain Sessions

    private func detectActiveAntigravityBrainSessions(now: Date) -> [String] {
        let brainRoot = homeDirectory
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)

        guard fileSystem.fileExists(at: brainRoot) else { return [] }

        let cutoff = now.addingTimeInterval(-activeBrainWindowSeconds)
        // List recent directories (fetch slightly wider set, then inspect transcript mtimes precisely)
        let dirs = fileSystem.listDirectories(
            under: brainRoot,
            modifiedSince: now.addingTimeInterval(-max(activeBrainWindowSeconds * 3, 600)),
            maxDirectories: Self.maxBrainDirectoriesToCheck
        )

        var activeIDs: [String] = []
        for dir in dirs {
            let transcriptURL = dir
                .appendingPathComponent(".system_generated", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
                .appendingPathComponent("transcript.jsonl", isDirectory: false)

            let fullTranscriptURL = dir
                .appendingPathComponent(".system_generated", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
                .appendingPathComponent("transcript_full.jsonl", isDirectory: false)

            let latestMod = [
                fileSystem.modificationDate(at: transcriptURL),
                fileSystem.modificationDate(at: fullTranscriptURL),
                fileSystem.modificationDate(at: dir)
            ]
            .compactMap { $0 }
            .max()

            if let latestMod, latestMod >= cutoff {
                activeIDs.append(dir.lastPathComponent)
            }
        }
        return activeIDs
    }
}

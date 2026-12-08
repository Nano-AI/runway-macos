import Foundation
import Testing
@testable import AgentStatusCore

private struct FakePSRunner: ProcessRunning {
    let stdout: String
    let exitCode: Int32

    init(stdout: String, exitCode: Int32 = 0) {
        self.stdout = stdout
        self.exitCode = exitCode
    }

    func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> ProcessOutput {
        ProcessOutput(
            stdout: Data(stdout.utf8),
            stderr: Data(),
            exitCode: exitCode,
            timedOut: false
        )
    }
}

private struct FakeBrainFS: FileSystemReading {
    let homeDirectory: URL
    let existingPaths: Set<String>
    let directoriesByParent: [String: [URL]]
    let modDates: [String: Date]

    func readData(at url: URL) throws -> Data { Data() }
    func listFiles(under url: URL, matchingExtension ext: String?, modifiedSince: Date?, maxFiles: Int) -> [URL] { [] }
    func listDirectories(under url: URL, modifiedSince: Date?, maxDirectories: Int) -> [URL] {
        directoriesByParent[url.path] ?? []
    }
    func fileExists(at url: URL) -> Bool {
        existingPaths.contains(url.path)
    }
    func modificationDate(at url: URL) -> Date? {
        modDates[url.path]
    }
}

@Suite("ActiveAgentMonitor")
struct ActiveAgentMonitorTests {
    @Test("Counts active Claude, Codex, and Antigravity CLI processes while excluding GUI helpers and Runway probes")
    func countsCLIProcessesAndFiltersNoise() async {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let psOutput = """
          101     1 /Applications/Claude.app/Contents/MacOS/Claude /Applications/Claude.app/Contents/MacOS/Claude
          102   101 /Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper /Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer)
          201   100 /Users/dev/.local/bin/claude /Users/dev/.local/bin/claude --resume
          202   100 /usr/local/bin/node /usr/local/bin/node /Users/dev/.npm/lib/node_modules/@anthropic-ai/claude-code/cli.js
          301   100 /Users/dev/.local/bin/codex /Users/dev/.local/bin/codex exec "fix tests"
          302   100 /opt/homebrew/bin/codex-rs /opt/homebrew/bin/codex-rs app-server
          303   101 /Applications/Codex.app/Contents/Frameworks/Codex Helper.app/Contents/MacOS/Codex Helper /Applications/Codex.app/Contents/Frameworks/Codex Helper
          401   100 /Users/dev/.local/bin/agy /Users/dev/.local/bin/agy -p "implement feature"
          402   100 /Users/dev/.local/bin/agy /Users/dev/.local/bin/agy usage --json
          403   100 /Users/dev/.local/bin/agy /Users/dev/.local/bin/agy -p /usage --output-format json
          501   100 /bin/ps /bin/ps -eo pid=,ppid=,comm=,args=
          502   100 /usr/bin/grep /usr/bin/grep claude
          503   100 /Applications/Runway.app/Contents/MacOS/Runway /Applications/Runway.app/Contents/MacOS/Runway
        """

        let home = URL(fileURLWithPath: "/Users/dev", isDirectory: true)
        let fs = FakeBrainFS(homeDirectory: home, existingPaths: [], directoriesByParent: [:], modDates: [:])
        let monitor = MacActiveAgentMonitor(
            processRunner: FakePSRunner(stdout: psOutput),
            fileSystem: fs,
            homeDirectory: home
        )

        let snapshot = await monitor.sampleActiveAgents(now: now)
        #expect(snapshot.count(for: .claude) == 2)
        #expect(snapshot.count(for: .codex) == 2)
        #expect(snapshot.count(for: .antigravity) == 1)
        #expect(snapshot.totalRunning == 5)
        #expect(snapshot.sampledAt == now)
    }

    @Test("Deduplicates parent wrapper processes spawning child CLI for the same provider")
    func deduplicatesParentChildWrapper() async {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let psOutput = """
          700   100 /usr/bin/env /usr/bin/env claude --dangerously-skip-permissions
          701   700 /Users/dev/.local/bin/claude /Users/dev/.local/bin/claude --dangerously-skip-permissions
          800   100 /usr/bin/env /usr/bin/env codex
          801   800 /Users/dev/.local/bin/codex /Users/dev/.local/bin/codex
        """

        let home = URL(fileURLWithPath: "/Users/dev", isDirectory: true)
        let fs = FakeBrainFS(homeDirectory: home, existingPaths: [], directoriesByParent: [:], modDates: [:])
        let monitor = MacActiveAgentMonitor(
            processRunner: FakePSRunner(stdout: psOutput),
            fileSystem: fs,
            homeDirectory: home
        )

        let snapshot = await monitor.sampleActiveAgents(now: now)
        #expect(snapshot.count(for: .claude) == 1)
        #expect(snapshot.count(for: .codex) == 1)
        #expect(snapshot.totalRunning == 2)
    }

    @Test("Detects active Antigravity brain sessions modified within 120s window and combines with agy CLI")
    func detectsActiveBrainSessions() async {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let home = URL(fileURLWithPath: "/Users/dev", isDirectory: true)
        let brainRoot = home.appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)

        let active1 = brainRoot.appendingPathComponent("session-active-1", isDirectory: true)
        let active2 = brainRoot.appendingPathComponent("session-active-2", isDirectory: true)
        let stale = brainRoot.appendingPathComponent("session-stale", isDirectory: true)

        let active1Transcript = active1.appendingPathComponent(".system_generated/logs/transcript.jsonl")
        let staleTranscript = stale.appendingPathComponent(".system_generated/logs/transcript.jsonl")

        let fs = FakeBrainFS(
            homeDirectory: home,
            existingPaths: [brainRoot.path],
            directoriesByParent: [brainRoot.path: [active1, active2, stale]],
            modDates: [
                active1Transcript.path: now.addingTimeInterval(-15),
                active2.path: now.addingTimeInterval(-95),
                staleTranscript.path: now.addingTimeInterval(-300),
                stale.path: now.addingTimeInterval(-300)
            ]
        )

        // One agy CLI running + 2 active brain sessions -> max(1, 2) = 2 (no double-counting)
        let psOutput = """
          901   100 /Users/dev/.local/bin/agy /Users/dev/.local/bin/agy
        """

        let monitor = MacActiveAgentMonitor(
            processRunner: FakePSRunner(stdout: psOutput),
            fileSystem: fs,
            homeDirectory: home,
            activeBrainWindowSeconds: 120
        )

        let snapshot = await monitor.sampleActiveAgents(now: now)
        #expect(snapshot.count(for: .antigravity) == 2)
        #expect(snapshot.totalRunning == 2)
        #expect(snapshot.details[.antigravity]?.count == 3)
    }

    @Test("Gracefully returns zero counts when ps fails and no brain directories exist")
    func handlesPSFailureGracefully() async {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let home = URL(fileURLWithPath: "/Users/dev", isDirectory: true)
        let fs = FakeBrainFS(homeDirectory: home, existingPaths: [], directoriesByParent: [:], modDates: [:])
        let monitor = MacActiveAgentMonitor(
            processRunner: FakePSRunner(stdout: "", exitCode: 1),
            fileSystem: fs,
            homeDirectory: home
        )

        let snapshot = await monitor.sampleActiveAgents(now: now)
        #expect(snapshot.totalRunning == 0)
        #expect(snapshot.perProvider.isEmpty)
    }
}

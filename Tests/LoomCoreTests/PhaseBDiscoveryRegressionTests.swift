//
//  PhaseBDiscoveryRegressionTests.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import XCTest
import SQLite3
@testable import LoomCore

final class PhaseBDiscoveryRegressionTests: XCTestCase {

    // MARK: - CodexParser & Correlation Engine

    func testCodexParserRejectsNodeScriptBypassAndInfraSubcommands() {
        // Node wrappers must NOT bypass Chromium helper flags or app-server/daemon/mcp rejection
        XCTAssertFalse(CodexParser.isCodexCommand("/usr/local/bin/node /opt/homebrew/bin/codex.js --type=renderer"))
        XCTAssertFalse(CodexParser.isCodexCommand("node /opt/homebrew/bin/codex.js app-server"))
        XCTAssertFalse(CodexParser.isCodexCommand("node /opt/homebrew/bin/codex.js daemon"))
        XCTAssertFalse(CodexParser.isCodexCommand("node /opt/homebrew/bin/codex.js mcp-server"))
        XCTAssertFalse(CodexParser.isCodexCommand("node /tmp/other.js /opt/homebrew/bin/codex.js"))
        XCTAssertFalse(CodexParser.isCodexCommand("codex daemon"))
        XCTAssertFalse(CodexParser.isCodexCommand("codex server"))
        XCTAssertFalse(CodexParser.isCodexCommand("codex mcp"))
        XCTAssertFalse(CodexParser.isCodexCommand("codex mcp-server"))

        // User prompt text mentioning Helpers/ or crashpad_handler or daemon must remain accepted
        XCTAssertTrue(CodexParser.isCodexCommand("codex \"fix crashpad_handler in Helpers/\""))
        XCTAssertTrue(CodexParser.isCodexCommand("node /opt/homebrew/bin/codex.js \"refactor daemon and mcp-server docs\""))
    }

    func testCodexImageFlagIsNotTreatedAsInteractivePrompt() async {
        let now = Date()
        let proc = AgentProcess(
            pid: 5101,
            parentPID: 1,
            executable: "/opt/homebrew/bin/codex",
            commandLine: "codex -i screenshot.png",
            workingDirectory: URL(fileURLWithPath: "/tmp/repo"),
            startedAt: now.addingTimeInterval(-60),
            provider: .codex
        )
        let tree = ProcessTree(nodes: [
            ProcessNode(pid: 5101, parentPID: 1, command: proc.commandLine, executable: proc.executable, startedAt: proc.startedAt)
        ])
        let resolver = FixedWorkspaceResolver(name: "repo", path: URL(fileURLWithPath: "/tmp/repo"))
        let engine = DefaultSessionCorrelationEngine()

        let sessions = await engine.correlate(processes: [proc], processTree: tree, workspaceResolver: resolver)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].state, .unknown, "-i is --image, not --interactive")

        let interactiveProc = AgentProcess(
            pid: 5102,
            parentPID: 1,
            executable: "/opt/homebrew/bin/codex",
            commandLine: "codex --interactive",
            workingDirectory: URL(fileURLWithPath: "/tmp/repo"),
            startedAt: now.addingTimeInterval(-60),
            provider: .codex
        )
        let interactiveTree = ProcessTree(nodes: [
            ProcessNode(pid: 5102, parentPID: 1, command: interactiveProc.commandLine, executable: interactiveProc.executable, startedAt: interactiveProc.startedAt)
        ])
        let interactiveSessions = await engine.correlate(processes: [interactiveProc], processTree: interactiveTree, workspaceResolver: resolver)
        XCTAssertEqual(interactiveSessions[0].state, .waiting)
    }

    func testSingleSessionMultipleSubprocessesCollapseButSiblingsStaySeparate() async {
        let now = Date()
        let repoA = URL(fileURLWithPath: "/tmp/repoA")
        let repoB = URL(fileURLWithPath: "/tmp/repoB")
        let resolver = FixedWorkspaceResolver(name: "repo", path: repoA)
        let engine = DefaultSessionCorrelationEngine()

        // Wrapper PID 100 spawns two independent sibling sessions (200 w/ token A, 300 w/o token)
        // and session 200 spawns worker 201 and grandchild 202.
        let wrapper = AgentProcess(pid: 100, parentPID: 1, executable: "codex", commandLine: "codex", workingDirectory: repoA, startedAt: now.addingTimeInterval(-120), provider: .codex)
        let sessA = AgentProcess(pid: 200, parentPID: 100, executable: "codex", commandLine: "codex --session-id tok-a", workingDirectory: repoA, startedAt: now.addingTimeInterval(-100), provider: .codex, sessionIDToken: "tok-a")
        let workerA = AgentProcess(pid: 201, parentPID: 200, executable: "sh", commandLine: "sh -c swift test", workingDirectory: repoA, startedAt: now.addingTimeInterval(-80), provider: .codex)
        let grandchildA = AgentProcess(pid: 202, parentPID: 201, executable: "swift", commandLine: "swift test", workingDirectory: repoA, startedAt: now.addingTimeInterval(-70), provider: .codex)
        let sessB = AgentProcess(pid: 300, parentPID: 100, executable: "codex", commandLine: "codex", workingDirectory: repoB, startedAt: now.addingTimeInterval(-90), provider: .codex)
        let workerB = AgentProcess(pid: 301, parentPID: 300, executable: "sh", commandLine: "sh -c git status", workingDirectory: repoB, startedAt: now.addingTimeInterval(-60), provider: .codex)

        let tree = ProcessTree(nodes: [wrapper, sessA, workerA, grandchildA, sessB, workerB].map {
            ProcessNode(pid: $0.pid, parentPID: $0.parentPID, command: $0.commandLine, executable: $0.executable, startedAt: $0.startedAt)
        })

        let sessions = await engine.correlate(
            processes: [wrapper, sessA, workerA, grandchildA, sessB, workerB],
            processTree: tree,
            workspaceResolver: resolver
        )

        let a = sessions.first(where: { $0.providerSessionID == "tok-a" })
        XCTAssertNotNil(a)
        XCTAssertEqual(Set(a?.associatedProcesses.map(\.pid) ?? []), Set([200, 201, 202]))

        let b = sessions.first(where: { $0.pid == 300 })
        XCTAssertNotNil(b)
        XCTAssertEqual(Set(b?.associatedProcesses.map(\.pid) ?? []), Set([300, 301]))
        XCTAssertNotEqual(a?.id, b?.id)
    }

    // MARK: - Codex & Claude Error Propagation & Transcript Guards

    func testCodexAndClaudeDiscoveryErrorsPreservePriorSessions() async throws {
        struct ToggleCodexDiscoverer: CodexProcessDiscovering, Sendable {
            let state: LockedBox<Result<([AgentProcess], ProcessTree), Error>>
            func findRunningProcesses() async throws -> [CodexProcessInfo] { [] }
            func discoverProcesses() async throws -> (processes: [AgentProcess], processTree: ProcessTree) {
                try state.with { try $0.get() }
            }
        }

        let proc = AgentProcess(
            pid: 9001,
            parentPID: 1,
            executable: "/opt/homebrew/bin/codex",
            commandLine: "codex --session-id codex-real-1",
            workingDirectory: URL(fileURLWithPath: "/tmp/loom"),
            startedAt: Date().addingTimeInterval(-60),
            provider: .codex,
            sessionIDToken: "codex-real-1"
        )
        let tree = ProcessTree(nodes: [ProcessNode(pid: 9001, parentPID: 1, command: proc.commandLine, executable: proc.executable, startedAt: proc.startedAt)])
        let codexBox = LockedBox<Result<([AgentProcess], ProcessTree), Error>>(.success(([proc], tree)))
        let codexProvider = CodexProvider(
            processDiscoverer: ToggleCodexDiscoverer(state: codexBox),
            gitResolver: NilGitResolver()
        )

        let first = try await codexProvider.discoverSessions()
        XCTAssertEqual(first.count, 1)
        XCTAssertNotEqual(first[0].state, .finished)

        codexBox.set(.failure(POSIXError(.EPERM)))
        let afterError = try await codexProvider.discoverSessions()
        XCTAssertEqual(afterError.count, 1)
        XCTAssertNotEqual(afterError[0].state, .finished, "Codex discovery error must not manufacture finished state")
        let codexDiag = await codexProvider.lastDiagnostics()
        XCTAssertEqual(codexDiag?.metadataStatus, .unavailable)
    }

    func testClaudeParserTightLsofAndTailStopAndStaleToolUseWaiting() {
        let lsof = """
        p1234
        n/Users/dev/projects/foo/notes.jsonl
        n/Users/dev/.claude/projects/-Users-dev-repo/real-session.jsonl
        n/Users/dev/Library/Application Support/Claude/claude-code-sessions/.claude/projects/r/sess2.jsonl
        """
        let urls = ClaudeParser.parseLsofOpenTranscripts(lsof)
        XCTAssertEqual(urls.count, 2)
        XCTAssertFalse(urls.contains(where: { $0.path.contains("/projects/foo/") }))

        // max_tokens assistant turn must stop scanning backwards into older tool_use turns
        let tailText = """
        {"type":"assistant","message":{"stop_reason":"tool_use","content":[{"type":"tool_use","name":"Bash","input":{"command":"swift test"}}]}}
        {"type":"assistant","message":{"stop_reason":"max_tokens","content":[{"type":"text","text":"truncated"}]}}
        """
        let parsed = ClaudeParser.parseTranscriptTail(from: tailText)
        XCTAssertNil(parsed?.toolName, "Must not fall back past max_tokens assistant turn")
        XCTAssertTrue(parsed?.isTurnComplete == true)

        // tool_use without active child older than 2s -> .waiting
        let now = Date()
        let toolTail = ClaudeTranscriptTail(toolName: "Bash", toolCommand: "rm -rf /tmp/x")
        XCTAssertEqual(
            ClaudeParser.mapState(hasChildWorkers: false, isStarting: false, isInteractive: false, tail: toolTail, hasTranscript: true, modifiedAt: now.addingTimeInterval(-10), now: now),
            .waiting
        )
        XCTAssertEqual(
            ClaudeParser.mapState(hasChildWorkers: false, isStarting: false, isInteractive: false, tail: toolTail, hasTranscript: true, modifiedAt: now, now: now),
            .working
        )
    }

    // MARK: - Antigravity Multi-Session PID Isolation, CLI Detector, & Parser

    func testAntigravityMultipleDBSessionsDoNotShareAllProcesses() async throws {
        struct TwoProcDiscoverer: AntigravityProcessDiscovering {
            let procs: [AgentProcess]
            func isAntigravityRunning() async -> Bool { true }
            func discoverProcesses() async -> [AgentProcess] { procs }
        }
        struct TwoRecordStore: AntigravityStoreInspecting {
            let records: [AntigravitySessionRecord]
            func fetchActiveSessions() async throws -> [AntigravitySessionRecord] { records }
        }

        let p1 = AgentProcess(pid: 101, executable: "agy", commandLine: "agy", workingDirectory: URL(fileURLWithPath: "/tmp/a"), provider: .antigravity)
        let p2 = AgentProcess(pid: 102, executable: "agy", commandLine: "agy", workingDirectory: URL(fileURLWithPath: "/tmp/b"), provider: .antigravity)
        let r1 = AntigravitySessionRecord(conversationId: "conv-1", title: "One", workspaceURIsJSON: "[\"file:///tmp/a\"]", status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: true, killed: false)
        let r2 = AntigravitySessionRecord(conversationId: "conv-2", title: "Two", workspaceURIsJSON: "[\"file:///tmp/b\"]", status: "CASCADE_RUN_STATUS_RUNNING", notFullyIdle: true, killed: false)

        let provider = AntigravityProvider(
            processDiscoverer: TwoProcDiscoverer(procs: [p1, p2]),
            storeInspector: TwoRecordStore(records: [r1, r2]),
            gitResolver: NilGitResolver()
        )
        let sessions = try await provider.discoverSessions()
        XCTAssertEqual(sessions.count, 2)
        for session in sessions {
            XCTAssertNil(session.pid, "Ambiguous DB sessions must not all receive runningProcesses.first?.pid")
            XCTAssertTrue(session.associatedProcesses.isEmpty)
        }
    }

    func testAntigravityParserRejectsHelpersAndUnrelatedLanguageServer() {
        XCTAssertFalse(AntigravityParser.isAntigravityProcessCommand("/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper.app/Contents/MacOS/Antigravity Helper --type=gpu-process"))
        XCTAssertFalse(AntigravityParser.isAntigravityProcessCommand("/Applications/Antigravity.app/Contents/Frameworks/crashpad_handler --monitor-self"))
        XCTAssertFalse(AntigravityParser.isAntigravityProcessCommand("/usr/local/bin/language_server --workspace /Users/dev/antigravity-demo"))
        XCTAssertTrue(AntigravityParser.isAntigravityProcessCommand("/opt/homebrew/bin/agy_acp_server.par --stdio"))
        XCTAssertTrue(AntigravityParser.isAntigravityProcessCommand("/Applications/Antigravity.app/Contents/Resources/bin/language_server --override_ide_name antigravity"))
    }

    func testAntigravityCLIDetectorMatchesAgyAcpServerAndNoHardcodedModel() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let detector = AntigravityCLIDetector(baseDirectory: tmp)
        XCTAssertNil(detector.readConfiguredModel(), "Must not fabricate hardcoded gemini-3.8-flash when settings.json is absent")

        let start = Date().addingTimeInterval(-30)
        let table: [pid_t: MonitoredProcess] = [
            4444: MonitoredProcess(pid: 4444, ppid: 1, name: "agy_acp_server.par", executablePath: "/opt/homebrew/bin/agy_acp_server.par", cwd: "/tmp/my-repo", startedAt: start)
        ]
        let statuses = detector.detect(processTable: table, t3RootPIDs: [])
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(statuses[0].pid, 4444)
        XCTAssertEqual(statuses[0].startedAt, start)
        XCTAssertNil(statuses[0].modelName)
    }

    // MARK: - T3Code Security & Attribution

    func testT3CodeLoopbackValidationAndStartTimeMismatch() throws {
        XCTAssertNotNil(T3CodeDetector.isLoopbackOriginURL("http://127.0.0.1:3773"))
        XCTAssertNotNil(T3CodeDetector.isLoopbackOriginURL("http://localhost:3773"))
        XCTAssertNotNil(T3CodeDetector.isLoopbackOriginURL("https://[::1]:3773"))
        XCTAssertNil(T3CodeDetector.isLoopbackOriginURL("http://evil.example.com:3773"))
        XCTAssertNil(T3CodeDetector.isLoopbackOriginURL("file:///etc/passwd"))

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let userData = tmp.appendingPathComponent("userdata", isDirectory: true)
        try FileManager.default.createDirectory(at: userData, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let runtimeStart = Date(timeIntervalSince1970: 1_790_000_000)
        let runtime = T3ServerRuntime(
            pid: 7777,
            port: 3773,
            origin: "http://127.0.0.1:3773",
            startedAt: ISO8601DateFormatter().string(from: runtimeStart)
        )
        let data = try JSONEncoder().encode(runtime)
        try data.write(to: userData.appendingPathComponent("server-runtime.json"))

        let detector = T3CodeDetector(baseDirectory: tmp)
        // PID reused with different start time -> rejected
        let reusedTable: [pid_t: MonitoredProcess] = [
            7777: MonitoredProcess(pid: 7777, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/tmp", startedAt: runtimeStart.addingTimeInterval(600))
        ]
        XCTAssertNil(detector.resolveServerRuntime(processTable: reusedTable))

        // PID matching executable and start time -> accepted
        let validTable: [pid_t: MonitoredProcess] = [
            7777: MonitoredProcess(pid: 7777, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/tmp", startedAt: runtimeStart.addingTimeInterval(1))
        ]
        XCTAssertNotNil(detector.resolveServerRuntime(processTable: validTable))
    }

    func testT3CodeProviderCompatibilityAndChildProcessPreservation() async {
        let now = Date()
        let childStart = now.addingTimeInterval(-45)
        let t3Result = T3CodeDetector.DetectionResult(
            sessions: [
                AgentSessionStatus(id: "t3-codex-thread", provider: .t3Code, surface: .gui, projectName: "App", workspacePath: "/tmp/app", state: .working, lastUpdated: now)
            ],
            rootT3PIDs: [500],
            metadataStatus: .available,
            providerBySessionID: ["t3-codex-thread": "codex"]
        )
        let claudeChild = AgentSessionStatus(
            id: "claude-pid-501",
            provider: .claudeCode,
            surface: .t3Orchestrated,
            pid: 501,
            parentT3PID: 500,
            projectName: "App",
            workspacePath: "/tmp/app",
            state: .working,
            lastUpdated: now,
            startedAt: childStart
        )
        let codexChild = AgentSessionStatus(
            id: "codex-pid-502",
            provider: .codex,
            surface: .t3Orchestrated,
            pid: 502,
            parentT3PID: 500,
            projectName: "App",
            workspacePath: "/tmp/app",
            state: .working,
            lastUpdated: now,
            startedAt: childStart
        )

        let provider = T3CodeProvider()
        let sessions = await provider.buildSessions(
            t3Result: t3Result,
            orchestratedChildren: [claudeChild, codexChild],
            duration: 0.01
        )
        // Codex child attaches to codex thread; incompatible Claude child surfaces standalone
        XCTAssertEqual(sessions.count, 2)
        let threadSession = sessions.first(where: { $0.id == "t3-codex-thread" })
        XCTAssertEqual(threadSession?.associatedProcesses.count, 1)
        XCTAssertEqual(threadSession?.associatedProcesses.first?.provider, .codex)
        XCTAssertEqual(threadSession?.associatedProcesses.first?.startedAt, childStart)
    }

    // MARK: - Core Identity, Cache, Reconciler, Transitions, Diagnostics, Widget

    func testSyntheticIDsAndRepeatedTokenEnrichmentDeduplication() {
        XCTAssertTrue(SharedCLIDiscoveryCache.isSyntheticSessionID("codex-pid-123"))
        XCTAssertTrue(SharedCLIDiscoveryCache.isSyntheticSessionID("claude-123"))
        XCTAssertTrue(SharedCLIDiscoveryCache.isSyntheticSessionID("codex-456"))
        XCTAssertTrue(SharedCLIDiscoveryCache.isSyntheticSessionID("antigravity-789"))
        XCTAssertTrue(SharedCLIDiscoveryCache.isSyntheticSessionID("t3-child-codex-pid-123"))
        XCTAssertFalse(SharedCLIDiscoveryCache.isSyntheticSessionID("0b3caa3f-bf06-4f59-a41b-9c7aa8c4aa9a"))
        XCTAssertFalse(SharedCLIDiscoveryCache.isSyntheticSessionID("codex-98c95ead7ccd476aae7aa8ba50350c54"))

        let session = AgentSession(
            id: "sess-1",
            provider: .codex,
            projectName: "Loom",
            projectPath: URL(fileURLWithPath: "/tmp/loom"),
            state: .working,
            pid: 200,
            providerSessionID: "sess-1"
        )
        let status = AgentSessionStatus(
            id: "sess-1",
            provider: .codex,
            surface: .cli,
            pid: 200,
            projectName: "Loom",
            workspacePath: "/tmp/loom",
            modelName: "o3",
            state: .working,
            tokenUsage: TokenUsageSnapshot(inputTokens: 1200)
        )
        let once = SharedCLIDiscoveryCache.enrichSessions([session], with: [status], providerID: .codex, includeModelInSummary: true, appendUnmatchedLiveCLI: false)
        let twice = SharedCLIDiscoveryCache.enrichSessions(once, with: [status], providerID: .codex, includeModelInSummary: true, appendUnmatchedLiveCLI: false)

        let tokenEvidenceCount = twice[0].discoveryEvidence.filter { $0.hasPrefix("Tokens:") }.count
        XCTAssertEqual(tokenEvidenceCount, 1, "Repeated enrichment must not duplicate Tokens evidence")
        XCTAssertEqual(twice[0].summary, once[0].summary)
    }

    func testSharedCacheExcludesT3DescendantViaProcessTreeAndAssociatedPIDs() {
        let table: [pid_t: MonitoredProcess] = [
            10: MonitoredProcess(pid: 10, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/tmp"),
            20: MonitoredProcess(pid: 20, ppid: 10, name: "zsh", executablePath: "/bin/zsh", cwd: "/tmp"),
            30: MonitoredProcess(pid: 30, ppid: 20, name: "codex", executablePath: "/opt/homebrew/bin/codex", cwd: "/tmp")
        ]
        let session = AgentSession(
            id: "codex-30",
            provider: .codex,
            projectName: "Loom",
            state: .working,
            pid: 99,
            associatedProcesses: [AgentProcess(pid: 30, parentPID: 20, executable: "codex", commandLine: "codex", provider: .codex)]
        )
        let filtered = SharedCLIDiscoveryCache.enrichSessions(
            [session],
            with: [],
            providerID: .codex,
            includeModelInSummary: false,
            appendUnmatchedLiveCLI: false,
            processTable: table,
            t3RootPIDs: [10]
        )
        XCTAssertTrue(filtered.isEmpty, "Session whose associatedProcesses contains a T3 descendant must be excluded")
    }

    func testProcessTreeScannerCycleGuardAndDeepChain() {
        // Cycle: 2 -> 3 -> 2
        let cycleTable: [pid_t: MonitoredProcess] = [
            2: MonitoredProcess(pid: 2, ppid: 3, name: "a", executablePath: "/a", cwd: nil),
            3: MonitoredProcess(pid: 3, ppid: 2, name: "b", executablePath: "/b", cwd: nil)
        ]
        XCTAssertNil(ProcessTreeScanner.findAncestor(of: 2, in: cycleTable, matching: [999]))

        // Deep chain of depth 15 (> old limit 8)
        var deepTable: [pid_t: MonitoredProcess] = [
            100: MonitoredProcess(pid: 100, ppid: 1, name: "t3code", executablePath: "/t3code", cwd: nil)
        ]
        for pid: pid_t in 101...115 {
            deepTable[pid] = MonitoredProcess(pid: pid, ppid: pid - 1, name: "sh", executablePath: "/bin/sh", cwd: nil)
        }
        XCTAssertEqual(ProcessTreeScanner.findAncestor(of: 115, in: deepTable, matching: [100]), 100)
    }

    func testReconcilerQualifiedKeysSyntheticRestartGuardAndClearsDepartedPID() async {
        let reconciler = SessionLifecycleReconciler(retentionWindow: 60, staleThreshold: 120)
        let t0 = Date()

        let codex = AgentSession(id: "shared-id", provider: .codex, projectName: "A", state: .working, startedAt: t0, pid: 111, providerSessionID: "codex-pid-111")
        let claude = AgentSession(id: "shared-id", provider: .claude, projectName: "B", state: .working, startedAt: t0, pid: 222, providerSessionID: "claude-pid-222")

        let c1 = await reconciler.reconcile(newSessions: [codex, claude], now: t0)
        XCTAssertEqual(c1.count, 2, "Identical IDs across providers must remain distinct")

        // Synthetic ID must not correlate across restart
        let syntheticNext = AgentSession(id: "codex-333", provider: .codex, projectName: "A", state: .working, startedAt: t0.addingTimeInterval(10), pid: 333, providerSessionID: "codex-pid-111")
        let c2 = await reconciler.reconcile(newSessions: [syntheticNext], now: t0.addingTimeInterval(10))
        let departedCodex = c2.first(where: { $0.id == "shared-id" && $0.provider == .codex })
        XCTAssertEqual(departedCodex?.state, .finished)
        XCTAssertNil(departedCodex?.pid, "Departed finished session must clear PID")
        XCTAssertNotNil(c2.first(where: { $0.id == "codex-333" }), "Synthetic providerSessionID must not collapse onto prior session")

        // At t0 + 100: codex-111/claude-222 expired; codex-333 just departed -> finished
        let c3 = await reconciler.reconcile(newSessions: [], now: t0.addingTimeInterval(100))
        XCTAssertEqual(c3.count, 1)
        XCTAssertEqual(c3[0].id, "codex-333")
        XCTAssertEqual(c3[0].state, .finished)
        XCTAssertNil(c3[0].pid)

        // At t0 + 200: codex-333 also expired
        let exp = await reconciler.reconcile(newSessions: [], now: t0.addingTimeInterval(200))
        XCTAssertTrue(exp.isEmpty)

        // Nil-timestamp finished session gets stamped once and expires after retentionWindow
        let nilFinished = AgentSession(id: "nil-fin", provider: .codex, projectName: "A", state: .finished, startedAt: nil, lastActivityAt: nil)
        _ = await reconciler.reconcile(newSessions: [nilFinished], now: t0.addingTimeInterval(300))
        let stamped = await reconciler.reconcile(newSessions: [], now: t0.addingTimeInterval(310))
        XCTAssertEqual(stamped.count, 1)
        XCTAssertNotNil(stamped[0].lastActivityAt)
        let expiredNil = await reconciler.reconcile(newSessions: [], now: t0.addingTimeInterval(400))
        XCTAssertTrue(expiredNil.isEmpty)
    }

    func testTransitionDetectorRemoveProviderPreventsFalseFinishedAlert() {
        let detector = SessionTransitionDetector()
        let t0 = Date()
        let sCodex = AgentSession(id: "same", provider: .codex, projectName: "A", state: .working, startedAt: t0)
        let sClaude = AgentSession(id: "same", provider: .claude, projectName: "B", state: .working, startedAt: t0)

        XCTAssertTrue(detector.detectTransitions(currentSessions: [sCodex, sClaude], observedAt: t0).isEmpty)

        detector.removeProvider(.codex)
        let events = detector.detectTransitions(currentSessions: [sClaude], observedAt: t0.addingTimeInterval(5))
        XCTAssertTrue(events.isEmpty, "Disabling a provider must not fire false finished alerts")
    }

    func testDiagnosticsZeroOverZeroAndMetadataUnavailableWarningAndWidgetContentEquality() {
        XCTAssertEqual(ProviderDiscoveryDiagnostics.workspaceResolutionText(resolved: 0, sessionCount: 0), "0/0 resolved")
        XCTAssertEqual(ProviderDiscoveryDiagnostics.workspaceResolutionText(resolved: 1, sessionCount: 2), "1/2 resolved")

        let diag = ProviderDiscoveryDiagnostics(processesDetected: 1, logicalSessions: 0, workspacesResolved: 0, metadataStatus: .unavailable, metadataError: "db error")
        let snap = ProviderSnapshot(providerID: .t3Code, displayName: "T3 Code", availability: .available, diagnostics: diag, isEnabled: true)
        XCTAssertTrue(snap.hasWarning, "metadataStatus == .unavailable must surface warning")

        let w1 = LoomWidgetSnapshot(timestamp: Date(timeIntervalSince1970: 100), activeSessionCount: 1, attentionSessionCount: 0, totalSessionCount: 1, providerSummaries: [])
        let w2 = LoomWidgetSnapshot(timestamp: Date(timeIntervalSince1970: 200), activeSessionCount: 1, attentionSessionCount: 0, totalSessionCount: 1, providerSummaries: [])
        XCTAssertTrue(w1.hasSameContent(as: w2), "Unchanged widget snapshot content ignoring timestamp must match")
    }
}

// MARK: - Helpers

private struct FixedWorkspaceResolver: WorkspaceResolving, Sendable {
    let name: String
    let path: URL
    func resolveWorkspace(for process: AgentProcess, parent: AgentProcess?, explicitMetadataURL: URL?) async -> ResolvedWorkspace {
        ResolvedWorkspace(projectName: name, projectPath: path, branch: nil)
    }
}

private struct NilGitResolver: GitRepositoryResolving, Sendable {
    func resolveRepository(for directoryURL: URL) async -> GitRepositoryInfo? { nil }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func with<R>(_ body: (T) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(value)
    }
}

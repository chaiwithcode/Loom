//
//  PhaseCDiscoveryAndPerfTests.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import XCTest
import os
@testable import LoomCore

final class PhaseCDiscoveryAndPerfTests: XCTestCase {

    // MARK: - WorkspaceKey

    func testWorkspaceKeyNormalizationEdgeCases() {
        let fakeHome = URL(fileURLWithPath: "/Users/tester", isDirectory: true)

        XCTAssertNil(WorkspaceKey.normalize(nil, homeDirectory: fakeHome))
        XCTAssertNil(WorkspaceKey.normalize("", homeDirectory: fakeHome))
        XCTAssertNil(WorkspaceKey.normalize("   \n\t  ", homeDirectory: fakeHome))
        XCTAssertNil(WorkspaceKey.normalize("relative/path", homeDirectory: fakeHome))
        XCTAssertNil(WorkspaceKey.normalize("/", homeDirectory: fakeHome))
        XCTAssertNil(WorkspaceKey.normalize("/.", homeDirectory: fakeHome))
        XCTAssertNil(WorkspaceKey.normalize("//", homeDirectory: fakeHome))
        XCTAssertNil(WorkspaceKey.normalize("/a/..", homeDirectory: fakeHome))

        XCTAssertNil(WorkspaceKey.normalize("~", excludingHome: true, homeDirectory: fakeHome))
        XCTAssertEqual(WorkspaceKey.normalize("~", excludingHome: false, homeDirectory: fakeHome), "/Users/tester")
        XCTAssertEqual(WorkspaceKey.normalize("~/repo/", excludingHome: true, homeDirectory: fakeHome), "/Users/tester/repo")
        XCTAssertEqual(WorkspaceKey.normalize("  ~/my/../repo/  ", excludingHome: true, homeDirectory: fakeHome), "/Users/tester/repo")
        XCTAssertNil(WorkspaceKey.normalize("  /Users/tester  ", excludingHome: true, homeDirectory: fakeHome))
        XCTAssertEqual(WorkspaceKey.normalize("/Users/tester", excludingHome: false, homeDirectory: fakeHome), "/Users/tester")

        // Symlink resolution (/tmp -> /private/tmp on macOS)
        let resolvedTmp = WorkspaceKey.normalize("/tmp", resolveSymlinks: true, excludingHome: false, homeDirectory: fakeHome)
        let resolvedPrivateTmp = WorkspaceKey.normalize("/private/tmp", resolveSymlinks: true, excludingHome: false, homeDirectory: fakeHome)
        XCTAssertEqual(resolvedTmp, resolvedPrivateTmp)
    }

    // MARK: - JSONLProviderParsers

    func testJSONLProviderParsersDottedModelTurnContextNilIDAndToolReset() {
        // 1. Codex: turn_context must NOT overwrite sessionID set by session_meta
        let metaLine = Data(#"{"type":"session_meta","payload":{"id":"real-session-123","cwd":"/tmp/repo","model":"o3"}}"#.utf8)
        let turnCtxLine = Data(#"{"type":"turn_context","payload":{"id":"turn-999","cwd":"/tmp/repo2","model":"gpt-5"}}"#.utf8)
        let codexSnap = JSONLSnapshot(headLines: [metaLine, turnCtxLine], tailLines: [turnCtxLine], fileSize: 256, modifiedAt: Date())
        let codexParsed = JSONLProviderParsers.parseCodex(snapshot: codexSnap)
        XCTAssertEqual(codexParsed.sessionID, "real-session-123")
        XCTAssertEqual(codexParsed.cwd, "/tmp/repo2")
        XCTAssertEqual(codexParsed.model, "gpt-5")

        // 2. Claude: small file uses tailLines only (no double decoding) and accumulates nil message.id usage
        let dupLine = Data(#"{"type":"assistant","sessionId":"c-1","message":{"model":"claude-sonnet-4","usage":{"input_tokens":100,"output_tokens":20}}}"#.utf8)
        let claudeSmall = JSONLSnapshot(headLines: [dupLine], tailLines: [dupLine], fileSize: 200, modifiedAt: Date())
        let claudeParsed = JSONLProviderParsers.parseClaude(snapshot: claudeSmall)
        XCTAssertEqual(claudeParsed.deduplicatedUsage.inputTokens, 100, "Small file must decode tailLines only without doubling anonymous usage")
        XCTAssertEqual(claudeParsed.deduplicatedUsage.outputTokens, 20)

        // 3. Antigravity: dotted model name (gemini-2.5-pro) preserved & stale lastToolNames cleared on non-planner steps
        let step1 = Data(#"{"step_index":1,"type":"PLANNER_RESPONSE","content":"Running as gemini-2.5-pro.","tool_calls":[{"name":"ask_question"}],"created_at":"2026-12-29T12:00:00.500Z"}"#.utf8)
        let step2 = Data(#"{"step_index":2,"type":"USER_INPUT","content":"yes","created_at":"2026-12-29T12:01:00Z"}"#.utf8)
        let agySnap = JSONLSnapshot(headLines: [], tailLines: [step1, step2], fileSize: 300, modifiedAt: Date())
        let agyParsed = JSONLProviderParsers.parseAntigravity(snapshot: agySnap)
        XCTAssertEqual(agyParsed.model, "gemini-2.5-pro")
        XCTAssertTrue(agyParsed.lastToolNames.isEmpty, "Non-planner step without tool_calls must clear stale lastToolNames")
        XCTAssertNotNil(agyParsed.lastCreatedAt)
    }

    // MARK: - ProcessTree

    func testProcessTreeTokenExtractionHostAppDedupAndAppBundleSpaces() {
        // Empty `=` and unclosed quote guards
        XCTAssertNil(ProcessTree.extractSessionIDToken(from: "codex --session-id= --model gpt-5"))
        XCTAssertNil(ProcessTree.extractSessionIDToken(from: "codex --session-id= next-word"))
        XCTAssertNil(ProcessTree.extractSessionIDToken(from: "codex --session-id \"unclosed-quote"))
        XCTAssertEqual(ProcessTree.extractSessionIDToken(from: "codex --session-id=abc-123"), "abc-123")

        // `cursor` substring in path/args must NOT misclassify Terminal as Cursor
        let nodes: [ProcessNode] = [
            ProcessNode(pid: 10, parentPID: 1, command: "/Applications/iTerm.app/Contents/MacOS/iTerm2 --dir /Users/dev/cursor-utils", executable: "/Applications/iTerm.app/Contents/MacOS/iTerm2"),
            ProcessNode(pid: 20, parentPID: 10, command: "codex --cwd /Users/dev/cursor-utils", executable: "/opt/homebrew/bin/codex"),
            // Duplicate PID 20 must not duplicate children[10]
            ProcessNode(pid: 20, parentPID: 10, command: "codex --cwd /Users/dev/cursor-utils", executable: "/opt/homebrew/bin/codex"),
            ProcessNode(pid: 30, parentPID: 20, command: "sh -c swift test", executable: "/bin/sh")
        ]
        let tree = ProcessTree(nodes: nodes)
        XCTAssertEqual(tree.resolveHostApp(for: 20), .terminal)
        XCTAssertEqual(tree.children(of: 10).map(\.pid), [20], "Duplicate PID must not duplicate child edge")
        XCTAssertEqual(tree.descendants(of: 10).map(\.pid), [20, 30])

        // Unquoted .app bundle with spaces preserved in parsePsOutput
        let psLine = "1234 1 Tue Dec 29 12:00:00 2026 /Applications/T3 Code.app/Contents/MacOS/T3 Code --port 3773"
        let parsed = ProcessTree.parsePsOutput(psLine)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].executable, "/Applications/T3 Code.app/Contents/MacOS/T3 Code")
    }

    // MARK: - SharedProcessSnapshotCache Coalescing

    func testSharedProcessSnapshotCacheCoalescesConcurrentScansAndHonorsTTL() async throws {
        let scanCount = OSAllocatedUnfairLock(initialState: 0)
        let cache = SharedProcessSnapshotCache(cacheTTL: 5.0) {
            scanCount.withLock { $0 += 1 }
            try? await Task.sleep(nanoseconds: 50_000_000)
            let proc = MonitoredProcess(pid: 100, ppid: 1, name: "codex", executablePath: "/opt/homebrew/bin/codex", cwd: "/tmp/repo", commandLine: "codex")
            return ProcessTableSnapshot.from(monitoredProcesses: [100: proc])
        }

        async let s1 = cache.snapshot()
        async let s2 = cache.snapshot()
        async let s3 = cache.snapshot()
        let results = try await [s1, s2, s3]
        XCTAssertEqual(results.count, 3)
        XCTAssertEqual(scanCount.withLock { $0 }, 1, "Concurrent callers must coalesce into a single scan")

        // Cached within TTL
        _ = try await cache.snapshot()
        XCTAssertEqual(scanCount.withLock { $0 }, 1)

        // Forced refresh triggers second scan
        _ = try await cache.snapshot(forceRefresh: true)
        XCTAssertEqual(scanCount.withLock { $0 }, 2)
    }

    // MARK: - SessionStore Single Transition Evaluation & Demo Isolation

    @MainActor
    func testSessionStoreDemoIsolationAndSingleTransitionAndCancelledPreservation() async {
        final class ScriptedProvider: AgentProvider, @unchecked Sendable {
            let id: ProviderID = .codex
            let displayName: String = "Codex"
            let state = OSAllocatedUnfairLock<Result<[AgentSession], Error>>(initialState: .success([]))
            func availability() async -> ProviderAvailability { .available }
            func discoverSessions() async throws -> [AgentSession] { try state.withLock { try $0.get() } }
        }

        // 1. Demo fixture must NOT evaluate transitions or emit monitoring events
        let demoProvider = ScriptedProvider()
        let demoStore = SessionStore(providers: [demoProvider], fixture: .mock)
        var demoEvents: [MonitoringEvent] = []
        demoStore.onMonitoringEvent = { demoEvents.append($0) }

        let sWorking = AgentSession(id: "s-1", provider: .codex, projectName: "Demo", state: .working)
        let sWaiting = AgentSession(id: "s-1", provider: .codex, projectName: "Demo", state: .waiting)
        demoProvider.state.withLock { $0 = .success([sWorking]) }
        await demoStore.refreshLiveness()
        demoProvider.state.withLock { $0 = .success([sWaiting]) }
        await demoStore.refreshLiveness()
        XCTAssertTrue(demoEvents.isEmpty, "Demo fixture must never emit monitoring events")

        // 2. Live store emits exactly one transition event, and cancellation preserves session without false finished
        let liveProvider = ScriptedProvider()
        let detector = SessionTransitionDetector()
        let liveStore = SessionStore(providers: [liveProvider], fixture: .standard, transitionDetector: detector)
        var liveEvents: [MonitoringEvent] = []
        liveStore.onMonitoringEvent = { liveEvents.append($0) }

        liveProvider.state.withLock { $0 = .success([sWorking]) }
        await liveStore.refreshLiveness()
        XCTAssertTrue(liveEvents.isEmpty, "Initial seed must emit 0 events")

        liveProvider.state.withLock { $0 = .success([sWaiting]) }
        await liveStore.refreshLiveness()
        XCTAssertEqual(liveEvents.count, 1, "Single transition detector must emit exactly 1 waiting event")

        liveProvider.state.withLock { $0 = .failure(CancellationError()) }
        await liveStore.refreshLiveness()
        XCTAssertEqual(liveEvents.count, 1, "Cancelled discovery must not emit false finished event")
        XCTAssertEqual(liveStore.snapshot(for: .codex)?.sessions.first?.id, "s-1")
    }

    // MARK: - Privacy Redaction on Safe Lifecycle Evidence

    func testSafeDiscoveryEvidencePreservesLifecycleBulletsAndRedactsPathsAndSecrets() {
        let mixedEvidence = [
            "Surface: CLI",
            "State: Waiting (awaiting user input)",
            "Model: gemini-2.5-pro",
            "Tokens: 1.2K tok (in: 1000, cached: 100, out: 100)",
            "Orchestrated child CLIs: 2",
            "Workspace: ~/Desktop/Projects/secret-repo",
            "State: Failed (/Users/alice/repo/script.sh crashed)",
            "Model: sk-1234567890abcdef",
            "Activity from transcript tool_use: 'Bash (cat ~/.ssh/id_rsa)'",
            "Branch: feature/private-client",
            "Provider session token: session-uuid-123",
            "State: Working\n/Users/alice/injected"
        ]

        let visible = LoomSettings.safeDiscoveryEvidence(mixedEvidence, hidePaths: true)
        XCTAssertEqual(visible, [
            "Surface: CLI",
            "State: Waiting (awaiting user input)",
            "Model: gemini-2.5-pro",
            "Tokens: 1.2K tok (in: 1000, cached: 100, out: 100)",
            "Orchestrated child CLIs: 2"
        ])

        // When privacy mode is off, all evidence lines remain visible
        XCTAssertEqual(LoomSettings.safeDiscoveryEvidence(mixedEvidence, hidePaths: false), mixedEvidence)
    }
}

//
//  CodexCLIDetectorTests.swift
//  LoomCoreTests
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Darwin
import Foundation
@testable import LoomCore
import XCTest

final class CodexCLIDetectorTests: XCTestCase {
    var temporaryDirectory: URL!

    override func setUp() {
        super.setUp()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexCLIDetectorTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let temporaryDirectory = temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        super.tearDown()
    }

    func testFindLiveCodexProcessesAndT3Deduplication() {
        let detector = CodexCLIDetector(baseDirectory: temporaryDirectory)

        let t3PID: pid_t = 500
        let standaloneCodexPID: pid_t = 600
        let t3ChildCodexPID: pid_t = 700
        let otherPID: pid_t = 800

        let table: [pid_t: MonitoredProcess] = [
            t3PID: MonitoredProcess(pid: t3PID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/tmp"),
            standaloneCodexPID: MonitoredProcess(pid: standaloneCodexPID, ppid: 1, name: "codex", executablePath: "/usr/local/bin/codex", cwd: "/Users/dev/standalone"),
            t3ChildCodexPID: MonitoredProcess(pid: t3ChildCodexPID, ppid: t3PID, name: "codex", executablePath: "/usr/local/bin/codex", cwd: "/Users/dev/t3project"),
            otherPID: MonitoredProcess(pid: otherPID, ppid: 1, name: "zsh", executablePath: "/bin/zsh", cwd: "/tmp")
        ]

        let t3AncestorPIDs: Set<pid_t> = [t3PID]
        let processes = detector.findLiveCodexProcesses(table: table, t3AncestorPIDs: t3AncestorPIDs)

        XCTAssertEqual(processes.count, 2)

        let standalone = try? XCTUnwrap(processes.first(where: { $0.pid == standaloneCodexPID }))
        XCTAssertEqual(standalone?.surface, .cli)
        XCTAssertNil(standalone?.parentT3PID)

        let child = try? XCTUnwrap(processes.first(where: { $0.pid == t3ChildCodexPID }))
        XCTAssertEqual(child?.surface, .t3Orchestrated)
        XCTAssertEqual(child?.parentT3PID, t3PID)
    }

    func testDetectSessionsAndCumulativeDailyTokenCalculation() throws {
        let calendar = Calendar.current
        let now = Date()
        let year = String(format: "%04d", calendar.component(.year, from: now))
        let month = String(format: "%02d", calendar.component(.month, from: now))
        let day = String(format: "%02d", calendar.component(.day, from: now))

        let dayDir = temporaryDirectory
            .appendingPathComponent("sessions")
            .appendingPathComponent(year)
            .appendingPathComponent(month)
            .appendingPathComponent(day)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        // Session 1: Has multiple token_count lines (cumulative).
        // Line 1: meta
        // Line 2: turn 1 (total 100)
        // Line 3: turn 2 (total 350)
        let session1URL = dayDir.appendingPathComponent("rollout-2026-10-31T10-00-00-session-1.jsonl")
        let session1Content = """
        {"timestamp": "2026-10-31T10:00:00Z", "type": "session_meta", "payload": {"id": "session-1", "cwd": "/Users/dev/ProjectA", "model": "o3"}}
        {"timestamp": "2026-10-31T10:01:00Z", "type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {"input_tokens": 80, "cached_input_tokens": 10, "output_tokens": 10, "reasoning_output_tokens": 0, "total_tokens": 100}}}}
        {"timestamp": "2026-10-31T10:02:00Z", "type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {"input_tokens": 250, "cached_input_tokens": 50, "output_tokens": 50, "reasoning_output_tokens": 10, "total_tokens": 350}}}}

        """
        try session1Content.data(using: .utf8)?.write(to: session1URL)

        // Session 2: Another session with final cumulative tokens: 200
        let session2URL = dayDir.appendingPathComponent("rollout-2026-10-31T11-00-00-session-2.jsonl")
        let session2Content = """
        {"timestamp": "2026-10-31T11:00:00Z", "type": "session_meta", "payload": {"id": "session-2", "cwd": "/Users/dev/ProjectB", "model": "o3-mini"}}
        {"timestamp": "2026-10-31T11:01:00Z", "type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {"input_tokens": 150, "cached_input_tokens": 20, "output_tokens": 30, "reasoning_output_tokens": 5, "total_tokens": 200}}}}

        """
        try session2Content.data(using: .utf8)?.write(to: session2URL)

        let detector = CodexCLIDetector(baseDirectory: temporaryDirectory)

        // Process running on ProjectA
        let runningPID: pid_t = 12345
        let table: [pid_t: MonitoredProcess] = [
            runningPID: MonitoredProcess(pid: runningPID, ppid: 1, name: "codex", executablePath: "/usr/local/bin/codex", cwd: "/Users/dev/ProjectA")
        ]

        let sessions = detector.detectSessions(table: table)
        XCTAssertEqual(sessions.count, 2)

        let s1 = try XCTUnwrap(sessions.first(where: { $0.sessionID == "session-1" }))
        XCTAssertEqual(s1.pid, runningPID)
        XCTAssertEqual(s1.state, .working)
        XCTAssertEqual(s1.cwd, "/Users/dev/ProjectA")
        XCTAssertEqual(s1.model, "o3")
        XCTAssertEqual(s1.tokenUsage?.inputTokens, 250)
        XCTAssertEqual(s1.tokenUsage?.outputTokens, 50)

        let s2 = try XCTUnwrap(sessions.first(where: { $0.sessionID == "session-2" }))
        XCTAssertNil(s2.pid)
        XCTAssertEqual(s2.state, .inactive)
        XCTAssertEqual(s2.tokenUsage?.inputTokens, 150)

        // Daily token sum must take session1 max (250 in, 50 cached, 50 out, 10 reasoning) + session2 max (150 in, 20 cached, 30 out, 5 reasoning)
        // NOT summing session1's intermediate line!
        // Expected Input: 250 + 150 = 400
        // Expected Cached: 50 + 20 = 70
        // Expected Output: 50 + 30 = 80
        // Expected Reasoning: 10 + 5 = 15
        let dailyTokens = detector.computeDailyTokenUsage(calendar: calendar, now: now)
        XCTAssertEqual(dailyTokens.inputTokens, 400)
        XCTAssertEqual(dailyTokens.cachedInputTokens, 70)
        XCTAssertEqual(dailyTokens.outputTokens, 80)
        XCTAssertEqual(dailyTokens.reasoningTokens, 15)
        XCTAssertEqual(dailyTokens.totalTokens, 400 + 70 + 80 + 15)
    }

    func testDetectMethodWithOrchestrationAndInactive() throws {
        let calendar = Calendar.current
        let now = Date()
        let year = String(format: "%04d", calendar.component(.year, from: now))
        let month = String(format: "%02d", calendar.component(.month, from: now))
        let day = String(format: "%02d", calendar.component(.day, from: now))

        let dayDir = temporaryDirectory
            .appendingPathComponent("sessions")
            .appendingPathComponent(year)
            .appendingPathComponent(month)
            .appendingPathComponent(day)
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let sessionURL = dayDir.appendingPathComponent("rollout-2026-10-31T12-00-00-session-active.jsonl")
        let sessionContent = """
        {"timestamp": "2026-10-31T12:00:00Z", "type": "session_meta", "payload": {"id": "session-active", "cwd": "/Users/dev/t3project", "model": "o3"}}
        {"timestamp": "2026-10-31T12:01:00Z", "type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {"input_tokens": 100, "cached_input_tokens": 10, "output_tokens": 20, "reasoning_output_tokens": 5, "total_tokens": 135}}}}

        """
        try sessionContent.data(using: .utf8)?.write(to: sessionURL)

        let t3PID: pid_t = 500
        let codexPID: pid_t = 700
        let table: [pid_t: MonitoredProcess] = [
            t3PID: MonitoredProcess(pid: t3PID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/tmp"),
            codexPID: MonitoredProcess(pid: codexPID, ppid: t3PID, name: "codex", executablePath: "/usr/local/bin/codex", cwd: "/Users/dev/t3project")
        ]

        let detector = CodexCLIDetector(baseDirectory: temporaryDirectory)
        let results = detector.detect(processTable: table, t3RootPIDs: [t3PID])

        XCTAssertFalse(results.isEmpty)
        let active = try XCTUnwrap(results.first(where: { $0.pid == codexPID }))
        XCTAssertEqual(active.surface, .t3Orchestrated)
        XCTAssertEqual(active.parentT3PID, t3PID)
        XCTAssertEqual(active.workspacePath, "/Users/dev/t3project")
        XCTAssertEqual(active.projectName, "t3project")
        XCTAssertEqual(active.modelName, "o3")
        XCTAssertEqual(active.tokenUsage?.inputTokens, 100)
    }

    func testDetectRefusesAmbiguousSharedCWDBinding() throws {
        let calendar = Calendar.current
        let now = Date()
        let dayDir = temporaryDirectory
            .appendingPathComponent("sessions")
            .appendingPathComponent(String(format: "%04d", calendar.component(.year, from: now)))
            .appendingPathComponent(String(format: "%02d", calendar.component(.month, from: now)))
            .appendingPathComponent(String(format: "%02d", calendar.component(.day, from: now)))
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)

        let url1 = dayDir.appendingPathComponent("rollout-2026-12-29T10-00-00-s1.jsonl")
        let content1 = """
        {"timestamp": "2026-12-29T10:00:00Z", "type": "session_meta", "payload": {"id": "sess-1", "cwd": "/Users/dev/SharedRepo", "model": "o3"}}
        {"timestamp": "2026-12-29T10:01:00Z", "type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {"input_tokens": 500, "cached_input_tokens": 0, "output_tokens": 100, "reasoning_output_tokens": 0, "total_tokens": 600}}}}
        """
        try (content1 + "\n").data(using: .utf8)?.write(to: url1)

        let url2 = dayDir.appendingPathComponent("rollout-2026-12-29T10-05-00-s2.jsonl")
        let content2 = """
        {"timestamp": "2026-12-29T10:05:00Z", "type": "session_meta", "payload": {"id": "sess-2", "cwd": "/Users/dev/SharedRepo", "model": "o3-mini"}}
        {"timestamp": "2026-12-29T10:06:00Z", "type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {"input_tokens": 200, "cached_input_tokens": 0, "output_tokens": 50, "reasoning_output_tokens": 0, "total_tokens": 250}}}}
        """
        try (content2 + "\n").data(using: .utf8)?.write(to: url2)

        let table: [pid_t: MonitoredProcess] = [
            101: MonitoredProcess(pid: 101, ppid: 1, name: "codex", executablePath: "/usr/local/bin/codex", cwd: "/Users/dev/SharedRepo"),
            102: MonitoredProcess(pid: 102, ppid: 1, name: "codex", executablePath: "/usr/local/bin/codex", cwd: "/Users/dev/SharedRepo")
        ]

        let detector = CodexCLIDetector(baseDirectory: temporaryDirectory)
        let results = detector.detect(processTable: table, t3RootPIDs: [])

        let p1 = try XCTUnwrap(results.first(where: { $0.pid == 101 }))
        let p2 = try XCTUnwrap(results.first(where: { $0.pid == 102 }))
        XCTAssertEqual(p1.id, "codex-pid-101")
        XCTAssertEqual(p2.id, "codex-pid-102")
        XCTAssertNil(p1.modelName, "Ambiguous shared repo path must not assign model metadata")
        XCTAssertNil(p2.modelName, "Ambiguous shared repo path must not assign model metadata")
        XCTAssertNil(p1.tokenUsage, "Ambiguous shared repo path must not assign token usage")
        XCTAssertNil(p2.tokenUsage, "Ambiguous shared repo path must not assign token usage")
    }

    func testEnrichSessionsStrictCorrelationAndGuards() {
        let sharedURL = URL(fileURLWithPath: "/Users/dev/SharedRepo")
        let t0 = Date(timeIntervalSince1970: 1_790_000_000)

        let sessionA = AgentSession(
            id: "sess-a",
            provider: .codex,
            projectName: "SharedRepo",
            projectPath: sharedURL,
            state: .working,
            startedAt: t0,
            summary: "Session A",
            pid: 1001,
            providerSessionID: "sess-a"
        )
        let sessionB = AgentSession(
            id: "sess-b",
            provider: .codex,
            projectName: "SharedRepo",
            projectPath: sharedURL,
            state: .working,
            startedAt: t0,
            summary: "Session B",
            pid: 1002,
            providerSessionID: "sess-b"
        )

        // 1. Inactive and T3-orchestrated statuses must be ignored; exact sessionID matches even on shared path
        let statuses: [AgentSessionStatus] = [
            AgentSessionStatus(
                id: "sess-inactive",
                provider: .codex,
                surface: .cli,
                pid: nil,
                projectName: "SharedRepo",
                workspacePath: sharedURL.path,
                modelName: "should-ignore-inactive",
                state: .inactive,
                tokenUsage: TokenUsageSnapshot(inputTokens: 999)
            ),
            AgentSessionStatus(
                id: "sess-t3",
                provider: .codex,
                surface: .t3Orchestrated,
                pid: 1002,
                parentT3PID: 99,
                projectName: "SharedRepo",
                workspacePath: sharedURL.path,
                modelName: "should-ignore-t3",
                state: .working,
                tokenUsage: TokenUsageSnapshot(inputTokens: 888)
            ),
            AgentSessionStatus(
                id: "sess-a",
                provider: .codex,
                surface: .cli,
                pid: 1001,
                projectName: "SharedRepo",
                workspacePath: sharedURL.path,
                modelName: "o3",
                state: .working,
                tokenUsage: TokenUsageSnapshot(inputTokens: 300, outputTokens: 50),
                startedAt: t0
            )
        ]

        let enriched = SharedCLIDiscoveryCache.enrichSessions(
            [sessionA, sessionB],
            with: statuses,
            providerID: .codex,
            includeModelInSummary: true,
            appendUnmatchedLiveCLI: false
        )

        XCTAssertEqual(enriched.count, 1, "T3-orchestrated PID 1002 must be excluded from standalone Codex list")
        XCTAssertEqual(enriched[0].id, "sess-a")
        XCTAssertTrue(enriched[0].summary?.contains("o3") == true)
        XCTAssertTrue(enriched[0].summary?.contains("350 tok") == true)
        XCTAssertFalse(enriched[0].summary?.contains("should-ignore") == true)

        // 2. Conflicting PID must NEVER match by shared path alone
        let conflictingStatus = AgentSessionStatus(
            id: "codex-pid-2099",
            provider: .codex,
            surface: .cli,
            pid: 2099,
            projectName: "SharedRepo",
            workspacePath: sharedURL.path,
            modelName: "wrong-pid-model",
            state: .working,
            tokenUsage: TokenUsageSnapshot(inputTokens: 777)
        )
        let afterConflict = SharedCLIDiscoveryCache.enrichSessions(
            [sessionA],
            with: [conflictingStatus],
            providerID: .codex,
            includeModelInSummary: true,
            appendUnmatchedLiveCLI: true
        )
        XCTAssertEqual(afterConflict.count, 2, "Distinct live PID must be preserved as separate session")
        let aAfter = try? XCTUnwrap(afterConflict.first(where: { $0.id == "sess-a" }))
        XCTAssertFalse(aAfter?.summary?.contains("wrong-pid-model") == true)

        // 3. PID reuse guard: same PID with conflicting actual startedAt must NOT enrich
        let reusedPIDStatus = AgentSessionStatus(
            id: "codex-pid-1001",
            provider: .codex,
            surface: .cli,
            pid: 1001,
            projectName: "SharedRepo",
            workspacePath: sharedURL.path,
            modelName: "reused-pid-model",
            state: .working,
            tokenUsage: TokenUsageSnapshot(inputTokens: 555),
            startedAt: t0.addingTimeInterval(3600)
        )
        let afterReuse = SharedCLIDiscoveryCache.enrichSessions(
            [sessionA],
            with: [reusedPIDStatus],
            providerID: .codex,
            includeModelInSummary: true,
            appendUnmatchedLiveCLI: false
        )
        XCTAssertFalse(afterReuse[0].summary?.contains("reused-pid-model") == true)
    }
}

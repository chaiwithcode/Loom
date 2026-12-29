//
//  AntigravityCLIDetectorTests.swift
//  LoomCoreTests
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Darwin
import Foundation
import SQLite3
@testable import LoomCore
import XCTest

final class AntigravityCLIDetectorTests: XCTestCase {
    var temporaryDirectory: URL!

    override func setUp() {
        super.setUp()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AntigravityCLIDetectorTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let temporaryDirectory = temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        super.tearDown()
    }

    func testFindLiveAntigravityProcessesAndT3Deduplication() {
        let detector = AntigravityCLIDetector(baseDirectory: temporaryDirectory)

        let t3PID: pid_t = 1000
        let standaloneAgyPID: pid_t = 2000
        let t3ChildAgyPID: pid_t = 3000

        let table: [pid_t: MonitoredProcess] = [
            t3PID: MonitoredProcess(pid: t3PID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/tmp"),
            standaloneAgyPID: MonitoredProcess(pid: standaloneAgyPID, ppid: 1, name: "agy", executablePath: "/Users/dev/.local/bin/agy", cwd: "/Users/dev/standalone-project"),
            t3ChildAgyPID: MonitoredProcess(pid: t3ChildAgyPID, ppid: t3PID, name: "agy_acp_server.par", executablePath: "/Users/dev/.t3/tools/agy_acp_server.par", cwd: "/Users/dev/t3-project")
        ]

        let t3AncestorPIDs: Set<pid_t> = [t3PID]
        let processes = detector.findLiveAntigravityProcesses(table: table, t3AncestorPIDs: t3AncestorPIDs)

        XCTAssertEqual(processes.count, 2)

        let standalone = try? XCTUnwrap(processes.first(where: { $0.pid == standaloneAgyPID }))
        XCTAssertEqual(standalone?.surface, .cli)
        XCTAssertNil(standalone?.parentT3PID)
        XCTAssertEqual(standalone?.cwd, "/Users/dev/standalone-project")

        let child = try? XCTUnwrap(processes.first(where: { $0.pid == t3ChildAgyPID }))
        XCTAssertEqual(child?.surface, .t3Orchestrated)
        XCTAssertEqual(child?.parentT3PID, t3PID)
        XCTAssertEqual(child?.cwd, "/Users/dev/t3-project")
    }

    func testStateDetectionAwaitingApprovalVsWorkingVsIdle() throws {
        let brainDir = temporaryDirectory.appendingPathComponent("brain")

        // 1. Session A: asking question (ask_question tool call) -> .awaitingApproval
        let convID1 = "conv-ask-question"
        let logsDir1 = brainDir.appendingPathComponent(convID1).appendingPathComponent(".system_generated").appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logsDir1, withIntermediateDirectories: true)
        let fileURL1 = logsDir1.appendingPathComponent("transcript.jsonl")

        let lines1 = [
            "{\"step_index\": 0, \"type\": \"USER_INPUT\", \"status\": \"DONE\", \"created_at\": \"2026-10-31T20:00:00Z\", \"content\": \"Refactor project\"}",
            "{\"step_index\": 1, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"created_at\": \"2026-10-31T20:00:05Z\", \"input_tokens\": 500, \"output_tokens\": 100, \"tool_calls\": [{\"name\": \"ask_question\", \"args\": {\"question\": \"Which branch?\"}}]}"
        ]
        try (lines1.joined(separator: "\n") + "\n").data(using: .utf8)?.write(to: fileURL1)

        // 2. Session B: completed response without tool calls -> .idle
        let convID2 = "conv-idle"
        let logsDir2 = brainDir.appendingPathComponent(convID2).appendingPathComponent(".system_generated").appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logsDir2, withIntermediateDirectories: true)
        let fileURL2 = logsDir2.appendingPathComponent("transcript.jsonl")

        let lines2 = [
            "{\"step_index\": 0, \"type\": \"USER_INPUT\", \"status\": \"DONE\", \"created_at\": \"2026-10-31T19:00:00Z\", \"content\": \"List files\"}",
            "{\"step_index\": 1, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"created_at\": \"2026-10-31T19:00:05Z\", \"input_tokens\": 600, \"output_tokens\": 150, \"content\": \"Done!\"}"
        ]
        try (lines2.joined(separator: "\n") + "\n").data(using: .utf8)?.write(to: fileURL2)

        let now = Date()
        let oldModDate = now.addingTimeInterval(-10.0)
        try FileManager.default.setAttributes([.modificationDate: oldModDate], ofItemAtPath: fileURL1.path)
        try FileManager.default.setAttributes([.modificationDate: oldModDate], ofItemAtPath: fileURL2.path)

        let agyPID1: pid_t = 5001
        let agyPID2: pid_t = 5002
        let table: [pid_t: MonitoredProcess] = [
            agyPID1: MonitoredProcess(pid: agyPID1, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/project1"),
            agyPID2: MonitoredProcess(pid: agyPID2, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/project2")
        ]

        let detector = AntigravityCLIDetector(baseDirectory: temporaryDirectory)

        // Pre-seed CWD mapping for sessions (in live execution, discovered via proc_pidvnodepathinfo or DB)
        detector.recordCWD("/Users/dev/project1", for: convID1)
        detector.recordCWD("/Users/dev/project2", for: convID2)

        let sessions = detector.detectSessions(table: table, now: now)

        let s1 = try XCTUnwrap(sessions.first(where: { $0.sessionID == convID1 }))
        XCTAssertEqual(s1.state, .awaitingApproval, "ask_question tool call should set state to .awaitingApproval")

        let s2 = try XCTUnwrap(sessions.first(where: { $0.sessionID == convID2 }))
        XCTAssertEqual(s2.state, .idle, "Completed PLANNER_RESPONSE with no tool calls and past 2s should be .idle")
    }

    func testDailyTokenUsageComputation() throws {
        let brainDir = temporaryDirectory.appendingPathComponent("brain")
        let convID = "conv-daily-tokens"
        let logsDir = brainDir.appendingPathComponent(convID).appendingPathComponent(".system_generated").appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let fileURL = logsDir.appendingPathComponent("transcript.jsonl")

        let lines = [
            "{\"step_index\": 0, \"type\": \"USER_INPUT\", \"status\": \"DONE\", \"created_at\": \"2026-10-31T10:00:00Z\", \"content\": \"hello\"}",
            "{\"step_index\": 1, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"created_at\": \"2026-10-31T10:00:05Z\", \"input_tokens\": 1000, \"cache_read_tokens\": 500, \"output_tokens\": 250}"
        ]
        try (lines.joined(separator: "\n") + "\n").data(using: .utf8)?.write(to: fileURL)

        let detector = AntigravityCLIDetector(baseDirectory: temporaryDirectory)
        let usage = detector.calculateDailyTokenUsage(now: Date())

        XCTAssertEqual(usage.inputTokens, 1000)
        XCTAssertEqual(usage.cachedInputTokens, 500)
        XCTAssertEqual(usage.outputTokens, 250)
        XCTAssertEqual(usage.totalTokens, 1750)
    }

    // MARK: - Production detect() Positive Correlation & State Truthfulness

    private func writeTranscript(convID: String, lines: [String], modifiedAt: Date) throws -> URL {
        let logsDir = temporaryDirectory
            .appendingPathComponent("brain")
            .appendingPathComponent(convID)
            .appendingPathComponent(".system_generated")
            .appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let url = logsDir.appendingPathComponent("transcript.jsonl")
        try (lines.joined(separator: "\n") + "\n").data(using: .utf8)?.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        return url
    }

    private func writeConversationSummariesDB(_ rows: [(id: String, title: String, uri: String)]) throws {
        let dbURL = temporaryDirectory.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let createSQL = """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            workspace_uris TEXT NOT NULL
        );
        """
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)
        for row in rows {
            let escapedID = row.id.replacingOccurrences(of: "'", with: "''")
            let escapedTitle = row.title.replacingOccurrences(of: "'", with: "''")
            let escapedURI = row.uri.replacingOccurrences(of: "'", with: "''")
            let insertSQL = "INSERT INTO conversation_summaries VALUES ('\(escapedID)', '\(escapedTitle)', '[\"\(escapedURI)\"]');"
            XCTAssertEqual(sqlite3_exec(db, insertSQL, nil, nil, nil), SQLITE_OK)
        }
    }

    func testProductionDetectCorrelatesByWorkspaceDespiteSwappedRecency() throws {
        let now = Date()
        _ = try writeTranscript(
            convID: "conv-alpha",
            lines: [
                "{\"step_index\": 0, \"type\": \"USER_INPUT\", \"status\": \"DONE\", \"content\": \"Alpha\"}",
                "{\"step_index\": 1, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"content\": \"Done alpha\"}"
            ],
            modifiedAt: now.addingTimeInterval(-60)
        )
        _ = try writeTranscript(
            convID: "conv-beta",
            lines: [
                "{\"step_index\": 0, \"type\": \"USER_INPUT\", \"status\": \"DONE\", \"content\": \"Beta\"}",
                "{\"step_index\": 1, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"model\": \"gemini-2.5-pro\", \"content\": \"Working beta\"}"
            ],
            modifiedAt: now.addingTimeInterval(-1)
        )
        try writeConversationSummariesDB([
            ("conv-alpha", "Alpha Session", "file:///Users/dev/alpha"),
            ("conv-beta", "Beta Session", "file:///Users/dev/beta")
        ])

        // Lower PID belongs to older transcript (/alpha); higher PID belongs to newer transcript (/beta).
        let table: [pid_t: MonitoredProcess] = [
            4001: MonitoredProcess(pid: 4001, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/alpha"),
            4002: MonitoredProcess(pid: 4002, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/beta")
        ]

        let detector = AntigravityCLIDetector(baseDirectory: temporaryDirectory)
        let results = detector.detect(processTable: table, t3RootPIDs: [])

        let alpha = try XCTUnwrap(results.first(where: { $0.pid == 4001 }))
        XCTAssertEqual(alpha.id, "conv-alpha")
        XCTAssertEqual(alpha.workspacePath, "/Users/dev/alpha")
        XCTAssertEqual(alpha.projectName, "alpha")
        XCTAssertEqual(alpha.state, .idle)

        let beta = try XCTUnwrap(results.first(where: { $0.pid == 4002 }))
        XCTAssertEqual(beta.id, "conv-beta")
        XCTAssertEqual(beta.workspacePath, "/Users/dev/beta")
        XCTAssertEqual(beta.projectName, "beta")
        XCTAssertEqual(beta.state, .working)
        XCTAssertEqual(beta.modelName, "gemini-2.5-pro")
    }

    func testProductionDetectDoesNotGuessOnAmbiguityOrMissingIdentityAndSkipsHelpers() throws {
        let now = Date()
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path

        _ = try writeTranscript(
            convID: "conv-shared",
            lines: ["{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"tool_calls\": [{\"name\": \"ask_question\"}]}"],
            modifiedAt: now.addingTimeInterval(-30)
        )
        _ = try writeTranscript(
            convID: "conv-two-1",
            lines: ["{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"tool_calls\": [{\"name\": \"ask_question\"}]}"],
            modifiedAt: now.addingTimeInterval(-5)
        )
        _ = try writeTranscript(
            convID: "conv-two-2",
            lines: ["{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"content\": \"ok\"}"],
            modifiedAt: now.addingTimeInterval(-40)
        )
        _ = try writeTranscript(
            convID: "conv-mystery",
            lines: ["{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"tool_calls\": [{\"name\": \"ask_question\"}]}"],
            modifiedAt: now
        )

        try writeConversationSummariesDB([
            ("conv-shared", "Shared", "file:///Users/dev/shared"),
            ("conv-two-1", "Two 1", "file:///Users/dev/two"),
            ("conv-two-2", "Two 2", "file:///Users/dev/two")
        ])

        let table: [pid_t: MonitoredProcess] = [
            // Ambiguous: two PIDs share /Users/dev/shared
            5001: MonitoredProcess(pid: 5001, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/shared"),
            5002: MonitoredProcess(pid: 5002, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/shared"),
            // Ambiguous: two transcripts share /Users/dev/two
            5003: MonitoredProcess(pid: 5003, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/two"),
            // Unmatched real CLI with no DB/cache transcript for /Users/dev/solo
            5004: MonitoredProcess(pid: 5004, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/solo"),
            // Helper-only processes (nil, /, homePath)
            5005: MonitoredProcess(pid: 5005, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: nil),
            5006: MonitoredProcess(pid: 5006, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/"),
            5007: MonitoredProcess(pid: 5007, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: homePath)
        ]

        let detector = AntigravityCLIDetector(baseDirectory: temporaryDirectory)
        let results = detector.detect(processTable: table, t3RootPIDs: [])

        for pid: pid_t in [5001, 5002, 5003, 5004] {
            let row = try XCTUnwrap(results.first(where: { $0.pid == pid }), "Expected unmatched CLI PID \(pid)")
            XCTAssertEqual(row.id, "agy-pid-\(pid)", "Ambiguous or unmatched PID \(pid) must keep PID identity")
            XCTAssertEqual(row.state, .idle, "Unmatched PID \(pid) must not borrow state from unrelated transcript")
        }

        XCTAssertEqual(results.first(where: { $0.pid == 5004 })?.workspacePath, "/Users/dev/solo")
        XCTAssertNil(detector.cachedCWD(for: "conv-mystery"))
        XCTAssertNil(results.first(where: { $0.pid == 5005 }), "Helper with nil CWD must be skipped")
        XCTAssertNil(results.first(where: { $0.pid == 5006 }), "Helper with / CWD must be skipped")
        XCTAssertNil(results.first(where: { $0.pid == 5007 }), "Helper with home CWD must be skipped")
    }

    func testProductionDetectNoStaleWaitingAndSurfacesActiveAskQuestion() throws {
        let now = Date()
        let oldDate = now.addingTimeInterval(-60)

        let cases: [(id: String, pid: pid_t, cwd: String, lines: [String], expected: AgentRunState)] = [
            ("conv-user-input", 6001, "/Users/dev/p1", [
                "{\"step_index\": 0, \"type\": \"USER_INPUT\", \"status\": \"DONE\", \"content\": \"hi\"}"
            ], .idle),
            ("conv-run-cmd", 6002, "/Users/dev/p2", [
                "{\"step_index\": 0, \"type\": \"RUN_COMMAND\", \"status\": \"DONE\"}"
            ], .idle),
            ("conv-view-file", 6003, "/Users/dev/p3", [
                "{\"step_index\": 0, \"type\": \"VIEW_FILE\", \"status\": \"DONE\"}"
            ], .idle),
            ("conv-resolved-by-user", 6004, "/Users/dev/p4", [
                "{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"tool_calls\": [{\"name\": \"ask_question\"}]}",
                "{\"step_index\": 1, \"type\": \"USER_INPUT\", \"status\": \"DONE\", \"content\": \"Option A\"}"
            ], .idle),
            ("conv-resolved-by-planner", 6005, "/Users/dev/p5", [
                "{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"tool_calls\": [{\"name\": \"ask_question\"}]}",
                "{\"step_index\": 1, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"content\": \"Completed.\"}"
            ], .idle),
            ("conv-resolved-by-cmd", 6006, "/Users/dev/p6", [
                "{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"tool_calls\": [{\"name\": \"ask_question\"}]}",
                "{\"step_index\": 1, \"type\": \"RUN_COMMAND\", \"status\": \"DONE\"}"
            ], .idle),
            ("conv-pending-question", 6007, "/Users/dev/p7", [
                "{\"step_index\": 0, \"type\": \"USER_INPUT\", \"status\": \"DONE\", \"content\": \"Deploy?\"}",
                "{\"step_index\": 1, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"tool_calls\": [{\"name\": \"ask_question\", \"args\": {\"question\": \"Which env?\"}}]}"
            ], .awaitingApproval)
        ]

        var table: [pid_t: MonitoredProcess] = [:]
        let detector = AntigravityCLIDetector(baseDirectory: temporaryDirectory)
        for item in cases {
            _ = try writeTranscript(convID: item.id, lines: item.lines, modifiedAt: oldDate)
            detector.recordCWD(item.cwd, for: item.id)
            table[item.pid] = MonitoredProcess(pid: item.pid, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: item.cwd)
        }

        let results = detector.detect(processTable: table, t3RootPIDs: [])
        for item in cases {
            let row = try XCTUnwrap(results.first(where: { $0.id == item.id }), "Missing row for \(item.id)")
            XCTAssertEqual(row.pid, item.pid)
            XCTAssertEqual(row.state, item.expected, "Unexpected state for \(item.id)")
        }
    }

    func testProductionDetectWALActiveRowWinsOverHistoryAndWaitingBeatsGenericChild() throws {
        let now = Date()
        let oldDate = now.addingTimeInterval(-120)

        // Create transcripts: 2 historical + 1 running + 1 waiting, ALL in /Users/dev/same-repo
        _ = try writeTranscript(
            convID: "hist-1",
            lines: ["{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"content\": \"old1\"}"],
            modifiedAt: oldDate
        )
        _ = try writeTranscript(
            convID: "hist-killed",
            lines: ["{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"content\": \"killed\"}"],
            modifiedAt: oldDate
        )
        _ = try writeTranscript(
            convID: "live-running",
            lines: ["{\"step_index\": 0, \"type\": \"PLANNER_RESPONSE\", \"status\": \"DONE\", \"content\": \"running\"}"],
            modifiedAt: oldDate
        )

        // Build WAL-mode DB with held-open writer so live WAL visibility is proven
        let dbURL = temporaryDirectory.appendingPathComponent("conversation_summaries.db")
        var writerDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &writerDB), SQLITE_OK)
        defer { if let writerDB { sqlite3_close(writerDB) } }
        XCTAssertEqual(sqlite3_exec(writerDB, "PRAGMA journal_mode=WAL;", nil, nil, nil), SQLITE_OK)

        let schema = """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            workspace_uris TEXT NOT NULL,
            status TEXT NOT NULL,
            not_fully_idle INTEGER NOT NULL DEFAULT 0,
            has_waiting_steps INTEGER NOT NULL DEFAULT 0,
            killed INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO conversation_summaries VALUES
        ('hist-1', 'Old 1', '["file:///Users/dev/same-repo"]', 'CASCADE_RUN_STATUS_IDLE', 0, 0, 0),
        ('hist-killed', 'Killed', '["file:///Users/dev/same-repo"]', 'CASCADE_RUN_STATUS_RUNNING', 1, 1, 1);
        """
        XCTAssertEqual(sqlite3_exec(writerDB, schema, nil, nil, nil), SQLITE_OK)

        // Commit active running row into uncheckpointed WAL while writer stays open
        let insertRunning = """
        INSERT INTO conversation_summaries VALUES
        ('live-running', 'Live', '["file:///Users/dev/same-repo"]', 'CASCADE_RUN_STATUS_RUNNING', 1, 0, 0);
        """
        XCTAssertEqual(sqlite3_exec(writerDB, insertRunning, nil, nil, nil), SQLITE_OK)

        // Process has a generic child (language_server)
        let table: [pid_t: MonitoredProcess] = [
            7001: MonitoredProcess(pid: 7001, ppid: 1, name: "agy", executablePath: "/usr/local/bin/agy", cwd: "/Users/dev/same-repo"),
            7002: MonitoredProcess(pid: 7002, ppid: 7001, name: "language_server", executablePath: "/usr/local/bin/language_server", cwd: "/Users/dev/same-repo")
        ]

        let detector = AntigravityCLIDetector(baseDirectory: temporaryDirectory)
        let runningResults = detector.detect(processTable: table, t3RootPIDs: [])
        let matchedRunning = try XCTUnwrap(runningResults.first(where: { $0.pid == 7001 }))
        XCTAssertEqual(matchedRunning.id, "live-running", "Must match the single active WAL row and ignore history/killed rows")
        XCTAssertEqual(matchedRunning.state, .working, "Real DB running must beat stale transcript mtime")
        XCTAssertNil(detector.cachedCWD(for: "hist-1"), "Must never learn mappings from stale DB rows")
        XCTAssertNil(detector.cachedCWD(for: "hist-killed"), "Must never learn mappings from killed DB rows")

        // Now flip active row to waiting steps inside uncheckpointed WAL; explicit DB waiting must beat generic child process
        let updateWaiting = "UPDATE conversation_summaries SET status = 'CASCADE_RUN_STATUS_IDLE', not_fully_idle = 1, has_waiting_steps = 1 WHERE conversation_id = 'live-running';"
        XCTAssertEqual(sqlite3_exec(writerDB, updateWaiting, nil, nil, nil), SQLITE_OK)

        let waitingResults = detector.detect(processTable: table, t3RootPIDs: [])
        let matchedWaiting = try XCTUnwrap(waitingResults.first(where: { $0.pid == 7001 }))
        XCTAssertEqual(matchedWaiting.id, "live-running")
        XCTAssertEqual(matchedWaiting.state, .awaitingApproval, "Explicit DB waiting must take priority over generic child language_server")
    }
}

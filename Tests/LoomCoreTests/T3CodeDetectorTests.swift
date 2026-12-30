//
//  T3CodeDetectorTests.swift
//  LoomCoreTests
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Darwin
import Foundation
@testable import LoomCore
import SQLite3
import XCTest

final class T3CodeDetectorTests: XCTestCase {
    var temporaryDirectory: URL!

    private let baseSchema = """
    CREATE TABLE projection_projects (
        project_id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        workspace_root TEXT NOT NULL,
        scripts_json TEXT NOT NULL DEFAULT '{}',
        created_at TEXT NOT NULL DEFAULT '',
        updated_at TEXT NOT NULL DEFAULT '',
        deleted_at TEXT
    );

    CREATE TABLE orchestration_v2_projection_threads (
        thread_id TEXT PRIMARY KEY,
        project_id TEXT NOT NULL,
        title TEXT NOT NULL,
        default_provider TEXT NOT NULL,
        runtime_mode TEXT NOT NULL DEFAULT 'standard',
        interaction_mode TEXT NOT NULL DEFAULT 'chat',
        active_provider_thread_id TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        archived_at TEXT,
        deleted_at TEXT,
        payload_json TEXT NOT NULL DEFAULT '{}'
    );

    CREATE TABLE orchestration_v2_projection_runs (
        run_id TEXT PRIMARY KEY,
        thread_id TEXT NOT NULL,
        ordinal INTEGER NOT NULL,
        provider TEXT NOT NULL,
        provider_thread_id TEXT,
        status TEXT NOT NULL,
        requested_at TEXT NOT NULL,
        completed_at TEXT,
        payload_json TEXT NOT NULL DEFAULT '{}'
    );

    CREATE TABLE orchestration_v2_projection_runtime_requests (
        runtime_request_id TEXT PRIMARY KEY,
        thread_id TEXT NOT NULL,
        node_id TEXT NOT NULL DEFAULT '',
        provider_turn_id TEXT,
        kind TEXT NOT NULL,
        status TEXT NOT NULL,
        created_at TEXT NOT NULL,
        resolved_at TEXT,
        payload_json TEXT NOT NULL DEFAULT '{}'
    );
    """

    private func createSQLiteDatabase(sql: String) throws {
        let userdata = temporaryDirectory.appendingPathComponent("userdata")
        try FileManager.default.createDirectory(at: userdata, withIntermediateDirectories: true)
        let dbURL = userdata.appendingPathComponent("statev2.sqlite")

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        XCTAssertEqual(sqlite3_exec(db, baseSchema, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func writeServerRuntime(pid: pid_t, port: Int, origin: String? = nil) throws {
        let userdata = temporaryDirectory.appendingPathComponent("userdata")
        try FileManager.default.createDirectory(at: userdata, withIntermediateDirectories: true)
        let runtimeURL = userdata.appendingPathComponent("server-runtime.json")
        let resolvedOrigin = origin ?? "http://127.0.0.1:\(port)"
        let json = "{\"version\": 1, \"pid\": \(pid), \"port\": \(port), \"origin\": \"\(resolvedOrigin)\"}"
        try json.data(using: .utf8)?.write(to: runtimeURL)
    }

    private func makeMockURLSession(
        statusCode: Int,
        body: String?,
        identifier: String
    ) -> URLSession {
        StubURLProtocol.register(
            key: identifier,
            statusCode: statusCode,
            data: body?.data(using: .utf8) ?? Data()
        )
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Stub-Key": identifier]
        return URLSession(configuration: config)
    }

    override func setUp() {
        super.setUp()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("T3CodeDetectorTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        StubURLProtocol.reset()
        if let temporaryDirectory = temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        super.tearDown()
    }

    func testResolveServerRuntimeRejectsStalePID() throws {
        try writeServerRuntime(pid: 999999, port: 3773)

        let detector = T3CodeDetector(baseDirectory: temporaryDirectory)
        let runtime = detector.resolveServerRuntime(processTable: [:])
        XCTAssertNil(runtime, "Stale PID should be rejected when not in process table")
    }

    func testResolveServerRuntimeAcceptsValidPID() throws {
        let myPID = getpid()
        try writeServerRuntime(pid: myPID, port: 3773)

        let detector = T3CodeDetector(baseDirectory: temporaryDirectory)
        let table: [pid_t: MonitoredProcess] = [
            myPID: MonitoredProcess(pid: myPID, ppid: getppid(), name: "t3code", executablePath: "/Applications/T3 Code.app/Contents/MacOS/T3 Code", cwd: "/tmp")
        ]
        let runtime = detector.resolveServerRuntime(processTable: table)
        XCTAssertNotNil(runtime, "Valid running PID in table should be accepted")
        XCTAssertEqual(runtime?.pid, myPID)
        XCTAssertEqual(runtime?.port, 3773)
    }

    func testReadActiveThreadsFiltersHistoricalAndKeepsPositiveEvidence() throws {
        let insertData = """
        INSERT INTO projection_projects (project_id, title, workspace_root)
        VALUES ('proj-1', 'Loom Test', '/Users/dev/Loom');

        -- Thread 1: Working (run is running)
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('thread-1', 'proj-1', 'Build Feature', 'codex', '2026-10-31T20:00:00Z', '2026-10-31T20:05:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('run-1', 'thread-1', 1, 'codex', 'running', '2026-10-31T20:05:00Z');

        -- Thread 2: Awaiting Approval (pending request without any run)
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('thread-2', 'proj-1', 'Review PR', 'claude', '2026-10-31T20:10:00Z', '2026-10-31T20:15:00Z');
        INSERT INTO orchestration_v2_projection_runtime_requests (runtime_request_id, thread_id, kind, status, created_at)
        VALUES ('req-1', 'thread-2', 'user_approval', 'pending', '2026-10-31T20:15:00Z');

        -- Thread 3: Completed run (must NOT appear as idle)
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('thread-3', 'proj-1', 'Fix Bug', 'antigravity', '2026-10-31T20:20:00Z', '2026-10-31T20:25:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at, completed_at)
        VALUES ('run-2', 'thread-3', 1, 'antigravity', 'completed', '2026-10-31T20:20:00Z', '2026-10-31T20:25:00Z');
        """
        try createSQLiteDatabase(sql: insertData)

        let detector = T3CodeDetector(baseDirectory: temporaryDirectory)
        let threads = detector.readActiveThreads()

        XCTAssertEqual(threads.count, 2)

        let t1 = try XCTUnwrap(threads.first(where: { $0.threadID == "thread-1" }))
        XCTAssertEqual(t1.state, .working)
        XCTAssertEqual(t1.activeState, .working)
        XCTAssertEqual(t1.projectTitle, "Loom Test")
        XCTAssertEqual(t1.workspaceRoot, "/Users/dev/Loom")

        let t2 = try XCTUnwrap(threads.first(where: { $0.threadID == "thread-2" }))
        XCTAssertEqual(t2.state, .awaitingApproval)
        XCTAssertEqual(t2.activeState, .awaitingApproval)
        XCTAssertEqual(t2.pendingRequestsCount, 1)

        XCTAssertNil(threads.first(where: { $0.threadID == "thread-3" }))
    }

    func testHistoryOnlySQLiteReturnsZeroIncludingNoFallbackAndPreservesRootPIDs() async throws {
        let serverPID: pid_t = 53144
        let appPID: pid_t = 53100
        let stubKey = "history-only-401-\(UUID().uuidString)"
        try writeServerRuntime(pid: serverPID, port: 53144)

        // Write a trace file that previously would have triggered a fabricated daemon/cwd fallback session
        let logsDir = temporaryDirectory.appendingPathComponent("userdata/logs")
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let traceLine = "{\"timestamp\":\"2026-12-29T19:00:00Z\",\"name\":\"provider.turn\",\"message\":\"starting provider turn\"}\n"
        try traceLine.data(using: .utf8)?.write(to: logsDir.appendingPathComponent("server.trace.ndjson"))

        let sql = """
        INSERT INTO projection_projects (project_id, title, workspace_root)
        VALUES ('proj-1', 'Alpha', '/Users/dev/Alpha');

        -- Completed thread
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('hist-completed', 'proj-1', 'Old Completed', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:10:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at, completed_at)
        VALUES ('r-1', 'hist-completed', 1, 'codex', 'completed', '2026-12-29T18:00:00Z', '2026-12-29T18:10:00Z');

        -- No-run thread with only resolved request
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('hist-norun', 'proj-1', 'Draft', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:11:00Z');
        INSERT INTO orchestration_v2_projection_runtime_requests (runtime_request_id, thread_id, kind, status, created_at, resolved_at)
        VALUES ('req-resolved', 'hist-norun', 'user_approval', 'resolved', '2026-12-29T18:05:00Z', '2026-12-29T18:06:00Z');

        -- Terminal failed / cancelled / unknown threads (including subagent history)
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('hist-failed', 'proj-1', 'Failed', 'claude', '2026-12-29T18:00:00Z', '2026-12-29T18:12:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-2', 'hist-failed', 1, 'claude', 'failed', '2026-12-29T18:12:00Z');

        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('hist-cancelled', 'proj-1', 'Cancelled Subagent', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:13:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-3', 'hist-cancelled', 1, 'codex', 'cancelled', '2026-12-29T18:13:00Z');

        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('hist-unknown', 'proj-1', 'Unknown State', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:14:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-4', 'hist-unknown', 1, 'codex', 'mystery_state', '2026-12-29T18:14:00Z');
        """
        try createSQLiteDatabase(sql: sql)

        let session = makeMockURLSession(statusCode: 401, body: "Unauthorized", identifier: stubKey)
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory, urlSession: session)
        let table: [pid_t: MonitoredProcess] = [
            serverPID: MonitoredProcess(pid: serverPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/Users/dev/Alpha"),
            appPID: MonitoredProcess(pid: appPID, ppid: 1, name: "T3 Code", executablePath: "/Applications/T3 Code.app/Contents/MacOS/T3 Code", cwd: "/")
        ]

        XCTAssertTrue(detector.readActiveThreads().isEmpty)

        let result = await detector.detect(processTable: table)
        XCTAssertTrue(result.sessions.isEmpty, "History-only SQLite with shell 401 must return zero sessions without daemon/cwd fallback")
        XCTAssertEqual(result.rootT3PIDs, Set([serverPID, appPID]), "rootT3PIDs must stay preserved for child CLI discovery")
        XCTAssertEqual(result.metadataStatus, .partial)
        XCTAssertEqual(result.metadataError, "Shell HTTP 401")
    }

    func testMissingSourcesReturnZeroUnavailableAndPreserveRootPIDs() async throws {
        let serverPID: pid_t = 42000
        let stubKey = "missing-sources-\(UUID().uuidString)"
        try writeServerRuntime(pid: serverPID, port: 42000)

        let session = makeMockURLSession(statusCode: 401, body: "Unauthorized", identifier: stubKey)
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory, urlSession: session)
        let table: [pid_t: MonitoredProcess] = [
            serverPID: MonitoredProcess(pid: serverPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/Users/dev/Alpha")
        ]

        let result = await detector.detect(processTable: table)
        XCTAssertTrue(result.sessions.isEmpty)
        XCTAssertEqual(result.rootT3PIDs, Set([serverPID]))
        XCTAssertEqual(result.metadataStatus, .unavailable)
        XCTAssertEqual(result.metadataError, "Shell HTTP 401; SQLite state unavailable")
    }

    func testMixedLatestVsHistoricalAndPendingAndSameWorkspaceSQLite() async throws {
        let serverPID: pid_t = 55000
        let stubKey = "mixed-sqlite-\(UUID().uuidString)"
        try writeServerRuntime(pid: serverPID, port: 55000)

        let sql = """
        INSERT INTO projection_projects (project_id, title, workspace_root)
        VALUES ('proj-same', 'Shared Repo', '/Users/dev/SharedRepo');

        -- Older running run superseded by completed latest run -> EXCLUDED
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('t-superseded-complete', 'proj-same', 'Finished After Run', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:20:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-old-run', 't-superseded-complete', 1, 'codex', 'running', '2026-12-29T18:00:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at, completed_at)
        VALUES ('r-new-done', 't-superseded-complete', 2, 'codex', 'completed', '2026-12-29T18:10:00Z', '2026-12-29T18:20:00Z');

        -- Older completed run superseded by running latest run -> INCLUDED (.working)
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('t-resumed', 'proj-same', 'Resumed Work', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:25:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at, completed_at)
        VALUES ('r-old-done', 't-resumed', 1, 'codex', 'completed', '2026-12-29T18:00:00Z', '2026-12-29T18:05:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-new-run', 't-resumed', 2, 'codex', 'running', '2026-12-29T18:25:00Z');

        -- Second distinct working thread in SAME workspace -> INCLUDED (.working)
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('t-same-ws-waiting', 'proj-same', 'Needs Attention Thread', 'claude', '2026-12-29T18:00:00Z', '2026-12-29T18:26:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-wait', 't-same-ws-waiting', 1, 'claude', 'waiting', '2026-12-29T18:26:00Z');

        -- Pending request even without run -> INCLUDED (.awaitingApproval)
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('t-pending-norun', 'proj-same', 'Approval Required', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:27:00Z');
        INSERT INTO orchestration_v2_projection_runtime_requests (runtime_request_id, thread_id, kind, status, created_at)
        VALUES ('req-open', 't-pending-norun', 'user_approval', 'pending', '2026-12-29T18:27:00Z');

        -- Completed latest run WITH pending request -> INCLUDED (.awaitingApproval)
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('t-pending-completed', 'proj-same', 'Completed With Pending', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:28:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at, completed_at)
        VALUES ('r-comp-pend', 't-pending-completed', 1, 'codex', 'completed', '2026-12-29T18:20:00Z', '2026-12-29T18:22:00Z');
        INSERT INTO orchestration_v2_projection_runtime_requests (runtime_request_id, thread_id, kind, status, created_at)
        VALUES ('req-open-2', 't-pending-completed', 'user_approval', 'pending', '2026-12-29T18:28:00Z');

        -- Archived thread with running status -> EXCLUDED
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at, archived_at)
        VALUES ('t-archived', 'proj-same', 'Archived', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:29:00Z', '2026-12-29T18:30:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-arch', 't-archived', 1, 'codex', 'running', '2026-12-29T18:29:00Z');

        -- Missing project metadata (orphan project_id) with active starting run -> INCLUDED gracefully
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('t-no-project', 'proj-missing', 'Standalone Title', 'codex', '2026-12-29T18:00:00Z', '2026-12-29T18:31:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-start', 't-no-project', 1, 'codex', 'starting', '2026-12-29T18:31:00Z');
        """
        try createSQLiteDatabase(sql: sql)

        let session = makeMockURLSession(statusCode: 401, body: "Unauthorized", identifier: stubKey)
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory, urlSession: session)
        let table: [pid_t: MonitoredProcess] = [
            serverPID: MonitoredProcess(pid: serverPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/Users/dev/SharedRepo")
        ]

        let result = await detector.detect(processTable: table)
        XCTAssertEqual(result.rootT3PIDs, Set([serverPID]))

        let byID = Dictionary(uniqueKeysWithValues: result.sessions.map { ($0.id, $0) })
        XCTAssertEqual(byID.count, 4)
        XCTAssertNil(byID["t3-t-superseded-complete"])
        XCTAssertNil(byID["t3-t-archived"])
        XCTAssertNil(byID["t3-t-pending-completed"], "Terminal run status must not be overridden by stale pending requests")

        XCTAssertEqual(byID["t3-t-resumed"]?.state, .working)
        XCTAssertEqual(byID["t3-t-same-ws-waiting"]?.state, .awaitingApproval)
        XCTAssertEqual(byID["t3-t-pending-norun"]?.state, .awaitingApproval)
        XCTAssertEqual(byID["t3-t-no-project"]?.state, .working)
        XCTAssertEqual(byID["t3-t-no-project"]?.projectName, "Standalone Title")
        XCTAssertNil(byID["t3-t-no-project"]?.workspacePath)

        // None of the threads may claim the shared daemon PID as their own process
        for detected in result.sessions {
            XCTAssertNil(detected.pid, "Shared T3 daemon PID must not be assigned per thread")
        }
    }

    func testShellEndpointFiltersNonPositiveAndPreservesDistinctSameWorkspaceThreads() async throws {
        let serverPID: pid_t = 60001
        let stubKey = "shell-mixed-\(UUID().uuidString)"
        try writeServerRuntime(pid: serverPID, port: 60001)

        let body = """
        {
          "projects": [
            { "id": "p1", "title": "Loom", "workspaceRoot": "/Users/dev/Loom" },
            { "id": "p1", "title": "Duplicate Ignored", "workspaceRoot": "/Users/dev/Other" }
          ],
          "threads": [
            { "id": "s-running", "projectId": "p1", "title": "Work 1", "status": "active", "runStatus": "running", "model": "gpt-5", "updatedAt": "2026-12-29T19:00:00Z" },
            { "id": "t3-s-attn", "projectId": "p1", "title": "Work 2", "status": "active", "runStatus": "needs-attention", "updatedAt": "2026-12-29T19:01:00Z" },
            { "id": "s-pending", "projectId": "p1", "title": "Pending", "status": "active", "pendingRequestsCount": 1, "updatedAt": "2026-12-29T19:02:00Z" },
            { "id": "s-settled", "projectId": "p1", "title": "Settled", "status": "settled", "runStatus": "running" },
            { "id": "s-snoozed", "projectId": "p1", "title": "Snoozed", "status": "snoozed", "runStatus": "needs-attention" },
            { "id": "s-completed", "projectId": "p1", "title": "Completed", "status": "active", "runStatus": "completed" },
            { "id": "s-norun", "projectId": "p1", "title": "No Run", "status": "active" },
            { "id": "s-failed", "projectId": "p1", "title": "Failed", "status": "active", "runStatus": "failed" },
            { "id": "s-unknown", "projectId": "p1", "title": "Unknown", "status": "active", "runStatus": "mystery" }
          ]
        }
        """

        let session = makeMockURLSession(statusCode: 200, body: body, identifier: stubKey)
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory, urlSession: session)
        let table: [pid_t: MonitoredProcess] = [
            serverPID: MonitoredProcess(pid: serverPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/Users/dev/Loom")
        ]

        let result = await detector.detect(processTable: table)
        XCTAssertEqual(result.rootT3PIDs, Set([serverPID]))
        XCTAssertEqual(result.sessions.count, 3)

        let byID = Dictionary(uniqueKeysWithValues: result.sessions.map { ($0.id, $0) })
        XCTAssertEqual(byID["t3-s-running"]?.state, .working)
        XCTAssertEqual(byID["t3-s-running"]?.projectName, "Loom")
        XCTAssertEqual(byID["t3-s-running"]?.workspacePath, "/Users/dev/Loom")
        XCTAssertEqual(byID["t3-s-attn"]?.state, .awaitingApproval)
        XCTAssertEqual(byID["t3-s-pending"]?.state, .awaitingApproval)

        for detected in result.sessions {
            XCTAssertNil(detected.pid, "Shared daemon PID must not be assigned per shell thread")
        }
    }

    func testShellAuthoritativeEmptyResultDoesNotFallThroughToSQLiteOrFallback() async throws {
        let serverPID: pid_t = 60002
        let stubKey = "shell-empty-\(UUID().uuidString)"
        try writeServerRuntime(pid: serverPID, port: 60002)

        // SQLite contains a running thread, which must NOT be consulted when shell succeeds with empty filtered result
        let sql = """
        INSERT INTO projection_projects (project_id, title, workspace_root)
        VALUES ('p1', 'Loom', '/Users/dev/Loom');
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('sqlite-live', 'p1', 'Should Not Leak', 'codex', '2026-12-29T19:00:00Z', '2026-12-29T19:00:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-live', 'sqlite-live', 1, 'codex', 'running', '2026-12-29T19:00:00Z');
        """
        try createSQLiteDatabase(sql: sql)

        let body = """
        {
          "projects": [],
          "threads": [
            { "id": "s-done", "title": "Done", "status": "settled", "runStatus": "completed" }
          ]
        }
        """

        let session = makeMockURLSession(statusCode: 200, body: body, identifier: stubKey)
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory, urlSession: session)
        let table: [pid_t: MonitoredProcess] = [
            serverPID: MonitoredProcess(pid: serverPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/Users/dev/Loom")
        ]

        let result = await detector.detect(processTable: table)
        XCTAssertTrue(result.sessions.isEmpty, "Successful empty shell response must be treated as empty")
        XCTAssertEqual(result.rootT3PIDs, Set([serverPID]))
        XCTAssertEqual(result.metadataStatus, .available)
        XCTAssertNil(result.metadataError)
    }

    func testShellMissingThreadsKeyFallsBackToSQLite() async throws {
        let serverPID: pid_t = 60004
        let stubKey = "shell-missing-threads-\(UUID().uuidString)"
        try writeServerRuntime(pid: serverPID, port: 60004)

        let sql = """
        INSERT INTO projection_projects (project_id, title, workspace_root)
        VALUES ('p1', 'Loom', '/Users/dev/Loom');
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('sqlite-live', 'p1', 'Live Work', 'codex', '2026-12-29T19:00:00Z', '2026-12-29T19:00:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-live', 'sqlite-live', 1, 'codex', 'running', '2026-12-29T19:00:00Z');
        """
        try createSQLiteDatabase(sql: sql)

        let session = makeMockURLSession(statusCode: 200, body: "{ \"projects\": [] }", identifier: stubKey)
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory, urlSession: session)
        let table: [pid_t: MonitoredProcess] = [
            serverPID: MonitoredProcess(pid: serverPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/Users/dev/Loom")
        ]

        let result = await detector.detect(processTable: table)
        XCTAssertEqual(result.sessions.count, 1)
        XCTAssertEqual(result.sessions.first?.id, "t3-sqlite-live")
        XCTAssertEqual(result.metadataStatus, .partial)
        XCTAssertNotNil(result.metadataError)
        XCTAssertEqual(result.rootT3PIDs, Set([serverPID]))
    }

    func testShellInvalidJSONFallsBackToSQLite() async throws {
        let serverPID: pid_t = 60003
        let stubKey = "shell-bad-json-\(UUID().uuidString)"
        try writeServerRuntime(pid: serverPID, port: 60003)

        let sql = """
        INSERT INTO projection_projects (project_id, title, workspace_root)
        VALUES ('p1', 'Loom', '/Users/dev/Loom');
        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('sqlite-live', 'p1', 'Live Work', 'codex', '2026-12-29T19:00:00Z', '2026-12-29T19:00:00Z');
        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('r-live', 'sqlite-live', 1, 'codex', 'running', '2026-12-29T19:00:00Z');
        """
        try createSQLiteDatabase(sql: sql)

        let session = makeMockURLSession(statusCode: 200, body: "{ not json", identifier: stubKey)
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory, urlSession: session)
        let table: [pid_t: MonitoredProcess] = [
            serverPID: MonitoredProcess(pid: serverPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/Users/dev/Loom")
        ]

        let result = await detector.detect(processTable: table)
        XCTAssertEqual(result.sessions.count, 1)
        XCTAssertEqual(result.sessions.first?.id, "t3-sqlite-live")
        XCTAssertNil(result.sessions.first?.pid)
        XCTAssertEqual(result.rootT3PIDs, Set([serverPID]))
    }

    func testCollectT3AncestorPIDsAndDeduplication() {
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory)
        let serverPID: pid_t = 1000
        let desktopAppPID: pid_t = 1050
        let childCLITerminalPID: pid_t = 2000
        let otherAppPID: pid_t = 3000

        let table: [pid_t: MonitoredProcess] = [
            serverPID: MonitoredProcess(pid: serverPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/tmp"),
            desktopAppPID: MonitoredProcess(pid: desktopAppPID, ppid: 1, name: "T3 Code", executablePath: "/Applications/T3 Code.app/Contents/MacOS/T3 Code", cwd: "/tmp"),
            childCLITerminalPID: MonitoredProcess(pid: childCLITerminalPID, ppid: serverPID, name: "codex", executablePath: "/usr/local/bin/codex", cwd: "/tmp"),
            otherAppPID: MonitoredProcess(pid: otherAppPID, ppid: 1, name: "xcode", executablePath: "/Applications/Xcode.app", cwd: nil)
        ]

        let t3PIDs = detector.collectT3AncestorPIDs(table: table, serverPID: serverPID)
        XCTAssertTrue(t3PIDs.contains(serverPID))
        XCTAssertTrue(t3PIDs.contains(desktopAppPID))
        XCTAssertFalse(t3PIDs.contains(childCLITerminalPID))
        XCTAssertFalse(t3PIDs.contains(otherAppPID))

        let ancestor = ProcessTreeScanner.findAncestor(of: childCLITerminalPID, in: table, matching: t3PIDs)
        XCTAssertEqual(ancestor, serverPID, "codex spawned by t3code server should be identified as child of T3Code")
    }

    func testT3CodeProviderDiscoverSessionsDoesNotAssignSharedDaemonPID() async throws {
        let myPID = getpid()
        let stubKey = "provider-discover-\(UUID().uuidString)"
        try writeServerRuntime(pid: myPID, port: 65530)

        let nowISO = ISO8601DateFormatter().string(from: Date())
        let sql = """
        INSERT INTO projection_projects (project_id, title, workspace_root)
        VALUES ('proj-loom', 'Loom Desktop', '/Users/deepak/Desktop/Projects/OSS/Loom');

        INSERT INTO orchestration_v2_projection_threads (thread_id, project_id, title, default_provider, created_at, updated_at)
        VALUES ('t3-thread-live', 'proj-loom', 'Active Task', 'acpRegistry_google_antigravity', '\(nowISO)', '\(nowISO)');

        INSERT INTO orchestration_v2_projection_runs (run_id, thread_id, ordinal, provider, status, requested_at)
        VALUES ('run-live', 't3-thread-live', 1, 'acpRegistry_google_antigravity', 'running', '\(nowISO)');
        """
        try createSQLiteDatabase(sql: sql)

        let urlSession = makeMockURLSession(statusCode: 401, body: "Unauthorized", identifier: stubKey)
        let detector = T3CodeDetector(baseDirectory: temporaryDirectory, urlSession: urlSession)
        let provider = T3CodeProvider(
            detector: detector,
            processTableProvider: {
                [myPID: MonitoredProcess(pid: myPID, ppid: 1, name: "t3code", executablePath: "/usr/local/bin/t3code", cwd: "/tmp")]
            }
        )

        let sessions = try await provider.discoverSessions()
        XCTAssertEqual(sessions.count, 1)

        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.id, "t3-thread-live")
        XCTAssertEqual(session.provider, .t3Code)
        XCTAssertEqual(session.projectName, "Loom Desktop")
        XCTAssertEqual(session.state, .working)
        XCTAssertNil(session.pid, "Shared T3 server PID must not be reported as the thread's own process")
        XCTAssertEqual(session.processCount, 0)
    }

    func testProviderSurfacesLiveOrchestratedChildrenWhenNoThreadsExposed() async {
        let provider = T3CodeProvider()
        let now = Date()
        let liveChild = AgentSessionStatus(
            id: "codex-child-1",
            provider: .codex,
            surface: .t3Orchestrated,
            pid: 9101,
            parentT3PID: 53144,
            projectName: "RepoA",
            workspacePath: "/Users/dev/RepoA",
            gitBranch: "main",
            modelName: "gpt-5",
            state: .working,
            tokenUsage: TokenUsageSnapshot(inputTokens: 100, outputTokens: 50),
            lastUpdated: now
        )
        let inactiveChild = AgentSessionStatus(
            id: "codex-child-exited",
            provider: .codex,
            surface: .t3Orchestrated,
            pid: nil,
            parentT3PID: 53144,
            projectName: "RepoOld",
            workspacePath: "/Users/dev/RepoOld",
            state: .inactive,
            lastUpdated: now
        )
        let pidlessWorkingChild = AgentSessionStatus(
            id: "codex-child-no-pid",
            provider: .codex,
            surface: .t3Orchestrated,
            pid: nil,
            parentT3PID: 53144,
            projectName: "RepoNoPID",
            workspacePath: "/Users/dev/RepoNoPID",
            state: .working,
            lastUpdated: now
        )

        let sessions = await provider.buildSessions(
            t3Result: T3CodeDetector.DetectionResult(sessions: [], rootT3PIDs: [53144]),
            orchestratedChildren: [liveChild, inactiveChild, pidlessWorkingChild],
            duration: 0.01
        )

        XCTAssertEqual(sessions.count, 1)
        let surfaced = sessions[0]
        XCTAssertEqual(surfaced.id, "t3-child-codex-child-1")
        XCTAssertEqual(surfaced.provider, .t3Code)
        XCTAssertEqual(surfaced.pid, 9101)
        XCTAssertEqual(surfaced.associatedProcesses.count, 1)
        XCTAssertEqual(surfaced.associatedProcesses.first?.pid, 9101)
        XCTAssertEqual(surfaced.state, .working)
        XCTAssertEqual(surfaced.projectName, "RepoA")

        let diagnostics = await provider.lastDiagnostics()
        XCTAssertEqual(diagnostics?.processesDetected, 2) // 1 root T3 PID + 1 live child
        XCTAssertEqual(diagnostics?.logicalSessions, 1)
        XCTAssertEqual(diagnostics?.workspacesResolved, 1)
    }

    func testProviderDoesNotFanOutChildrenByAmbiguousWorkspaceOrSharedPID() async {
        let provider = T3CodeProvider()
        let now = Date()
        let thread1 = AgentSessionStatus(
            id: "t3-1",
            provider: .t3Code,
            surface: .gui,
            pid: 53144,
            projectName: "Shared",
            workspacePath: "/Users/dev/Shared",
            state: .working,
            lastUpdated: now
        )
        let thread2 = AgentSessionStatus(
            id: "t3-2",
            provider: .t3Code,
            surface: .gui,
            pid: 53144,
            projectName: "Shared",
            workspacePath: "/Users/dev/Shared",
            state: .working,
            lastUpdated: now
        )
        let sharedWSChild = AgentSessionStatus(
            id: "child-ws",
            provider: .claudeCode,
            surface: .t3Orchestrated,
            pid: 9201,
            parentT3PID: 53144,
            projectName: "Shared",
            workspacePath: "/Users/dev/Shared",
            state: .awaitingApproval,
            tokenUsage: TokenUsageSnapshot(inputTokens: 200),
            lastUpdated: now
        )
        let sharedPIDChild = AgentSessionStatus(
            id: "child-pid",
            provider: .codex,
            surface: .t3Orchestrated,
            pid: 9202,
            parentT3PID: 53144,
            projectName: "NoWorkspace",
            workspacePath: nil,
            state: .awaitingApproval,
            tokenUsage: TokenUsageSnapshot(inputTokens: 300),
            lastUpdated: now
        )

        let sessions = await provider.buildSessions(
            t3Result: T3CodeDetector.DetectionResult(sessions: [thread1, thread2], rootT3PIDs: [53144]),
            orchestratedChildren: [sharedWSChild, sharedPIDChild],
            duration: 0.01
        )

        // 2 distinct threads + 2 unmatched children surfaced once each (no fan-out)
        XCTAssertEqual(sessions.count, 4)

        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        XCTAssertEqual(byID["t3-1"]?.state, .working)
        XCTAssertEqual(byID["t3-2"]?.state, .working)
        XCTAssertEqual(byID["t3-child-child-ws"]?.pid, 9201)
        XCTAssertEqual(byID["t3-child-child-pid"]?.pid, 9202)

        // Verify each child PID appears at most once across all surfaced sessions
        let child9201Occurrences = sessions.flatMap(\.associatedProcesses).filter { $0.pid == 9201 }.count
        let child9202Occurrences = sessions.flatMap(\.associatedProcesses).filter { $0.pid == 9202 }.count
        XCTAssertEqual(child9201Occurrences, 1)
        XCTAssertEqual(child9202Occurrences, 1)
    }

    func testProviderMatchesUniqueWorkspaceChildOnceAndDoesNotMisattributeDifferentWorkspace() async throws {
        let provider = T3CodeProvider()
        let now = Date()
        let threadA = AgentSessionStatus(
            id: "t3-a",
            provider: .t3Code,
            surface: .gui,
            pid: nil,
            projectName: "RepoA",
            workspacePath: "/Users/dev/RepoA",
            state: .working,
            lastUpdated: now
        )
        let childA = AgentSessionStatus(
            id: "child-a",
            provider: .codex,
            surface: .t3Orchestrated,
            pid: 9301,
            parentT3PID: 53144,
            projectName: "RepoA",
            workspacePath: "/Users/dev/RepoA",
            state: .awaitingApproval,
            tokenUsage: TokenUsageSnapshot(inputTokens: 42),
            lastUpdated: now
        )
        let childB = AgentSessionStatus(
            id: "child-b",
            provider: .claudeCode,
            surface: .t3Orchestrated,
            pid: 9302,
            parentT3PID: 53144,
            projectName: "RepoB",
            workspacePath: "/Users/dev/RepoB",
            state: .working,
            tokenUsage: TokenUsageSnapshot(inputTokens: 99),
            lastUpdated: now
        )
        let strayIdleThread = AgentSessionStatus(
            id: "t3-idle",
            provider: .t3Code,
            surface: .gui,
            pid: nil,
            projectName: "Idle",
            workspacePath: "/Users/dev/Idle",
            state: .idle,
            lastUpdated: now
        )

        let sessions = await provider.buildSessions(
            t3Result: T3CodeDetector.DetectionResult(sessions: [threadA, strayIdleThread], rootT3PIDs: [53144]),
            orchestratedChildren: [childA, childB],
            duration: 0.01
        )

        XCTAssertEqual(sessions.count, 2)
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        XCTAssertNil(byID["t3-idle"])

        let surfacedA = try XCTUnwrap(byID["t3-a"])
        XCTAssertEqual(surfacedA.state, .waiting)
        XCTAssertNil(surfacedA.pid)
        XCTAssertEqual(surfacedA.associatedProcesses.map(\.pid), [9301])

        let surfacedB = try XCTUnwrap(byID["t3-child-child-b"])
        XCTAssertEqual(surfacedB.state, .working)
        XCTAssertEqual(surfacedB.pid, 9302)
        XCTAssertEqual(surfacedB.projectName, "RepoB")
    }

    func testProviderPreservesActiveSessionOnUnavailableMetadataError() async throws {
        let provider = T3CodeProvider()
        let now = Date()
        let liveThread = AgentSessionStatus(
            id: "t3-live",
            provider: .t3Code,
            surface: .gui,
            pid: nil,
            projectName: "RepoA",
            workspacePath: "/Users/dev/RepoA",
            state: .working,
            lastUpdated: now
        )

        let initial = await provider.buildSessions(
            t3Result: T3CodeDetector.DetectionResult(sessions: [liveThread], rootT3PIDs: [53144]),
            orchestratedChildren: [],
            duration: 0.01
        )
        XCTAssertEqual(initial.count, 1)
        XCTAssertEqual(initial.first?.state, .working)

        // Transient metadata read failure with live T3 root must preserve tracked session instead of finishing it
        let duringError = await provider.buildSessions(
            t3Result: T3CodeDetector.DetectionResult(
                sessions: [],
                rootT3PIDs: [53144],
                metadataStatus: .unavailable,
                metadataError: "Shell HTTP 401; SQLite state unavailable"
            ),
            orchestratedChildren: [],
            duration: 0.01
        )
        XCTAssertEqual(duringError.count, 1)
        let preserved = try XCTUnwrap(duringError.first)
        XCTAssertEqual(preserved.id, "t3-live")
        XCTAssertEqual(preserved.state, .working)
        let errorDiag = await provider.lastDiagnostics()
        XCTAssertEqual(errorDiag?.metadataStatus, .unavailable)
        XCTAssertEqual(errorDiag?.metadataError, "Shell HTTP 401; SQLite state unavailable")

        // Available empty result with no error transitions tracked session to finished normally
        let afterEmpty = await provider.buildSessions(
            t3Result: T3CodeDetector.DetectionResult(
                sessions: [],
                rootT3PIDs: [53144],
                metadataStatus: .available,
                metadataError: nil
            ),
            orchestratedChildren: [],
            duration: 0.01
        )
        let finished = try XCTUnwrap(afterEmpty.first(where: { $0.id == "t3-live" }))
        XCTAssertEqual(finished.state, .finished)
        let okDiag = await provider.lastDiagnostics()
        XCTAssertEqual(okDiag?.metadataStatus, .available)
        XCTAssertNil(okDiag?.metadataError)
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct StubResponse: Sendable {
        let statusCode: Int
        let data: Data
    }

    private static let lock = NSLock()
    private static var responses: [String: StubResponse] = [:]

    static func register(key: String, statusCode: Int, data: Data) {
        lock.lock()
        responses[key] = StubResponse(statusCode: statusCode, data: data)
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        responses.removeAll()
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let key = request.value(forHTTPHeaderField: "X-Stub-Key") ?? ""
        Self.lock.lock()
        let stub = Self.responses[key]
        Self.lock.unlock()

        guard let stub,
              let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: stub.statusCode,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

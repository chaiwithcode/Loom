//
//  T3CodeDetector.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Darwin
import Foundation
import SQLite3

public struct T3ServerRuntime: Codable, Sendable {
    public let pid: pid_t
    public let port: Int?
    public let origin: String?
    public let devUrl: String?
    public let serverVersion: String?
    public let startedAt: String?

    public init(
        pid: pid_t,
        port: Int? = nil,
        origin: String? = nil,
        devUrl: String? = nil,
        serverVersion: String? = nil,
        startedAt: String? = nil
    ) {
        self.pid = pid
        self.port = port
        self.origin = origin
        self.devUrl = devUrl
        self.serverVersion = serverVersion
        self.startedAt = startedAt
    }
}

public struct T3ActiveThreadRecord: Sendable, Equatable {
    public let threadID: String
    public let projectID: String
    public let title: String
    public let provider: String
    public let projectTitle: String?
    public let workspaceRoot: String?
    public let runStatus: String?
    public let pendingRequestsCount: Int
    public let updatedAt: Date?

    public var activeState: AgentRunState? {
        T3CodeDetector.positiveRunState(
            runStatus: runStatus,
            pendingRequestsCount: pendingRequestsCount
        )
    }

    public var state: AgentRunState {
        activeState ?? .inactive
    }
}

public final class T3CodeDetector: Sendable {
    public let baseDirectory: URL
    private let urlSession: URLSession

    public init(
        baseDirectory: URL? = nil,
        urlSession: URLSession? = nil,
        reader: BoundedJSONLReader = BoundedJSONLReader()
    ) {
        _ = reader
        if let baseDirectory = baseDirectory {
            self.baseDirectory = baseDirectory
        } else if let envPath = ProcessInfo.processInfo.environment["T3CODE_HOME"], !envPath.isEmpty {
            self.baseDirectory = URL(fileURLWithPath: envPath)
        } else {
            self.baseDirectory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3")
        }

        if let session = urlSession {
            self.urlSession = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 1.5
            config.timeoutIntervalForResource = 1.5
            config.waitsForConnectivity = false
            self.urlSession = URLSession(configuration: config)
        }
    }

    // MARK: - Server Runtime Resolution

    public func resolveServerRuntime(processTable: [pid_t: MonitoredProcess]? = nil) -> T3ServerRuntime? {
        let candidates = [
            baseDirectory.appendingPathComponent("userdata/server-runtime.json"),
            baseDirectory.appendingPathComponent("dev/userdata/server-runtime.json")
        ]

        let decoder = JSONDecoder()
        for path in candidates {
            guard let data = try? Data(contentsOf: path),
                  let runtime = try? decoder.decode(T3ServerRuntime.self, from: data) else {
                continue
            }

            // CRITICAL: Stale PID & PID reuse verification
            if let table = processTable {
                guard let proc = table[runtime.pid],
                      proc.pid == runtime.pid,
                      Self.isT3Process(proc) else {
                    continue
                }
                if let runtimeStart = Self.parseISO8601Date(runtime.startedAt),
                   let procStart = proc.startedAt,
                   abs(procStart.timeIntervalSince(runtimeStart)) > 5.0 {
                    continue
                }
            } else {
                // Posix probe: kill with signal 0 checks process existence without signaling
                guard kill(runtime.pid, 0) == 0 else {
                    continue
                }
            }

            return runtime
        }
        return nil
    }

    // MARK: - Loopback Environment Probe

    public static func isLoopbackOriginURL(_ origin: String) -> URL? {
        guard let url = URL(string: origin),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return nil
        }
        let allowedHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]
        guard allowedHosts.contains(host) else {
            return nil
        }
        return url
    }

    public func probeEnvironment(origin: String) async -> Bool {
        guard let baseURL = Self.isLoopbackOriginURL(origin) else { return false }
        let url = baseURL.appendingPathComponent(".well-known/t3/environment")
        do {
            let (_, response) = try await urlSession.data(from: url)
            if let httpResponse = response as? HTTPURLResponse {
                return httpResponse.statusCode == 200
            }
        } catch {
            return false
        }
        return false
    }

    private static let terminalRunStatuses: Set<String> = [
        "completed", "failed", "cancelled", "canceled", "stopped", "errored", "aborted"
    ]

    static func positiveRunState(
        runStatus: String?,
        pendingRequestsCount: Int = 0
    ) -> AgentRunState? {
        let normalized = runStatus?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // Terminal run statuses must never be overridden by stale pending requests.
        if let normalized, terminalRunStatuses.contains(normalized) {
            return nil
        }
        if pendingRequestsCount > 0 {
            return .awaitingApproval
        }
        guard let normalized, !normalized.isEmpty else {
            return nil
        }
        switch normalized {
        case "running", "starting", "preparing":
            return .working
        case "needs-attention", "waiting":
            return .awaitingApproval
        default:
            return nil
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func columnText(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }

    private static func parseISO8601Date(_ string: String?) -> Date? {
        guard let string = nonEmpty(string) else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    private static func normalizedThreadID(_ rawID: String) -> String {
        rawID.hasPrefix("t3-") ? rawID : "t3-\(rawID)"
    }

    // MARK: - Read-Only SQLite Threads & Runs Inspection

    private enum SQLiteReadResult {
        case records([T3ActiveThreadRecord])
        case unavailable(String)
    }

    public func readActiveThreads() -> [T3ActiveThreadRecord] {
        switch queryActiveThreads() {
        case .records(let records):
            return records
        case .unavailable:
            return []
        }
    }

    private func queryActiveThreads() -> SQLiteReadResult {
        let candidates = [
            baseDirectory.appendingPathComponent("userdata/statev2.sqlite"),
            baseDirectory.appendingPathComponent("dev/userdata/statev2.sqlite")
        ]
        guard let sqliteURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return .unavailable("SQLite state unavailable")
        }

        var db: OpaquePointer?
        let openFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI
        let uri = "file:\(sqliteURL.path)?mode=ro"
        let status = sqlite3_open_v2(uri, &db, openFlags, nil)
        guard status == SQLITE_OK, let validDB = db else {
            if let db = db { sqlite3_close(db) }
            return .unavailable("SQLite open failed")
        }
        defer { sqlite3_close(validDB) }

        sqlite3_busy_timeout(validDB, 250)

        let query = """
        SELECT 
            t.thread_id,
            t.project_id,
            t.title,
            t.default_provider,
            p.title AS project_title,
            p.workspace_root,
            r.status AS run_status,
            (SELECT COUNT(*) FROM orchestration_v2_projection_runtime_requests req WHERE req.thread_id = t.thread_id AND req.status = 'pending') AS pending_requests_count,
            t.updated_at
        FROM orchestration_v2_projection_threads t
        LEFT JOIN projection_projects p ON t.project_id = p.project_id
        LEFT JOIN (
            SELECT thread_id, status FROM orchestration_v2_projection_runs r1
            WHERE ordinal = (SELECT MAX(ordinal) FROM orchestration_v2_projection_runs r2 WHERE r2.thread_id = r1.thread_id)
        ) r ON t.thread_id = r.thread_id
        WHERE t.deleted_at IS NULL AND t.archived_at IS NULL AND p.deleted_at IS NULL
        ORDER BY t.updated_at DESC;
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(validDB, query, -1, &statement, nil) == SQLITE_OK,
              let stmt = statement else {
            return .unavailable("SQLite query prepare failed")
        }
        defer { sqlite3_finalize(stmt) }

        var records: [T3ActiveThreadRecord] = []

        while true {
            let stepResult = sqlite3_step(stmt)
            if stepResult == SQLITE_DONE {
                break
            }
            guard stepResult == SQLITE_ROW else {
                return .unavailable("SQLite query failed")
            }

            // Filter by positive work/attention evidence before decoding project, title, or timestamps
            let runStatus = Self.nonEmpty(Self.columnText(stmt, index: 6))
            let pendingCount = max(0, Int(sqlite3_column_int(stmt, 7)))
            guard Self.positiveRunState(
                runStatus: runStatus,
                pendingRequestsCount: pendingCount
            ) != nil else {
                continue
            }

            guard let threadID = Self.nonEmpty(Self.columnText(stmt, index: 0)) else {
                continue
            }
            let projectID = Self.columnText(stmt, index: 1) ?? ""
            let title = Self.columnText(stmt, index: 2) ?? ""
            let provider = Self.columnText(stmt, index: 3) ?? ""
            let projectTitle = Self.nonEmpty(Self.columnText(stmt, index: 4))
            let workspaceRoot = Self.nonEmpty(Self.columnText(stmt, index: 5))
            let updatedAt = Self.parseISO8601Date(Self.columnText(stmt, index: 8))

            records.append(
                T3ActiveThreadRecord(
                    threadID: threadID,
                    projectID: projectID,
                    title: title,
                    provider: provider,
                    projectTitle: projectTitle,
                    workspaceRoot: workspaceRoot,
                    runStatus: runStatus,
                    pendingRequestsCount: pendingCount,
                    updatedAt: updatedAt
                )
            )
        }

        return .records(records)
    }

    // MARK: - Child Process Deduplication Helper

    private static func isT3Process(_ proc: MonitoredProcess) -> Bool {
        let lowerName = proc.name.lowercased()
        let lowerPath = proc.executablePath.lowercased()
        return lowerName == "t3code"
            || lowerName == "t3"
            || lowerPath.contains("t3 code")
            || lowerPath.contains("/t3code")
    }

    public func collectT3AncestorPIDs(
        table: [pid_t: MonitoredProcess],
        serverPID: pid_t?
    ) -> Set<pid_t> {
        var t3PIDs = findRunningT3AppPIDs(in: table)
        if let sPID = serverPID, sPID > 1,
           let proc = table[sPID],
           Self.isT3Process(proc) {
            t3PIDs.insert(sPID)
        } else if let sPID = serverPID, sPID > 1, table[sPID] == nil {
            t3PIDs.insert(sPID)
        }
        return t3PIDs
    }

    // MARK: - Orchestrator detect() Entrypoint

    public struct DetectionResult: Sendable {
        public let sessions: [AgentSessionStatus]
        /// All root PIDs owned by T3Code (server daemon + macOS wrapper apps) used to deduplicate child CLIs.
        public let rootT3PIDs: Set<pid_t>
        public let metadataStatus: ProviderDiscoveryDiagnostics.MetadataStatus
        public let metadataError: String?
        /// Optional provider hint per normalized thread ID (e.g. "codex", "claude", "antigravity").
        public let providerBySessionID: [String: String]

        public init(
            sessions: [AgentSessionStatus],
            rootT3PIDs: Set<pid_t>,
            metadataStatus: ProviderDiscoveryDiagnostics.MetadataStatus = .available,
            metadataError: String? = nil,
            providerBySessionID: [String: String] = [:]
        ) {
            self.sessions = sessions
            self.rootT3PIDs = rootT3PIDs
            self.metadataStatus = metadataStatus
            self.metadataError = metadataError
            self.providerBySessionID = providerBySessionID
        }
    }

    public static func resolveT3HomeDirectory() -> URL {
        if let customHome = ProcessInfo.processInfo.environment["T3CODE_HOME"], !customHome.isEmpty {
            return URL(fileURLWithPath: (customHome as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3", isDirectory: true)
    }

    public func findRunningT3AppPIDs(in processTable: [pid_t: MonitoredProcess]) -> Set<pid_t> {
        var pids = Set<pid_t>()
        for (pid, proc) in processTable where Self.isT3Process(proc) {
            pids.insert(pid)
        }
        return pids
    }

    public func detect(processTable: [pid_t: MonitoredProcess]) async -> DetectionResult {
        var rootPIDs = findRunningT3AppPIDs(in: processTable)

        // 1. Check server-runtime.json (prod and dev paths)
        let activeRuntime = resolveServerRuntime(processTable: processTable)
        if let runtime = activeRuntime {
            rootPIDs.insert(runtime.pid)
        }

        // If neither the server PID nor any T3Code process is alive, return empty
        guard !rootPIDs.isEmpty else {
            return DetectionResult(sessions: [], rootT3PIDs: [])
        }

        // 2. Try querying loopback /api/orchestration/shell if runtime origin is valid loopback HTTP(S)
        var shellFailureReason: String?
        if let runtime = activeRuntime,
           let origin = Self.nonEmpty(runtime.origin) {
            if let baseURL = Self.isLoopbackOriginURL(origin) {
                let shellURL = baseURL.appendingPathComponent("api/orchestration/shell")
                switch await fetchOrchestrationSessions(from: shellURL) {
                case .sessions(let shellSessions, let providerMap):
                    // Treat a successful response (including explicit empty threads: []) as authoritative
                    return DetectionResult(
                        sessions: shellSessions,
                        rootT3PIDs: rootPIDs,
                        metadataStatus: .available,
                        metadataError: nil,
                        providerBySessionID: providerMap
                    )
                case .unavailable(let reason):
                    shellFailureReason = reason
                }
            } else {
                shellFailureReason = "Rejected non-loopback shell origin"
            }
        }

        // 2b. Fallback to read-only SQLite statev2 database when shell is unavailable
        switch queryActiveThreads() {
        case .records(let sqliteThreads):
            var sessions: [AgentSessionStatus] = []
            var providerMap: [String: String] = [:]
            for thread in sqliteThreads {
                guard let activeState = thread.activeState else { continue }
                let normalizedID = Self.normalizedThreadID(thread.threadID)
                if let providerHint = Self.nonEmpty(thread.provider) {
                    providerMap[normalizedID] = providerHint
                }
                let workspacePath = Self.nonEmpty(thread.workspaceRoot)
                let projectName = Self.nonEmpty(thread.projectTitle)
                    ?? workspacePath.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? Self.nonEmpty(thread.title)
                    ?? "T3Code Workspace"
                sessions.append(
                    AgentSessionStatus(
                        id: normalizedID,
                        provider: .t3Code,
                        surface: .gui,
                        pid: nil,
                        parentT3PID: nil,
                        projectName: projectName,
                        workspacePath: workspacePath,
                        gitBranch: nil,
                        modelName: nil,
                        state: activeState,
                        tokenUsage: nil,
                        lastUpdated: thread.updatedAt
                    )
                )
            }
            return DetectionResult(
                sessions: sessions,
                rootT3PIDs: rootPIDs,
                metadataStatus: shellFailureReason != nil ? .partial : .available,
                metadataError: shellFailureReason,
                providerBySessionID: providerMap
            )
        case .unavailable(let sqliteReason):
            // 3. Live T3 roots exist but metadata sources failed/missing: preserve roots and report unavailable
            let combinedReason: String
            if let shellFailureReason {
                combinedReason = "\(shellFailureReason); \(sqliteReason)"
            } else {
                combinedReason = sqliteReason
            }
            return DetectionResult(
                sessions: [],
                rootT3PIDs: rootPIDs,
                metadataStatus: .unavailable,
                metadataError: combinedReason
            )
        }
    }

    private enum ShellFetchResult {
        case sessions([AgentSessionStatus], providerBySessionID: [String: String])
        case unavailable(String)
    }

    private struct OrchestrationShellResponse: Decodable, Sendable {
        let projects: [T3Project]?
        let threads: [T3Thread]?
    }

    private struct T3Project: Decodable, Sendable {
        let id: String
        let title: String?
        let workspaceRoot: String?
    }

    private struct T3Thread: Decodable, Sendable {
        let id: String
        let projectId: String?
        let title: String?
        let model: String?
        let defaultProvider: String?
        let provider: String?
        let status: String?
        let runStatus: String?
        let pendingRequestsCount: Int?
        let updatedAt: String?
    }

    private static let inactiveShellStatuses: Set<String> = [
        "settled", "snoozed", "archived", "deleted", "completed"
    ]

    private func fetchOrchestrationSessions(from url: URL) async -> ShellFetchResult {
        do {
            let (data, response) = try await urlSession.data(from: url)
            guard let http = response as? HTTPURLResponse else {
                return .unavailable("Shell response invalid")
            }
            guard (200...299).contains(http.statusCode) else {
                return .unavailable("Shell HTTP \(http.statusCode)")
            }
            let shell = try JSONDecoder().decode(OrchestrationShellResponse.self, from: data)
            // Missing `threads` key (or null) is malformed; explicit `threads: []` is authoritative empty
            guard let threads = shell.threads else {
                return .unavailable("Shell payload missing threads")
            }
            let projectsByID = Dictionary(
                (shell.projects ?? []).map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )

            var results: [AgentSessionStatus] = []
            var providerMap: [String: String] = [:]

            for thread in threads {
                guard let rawID = Self.nonEmpty(thread.id) else { continue }

                if let status = Self.nonEmpty(thread.status)?.lowercased(),
                   Self.inactiveShellStatuses.contains(status) {
                    continue
                }

                guard let runState = Self.positiveRunState(
                    runStatus: thread.runStatus,
                    pendingRequestsCount: max(0, thread.pendingRequestsCount ?? 0)
                ) else {
                    continue
                }

                let normalizedID = Self.normalizedThreadID(rawID)
                if let providerHint = Self.nonEmpty(thread.defaultProvider) ?? Self.nonEmpty(thread.provider) {
                    providerMap[normalizedID] = providerHint
                }

                let project = thread.projectId.flatMap { projectsByID[$0] }
                let workspacePath = Self.nonEmpty(project?.workspaceRoot)
                let projectName = workspacePath.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? Self.nonEmpty(project?.title)
                    ?? Self.nonEmpty(thread.title)
                    ?? "T3Code Workspace"

                let updatedDate = Self.parseISO8601Date(thread.updatedAt)

                results.append(
                    AgentSessionStatus(
                        id: normalizedID,
                        provider: .t3Code,
                        surface: .gui,
                        pid: nil,
                        parentT3PID: nil,
                        projectName: projectName,
                        workspacePath: workspacePath,
                        gitBranch: nil,
                        modelName: Self.nonEmpty(thread.model),
                        state: runState,
                        tokenUsage: nil,
                        lastUpdated: updatedDate
                    )
                )
            }
            return .sessions(results, providerBySessionID: providerMap)
        } catch is DecodingError {
            return .unavailable("Shell payload malformed")
        } catch {
            return .unavailable("Shell unavailable")
        }
    }
}

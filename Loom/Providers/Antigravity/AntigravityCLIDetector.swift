//
//  AntigravityCLIDetector.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Darwin
import Foundation
import os
import SQLite3

public struct AntigravityLiveProcess: Sendable, Equatable {
    public let pid: pid_t
    public let ppid: pid_t
    public let name: String
    public let executablePath: String
    public let cwd: String?
    public let parentT3PID: pid_t?
    public let surface: AgentSurface

    public init(
        pid: pid_t,
        ppid: pid_t,
        name: String,
        executablePath: String,
        cwd: String?,
        parentT3PID: pid_t? = nil,
        surface: AgentSurface = .cli
    ) {
        self.pid = pid
        self.ppid = ppid
        self.name = name
        self.executablePath = executablePath
        self.cwd = cwd
        self.parentT3PID = parentT3PID
        self.surface = surface
    }
}

public struct AntigravityCLISessionRecord: Sendable, Equatable {
    public let sessionID: String
    public let pid: pid_t?
    public let parentT3PID: pid_t?
    public let surface: AgentSurface
    public let cwd: String?
    public let title: String?
    public let model: String?
    public let state: AgentRunState
    public let tokenUsage: TokenUsageSnapshot
    public let fileURL: URL
    public let lastModifiedAt: Date

    public init(
        sessionID: String,
        pid: pid_t? = nil,
        parentT3PID: pid_t? = nil,
        surface: AgentSurface = .cli,
        cwd: String? = nil,
        title: String? = nil,
        model: String? = nil,
        state: AgentRunState,
        tokenUsage: TokenUsageSnapshot,
        fileURL: URL,
        lastModifiedAt: Date = Date()
    ) {
        self.sessionID = sessionID
        self.pid = pid
        self.parentT3PID = parentT3PID
        self.surface = surface
        self.cwd = cwd
        self.title = title
        self.model = model
        self.state = state
        self.tokenUsage = tokenUsage
        self.fileURL = fileURL
        self.lastModifiedAt = lastModifiedAt
    }
}

public final class AntigravityCLIDetector: Sendable {
    private let reader: BoundedJSONLReader
    private let customBaseDirectory: URL?
    public var baseDirectory: URL {
        customBaseDirectory ?? Self.resolveAntigravityCLIDirectory()
    }
    public var jsonlReader: BoundedJSONLReader { reader }

    /// Thread-safe cache mapping Antigravity conversation UUID -> resolved CWD from live `agy` process.
    private let cwdCache = OSAllocatedUnfairLock(initialState: [String: String]())

    public init(
        baseDirectory: URL? = nil,
        reader: BoundedJSONLReader = BoundedJSONLReader(),
        jsonlReader: BoundedJSONLReader? = nil
    ) {
        self.customBaseDirectory = baseDirectory
        self.reader = jsonlReader ?? reader
    }

    public func recordCWD(_ cwd: String, for sessionID: String) {
        cwdCache.withLock { $0[sessionID] = cwd }
    }

    public func cachedCWD(for sessionID: String) -> String? {
        cwdCache.withLock { $0[sessionID] }
    }

    public struct AntigravityStepLine: Decodable, Sendable {
        public let step_index: Int?
        public let type: String?
        public let created_at: String?
        public let model: String?

        public init(step_index: Int? = nil, type: String? = nil, created_at: String? = nil, model: String? = nil) {
            self.step_index = step_index
            self.type = type
            self.created_at = created_at
            self.model = model
        }
    }

    public struct AntigravitySettingsFile: Decodable, Sendable {
        public let model: String?
        public let defaultModel: String?

        public init(model: String? = nil, defaultModel: String? = nil) {
            self.model = model
            self.defaultModel = defaultModel
        }
    }

    // MARK: - Main detect() Entrypoint (NEW_PLANS Section 4)

    public func detect(
        processTable: [pid_t: MonitoredProcess],
        t3RootPIDs: Set<pid_t>
    ) -> [AgentSessionStatus] {
        // 1. Match live `agy`, `agy_*` (e.g. `agy_acp_server.par`), or `antigravity` CLI processes (excluding GUI .app bundles)
        let liveAgyProcs = processTable.values.filter { proc in
            let lowerName = proc.name.lowercased()
            let lowerPath = proc.executablePath.lowercased()
            guard !lowerPath.contains(".app/contents/") else { return false }
            return lowerName == "agy"
                || lowerName.hasPrefix("agy_")
                || lowerName == "antigravity"
                || lowerPath.hasSuffix("/agy")
                || lowerPath.contains("/agy_acp_server")
                || lowerPath.contains("/antigravity-cli/")
                || lowerPath.contains("antigravity-cli")
        }.sorted { $0.pid < $1.pid }

        let configuredModel = readConfiguredModel()
        let recentTranscripts = findRecentBrainTranscripts(maxConversations: 8)
        let summaryResult: ConversationSummaryQueryResult = liveAgyProcs.isEmpty
            ? ConversationSummaryQueryResult(entries: [:], hasLifecycleColumns: false)
            : readConversationSummaries(
                for: recentTranscripts.map(\.uuid),
                includeTitle: false
            )
        let dbSummaries = summaryResult.entries
        let hasLifecycleColumns = summaryResult.hasLifecycleColumns
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path

        // 2. Positive correlation only: explicit CWD cache or unambiguous active DB identity.
        // Never pair unordered PIDs to recent transcripts by index or mtime alone, and never
        // let stale/killed DB history compete with active rows or populate learned mappings.
        var transcriptCWDs: [String: String] = [:]
        var activeDBTranscriptsByCWD: [String: [(uuid: String, url: URL, mtime: Date)]] = [:]
        var fallbackTranscriptsByCWD: [String: [(uuid: String, url: URL, mtime: Date)]] = [:]

        for entry in recentTranscripts {
            let cachedCWD = cwdCache.withLock { $0[entry.uuid] }
            let dbEntry = dbSummaries[entry.uuid]

            // If DB has lifecycle columns and marks this row inactive/killed, exclude it from matching.
            if let dbEntry, hasLifecycleColumns, !dbEntry.isActive {
                continue
            }

            let knownCWD = cachedCWD ?? dbEntry?.cwd
            guard let normalized = Self.normalizePath(knownCWD) else { continue }
            transcriptCWDs[entry.uuid] = normalized
            guard normalized != "/", normalized != homePath else { continue }

            if let dbEntry, hasLifecycleColumns, dbEntry.isActive {
                activeDBTranscriptsByCWD[normalized, default: []].append(entry)
            } else {
                fallbackTranscriptsByCWD[normalized, default: []].append(entry)
            }
        }

        var procsByCWD: [String: [MonitoredProcess]] = [:]
        for proc in liveAgyProcs {
            guard let normalized = Self.normalizePath(proc.cwd),
                  normalized != "/",
                  normalized != homePath else {
                continue
            }
            procsByCWD[normalized, default: []].append(proc)
        }

        var results: [AgentSessionStatus] = []
        var matchedUUIDs = Set<String>()

        for proc in liveAgyProcs {
            let parentT3 = ProcessTreeScanner.findAncestor(of: proc.pid, in: processTable, matching: t3RootPIDs)
            let surface: AgentSurface = parentT3 != nil ? .t3Orchestrated : .cli
            let normalizedCwd = Self.normalizePath(proc.cwd)

            // Prefer unambiguous active DB evidence; fall back only to unique explicit CWD cache/legacy DB match.
            let transcriptEntry: (uuid: String, url: URL, mtime: Date)? = {
                guard let cwd = normalizedCwd,
                      cwd != "/",
                      cwd != homePath,
                      procsByCWD[cwd]?.count == 1 else {
                    return nil
                }
                if let activeCandidates = activeDBTranscriptsByCWD[cwd], !activeCandidates.isEmpty {
                    return activeCandidates.count == 1 ? activeCandidates[0] : nil
                }
                if let fallbackCandidates = fallbackTranscriptsByCWD[cwd], fallbackCandidates.count == 1 {
                    return fallbackCandidates[0]
                }
                return nil
            }()

            // Filter out background agy helper processes without a valid workspace or explicit match.
            if transcriptEntry == nil && (normalizedCwd == nil || normalizedCwd == "/" || normalizedCwd == homePath) {
                continue
            }

            let uuid = transcriptEntry?.uuid ?? "agy-pid-\(proc.pid)"
            if let entry = transcriptEntry {
                matchedUUIDs.insert(entry.uuid)
            }

            let resolvedCWD = proc.cwd ?? transcriptCWDs[uuid]
            let projectName: String = {
                guard let path = resolvedCWD else { return "agy" }
                if URL(fileURLWithPath: path).standardizedFileURL.path == homePath {
                    return "Home (~)"
                }
                let rawName = URL(fileURLWithPath: path).lastPathComponent
                return (rawName.isEmpty || rawName == "/") ? "agy" : rawName
            }()

            var state: AgentRunState = processTable.values.contains { $0.ppid == proc.pid } ? .working : .idle
            var lastUpdated: Date? = proc.startedAt
            var detectedModel = configuredModel

            if let entry = transcriptEntry, let snapshot = reader.readSnapshot(at: entry.url) {
                lastUpdated = snapshot.modifiedAt
                let parsed = JSONLProviderParsers.parseAntigravity(snapshot: snapshot)
                if let parsedModel = parsed.model, !parsedModel.isEmpty {
                    detectedModel = parsedModel
                }
                let dbEntry = hasLifecycleColumns ? dbSummaries[entry.uuid] : nil
                state = inferState(
                    proc: proc,
                    processTable: processTable,
                    snapshot: snapshot,
                    lastStepType: parsed.lastStepType,
                    lastToolNames: parsed.lastToolNames,
                    dbIsWaiting: dbEntry?.isWaiting,
                    dbIsRunning: dbEntry?.isRunning
                )
            }

            results.append(
                AgentSessionStatus(
                    id: uuid,
                    provider: .antigravity,
                    surface: surface,
                    pid: proc.pid,
                    parentT3PID: parentT3,
                    projectName: projectName,
                    workspacePath: resolvedCWD,
                    gitBranch: nil,
                    modelName: detectedModel,
                    state: state,
                    tokenUsage: nil,
                    lastUpdated: lastUpdated,
                    startedAt: proc.startedAt
                )
            )
        }

        // 3. Surface recent inactive CLI brain sessions from today (never learning mappings from stale DB rows)
        for entry in recentTranscripts where !matchedUUIDs.contains(entry.uuid) {
            guard Calendar.current.isDateInToday(entry.mtime) else { continue }
            let knownCWD = transcriptCWDs[entry.uuid]
            let projectName: String = {
                guard let path = knownCWD else { return "agy-session" }
                if URL(fileURLWithPath: path).standardizedFileURL.path == homePath {
                    return "Home (~)"
                }
                let rawName = URL(fileURLWithPath: path).lastPathComponent
                return (rawName.isEmpty || rawName == "/") ? "agy-session" : rawName
            }()

            results.append(
                AgentSessionStatus(
                    id: entry.uuid,
                    provider: .antigravity,
                    surface: .cli,
                    pid: nil,
                    parentT3PID: nil,
                    projectName: projectName,
                    workspacePath: knownCWD,
                    gitBranch: nil,
                    modelName: configuredModel,
                    state: .inactive,
                    tokenUsage: nil,
                    lastUpdated: entry.mtime
                )
            )
        }

        return results
    }

    // MARK: - Helpers

    public static func resolveAntigravityCLIDirectory() -> URL {
        if let customHome = ProcessInfo.processInfo.environment["ANTIGRAVITY_HOME"], !customHome.isEmpty {
            return URL(fileURLWithPath: (customHome as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
    }

    public func readConfiguredModel() -> String? {
        let settingsURL = baseDirectory.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: settingsURL),
              let settings = try? JSONDecoder().decode(AntigravitySettingsFile.self, from: data) else {
            return nil
        }
        return settings.model ?? settings.defaultModel
    }

    public func findRecentBrainTranscripts(maxConversations: Int = 8) -> [(uuid: String, url: URL, mtime: Date)] {
        let brainRoot = baseDirectory.appendingPathComponent("brain", isDirectory: true)
        let fm = FileManager.default
        guard let convDirs = try? fm.contentsOfDirectory(
            at: brainRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var transcripts: [(uuid: String, url: URL, mtime: Date)] = []

        for dir in convDirs {
            let uuid = dir.lastPathComponent
            let transcriptURL = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard fm.fileExists(atPath: transcriptURL.path),
                  let mtime = try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
                continue
            }
            transcripts.append((uuid, transcriptURL, mtime))
        }

        transcripts.sort {
            if $0.mtime != $1.mtime {
                return $0.mtime > $1.mtime
            }
            return $0.uuid < $1.uuid
        }
        return Array(transcripts.prefix(maxConversations))
    }

    private static func normalizePath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    public func parseTailStep(from snapshot: JSONLSnapshot) -> AntigravityStepLine? {
        let decoder = JSONDecoder()
        for line in snapshot.tailLines.reversed() {
            if let step = try? decoder.decode(AntigravityStepLine.self, from: line) {
                return step
            }
        }
        return nil
    }

    public func inferState(
        proc: MonitoredProcess,
        processTable: [pid_t: MonitoredProcess],
        snapshot: JSONLSnapshot,
        lastStepType: String?,
        lastToolNames: [String] = [],
        dbIsWaiting: Bool? = nil,
        dbIsRunning: Bool? = nil
    ) -> AgentRunState {
        // Explicit DB waiting takes priority over generic child processes (e.g. language server).
        if dbIsWaiting == true {
            return .awaitingApproval
        }

        // Explicit DB running takes priority over idle or stale transcript steps.
        if dbIsRunning == true {
            return .working
        }

        let hasActiveChild = processTable.values.contains { $0.ppid == proc.pid }
        if hasActiveChild {
            return .working
        }

        if lastStepType == "PLANNER_RESPONSE" && lastToolNames.contains("ask_question") {
            return .awaitingApproval
        }

        let age = Date().timeIntervalSince(snapshot.modifiedAt)
        if age < 4.0 {
            return .working
        }

        return .idle
    }

    // MARK: - Compatibility Methods (for Existing Tests)

    public func findLiveAntigravityProcesses(
        table: [pid_t: MonitoredProcess],
        t3AncestorPIDs: Set<pid_t> = []
    ) -> [AntigravityLiveProcess] {
        var processes: [AntigravityLiveProcess] = []

        for (pid, proc) in table {
            guard pid > 1 else { continue }
            let lowerName = proc.name.lowercased()
            let lowerPath = proc.executablePath.lowercased()

            let isAgy = lowerName == "agy" ||
                lowerPath.hasSuffix("/agy") ||
                lowerName.hasPrefix("agy_") ||
                lowerPath.contains("/antigravity-cli/")

            guard isAgy else { continue }

            let parentT3 = ProcessTreeScanner.findAncestor(of: pid, in: table, matching: t3AncestorPIDs)
            let surface: AgentSurface = parentT3 != nil ? .t3Orchestrated : .cli
            let cwd = proc.cwd ?? ProcessTreeScanner.resolveCWD(for: pid)

            processes.append(
                AntigravityLiveProcess(
                    pid: pid,
                    ppid: proc.ppid,
                    name: proc.name,
                    executablePath: proc.executablePath,
                    cwd: cwd,
                    parentT3PID: parentT3,
                    surface: surface
                )
            )
        }

        return processes
    }

    public func findRecentTranscriptURLs() -> [URL] {
        let brainDir = baseDirectory.appendingPathComponent("brain")
        guard FileManager.default.fileExists(atPath: brainDir.path) else { return [] }

        let fileManager = FileManager.default
        guard let subdirs = try? fileManager.contentsOfDirectory(
            at: brainDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var candidateURLs: [URL] = []
        for dir in subdirs {
            let transcriptURL = dir
                .appendingPathComponent(".system_generated")
                .appendingPathComponent("logs")
                .appendingPathComponent("transcript.jsonl")

            if fileManager.fileExists(atPath: transcriptURL.path) {
                candidateURLs.append(transcriptURL)
            }
        }

        // Sort descending by modification date
        return candidateURLs.sorted { u1, u2 in
            let date1 = (try? u1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            let date2 = (try? u2.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
            return date1 > date2
        }
    }

    public func detectSessions(
        table: [pid_t: MonitoredProcess],
        t3AncestorPIDs: Set<pid_t> = [],
        now: Date = Date()
    ) -> [AntigravityCLISessionRecord] {
        let liveProcesses = findLiveAntigravityProcesses(table: table, t3AncestorPIDs: t3AncestorPIDs)
        let transcriptURLs = findRecentTranscriptURLs()

        // Read conversation_summaries.db if present to seed CWD and titles
        let dbSummaries = readConversationSummaries(for: nil, includeTitle: true).entries

        var sessions: [AntigravityCLISessionRecord] = []
        var claimedPIDs = Set<pid_t>()

        for url in transcriptURLs {
            guard let snapshot = reader.readSnapshot(at: url) else { continue }
            let parsed = JSONLProviderParsers.parseAntigravity(snapshot: snapshot)

            // The conversation UUID is 3 path components up from transcript.jsonl
            // (.../brain/<UUID>/.system_generated/logs/transcript.jsonl)
            let sessionID = url
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .lastPathComponent

            let summary = dbSummaries[sessionID]

            // Resolve CWD: check memory cache -> check DB summary -> check single live proc
            var resolvedCWD = cwdCache.withLock { $0[sessionID] } ?? summary?.cwd
            if resolvedCWD == nil, liveProcesses.count == 1, let singleCWD = liveProcesses.first?.cwd {
                resolvedCWD = singleCWD
                cwdCache.withLock { $0[sessionID] = singleCWD }
            }

            // Correlate with running process via resolved CWD
            let matchingProcess = liveProcesses.first { proc in
                !claimedPIDs.contains(proc.pid) &&
                proc.cwd != nil &&
                proc.cwd == resolvedCWD
            }

            let pid: pid_t?
            let parentT3: pid_t?
            let surface: AgentSurface
            let state: AgentRunState

            if let proc = matchingProcess {
                claimedPIDs.insert(proc.pid)
                pid = proc.pid
                parentT3 = proc.parentT3PID
                surface = proc.surface

                if let procCWD = proc.cwd {
                    resolvedCWD = procCWD
                    cwdCache.withLock { $0[sessionID] = procCWD }
                }

                // Determine state
                if parsed.lastStepType == "USER_INPUT" {
                    state = .working
                } else if parsed.lastStepType == "PLANNER_RESPONSE" {
                    if parsed.lastToolNames.contains("ask_question") {
                        state = .awaitingApproval
                    } else if parsed.lastStepStatus == "DONE" && parsed.lastToolNames.isEmpty {
                        let stepDate = parsed.lastCreatedAt ?? snapshot.modifiedAt
                        if now.timeIntervalSince(stepDate) > 2.0 {
                            state = .idle
                        } else {
                            state = .working
                        }
                    } else {
                        state = .working
                    }
                } else if parsed.lastStepType != nil && parsed.lastStepType != "USER_SETTINGS_CHANGE" {
                    state = .working
                } else {
                    state = .idle
                }
            } else {
                pid = nil
                parentT3 = nil
                surface = .cli
                state = .inactive
            }

            sessions.append(
                AntigravityCLISessionRecord(
                    sessionID: sessionID,
                    pid: pid,
                    parentT3PID: parentT3,
                    surface: surface,
                    cwd: resolvedCWD,
                    title: summary?.title,
                    model: parsed.model,
                    state: state,
                    tokenUsage: parsed.tokenUsage,
                    fileURL: url,
                    lastModifiedAt: snapshot.modifiedAt
                )
            )
        }

        return sessions
    }

    public func calculateDailyTokenUsage(
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> TokenUsageSnapshot {
        let transcriptURLs = findRecentTranscriptURLs()
        var totalInput = 0
        var totalCached = 0
        var totalOutput = 0

        for url in transcriptURLs {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modDate = values.contentModificationDate,
                  calendar.isDate(modDate, inSameDayAs: now) else {
                continue
            }

            guard let snapshot = reader.readSnapshot(at: url) else { continue }
            let parsed = JSONLProviderParsers.parseAntigravity(snapshot: snapshot)

            totalInput += parsed.tokenUsage.inputTokens
            totalCached += parsed.tokenUsage.cachedInputTokens
            totalOutput += parsed.tokenUsage.outputTokens
        }

        return TokenUsageSnapshot(
            inputTokens: totalInput,
            cachedInputTokens: totalCached,
            outputTokens: totalOutput,
            reasoningTokens: 0
        )
    }

    private struct ConversationSummaryEntry {
        let title: String
        let cwd: String?
        let status: String
        let notFullyIdle: Bool
        let hasWaitingSteps: Bool
        let killed: Bool

        var isWaiting: Bool {
            !killed && (
                hasWaitingSteps ||
                status == "CASCADE_RUN_STATUS_WAITING" ||
                status == "CASCADE_RUN_STATUS_USER_INPUT_REQUIRED" ||
                (status == "CASCADE_RUN_STATUS_IDLE" && notFullyIdle)
            )
        }

        var isRunning: Bool {
            !killed && status == "CASCADE_RUN_STATUS_RUNNING"
        }

        var isActive: Bool {
            isWaiting || isRunning || (!killed && notFullyIdle)
        }
    }

    private struct ConversationSummaryQueryResult {
        let entries: [String: ConversationSummaryEntry]
        let hasLifecycleColumns: Bool
    }

    private func readConversationSummaries(
        for candidateIDs: [String]?,
        includeTitle: Bool
    ) -> ConversationSummaryQueryResult {
        let dbURL = baseDirectory.appendingPathComponent("conversation_summaries.db")
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            return ConversationSummaryQueryResult(entries: [:], hasLifecycleColumns: false)
        }
        if let candidateIDs, candidateIDs.isEmpty {
            return ConversationSummaryQueryResult(entries: [:], hasLifecycleColumns: false)
        }

        // Open direct read-only without immutable=1 so live WAL updates are visible.
        // Never copy the provider database to temp; degrade gracefully if direct read fails.
        return Self.querySummaries(
            url: dbURL,
            candidateIDs: candidateIDs,
            includeTitle: includeTitle
        ) ?? ConversationSummaryQueryResult(entries: [:], hasLifecycleColumns: false)
    }

    private static func querySummaries(
        url: URL,
        candidateIDs: [String]?,
        includeTitle: Bool
    ) -> ConversationSummaryQueryResult? {
        let uri = url.standardizedFileURL.absoluteString

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let validDB = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(validDB) }

        sqlite3_busy_timeout(validDB, 250)

        var columns = Set<String>()
        var pragmaStmt: OpaquePointer?
        if sqlite3_prepare_v2(validDB, "PRAGMA table_info(conversation_summaries);", -1, &pragmaStmt, nil) == SQLITE_OK,
           let validPragma = pragmaStmt {
            defer { sqlite3_finalize(validPragma) }
            while sqlite3_step(validPragma) == SQLITE_ROW {
                if let nameCol = sqlite3_column_text(validPragma, 1) {
                    columns.insert(String(cString: nameCol))
                }
            }
        } else {
            return nil
        }

        guard columns.contains("conversation_id"), columns.contains("workspace_uris") else {
            return ConversationSummaryQueryResult(entries: [:], hasLifecycleColumns: false)
        }

        let titleExpr = (includeTitle && columns.contains("title")) ? "title" : "''"
        let statusExpr = columns.contains("status") ? "status" : "''"
        let notFullyIdleExpr = columns.contains("not_fully_idle") ? "not_fully_idle" : "0"
        let hasWaitingExpr = columns.contains("has_waiting_steps") ? "has_waiting_steps" : "0"
        let killedExpr = columns.contains("killed") ? "killed" : "0"
        let hasLifecycleColumns = columns.contains("status")
            || columns.contains("not_fully_idle")
            || columns.contains("has_waiting_steps")

        let boundedIDs = candidateIDs.map { Array($0.prefix(64)) }
        let whereClause: String
        if let ids = boundedIDs, !ids.isEmpty {
            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
            whereClause = " WHERE conversation_id IN (\(placeholders))"
        } else {
            whereClause = ""
        }

        let query = "SELECT conversation_id, \(titleExpr), workspace_uris, \(statusExpr), \(notFullyIdleExpr), \(hasWaitingExpr), \(killedExpr) FROM conversation_summaries\(whereClause)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(validDB, query, -1, &stmt, nil) == SQLITE_OK, let validStmt = stmt else {
            return nil
        }
        defer { sqlite3_finalize(validStmt) }

        if let ids = boundedIDs {
            let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (index, id) in ids.enumerated() {
                sqlite3_bind_text(validStmt, Int32(index + 1), id, -1, sqliteTransient)
            }
        }

        var results: [String: ConversationSummaryEntry] = [:]

        var stepStatus: Int32 = SQLITE_ROW
        while true {
            stepStatus = sqlite3_step(validStmt)
            guard stepStatus == SQLITE_ROW else { break }
            guard let idCol = sqlite3_column_text(validStmt, 0) else { continue }
            let id = String(cString: idCol)
            let title = sqlite3_column_text(validStmt, 1).map { String(cString: $0) } ?? ""
            let urisJSON = sqlite3_column_text(validStmt, 2).map { String(cString: $0) } ?? ""
            let status = sqlite3_column_text(validStmt, 3).map { String(cString: $0) } ?? ""
            let notFullyIdle = sqlite3_column_int64(validStmt, 4) != 0
            let hasWaitingSteps = sqlite3_column_int64(validStmt, 5) != 0
            let killed = sqlite3_column_int64(validStmt, 6) != 0

            let parsedCWD = AntigravityParser.parseWorkspaceURLs(from: urisJSON).first?.path
            results[id] = ConversationSummaryEntry(
                title: title,
                cwd: parsedCWD,
                status: status,
                notFullyIdle: notFullyIdle,
                hasWaitingSteps: hasWaitingSteps,
                killed: killed
            )
        }

        guard stepStatus == SQLITE_DONE else {
            return nil
        }

        return ConversationSummaryQueryResult(entries: results, hasLifecycleColumns: hasLifecycleColumns)
    }
}

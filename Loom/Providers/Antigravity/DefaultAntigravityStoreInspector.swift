//
//  DefaultAntigravityStoreInspector.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation
import SQLite3

public enum AntigravityStoreError: LocalizedError, Sendable, Equatable {
    case databaseOpenFailed(code: Int32, message: String)
    case queryPrepareFailed(code: Int32, message: String)
    case queryStepFailed(code: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .databaseOpenFailed(let code, let message):
            return "Failed to open Antigravity database (code: \(code)): \(message)"
        case .queryPrepareFailed(let code, let message):
            return "Failed to prepare query on Antigravity database (code: \(code)): \(message)"
        case .queryStepFailed(let code, let message):
            return "Failed to execute query step on Antigravity database (code: \(code)): \(message)"
        }
    }
}

public final class DefaultAntigravityStoreInspector: AntigravityStoreInspecting, Sendable {
    private let databaseURL: URL

    public init(
        databaseURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
    ) {
        self.databaseURL = databaseURL
    }

    public func fetchActiveSessions() async throws -> [AntigravitySessionRecord] {
        return try await Task.detached { [databaseURL] in
            let standardizedURL = databaseURL.standardizedFileURL
            let path = standardizedURL.path
            guard FileManager.default.fileExists(atPath: path) else {
                return []
            }

            let walURL = URL(fileURLWithPath: path + "-wal")
            let hasWAL = FileManager.default.fileExists(atPath: walURL.path)

            if hasWAL {
                // WAL is present: read directly in read-only mode so uncheckpointed WAL writes are visible.
                // Never perform non-atomic DB+WAL temp copies.
                return try Self.executeQuery(url: standardizedURL, querySuffix: "?mode=ro")
            } else {
                // Try plain mode=ro first; fall back to immutable=1 only if no -wal file exists and
                // SQLite cannot open a checkpointed read-only DB directory for -shm creation.
                if let directRecords = Self.tryQuery(url: standardizedURL, querySuffix: "?mode=ro") {
                    return directRecords
                }
                return try Self.executeQuery(url: standardizedURL, querySuffix: "?mode=ro&immutable=1")
            }
        }.value
    }

    private static func tryQuery(url: URL, querySuffix: String?) -> [AntigravitySessionRecord]? {
        do {
            return try executeQuery(url: url, querySuffix: querySuffix)
        } catch {
            return nil
        }
    }

    private static func executeQuery(url: URL, querySuffix: String?) throws -> [AntigravitySessionRecord] {
        var uri = url.standardizedFileURL.absoluteString
        if let suffix = querySuffix {
            let sep = uri.contains("?") ? "&" : (suffix.hasPrefix("?") ? "" : "?")
            uri = "\(uri)\(sep)\(suffix)"
        }

        var db: OpaquePointer?
        let openFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        let openStatus = sqlite3_open_v2(uri, &db, openFlags, nil)
        guard openStatus == SQLITE_OK, let validDb = db else {
            let errorMsg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Failed to open SQLite database"
            if let db = db { sqlite3_close(db) }
            throw AntigravityStoreError.databaseOpenFailed(code: openStatus, message: errorMsg)
        }

        defer {
            sqlite3_close(validDb)
        }

        return try readRecords(from: validDb)
    }

    private static func readRecords(from validDb: OpaquePointer) throws -> [AntigravitySessionRecord] {
        // Set a busy timeout of 250ms to tolerate concurrent WAL writes from Antigravity
        sqlite3_busy_timeout(validDb, 250)

        var columns = Set<String>()
        var pragmaStmt: OpaquePointer?
        let pragmaStatus = sqlite3_prepare_v2(validDb, "PRAGMA table_info(conversation_summaries);", -1, &pragmaStmt, nil)
        guard pragmaStatus == SQLITE_OK, let validPragma = pragmaStmt else {
            let errorMsg = String(cString: sqlite3_errmsg(validDb))
            throw AntigravityStoreError.queryPrepareFailed(code: pragmaStatus, message: errorMsg)
        }
        while sqlite3_step(validPragma) == SQLITE_ROW {
            if let nameCol = sqlite3_column_text(validPragma, 1) {
                columns.insert(String(cString: nameCol))
            }
        }
        sqlite3_finalize(validPragma)

        guard !columns.isEmpty else {
            var probeStmt: OpaquePointer?
            let probeStatus = sqlite3_prepare_v2(validDb, "SELECT 1 FROM conversation_summaries LIMIT 1;", -1, &probeStmt, nil)
            if let probeStmt {
                sqlite3_finalize(probeStmt)
            }
            if probeStatus != SQLITE_OK {
                let errorMsg = String(cString: sqlite3_errmsg(validDb))
                throw AntigravityStoreError.queryPrepareFailed(code: probeStatus, message: errorMsg)
            }
            return []
        }

        guard columns.contains("conversation_id") else {
            return []
        }

        let titleExpr = columns.contains("title") ? "title" : "''"
        let workspaceExpr = columns.contains("workspace_uris") ? "workspace_uris" : "'[]'"
        let statusExpr = columns.contains("status") ? "status" : "''"
        let notFullyIdleExpr = columns.contains("not_fully_idle") ? "not_fully_idle" : "0"
        let killedExpr = columns.contains("killed") ? "killed" : "0"
        let lastUserInputExpr = columns.contains("last_user_input_time") ? "last_user_input_time" : "''"
        let lastModifiedExpr = columns.contains("last_modified_time") ? "last_modified_time" : "''"
        let hasWaitingExpr = columns.contains("has_waiting_steps") ? "has_waiting_steps" : "0"

        var activePredicates: [String] = []
        if columns.contains("status") {
            activePredicates.append("status IN ('CASCADE_RUN_STATUS_RUNNING', 'CASCADE_RUN_STATUS_WAITING', 'CASCADE_RUN_STATUS_USER_INPUT_REQUIRED', 'CASCADE_RUN_STATUS_ERROR', 'CASCADE_RUN_STATUS_FAILED')")
        }
        if columns.contains("not_fully_idle") {
            activePredicates.append("not_fully_idle = 1")
        }
        if columns.contains("has_waiting_steps") {
            activePredicates.append("has_waiting_steps = 1")
        }

        let whereFilter: String
        let killedFilter = columns.contains("killed") ? "killed = 0" : "1 = 1"
        if activePredicates.isEmpty {
            whereFilter = killedFilter
        } else {
            whereFilter = "\(killedFilter) AND (\(activePredicates.joined(separator: " OR ")))"
        }

        let orderByClause = columns.contains("last_modified_time") ? "ORDER BY last_modified_time DESC" : ""

        let query = """
        SELECT conversation_id, \(titleExpr), \(workspaceExpr), \(statusExpr), \(notFullyIdleExpr), \(killedExpr), \(lastUserInputExpr), \(lastModifiedExpr), \(hasWaitingExpr)
        FROM conversation_summaries
        WHERE \(whereFilter)
        \(orderByClause)
        LIMIT 256;
        """

        var stmt: OpaquePointer?
        let prepareStatus = sqlite3_prepare_v2(validDb, query, -1, &stmt, nil)
        guard prepareStatus == SQLITE_OK, let validStmt = stmt else {
            let errorMsg = String(cString: sqlite3_errmsg(validDb))
            throw AntigravityStoreError.queryPrepareFailed(code: prepareStatus, message: errorMsg)
        }

        defer {
            sqlite3_finalize(validStmt)
        }

        var records: [AntigravitySessionRecord] = []

        while true {
            let stepStatus = sqlite3_step(validStmt)
            if stepStatus == SQLITE_ROW {
                let convId = sqlite3_column_text(validStmt, 0).map { String(cString: $0) } ?? ""
                let title = sqlite3_column_text(validStmt, 1).map { String(cString: $0) } ?? ""
                let workspaceURIs = sqlite3_column_text(validStmt, 2).map { String(cString: $0) } ?? "[]"
                let status = sqlite3_column_text(validStmt, 3).map { String(cString: $0) } ?? ""
                let notFullyIdle = sqlite3_column_int(validStmt, 4) != 0
                let killed = sqlite3_column_int(validStmt, 5) != 0
                let lastUserInputTime = sqlite3_column_text(validStmt, 6).map { String(cString: $0) } ?? ""
                let lastModifiedTime = sqlite3_column_text(validStmt, 7).map { String(cString: $0) } ?? ""
                let hasWaitingSteps = sqlite3_column_int(validStmt, 8) != 0

                guard !convId.isEmpty else { continue }

                records.append(AntigravitySessionRecord(
                    conversationId: convId,
                    title: title,
                    workspaceURIsJSON: workspaceURIs,
                    status: status,
                    notFullyIdle: notFullyIdle,
                    killed: killed,
                    lastUserInputTime: lastUserInputTime,
                    lastModifiedTime: lastModifiedTime,
                    hasWaitingSteps: hasWaitingSteps
                ))
            } else if stepStatus == SQLITE_DONE {
                break
            } else {
                let errorMsg = String(cString: sqlite3_errmsg(validDb))
                throw AntigravityStoreError.queryStepFailed(code: stepStatus, message: errorMsg)
            }
        }

        return records
    }
}

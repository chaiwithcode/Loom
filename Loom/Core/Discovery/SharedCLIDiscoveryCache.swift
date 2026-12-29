//
//  SharedCLIDiscoveryCache.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

public actor SharedCLIDiscoveryCache {
    public static let shared = SharedCLIDiscoveryCache()

    public struct Snapshot: Sendable {
        public let timestamp: Date
        public let processTable: [pid_t: MonitoredProcess]
        public let t3Result: T3CodeDetector.DetectionResult
        public let codexStatuses: [AgentSessionStatus]
        public let claudeStatuses: [AgentSessionStatus]
        public let antigravityStatuses: [AgentSessionStatus]
    }

    private let scanner = ProcessTreeScanner()
    private let t3Detector = T3CodeDetector()
    private let codexDetector = CodexCLIDetector()
    private let claudeDetector = ClaudeCodeDetector()
    private let agyDetector = AntigravityCLIDetector()

    private var cachedSnapshot: Snapshot?
    private var inFlightTask: Task<Snapshot, Never>?
    private let cacheTTL: TimeInterval = 1.5

    public init() {}

    public func snapshot(forceRefresh: Bool = false) async -> Snapshot {
        if !forceRefresh,
           let cached = cachedSnapshot,
           Date().timeIntervalSince(cached.timestamp) < cacheTTL {
            return cached
        }

        if let existingTask = inFlightTask {
            return await existingTask.value
        }

        let task = Task<Snapshot, Never> { [scanner, t3Detector, codexDetector, claudeDetector, agyDetector] in
            let table = scanner.scanProcessTable()
            let t3Result = await t3Detector.detect(processTable: table)
            let rootT3PIDs = t3Result.rootT3PIDs

            let codex = codexDetector.detect(processTable: table, t3RootPIDs: rootT3PIDs)
            let claude = claudeDetector.detect(processTable: table, t3RootPIDs: rootT3PIDs)
            let agy = agyDetector.detect(processTable: table, t3RootPIDs: rootT3PIDs)

            return Snapshot(
                timestamp: Date(),
                processTable: table,
                t3Result: t3Result,
                codexStatuses: codex,
                claudeStatuses: claude,
                antigravityStatuses: agy
            )
        }

        inFlightTask = task
        let result = await task.value
        cachedSnapshot = result
        inFlightTask = nil
        return result
    }

    // MARK: - Native AgentSession Conversion

    public static func mapState(_ state: AgentRunState) -> AgentState {
        switch state {
        case .working: return .working
        case .awaitingApproval: return .waiting
        case .idle: return .idle
        case .inactive: return .finished
        }
    }

    public static func formatTokens(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM tok", Double(count) / 1_000_000)
        } else if count >= 1_000 {
            return String(format: "%.1fK tok", Double(count) / 1_000)
        }
        return "\(count) tok"
    }

    public static func toAgentSession(
        _ status: AgentSessionStatus,
        providerID: ProviderID,
        orchestratedChildren: [AgentSessionStatus] = [],
        diagnostics: ProviderDiscoveryDiagnostics? = nil,
        processTable: [pid_t: MonitoredProcess] = [:]
    ) -> AgentSession {
        let mappedState = mapState(status.state)

        let rawProjectName = status.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let isHomeDir = status.workspacePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path == homePath } ?? false
        let projectName: String = {
            if isHomeDir || rawProjectName == "Home (~)" {
                return "Home (~)"
            }
            if rawProjectName.isEmpty || rawProjectName == "/" {
                return "\(providerID.displayName) Session"
            }
            return rawProjectName
        }()

        let safeWorkspacePath: String? = {
            guard let path = status.workspacePath, !path.isEmpty, path != "/" else { return nil }
            return path
        }()
        let projectURL = safeWorkspacePath.map { URL(fileURLWithPath: $0) }

        var summaryParts: [String] = []
        if status.state == .awaitingApproval {
            summaryParts.append("Waiting for approval")
        }
        if let model = status.modelName, !model.isEmpty {
            summaryParts.append(model)
        }
        if let usage = status.tokenUsage, usage.totalTokens > 0 {
            summaryParts.append(formatTokens(usage.totalTokens))
        }
        if !orchestratedChildren.isEmpty {
            let childLabels = orchestratedChildren.map { child in
                switch child.provider {
                case .codex: return "Codex CLI"
                case .claudeCode: return "Claude Code"
                case .antigravity: return "Antigravity CLI"
                case .t3Code: return "T3Code"
                }
            }
            summaryParts.insert("Driving \(childLabels.joined(separator: ", "))", at: 0)
        }

        let summaryText = summaryParts.isEmpty ? projectName : summaryParts.joined(separator: " • ")

        let host: HostApp = {
            switch status.surface {
            case .t3Orchestrated:
                return .custom("T3 Code")
            case .gui:
                return providerID == .t3Code ? .custom("T3 Code") : .antigravity
            case .cli:
                return .terminal
            }
        }()

        var processes: [AgentProcess] = []
        if mappedState != .finished, let pid = status.pid {
            let tableProc = processTable[pid]
            let executable = (tableProc?.executablePath.isEmpty == false ? tableProc?.executablePath : nil)
                ?? (tableProc?.name.isEmpty == false ? tableProc?.name : nil)
                ?? providerID.rawValue
            processes.append(
                AgentProcess(
                    pid: pid,
                    parentPID: status.parentT3PID ?? tableProc?.ppid,
                    executable: executable,
                    commandLine: executable,
                    workingDirectory: projectURL,
                    startedAt: status.startedAt ?? tableProc?.startedAt,
                    provider: providerID,
                    hostApp: host,
                    sessionIDToken: status.id
                )
            )
        }

        if mappedState != .finished {
            for child in orchestratedChildren {
                if let cpid = child.pid {
                    let childProviderID: ProviderID = {
                        switch child.provider {
                        case .codex: return .codex
                        case .claudeCode: return .claude
                        case .antigravity: return .antigravity
                        case .t3Code: return .t3Code
                        }
                    }()
                    let tableProc = processTable[cpid]
                    let executable = (tableProc?.executablePath.isEmpty == false ? tableProc?.executablePath : nil)
                        ?? (tableProc?.name.isEmpty == false ? tableProc?.name : nil)
                        ?? childProviderID.rawValue
                    processes.append(
                        AgentProcess(
                            pid: cpid,
                            parentPID: child.parentT3PID ?? tableProc?.ppid ?? status.pid,
                            executable: executable,
                            commandLine: executable,
                            workingDirectory: child.workspacePath.map { URL(fileURLWithPath: $0) },
                            startedAt: child.startedAt ?? tableProc?.startedAt,
                            provider: childProviderID,
                            hostApp: .custom("T3 Code"),
                            sessionIDToken: child.id
                        )
                    )
                }
            }
        }

        var evidence: [String] = [
            "Surface: \(status.surface.rawValue)",
            "State: \(mappedState.displayName)"
        ]
        if let model = status.modelName, !model.isEmpty {
            evidence.append("Model: \(model)")
        }
        if let usage = status.tokenUsage, usage.totalTokens > 0 {
            evidence.append("Tokens: \(formatTokens(usage.totalTokens)) (in: \(usage.inputTokens), cached: \(usage.cachedInputTokens), out: \(usage.outputTokens))")
        }
        if !orchestratedChildren.isEmpty {
            evidence.append("Orchestrated child CLIs: \(orchestratedChildren.count)")
        }

        let finalPID: Int? = mappedState == .finished ? nil : status.pid.map { Int($0) }
        let finalProcesses: [AgentProcess] = mappedState == .finished ? [] : processes

        return AgentSession(
            id: status.id,
            provider: providerID,
            projectName: projectName,
            projectPath: projectURL,
            state: mappedState,
            startedAt: status.startedAt,
            lastActivityAt: status.lastUpdated,
            branch: status.gitBranch,
            summary: summaryText,
            pid: finalPID,
            providerSessionID: status.id,
            associatedProcesses: finalProcesses,
            hostApp: host,
            diagnostics: diagnostics,
            discoveryEvidence: evidence
        )
    }

    // MARK: - Standalone CLI Enrichment

    private static let syntheticIDPrefixes = ["codex-pid-", "claude-pid-", "agy-pid-", "pid-"]
    private static let syntheticPIDScopedPrefixes = ["claude-", "codex-", "antigravity-", "t3-child-"]

    public static func isSyntheticSessionID(_ id: String?) -> Bool {
        guard let trimmed = id?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return true
        }
        if syntheticIDPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return true
        }
        for prefix in syntheticPIDScopedPrefixes where trimmed.hasPrefix(prefix) {
            let suffix = String(trimmed.dropFirst(prefix.count))
            if suffix.isEmpty || suffix.allSatisfy(\.isNumber) || syntheticIDPrefixes.contains(where: { suffix.hasPrefix($0) }) {
                return true
            }
            if prefix == "t3-child-" && isSyntheticSessionID(suffix) {
                return true
            }
        }
        return false
    }

    private static func normalizedWorkspacePath(_ path: String?) -> String? {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return nil
        }
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        guard normalized != "/" && normalized != homePath else {
            return nil
        }
        return normalized
    }

    private static func hasStartTimeConflict(session: AgentSession, status: AgentSessionStatus) -> Bool {
        guard let statusStart = status.startedAt else { return false }
        let sessionStart: Date? = {
            if let pid = status.pid,
               let proc = session.associatedProcesses.first(where: { Int($0.pid) == Int(pid) }),
               let procStart = proc.startedAt {
                return procStart
            }
            return session.startedAt
        }()
        guard let sessionStart else { return false }
        return abs(sessionStart.timeIntervalSince(statusStart)) > 2.0
    }

    private static func allPIDs(of session: AgentSession) -> Set<Int> {
        var pids = Set(session.associatedProcesses.map { Int($0.pid) })
        if let primary = session.pid {
            pids.insert(primary)
        }
        return pids
    }

    private static func hasPIDConflict(session: AgentSession, status: AgentSessionStatus) -> Bool {
        guard let sp = status.pid.map(Int.init) else { return false }
        let sessionPIDs = allPIDs(of: session)
        guard !sessionPIDs.isEmpty else { return false }
        return !sessionPIDs.contains(sp)
    }

    private static func hasSessionIDConflict(session: AgentSession, status: AgentSessionStatus) -> Bool {
        guard !isSyntheticSessionID(status.id) else { return false }
        if let existingSID = session.providerSessionID, !isSyntheticSessionID(existingSID) {
            return existingSID != status.id
        }
        if !isSyntheticSessionID(session.id) {
            return session.id != status.id
        }
        return false
    }

    private static func isExactSessionIDMatch(session: AgentSession, status: AgentSessionStatus) -> Bool {
        guard !isSyntheticSessionID(status.id) else { return false }
        let matchesID = session.providerSessionID == status.id || session.id == status.id
        guard matchesID else { return false }
        guard !hasPIDConflict(session: session, status: status) else { return false }
        guard !hasStartTimeConflict(session: session, status: status) else { return false }
        return true
    }

    private static func isExactPIDMatch(session: AgentSession, status: AgentSessionStatus) -> Bool {
        guard let sp = status.pid.map(Int.init), allPIDs(of: session).contains(sp) else { return false }
        guard !hasStartTimeConflict(session: session, status: status) else { return false }
        guard !hasSessionIDConflict(session: session, status: status) else { return false }
        return true
    }

    /// Enriches discovered provider sessions with standalone CLI statuses using strict correlation:
    /// 1. Ignores inactive and T3-orchestrated statuses (and any PID belonging to T3, including tree descendants).
    /// 2. Matches by unique exact session ID first (guarding PID and start-time conflicts).
    /// 3. Matches by unique exact PID second (checking both session.pid and associatedProcesses PIDs).
    /// 4. Falls back to workspace path ONLY when neither has conflicting PID/session ID
    ///    and exactly one unmatched session and one unmatched status share that non-root/non-home path.
    /// 5. Optionally appends unmatched live standalone CLI sessions (e.g. Codex CLI not yet in primary discoverer).
    public static func enrichSessions(
        _ initialSessions: [AgentSession],
        with cliStatuses: [AgentSessionStatus],
        providerID: ProviderID,
        includeModelInSummary: Bool,
        appendUnmatchedLiveCLI: Bool,
        processTable: [pid_t: MonitoredProcess] = [:],
        t3RootPIDs: Set<pid_t> = []
    ) -> [AgentSession] {
        var t3ChildPIDs = Set(
            cliStatuses
                .filter { $0.surface == .t3Orchestrated && $0.state != .inactive }
                .compactMap { $0.pid.map(Int.init) }
        )

        if !t3RootPIDs.isEmpty && !processTable.isEmpty {
            for (pid, _) in processTable {
                if ProcessTreeScanner.findAncestor(of: pid, in: processTable, matching: t3RootPIDs) != nil {
                    t3ChildPIDs.insert(Int(pid))
                }
            }
        }

        var sessions = initialSessions.filter { session in
            let sessionPIDs = allPIDs(of: session)
            guard !sessionPIDs.isEmpty else { return true }
            return sessionPIDs.isDisjoint(with: t3ChildPIDs)
        }

        let standaloneStatuses = cliStatuses.filter { status in
            guard status.surface == .cli && status.state != .inactive else { return false }
            if let pid = status.pid.map(Int.init), t3ChildPIDs.contains(pid) {
                return false
            }
            return true
        }

        guard !standaloneStatuses.isEmpty else { return sessions }

        var matchedSessionIndices = Set<Int>()
        var matchedStatusIndices = Set<Int>()

        func applyEnrichment(at sessionIndex: Int, from status: AgentSessionStatus) {
            let existing = sessions[sessionIndex]
            var extraSummary: [String] = []
            if includeModelInSummary, let model = status.modelName, !model.isEmpty {
                let alreadyHasModel = existing.summary?.contains(model) ?? false
                if !alreadyHasModel {
                    extraSummary.append(model)
                }
            }
            if let usage = status.tokenUsage, usage.totalTokens > 0 {
                let formatted = formatTokens(usage.totalTokens)
                let alreadyHasTokens = existing.discoveryEvidence.contains(where: { $0.hasPrefix("Tokens:") })
                    || (existing.summary?.contains(formatted) ?? false)
                if !alreadyHasTokens {
                    extraSummary.append(formatted)
                }
            }

            let newSummary: String?
            if !extraSummary.isEmpty {
                let addition = extraSummary.joined(separator: " • ")
                newSummary = existing.summary.map { "\($0) • \(addition)" } ?? addition
            } else {
                newSummary = existing.summary
            }

            var newEvidence = existing.discoveryEvidence
            if let usage = status.tokenUsage, usage.totalTokens > 0 {
                let tokenEvidence = "Tokens: \(formatTokens(usage.totalTokens)) (in: \(usage.inputTokens), cached: \(usage.cachedInputTokens), out: \(usage.outputTokens))"
                if !newEvidence.contains(where: { $0.hasPrefix("Tokens:") }) {
                    newEvidence.append(tokenEvidence)
                }
            }

            sessions[sessionIndex] = AgentSession(
                id: existing.id,
                provider: existing.provider,
                projectName: existing.projectName,
                projectPath: existing.projectPath,
                state: existing.state,
                startedAt: existing.startedAt,
                lastActivityAt: existing.lastActivityAt,
                branch: existing.branch,
                summary: newSummary,
                pid: existing.pid,
                providerSessionID: existing.providerSessionID,
                associatedProcesses: existing.associatedProcesses,
                hostApp: existing.hostApp,
                diagnostics: existing.diagnostics,
                discoveryEvidence: newEvidence
            )
        }

        // Pass 1: Unique exact session ID match
        for (statusIdx, status) in standaloneStatuses.enumerated() where !matchedStatusIndices.contains(statusIdx) {
            let matchingSessionIndices = sessions.indices.filter { sIdx in
                !matchedSessionIndices.contains(sIdx) && isExactSessionIDMatch(session: sessions[sIdx], status: status)
            }
            guard matchingSessionIndices.count == 1, let sIdx = matchingSessionIndices.first else { continue }
            let competingStatuses = standaloneStatuses.indices.filter { stIdx in
                !matchedStatusIndices.contains(stIdx) && isExactSessionIDMatch(session: sessions[sIdx], status: standaloneStatuses[stIdx])
            }
            guard competingStatuses.count == 1 else { continue }
            matchedSessionIndices.insert(sIdx)
            matchedStatusIndices.insert(statusIdx)
            applyEnrichment(at: sIdx, from: status)
        }

        // Pass 2: Unique exact PID match
        for (statusIdx, status) in standaloneStatuses.enumerated() where !matchedStatusIndices.contains(statusIdx) {
            let matchingSessionIndices = sessions.indices.filter { sIdx in
                !matchedSessionIndices.contains(sIdx) && isExactPIDMatch(session: sessions[sIdx], status: status)
            }
            guard matchingSessionIndices.count == 1, let sIdx = matchingSessionIndices.first else { continue }
            let competingStatuses = standaloneStatuses.indices.filter { stIdx in
                !matchedStatusIndices.contains(stIdx) && isExactPIDMatch(session: sessions[sIdx], status: standaloneStatuses[stIdx])
            }
            guard competingStatuses.count == 1 else { continue }
            matchedSessionIndices.insert(sIdx)
            matchedStatusIndices.insert(statusIdx)
            applyEnrichment(at: sIdx, from: status)
        }

        // Pass 3: Unambiguous path-only fallback (no PID conflict, no session-ID conflict, 1:1 unique path)
        var unmatchedSessionIndicesByPath: [String: [Int]] = [:]
        for sIdx in sessions.indices where !matchedSessionIndices.contains(sIdx) {
            if let path = normalizedWorkspacePath(sessions[sIdx].projectPath?.path) {
                unmatchedSessionIndicesByPath[path, default: []].append(sIdx)
            }
        }
        var unmatchedStatusIndicesByPath: [String: [Int]] = [:]
        for stIdx in standaloneStatuses.indices where !matchedStatusIndices.contains(stIdx) {
            if let path = normalizedWorkspacePath(standaloneStatuses[stIdx].workspacePath) {
                unmatchedStatusIndicesByPath[path, default: []].append(stIdx)
            }
        }

        for (path, sIndices) in unmatchedSessionIndicesByPath {
            guard sIndices.count == 1,
                  let stIndices = unmatchedStatusIndicesByPath[path],
                  stIndices.count == 1,
                  let sIdx = sIndices.first,
                  let stIdx = stIndices.first else {
                continue
            }
            let session = sessions[sIdx]
            let status = standaloneStatuses[stIdx]
            guard !hasPIDConflict(session: session, status: status),
                  !hasSessionIDConflict(session: session, status: status),
                  !hasStartTimeConflict(session: session, status: status) else {
                continue
            }
            matchedSessionIndices.insert(sIdx)
            matchedStatusIndices.insert(stIdx)
            applyEnrichment(at: sIdx, from: status)
        }

        // Pass 4: Optionally append distinct unmatched live CLI sessions
        if appendUnmatchedLiveCLI {
            var existingPIDs = Set(sessions.flatMap { allPIDs(of: $0) })
            var existingIDs = Set(sessions.map(\.id))
            for (stIdx, status) in standaloneStatuses.enumerated() where !matchedStatusIndices.contains(stIdx) {
                guard let spid = status.pid.map(Int.init) else { continue }
                guard !existingPIDs.contains(spid), !existingIDs.contains(status.id) else { continue }
                existingPIDs.insert(spid)
                existingIDs.insert(status.id)
                sessions.append(toAgentSession(status, providerID: providerID, processTable: processTable))
            }
        }

        return sessions
    }
}

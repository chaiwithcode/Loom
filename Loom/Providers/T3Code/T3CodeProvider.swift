//
//  T3CodeProvider.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

public final class T3CodeProvider: AgentProvider, Sendable {
    public let id: ProviderID = .t3Code
    public let displayName: String = "T3 Code"

    private actor DiagnosticsStorage {
        var diagnostics: ProviderDiscoveryDiagnostics?
        private let reconciler = SessionLifecycleReconciler()

        func updateDiagnostics(_ diag: ProviderDiscoveryDiagnostics?) {
            diagnostics = diag
        }

        func getDiagnostics() -> ProviderDiscoveryDiagnostics? {
            diagnostics
        }

        func reconcileSessions(
            newSessions: [AgentSession],
            now: Date,
            providerError: String? = nil
        ) async -> [AgentSession] {
            await reconciler.reconcile(
                newSessions: newSessions,
                now: now,
                providerTerminationReason: "T3 Code stopped",
                providerError: providerError
            )
        }
    }

    private let storage = DiagnosticsStorage()
    private let customDetector: T3CodeDetector?

    public init(detector: T3CodeDetector? = nil) {
        self.customDetector = detector
    }

    public func availability() async -> ProviderAvailability {
        return .available
    }

    public func fetchUsage() async throws -> ProviderUsageSnapshot? {
        return nil
    }

    public func lastDiagnostics() async -> ProviderDiscoveryDiagnostics? {
        await storage.getDiagnostics()
    }

    public func discoverSessions() async throws -> [AgentSession] {
        let startTime = Date()
        let t3Result: T3CodeDetector.DetectionResult
        let allOrchestratedChildren: [AgentSessionStatus]

        if let customDetector {
            let scanner = ProcessTreeScanner()
            let table = scanner.scanProcessTable()
            t3Result = await customDetector.detect(processTable: table)
            allOrchestratedChildren = []
        } else {
            let cache = await SharedCLIDiscoveryCache.shared.snapshot()
            t3Result = cache.t3Result
            allOrchestratedChildren = (cache.codexStatuses + cache.claudeStatuses + cache.antigravityStatuses)
                .filter { $0.surface == .t3Orchestrated && $0.state != .inactive }
        }

        let duration = Date().timeIntervalSince(startTime)
        return await buildSessions(
            t3Result: t3Result,
            orchestratedChildren: allOrchestratedChildren,
            duration: duration
        )
    }

    private static func normalizedWorkspacePath(_ path: String?) -> String? {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed != "/" else {
            return nil
        }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    private static func normalizedChildSessionID(_ rawID: String) -> String {
        rawID.hasPrefix("t3-child-") ? rawID : "t3-child-\(rawID)"
    }

    func buildSessions(
        t3Result: T3CodeDetector.DetectionResult,
        orchestratedChildren: [AgentSessionStatus],
        duration: TimeInterval
    ) async -> [AgentSession] {
        let activeT3Sessions = t3Result.sessions.filter {
            $0.state == .working || $0.state == .awaitingApproval
        }
        let liveChildren = orchestratedChildren.filter {
            $0.surface == .t3Orchestrated && $0.state != .inactive
        }

        // Index normalized workspace paths to forbid fan-out on ambiguous matches
        var threadIndicesByWorkspace: [String: [Int]] = [:]
        for (index, session) in activeT3Sessions.enumerated() {
            if let ws = Self.normalizedWorkspacePath(session.workspacePath) {
                threadIndicesByWorkspace[ws, default: []].append(index)
            }
        }

        // Match each orchestrated child to at most one active thread by unique workspace
        var matchedChildrenByThread: [Int: [AgentSessionStatus]] = [:]
        var standaloneChildren: [AgentSessionStatus] = []

        for child in liveChildren {
            if let childWorkspace = Self.normalizedWorkspacePath(child.workspacePath),
               let wsMatches = threadIndicesByWorkspace[childWorkspace],
               wsMatches.count == 1 {
                matchedChildrenByThread[wsMatches[0], default: []].append(child)
                continue
            }

            // Require an actual live process PID to surface an unmatched standalone child
            if child.pid != nil {
                standaloneChildren.append(child)
            }
        }

        let liveChildProcessCount = matchedChildrenByThread.values.reduce(0) { count, children in
            count + children.filter { $0.pid != nil }.count
        } + standaloneChildren.count

        var mappedSessions: [AgentSession] = []
        let totalLogicalSessions = activeT3Sessions.count + standaloneChildren.count
        let resolvedWorkspaces = activeT3Sessions.filter { Self.normalizedWorkspacePath($0.workspacePath) != nil }.count
            + standaloneChildren.filter { Self.normalizedWorkspacePath($0.workspacePath) != nil }.count

        let diagnostics = ProviderDiscoveryDiagnostics(
            processesDetected: t3Result.rootT3PIDs.count + liveChildProcessCount,
            logicalSessions: totalLogicalSessions,
            workspacesResolved: resolvedWorkspaces,
            metadataStatus: t3Result.metadataStatus,
            metadataError: t3Result.metadataError,
            discoveryDuration: duration
        )
        await storage.updateDiagnostics(diagnostics)

        for (index, t3Session) in activeT3Sessions.enumerated() {
            let matchingChildren = matchedChildrenByThread[index] ?? []

            // Elevate T3Code session state if any orchestrated child CLI is awaiting approval or working
            let effectiveState: AgentRunState = {
                if t3Session.state == .awaitingApproval || matchingChildren.contains(where: { $0.state == .awaitingApproval }) {
                    return .awaitingApproval
                }
                if t3Session.state == .working || matchingChildren.contains(where: { $0.state == .working }) {
                    return .working
                }
                return t3Session.state
            }()

            let aggregatedTokens: TokenUsageSnapshot? = {
                let usages = matchingChildren.compactMap(\.tokenUsage)
                guard !usages.isEmpty else { return t3Session.tokenUsage }
                return TokenUsageSnapshot(
                    inputTokens: usages.reduce(0) { $0 + $1.inputTokens },
                    cachedInputTokens: usages.reduce(0) { $0 + $1.cachedInputTokens },
                    outputTokens: usages.reduce(0) { $0 + $1.outputTokens },
                    reasoningTokens: usages.reduce(0) { $0 + $1.reasoningTokens }
                )
            }()

            let effectiveStatus = AgentSessionStatus(
                id: t3Session.id,
                provider: .t3Code,
                surface: .gui,
                pid: t3Session.pid,
                parentT3PID: nil,
                projectName: t3Session.projectName,
                workspacePath: t3Session.workspacePath,
                gitBranch: t3Session.gitBranch ?? matchingChildren.compactMap(\.gitBranch).first,
                modelName: t3Session.modelName ?? matchingChildren.compactMap(\.modelName).first,
                state: effectiveState,
                tokenUsage: aggregatedTokens,
                lastUpdated: max(t3Session.lastUpdated, matchingChildren.map(\.lastUpdated).max() ?? t3Session.lastUpdated)
            )

            mappedSessions.append(
                SharedCLIDiscoveryCache.toAgentSession(
                    effectiveStatus,
                    providerID: .t3Code,
                    orchestratedChildren: matchingChildren,
                    diagnostics: diagnostics
                )
            )
        }

        // Surface real T3-orchestrated live CLI children (with actual PID) not matched to a single thread
        for child in standaloneChildren {
            let standaloneChild = AgentSessionStatus(
                id: Self.normalizedChildSessionID(child.id),
                provider: child.provider,
                surface: .t3Orchestrated,
                pid: child.pid,
                parentT3PID: child.parentT3PID,
                projectName: child.projectName,
                workspacePath: child.workspacePath,
                gitBranch: child.gitBranch,
                modelName: child.modelName,
                state: child.state,
                tokenUsage: child.tokenUsage,
                lastUpdated: child.lastUpdated
            )
            mappedSessions.append(
                SharedCLIDiscoveryCache.toAgentSession(
                    standaloneChild,
                    providerID: .t3Code,
                    orchestratedChildren: [],
                    diagnostics: diagnostics
                )
            )
        }

        let providerError: String? = t3Result.metadataStatus == .unavailable
            ? (t3Result.metadataError ?? "T3 Code thread metadata unavailable")
            : nil

        return await storage.reconcileSessions(
            newSessions: mappedSessions,
            now: Date(),
            providerError: providerError
        )
    }
}

//
//  SessionLifecycleReconciler.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

/// Reusable session lifecycle reconciler that tracks sessions across discovery cycles,
/// handles state transitions (departed -> finished), enforces retention windows for
/// completed sessions, detects stale working sessions, and preserves stable logical session IDs.
public actor SessionLifecycleReconciler: Sendable {
    private var trackedSessions: [String: AgentSession] = [:]
    public let retentionWindow: TimeInterval
    public let staleThreshold: TimeInterval

    public init(
        retentionWindow: TimeInterval = 900, // 15 minutes
        staleThreshold: TimeInterval = 1800  // 30 minutes
    ) {
        self.retentionWindow = retentionWindow
        self.staleThreshold = staleThreshold
    }

    /// Reconciles newly discovered sessions against previously tracked sessions.
    ///
    /// - Parameters:
    ///   - newSessions: The newly discovered sessions from the current cycle.
    ///   - now: The current timestamp.
    ///   - providerTerminationReason: Optional context if the provider daemon/host terminated.
    ///   - isCancelled: If true, discovery was cancelled; prior sessions are preserved without assuming termination.
    ///   - providerError: If non-nil, discovery encountered an error; prior sessions are not assumed to have finished.
    /// - Returns: Reconciled, sorted list of sessions including retained finished sessions.
    public func reconcile(
        newSessions: [AgentSession],
        now: Date = Date(),
        providerTerminationReason: String? = nil,
        isCancelled: Bool = false,
        providerError: String? = nil
    ) -> [AgentSession] {
        // If discovery was cancelled, preserve current tracked sessions without altering states
        if isCancelled {
            return sortedSessions(Array(trackedSessions.values))
        }

        var updated: [String: AgentSession] = [:]

        // 1. Process newly discovered sessions (keyed by providerQualifiedId)
        for session in newSessions {
            var reconciledSession = session

            // Maintain stable logical session identity across process restarts:
            // Only correlate non-synthetic providerSessionIDs, and guard against PID reuse / startedAt conflict.
            if let provSessionID = session.providerSessionID,
               !SharedCLIDiscoveryCache.isSyntheticSessionID(provSessionID) {
                if let match = trackedSessions.values.first(where: { prev in
                    guard prev.provider == session.provider,
                          prev.providerSessionID == provSessionID,
                          prev.id != session.id,
                          updated[prev.providerQualifiedId] == nil else {
                        return false
                    }
                    // Reject PID reuse with conflicting start time
                    if let prevPID = prev.pid, let newPID = session.pid, prevPID == newPID,
                       let prevStart = prev.startedAt, let newStart = session.startedAt,
                       abs(newStart.timeIntervalSince(prevStart)) > 5.0 {
                        return false
                    }
                    // Reject an older process claiming to be a restart of a newer session
                    if let prevStart = prev.startedAt, let newStart = session.startedAt,
                       newStart < prevStart.addingTimeInterval(-5.0) {
                        return false
                    }
                    return true
                }) {
                    reconciledSession = AgentSession(
                        id: match.id,
                        provider: session.provider,
                        projectName: session.projectName,
                        projectPath: session.projectPath,
                        state: session.state,
                        startedAt: match.startedAt ?? session.startedAt,
                        lastActivityAt: session.lastActivityAt,
                        branch: session.branch,
                        summary: session.summary,
                        pid: session.pid,
                        providerSessionID: session.providerSessionID,
                        associatedProcesses: session.associatedProcesses,
                        hostApp: session.hostApp,
                        diagnostics: session.diagnostics,
                        discoveryEvidence: session.discoveryEvidence + ["Correlated to prior session \(match.id) across restart"]
                    )
                }
            }

            let qualifiedKey = reconciledSession.providerQualifiedId
            let priorSession = trackedSessions[qualifiedKey]

            // Check for stuck .starting state (no activity past staleThreshold)
            if reconciledSession.state == .starting,
               let startTimestamp = reconciledSession.startedAt ?? reconciledSession.lastActivityAt,
               now.timeIntervalSince(startTimestamp) > staleThreshold {
                let diffMinutes = max(1, Int(now.timeIntervalSince(startTimestamp) / 60))
                let staleStarting = AgentSession(
                    id: reconciledSession.id,
                    provider: reconciledSession.provider,
                    projectName: reconciledSession.projectName,
                    projectPath: reconciledSession.projectPath,
                    state: .unknown,
                    startedAt: reconciledSession.startedAt,
                    lastActivityAt: reconciledSession.lastActivityAt,
                    branch: reconciledSession.branch,
                    summary: reconciledSession.summary ?? "Startup stalled",
                    pid: reconciledSession.pid,
                    providerSessionID: reconciledSession.providerSessionID,
                    associatedProcesses: reconciledSession.associatedProcesses,
                    hostApp: reconciledSession.hostApp,
                    diagnostics: reconciledSession.diagnostics,
                    discoveryEvidence: reconciledSession.discoveryEvidence + ["Inactivity timeout: stuck in Starting for \(diffMinutes)m; transitioned to Unknown"]
                )
                updated[qualifiedKey] = staleStarting
                continue
            }

            // Check for stale working state
            if reconciledSession.state == .working {
                let activityTimestamp = reconciledSession.lastActivityAt ?? reconciledSession.startedAt
                if let activityTimestamp, now.timeIntervalSince(activityTimestamp) > staleThreshold {
                    // Prevent stale-downgrade oscillation when prior cycle already downgraded the same timestamp
                    if let prior = priorSession,
                       (prior.state == .idle || prior.state == .waiting),
                       prior.lastActivityAt == reconciledSession.lastActivityAt,
                       prior.discoveryEvidence.contains(where: { $0.contains("Inactivity timeout:") || $0.contains("Awaiting activity:") }) {
                        updated[qualifiedKey] = prior
                        continue
                    }

                    var updatedEvidence = reconciledSession.discoveryEvidence
                    let diffMinutes = max(1, Int(now.timeIntervalSince(activityTimestamp) / 60))
                    let workerNote = reconciledSession.associatedProcesses.count > 1 ? " despite \(reconciledSession.associatedProcesses.count) surviving worker processes" : ""

                    let hasPositiveWaitingEvidence = hasPositiveEvidenceOfWaiting(session: reconciledSession)

                    if hasPositiveWaitingEvidence {
                        updatedEvidence.append("Awaiting activity: no recorded activity for \(diffMinutes)m\(workerNote); confirmed Waiting state")
                        let waitingReconciled = AgentSession(
                            id: reconciledSession.id,
                            provider: reconciledSession.provider,
                            projectName: reconciledSession.projectName,
                            projectPath: reconciledSession.projectPath,
                            state: .waiting,
                            startedAt: reconciledSession.startedAt,
                            lastActivityAt: reconciledSession.lastActivityAt,
                            branch: reconciledSession.branch,
                            summary: reconciledSession.summary ?? "Awaiting user input",
                            pid: reconciledSession.pid,
                            providerSessionID: reconciledSession.providerSessionID,
                            associatedProcesses: reconciledSession.associatedProcesses,
                            hostApp: reconciledSession.hostApp,
                            diagnostics: reconciledSession.diagnostics,
                            discoveryEvidence: updatedEvidence
                        )
                        updated[qualifiedKey] = waitingReconciled
                        continue
                    } else {
                        updatedEvidence.append("Inactivity timeout: no recorded activity for \(diffMinutes)m\(workerNote); transitioned to Idle")
                        let idleReconciled = AgentSession(
                            id: reconciledSession.id,
                            provider: reconciledSession.provider,
                            projectName: reconciledSession.projectName,
                            projectPath: reconciledSession.projectPath,
                            state: .idle,
                            startedAt: reconciledSession.startedAt,
                            lastActivityAt: reconciledSession.lastActivityAt,
                            branch: reconciledSession.branch,
                            summary: reconciledSession.summary ?? "Idle (no activity)",
                            pid: reconciledSession.pid,
                            providerSessionID: reconciledSession.providerSessionID,
                            associatedProcesses: reconciledSession.associatedProcesses,
                            hostApp: reconciledSession.hostApp,
                            diagnostics: reconciledSession.diagnostics,
                            discoveryEvidence: updatedEvidence
                        )
                        updated[qualifiedKey] = idleReconciled
                        continue
                    }
                }
            }

            updated[qualifiedKey] = reconciledSession
        }

        // 2. Check previously tracked sessions that are missing in newSessions
        for (qualifiedKey, prev) in trackedSessions {
            if updated[qualifiedKey] == nil {
                // If there's an active provider error, do NOT manufacture a .finished state
                if let error = providerError {
                    if prev.state != .finished && prev.state != .failed {
                        let preservedSession = AgentSession(
                            id: prev.id,
                            provider: prev.provider,
                            projectName: prev.projectName,
                            projectPath: prev.projectPath,
                            state: prev.state,
                            startedAt: prev.startedAt,
                            lastActivityAt: prev.lastActivityAt,
                            branch: prev.branch,
                            summary: prev.summary,
                            pid: prev.pid,
                            providerSessionID: prev.providerSessionID,
                            associatedProcesses: prev.associatedProcesses,
                            hostApp: prev.hostApp,
                            diagnostics: prev.diagnostics,
                            discoveryEvidence: prev.discoveryEvidence + ["Provider error during discovery (\(error)): state preserved"]
                        )
                        updated[qualifiedKey] = preservedSession
                        continue
                    }
                }

                if prev.state != .finished && prev.state != .failed {
                    let reason = providerTerminationReason ?? "process exited"
                    let finishedSession = AgentSession(
                        id: prev.id,
                        provider: prev.provider,
                        projectName: prev.projectName,
                        projectPath: prev.projectPath,
                        state: .finished,
                        startedAt: prev.startedAt,
                        lastActivityAt: now,
                        branch: prev.branch,
                        summary: "Session finished (\(reason))",
                        pid: nil,
                        providerSessionID: prev.providerSessionID,
                        associatedProcesses: [],
                        hostApp: prev.hostApp,
                        diagnostics: prev.diagnostics,
                        discoveryEvidence: prev.discoveryEvidence + ["Session departed (\(reason)): transitioned to Finished"]
                    )
                    updated[qualifiedKey] = finishedSession
                } else if prev.state == .failed {
                    // Retain failed sessions up to retentionWindow, stamping termination timestamp once so nil timestamps never linger forever
                    let terminationTime = prev.lastActivityAt ?? now
                    if now.timeIntervalSince(terminationTime) < retentionWindow {
                        if prev.lastActivityAt == nil {
                            let retainedFailed = AgentSession(
                                id: prev.id,
                                provider: prev.provider,
                                projectName: prev.projectName,
                                projectPath: prev.projectPath,
                                state: .failed,
                                startedAt: prev.startedAt,
                                lastActivityAt: terminationTime,
                                branch: prev.branch,
                                summary: prev.summary ?? "Session failed",
                                pid: nil,
                                providerSessionID: prev.providerSessionID,
                                associatedProcesses: [],
                                hostApp: prev.hostApp,
                                diagnostics: prev.diagnostics,
                                discoveryEvidence: prev.discoveryEvidence + ["Process exited: retained failure state"]
                            )
                            updated[qualifiedKey] = retainedFailed
                        } else {
                            updated[qualifiedKey] = prev
                        }
                    }
                } else if prev.state == .finished {
                    // Stamp lastActivityAt once if nil so finished sessions never stay retained forever
                    let terminationTime = prev.lastActivityAt ?? prev.startedAt ?? now
                    if now.timeIntervalSince(terminationTime) < retentionWindow {
                        if prev.lastActivityAt == nil {
                            updated[qualifiedKey] = AgentSession(
                                id: prev.id,
                                provider: prev.provider,
                                projectName: prev.projectName,
                                projectPath: prev.projectPath,
                                state: .finished,
                                startedAt: prev.startedAt,
                                lastActivityAt: terminationTime,
                                branch: prev.branch,
                                summary: prev.summary,
                                pid: nil,
                                providerSessionID: prev.providerSessionID,
                                associatedProcesses: [],
                                hostApp: prev.hostApp,
                                diagnostics: prev.diagnostics,
                                discoveryEvidence: prev.discoveryEvidence
                            )
                        } else {
                            updated[qualifiedKey] = prev
                        }
                    }
                }
            }
        }

        trackedSessions = updated
        return sortedSessions(Array(updated.values))
    }

    public func currentSessions() -> [AgentSession] {
        sortedSessions(Array(trackedSessions.values))
    }

    public func reset() {
        trackedSessions.removeAll()
    }

    // MARK: - Private Helpers

    private func hasPositiveEvidenceOfWaiting(session: AgentSession) -> Bool {
        let evidenceText = session.discoveryEvidence.joined(separator: " ").lowercased()
        let summaryText = (session.summary ?? "").lowercased()

        let waitingKeywords = [
            "awaiting user",
            "needs input",
            "waiting for user",
            "waiting for approval",
            "turn complete",
            "prompt input",
            "waiting for input"
        ]

        for keyword in waitingKeywords {
            if evidenceText.contains(keyword) || summaryText.contains(keyword) {
                return true
            }
        }

        return false
    }

    private func sortedSessions(_ sessions: [AgentSession]) -> [AgentSession] {
        sessions.sorted { s1, s2 in
            let d1 = s1.startedAt
            let d2 = s2.startedAt
            if let d1 = d1, let d2 = d2, d1 != d2 {
                return d1 < d2
            }
            return s1.id < s2.id
        }
    }
}

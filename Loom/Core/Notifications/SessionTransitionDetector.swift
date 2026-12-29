//
//  SessionTransitionDetector.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

/// Detects confirmed session state transitions across monitoring discovery cycles,
/// enforcing seeding at startup, suppressing inactivity timeouts, and preventing false-finished
/// events on provider failures or cancellations.
public final class SessionTransitionDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var knownSessions: [String: AgentSession] = [:]
    private var hasSeeded = false
    private var seededProviders: Set<ProviderID> = []

    private var lastObservations: [String: Date] = [:]
    private var workingDurations: [String: TimeInterval] = [:]
    private let terminalRetentionWindow: TimeInterval = 900

    public init() {}

    /// Conservative observed working time; never inferred from process/session age.
    public func observedWorkingDuration(for sessionID: String) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        if let direct = workingDurations[sessionID] {
            return direct
        }
        return workingDurations.first(where: { $0.key.hasSuffix(":\(sessionID)") })?.value ?? 0
    }

    /// Removes all tracked state for a provider (e.g. when disabled in Settings)
    /// so disabling or re-enabling never emits false `.finished` transitions.
    public func removeProvider(_ provider: ProviderID) {
        lock.lock()
        defer { lock.unlock() }

        let keysToRemove = knownSessions.compactMap { key, session in
            session.provider == provider ? key : nil
        }
        for key in keysToRemove {
            knownSessions.removeValue(forKey: key)
            lastObservations.removeValue(forKey: key)
            workingDurations.removeValue(forKey: key)
        }
        let prefix = "\(provider.rawValue):"
        for key in lastObservations.keys where key.hasPrefix(prefix) {
            lastObservations.removeValue(forKey: key)
        }
        for key in workingDurations.keys where key.hasPrefix(prefix) {
            workingDurations.removeValue(forKey: key)
        }
        seededProviders.remove(provider)
    }

    /// Explicitly pre-seeds known sessions (e.g. from prior cache or startup scan) without firing alerts.
    public func seed(sessions: [AgentSession], for provider: ProviderID? = nil) {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        for session in sessions {
            let key = session.providerQualifiedId
            knownSessions[key] = session
            lastObservations[key] = now
            seededProviders.insert(session.provider)
        }
        if let provider {
            seededProviders.insert(provider)
        }
        hasSeeded = true
    }

    /// Evaluates discovered sessions against previously observed states.
    ///
    /// - Parameters:
    ///   - currentSessions: Sessions observed in the current scan cycle.
    ///   - failedProviders: Set of providers whose discovery encountered fatal errors.
    ///   - cancelledProviders: Set of providers whose discovery was cancelled.
    /// - Returns: A list of confirmed session state transition events.
    public func detectTransitions(
        currentSessions: [AgentSession],
        failedProviders: Set<ProviderID> = [],
        cancelledProviders: Set<ProviderID> = [],
        observedAt: Date = Date()
    ) -> [MonitoringEvent] {
        lock.lock()
        defer { lock.unlock() }

        // Deduplicate incoming sessions by providerQualifiedId so identical IDs across providers stay distinct
        var dedupedCurrent: [String: AgentSession] = [:]
        for session in currentSessions {
            let key = session.providerQualifiedId
            if dedupedCurrent[key] == nil {
                dedupedCurrent[key] = session
            }
        }

        let compromisedProviders = failedProviders.union(cancelledProviders)

        // Count only intervals bounded by two Working observations. Gaps caused by
        // failed/cancelled scans or long suspensions are not counted, nor is the final
        // unobserved interval. Ten minutes permits the longest supported refresh cadence.
        for (key, session) in dedupedCurrent {
            if !compromisedProviders.contains(session.provider),
               session.state == .working, knownSessions[key]?.state == .working,
               let prior = lastObservations[key], observedAt > prior,
               observedAt.timeIntervalSince(prior) <= 600 {
                workingDurations[key, default: 0] += observedAt.timeIntervalSince(prior)
            }
            lastObservations[key] = compromisedProviders.contains(session.provider)
                ? nil : observedAt
        }
        for key in Array(lastObservations.keys) where dedupedCurrent[key] == nil {
            lastObservations.removeValue(forKey: key)
        }

        // On very first global scan, seed initial sessions from non-compromised providers without firing any notifications
        if !hasSeeded {
            for (key, session) in dedupedCurrent where !compromisedProviders.contains(session.provider) {
                knownSessions[key] = session
                seededProviders.insert(session.provider)
            }
            hasSeeded = true
            return []
        }

        var events: [MonitoringEvent] = []

        // 1. Evaluate observed sessions against previously known states
        for (key, session) in dedupedCurrent {
            // Do not treat observations from failed/cancelled providers as lifecycle transitions
            if compromisedProviders.contains(session.provider) {
                continue
            }

            // If this provider was never seeded before, seed it now without firing
            if !seededProviders.contains(session.provider) {
                knownSessions[key] = session
                continue
            }

            guard let previous = knownSessions[key] else {
                // Newly appeared session. Record initial state; transition is not yet confirmed.
                knownSessions[key] = session
                continue
            }

            let fromState = previous.state
            let toState = session.state

            if fromState != toState {
                switch toState {
                case .waiting:
                    // Exclude generic inactivity timeouts; only fire on confirmed waiting state
                    if !isStaleInactivityTimeout(session: session) {
                        events.append(.sessionStateTransition(
                            session: session,
                            fromState: fromState,
                            toState: .waiting
                        ))
                    }
                case .finished:
                    // Exclude finished transitions caused by provider discovery failure or cancellation
                    if !isProviderFailureEvidence(session: session) && fromState != .unknown {
                        events.append(.sessionStateTransition(
                            session: session,
                            fromState: fromState,
                            toState: .finished
                        ))
                    }
                case .failed:
                    events.append(.sessionStateTransition(
                        session: session,
                        fromState: fromState,
                        toState: .failed
                    ))
                default:
                    // Other states (.working, .starting, .idle, .unknown) do not generate transition alerts
                    break
                }
            }

            knownSessions[key] = session
        }

        // Mark all non-compromised providers present in the scan as seeded
        for session in dedupedCurrent.values where !compromisedProviders.contains(session.provider) {
            seededProviders.insert(session.provider)
        }

        // 2. Check for departed sessions (previously tracked active sessions that are now missing)
        for (key, previous) in Array(knownSessions) {
            if dedupedCurrent[key] == nil {
                let provider = previous.provider

                // If the provider failed or cancelled discovery, do NOT assume departed sessions finished!
                if compromisedProviders.contains(provider) {
                    continue
                }

                if previous.state == .working || previous.state == .waiting || previous.state == .starting {
                    let finishedSession = AgentSession(
                        id: previous.id,
                        provider: previous.provider,
                        projectName: previous.projectName,
                        projectPath: previous.projectPath,
                        state: .finished,
                        startedAt: previous.startedAt,
                        lastActivityAt: observedAt,
                        branch: previous.branch,
                        summary: "Session departed: finished",
                        pid: nil,
                        providerSessionID: previous.providerSessionID,
                        associatedProcesses: [],
                        hostApp: previous.hostApp,
                        diagnostics: previous.diagnostics,
                        discoveryEvidence: previous.discoveryEvidence + ["Session departed: transitioned to Finished"]
                    )

                    events.append(.sessionStateTransition(
                        session: finishedSession,
                        fromState: previous.state,
                        toState: .finished
                    ))
                    knownSessions[key] = finishedSession
                } else if previous.state == .finished || previous.state == .failed {
                    let terminatedAt = previous.lastActivityAt ?? previous.startedAt ?? observedAt
                    if observedAt.timeIntervalSince(terminatedAt) >= terminalRetentionWindow {
                        knownSessions.removeValue(forKey: key)
                        workingDurations.removeValue(forKey: key)
                    }
                } else {
                    knownSessions.removeValue(forKey: key)
                    workingDurations.removeValue(forKey: key)
                }
            }
        }

        // Prune orphaned working duration entries
        for key in Array(workingDurations.keys) where knownSessions[key] == nil && dedupedCurrent[key] == nil {
            workingDurations.removeValue(forKey: key)
        }

        return events
    }

    /// Resets all tracked sessions and returns to unseeded state.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        knownSessions.removeAll()
        lastObservations.removeAll()
        workingDurations.removeAll()
        seededProviders.removeAll()
        hasSeeded = false
    }

    // MARK: - Private Evidence Checks

    private func isStaleInactivityTimeout(session: AgentSession) -> Bool {
        if session.discoveryEvidence.contains(where: {
            $0.localizedCaseInsensitiveContains("Stale activity") ||
            $0.localizedCaseInsensitiveContains("inactivity timeout")
        }) {
            return true
        }
        if let summary = session.summary,
           summary.localizedCaseInsensitiveContains("Awaiting activity") {
            return true
        }
        return false
    }

    private func isProviderFailureEvidence(session: AgentSession) -> Bool {
        if let summary = session.summary,
           summary.localizedCaseInsensitiveContains("Provider error") ||
           summary.localizedCaseInsensitiveContains("Provider unavailable") {
            return true
        }
        if session.discoveryEvidence.contains(where: {
            $0.localizedCaseInsensitiveContains("Provider error") ||
            $0.localizedCaseInsensitiveContains("Provider unavailable")
        }) {
            return true
        }
        return false
    }
}

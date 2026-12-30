//
//  MenuBarAttentionModel.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

/// Provider-independent severity level for menu bar attention indicators.
public enum AttentionSeverity: Int, Comparable, Equatable, Sendable {
    case none = 0
    case waiting = 1
    case failed = 2

    public static func < (lhs: AttentionSeverity, rhs: AttentionSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Snapshot of confirmed logical sessions currently requiring user attention.
public struct MenuBarAttentionState: Equatable, Sendable {
    public let waitingCount: Int
    public let failedCount: Int
    public let waitingSessionKeys: Set<String>
    public let failedSessionKeys: Set<String>
    public let isNewTransition: Bool

    public var totalCount: Int { waitingCount + failedCount }

    public var severity: AttentionSeverity {
        if failedCount > 0 { return .failed }
        if waitingCount > 0 { return .waiting }
        return .none
    }

    public var hasAttention: Bool { totalCount > 0 }

    public var allAttentionKeys: Set<String> {
        waitingSessionKeys.union(failedSessionKeys)
    }

    public init(
        waitingCount: Int = 0,
        failedCount: Int = 0,
        waitingSessionKeys: Set<String> = [],
        failedSessionKeys: Set<String> = [],
        isNewTransition: Bool = false
    ) {
        self.waitingCount = waitingCount
        self.failedCount = failedCount
        self.waitingSessionKeys = waitingSessionKeys
        self.failedSessionKeys = failedSessionKeys
        self.isNewTransition = isNewTransition
    }

    /// Evaluates distinct confirmed attention sessions from enabled snapshots.
    /// Excludes disabled providers, subprocess duplicates, stale inactivity timeouts,
    /// ordinary idle sessions, finished runs, and unknown/ambiguous activity.
    public static func evaluate(
        snapshots: [ProviderSnapshot],
        staleRetentionInterval: TimeInterval = 900,
        now: Date = Date()
    ) -> MenuBarAttentionState {
        var waitingKeys = Set<String>()
        var failedKeys = Set<String>()

        for snapshot in snapshots where snapshot.isEnabled {
            for session in snapshot.sessions {
                let key = session.providerQualifiedId

                switch session.state {
                case .waiting:
                    // Never alert on generic inactivity timeouts without positive waiting evidence.
                    if isStaleInactivityTimeout(session) { continue }
                    waitingKeys.insert(key)
                case .failed:
                    // Do not hold failed badge indefinitely on historical failures.
                    if let lastActivity = session.lastActivityAt,
                       now.timeIntervalSince(lastActivity) > staleRetentionInterval {
                        continue
                    }
                    failedKeys.insert(key)
                default:
                    continue
                }
            }
        }

        // If a session somehow appears in both, treat as failed (higher severity) only.
        waitingKeys.subtract(failedKeys)

        return MenuBarAttentionState(
            waitingCount: waitingKeys.count,
            failedCount: failedKeys.count,
            waitingSessionKeys: waitingKeys,
            failedSessionKeys: failedKeys,
            isNewTransition: false
        )
    }

    public var accessibilitySummary: String {
        var parts: [String] = []
        if failedCount > 0 {
            parts.append("\(failedCount) failed \(failedCount == 1 ? "session" : "sessions")")
        }
        if waitingCount > 0 {
            parts.append("\(waitingCount) waiting for input")
        }
        return parts.joined(separator: ", ")
    }

    private static func isStaleInactivityTimeout(_ session: AgentSession) -> Bool {
        if session.discoveryEvidence.contains(where: {
            $0.localizedCaseInsensitiveContains("stale activity") ||
            $0.localizedCaseInsensitiveContains("inactivity timeout")
        }) {
            return true
        }
        if let summary = session.summary,
           summary.localizedCaseInsensitiveContains("awaiting activity") {
            return true
        }
        return false
    }
}

/// Tracks attention session identities across polling cycles so subtle pulses fire
/// strictly once per newly confirmed attention event (never on startup or repeated polls).
public final class MenuBarAttentionTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var hasSeeded = false
    private var previousKeys: Set<String> = []
    private var previousSeverity: AttentionSeverity = .none

    public init() {}

    public func update(with state: MenuBarAttentionState) -> MenuBarAttentionState {
        lock.lock()
        defer { lock.unlock() }

        let currentKeys = state.allAttentionKeys
        let isNew: Bool
        if !hasSeeded {
            // Suppress startup pulse/alert on initial launch observation.
            hasSeeded = true
            isNew = false
        } else {
            let addedKeys = currentKeys.subtracting(previousKeys)
            let escalated = state.severity > previousSeverity && state.severity != .none
            isNew = !addedKeys.isEmpty || escalated
        }

        previousKeys = currentKeys
        previousSeverity = state.severity

        return MenuBarAttentionState(
            waitingCount: state.waitingCount,
            failedCount: state.failedCount,
            waitingSessionKeys: state.waitingSessionKeys,
            failedSessionKeys: state.failedSessionKeys,
            isNewTransition: isNew
        )
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        hasSeeded = false
        previousKeys.removeAll()
        previousSeverity = .none
    }
}

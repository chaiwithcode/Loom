//
//  MenuBarAttentionTests.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import XCTest
@testable import LoomCore

final class MenuBarAttentionTests: XCTestCase {
    private func makeSession(
        id: String,
        provider: ProviderID = .codex,
        state: AgentState,
        lastActivityAt: Date? = Date(),
        evidence: [String] = []
    ) -> AgentSession {
        AgentSession(
            id: id,
            provider: provider,
            projectName: "Repo-\(id)",
            state: state,
            lastActivityAt: lastActivityAt,
            discoveryEvidence: evidence
        )
    }

    func testZeroOneMultipleWaitingAndFailedAndMixedStates() {
        let now = Date()
        let zero = MenuBarAttentionState.evaluate(snapshots: [
            ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [
                makeSession(id: "w1", state: .working, lastActivityAt: now),
                makeSession(id: "i1", state: .idle, lastActivityAt: now),
                makeSession(id: "u1", state: .unknown, lastActivityAt: now)
            ])
        ], now: now)
        XCTAssertEqual(zero.severity, .none)
        XCTAssertEqual(zero.totalCount, 0)
        XCTAssertFalse(zero.hasAttention)

        let oneWaiting = MenuBarAttentionState.evaluate(snapshots: [
            ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [
                makeSession(id: "wait-1", state: .waiting, lastActivityAt: now)
            ])
        ], now: now)
        XCTAssertEqual(oneWaiting.severity, .waiting)
        XCTAssertEqual(oneWaiting.waitingCount, 1)
        XCTAssertEqual(oneWaiting.failedCount, 0)
        XCTAssertEqual(oneWaiting.accessibilitySummary, "1 waiting for input")

        let multiWaiting = MenuBarAttentionState.evaluate(snapshots: [
            ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [
                makeSession(id: "wait-1", state: .waiting, lastActivityAt: now),
                makeSession(id: "wait-2", state: .waiting, lastActivityAt: now),
                // Duplicate logical session ID must not double-count
                makeSession(id: "wait-1", state: .waiting, lastActivityAt: now)
            ])
        ], now: now)
        XCTAssertEqual(multiWaiting.waitingCount, 2)
        XCTAssertEqual(multiWaiting.severity, .waiting)

        let mixed = MenuBarAttentionState.evaluate(snapshots: [
            ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [
                makeSession(id: "wait-1", state: .waiting, lastActivityAt: now)
            ]),
            ProviderSnapshot(providerID: .antigravity, displayName: "Antigravity", availability: .available, sessions: [
                makeSession(id: "fail-1", provider: .antigravity, state: .failed, lastActivityAt: now)
            ])
        ], now: now)
        XCTAssertEqual(mixed.severity, .failed)
        XCTAssertEqual(mixed.waitingCount, 1)
        XCTAssertEqual(mixed.failedCount, 1)
        XCTAssertEqual(mixed.totalCount, 2)
        XCTAssertEqual(mixed.accessibilitySummary, "1 failed session, 1 waiting for input")
    }

    func testFiltersStaleDisabledAndInactivityTimeoutSessions() {
        let now = Date()
        let oldDate = now.addingTimeInterval(-3600)
        let state = MenuBarAttentionState.evaluate(snapshots: [
            ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [
                makeSession(id: "stale-fail", state: .failed, lastActivityAt: oldDate),
                makeSession(id: "timeout-wait", state: .waiting, lastActivityAt: now, evidence: ["Inactivity timeout: no activity"]),
                makeSession(id: "real-wait", state: .waiting, lastActivityAt: now)
            ], isEnabled: true),
            ProviderSnapshot(providerID: .claude, displayName: "Claude", availability: .unavailable(reason: "disabled"), sessions: [
                makeSession(id: "disabled-fail", provider: .claude, state: .failed, lastActivityAt: now)
            ], isEnabled: false)
        ], staleRetentionInterval: 900, now: now)

        XCTAssertEqual(state.waitingCount, 1)
        XCTAssertEqual(state.failedCount, 0)
        XCTAssertEqual(state.severity, .waiting)
    }

    func testTrackerSuppressesStartupPulseRepeatedPollingAndDetectsResolution() {
        let tracker = MenuBarAttentionTracker()
        let s1 = MenuBarAttentionState(waitingCount: 1, waitingSessionKeys: ["codex:a"])
        let s2 = MenuBarAttentionState(waitingCount: 2, waitingSessionKeys: ["codex:a", "codex:b"])
        let sFail = MenuBarAttentionState(waitingCount: 1, failedCount: 1, waitingSessionKeys: ["codex:a"], failedSessionKeys: ["codex:c"])
        let resolved = MenuBarAttentionState()

        // First scan seeds without pulsing
        XCTAssertFalse(tracker.update(with: s1).isNewTransition)
        // Repeated poll with same waiting session does not re-pulse
        XCTAssertFalse(tracker.update(with: s1).isNewTransition)
        // New session triggers pulse once
        XCTAssertTrue(tracker.update(with: s2).isNewTransition)
        XCTAssertFalse(tracker.update(with: s2).isNewTransition)
        // Escalation to failed triggers pulse once
        XCTAssertTrue(tracker.update(with: sFail).isNewTransition)
        XCTAssertFalse(tracker.update(with: sFail).isNewTransition)
        // Resolution clears state without pulsing
        XCTAssertFalse(tracker.update(with: resolved).isNewTransition)
        // Returning attention after resolution pulses again
        XCTAssertTrue(tracker.update(with: s1).isNewTransition)
    }

    @MainActor
    func testSettingsDefaultsAndReset() {
        let suiteName = "com.loom.tests.attention.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LoomSettings(defaults: defaults)
        XCTAssertFalse(settings.allowAntigravityCLIQuota)
        XCTAssertTrue(settings.highlightMenuBarIconOnAttention)
        XCTAssertTrue(settings.showMenuBarAttentionCount)
        XCTAssertTrue(settings.animateMenuBarAttention)

        settings.allowAntigravityCLIQuota = true
        settings.highlightMenuBarIconOnAttention = false
        settings.showMenuBarAttentionCount = false
        settings.animateMenuBarAttention = false

        settings.resetToDefaults()
        XCTAssertFalse(settings.allowAntigravityCLIQuota)
        XCTAssertTrue(settings.highlightMenuBarIconOnAttention)
        XCTAssertTrue(settings.showMenuBarAttentionCount)
        XCTAssertTrue(settings.animateMenuBarAttention)
    }

    func testLargeAttentionCountsAndMultiProviderRecovery() {
        let now = Date()
        let codexSessions = (1...60).map { makeSession(id: "w-\($0)", provider: .codex, state: .waiting, lastActivityAt: now) }
        let claudeSessions = (1...45).map { makeSession(id: "w-\($0)", provider: .claude, state: .waiting, lastActivityAt: now) }
        let state = MenuBarAttentionState.evaluate(snapshots: [
            ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: codexSessions),
            ProviderSnapshot(providerID: .claude, displayName: "Claude", availability: .available, sessions: claudeSessions)
        ], now: now)

        XCTAssertEqual(state.waitingCount, 105)
        XCTAssertEqual(state.failedCount, 0)
        XCTAssertEqual(state.severity, .waiting)
        XCTAssertEqual(state.accessibilitySummary, "105 waiting for input")

        // Same session key in both waiting and failed promotes strictly to failed (no double-count)
        let overlap = MenuBarAttentionState.evaluate(snapshots: [
            ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [
                makeSession(id: "same-id", state: .waiting, lastActivityAt: now),
                makeSession(id: "same-id", state: .failed, lastActivityAt: now)
            ])
        ], now: now)
        XCTAssertEqual(overlap.waitingCount, 0)
        XCTAssertEqual(overlap.failedCount, 1)
        XCTAssertEqual(overlap.totalCount, 1)
        XCTAssertEqual(overlap.severity, .failed)

        // Full recovery returns to .none
        let recovered = MenuBarAttentionState.evaluate(snapshots: [
            ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [
                makeSession(id: "same-id", state: .working, lastActivityAt: now)
            ])
        ], now: now)
        XCTAssertEqual(recovered.severity, .none)
        XCTAssertEqual(recovered.totalCount, 0)
        XCTAssertFalse(recovered.hasAttention)
    }

    func testNotificationGroupingPrivacyAndDeepLinkRouting() {
        let secretSession = AgentSession(
            id: "secret-1",
            provider: .codex,
            projectName: "/Users/alice/private/secret-app",
            projectPath: URL(fileURLWithPath: "/Users/alice/private/secret-app"),
            state: .waiting,
            lastActivityAt: Date()
        )
        let policy = NotificationPolicy(config: NotificationPolicyConfig(hideProjectPaths: true))
        let event = MonitoringEvent.sessionStateTransition(session: secretSession, fromState: .working, toState: .waiting)
        let formatted = policy.formatNotification(for: policy.sanitize(event: event))
        XCTAssertFalse(formatted.title.contains("/Users/alice"))
        XCTAssertTrue(formatted.title.contains("secret-app"))
        XCTAssertEqual(formatted.subtitle, "Waiting")

        let route = NotificationDeepLinkResolver.resolve(
            targetTab: "sessions",
            providerID: .codex,
            sessionID: "secret-1",
            snapshots: [
                ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [secretSession])
            ]
        )
        if case .sessionFound(let match) = route {
            XCTAssertEqual(match.session.id, "secret-1")
            XCTAssertEqual(match.providerID, .codex)
        } else {
            XCTFail("Expected .sessionFound route, got \(route)")
        }

        // Cross-provider ID must never match
        let wrongProvider = NotificationDeepLinkResolver.resolve(
            targetTab: "sessions",
            providerID: .claude,
            sessionID: "secret-1",
            snapshots: [
                ProviderSnapshot(providerID: .codex, displayName: "Codex", availability: .available, sessions: [secretSession])
            ]
        )
        if case .sessionMissing = wrongProvider {
            // Expected
        } else {
            XCTFail("Expected .sessionMissing across mismatched provider, got \(wrongProvider)")
        }
    }
}

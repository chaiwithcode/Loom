//
//  V240UXAndConsistencyTests.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import XCTest
@testable import LoomCore

final class V240UXAndConsistencyTests: XCTestCase {

    // MARK: - Quota Threshold 15% -> <=5% Single Alert & Dedup Keys

    func testQuotaJumpFromHealthyTo5PercentEmitsOnlyFivePercentAndRecordsBothKeys() {
        let store = InMemoryQuotaAlertStore()
        let evaluator = QuotaThresholdEvaluator(store: store)
        let resetDate = Date(timeIntervalSince1970: 1_800_000_000)
        let t0 = Date(timeIntervalSince1970: 1_799_990_000)

        // Start healthy (80% remaining)
        let healthy = UsageBucket(identifier: "5h", label: "5-hour", usedFraction: 0.20, resetsAt: resetDate)
        XCTAssertTrue(evaluator.evaluate(provider: .codex, bucket: healthy, windowId: "W1", observedAt: t0).isEmpty)

        // Drop directly from 80% to 4% remaining (<=5%)
        let critical = UsageBucket(identifier: "5h", label: "5-hour", usedFraction: 0.96, resetsAt: resetDate)
        let events = evaluator.evaluate(provider: .codex, bucket: critical, windowId: "W1", observedAt: t0.addingTimeInterval(60))

        XCTAssertEqual(events.count, 1, "Single drop across both thresholds must emit only the urgent 5% alert")
        guard case let .quotaThresholdCrossed(provider, bucket, remainingPercent, windowId, threshold) = events.first else {
            return XCTFail("Expected quotaThresholdCrossed event")
        }
        XCTAssertEqual(provider, .codex)
        XCTAssertEqual(bucket, "5h")
        XCTAssertEqual(windowId, "W1")
        XCTAssertEqual(threshold, .fivePercent)
        XCTAssertEqual(Int(remainingPercent.rounded()), 4)

        let key15 = evaluator.deduplicationKey(provider: .codex, bucket: "5h", windowId: "W1", threshold: .fifteenPercent)
        let key5 = evaluator.deduplicationKey(provider: .codex, bucket: "5h", windowId: "W1", threshold: .fivePercent)
        XCTAssertTrue(store.contains(key: key15), "15% dedup key must also be recorded when jumping straight to <=5%")
        XCTAssertTrue(store.contains(key: key5), "5% dedup key must be recorded")

        // Bouncing back to 10% in the same window must not emit a delayed 15% alert
        let tenPercent = UsageBucket(identifier: "5h", label: "5-hour", usedFraction: 0.90, resetsAt: resetDate)
        let bounceEvents = evaluator.evaluate(provider: .codex, bucket: tenPercent, windowId: "W1", observedAt: t0.addingTimeInterval(120))
        XCTAssertTrue(bounceEvents.isEmpty, "Delayed 15% alert must be suppressed after 5% alert already fired")
    }

    func testDeterministicQuotaNotificationIdentifiers() {
        let thresholdEvent: MonitoringEvent = .quotaThresholdCrossed(
            provider: .antigravity,
            bucket: "weekly",
            remainingPercent: 5.0,
            windowId: "2026-12-31T00:00:00Z",
            threshold: .fivePercent
        )
        XCTAssertEqual(
            QuotaThresholdEvaluator.notificationIdentifier(for: thresholdEvent),
            "antigravity:weekly:2026-12-31T00:00:00Z:5%"
        )

        let replenishedEvent: MonitoringEvent = .quotaReplenished(
            provider: .codex,
            bucket: "5h",
            windowId: "2026-12-31T05:00:00Z"
        )
        XCTAssertEqual(
            QuotaThresholdEvaluator.notificationIdentifier(for: replenishedEvent),
            "codex:5h:2026-12-31T05:00:00Z:replenished"
        )

        let session = AgentSession(id: "s1", provider: .codex, state: .waiting)
        let transitionEvent: MonitoringEvent = .sessionStateTransition(session: session, fromState: .working, toState: .waiting)
        XCTAssertNil(QuotaThresholdEvaluator.notificationIdentifier(for: transitionEvent))
    }

    // MARK: - Notification Copy & Privacy Sanitization

    func testQuotaThresholdNotificationCopyUsesAtOrBelow() {
        let policy = NotificationPolicy()
        let event: MonitoringEvent = .quotaThresholdCrossed(
            provider: .codex,
            bucket: "5h window",
            remainingPercent: 15.0,
            windowId: "W1",
            threshold: .fifteenPercent
        )
        let formatted = policy.formatNotification(for: event)
        XCTAssertTrue(formatted.body.contains("is at or below 15%"), "Copy must use 'is at or below', got: \(formatted.body)")
        XCTAssertFalse(formatted.body.contains("dropped below"))
    }

    func testNotificationPolicySanitizesBucketPathsIncludingBackslashAndFileURL() {
        let policy = NotificationPolicy(config: NotificationPolicyConfig(hideProjectPaths: true))

        let posixEvent: MonitoringEvent = .quotaThresholdCrossed(
            provider: .codex,
            bucket: "/Users/alice/private/secret-repo",
            remainingPercent: 12.0,
            windowId: "W1",
            threshold: .fifteenPercent
        )
        let sanitizedPosix = policy.sanitize(event: posixEvent)
        if case let .quotaThresholdCrossed(_, bucket, _, _, _) = sanitizedPosix {
            XCTAssertEqual(bucket, "secret-repo")
            XCTAssertFalse(LoomSettings.containsPath(bucket))
        } else {
            XCTFail("Expected quotaThresholdCrossed")
        }

        let fileURLEvent: MonitoringEvent = .quotaReplenished(
            provider: .antigravity,
            bucket: "file:///Users/alice/private/client-app",
            windowId: "W2"
        )
        let formattedFileURL = policy.formatNotification(for: fileURLEvent)
        XCTAssertEqual(formattedFileURL.subtitle, "client-app")
        XCTAssertFalse(LoomSettings.containsPath(formattedFileURL.subtitle ?? ""))

        let backslashEvent: MonitoringEvent = .quotaThresholdCrossed(
            provider: .codex,
            bucket: #"C:\Users\alice\secret-project"#,
            remainingPercent: 4.0,
            windowId: "W3",
            threshold: .fivePercent
        )
        let formattedBackslash = policy.formatNotification(for: backslashEvent)
        XCTAssertEqual(formattedBackslash.subtitle, "secret-project")
        XCTAssertFalse(LoomSettings.containsPath(formattedBackslash.subtitle ?? ""))
    }

    // MARK: - Mode-Aware Menu Bar VoiceOver Descriptions

    func testMenuBarStatusModeAccessibilityDescriptionsAvoidDuplicateCountsAndWaitingMislabel() {
        XCTAssertEqual(
            MenuBarStatusMode.iconOnly.accessibilityDescription(activeCount: 2, attentionCount: 1, lowestQuotaPercent: 40),
            "Loom, 1 session needs attention"
        )
        XCTAssertEqual(
            MenuBarStatusMode.iconOnly.accessibilityDescription(activeCount: 2, attentionCount: 0, lowestQuotaPercent: 40),
            "Loom, 2 active sessions"
        )
        XCTAssertEqual(
            MenuBarStatusMode.activeSessionCount.accessibilityDescription(activeCount: 1, attentionCount: 2, lowestQuotaPercent: 40),
            "Loom, 1 active session, 2 sessions need attention"
        )
        XCTAssertEqual(
            MenuBarStatusMode.needsAttentionCount.accessibilityDescription(activeCount: 3, attentionCount: 2, lowestQuotaPercent: 40),
            "Loom, 2 sessions need attention"
        )
        XCTAssertEqual(
            MenuBarStatusMode.lowestQuota.accessibilityDescription(activeCount: 1, attentionCount: 0, lowestQuotaPercent: 28),
            "Loom, lowest quota 28% remaining"
        )
        XCTAssertEqual(
            MenuBarStatusMode.lowestQuota.accessibilityDescription(activeCount: 0, attentionCount: 1, lowestQuotaPercent: 12),
            "Loom, lowest quota 12% remaining, 1 session needs attention"
        )
        // Must never say "waiting" since attention includes .failed sessions
        let desc = MenuBarStatusMode.needsAttentionCount.accessibilityDescription(activeCount: 0, attentionCount: 1, lowestQuotaPercent: nil)
        XCTAssertFalse(desc.lowercased().contains("waiting"))
    }

    // MARK: - LoomSettings.defaultToAllProviders Persistence & Reset

    @MainActor
    func testDefaultToAllProvidersPersistsAndResets() {
        let suiteName = "com.loom.tests.v240.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Failed to create isolated UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = LoomSettings(defaults: defaults)
        XCTAssertTrue(settings.defaultToAllProviders, "Default must be All providers")

        var callbackValues: [Bool] = []
        settings.onDefaultToAllProvidersChanged = { callbackValues.append($0) }

        settings.defaultToAllProviders = false
        XCTAssertFalse(defaults.bool(forKey: LoomSettings.defaultToAllProvidersKey))
        XCTAssertEqual(callbackValues, [false])

        let reloaded = LoomSettings(defaults: defaults)
        XCTAssertFalse(reloaded.defaultToAllProviders)

        reloaded.resetToDefaults()
        XCTAssertTrue(reloaded.defaultToAllProviders)
        XCTAssertTrue(defaults.bool(forKey: LoomSettings.defaultToAllProvidersKey))
    }

    // MARK: - Shared Grammar, Staleness Constant & Widget Ordering

    func testActivitySubtitleAndAttentionGrammar() {
        XCTAssertEqual(LoomWidgetSnapshot.formatAttentionCount(1), "1 needs attention")
        XCTAssertEqual(LoomWidgetSnapshot.formatAttentionCount(2), "2 need attention")
        XCTAssertEqual(LoomWidgetSnapshot.formatActivitySubtitle(activeCount: 0, attentionCount: 0), "Ready")
        XCTAssertEqual(LoomWidgetSnapshot.formatActivitySubtitle(activeCount: 2, attentionCount: 0), "2 active")
        XCTAssertEqual(LoomWidgetSnapshot.formatActivitySubtitle(activeCount: 0, attentionCount: 1), "1 needs attention")
        XCTAssertEqual(LoomWidgetSnapshot.formatActivitySubtitle(activeCount: 3, attentionCount: 1), "3 active • 1 needs attention")
        XCTAssertEqual(LoomWidgetSnapshot.formatActivitySubtitle(activeCount: 3, attentionCount: 2), "3 active • 2 need attention")
    }

    func testWidgetStaleThresholdIsSharedAndConsistent() {
        XCTAssertEqual(LoomWidgetSnapshot.staleThresholdSeconds, 900)
        let now = Date()
        let fresh = LoomWidgetSnapshot(
            timestamp: now.addingTimeInterval(-899),
            activeSessionCount: 1,
            attentionSessionCount: 0,
            totalSessionCount: 1,
            providerSummaries: []
        )
        let stale = LoomWidgetSnapshot(
            timestamp: now.addingTimeInterval(-901),
            activeSessionCount: 1,
            attentionSessionCount: 0,
            totalSessionCount: 1,
            providerSummaries: []
        )
        XCTAssertFalse(fresh.isStale(at: now))
        XCTAssertTrue(stale.isStale(at: now))
    }

    func testWidgetSelectProvidersPreservesConfiguredOrderWithinPriorityTier() {
        let pA = ProviderWidgetSummary(id: "antigravity", displayName: "Antigravity", sessionCount: 1, healthStatus: "available", isDegradedOrUnavailable: false, attentionSessionCount: 0)
        let pC = ProviderWidgetSummary(id: "codex", displayName: "Codex", sessionCount: 1, healthStatus: "available", isDegradedOrUnavailable: false, attentionSessionCount: 0)
        let pT = ProviderWidgetSummary(id: "t3Code", displayName: "T3 Code", sessionCount: 1, healthStatus: "available", isDegradedOrUnavailable: false, attentionSessionCount: 0)

        let selection = LoomWidgetSnapshot.selectProviders([pA, pC, pT], maxCount: 3)
        XCTAssertEqual(selection.displayed.map(\.id), ["antigravity", "codex", "t3Code"])
        XCTAssertEqual(selection.overflowCount, 0)
    }

    func testDeepLinkResolverUsageRoutes() {
        XCTAssertEqual(
            NotificationDeepLinkResolver.resolve(targetTab: "usage", providerID: nil, sessionID: nil, snapshots: []),
            .usage(providerID: nil)
        )
        XCTAssertEqual(
            NotificationDeepLinkResolver.resolve(targetTab: "usage", providerID: .codex, sessionID: nil, snapshots: []),
            .usage(providerID: .codex)
        )
    }
}

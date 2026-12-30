//
//  StatusItemController.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import SwiftUI
import AppKit
import Observation
import LoomCore

// MARK: - Menu Bar Status Result

public struct MenuBarStatusResult: Equatable, Sendable {
    public let text: String?
    public let hasAttention: Bool
    public let activeCount: Int
    public let attentionCount: Int
    public let lowestQuotaPercent: Int?

    public init(
        text: String? = nil,
        hasAttention: Bool = false,
        activeCount: Int = 0,
        attentionCount: Int = 0,
        lowestQuotaPercent: Int? = nil
    ) {
        self.text = text
        self.hasAttention = hasAttention
        self.activeCount = activeCount
        self.attentionCount = attentionCount
        self.lowestQuotaPercent = lowestQuotaPercent
    }
}

// MARK: - Menu Bar Status Evaluator

public enum MenuBarStatusEvaluator {
    /// Evaluates the status text, attention indicator, active count, and lowest quota percentage.
    /// Strictly ignores stale, missing, or errored usage snapshots rather than showing false zero.
    public static func evaluate(
        mode: MenuBarStatusMode,
        snapshots: [ProviderSnapshot]
    ) -> MenuBarStatusResult {
        let enabledSnapshots = snapshots.filter { $0.isEnabled }
        let healthySnapshots = enabledSnapshots.filter { $0.availability.isAvailable }
        let allSessions = enabledSnapshots.flatMap(\.sessions)

        // 1. Active working or starting agents count
        let activeCount = allSessions.filter { session in
            session.state == .working || session.state == .starting
        }.count

        // 2. Restrained attention indicator for confirmed sessions needing input or failed
        let attentionCount = allSessions.filter { session in
            session.state == .waiting || session.state == .failed
        }.count

        // 3. Lowest quota percentage:
        // Must be non-stale, non-errored, and supported.
        var validRemainingPercentages: [Int] = []
        for snapshot in healthySnapshots {
            guard let usage = snapshot.usage,
                  !usage.isStale,
                  Date().timeIntervalSince(usage.updatedAt) < LoomWidgetSnapshot.staleThresholdSeconds,
                  snapshot.usageErrorMessage == nil,
                  usage.errorMessage == nil else {
                continue
            }

            for bucket in usage.allBuckets {
                if let rem = bucket.remainingPercent {
                    validRemainingPercentages.append(rem)
                }
            }
        }

        let lowestQuotaPercent = validRemainingPercentages.min()

        // 4. Status text formatted according to mode
        let text: String?
        switch mode {
        case .iconOnly:
            text = nil
        case .activeSessionCount:
            text = activeCount > 0 ? "\(activeCount)" : nil
        case .needsAttentionCount:
            text = attentionCount > 0 ? "\(attentionCount)" : nil
        case .lowestQuota:
            text = lowestQuotaPercent.map { "\($0)%" }
        }

        return MenuBarStatusResult(
            text: text,
            hasAttention: attentionCount > 0,
            activeCount: activeCount,
            attentionCount: attentionCount,
            lowestQuotaPercent: lowestQuotaPercent
        )
    }

    public static func accessibilityDescription(for status: MenuBarStatusResult, mode: MenuBarStatusMode) -> String {
        mode.accessibilityDescription(
            activeCount: status.activeCount,
            attentionCount: status.attentionCount,
            lowestQuotaPercent: status.lowestQuotaPercent
        )
    }
}

// MARK: - Status Item Controller

@Observable
@MainActor
public final class StatusItemController {
    public static let shared = StatusItemController()

    public private(set) var currentStatus: MenuBarStatusResult = MenuBarStatusResult()

    public init() {}

    /// Updates the observed state from the current store and settings.
    public func update(store: SessionStore, settings: LoomSettings) {
        let mode = settings.menuBarStatusMode
        currentStatus = MenuBarStatusEvaluator.evaluate(mode: mode, snapshots: store.providerSnapshots)
    }

    /// Configures an AppKit NSStatusItem's button title, image, and tooltips directly if needed.
    public func updateStatusItem(_ statusItem: NSStatusItem, store: SessionStore, settings: LoomSettings) {
        update(store: store, settings: settings)

        guard let button = statusItem.button else { return }

        button.image = LoomIcon.menuBarImage
        button.imagePosition = .imageLeading

        if let text = currentStatus.text {
            let title = currentStatus.hasAttention ? "\(text) •" : text
            button.title = " \(title)"
        } else if currentStatus.hasAttention {
            button.title = " \(currentStatus.attentionCount) •"
        } else {
            button.title = ""
        }

        button.toolTip = accessibilityDescription(for: currentStatus, mode: settings.menuBarStatusMode)
    }

    public func accessibilityDescription(for status: MenuBarStatusResult, mode: MenuBarStatusMode = .iconOnly) -> String {
        MenuBarStatusEvaluator.accessibilityDescription(for: status, mode: mode)
    }
}

// MARK: - Menu Bar Status Label (SwiftUI Component for MenuBarExtra)

public struct MenuBarStatusLabel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: SessionStore
    var settings: LoomSettings?
    @State private var attentionTracker = MenuBarAttentionTracker()
    @State private var pulseOpacity: Double = 1.0
    @State private var pulseTask: Task<Void, Never>?

    public init(store: SessionStore, settings: LoomSettings? = nil) {
        self.store = store
        self.settings = settings
    }

    private var mode: MenuBarStatusMode {
        settings?.menuBarStatusMode ?? .iconOnly
    }

    private var highlightEnabled: Bool {
        settings?.highlightMenuBarIconOnAttention ?? true
    }

    private var showAttentionCount: Bool {
        settings?.showMenuBarAttentionCount ?? true
    }

    private var animateAttention: Bool {
        (settings?.animateMenuBarAttention ?? true) && !reduceMotion
    }

    public var body: some View {
        let currentMode = mode
        let status = MenuBarStatusEvaluator.evaluate(mode: currentMode, snapshots: store.providerSnapshots)
        let attention = MenuBarAttentionState.evaluate(snapshots: store.providerSnapshots)
        let hasInitialLiveness = store.lastLivenessRefreshedAt != nil
            || store.providerSnapshots.contains(where: { $0.isEnabled && $0.availability != .unknown })
        let attentionKey = "\(hasInitialLiveness):\(attention.severity.rawValue):\(attention.waitingCount):\(attention.failedCount):\(attention.allAttentionKeys.sorted().joined(separator: ","))"

        HStack(spacing: 4) {
            statusIcon(for: attention)
                .opacity(pulseOpacity)

            if currentMode == .needsAttentionCount {
                if showAttentionCount {
                    attentionBadges(for: attention)
                } else if attention.hasAttention {
                    severityDot(for: attention.severity)
                }
            } else {
                if let text = status.text {
                    Text(text)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                if attention.hasAttention {
                    if showAttentionCount {
                        attentionBadges(for: attention)
                    } else {
                        severityDot(for: attention.severity)
                    }
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(status: status, attention: attention, mode: currentMode))
        .onChange(of: attentionKey) { _, _ in
            guard hasInitialLiveness else { return }
            let tracked = attentionTracker.update(with: attention)
            if tracked.isNewTransition && animateAttention {
                triggerBriefPulse()
            } else if !tracked.hasAttention {
                pulseTask?.cancel()
                pulseOpacity = 1.0
            }
        }
        .onAppear {
            if hasInitialLiveness {
                _ = attentionTracker.update(with: attention)
            }
        }
        .onDisappear {
            pulseTask?.cancel()
            pulseTask = nil
        }
    }

    @ViewBuilder
    private func statusIcon(for attention: MenuBarAttentionState) -> some View {
        let isDark = (colorScheme == .dark)
        if highlightEnabled && attention.severity == .failed {
            Image(nsImage: LoomIcon.coloredImage(color: LoomIcon.attentionColor(isFailed: true, isDark: isDark)))
                .renderingMode(.original)
        } else if highlightEnabled && attention.severity == .waiting {
            Image(nsImage: LoomIcon.coloredImage(color: LoomIcon.attentionColor(isFailed: false, isDark: isDark)))
                .renderingMode(.original)
        } else {
            Image(nsImage: LoomIcon.menuBarImage)
                .renderingMode(.template)
        }
    }

    @ViewBuilder
    private func attentionBadges(for attention: MenuBarAttentionState) -> some View {
        if attention.failedCount > 0 && attention.waitingCount > 0 {
            HStack(spacing: 3) {
                compactCountBadge(
                    count: attention.failedCount,
                    symbol: "exclamationmark",
                    color: highlightEnabled ? .red : .primary
                )
                compactCountBadge(
                    count: attention.waitingCount,
                    symbol: nil,
                    color: highlightEnabled ? .orange : .secondary
                )
            }
        } else if attention.failedCount > 0 {
            compactCountBadge(
                count: attention.failedCount,
                symbol: "exclamationmark",
                color: highlightEnabled ? .red : .primary
            )
        } else if attention.waitingCount > 0 {
            compactCountBadge(
                count: attention.waitingCount,
                symbol: nil,
                color: highlightEnabled ? .orange : .primary
            )
        }
    }

    private func compactCountBadge(count: Int, symbol: String?, color: Color) -> some View {
        let display = count > 99 ? "99+" : "\(count)"
        return HStack(spacing: 2) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 5, height: 5)
                    .accessibilityHidden(true)
            }
            Text(display)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
        }
    }

    private func severityDot(for severity: AttentionSeverity) -> some View {
        let color: Color = {
            guard highlightEnabled else { return .primary }
            return severity == .failed ? .red : .orange
        }()
        return Group {
            if severity == .failed {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(color)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 5.5, height: 5.5)
            }
        }
        .accessibilityHidden(true)
    }

    private func triggerBriefPulse() {
        pulseTask?.cancel()
        pulseTask = Task { @MainActor in
            for _ in 0..<2 {
                guard !Task.isCancelled else { break }
                withAnimation(.easeInOut(duration: 0.28)) {
                    pulseOpacity = 0.45
                }
                try? await Task.sleep(nanoseconds: 280_000_000)
                guard !Task.isCancelled else { break }
                withAnimation(.easeInOut(duration: 0.28)) {
                    pulseOpacity = 1.0
                }
                try? await Task.sleep(nanoseconds: 280_000_000)
            }
            pulseOpacity = 1.0
        }
    }

    private func accessibilityLabel(
        status: MenuBarStatusResult,
        attention: MenuBarAttentionState,
        mode: MenuBarStatusMode
    ) -> String {
        if attention.hasAttention {
            var parts: [String] = ["Loom"]
            switch mode {
            case .activeSessionCount where status.activeCount > 0:
                parts.append("\(status.activeCount) active \(status.activeCount == 1 ? "session" : "sessions")")
            case .lowestQuota where status.lowestQuotaPercent != nil:
                parts.append("lowest quota \(status.lowestQuotaPercent!)% remaining")
            default:
                break
            }
            let detail = attention.accessibilitySummary
            if !detail.isEmpty {
                parts.append(detail)
            }
            return parts.joined(separator: ", ")
        }
        return MenuBarStatusEvaluator.accessibilityDescription(for: status, mode: mode)
    }
}

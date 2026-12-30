//
//  SessionRowView.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import SwiftUI
import AppKit
import LoomCore

public struct SessionRowView: View {
    @Environment(\.loomTabActive) private var isTabActive
    public let session: AgentSession
    public let showProvider: Bool
    public let hideProjectPaths: Bool
    public let waitingSince: Date?
    public let disambiguationCue: String?
    @State private var isExpanded: Bool
    @State private var isHovered = false
    private let onExpansionChange: ((Bool) -> Void)?

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    public init(
        session: AgentSession,
        isExpanded: Bool = false,
        showProvider: Bool = false,
        hideProjectPaths: Bool = false,
        waitingSince: Date? = nil,
        disambiguationCue: String? = nil,
        onExpansionChange: ((Bool) -> Void)? = nil
    ) {
        self.session = session
        self.showProvider = showProvider
        self.hideProjectPaths = hideProjectPaths
        self.waitingSince = waitingSince
        self.disambiguationCue = disambiguationCue
        self._isExpanded = State(initialValue: isExpanded)
        self.onExpansionChange = onExpansionChange
    }

    private var projectTitle: String {
        LoomSettings.safeProjectName(for: session, hidePaths: hideProjectPaths)
    }

    private var sessionHeaderAccessibilityLabel: String {
        let titleParts = [
            session.provider.displayName,
            projectTitle,
            (!hideProjectPaths ? disambiguationCue : nil)
        ].compactMap { $0 }
        let title = titleParts.joined(separator: ", ")
        let status = isExpanded ? "expanded" : "collapsed"
        let stateDescription: String
        if session.state == .waiting, let waitingSince {
            stateDescription = Self.accessibilityWaitingDuration(since: waitingSince, now: Date())
        } else if let lastActivity = session.lastActivityAt {
            stateDescription = "\(session.state.displayName), \(relativeActivity(lastActivity, now: Date()))"
        } else {
            stateDescription = session.state.displayName
        }
        if let pid = session.pid {
            return "\(title), PID \(pid), \(stateDescription), \(status)"
        }
        return "\(title), \(stateDescription), \(status)"
    }

    private var rowAccentColor: Color? {
        switch session.state {
        case .waiting:
            return .orange
        case .failed:
            return .red
        default:
            return nil
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                    onExpansionChange?(isExpanded)
                }
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    StateIndicatorView(state: session.state)
                        .frame(width: 7, height: 7)

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(projectTitle)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .help(projectTitle)

                            if !hideProjectPaths, let cue = disambiguationCue, !cue.isEmpty {
                                Text(cue)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }

                            if let hostApp = session.hostApp {
                                Text(hostApp.displayName)
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                            }
                        }

                        HStack(spacing: 5) {
                            if let branch = LoomSettings.safeBranch(for: session, hidePaths: hideProjectPaths) {
                                HStack(spacing: 2) {
                                    Image(systemName: "arrow.triangle.branch")
                                        .font(.system(size: 8))
                                        .accessibilityHidden(true)
                                    Text(branch)
                                        .font(.system(size: 10.5))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .foregroundStyle(.secondary)

                                Text("•")
                                    .font(.system(size: 8))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }

                            if session.state == .waiting, let waitingSince {
                                waitingLine(since: waitingSince)
                            } else if hideProjectPaths {
                                if session.processCount > 0 {
                                    Text("\(session.processCount) \(session.processCount == 1 ? "process" : "processes")")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if session.lastActivityAt != nil {
                                        Text("•")
                                            .font(.system(size: 8))
                                            .foregroundStyle(.tertiary)
                                            .accessibilityHidden(true)
                                        activityLine
                                    }
                                } else {
                                    activityLine
                                }
                            } else if let summary = session.summary, !summary.isEmpty {
                                Text(summary)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            } else {
                                activityLine
                            }
                        }
                    }

                    Spacer(minLength: 6)

                    HStack(spacing: 5) {
                        Text(session.state.displayName)
                            .font(.system(size: 10, weight: session.state == .waiting || session.state == .failed ? .semibold : .medium))
                            .foregroundStyle(stateColor(for: session.state))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(stateColor(for: session.state).opacity(0.12), in: Capsule())

                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .accessibilityLabel(sessionHeaderAccessibilityLabel)
            .accessibilityHint(isExpanded ? "Collapse session details" : "Expand session details")

            // Expandable Process Inspector & Actions
            if isExpanded {
                Divider().opacity(0.4)
                sessionDetails
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
        }
        .loomRow(
            isAttention: session.state == .waiting || session.state == .failed,
            isSelected: isExpanded,
            isHovered: isHovered,
            accentColor: rowAccentColor
        )
    }

    @ViewBuilder
    private func waitingLine(since waitingSince: Date) -> some View {
        if isTabActive {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                waitingContent(since: waitingSince, now: context.date)
            }
        } else {
            waitingContent(since: waitingSince, now: Date())
        }
    }

    private func waitingContent(since waitingSince: Date, now: Date) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "clock")
                .font(.system(size: 9))
                .accessibilityHidden(true)
            Text(Self.formatWaitingDuration(since: waitingSince, now: now))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var activityLine: some View {
        if let lastActivity = session.lastActivityAt {
            if isTabActive {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    activityClockLabel(relativeActivity(lastActivity, now: context.date))
                }
            } else {
                activityClockLabel(relativeActivity(lastActivity, now: Date()))
            }
        } else if let started = session.startedAt {
            if isTabActive {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    activityClockLabel("Started \(relativeActivity(started, now: context.date))")
                }
            } else {
                activityClockLabel("Started \(relativeActivity(started, now: Date()))")
            }
        } else {
            HStack(spacing: 3) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 5))
                    .accessibilityHidden(true)
                Text("Loom session")
                    .lineLimit(1)
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
        }
    }

    private func activityClockLabel(_ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "clock")
                .font(.system(size: 9))
                .accessibilityHidden(true)
            Text(text)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
    }

    private var sessionDetails: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Productivity Quick Actions (Focus Host App, Reveal in Finder, Copy metadata)
            SessionActionsView(session: session, hideProjectPaths: hideProjectPaths)

            Divider().opacity(0.4).padding(.vertical, 2)

            // Essential Metadata
            if !hideProjectPaths, let path = session.formattedProjectPath {
                DetailRow(label: "Repository", value: path)
            } else if let name = session.projectName, !name.isEmpty {
                DetailRow(label: "Project", value: hideProjectPaths ? projectTitle : name)
            }

            if let branch = LoomSettings.safeBranch(for: session, hidePaths: hideProjectPaths) {
                DetailRow(label: "Branch", value: branch)
            }
            if let hostApp = session.hostApp {
                DetailRow(label: "Host app", value: hostApp.displayName)
            }
            if let startedAt = session.startedAt {
                DetailRow(label: "Started", value: timestamp(startedAt))
            }
            if let lastActivityAt = session.lastActivityAt {
                DetailRow(label: "Last activity", value: timestamp(lastActivityAt))
            }
            if let summary = session.summary, !summary.isEmpty {
                DetailRow(label: "Current activity", value: hideProjectPaths ? "Details hidden by privacy setting" : summary)
            }

            // Associated processes breakdown & hierarchy
            if !session.associatedProcesses.isEmpty {
                Divider().opacity(0.4).padding(.vertical, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Process Tree (\(session.associatedProcesses.count))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(session.associatedProcesses, id: \.pid) { proc in
                            processRow(proc)
                        }
                    }
                }
            } else if let pid = session.pid {
                DetailRow(label: "Process ID", value: String(pid))
            }

            // Discovery Evidence
            if !session.discoveryEvidence.isEmpty || session.providerSessionID != nil {
                Divider().opacity(0.4).padding(.vertical, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Discovery Evidence")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)

                    if let sid = session.providerSessionID, !sid.isEmpty {
                        DetailRow(
                            label: "Session ID",
                            value: LoomSettings.safeDisplayText(
                                sid,
                                hidePaths: hideProjectPaths,
                                fallback: "Hidden by privacy setting"
                            )
                        )
                    }

                    let visibleEvidence = LoomSettings.safeDiscoveryEvidence(
                        session.discoveryEvidence,
                        hidePaths: hideProjectPaths
                    )
                    let redactedCount = max(0, session.discoveryEvidence.count - visibleEvidence.count)

                    ForEach(visibleEvidence, id: \.self) { ev in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                                .foregroundStyle(.secondary)
                            Text(ev)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.primary)
                        }
                    }

                    if hideProjectPaths && redactedCount > 0 {
                        Text(visibleEvidence.isEmpty
                             ? "• Evidence details hidden by privacy setting"
                             : "• \(redactedCount) additional evidence \(redactedCount == 1 ? "item" : "items") hidden by privacy setting")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func processRow(_ proc: AgentProcess) -> some View {
        let execName = URL(fileURLWithPath: proc.executable).lastPathComponent
        let displayText = hideProjectPaths
            ? (execName.isEmpty ? "process" : execName)
            : (execName.isEmpty ? proc.commandLine : execName)

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("PID \(proc.pid)")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 65, alignment: .leading)

            VStack(alignment: .leading, spacing: 1) {
                Text(displayText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)

                if let ppid = proc.parentPID {
                    Text("PPID \(ppid)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary.opacity(0.8))
                }
            }
        }
        .padding(.vertical, 1.5)
    }

    public static func formatWaitingDuration(since: Date, now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(since))
        if elapsed < 60 {
            return "Waiting <1m"
        }
        let totalMinutes = Int(elapsed / 60)
        if totalMinutes < 60 {
            return "Waiting \(totalMinutes)m"
        }
        let totalHours = totalMinutes / 60
        if totalHours < 24 {
            let remainingMinutes = totalMinutes % 60
            return remainingMinutes == 0
                ? "Waiting \(totalHours)h"
                : "Waiting \(totalHours)h \(remainingMinutes)m"
        }
        let totalDays = totalHours / 24
        if totalDays <= 99 {
            return "Waiting \(totalDays)d"
        }
        return "Waiting 99+d"
    }

    public static func accessibilityWaitingDuration(since: Date, now: Date) -> String {
        let elapsed = max(0, now.timeIntervalSince(since))
        if elapsed < 60 {
            return "waiting less than 1 minute"
        }
        let totalMinutes = Int(elapsed / 60)
        if totalMinutes < 60 {
            return totalMinutes == 1 ? "waiting 1 minute" : "waiting \(totalMinutes) minutes"
        }
        let totalHours = totalMinutes / 60
        if totalHours < 24 {
            let remainingMinutes = totalMinutes % 60
            let hourText = totalHours == 1 ? "1 hour" : "\(totalHours) hours"
            if remainingMinutes == 0 {
                return "waiting \(hourText)"
            }
            let minuteText = remainingMinutes == 1 ? "1 minute" : "\(remainingMinutes) minutes"
            return "waiting \(hourText) \(minuteText)"
        }
        let totalDays = totalHours / 24
        if totalDays <= 99 {
            return totalDays == 1 ? "waiting 1 day" : "waiting \(totalDays) days"
        }
        return "waiting over 99 days"
    }

    private func timestamp(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }

    private func relativeActivity(_ date: Date, now: Date) -> String {
        let diff = now.timeIntervalSince(date)
        if diff < 60 && diff >= -10 {
            return "just now"
        }
        return Self.relativeFormatter.localizedString(for: date, relativeTo: now)
    }

    private func stateColor(for state: AgentState) -> Color {
        switch state {
        case .starting: return .blue
        case .working: return .blue
        case .waiting: return .orange
        case .finished: return .secondary
        case .failed: return .red
        case .idle: return .purple
        case .unknown: return .secondary
        }
    }

    private func activityIcon(for state: AgentState) -> String {
        switch state {
        case .starting: return "bolt.fill"
        case .working: return "arrow.triangle.2.circlepath"
        case .waiting: return "hourglass"
        case .idle: return "moon.fill"
        case .finished: return "checkmark.circle"
        case .failed: return "xmark.circle"
        case .unknown: return "ellipsis.circle"
        }
    }
}

private struct DetailRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 86, alignment: .leading)
            Text(value)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12))
    }
}

private struct StateIndicatorView: View {
    let state: AgentState

    var body: some View {
        Group {
            switch state {
            case .starting:
                Circle().fill(.blue).frame(width: 8, height: 8)
            case .working:
                Circle().fill(.blue).frame(width: 8, height: 8)
            case .waiting:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            case .finished:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .idle:
                Circle().strokeBorder(Color.purple, lineWidth: 1.5).frame(width: 8, height: 8)
            case .unknown:
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 9))
        .accessibilityHidden(true)
    }
}

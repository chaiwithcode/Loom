//
//  AntigravityCLIUsageParser.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

/// Structured error kinds returned by `agy usage --json`.
public enum AntigravityCLIUsageError: LocalizedError, Equatable, Sendable {
    case cliNotFound
    case cliUnsupported
    case authenticationUnavailable
    case accountQuotaUnavailable
    case timeout
    case invalidResponse(String)
    case commandFailed(exitCode: Int32, summary: String)

    public var capability: ProviderQuotaCapability {
        switch self {
        case .cliNotFound, .cliUnsupported:
            return .cliUnsupported
        case .authenticationUnavailable:
            return .authenticationUnavailable
        case .accountQuotaUnavailable:
            return .accountQuotaUnavailable
        case .timeout:
            return .timeout
        case .invalidResponse:
            return .invalidResponse
        case .commandFailed(_, let summary):
            return .unavailable(reason: summary)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "Antigravity CLI (agy) not found"
        case .cliUnsupported:
            return "Installed Antigravity CLI does not support `agy usage --json`"
        case .authenticationUnavailable:
            return "Antigravity CLI authentication unavailable"
        case .accountQuotaUnavailable:
            return "Quota visibility unavailable for this Antigravity account"
        case .timeout:
            return "Antigravity CLI quota request timed out"
        case .invalidResponse(let detail):
            return "Invalid Antigravity CLI quota response: \(detail)"
        case .commandFailed(let exitCode, let summary):
            return summary.isEmpty
                ? "Antigravity CLI quota command failed (exit \(exitCode))"
                : "Antigravity CLI quota command failed: \(summary)"
        }
    }
}

/// Parses official `agy usage --json` output without hardcoding model names or fabricating counts.
public enum AntigravityCLIUsageParser {
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public static func parse(data: Data, observedAt: Date = Date()) throws -> ProviderUsageSnapshot {
        guard !data.isEmpty else {
            throw AntigravityCLIUsageError.invalidResponse("empty output")
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AntigravityCLIUsageError.invalidResponse("not a JSON object")
        }

        if let status = (root["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !status.isEmpty,
           status.uppercased() != "SUCCESS" {
            let errText = ((root["error"] as? String) ?? (root["response"] as? String) ?? status).lowercased()
            if containsAuthFailure(errText) {
                throw AntigravityCLIUsageError.authenticationUnavailable
            }
            if containsUnsupportedSignal(errText) {
                throw AntigravityCLIUsageError.cliUnsupported
            }
            if containsAccountRestriction(errText) {
                throw AntigravityCLIUsageError.accountQuotaUnavailable
            }
            throw AntigravityCLIUsageError.commandFailed(exitCode: 0, summary: Self.sanitizeStatusToken(status))
        }

        guard let command = root["command"] as? [String: Any],
              let commandData = command["data"] as? [String: Any],
              let groupsArray = commandData["groups"] as? [[String: Any]] else {
            throw AntigravityCLIUsageError.invalidResponse("missing command.data.groups")
        }

        guard !groupsArray.isEmpty else {
            throw AntigravityCLIUsageError.accountQuotaUnavailable
        }

        var parsedGroups: [UsageGroup] = []
        var primaryCandidate: UsageBucket?
        var secondaryCandidate: UsageBucket?
        var fallbackCandidate: UsageBucket?
        var seenBucketIDs = Set<String>()

        for (groupIndex, groupDict) in groupsArray.enumerated() {
            let groupName = trimmedNonEmpty(groupDict["name"] as? String) ?? "Quota Group \(groupIndex + 1)"
            let groupDescription = trimmedNonEmpty(groupDict["description"] as? String)
            let bucketsArray = (groupDict["buckets"] as? [[String: Any]]) ?? []
            var groupBuckets: [UsageBucket] = []

            for (bucketIndex, bucketDict) in bucketsArray.enumerated() {
                let rawID = trimmedNonEmpty(bucketDict["id"] as? String)
                    ?? "\(slug(groupName))-bucket-\(bucketIndex)"
                guard seenBucketIDs.insert(rawID).inserted else {
                    // Never double-count shared quota pools with the same bucket id.
                    continue
                }

                let rawWindow = trimmedNonEmpty(bucketDict["window"] as? String)?.lowercased()
                let rawName = trimmedNonEmpty(bucketDict["name"] as? String)
                let durationMins = resolveDurationMins(window: rawWindow, id: rawID, name: rawName)

                let usedFraction: Double?
                if let remNum = bucketDict["remaining_fraction"] as? NSNumber {
                    let rem = remNum.doubleValue
                    if rem.isFinite && rem >= 0.0 && rem <= 1.0 {
                        usedFraction = 1.0 - rem
                    } else {
                        usedFraction = nil
                    }
                } else {
                    usedFraction = nil
                }

                let resetsAt: Date?
                if let resetStr = trimmedNonEmpty(bucketDict["reset_time"] as? String) {
                    resetsAt = parseDate(resetStr)
                } else {
                    resetsAt = nil
                }

                let label: String
                if durationMins == 300 {
                    label = "\(groupName) 5h"
                } else if durationMins == 10080 {
                    label = "\(groupName) Weekly"
                } else if let rawName {
                    label = rawName
                } else {
                    label = rawID
                }

                let bucket = UsageBucket(
                    identifier: rawID,
                    label: label,
                    usedFraction: usedFraction,
                    resetsAt: resetsAt,
                    windowDurationMins: durationMins
                )

                groupBuckets.append(bucket)
                if fallbackCandidate == nil {
                    fallbackCandidate = bucket
                }

                if durationMins == 300 && primaryCandidate == nil {
                    primaryCandidate = bucket
                } else if durationMins == 10080 && secondaryCandidate == nil {
                    secondaryCandidate = bucket
                }
            }

            if !groupBuckets.isEmpty {
                parsedGroups.append(
                    UsageGroup(
                        identifier: slug(groupName),
                        label: groupName,
                        description: groupDescription,
                        buckets: groupBuckets
                    )
                )
            }
        }

        if primaryCandidate == nil {
            primaryCandidate = fallbackCandidate
        }

        guard primaryCandidate != nil || secondaryCandidate != nil || !parsedGroups.isEmpty else {
            throw AntigravityCLIUsageError.accountQuotaUnavailable
        }

        return ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: observedAt,
            planType: nil,
            primaryBucket: primaryCandidate,
            secondaryBucket: secondaryCandidate,
            additionalGroups: parsedGroups,
            isStale: false,
            errorMessage: nil,
            source: .cli
        )
    }

    public static func classifyFailure(exitCode: Int32, stderr: String, stdout: String) -> AntigravityCLIUsageError {
        let combined = (stderr + "\n" + stdout).lowercased()
        if containsUnsupportedSignal(combined) {
            return .cliUnsupported
        }
        if containsAuthFailure(combined) {
            return .authenticationUnavailable
        }
        if containsAccountRestriction(combined) {
            return .accountQuotaUnavailable
        }
        return .commandFailed(exitCode: exitCode, summary: "exit code \(exitCode)")
    }

    private static func resolveDurationMins(window: String?, id: String, name: String?) -> Int? {
        if window == "5h" || window == "five_hour" {
            return 300
        }
        if window == "weekly" || window == "7d" {
            return 10080
        }
        let lowerID = id.lowercased()
        let lowerName = (name ?? "").lowercased()
        if lowerID.contains("5h") || lowerName.contains("five hour") || lowerName.contains("5 hour") {
            return 300
        }
        if lowerID.contains("weekly") || lowerName.contains("weekly") {
            return 10080
        }
        return nil
    }

    private static func parseDate(_ string: String) -> Date? {
        isoFormatter.date(from: string) ?? isoFractionalFormatter.date(from: string)
    }

    private static func sanitizeStatusToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40 else {
            return "non-success status"
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return "non-success status"
        }
        return "status \(trimmed)"
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func slug(_ name: String) -> String {
        let lowered = name.lowercased()
        let scalars = lowered.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
        let collapsed = String(scalars)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return collapsed.isEmpty ? "quota-group" : collapsed
    }

    private static func containsUnsupportedSignal(_ lower: String) -> Bool {
        lower.contains("unknown command")
            || lower.contains("unknown flag")
            || lower.contains("flag provided but not defined")
            || lower.contains("unrecognized command")
            || lower.contains("no such subcommand")
            || lower.contains("invalid command")
    }

    private static func containsAuthFailure(_ lower: String) -> Bool {
        lower.contains("not logged in")
            || lower.contains("not authenticated")
            || lower.contains("unauthenticated")
            || lower.contains("unauthorized")
            || lower.contains("login required")
            || lower.contains("sign in")
            || lower.contains("authentication required")
            || lower.contains("auth required")
            || lower.contains("invalid credentials")
    }

    private static func containsAccountRestriction(_ lower: String) -> Bool {
        lower.contains("quota not available")
            || lower.contains("quota unavailable")
            || lower.contains("not supported for your account")
            || lower.contains("no quota information")
    }
}

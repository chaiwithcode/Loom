//
//  AntigravityCLIQuotaTests.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import XCTest
@testable import LoomCore

final class AntigravityCLIQuotaTests: XCTestCase {
    // Real sanitized fixture captured from `agy` v1.6.6 (`agy usage --json`) on 2026-12-30.
    private let realSanitizedFixture = """
    {
      "conversation_id": "",
      "status": "SUCCESS",
      "response": "Gemini Models\\tWeekly Limit Remaining\\t57%\\t2027-01-05T19:56:31Z\\nGemini Models\\tFive Hour Limit Remaining\\t78%\\t2026-12-30T23:57:18Z\\n",
      "duration_seconds": 0,
      "num_turns": 0,
      "usage": { "input_tokens": 0, "output_tokens": 0, "thinking_tokens": 0, "cache_read_tokens": 0, "total_tokens": 0 },
      "command": {
        "name": "usage",
        "data": {
          "description": "Within each group, models share a weekly limit and a 5-hour limit.",
          "groups": [
            {
              "name": "Gemini Models",
              "description": "Models within this group: Model A, Model B",
              "buckets": [
                {
                  "id": "gemini-weekly",
                  "name": "Weekly Limit Remaining",
                  "description": "You have used some of your weekly limit.",
                  "window": "weekly",
                  "remaining_fraction": 0.57484025,
                  "reset_time": "2027-01-05T19:56:31Z"
                },
                {
                  "id": "gemini-5h",
                  "name": "Five Hour Limit Remaining",
                  "description": "You have used some of your 5-hour limit.",
                  "window": "5h",
                  "remaining_fraction": 0.7844148,
                  "reset_time": "2026-12-30T23:57:18Z"
                }
              ]
            }
          ]
        }
      }
    }
    """

    func testParsesRealSanitizedCLIFixture() throws {
        let now = Date(timeIntervalSince1970: 1_798_658_000)
        let snapshot = try AntigravityCLIUsageParser.parse(data: Data(realSanitizedFixture.utf8), observedAt: now)

        XCTAssertEqual(snapshot.providerID, .antigravity)
        XCTAssertEqual(snapshot.source, .cli)
        XCTAssertEqual(snapshot.updatedAt, now)
        XCTAssertFalse(snapshot.isStale)
        XCTAssertEqual(snapshot.primaryBucket?.identifier, "gemini-5h")
        XCTAssertEqual(snapshot.primaryBucket?.remainingPercent, 78)
        XCTAssertEqual(snapshot.primaryBucket?.windowDurationMins, 300)
        XCTAssertNotNil(snapshot.primaryBucket?.resetsAt)
        XCTAssertEqual(snapshot.secondaryBucket?.identifier, "gemini-weekly")
        XCTAssertEqual(snapshot.secondaryBucket?.remainingPercent, 57)
        XCTAssertEqual(snapshot.secondaryBucket?.windowDurationMins, 10080)
        XCTAssertEqual(snapshot.additionalGroups.count, 1)
        XCTAssertEqual(snapshot.additionalGroups[0].label, "Gemini Models")
        XCTAssertEqual(snapshot.additionalGroups[0].description, "Models within this group: Model A, Model B")
    }

    func testMultipleGroupsAndSharedQuotaPoolDeduplication() throws {
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Primary Pool",
                  "description": "Shared across Alpha and Beta",
                  "buckets": [
                    { "id": "shared-5h", "name": "5h Pool", "window": "5h", "remaining_fraction": 0.60, "reset_time": "2027-01-01T05:00:00Z" }
                  ]
                },
                {
                  "name": "Secondary Pool",
                  "buckets": [
                    { "id": "shared-5h", "name": "Duplicate Ref", "window": "5h", "remaining_fraction": 0.60, "reset_time": "2027-01-01T05:00:00Z" },
                    { "id": "other-weekly", "name": "Custom Weekly", "window": "weekly", "remaining_fraction": 0.90 }
                  ]
                }
              ]
            }
          }
        }
        """
        let snapshot = try AntigravityCLIUsageParser.parse(data: Data(json.utf8))
        let groupBuckets = snapshot.additionalGroups.flatMap(\.buckets)
        XCTAssertEqual(groupBuckets.count, 2)
        XCTAssertEqual(groupBuckets.filter { $0.identifier == "shared-5h" }.count, 1)
        XCTAssertEqual(snapshot.secondaryBucket?.identifier, "other-weekly")
        XCTAssertNil(snapshot.secondaryBucket?.resetsAt)
    }

    func testMissingRemainingFractionNeverFabricatesPercentage() throws {
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Dynamic Group",
                  "buckets": [
                    { "id": "dyn-1", "name": "Count Only Bucket", "window": "5h" }
                  ]
                }
              ]
            }
          }
        }
        """
        let snapshot = try AntigravityCLIUsageParser.parse(data: Data(json.utf8))
        XCTAssertNil(snapshot.primaryBucket?.usedFraction)
        XCTAssertNil(snapshot.primaryBucket?.remainingPercent)
    }

    func testMalformedAndEmptyResponsesThrowInvalidResponse() {
        for bad in ["", "not json", "{}", "{\"status\":\"SUCCESS\"}", "{\"status\":\"SUCCESS\",\"command\":{\"data\":{}}}"] {
            XCTAssertThrowsError(try AntigravityCLIUsageParser.parse(data: Data(bad.utf8))) { err in
                guard case AntigravityCLIUsageError.invalidResponse = err else {
                    return XCTFail("Expected invalidResponse for \(bad), got \(err)")
                }
            }
        }
    }

    func testClassifiesUnsupportedAndAuthFailures() {
        XCTAssertEqual(
            AntigravityCLIUsageParser.classifyFailure(exitCode: 1, stderr: "unknown command \"usage\"", stdout: ""),
            .cliUnsupported
        )
        XCTAssertEqual(
            AntigravityCLIUsageParser.classifyFailure(exitCode: 1, stderr: "Error: not logged in. Please sign in.", stdout: ""),
            .authenticationUnavailable
        )
        XCTAssertEqual(
            AntigravityCLIUsageParser.classifyFailure(exitCode: 1, stderr: "quota not available for your account", stdout: ""),
            .accountQuotaUnavailable
        )
    }

    func testFetcherCachesBacksOffUnsupportedAndDeduplicates() async throws {
        let counter = TestCounter()
        let fixture = Data(realSanitizedFixture.utf8)
        let fetcher = AntigravityCLIUsageFetcher(
            cacheTTL: 300,
            executableResolver: { URL(fileURLWithPath: "/usr/local/bin/agy") },
            commandRunner: { _, _, _ in
                await counter.increment()
                try await Task.sleep(nanoseconds: 30_000_000)
                return (0, fixture, Data())
            }
        )

        async let first = fetcher.fetchUsage()
        async let second = fetcher.fetchUsage()
        let (s1, s2) = try await (first, second)
        XCTAssertEqual(s1.source, .cli)
        XCTAssertEqual(s2.source, .cli)
        let callsAfterConcurrent = await counter.value
        XCTAssertEqual(callsAfterConcurrent, 1)

        // Cached call does not spawn subprocess again
        _ = try await fetcher.fetchUsage()
        let callsAfterCache = await counter.value
        XCTAssertEqual(callsAfterCache, 1)

        // Force bypasses cache
        _ = try await fetcher.fetchUsage(force: true)
        let callsAfterForce = await counter.value
        XCTAssertEqual(callsAfterForce, 2)

        // Unsupported CLI backs off so repeated polls do not re-spawn
        let unsupCounter = TestCounter()
        let unsupFetcher = AntigravityCLIUsageFetcher(
            executableResolver: { URL(fileURLWithPath: "/usr/local/bin/agy") },
            commandRunner: { _, _, _ in
                await unsupCounter.increment()
                return (1, Data(), Data("unknown command \"usage\"".utf8))
            }
        )
        do { _ = try await unsupFetcher.fetchUsage(); XCTFail("Expected cliUnsupported") }
        catch AntigravityCLIUsageError.cliUnsupported {}
        do { _ = try await unsupFetcher.fetchUsage(); XCTFail("Expected cliUnsupported backoff") }
        catch AntigravityCLIUsageError.cliUnsupported {}
        let unsupCalls = await unsupCounter.value
        XCTAssertEqual(unsupCalls, 1)
    }

    func testFetcherPropagatesTimeoutAndCancellation() async {
        let timeoutFetcher = AntigravityCLIUsageFetcher(
            timeoutSeconds: 0.05,
            executableResolver: { URL(fileURLWithPath: "/usr/local/bin/agy") },
            commandRunner: { _, _, _ in
                try await Task.sleep(nanoseconds: 500_000_000)
                return (0, Data(), Data())
            }
        )
        do {
            _ = try await timeoutFetcher.fetchUsage()
            XCTFail("Expected timeout or cancellation")
        } catch is CancellationError {
            // Acceptable
        } catch let err as AntigravityCLIUsageError {
            XCTAssertEqual(err, .timeout)
        } catch {
            // TaskGroup cancellation fallback
        }
    }

    func testProviderResolutionChainCLIOnlyDesktopFallbackAndDiagnostics() async throws {
        let cliSnapshot = try AntigravityCLIUsageParser.parse(data: Data(realSanitizedFixture.utf8))
        let desktopSnapshot = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: Date(),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.25),
            source: .desktop
        )

        // 1. CLI-only succeeds when desktop app is closed and user opted in
        let cliOnlyProvider = AntigravityProvider(
            processDiscoverer: StubAGProcessDiscoverer(running: false),
            usageFetcher: StubAGUsageFetcher(result: .success(desktopSnapshot)),
            cliUsageFetcher: StubAGCLIUsageFetcher(result: .success(cliSnapshot)),
            isCLIQuotaEnabled: { true }
        )
        let r1 = try await cliOnlyProvider.fetchUsage()
        XCTAssertEqual(r1?.source, .cli)
        let cap1 = await cliOnlyProvider.quotaCapability()
        XCTAssertEqual(cap1, .available(source: .cli))

        // 2. Falls back to Desktop when CLI is unsupported and desktop app is running
        let fallbackProvider = AntigravityProvider(
            processDiscoverer: StubAGProcessDiscoverer(running: true),
            usageFetcher: StubAGUsageFetcher(result: .success(desktopSnapshot)),
            cliUsageFetcher: StubAGCLIUsageFetcher(result: .failure(AntigravityCLIUsageError.cliUnsupported)),
            isCLIQuotaEnabled: { true }
        )
        let r2 = try await fallbackProvider.fetchUsage()
        XCTAssertEqual(r2?.source, .desktop)
        let cap2 = await fallbackProvider.quotaCapability()
        XCTAssertEqual(cap2, .available(source: .desktop))

        // 3. Opt-in disabled with desktop closed returns nil + expected limitation (NO orange warning)
        let optOutProvider = AntigravityProvider(
            processDiscoverer: StubAGProcessDiscoverer(running: false),
            usageFetcher: StubAGUsageFetcher(result: .failure(AntigravityUsageError.processNotFound)),
            cliUsageFetcher: StubAGCLIUsageFetcher(result: .success(cliSnapshot)),
            isCLIQuotaEnabled: { false }
        )
        do {
            _ = try await optOutProvider.fetchUsage()
        } catch AntigravityUsageError.processNotFound {}
        let cap3 = await optOutProvider.quotaCapability()
        XCTAssertEqual(cap3, .desktopAppClosed)
        XCTAssertTrue(cap3?.isExpectedLimitation ?? false)

        let snap = ProviderSnapshot(
            providerID: .antigravity,
            displayName: "Antigravity",
            availability: .available,
            usage: nil,
            usageErrorMessage: "Antigravity language_server not running",
            quotaCapability: .cliOptInRequired
        )
        XCTAssertFalse(snap.hasDiscoveryWarning)
        XCTAssertFalse(snap.hasWarning)
    }

    func testThresholdDeduplicationAcrossCLISourceAndDesktopSource() {
        let evaluator = QuotaThresholdEvaluator()
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        let cliSnap = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: Date(timeIntervalSince1970: 1_799_990_000),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.88, resetsAt: reset),
            source: .cli
        )
        let desktopSnap = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: Date(timeIntervalSince1970: 1_799_990_300),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.89, resetsAt: reset),
            source: .desktop
        )

        let firstEvents = evaluator.evaluate(snapshot: cliSnap)
        let secondEvents = evaluator.evaluate(snapshot: desktopSnap)
        XCTAssertEqual(firstEvents.count, 1)
        XCTAssertTrue(secondEvents.isEmpty, "Switching from CLI to Desktop with same bucket/window must not duplicate threshold alerts")
    }

    func testDesktopLoopbackV243WithoutCsrfTokenReportsHonestCapability() async {
        // Simulates real Antigravity Desktop 2.43.1 process argv (--read_host_bridge_token_from_stdin, no --csrf_token)
        let psStub = StubProcessExecutor(output: """
        deepak  60357  1.0  2.0  12345  6789  ??  S  7:30PM  0:01.00 /Applications/Antigravity.app/Contents/Resources/bin/language_server --standalone --override_ide_name antigravity --subclient_type hub --override_ide_version 2.43.1 --read_host_bridge_token_from_stdin
        """)
        let fetcher = DefaultAntigravityUsageFetcher(processExecutor: psStub)
        do {
            _ = try await fetcher.fetchUsage()
            XCTFail("Expected desktopLoopbackAuthUnavailable")
        } catch AntigravityUsageError.desktopLoopbackAuthUnavailable {
            // Expected on Antigravity Desktop 2.43.1+
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let provider = AntigravityProvider(
            processDiscoverer: StubAGProcessDiscoverer(running: true),
            usageFetcher: fetcher,
            cliUsageFetcher: StubAGCLIUsageFetcher(result: .failure(AntigravityCLIUsageError.cliNotFound)),
            isCLIQuotaEnabled: { false }
        )
        let usage = try? await provider.fetchUsage()
        XCTAssertNil(usage)
        let cap = await provider.quotaCapability()
        XCTAssertEqual(cap, .desktopLoopbackAuthUnavailable)
        XCTAssertTrue(cap?.isExpectedLimitation ?? false)

        let snap = ProviderSnapshot(
            providerID: .antigravity,
            displayName: "Antigravity",
            availability: .available,
            usage: nil,
            usageErrorMessage: AntigravityUsageError.desktopLoopbackAuthUnavailable.errorDescription,
            quotaCapability: cap
        )
        XCTAssertFalse(snap.hasDiscoveryWarning)
        XCTAssertFalse(snap.hasWarning)
    }

    func testCacheExpiryAndQuotaResetBoundaryAndSourceLabels() async throws {
        var currentTime = Date(timeIntervalSince1970: 1_800_000_000)
        let counter = TestCounter()
        let fixture = Data(realSanitizedFixture.utf8)
        let fetcher = AntigravityCLIUsageFetcher(
            cacheTTL: 300,
            executableResolver: { URL(fileURLWithPath: "/usr/local/bin/agy") },
            commandRunner: { _, _, _ in
                await counter.increment()
                return (0, fixture, Data())
            },
            now: { currentTime }
        )

        _ = try await fetcher.fetchUsage()
        var calls = await counter.value
        XCTAssertEqual(calls, 1)

        // Within TTL: cached
        currentTime = currentTime.addingTimeInterval(299)
        _ = try await fetcher.fetchUsage()
        calls = await counter.value
        XCTAssertEqual(calls, 1)

        // Past TTL: re-fetches
        currentTime = currentTime.addingTimeInterval(2)
        _ = try await fetcher.fetchUsage()
        calls = await counter.value
        XCTAssertEqual(calls, 2)

        // Source labels match specification
        XCTAssertEqual(QuotaSource.cli.displayName, "Antigravity CLI")
        XCTAssertEqual(QuotaSource.desktop.displayName, "Antigravity Desktop")
        XCTAssertEqual(ProviderQuotaCapability.stale(reason: "offline", source: .cli).displayName, "Cached observation (CLI)")

        // Quota reset boundary emits replenishment once
        let evaluator = QuotaThresholdEvaluator()
        let r1 = Date(timeIntervalSince1970: 1_800_010_000)
        let r2 = Date(timeIntervalSince1970: 1_800_028_000)
        let depleted = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: r1.addingTimeInterval(-300),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.90, resetsAt: r1),
            source: .cli
        )
        let replenished = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: r1.addingTimeInterval(60),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.01, resetsAt: r2),
            source: .cli
        )
        _ = evaluator.evaluate(snapshot: depleted)
        let resetEvents = evaluator.evaluate(snapshot: replenished)
        XCTAssertTrue(resetEvents.contains(where: {
            if case .quotaReplenished = $0 { return true }
            return false
        }))
    }

    func testBackoffPreventsSubprocessStormsOnAuthTimeoutAndMalformedErrors() async throws {
        var currentTime = Date(timeIntervalSince1970: 1_800_000_000)

        let cases: [(Int32, String, AntigravityCLIUsageError, TimeInterval)] = [
            (1, "Error: not logged in", .authenticationUnavailable, 900),
            (1, "quota not available for your account", .accountQuotaUnavailable, 1800),
            (2, "unexpected error", .commandFailed(exitCode: 2, summary: "exit code 2"), 300)
        ]

        for (code, stderr, expected, expectedBackoff) in cases {
            let counter = TestCounter()
            let fetcher = AntigravityCLIUsageFetcher(
                executableResolver: { URL(fileURLWithPath: "/usr/local/bin/agy") },
                commandRunner: { _, _, _ in
                    await counter.increment()
                    return (code, Data(), Data(stderr.utf8))
                },
                now: { currentTime }
            )

            do { _ = try await fetcher.fetchUsage(); XCTFail("Expected \(expected)") }
            catch let err as AntigravityCLIUsageError { XCTAssertEqual(err, expected) }

            // Retry before backoff expires must not re-spawn subprocess.
            currentTime = currentTime.addingTimeInterval(60)
            do { _ = try await fetcher.fetchUsage(); XCTFail("Expected backoff error \(expected)") }
            catch let err as AntigravityCLIUsageError { XCTAssertEqual(err, expected) }
            let callsDuringBackoff = await counter.value
            XCTAssertEqual(callsDuringBackoff, 1)

            // Retry after backoff expires re-runs subprocess.
            currentTime = currentTime.addingTimeInterval(expectedBackoff)
            do { _ = try await fetcher.fetchUsage(); XCTFail("Expected \(expected)") }
            catch let err as AntigravityCLIUsageError { XCTAssertEqual(err, expected) }
            let callsAfterBackoff = await counter.value
            XCTAssertEqual(callsAfterBackoff, 2)
        }
    }

    func testCrossSourceIsolationForPacingAndReplenishment() {
        let r1 = Date(timeIntervalSince1970: 1_800_010_000)
        let r2 = Date(timeIntervalSince1970: 1_800_028_000)
        let cliSnap = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: r1.addingTimeInterval(-600),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.20, resetsAt: r1, windowDurationMins: 300),
            source: .cli
        )
        let desktopLater = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: r1.addingTimeInterval(-60),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.30, resetsAt: r1, windowDurationMins: 300),
            source: .desktop
        )
        XCTAssertNil(desktopLater.withObservedPacing(comparedTo: cliSnap).primaryBucket?.observedPacing)

        let evaluator = QuotaThresholdEvaluator()
        let cliDepleted = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: r1.addingTimeInterval(-300),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.90, resetsAt: r1),
            source: .cli
        )
        let desktopFresh = ProviderUsageSnapshot(
            providerID: .antigravity,
            updatedAt: r1.addingTimeInterval(60),
            primaryBucket: UsageBucket(identifier: "gemini-5h", label: "Gemini 5h", usedFraction: 0.01, resetsAt: r2),
            source: .desktop
        )
        _ = evaluator.evaluate(snapshot: cliDepleted)
        let crossSourceResetEvents = evaluator.evaluate(snapshot: desktopFresh)
        XCTAssertFalse(crossSourceResetEvents.contains(where: {
            if case .quotaReplenished = $0 { return true }
            return false
        }), "Different source (CLI -> Desktop) must not emit spurious replenishment alert across potentially different accounts")
    }

    func testSanitizesNonSuccessStatusTokenInDiagnostics() {
        let json = #"{"status":"SECRET_TOKEN=abc123 sk-1234567890"}"#
        XCTAssertThrowsError(try AntigravityCLIUsageParser.parse(data: Data(json.utf8))) { err in
            guard case AntigravityCLIUsageError.commandFailed(0, let summary) = err else {
                return XCTFail("Expected commandFailed, got \(err)")
            }
            XCTAssertEqual(summary, "non-success status")
            XCTAssertFalse(summary.contains("sk-"))
            XCTAssertFalse(summary.contains("SECRET_TOKEN"))
        }
    }

    @MainActor
    func testOptingOutOfCLIQuotaClearsCLISnapshotAndResetsCache() async throws {
        let cliSnapshot = try AntigravityCLIUsageParser.parse(data: Data(realSanitizedFixture.utf8))
        let spy = CancelResetSpyCLIUsageFetcher(snapshot: cliSnapshot)
        let provider = AntigravityProvider(
            processDiscoverer: StubAGProcessDiscoverer(running: false),
            usageFetcher: StubAGUsageFetcher(result: .failure(AntigravityUsageError.processNotFound)),
            cliUsageFetcher: spy,
            isCLIQuotaEnabled: { true }
        )
        let store = SessionStore(providers: [provider])
        await store.refreshQuota()
        XCTAssertEqual(store.snapshot(for: .antigravity)?.usage?.source, .cli)

        store.handleAntigravityCLIQuotaOptInChanged(enabled: false)
        XCTAssertNil(store.snapshot(for: .antigravity)?.usage)
        XCTAssertEqual(store.snapshot(for: .antigravity)?.quotaCapability, .cliOptInRequired)

        // Wait briefly for detached provider cleanup task
        try await Task.sleep(nanoseconds: 50_000_000)
        let cancelCount = await spy.cancelCount
        let resetCount = await spy.resetCount
        XCTAssertEqual(cancelCount, 1)
        XCTAssertEqual(resetCount, 1)
    }
}

private actor CancelResetSpyCLIUsageFetcher: AntigravityCLIUsageFetching {
    let snapshot: ProviderUsageSnapshot
    private(set) var cancelCount = 0
    private(set) var resetCount = 0
    init(snapshot: ProviderUsageSnapshot) { self.snapshot = snapshot }
    func fetchUsage(force: Bool) async throws -> ProviderUsageSnapshot { snapshot }
    func cancelInFlight() async { cancelCount += 1 }
    func resetCache() async { resetCount += 1 }
}

private struct StubProcessExecutor: ProcessExecuting {
    let output: String
    func execute(executablePath: String, arguments: [String]) async throws -> String { output }
}

private actor TestCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private struct StubAGProcessDiscoverer: AntigravityProcessDiscovering {
    let running: Bool
    func isAntigravityRunning() async -> Bool { running }
    func discoverProcesses() async -> [AgentProcess] { [] }
    func discoverProcessSnapshot() async throws -> (processes: [AgentProcess], tree: ProcessTree) { ([], ProcessTree(nodes: [])) }
}

private struct StubAGUsageFetcher: AntigravityUsageFetching {
    let result: Result<ProviderUsageSnapshot?, any Error>
    func fetchUsage() async throws -> ProviderUsageSnapshot? { try result.get() }
}

private struct StubAGCLIUsageFetcher: AntigravityCLIUsageFetching {
    let result: Result<ProviderUsageSnapshot, any Error>
    func fetchUsage(force: Bool) async throws -> ProviderUsageSnapshot { try result.get() }
}

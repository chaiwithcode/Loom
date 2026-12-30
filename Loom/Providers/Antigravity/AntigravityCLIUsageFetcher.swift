//
//  AntigravityCLIUsageFetcher.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Darwin
import Foundation
import os

public protocol AntigravityCLIUsageFetching: Sendable {
    func fetchUsage(force: Bool) async throws -> ProviderUsageSnapshot
    func cancelInFlight() async
    func resetCache() async
}

extension AntigravityCLIUsageFetching {
    public func fetchUsage() async throws -> ProviderUsageSnapshot {
        try await fetchUsage(force: false)
    }

    public func cancelInFlight() async {}
    public func resetCache() async {}
}

/// Runs `agy usage --json` non-interactively with explicit executable URLs, bounded timeout,
/// cancellation reaping, single-flight deduplication, and conservative 5-minute caching.
public actor AntigravityCLIUsageFetcher: AntigravityCLIUsageFetching {
    public static let defaultCacheTTL: TimeInterval = 300 // 5 minutes
    public static let defaultTimeoutSeconds: TimeInterval = 10.0
    public static let maxResponseBytes: Int = 1024 * 1024 // 1 MB

    private let cacheTTL: TimeInterval
    private let timeoutSeconds: TimeInterval
    private let executableResolver: @Sendable () -> URL?
    private let commandRunner: @Sendable (URL, [String], TimeInterval) async throws -> (exitCode: Int32, stdout: Data, stderr: Data)
    private let nowProvider: @Sendable () -> Date

    private var cachedSnapshot: ProviderUsageSnapshot?
    private var cachedAt: Date?
    private var inFlightTask: Task<ProviderUsageSnapshot, any Error>?
    private var backoffUntil: Date?
    private var backoffError: AntigravityCLIUsageError?

    public static func backoffDuration(for error: AntigravityCLIUsageError) -> TimeInterval? {
        switch error {
        case .cliUnsupported:
            return 3600 // 1 hour
        case .accountQuotaUnavailable:
            return 1800 // 30 minutes
        case .authenticationUnavailable:
            return 900 // 15 minutes
        case .timeout, .invalidResponse, .commandFailed:
            return 300 // 5 minutes
        case .cliNotFound:
            return nil // Cheap local filesystem check
        }
    }

    public func cancelInFlight() {
        inFlightTask?.cancel()
        inFlightTask = nil
    }

    public func resetCache() {
        cachedSnapshot = nil
        cachedAt = nil
        backoffUntil = nil
        backoffError = nil
    }

    public init(
        cacheTTL: TimeInterval = AntigravityCLIUsageFetcher.defaultCacheTTL,
        timeoutSeconds: TimeInterval = AntigravityCLIUsageFetcher.defaultTimeoutSeconds,
        executableResolver: @escaping @Sendable () -> URL? = { AntigravityCLIUsageFetcher.resolveExecutableURL() },
        commandRunner: (@Sendable (URL, [String], TimeInterval) async throws -> (exitCode: Int32, stdout: Data, stderr: Data))? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cacheTTL = cacheTTL
        self.timeoutSeconds = timeoutSeconds
        self.executableResolver = executableResolver
        self.commandRunner = commandRunner ?? { url, args, timeout in
            try await AntigravityCLIUsageFetcher.runProcess(executableURL: url, arguments: args, timeoutSeconds: timeout)
        }
        self.nowProvider = now
    }

    public func fetchUsage(force: Bool = false) async throws -> ProviderUsageSnapshot {
        try Task.checkCancellation()

        let now = nowProvider()

        if !force {
            if let backoffUntil, let backoffError, now < backoffUntil {
                throw backoffError
            }
            if let cachedSnapshot, let cachedAt, now.timeIntervalSince(cachedAt) < cacheTTL {
                return cachedSnapshot
            }
        }

        if let existingTask = inFlightTask {
            return try await existingTask.value
        }

        guard let executableURL = executableResolver() else {
            throw AntigravityCLIUsageError.cliNotFound
        }

        let runner = self.commandRunner
        let timeout = self.timeoutSeconds
        let nowFn = self.nowProvider

        let task = Task<ProviderUsageSnapshot, any Error> {
            let result = try await withThrowingTaskGroup(of: (exitCode: Int32, stdout: Data, stderr: Data).self) { group in
                group.addTask {
                    try Task.checkCancellation()
                    return try await runner(executableURL, ["usage", "--json"], timeout)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(0.05, timeout) * 1_000_000_000))
                    throw AntigravityCLIUsageError.timeout
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
            try Task.checkCancellation()
            guard result.exitCode == 0 else {
                let stderrText = String(data: result.stderr, encoding: .utf8) ?? ""
                let stdoutText = String(data: result.stdout, encoding: .utf8) ?? ""
                throw AntigravityCLIUsageParser.classifyFailure(
                    exitCode: result.exitCode,
                    stderr: stderrText,
                    stdout: stdoutText
                )
            }
            return try AntigravityCLIUsageParser.parse(data: result.stdout, observedAt: nowFn())
        }

        inFlightTask = task
        do {
            let snapshot = try await task.value
            if inFlightTask == task { inFlightTask = nil }
            try Task.checkCancellation()
            cachedSnapshot = snapshot
            cachedAt = nowProvider()
            backoffUntil = nil
            backoffError = nil
            return snapshot
        } catch let err as AntigravityCLIUsageError {
            if inFlightTask == task { inFlightTask = nil }
            if let duration = Self.backoffDuration(for: err) {
                backoffUntil = nowProvider().addingTimeInterval(duration)
                backoffError = err
            }
            throw err
        } catch {
            if inFlightTask == task { inFlightTask = nil }
            throw error
        }
    }

    /// Resolves `agy` using explicit absolute URLs first (handles GUI app minimal PATH).
    public static func resolveExecutableURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        let home = fileManager.homeDirectoryForCurrentUser.path
        var candidates: [String] = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]

        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append("\(dir)/agy")
            }
        }

        var seen = Set<String>()
        for path in candidates where seen.insert(path).inserted {
            if fileManager.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// Executes `executableURL` directly with explicit arguments (no shell), stdin closed,
    /// bounded response size, cancellation propagation, and hard timeout reaping.
    public static func runProcess(
        executableURL: URL,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async throws -> (exitCode: Int32, stdout: Data, stderr: Data) {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading

        let controller = SubprocessController()
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let stderrData = OSAllocatedUnfairLock(initialState: Data())

        do {
            return try await withThrowingTaskGroup(of: (Int32, Data, Data).self) { group in
                group.addTask {
                    try await withTaskCancellationHandler {
                        try Task.checkCancellation()

                        let stderrFd = stderrHandle.fileDescriptor
                        let stderrTask = Task.detached(priority: .utility) { () -> Data in
                            defer { try? stderrHandle.close() }
                            var buf = [UInt8](repeating: 0, count: 4096)
                            var collected = Data()
                            while true {
                                let n = Darwin.read(stderrFd, &buf, buf.count)
                                if n <= 0 { break }
                                if collected.count < 64 * 1024 {
                                    collected.append(contentsOf: buf.prefix(min(n, 64 * 1024 - collected.count)))
                                }
                            }
                            return collected
                        }

                        try controller.launch(process: process)

                        defer {
                            controller.terminateAndReap()
                            try? stdoutHandle.close()
                        }

                        var accumulated = Data()
                        while true {
                            try Task.checkCancellation()
                            guard let chunk = try stdoutHandle.read(upToCount: 4096), !chunk.isEmpty else {
                                try Task.checkCancellation()
                                if controller.isTerminatedOrCancelled {
                                    throw CancellationError()
                                }
                                break
                            }
                            accumulated.append(chunk)
                            if accumulated.count > maxResponseBytes {
                                throw AntigravityCLIUsageError.invalidResponse("output exceeded \(maxResponseBytes) bytes")
                            }
                        }

                        if process.isRunning {
                            process.waitUntilExit()
                        }
                        let capturedStderr = await stderrTask.value
                        stderrData.withLock { $0 = capturedStderr }
                        return (process.terminationStatus, accumulated, capturedStderr)
                    } onCancel: {
                        controller.terminateAndReap()
                    }
                }

                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(0.1, timeoutSeconds) * 1_000_000_000))
                    timedOut.withLock { $0 = true }
                    controller.terminateAndReap()
                    throw AntigravityCLIUsageError.timeout
                }

                let result = try await group.next()!
                group.cancelAll()
                return result
            }
        } catch is CancellationError {
            if timedOut.withLock({ $0 }) {
                throw AntigravityCLIUsageError.timeout
            }
            throw CancellationError()
        }
    }
}

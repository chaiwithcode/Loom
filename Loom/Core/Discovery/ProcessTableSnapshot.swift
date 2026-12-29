//
//  ProcessTableSnapshot.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

/// Immutable point-in-time snapshot of running processes shared across discovery providers
/// so each refresh cycle performs at most one process table scan.
public struct ProcessTableSnapshot: Sendable {
    public let timestamp: Date
    public let monitoredProcesses: [pid_t: MonitoredProcess]
    public let nodes: [ProcessNode]
    public let tree: ProcessTree

    public init(
        timestamp: Date = Date(),
        monitoredProcesses: [pid_t: MonitoredProcess],
        nodes: [ProcessNode]
    ) {
        self.timestamp = timestamp
        self.monitoredProcesses = monitoredProcesses
        self.nodes = nodes
        self.tree = ProcessTree(nodes: nodes)
    }

    public static func from(monitoredProcesses: [pid_t: MonitoredProcess], timestamp: Date = Date()) -> ProcessTableSnapshot {
        let nodes = monitoredProcesses.values
            .sorted { $0.pid < $1.pid }
            .map { proc in
                let command = proc.commandLine ?? (proc.executablePath.isEmpty ? proc.name : proc.executablePath)
                let executable = proc.executablePath.isEmpty ? proc.name : proc.executablePath
                return ProcessNode(
                    pid: proc.pid,
                    parentPID: proc.ppid,
                    command: command,
                    executable: executable,
                    startedAt: proc.startedAt
                )
            }
        return ProcessTableSnapshot(
            timestamp: timestamp,
            monitoredProcesses: monitoredProcesses,
            nodes: nodes
        )
    }

    public static func from(psOutput: String, timestamp: Date = Date()) -> ProcessTableSnapshot {
        let nodes = ProcessTree.parsePsOutput(psOutput)
        var monitored: [pid_t: MonitoredProcess] = [:]
        monitored.reserveCapacity(nodes.count)
        for node in nodes {
            let name = URL(fileURLWithPath: node.executable).lastPathComponent
            monitored[node.pid] = MonitoredProcess(
                pid: node.pid,
                ppid: node.parentPID ?? 0,
                name: name.isEmpty ? node.executable : name,
                executablePath: node.executable,
                cwd: nil,
                startedAt: node.startedAt,
                commandLine: node.command
            )
        }
        return ProcessTableSnapshot(
            timestamp: timestamp,
            monitoredProcesses: monitored,
            nodes: nodes
        )
    }
}

public protocol ProcessSnapshotProviding: Sendable {
    func snapshot(forceRefresh: Bool) async throws -> ProcessTableSnapshot
}

extension ProcessSnapshotProviding {
    public func snapshot() async throws -> ProcessTableSnapshot {
        try await snapshot(forceRefresh: false)
    }
}

/// Coalesces concurrent and back-to-back process table scans within a short TTL.
/// Prefers libproc (`proc_listallpids` + `KERN_PROCARGS2` for candidates and ancestors),
/// falling back at most once to `/bin/ps` with `LC_ALL=C` when libproc returns empty.
public actor SharedProcessSnapshotCache: ProcessSnapshotProviding {
    public static let shared = SharedProcessSnapshotCache()

    private let cacheTTL: TimeInterval
    private let loader: @Sendable () async throws -> ProcessTableSnapshot
    private var cachedSnapshot: ProcessTableSnapshot?
    private var inFlightTask: Task<ProcessTableSnapshot, Error>?

    public init(
        cacheTTL: TimeInterval = 1.5,
        loader: (@Sendable () async throws -> ProcessTableSnapshot)? = nil
    ) {
        self.cacheTTL = cacheTTL
        self.loader = loader ?? Self.defaultSystemSnapshotLoader
    }

    public func snapshot(forceRefresh: Bool = false) async throws -> ProcessTableSnapshot {
        if !forceRefresh,
           let cached = cachedSnapshot,
           Date().timeIntervalSince(cached.timestamp) < cacheTTL {
            return cached
        }

        if let existingTask = inFlightTask {
            return try await existingTask.value
        }

        let task = Task<ProcessTableSnapshot, Error> { [loader] in
            try await loader()
        }

        inFlightTask = task
        do {
            let result = try await task.value
            cachedSnapshot = result
            inFlightTask = nil
            return result
        } catch {
            inFlightTask = nil
            throw error
        }
    }

    public static let defaultSystemSnapshotLoader: @Sendable () async throws -> ProcessTableSnapshot = {
        let monitored = ProcessTreeScanner().scanProcessTable()
        if !monitored.isEmpty {
            return ProcessTableSnapshot.from(monitoredProcesses: monitored)
        }

        // Single /bin/ps fallback with LC_ALL=C when libproc yields no entries
        let psOutput = try await DefaultProcessExecutor().execute(
            executablePath: "/bin/ps",
            arguments: ["-ax", "-o", "pid=,ppid=,lstart=,command="]
        )
        return ProcessTableSnapshot.from(psOutput: psOutput)
    }
}

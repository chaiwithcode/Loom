//
//  DefaultCodexProcessDiscoverer.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

public protocol ProcessExecuting: Sendable {
    func execute(executablePath: String, arguments: [String]) async throws -> String
}

public final class DefaultProcessExecutor: ProcessExecuting, Sendable {
    public init() {}

    public func execute(executablePath: String, arguments: [String]) async throws -> String {
        return try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, new in new }

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            try process.run()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let output = String(data: data, encoding: .utf8) else {
                return ""
            }
            return output
        }.value
    }
}

public final class DefaultCodexProcessDiscoverer: CodexProcessDiscovering, Sendable {
    private let executor: any ProcessExecuting
    private let snapshotCache: any ProcessSnapshotProviding
    private let psPath: String
    private let lsofPath: String

    public init(
        executor: any ProcessExecuting = DefaultProcessExecutor(),
        snapshotCache: any ProcessSnapshotProviding = SharedProcessSnapshotCache.shared,
        psPath: String = "/bin/ps",
        lsofPath: String = "/usr/sbin/lsof"
    ) {
        self.executor = executor
        self.snapshotCache = snapshotCache
        self.psPath = psPath
        self.lsofPath = lsofPath
    }

    public func discoverProcesses() async throws -> (processes: [AgentProcess], processTree: ProcessTree) {
        let useSharedSnapshot = (executor is DefaultProcessExecutor) && psPath == "/bin/ps"
        let snapshot: ProcessTableSnapshot
        if useSharedSnapshot {
            snapshot = try await snapshotCache.snapshot()
        } else {
            // Injected executor path (unit tests)
            let psOutput = try await executor.execute(
                executablePath: psPath,
                arguments: ["-ax", "-o", "pid=,ppid=,lstart=,command="]
            )
            snapshot = ProcessTableSnapshot.from(psOutput: psOutput)
        }

        let tree = snapshot.tree
        var matchedProcesses: [AgentProcess] = []

        for node in snapshot.nodes {
            guard CodexParser.isCodexCommand(node.command) else {
                continue
            }

            // Prefer PROC_PIDVNODEPATHINFO cwd from shared snapshot; fall back to lsof only if absent.
            var cwd: URL? = snapshot.monitoredProcesses[node.pid]?.cwd.flatMap {
                WorkspaceKey.normalize($0, excludingHome: false).map { URL(fileURLWithPath: $0) }
            }
            if cwd == nil && (!useSharedSnapshot || !(executor is DefaultProcessExecutor)) {
                if let lsofOutput = try? await executor.execute(
                    executablePath: lsofPath,
                    arguments: ["-a", "-p", "\(node.pid)", "-d", "cwd", "-Fn"]
                ) {
                    cwd = CodexParser.parseLsofCwdOutput(lsofOutput)
                }
            } else if cwd == nil {
                cwd = ProcessTreeScanner.resolveCWD(for: node.pid).flatMap {
                    WorkspaceKey.normalize($0, excludingHome: false).map { URL(fileURLWithPath: $0) }
                }
            }

            let hostApp = tree.resolveHostApp(for: node.pid)
            let sessionToken = ProcessTree.extractSessionIDToken(from: node.command)

            matchedProcesses.append(AgentProcess(
                pid: node.pid,
                parentPID: node.parentPID,
                executable: node.executable,
                commandLine: node.command,
                workingDirectory: cwd,
                startedAt: node.startedAt,
                provider: .codex,
                hostApp: hostApp,
                sessionIDToken: sessionToken
            ))
        }

        return (processes: matchedProcesses, processTree: tree)
    }

    public func findRunningProcesses() async throws -> [CodexProcessInfo] {
        let (processes, _) = try await discoverProcesses()
        return processes.map {
            CodexProcessInfo(
                pid: $0.pid,
                command: $0.commandLine,
                workingDirectory: $0.workingDirectory,
                startedAt: $0.startedAt
            )
        }
    }
}

//
//  DefaultAntigravityProcessDiscoverer.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

public final class DefaultAntigravityProcessDiscoverer: AntigravityProcessDiscovering, Sendable {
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

    public func isAntigravityRunning() async -> Bool {
        if (executor is DefaultProcessExecutor) && psPath == "/bin/ps" {
            guard let snapshot = try? await snapshotCache.snapshot() else { return false }
            return snapshot.nodes.contains { AntigravityParser.isAntigravityProcessCommand($0.command) }
        }

        let psOutput: String
        do {
            psOutput = try await executor.execute(
                executablePath: psPath,
                arguments: ["-ax", "-o", "command="]
            )
        } catch {
            return false
        }

        let lines = psOutput.components(separatedBy: .newlines)
        for line in lines {
            if AntigravityParser.isAntigravityProcessCommand(line) {
                return true
            }
        }

        return false
    }

    public func discoverProcesses() async -> [AgentProcess] {
        (try? await discoverProcessSnapshot().processes) ?? []
    }

    public func discoverProcessSnapshot() async throws -> (processes: [AgentProcess], tree: ProcessTree) {
        let useSharedSnapshot = (executor is DefaultProcessExecutor) && psPath == "/bin/ps"
        let snapshot: ProcessTableSnapshot
        if useSharedSnapshot {
            snapshot = try await snapshotCache.snapshot()
        } else {
            let psOutput = try await executor.execute(
                executablePath: psPath,
                arguments: ["-ax", "-o", "pid=,ppid=,lstart=,command="]
            )
            snapshot = ProcessTableSnapshot.from(psOutput: psOutput)
        }

        let tree = snapshot.tree
        var antigravityProcesses: [AgentProcess] = []
        for node in snapshot.nodes {
            if AntigravityParser.isAntigravityProcessCommand(node.command) {
                let hostApp = tree.resolveHostApp(for: node.pid) ?? .antigravity
                let sessionToken = ProcessTree.extractSessionIDToken(from: node.command)

                var cwd: URL? = snapshot.monitoredProcesses[node.pid]?.cwd.flatMap {
                    WorkspaceKey.normalize($0, excludingHome: false).map { URL(fileURLWithPath: $0) }
                }
                if cwd == nil && !useSharedSnapshot {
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
                if cwd == nil {
                    cwd = CodexParser.extractWorkspaceDirectory(from: node.command)
                }

                antigravityProcesses.append(AgentProcess(
                    pid: node.pid,
                    parentPID: node.parentPID,
                    executable: node.executable,
                    commandLine: node.command,
                    workingDirectory: cwd,
                    startedAt: node.startedAt,
                    provider: .antigravity,
                    hostApp: hostApp,
                    sessionIDToken: sessionToken
                ))
            }
        }

        return (processes: antigravityProcesses, tree: tree)
    }
}

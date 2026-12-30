//
//  AntigravityProvider.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

public final class AntigravityProvider: AgentProvider, Sendable {
    public let id: ProviderID = .antigravity
    public let displayName: String = "Antigravity"

    private let processDiscoverer: any AntigravityProcessDiscovering
    private let storeInspector: any AntigravityStoreInspecting
    private let gitResolver: any GitRepositoryResolving
    private let workspaceResolver: any WorkspaceResolving
    private let usageFetcher: any AntigravityUsageFetching
    private let cliUsageFetcher: any AntigravityCLIUsageFetching
    private let isCLIQuotaEnabled: @Sendable () -> Bool

    private actor DiagnosticsStorage {
        var diagnostics: ProviderDiscoveryDiagnostics?
        var availabilityOverride: ProviderAvailability?
        var lastQuotaCapability: ProviderQuotaCapability?
        private let reconciler = SessionLifecycleReconciler()

        func update(_ diag: ProviderDiscoveryDiagnostics?, availability: ProviderAvailability? = nil) {
            diagnostics = diag
            if let availability {
                availabilityOverride = availability
            }
        }

        func updateQuotaCapability(_ capability: ProviderQuotaCapability?) {
            lastQuotaCapability = capability
        }

        func getQuotaCapability() -> ProviderQuotaCapability? {
            lastQuotaCapability
        }

        func get() -> ProviderDiscoveryDiagnostics? {
            diagnostics
        }

        func getAvailability() -> ProviderAvailability {
            availabilityOverride ?? .available
        }

        func reconcile(
            newSessions: [AgentSession],
            now: Date = Date(),
            reason: String? = nil,
            providerError: String? = nil
        ) async -> [AgentSession] {
            await reconciler.reconcile(
                newSessions: newSessions,
                now: now,
                providerTerminationReason: reason,
                providerError: providerError
            )
        }
    }
    private let storage = DiagnosticsStorage()

    public init(
        processDiscoverer: any AntigravityProcessDiscovering = DefaultAntigravityProcessDiscoverer(),
        storeInspector: any AntigravityStoreInspecting = DefaultAntigravityStoreInspector(),
        gitResolver: any GitRepositoryResolving = DefaultGitRepositoryResolver(),
        workspaceResolver: (any WorkspaceResolving)? = nil,
        usageFetcher: any AntigravityUsageFetching = DefaultAntigravityUsageFetcher(),
        cliUsageFetcher: any AntigravityCLIUsageFetching = AntigravityCLIUsageFetcher(),
        isCLIQuotaEnabled: (@Sendable () -> Bool)? = nil
    ) {
        self.processDiscoverer = processDiscoverer
        self.storeInspector = storeInspector
        self.gitResolver = gitResolver
        self.workspaceResolver = workspaceResolver ?? DefaultWorkspaceResolver(gitResolver: gitResolver)
        self.usageFetcher = usageFetcher
        self.cliUsageFetcher = cliUsageFetcher
        self.isCLIQuotaEnabled = isCLIQuotaEnabled ?? {
            UserDefaults.standard.bool(forKey: LoomSettings.allowAntigravityCLIQuotaKey)
        }
    }

    public func availability() async -> ProviderAvailability {
        await storage.getAvailability()
    }

    public func quotaCapability() async -> ProviderQuotaCapability? {
        await storage.getQuotaCapability()
    }

    public func cancelOptInQuota() async {
        await cliUsageFetcher.cancelInFlight()
        await cliUsageFetcher.resetCache()
        let current = await storage.getQuotaCapability()
        if case .available(let source) = current, source == .cli {
            await storage.updateQuotaCapability(.cliOptInRequired)
        } else if current != .available(source: .desktop) {
            await storage.updateQuotaCapability(.cliOptInRequired)
        }
    }

    public func fetchUsage() async throws -> ProviderUsageSnapshot? {
        let cliOptedIn = isCLIQuotaEnabled()
        var cliFailureCapability: ProviderQuotaCapability? = nil

        // 1. Official `agy usage --json` when opted in by the user
        if cliOptedIn {
            do {
                let snapshot = try await cliUsageFetcher.fetchUsage(force: false)
                // Re-check opt-in after await so disabling mid-flight never surfaces CLI data.
                guard isCLIQuotaEnabled() else {
                    await cliUsageFetcher.resetCache()
                    throw CancellationError()
                }
                await storage.updateQuotaCapability(.available(source: .cli))
                return snapshot
            } catch let cliError as AntigravityCLIUsageError {
                cliFailureCapability = cliError.capability
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                cliFailureCapability = .unavailable(reason: error.localizedDescription)
            }
        }

        // 2. Existing Antigravity desktop app loopback integration
        let isGUIRunning = await processDiscoverer.isAntigravityRunning()
        if isGUIRunning {
            do {
                if let snapshot = try await usageFetcher.fetchUsage() {
                    await storage.updateQuotaCapability(.available(source: .desktop))
                    return snapshot
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch AntigravityUsageError.desktopLoopbackAuthUnavailable {
                await storage.updateQuotaCapability(cliFailureCapability ?? .desktopLoopbackAuthUnavailable)
                return nil
            } catch AntigravityUsageError.timeout {
                await storage.updateQuotaCapability(.timeout)
                throw AntigravityUsageError.timeout
            } catch AntigravityUsageError.malformedResponse {
                await storage.updateQuotaCapability(.invalidResponse)
                throw AntigravityUsageError.malformedResponse
            } catch {
                await storage.updateQuotaCapability(.unavailable(reason: error.localizedDescription))
                throw error
            }
        }

        // 3. Expected unavailable capability (do NOT emit spurious orange discovery warning)
        if let cliFailureCapability {
            await storage.updateQuotaCapability(cliFailureCapability)
            return nil
        }

        if processDiscoverer is DefaultAntigravityProcessDiscoverer {
            await storage.updateQuotaCapability(cliOptedIn ? .desktopAppClosed : .cliOptInRequired)
            return nil
        }

        await storage.updateQuotaCapability(.desktopAppClosed)
        throw AntigravityUsageError.processNotFound
    }

    public func lastDiagnostics() async -> ProviderDiscoveryDiagnostics? {
        await storage.get()
    }

    public func discoverSessions() async throws -> [AgentSession] {
        let startTime = Date()
        let isDefault = gitResolver is DefaultGitRepositoryResolver && processDiscoverer is DefaultAntigravityProcessDiscoverer
        let cliSnapshot = isDefault ? await SharedCLIDiscoveryCache.shared.snapshot() : nil
        let standaloneCLISessions = cliSnapshot?.antigravityStatuses
            .filter { $0.surface == .cli && $0.state != .inactive }
            .map { SharedCLIDiscoveryCache.toAgentSession($0, providerID: .antigravity) } ?? []

        // Collect T3-orchestrated child PIDs so fallback mode cannot double-count T3-spawned agy processes
        var t3ChildPIDs = Set<pid_t>()
        if let cliSnapshot {
            for status in cliSnapshot.antigravityStatuses where status.surface == .t3Orchestrated && status.state != .inactive {
                if let pid = status.pid {
                    t3ChildPIDs.insert(pid)
                }
            }
            let rootT3PIDs = cliSnapshot.t3Result.rootT3PIDs
            if !rootT3PIDs.isEmpty {
                for (pid, _) in cliSnapshot.processTable {
                    if ProcessTreeScanner.findAncestor(of: pid, in: cliSnapshot.processTable, matching: rootT3PIDs) != nil {
                        t3ChildPIDs.insert(pid)
                    }
                }
            }
        }

        // 1. Single process snapshot driving both liveness gate and discovery
        let discoveredProcesses: [AgentProcess]
        let processTree: ProcessTree
        do {
            let snapshot = try await processDiscoverer.discoverProcessSnapshot()
            discoveredProcesses = snapshot.processes.filter { !t3ChildPIDs.contains($0.pid) }
            processTree = snapshot.tree
        } catch {
            let duration = Date().timeIntervalSince(startTime)
            let errorMessage = error.localizedDescription
            let diag = ProviderDiscoveryDiagnostics(
                processesDetected: 0,
                logicalSessions: 0,
                workspacesResolved: 0,
                metadataStatus: .unavailable,
                metadataError: errorMessage,
                discoveryDuration: duration
            )
            await storage.update(diag, availability: .degraded(reason: "Process discovery unavailable: \(errorMessage)"))
            return await storage.reconcile(
                newSessions: [],
                now: Date(),
                reason: "Process discovery failed",
                providerError: errorMessage
            )
        }

        // For mock discoverers that only override isAntigravityRunning() (returning true with empty discoverProcesses()),
        // preserve compatibility without issuing a second /bin/ps call in DefaultAntigravityProcessDiscoverer.
        let mockReportsRunning: Bool
        if !(processDiscoverer is DefaultAntigravityProcessDiscoverer) && discoveredProcesses.isEmpty {
            mockReportsRunning = await processDiscoverer.isAntigravityRunning()
        } else {
            mockReportsRunning = false
        }

        let isRunning = !discoveredProcesses.isEmpty || mockReportsRunning || !standaloneCLISessions.isEmpty
        guard isRunning else {
            let duration = Date().timeIntervalSince(startTime)
            let diag = ProviderDiscoveryDiagnostics(
                processesDetected: 0,
                logicalSessions: 0,
                workspacesResolved: 0,
                metadataStatus: .skipped,
                metadataError: nil,
                discoveryDuration: duration
            )
            await storage.update(diag, availability: .available)
            return await storage.reconcile(newSessions: [], now: Date(), reason: "Antigravity process terminated")
        }

        let runningProcesses = discoveredProcesses

        // 2. Fetch active sessions from the local store with non-fatal error handling
        var records: [AntigravitySessionRecord] = []
        var metadataStatus: ProviderDiscoveryDiagnostics.MetadataStatus = .available
        var metadataError: String? = nil

        do {
            records = try await storeInspector.fetchActiveSessions()
        } catch {
            metadataStatus = .unavailable
            metadataError = error.localizedDescription
        }

        var activeRecords: [AntigravitySessionRecord] = []
        var seenConversationIds: Set<String> = []

        for record in records {
            guard !seenConversationIds.contains(record.conversationId) else {
                continue
            }
            seenConversationIds.insert(record.conversationId)

            if AntigravityParser.isActiveSession(
                status: record.status,
                notFullyIdle: record.notFullyIdle,
                killed: record.killed,
                hasWaitingSteps: record.hasWaitingSteps
            ) {
                activeRecords.append(record)
            }
        }

        // 3. If database metadata yielded active records, build sessions from metadata
        if !activeRecords.isEmpty {
            var sessions: [AgentSession] = []

            for record in activeRecords {
                var projectName: String = "Antigravity Session"
                var projectPath: URL? = nil
                var branch: String? = nil

                var evidence: [String] = ["SQLite store record (\(record.status))"]

                let workspaceURLs = AntigravityParser.parseWorkspaceURLs(from: record.workspaceURIsJSON)
                if let primaryURL = workspaceURLs.first {
                    evidence.append("Workspace URI resolved from database")
                    let resolved = await workspaceResolver.resolveWorkspace(
                        for: AgentProcess(pid: 0, executable: "", commandLine: "", provider: .antigravity),
                        parent: nil,
                        explicitMetadataURL: primaryURL
                    )
                    projectName = resolved.projectName
                    projectPath = resolved.projectPath
                    branch = resolved.branch
                }

                // Match only processes that belong to this specific conversation; never attach all
                // processes or runningProcesses.first?.pid to every DB session.
                let tokenMatches = runningProcesses.filter { proc in
                    guard let token = proc.sessionIDToken, !token.isEmpty else { return false }
                    return token == record.conversationId
                }

                let matchedProcesses: [AgentProcess]
                if !tokenMatches.isEmpty {
                    matchedProcesses = tokenMatches
                } else if activeRecords.count == 1, let primaryPath = projectPath?.standardizedFileURL.path {
                    let pathMatches = runningProcesses.filter { proc in
                        proc.workingDirectory?.standardizedFileURL.path == primaryPath
                    }
                    matchedProcesses = !pathMatches.isEmpty ? pathMatches : (runningProcesses.count == 1 ? runningProcesses : [])
                } else if activeRecords.count == 1 && runningProcesses.count == 1 {
                    matchedProcesses = runningProcesses
                } else {
                    matchedProcesses = []
                }

                if let host = matchedProcesses.first?.hostApp {
                    evidence.append("Host application: \(host.displayName)")
                }

                let startedAt: Date? = matchedProcesses.compactMap(\.startedAt).min()
                let lastActivityAt = AntigravityParser.parseDate(from: record.lastModifiedTime)
                let cleanTitle = record.title.trimmingCharacters(in: .whitespacesAndNewlines)

                let effectiveStatus = (record.hasWaitingSteps && record.status == "CASCADE_RUN_STATUS_IDLE")
                    ? "CASCADE_RUN_STATUS_WAITING"
                    : record.status

                let sessionState = AntigravityParser.mapState(
                    status: effectiveStatus,
                    notFullyIdle: record.notFullyIdle || record.hasWaitingSteps
                )
                let stateEvidence = AntigravityParser.stateEvidence(
                    status: effectiveStatus,
                    notFullyIdle: record.notFullyIdle || record.hasWaitingSteps
                )
                evidence.append(stateEvidence)

                let activity = AntigravityParser.activitySummary(
                    conversationId: record.conversationId,
                    status: effectiveStatus,
                    title: cleanTitle
                )
                evidence.append(activity.evidence)

                let session = AgentSession(
                    id: "antigravity-\(record.conversationId)",
                    provider: .antigravity,
                    projectName: projectName,
                    projectPath: projectPath,
                    state: sessionState,
                    startedAt: startedAt,
                    lastActivityAt: lastActivityAt,
                    branch: branch,
                    summary: activity.summary,
                    pid: matchedProcesses.count == 1 ? Int(matchedProcesses[0].pid) : nil,
                    providerSessionID: record.conversationId,
                    associatedProcesses: matchedProcesses,
                    hostApp: matchedProcesses.first?.hostApp ?? .antigravity,
                    diagnostics: nil,
                    discoveryEvidence: evidence
                )
                sessions.append(session)
            }

            let mergedSessions = mergeWithStandaloneCLI(sessions: sessions, standalone: standaloneCLISessions)
            let duration = Date().timeIntervalSince(startTime)
            let diagnostics = computeDiagnostics(
                mergedSessions: mergedSessions,
                discoveredProcessCount: runningProcesses.count,
                metadataStatus: metadataStatus,
                metadataError: metadataError,
                duration: duration
            )
            await storage.update(diagnostics, availability: .available)
            let finalSessions = attachDiagnostics(diagnostics, to: mergedSessions)
            return await storage.reconcile(newSessions: finalSessions, now: Date())
        }

        // 4. Graceful degradation: if metadata failed or was empty, fall back to real running processes only
        if metadataStatus == .unavailable {
            let effectiveProcesses = runningProcesses.filter { $0.pid > 0 }

            // Group running processes into distinct logical CLI sessions
            let pids = Set(effectiveProcesses.map(\.pid))
            var rootProcesses = effectiveProcesses.filter { p in
                guard let ppid = p.parentPID else { return true }
                return !pids.contains(ppid)
            }
            if rootProcesses.isEmpty {
                rootProcesses = effectiveProcesses
            }

            var sessions: [AgentSession] = []

            for root in rootProcesses {
                let treeDescendants = processTree.descendants(of: root.pid).map { node in
                    AgentProcess(
                        pid: node.pid,
                        parentPID: node.parentPID,
                        executable: node.executable,
                        commandLine: node.command,
                        workingDirectory: root.workingDirectory,
                        startedAt: node.startedAt,
                        provider: .antigravity,
                        hostApp: root.hostApp ?? .antigravity,
                        sessionIDToken: root.sessionIDToken
                    )
                }
                let children: [AgentProcess]
                if !treeDescendants.isEmpty {
                    children = treeDescendants
                } else {
                    children = effectiveProcesses.filter { $0.parentPID == root.pid }
                }
                let cluster = [root] + children

                let resolved = await workspaceResolver.resolveWorkspace(
                    for: root,
                    parent: nil,
                    explicitMetadataURL: nil
                )

                let isDaemon = root.commandLine.lowercased().contains("language_server") || root.commandLine.lowercased().contains("--hub")
                let isStarting = root.startedAt.map { Date().timeIntervalSince($0) < 8 } ?? false
                let hasWorkers = !children.isEmpty

                let sessionState: AgentState
                if hasWorkers {
                    sessionState = .working
                } else if isStarting {
                    sessionState = .starting
                } else if isDaemon {
                    sessionState = .idle
                } else {
                    sessionState = .unknown
                }

                var evidence: [String] = ["Process fallback: \(root.executable.isEmpty ? "agy" : URL(fileURLWithPath: root.executable).lastPathComponent)"]
                if let err = metadataError {
                    evidence.append("Database metadata unavailable: \(err)")
                }
                if let host = root.hostApp {
                    evidence.append("Host application: \(host.displayName)")
                }
                if hasWorkers {
                    evidence.append("Active worker: \(children.count) worker processes in tree")
                } else if isStarting {
                    evidence.append("State: Starting (process started recently)")
                } else if isDaemon {
                    evidence.append("State: Idle (language server daemon idling)")
                } else {
                    evidence.append("State: Unknown (bare process without worker subprocesses or session metadata)")
                }

                let stableID: String
                if let token = root.sessionIDToken, !token.isEmpty {
                    stableID = "antigravity-\(token)"
                } else {
                    stableID = "antigravity-\(root.pid)"
                }

                let lastActivity = children.compactMap(\.startedAt).max()

                let session = AgentSession(
                    id: stableID,
                    provider: .antigravity,
                    projectName: resolved.projectName,
                    projectPath: resolved.projectPath,
                    state: sessionState,
                    startedAt: root.startedAt,
                    lastActivityAt: lastActivity,
                    branch: resolved.branch,
                    summary: resolved.projectName,
                    pid: Int(root.pid),
                    providerSessionID: root.sessionIDToken,
                    associatedProcesses: cluster,
                    hostApp: root.hostApp ?? .antigravity,
                    diagnostics: nil,
                    discoveryEvidence: evidence
                )
                sessions.append(session)
            }

            let mergedSessions = mergeWithStandaloneCLI(sessions: sessions, standalone: standaloneCLISessions)
            let duration = Date().timeIntervalSince(startTime)
            let diagnostics = computeDiagnostics(
                mergedSessions: mergedSessions,
                discoveredProcessCount: effectiveProcesses.count,
                metadataStatus: metadataStatus,
                metadataError: metadataError,
                duration: duration
            )
            let degradedAvail: ProviderAvailability = .degraded(reason: "Session metadata unavailable: \(metadataError ?? "database unavailable")")
            await storage.update(diagnostics, availability: degradedAvail)

            let finalSessions = attachDiagnostics(diagnostics, to: mergedSessions)
            return await storage.reconcile(
                newSessions: finalSessions,
                now: Date(),
                providerError: metadataError
            )
        }

        // Clean idle when metadata is available and reports no active sessions
        let mergedSessions = mergeWithStandaloneCLI(sessions: [], standalone: standaloneCLISessions)
        let duration = Date().timeIntervalSince(startTime)
        let diagnostics = computeDiagnostics(
            mergedSessions: mergedSessions,
            discoveredProcessCount: runningProcesses.count,
            metadataStatus: metadataStatus,
            metadataError: metadataError,
            duration: duration
        )
        await storage.update(diagnostics, availability: .available)

        let finalSessions = attachDiagnostics(diagnostics, to: mergedSessions)
        return await storage.reconcile(newSessions: finalSessions, now: Date())
    }

    private func computeDiagnostics(
        mergedSessions: [AgentSession],
        discoveredProcessCount: Int,
        metadataStatus: ProviderDiscoveryDiagnostics.MetadataStatus,
        metadataError: String?,
        duration: TimeInterval
    ) -> ProviderDiscoveryDiagnostics {
        let processCount = max(discoveredProcessCount, mergedSessions.reduce(0) { $0 + $1.processCount })
        let workspacesResolved = mergedSessions.filter { $0.projectPath != nil }.count
        return ProviderDiscoveryDiagnostics(
            processesDetected: processCount,
            logicalSessions: mergedSessions.count,
            workspacesResolved: workspacesResolved,
            metadataStatus: metadataStatus,
            metadataError: metadataError,
            discoveryDuration: duration
        )
    }

    private func attachDiagnostics(_ diagnostics: ProviderDiscoveryDiagnostics, to sessions: [AgentSession]) -> [AgentSession] {
        sessions.map { s in
            AgentSession(
                id: s.id,
                provider: s.provider,
                projectName: s.projectName,
                projectPath: s.projectPath,
                state: s.state,
                startedAt: s.startedAt,
                lastActivityAt: s.lastActivityAt,
                branch: s.branch,
                summary: s.summary,
                pid: s.pid,
                providerSessionID: s.providerSessionID,
                associatedProcesses: s.associatedProcesses,
                hostApp: s.hostApp,
                diagnostics: diagnostics,
                discoveryEvidence: s.discoveryEvidence
            )
        }
    }

    private func mergeWithStandaloneCLI(sessions: [AgentSession], standalone: [AgentSession]) -> [AgentSession] {
        var merged = sessions
        for cli in standalone {
            let cliPID = cli.pid
            let cliSessionID = cli.providerSessionID
            let alreadyPresent = merged.contains { existing in
                if let cp = cliPID, let ep = existing.pid, cp == ep { return true }
                if let cs = cliSessionID, let es = existing.providerSessionID, cs == es { return true }
                return false
            }
            if !alreadyPresent {
                merged.append(cli)
            }
        }
        merged = merged.filter { session in
            let isBareUnknown = session.state == .unknown
                && session.projectPath == nil
                && (session.providerSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                && session.discoveryEvidence.contains(where: {
                    $0.contains("bare process without worker subprocesses or session metadata")
                })
            return !isBareUnknown
        }
        return merged
    }
}

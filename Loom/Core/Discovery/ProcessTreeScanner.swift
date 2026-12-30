//
//  ProcessTreeScanner.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Darwin
import Foundation

public struct MonitoredProcess: Sendable, Equatable {
    public let pid: pid_t
    public let ppid: pid_t
    public let name: String
    public let executablePath: String
    public let cwd: String?
    public let startedAt: Date?
    public let commandLine: String?

    public init(
        pid: pid_t,
        ppid: pid_t,
        name: String,
        executablePath: String,
        cwd: String?,
        startedAt: Date? = nil,
        commandLine: String? = nil
    ) {
        self.pid = pid
        self.ppid = ppid
        self.name = name
        self.executablePath = executablePath
        self.cwd = cwd
        self.startedAt = startedAt
        self.commandLine = commandLine
    }
}

public final class ProcessTreeScanner: Sendable {
    public init() {}

    public func scanProcessTable() -> [pid_t: MonitoredProcess] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [:] }

        var pids = [pid_t](repeating: 0, count: Int(count) * 2)
        var actualBytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        if actualBytes > 0 && Int(actualBytes) / MemoryLayout<pid_t>.stride >= pids.count {
            pids = [pid_t](repeating: 0, count: pids.count * 2)
            actualBytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        }
        guard actualBytes > 0 else { return [:] }
        let pidCount = min(pids.count, Int(actualBytes) / MemoryLayout<pid_t>.stride)

        struct RawEntry {
            let pid: pid_t
            let ppid: pid_t
            let name: String
            let execPath: String
            let startedAt: Date?
            let isCandidate: Bool
        }

        var rawEntries: [pid_t: RawEntry] = [:]
        rawEntries.reserveCapacity(pidCount)
        var candidatePIDs: [pid_t] = []

        for i in 0..<pidCount {
            let pid = pids[i]
            guard pid > 0 else { continue }

            // 1. Get BSD Info (PPID & Process Name)
            var bsdInfo = proc_bsdinfo()
            let bsdSize = proc_pidinfo(
                pid,
                PROC_PIDTBSDINFO,
                0,
                &bsdInfo,
                Int32(MemoryLayout<proc_bsdinfo>.stride)
            )
            guard bsdSize == MemoryLayout<proc_bsdinfo>.stride else { continue }

            let ppid = pid_t(bsdInfo.pbi_ppid)
            let name = withUnsafePointer(to: &bsdInfo.pbi_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN)) {
                    String(cString: $0)
                }
            }

            // 2. Get Executable Path
            var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            let execPath = pathLen > 0 ? String(cString: pathBuffer) : ""

            let isCandidate = Self.isCandidateProcess(name: name, execPath: execPath)
            if isCandidate {
                candidatePIDs.append(pid)
            }

            let startedAt: Date? = bsdInfo.pbi_start_tvsec > 0
                ? Date(timeIntervalSince1970: TimeInterval(bsdInfo.pbi_start_tvsec) + TimeInterval(bsdInfo.pbi_start_tvusec) / 1_000_000.0)
                : nil

            rawEntries[pid] = RawEntry(
                pid: pid,
                ppid: ppid,
                name: name,
                execPath: execPath,
                startedAt: startedAt,
                isCandidate: isCandidate
            )
        }

        // Resolve command lines ONLY for candidate processes and their ancestor chain
        var commandLinePIDs = Set<pid_t>()
        for pid in candidatePIDs {
            var current = pid
            var visited = Set<pid_t>()
            for _ in 0..<32 {
                guard visited.insert(current).inserted else { break }
                commandLinePIDs.insert(current)
                guard let entry = rawEntries[current], entry.ppid > 1 else { break }
                current = entry.ppid
            }
        }

        var table: [pid_t: MonitoredProcess] = [:]
        table.reserveCapacity(rawEntries.count)
        for (pid, entry) in rawEntries {
            let cwd = entry.isCandidate ? Self.resolveCWD(for: pid) : nil
            let commandLine = commandLinePIDs.contains(pid) ? Self.resolveCommandLine(for: pid) : nil
            table[pid] = MonitoredProcess(
                pid: pid,
                ppid: entry.ppid,
                name: entry.name,
                executablePath: entry.execPath,
                cwd: cwd,
                startedAt: entry.startedAt,
                commandLine: commandLine
            )
        }
        return table
    }

    static func isCandidateProcess(name: String, execPath: String) -> Bool {
        let lowerName = name.lowercased()
        let lowerPath = execPath.lowercased()
        let targets = ["t3", "t3code", "codex", "claude", "agy", "agy_acp_server", "antigravity", "node", "deno", "bun", "language_server"]
        return targets.contains { lowerName.contains($0) || lowerPath.contains($0) }
    }

    /// Resolves full argv via `sysctl` `KERN_PROCARGS2` without spawning `/bin/ps`.
    public static func resolveCommandLine(for pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size >= MemoryLayout<Int32>.size else {
            return nil
        }

        var buffer = [CChar](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size >= MemoryLayout<Int32>.size else {
            return nil
        }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0 else { return nil }

        var offset = MemoryLayout<Int32>.size
        // Skip exec_path C string
        while offset < size && buffer[offset] != 0 { offset += 1 }
        // Skip NUL padding bytes
        while offset < size && buffer[offset] == 0 { offset += 1 }

        var args: [String] = []
        args.reserveCapacity(Int(min(argc, 256)))
        for _ in 0..<argc {
            guard offset < size else { break }
            let start = offset
            while offset < size && buffer[offset] != 0 { offset += 1 }
            if offset > start {
                let bytes = buffer[start..<offset].map { UInt8(bitPattern: $0) }
                if let str = String(bytes: bytes, encoding: .utf8) {
                    args.append(str)
                }
            }
            offset += 1
        }

        guard !args.isEmpty else { return nil }
        return args.joined(separator: " ")
    }

    /// Lists open regular/vnode file paths for `pid` via libproc without spawning `lsof`.
    public static func openFilePaths(for pid: pid_t) -> [String] {
        let bytesNeeded = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytesNeeded > 0 else { return [] }

        let fdStride = MemoryLayout<proc_fdinfo>.stride
        let capacity = max(1, (Int(bytesNeeded) / fdStride) * 2)
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let actualBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(capacity * fdStride))
        guard actualBytes > 0 else { return [] }

        let fdCount = min(capacity, Int(actualBytes) / fdStride)
        var paths: [String] = []
        var seen = Set<String>()

        for i in 0..<fdCount {
            let fd = fds[i]
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { continue }

            var vnodeInfo = vnode_fdinfowithpath()
            let vnodeSize = proc_pidfdinfo(
                pid,
                fd.proc_fd,
                PROC_PIDFDVNODEPATHINFO,
                &vnodeInfo,
                Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
            )
            guard vnodeSize == MemoryLayout<vnode_fdinfowithpath>.stride else { continue }

            let path = withUnsafePointer(to: &vnodeInfo.pvip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            if !path.isEmpty && seen.insert(path).inserted {
                paths.append(path)
            }
        }

        return paths
    }

    public static func resolveCWD(for pid: pid_t) -> String? {
        var vnodeInfo = proc_vnodepathinfo()
        let size = proc_pidinfo(
            pid,
            PROC_PIDVNODEPATHINFO,
            0,
            &vnodeInfo,
            Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        )
        guard size == MemoryLayout<proc_vnodepathinfo>.stride else { return nil }
        return withUnsafePointer(to: &vnodeInfo.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                let str = String(cString: $0)
                return str.isEmpty ? nil : str
            }
        }
    }

    /// Walks up the PPID chain (max depth 32 with cycle guard) to check if `pid` is a descendant of `ancestorPIDs`.
    public static func findAncestor(
        of pid: pid_t,
        in table: [pid_t: MonitoredProcess],
        matching ancestorPIDs: Set<pid_t>
    ) -> pid_t? {
        var currentPID = pid
        var visited = Set<pid_t>([pid])
        for _ in 0..<32 {
            guard let proc = table[currentPID], proc.ppid > 1 else { return nil }
            if ancestorPIDs.contains(proc.ppid) {
                return proc.ppid
            }
            guard visited.insert(proc.ppid).inserted else { return nil }
            currentPID = proc.ppid
        }
        return nil
    }
}

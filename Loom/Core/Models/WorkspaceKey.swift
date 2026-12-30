//
//  WorkspaceKey.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import Foundation

/// Single source of truth for normalizing local workspace paths across discovery,
/// correlation, caching, and UI grouping.
public enum WorkspaceKey: Sendable {
    /// Normalizes a raw path string:
    /// - Trims surrounding whitespace and newlines
    /// - Expands leading `~` or `~/` relative to `homeDirectory`
    /// - Requires an absolute path (leading `/`)
    /// - Standardizes `.` / `..` / duplicate slashes and optionally resolves symlinks
    /// - Rejects `/` *after* standardization
    /// - Optionally excludes the user's home directory
    public static func normalize(
        _ rawPath: String?,
        resolveSymlinks: Bool = false,
        excludingHome: Bool = true,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        guard let rawPath else { return nil }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded: String
        if trimmed == "~" {
            expanded = homeDirectory.path
        } else if trimmed.hasPrefix("~/") {
            let relative = String(trimmed.dropFirst(2))
            expanded = homeDirectory.appendingPathComponent(relative).path
        } else {
            expanded = trimmed
        }

        guard expanded.hasPrefix("/") else { return nil }

        let lexical = canonicalizeLexicalPath(expanded)
        var url = URL(fileURLWithPath: lexical).standardizedFileURL
        if resolveSymlinks {
            url = url.resolvingSymlinksInPath().standardizedFileURL
        }

        let normalized = canonicalizeLexicalPath(url.path)
        guard !normalized.isEmpty, normalized != "/" else { return nil }

        if excludingHome {
            var homeURL = URL(fileURLWithPath: canonicalizeLexicalPath(homeDirectory.path)).standardizedFileURL
            if resolveSymlinks {
                homeURL = homeURL.resolvingSymlinksInPath().standardizedFileURL
            }
            if normalized == canonicalizeLexicalPath(homeURL.path) {
                return nil
            }
        }

        return normalized
    }

    private static func canonicalizeLexicalPath(_ path: String) -> String {
        var components: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." {
                continue
            } else if component == ".." {
                if !components.isEmpty {
                    components.removeLast()
                }
            } else {
                components.append(component)
            }
        }
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    public static func normalize(
        url: URL?,
        resolveSymlinks: Bool = false,
        excludingHome: Bool = true,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        normalize(
            url?.path,
            resolveSymlinks: resolveSymlinks,
            excludingHome: excludingHome,
            homeDirectory: homeDirectory
        )
    }
}

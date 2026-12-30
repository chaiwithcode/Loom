//
//  DockController.swift
//  Loom
//
//  Copyright © 2026 Deepak Sharma (ChaiWithCode).
//  Licensed under the MIT License. See LICENSE for details.
//

import AppKit
import SwiftUI
import LoomCore

@MainActor
public final class DockController: NSObject, NSApplicationDelegate {
    public static let shared = DockController()

    public private(set) var settings: LoomSettings?
    public private(set) var isSettingsWindowPresented: Bool = false
    public private(set) var settingsWindow: NSWindow?
    public private(set) var sessionDetailWindow: NSWindow?
    public private(set) var usageWindow: NSWindow?
    public private(set) var settingsProviderContextID: ProviderID?
    private weak var configuredStore: SessionStore?
    private weak var presentedStore: SessionStore?
    private var refreshAction: (@MainActor () -> Void)?
    private var openMenuBarAction: (@MainActor () -> Void)?

    public override init() {
        super.init()
    }

    public func configure(
        settings: LoomSettings,
        store: SessionStore? = nil,
        onRefresh: (@MainActor () -> Void)? = nil,
        onOpen: (@MainActor () -> Void)? = nil
    ) {
        let settingsChanged = self.settings !== settings
        self.settings = settings
        self.configuredStore = store
        self.refreshAction = onRefresh
        self.openMenuBarAction = onOpen

        settings.onShowInDockChanged = { [weak self] _ in
            self?.updateActivationPolicy()
        }

        if let existing = settingsWindow {
            let targetStore = store ?? configuredStore
            if settingsChanged || targetStore !== presentedStore {
                self.presentedStore = targetStore
                existing.contentView = NSHostingView(rootView: SettingsView(
                    settings: settings,
                    store: targetStore,
                    initialTab: settingsProviderContextID != nil ? .providers : .general,
                    initialProviderID: settingsProviderContextID
                ))
            }
        }

        if NSApp != nil {
            updateActivationPolicy()
        }
    }

    public func updateActivationPolicy() {
        guard let settings else { return }
        guard let app = NSApp else { return }

        let shouldShowInDock = settings.showInDock || isSettingsWindowPresented
        let targetPolicy: NSApplication.ActivationPolicy = shouldShowInDock ? .regular : .accessory

        if app.activationPolicy() != targetPolicy {
            app.setActivationPolicy(targetPolicy)
        }

        if shouldShowInDock {
            app.activate(ignoringOtherApps: true)
        }
    }

    public func showSettings(store: SessionStore? = nil, tab: SettingsTab? = nil, providerID: ProviderID? = nil, resetTab: Bool = false) {
        guard let settings else { return }
        if let providerID, !LoomSettings.defaultProviderIDs.contains(providerID) { return }

        let effectiveStore = store ?? configuredStore
        let effectiveTab = providerID != nil ? SettingsTab.providers : (tab ?? .general)
        let contextChanged = settingsProviderContextID != providerID || tab != nil || resetTab
        settingsProviderContextID = providerID
        isSettingsWindowPresented = true
        updateActivationPolicy()

        if let existing = settingsWindow {
            let storeChanged = store != nil && store !== presentedStore
            if contextChanged || storeChanged {
                self.presentedStore = effectiveStore
                existing.contentView = NSHostingView(rootView: SettingsView(
                    settings: settings,
                    store: effectiveStore,
                    initialTab: effectiveTab,
                    initialProviderID: providerID
                ))
            }
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp?.activate(ignoringOtherApps: true)
            return
        }

        self.presentedStore = effectiveStore
        let contentView = SettingsView(
            settings: settings,
            store: effectiveStore,
            initialTab: effectiveTab,
            initialProviderID: providerID
        )
        let minContentSize = NSSize(width: 620, height: 440)
        let defaultContentSize = NSSize(width: 660, height: 548)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentMinSize = minContentSize
        window.minSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: minContentSize)).size
        window.center()
        window.title = "Loom Settings"
        window.isOpaque = true
        window.backgroundColor = .windowBackgroundColor
        window.contentView = NSHostingView(rootView: contentView)
        window.isReleasedWhenClosed = false
        window.delegate = self

        self.settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp?.activate(ignoringOtherApps: true)
    }

    public func buildDockMenu() -> NSMenu {
        let menu = NSMenu(title: "Loom Dock Menu")

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsFromDock), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let refreshItem = NSMenuItem(title: "Refresh Now", action: #selector(refreshFromDock), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdatesFromDock), keyEquivalent: "")
        updateItem.target = self
        updateItem.isEnabled = UpdateController.shared.canCheckForUpdates
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit Loom", action: #selector(quitFromDock), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    @objc public func openSettingsFromDock() {
        showSettings()
    }

    @objc private func refreshFromDock() {
        refreshAction?()
    }

    @objc private func checkForUpdatesFromDock() {
        UpdateController.shared.checkForUpdates()
    }

    @objc private func quitFromDock() {
        NSApp?.terminate(nil)
    }

    @discardableResult
    public func handleReopen(hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showSettings()
        }
        return true
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        handleReopen(hasVisibleWindows: flag)
    }

    public func handleOpenURL(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "loom",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil else { return }
        let host = components.host?.lowercased() ?? ""
        switch host {
        case "settings":
            guard components.path.isEmpty else { return }
            showSettings(resetTab: true)
        case "quotas":
            guard components.path.isEmpty else { return }
            showUsage(providerID: nil, store: configuredStore)
        case "provider":
            let path = components.path
            let providerID = ProviderID(String(path.dropFirst()))
            guard components.percentEncodedPath == path,
                  path.hasPrefix("/"), path.count > 1,
                  !path.dropFirst().contains("/"),
                  LoomSettings.defaultProviderIDs.contains(providerID) else { return }
            showUsage(providerID: providerID, store: configuredStore)
        case "refresh":
            guard components.path.isEmpty else { return }
            refreshAction?()
            NSApp?.activate(ignoringOtherApps: true)
        case "open", "":
            guard components.path.isEmpty else { return }
            openMenuBarAction?()
            NSApp?.activate(ignoringOtherApps: true)
            let hasVisibleOwnedWindow =
                (settingsWindow?.isVisible == true) ||
                (usageWindow?.isVisible == true) ||
                (sessionDetailWindow?.isVisible == true)
            if settings?.showInDock == false && !hasVisibleOwnedWindow {
                if let configuredStore, !configuredStore.enabledSnapshots.isEmpty {
                    showUsage(providerID: nil, store: configuredStore)
                } else {
                    showSettings(store: configuredStore)
                }
            }
        default:
            return
        }
    }

    public func handleNotificationDeepLink(_ payload: DeepLinkPayload, store: SessionStore? = nil) {
        let effectiveStore = store ?? configuredStore
        let snapshots = effectiveStore?.providerSnapshots ?? []
        let route = NotificationDeepLinkResolver.resolve(
            targetTab: payload.targetTab,
            providerID: payload.providerID,
            sessionID: payload.sessionID,
            snapshots: snapshots
        )

        switch route {
        case .sessionFound(let match):
            showSessionDetail(route: .sessionFound(match), store: effectiveStore)
        case .sessionMissing(let providerID, let displayName):
            showSessionDetail(route: .sessionMissing(providerID: providerID, providerDisplayName: displayName), store: effectiveStore)
        case .usage(let providerID):
            showUsage(providerID: providerID, store: effectiveStore)
        case .settings:
            showSettings(store: effectiveStore, tab: .general, resetTab: true)
        case .ignore:
            return
        }
    }

    private func showSessionDetail(route: NotificationDeepLinkRoute, store: SessionStore?) {
        let contentView = NotificationSessionDetailView(
            route: route,
            hideProjectPaths: settings?.hideProjectPaths ?? false,
            onOpenSettings: { [weak self] in
                self?.showSettings(store: store)
            },
            onDismiss: { [weak self] in
                self?.sessionDetailWindow?.close()
            }
        )

        if let existing = sessionDetailWindow {
            existing.contentView = NSHostingView(rootView: contentView)
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp?.activate(ignoringOtherApps: true)
            return
        }

        let size = NSSize(width: 440, height: 340)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentMinSize = NSSize(width: 360, height: 220)
        window.center()
        window.title = "Session Details"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = NSHostingView(rootView: contentView)
        window.isReleasedWhenClosed = false
        window.delegate = self

        self.sessionDetailWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp?.activate(ignoringOtherApps: true)
    }

    private func showUsage(providerID: ProviderID?, store: SessionStore?) {
        let filteredSnapshots: [ProviderSnapshot]
        if let providerID {
            let allSnapshots = store?.providerSnapshots ?? []
            filteredSnapshots = allSnapshots.filter { $0.providerID == providerID && $0.isEnabled }
        } else {
            filteredSnapshots = store?.enabledSnapshots.filter { $0.providerID != .t3Code && $0.providerID != .claude } ?? []
        }

        let contentView = NotificationUsageWindowView(
            snapshots: filteredSnapshots,
            providerID: providerID,
            settings: settings,
            onOpenSettings: { [weak self] in
                self?.showSettings(store: store, tab: providerID != nil ? .providers : .general, providerID: providerID)
            },
            onDismiss: { [weak self] in
                self?.usageWindow?.close()
            }
        )

        if let existing = usageWindow {
            existing.contentView = NSHostingView(rootView: contentView)
            if existing.isMiniaturized {
                existing.deminiaturize(nil)
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp?.activate(ignoringOtherApps: true)
            return
        }

        let size = NSSize(width: 420, height: 360)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentMinSize = NSSize(width: 340, height: 220)
        window.center()
        window.title = "Loom Usage"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentView = NSHostingView(rootView: contentView)
        window.isReleasedWhenClosed = false
        window.delegate = self

        self.usageWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp?.activate(ignoringOtherApps: true)
    }
}

private struct NotificationSessionDetailView: View {
    let route: NotificationDeepLinkRoute
    let hideProjectPaths: Bool
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch route {
            case .sessionFound(let match):
                HStack(spacing: 8) {
                    ProviderIconView(providerID: match.providerID, size: 16)
                    Text(match.providerDisplayName)
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                }
                ScrollView {
                    SessionRowView(
                        session: match.session,
                        isExpanded: true,
                        showProvider: true,
                        hideProjectPaths: hideProjectPaths,
                        waitingSince: match.waitingSince
                    )
                }
            case .sessionMissing(_, let displayName):
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("Session not found")
                        .font(.headline)
                    Text(missingMessage(providerName: displayName))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        Button("Open Settings…", action: onOpenSettings)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                        Button("Close", action: onDismiss)
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            default:
                EmptyView()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { LoomPanelMaterial() }
    }

    private func missingMessage(providerName: String?) -> String {
        if let providerName, !providerName.isEmpty {
            return "This \(providerName) session is no longer active or could not be matched."
        }
        return "This session is no longer active or could not be matched."
    }
}

private struct NotificationUsageWindowView: View {
    let snapshots: [ProviderSnapshot]
    let providerID: ProviderID?
    let settings: LoomSettings?
    let onOpenSettings: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if snapshots.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(unavailableTitle)
                        .font(.headline)
                    Text(unavailableMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        Button("Open Settings…", action: onOpenSettings)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                        Button("Close", action: onDismiss)
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(snapshots) { snapshot in
                            ProviderSectionView(
                                snapshot: snapshot,
                                showsSessions: false,
                                showsUsage: true,
                                showsDiagnostics: false,
                                settings: settings
                            )
                            if snapshot.id != snapshots.last?.id {
                                Divider()
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { LoomPanelMaterial() }
    }

    private var unavailableTitle: String {
        if let providerID {
            if settings?.isProviderEnabled(providerID) == false {
                return "\(providerID.displayName) is disabled"
            }
            if providerID == .claude || providerID == .t3Code {
                return "Quota not supported"
            }
        } else if settings?.enabledProviderIDs.isEmpty == true {
            return "All providers disabled"
        }
        return "Usage unavailable"
    }

    private var unavailableMessage: String {
        if let providerID {
            if settings?.isProviderEnabled(providerID) == false {
                return "Monitoring is currently disabled for \(providerID.displayName). Enable it in Settings to view usage."
            }
            if providerID == .claude || providerID == .t3Code {
                return "\(providerID.displayName) does not expose local quota telemetry."
            }
            return "No quota data is currently available for \(providerID.displayName)."
        }
        if settings?.enabledProviderIDs.isEmpty == true {
            return "Monitoring is disabled for all providers. Enable providers in Settings to view quota usage."
        }
        return "No quota data is currently available."
    }
}

extension DockController: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === settingsWindow {
            isSettingsWindowPresented = false
            updateActivationPolicy()
        }
    }
}

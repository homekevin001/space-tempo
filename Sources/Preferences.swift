import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

@MainActor
final class Preferences: ObservableObject {
    enum Status: Equatable {
        case ready
        case accessibility
        case inputMonitoring
        case reduceMotion
        case unavailable
    }

    @Published private(set) var settings: SwipeSettings
    @Published private(set) var status: Status = .ready
    @Published private(set) var requestedAccess: Status?
    @Published private(set) var openedAccessSettings: Status?
    @Published private(set) var loginItemStatus: SMAppService.Status = .notRegistered
    @Published var isSettingsOpen = false
    @Published private(set) var language: AppLanguage
    @Published private(set) var showsMenuBarIcon: Bool
    @Published var loginItemError: String?
    private let tap = SwipeTap()
    private let loginItem = SMAppService.mainApp
    private let defaults: UserDefaults
    private var workspaceObservers: [NSObjectProtocol] = []
    private var displayObserver: NSObjectProtocol?
    private let settingsKey = "gestureSettings"
    private let languageKey = "interfaceLanguage"
    private let menuBarKey = "showsMenuBarIcon"
    var appearanceChanged: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        language = defaults.string(forKey: languageKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
        showsMenuBarIcon = defaults.object(forKey: menuBarKey) as? Bool ?? true
        var initial = SwipeSettings()
        if let data = defaults.data(forKey: settingsKey),
           let stored = try? JSONDecoder().decode(SwipeSettings.self, from: data) {
            initial = stored.validated
        }
        let returnMigration = "returnAccelerationDefaultApplied"
        if !defaults.bool(forKey: returnMigration) {
            if !initial.accelerateCancel, !initial.usesCustomProfile, initial.cancel == .standardReturn {
                initial.accelerateCancel = true
                if let data = try? JSONEncoder().encode(initial) { defaults.set(data, forKey: settingsKey) }
            }
            defaults.set(true, forKey: returnMigration)
        }
        settings = initial
        tap.disabled = { [weak self] in
            self?.tap.stop()
            self?.status = .unavailable
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tap.activeSpaceDidChange() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tap.invalidateTracking(); self?.refresh() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification,
                                                         object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tap.invalidateTracking() }
        })
        displayObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                   object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.tap.invalidateTracking() }
        }
        refresh()
    }

    deinit {
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
    }

    func setLanguage(_ language: AppLanguage) {
        guard self.language != language else { return }
        self.language = language
        defaults.set(language.rawValue, forKey: languageKey)
        appearanceChanged?()
    }

    func setMenuBarIconVisible(_ visible: Bool) {
        guard showsMenuBarIcon != visible else { return }
        showsMenuBarIcon = visible
        defaults.set(visible, forKey: menuBarKey)
        appearanceChanged?()
    }

    func edit(_ update: (inout SwipeSettings) -> Void) {
        let wasEnabled = settings.enabled
        let couldAdjustWorkspace = settings.canAdjustWorkspace
        var updated = settings
        update(&updated)
        updated = updated.validated
        guard updated != settings else { return }
        settings = updated
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: settingsKey) }
        tap.apply(settings)
        if wasEnabled != settings.enabled || couldAdjustWorkspace != settings.canAdjustWorkspace { refresh() }
    }

    func refresh() {
        loginItemStatus = loginItem.status
        tap.apply(settings)
        guard settings.enabled else {
            tap.stop()
            status = .ready
            return
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            tap.stop()
            status = .reduceMotion
        } else if !AXIsProcessTrusted() {
            tap.stop()
            status = .accessibility
        } else if tap.start() {
            status = tap.needsKeyboardPermission ? .inputMonitoring : .ready
        } else {
            tap.stop()
            status = CGPreflightListenEventAccess() ? .unavailable : .inputMonitoring
        }
    }

    var loginItemRegistered: Bool {
        loginItemStatus == .enabled || loginItemStatus == .requiresApproval
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        loginItemStatus = loginItem.status
        loginItemError = nil
        guard enabled != loginItemRegistered else { return }

        do {
            if enabled { try loginItem.register() }
            else { try loginItem.unregister() }
        } catch {
            loginItemStatus = loginItem.status
            if enabled != loginItemRegistered { loginItemError = error.localizedDescription }
        }
        loginItemStatus = loginItem.status
        if enabled && loginItemStatus == .requiresApproval { openLoginItems() }
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func prepareToQuit() {
        tap.stop()
    }

    func requestAccess() {
        let requiredAccess = status
        if requestedAccess == requiredAccess {
            openedAccessSettings = requiredAccess
            openPrivacy(requiredAccess)
            return
        }
        switch status {
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            requestedAccess = requiredAccess
            _ = AXIsProcessTrustedWithOptions(options)
        case .inputMonitoring:
            requestedAccess = requiredAccess
            _ = CGRequestListenEventAccess()
        default:
            break
        }
    }

    private func openPrivacy(_ permission: Status) {
        let pane = permission == .accessibility ? "Privacy_Accessibility" : "Privacy_ListenEvent"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)"),
           NSWorkspace.shared.open(url) { return }
        guard let settings = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") else { return }
        NSWorkspace.shared.openApplication(at: settings, configuration: .init())
    }
}

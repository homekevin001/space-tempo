import AppKit
import CoreServices
import SwiftUI

@main
struct SpaceTempo {
    @MainActor static func main() {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let delegate = SpaceTempoDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class SpaceTempoDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var preferences: Preferences!
    private var statusItem: NSStatusItem!
    private var enableItem: NSMenuItem!
    private var settingsItem: NSMenuItem!
    private var quitItem: NSMenuItem!
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let launchedAtLogin = launchEvent?.eventID == kAEOpenApplication
            && launchEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        preferences = Preferences()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Space Tempo")

        let menu = NSMenu()
        menu.delegate = self
        enableItem = NSMenuItem(title: "", action: #selector(toggleAcceleration), keyEquivalent: "")
        enableItem.target = self
        menu.addItem(enableItem)
        settingsItem = NSMenuItem(title: "", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())
        quitItem = NSMenuItem(title: "", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApplication.shared
        menu.addItem(quitItem)
        statusItem.menu = menu
        preferences.appearanceChanged = { [weak self] in self?.applyAppearance() }
        applyAppearance()

        if !launchedAtLogin && (launchEvent != nil || preferences.loginItemStatus != .enabled) { showSettings() }
    }

    private func applyAppearance() {
        let language = preferences.language
        enableItem.title = language.text("Adjust desktop switching")
        settingsItem.title = language.text("Settings…")
        quitItem.title = language.text("Quit Space Tempo")
        settingsWindow?.title = language.text("Space Tempo Settings")
        statusItem.isVisible = preferences.showsMenuBarIcon
    }

    func applicationWillTerminate(_ notification: Notification) {
        preferences?.prepareToQuit()
    }

    func menuWillOpen(_ menu: NSMenu) {
        preferences.refresh()
        if preferences.settings.enabled {
            enableItem.state = preferences.status == .ready ? .on : .mixed
        } else {
            enableItem.state = .off
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        preferences?.refresh()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        preferences.refresh()
    }

    func windowWillClose(_ notification: Notification) {
        preferences.isSettingsOpen = false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings()
        return false
    }

    @objc private func toggleAcceleration() {
        preferences.edit { $0.enabled.toggle() }
        if preferences.status != .ready { showSettings() }
    }

    @objc private func showSettings() {
        if settingsWindow == nil {
            let controller = NSHostingController(rootView: PreferencesView(preferences: preferences))
            let window = NSWindow(contentViewController: controller)
            window.styleMask = [.titled, .closable]
            window.title = preferences.language.text("Space Tempo Settings")
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        preferences.refresh()
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
        preferences.isSettingsOpen = true
    }
}

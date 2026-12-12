//
//  KeychainScopeHostApp.swift
//  KeychainScopeHost
//
//  Created by Ice-9 on 2026-11-22.
//

import AppKit

/// Inert host scaffold. It intentionally contains no Keychain experiment.
@MainActor
final class HostDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 140),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Keychain Scope Host"
        let message = NSTextField(wrappingLabelWithString:
            "Experiment disabled. This host does not access Keychain, profiles, or networking.")
        message.frame = NSRect(x: 24, y: 42, width: 472, height: 56)
        window.contentView?.addSubview(message)
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct KeychainScopeHost {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        let delegate = HostDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
        withExtendedLifetime(delegate) {}
    }
}

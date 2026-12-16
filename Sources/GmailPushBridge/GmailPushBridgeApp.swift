import AppKit
import SwiftUI

@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    private override init() {
        super.init()
    }

    func show(coordinator: BridgeCoordinator) {
        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let contentView = SettingsView(coordinator: coordinator, settings: coordinator.settings)
        let hostingController = NSHostingController(rootView: contentView)
        hostingController.preferredContentSize = NSSize(width: 640, height: 740)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Gmail Push Bridge — Settings & Status"
        win.contentViewController = hostingController
        win.minSize = NSSize(width: 540, height: 500)

        let autosaveName = "GmailPushBridgeSettingsWindow"
        let restored = win.setFrameUsingName(autosaveName)
        if !restored || win.frame.height < 500 || win.frame.width < 540 {
            win.setContentSize(NSSize(width: 640, height: 740))
            win.center()
        }
        win.setFrameAutosaveName(autosaveName)
        win.isReleasedWhenClosed = false
        win.delegate = self

        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === window {
            window?.contentViewController = nil
            window = nil
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Hide Dock icon so it runs strictly as a Menu Bar utility
        NSApp.setActivationPolicy(.accessory)
    }
}

@main
struct GmailPushBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var coordinator = BridgeCoordinator()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(coordinator: coordinator)
        } label: {
            Image(systemName: coordinator.menuBarIconName)
                .help("Gmail Push Bridge: \(coordinator.statusSummaryText)")
        }
    }
}

struct MenuBarContentView: View {
    @ObservedObject var coordinator: BridgeCoordinator
    @ObservedObject private var updateManager = UpdateManager.shared

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .none
        df.timeStyle = .short
        return df
    }()

    var body: some View {
        Text("Status: \(coordinator.statusSummaryText)")
        Text("Last Push: \(coordinator.lastTriggerSummary)")
        if coordinator.settings.tasksSyncEnabled {
            Text("Tasks: \(coordinator.lastTasksSyncSummary)")
        }

        Divider()

        Button("Trigger Apple Mail Fetch Now") {
            coordinator.triggerManualFetch()
        }
        .keyboardShortcut("r", modifiers: [.command])

        if coordinator.settings.tasksSyncEnabled {
            Button("Sync Google Tasks Now") {
                coordinator.syncTasksNow()
            }
            .disabled(
                coordinator.tasksSyncState == .syncing
                    || coordinator.tasksSyncState == .requiresOAuth
                    || coordinator.tasksSyncState == .needsGoogleTasksAuth
                    || coordinator.tasksSyncState == .needsRemindersPermission
                    || coordinator.isSigningInWithGoogle
            )
        }

        Button("Reconnect Gmail IDLE") {
            coordinator.reconnectNow()
        }

        Button(coordinator.isPaused ? "Resume Monitoring" : "Pause Monitoring") {
            coordinator.togglePause()
        }

        Divider()

        Menu("Recent Activity (\(coordinator.activityLog.count))") {
            if coordinator.activityLog.isEmpty {
                Text("No events yet")
            } else {
                ForEach(coordinator.activityLog.prefix(12)) { entry in
                    Text("\(Self.timeFormatter.string(from: entry.timestamp)) — \(entry.message)")
                }
            }
        }

        Button("Settings & Credentials…") {
            SettingsWindowController.shared.show(coordinator: coordinator)
        }
        .keyboardShortcut(",", modifiers: [.command])

        Button("Google OAuth Setup Guide…") {
            if let url = URL(string: "https://rallendo.github.io/gmail-push-bridge/oauth-setup.html") {
                NSWorkspace.shared.open(url)
            }
        }

        Button("☕️ Buy Me a Coffee / Sponsor…") {
            if let url = URL(string: "https://github.com/sponsors/rallendo") {
                NSWorkspace.shared.open(url)
            }
        }

        if let update = updateManager.availableUpdate {
            Button("⭐️ Update Available (\(update.tagName))…") {
                SettingsWindowController.shared.show(coordinator: coordinator)
            }
        }

        Button(updateManager.state.isChecking ? "Checking for Updates…" : "Check for Updates…") {
            updateManager.checkForUpdates(isUserInitiated: true)
        }
        .disabled(updateManager.state.isChecking || updateManager.state.isDownloading)

        Divider()

        Button("Quit Gmail Push Bridge") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: [.command])
    }
}

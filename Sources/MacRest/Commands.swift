import AppKit
import MacRestCore
import SwiftUI

/// The menu bar commands: every toolbar action is also a menu item with a
/// shortcut, and the panes are Command-1 to Command-5, as in Finder and Mail.
/// The items are views so they follow the model (Observation does not reach
/// a `Commands` body).
struct MacRestCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About MacRest") { About.show() }
        }
        CommandGroup(replacing: .help) {
            Button("MacRest on GitHub") { NSWorkspace.shared.open(Links.project) }
        }
        SidebarCommands()
        CommandGroup(before: .sidebar) {
            PaneCommands(model: AppModel.shared)
            Divider()
        }
        CommandMenu("Backup") {
            BackupCommands(model: AppModel.shared)
        }
    }
}

private struct PaneCommands: View {
    let model: AppModel

    var body: some View {
        ForEach(Array(Pane.allCases.enumerated()), id: \.element) { i, pane in
            Toggle(pane.rawValue, isOn: Binding(get: { model.pane == pane }, set: { if $0 { model.pane = pane } }))
                .keyboardShortcut(KeyEquivalent(Character(String(i + 1))))
        }
    }
}

private struct BackupCommands: View {
    let model: AppModel

    var body: some View {
        if let run = model.runningBackup {
            // No Command-Period: it dismisses sheets, and pressed to close the
            // log it would stop the backup instead.
            Button("Stop Backup") { Task { await model.cancel(run.primary) } }
        } else {
            Button("Back Up Now") { Task { await model.backupNow() } }
                .keyboardShortcut("b")
                .disabled(!model.canBackUp)
        }
        Button("Remove Leftover Lock") { Task { await model.unlock() } }
            .disabled(model.savedRepo == nil || model.unlocking)
        Divider()
        Button("Refresh") { Task { await model.reload() } }
            .keyboardShortcut("r")
        EngineMenuItems(model: model)
    }
}

/// Restart and the web interface: in the Backup menu and the toolbar's More menu.
struct EngineMenuItems: View {
    let model: AppModel

    var body: some View {
        Button("Restart Backup Engine") { Task { await model.restartEngine() } }
            .disabled(!EngineService.shared.canRestart)
        Button("Open Backrest Web Interface") { NSWorkspace.shared.open(Links.backrestWeb) }
        // The web interface asks for it.
        if let login = LoginStore.current {
            Button("Copy Web Interface Password (User: \(EngineLogin.user))") { Pasteboard.copy(login.password, secret: true) }
        }
    }
}

/// Says a message that appeared without a click, for VoiceOver.
enum Announce {
    @MainActor static func post(_ text: String) { AccessibilityNotification.Announcement(text).post() }
}

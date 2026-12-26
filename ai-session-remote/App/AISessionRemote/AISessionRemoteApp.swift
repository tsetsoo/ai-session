import SwiftData
import SwiftUI
#if os(iOS)
import UIKit
#endif

@main
enum AISessionRemoteEntryPoint {
    @MainActor
    static func main() {
        #if os(macOS)
        MacAppUpdater.runFromCommandLineIfRequested()
        MacAppUpdater.observeLaunch()
        #endif
        AISessionRemoteApp.main()
    }
}

struct AISessionRemoteApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    init() {
        // `--hub-url …` / `--add-host …` set the app up from launch arguments
        // (see HostProvisioning). On the Mac the app exits afterwards.
        HostProvisioning.runFromCommandLineIfRequested()
        #if os(macOS)
        TextSizeShortcuts.installBiggerTextAliasMonitor()
        #endif
        // Before launch finishes, so a notification tap that launched the app is delivered.
        NotificationCenterCoordinator.shared.install()
        // `--notify-on` asks for notification permission and registers this device, so the
        // phone can be set up from a launch argument the same way `--hub-url` sets the server.
        if ProcessInfo.processInfo.arguments.contains("--notify-on") {
            Task { _ = await NotificationCenterCoordinator.shared.setNeedsYouEnabled(true) }
        }
    }

    @State private var model: AppModel = {
        let model = AppModel()
        #if os(macOS)
        #if DEBUG
        if DemoFixtures.isEnabled || ProcessInfo.processInfo.arguments.contains("-demoProjects") { return model }
        #endif
        model.appMode = .today
        #endif
        return model
    }()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("terminal.fontSize") private var terminalFontSize = TerminalAppearance.defaultFontSize

    var body: some Scene {
        WindowGroup {
            RootView()
                .skinned()
                .environment(model)
                .task(id: scenePhase) {
                    if scenePhase == .active { await model.store.keepFocusDayCurrent() }
                }
                // Notification permission is asked only from Settings → Notifications.
                .onAppear {
                    model.installSystemEntryPoints()
                    #if os(macOS)
                    MacAppUpdater.startIdleUpdates(model: model)
                    #endif
                    // The Mac's Dock icon resets every launch; iOS keeps its alternate icon.
                    SkinIcon.apply(SkinStore.shared.skin)
                    #if DEBUG
                    DemoFixtures.runSkinSequence()
                    #endif
                }
                #if os(iOS)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                    LiveActivityManager.shared.prepareToLeaveForeground()
                }
                #endif
                .onReceive(NotificationCenter.default.publisher(
                    for: PlatformSupport.didEnterBackgroundNotification
                )) { _ in
                    // iOS suspends sockets while backgrounded; a half-dead socket costs a full
                    // connect timeout on the next use, so closing eagerly here is faster than
                    // discovering deadness later.
                    //
                    // Deliberately NOT mirrored on `didBecomeActiveNotification`. That
                    // notification also fires after a merely transient `willResignActive` that
                    // never actually backgrounded the app — Control Center, Notification Center,
                    // an incoming-call banner, a share sheet, a permission prompt — and closing
                    // there would tear down a perfectly healthy connection out from under any
                    // command still in flight. After a genuine background/foreground cycle this
                    // handler has already emptied the pool, so a foreground close would only ever
                    // be a no-op (or, on a false alarm, actively harmful) — it buys nothing this
                    // handler doesn't already provide. Do not add it back.
                    Task { await NIOSSHClient.shared.closeAll() }
                }
        }
        .modelContainer(HostStore.shared)
        #if os(macOS)
        // Three columns: sidebar, list and the conversation (the Main board is 1280×800).
        .defaultSize(width: 1280, height: 800)
        #endif
        // Also on iPad with a hardware keyboard, where the shell is the same.
        .commands {
            // Frees ⌘N for New Todo; New Session is ⌥⌘N on the sessions list's add button.
            CommandGroup(replacing: .newItem) {}
            #if os(macOS)
            CommandGroup(after: .appInfo) {
                MacAppUpdateCommand()
            }
            #endif
            CommandMenu("Conversation") {
                // ⌘K, ⌘N and ⌘1–⌘9, for the key window's shell (disabled elsewhere).
                ShellCommandItems()
                #if os(macOS)
                Divider()
                PopOutButton()
                ReviewChangesButton()
                Divider()
                // Plain ⌘= is handled by a key monitor (TextSizeShortcuts), since ⌘+ needs Shift.
                Button("Bigger Text") { TextSizeShortcuts.step(by: 1) }
                    .keyboardShortcut("+", modifiers: .command)
                Button("Smaller Text") { TextSizeShortcuts.step(by: -1) }
                .keyboardShortcut("-", modifiers: .command)
                Button("Default Text Size") {
                    terminalFontSize = TerminalAppearance.defaultFontSize
                }
                .keyboardShortcut("0", modifiers: .command)
                #endif
            }
        }

        #if os(macOS)
        // ⧉ / ⇧⌘O: a conversation in its own window, keyed by todo id.
        WindowGroup(id: ConversationWindow.id, for: String.self) { $todoID in
            ConversationWindow(todoID: todoID)
                .skinned()
                .environment(model)
        }
        .modelContainer(HostStore.shared)
        .defaultSize(width: 960, height: 640)

        // ⋯ ▸ Review Changes…: a conversation's worktree changes, keyed by todo and conversation.
        WindowGroup(id: ReviewWindow.id, for: ReviewTarget.self) { $target in
            ReviewWindow(target: target)
                .skinned()
                .environment(model)
        }
        .modelContainer(HostStore.shared)
        .defaultSize(width: 1100, height: 760)

        // ⌘, and the sidebar's Settings row.
        Settings {
            SettingsView()
                .skinned()
                .environment(model)
                .modelContainer(HostStore.shared)
        }
        #endif
    }
}

#if os(macOS)
/// Conversation ▸ Review Changes… (⌥⌘R) for the main window's selected conversation.
private struct ReviewChangesButton: View {
    @FocusedValue(\.shellCommands) private var shell

    var body: some View {
        Button("Review Changes…") { shell?.reviewConversation?() }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(shell?.reviewConversation == nil)
    }
}

/// Conversation ▸ Open in New Window (⇧⌘O) for the main window's selected conversation.
private struct PopOutButton: View {
    @FocusedValue(\.shellCommands) private var shell

    var body: some View {
        Button("Open in New Window") { shell?.popOutConversation?() }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(shell?.popOutConversation == nil)
    }
}
#endif

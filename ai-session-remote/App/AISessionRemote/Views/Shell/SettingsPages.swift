import SwiftUI

/// Settings → Appearance: the app-wide theme (Standard, or a cyberpunk skin).
struct AppearanceSettingsView: View {
    var body: some View {
        @Bindable var store = SkinStore.shared
        Form {
            Section {
                Picker("App theme", selection: $store.skin) {
                    ForEach(AppSkin.allCases) { skin in
                        Text(skin.displayName).tag(skin)
                    }
                }
            } footer: {
                Text("Changes the whole app, its icon and its sounds.")
            }
        }
        .skinnedList()
        .formStyle(.grouped)
        .onChange(of: store.skin) {
            // The hub picks the push sound per device: tell it about the new skin's sound.
            Task { await NotificationCenterCoordinator.shared.uploadToken() }
            SkinIcon.apply(store.skin)
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings → Terminal: text size and the terminal's own light/dark theme.
struct TerminalSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(TextSizeShortcuts.fontSizeKey) private var fontSize = TerminalAppearance.defaultFontSize
    @AppStorage("terminal.theme") private var themeRaw = TerminalTheme.system.rawValue

    var body: some View {
        Form {
            Section {
                Stepper(value: $fontSize, in: TerminalAppearance.fontSizeRange, step: 1) {
                    LabeledContent("Text size", value: "\(Int(fontSize)) pt")
                }
                // A skin brings its own terminal colours.
                if SkinStore.shared.skin == .standard {
                    Picker("Theme", selection: $themeRaw) {
                        ForEach(TerminalTheme.allCases, id: \.self) { theme in
                            Text(Self.name(theme)).tag(theme.rawValue)
                        }
                    }
                }
            } footer: {
                if SkinStore.shared.skin == .standard {
                    Text("Set Claude's theme with /theme to match.")
                } else {
                    Text("The \(SkinStore.shared.skin.displayName) theme sets the terminal colours. Set Claude's theme to dark with /theme.")
                }
            }
            Section("Preview") {
                TerminalPalettePreview(
                    palette: TerminalAppearance.palette(
                        theme: TerminalTheme(rawValue: themeRaw) ?? .system,
                        colorScheme: colorScheme, skin: SkinStore.shared.skin
                    ),
                    fontSize: fontSize
                )
            }
        }
        .skinnedList()
        .formStyle(.grouped)
        .navigationTitle("Terminal")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func name(_ theme: TerminalTheme) -> String {
        switch theme {
        case .system: "Match System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

private struct TerminalPalettePreview: View {
    let palette: TerminalPalette
    let fontSize: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Press ? for help")
                .foregroundStyle(Color(palette.ansi[TerminalPalette.hintIndex]))
            Text("+ Run all tests")
                .foregroundStyle(Color(palette.ansi[2]))
            Text("- Skip tests")
                .foregroundStyle(Color(palette.ansi[1]))
            Text("Selected text")
                .background(Color(palette.selection))
        }
        .font(.system(size: TerminalAppearance.clamped(fontSize), design: .monospaced))
        .foregroundStyle(Color(palette.foreground))
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(palette.background), in: RoundedRectangle(cornerRadius: DS.radius(6)))
    }
}

/// Settings → Notifications: the "needs you" switch. Turning it on asks for permission (never
/// at launch); if that's refused the switch goes back off. While it's on, the push settings
/// (done alerts, quiet hours, mutes, the push state) follow below it.
struct NeedsYouSettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(NotificationCenterCoordinator.enabledKey) private var needsYou = false
    @State private var refused = false

    var body: some View {
        Form {
            Section {
                Toggle("Notify me when a conversation needs me", isOn: Binding(
                    get: { needsYou },
                    set: { on in setNeedsYou(on) }
                ))
            } footer: {
                if refused {
                    Text("Notifications are turned off for this app. Turn them on in Settings.")
                }
            }
            #if os(macOS)
            MacAttentionSettingsSection()
            #endif
            if needsYou {
                NotificationSettingsView(todoTitles: todoTitles)
            }
        }
        .skinnedList()
        .formStyle(.grouped)
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Names the muted todos in the push settings.
    private var todoTitles: [String: String] {
        Dictionary(model.store.todos.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    }

    private func setNeedsYou(_ on: Bool) {
        needsYou = on
        refused = false
        Task {
            let accepted = await NotificationCenterCoordinator.shared.setNeedsYouEnabled(on)
            if on && !accepted {
                needsYou = false
                refused = true
            }
        }
    }
}

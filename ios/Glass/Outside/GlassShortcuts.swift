import AppIntents

/// There without setting anything up: Siri, Spotlight, the Shortcuts app and the Action button.
nonisolated struct GlassShortcuts: AppShortcutsProvider {
    static let shortcutTileColor: ShortcutTileColor = .teal

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenComputer(),
            phrases: [
                "Open \(\.$target) in \(.applicationName)",
                "Open \(\.$target) with \(.applicationName)",
                "Connect to \(\.$target) with \(.applicationName)",
                "Control \(\.$target) with \(.applicationName)",
                "Show \(\.$target) in \(.applicationName)",
                "Open a computer in \(.applicationName)",
                "Connect to a computer with \(.applicationName)",
            ],
            shortTitle: "Open Computer",
            systemImageName: "macbook.and.iphone"
        )
        AppShortcut(
            intent: DictateIntent(),
            phrases: [
                "Dictate with \(.applicationName)",
                "Dictate to my computer with \(.applicationName)",
            ],
            shortTitle: "Dictate",
            systemImageName: "mic"
        )
    }
}

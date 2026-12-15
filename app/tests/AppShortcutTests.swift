import AppKit

@main
struct AppShortcutTests {
    static func main() {
        var watching = true
        var debug = false
        let watchFlags: NSEvent.ModifierFlags = [.command, .option]
        let debugFlags: NSEvent.ModifierFlags = [.command, .shift]

        func press(
            _ key: String?, _ modifiers: NSEvent.ModifierFlags,
            repeatKey: Bool = false, dialog: Bool = false
        ) -> Bool {
            AppShortcut.handle(
                unmodifiedKey: key, modifiers: modifiers, isRepeat: repeatKey,
                inDialog: dialog
            ) { action in
                switch action {
                case .toggleWatching: watching.toggle()
                case .toggleDebugMenu: debug.toggle()
                }
            }
        }

        precondition(!press("w", .command), "Command-W must still close the current window")
        precondition(press("w", watchFlags) && !watching)
        precondition(press("w", watchFlags, repeatKey: true) && !watching)
        precondition(press("W", watchFlags.union(.capsLock)) && watching)
        precondition(!press("l", watchFlags), "Hidden Debug commands must stay inactive")
        precondition(press(".", debugFlags) && debug)
        precondition(press(".", debugFlags, repeatKey: true) && debug)
        precondition(!press("l", watchFlags), "SwiftUI should handle the Logs shortcut")

        for (key, modifiers) in [("w", watchFlags), ("l", watchFlags), (".", debugFlags)] {
            precondition(!press(key, modifiers, dialog: true), "A sheet or picker owns its shortcuts")
            precondition(!press(key, modifiers.union(.control)))
            precondition(!press(key, modifiers.union(.function)))
            precondition(!press(key, [.command, .shift, .option]))
            precondition(!press(key, .option))
        }
        precondition(!press(nil, watchFlags))
        precondition(!press("o", watchFlags))
        precondition(!press(",", debugFlags), "Match the keyboard layout's period character")
        precondition(watching && debug)
        precondition(press(".", debugFlags) && !debug)
        precondition(!press("l", watchFlags))
        print("Application shortcut tests passed")
    }
}

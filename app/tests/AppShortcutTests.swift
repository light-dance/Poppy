import AppKit

@main
struct AppShortcutTests {
    static func main() {
        var watching = true
        var debug = false
        var logs = 0
        let watchFlags: NSEvent.ModifierFlags = [.command, .option]
        let debugFlags: NSEvent.ModifierFlags = [.command, .shift]

        func press(
            _ key: String?, _ modifiers: NSEvent.ModifierFlags,
            repeatKey: Bool = false, dialog: Bool = false, openerReady: Bool = true
        ) -> Bool {
            AppShortcut.handle(
                unmodifiedKey: key, modifiers: modifiers, isRepeat: repeatKey,
                inDialog: dialog, canOpenLogs: debug && openerReady
            ) { action in
                switch action {
                case .toggleWatching: watching.toggle()
                case .openLogs: logs += 1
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
        precondition(!press("l", watchFlags, openerReady: false))
        precondition(press("l", watchFlags) && logs == 1)
        precondition(press("l", watchFlags, repeatKey: true) && logs == 1)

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
        precondition(watching && debug && logs == 1)
        precondition(press(".", debugFlags) && !debug)
        precondition(!press("l", watchFlags) && logs == 1)
        print("Application shortcut tests passed")
    }
}

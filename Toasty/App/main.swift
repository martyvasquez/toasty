import AppKit

// A write to a program that has just died (a Claude Code bridge, a git
// pipe) is an error to handle, not a signal that ends Toasty. Terminal
// shells get the default back (PTYProcess).
signal(SIGPIPE, SIG_IGN)

// `toasty-widget` (CustomWidgetTool): a command, not the app.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--widget-tool" {
    exit(CustomWidgetTool.main(Array(CommandLine.arguments.dropFirst(2))))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()

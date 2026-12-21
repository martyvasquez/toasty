import AppKit

/// The main menu, built in code. Later phases add their items here.
enum MainMenu {
    static func make() -> NSMenu {
        let main = NSMenu()
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Toasty"

        let app = NSMenu(title: name)
        let about = NSMenuItem(title: "About \(name)", action: #selector(AboutPanel.show(_:)), keyEquivalent: "")
        about.target = AboutPanel.shared
        app.addItem(about)
        // Only where Toasty updates itself (not Toasty Debug; see Updater).
        if Updater.isAvailable {
            let update = NSMenuItem(title: "Check for Updates…", action: #selector(Updater.checkForUpdates(_:)), keyEquivalent: "")
            update.target = Updater.shared
            app.addItem(update)
        }
        app.addItem(.separator())
        let settings = NSMenuItem(title: "Settings…", action: #selector(SettingsWindowController.show(_:)), keyEquivalent: ",")
        settings.target = SettingsWindowController.shared
        app.addItem(settings)
        app.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "Services")
        NSApp.servicesMenu = services.submenu
        app.addItem(services)
        app.addItem(.separator())
        app.addItem(withTitle: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add(app, to: main)

        typealias W = MainWindowController
        let file = NSMenu(title: "File")
        file.addItem(item("New Tab", #selector(W.newTab(_:)), "t"))
        file.addItem(item("New Terminal", #selector(W.newTerminal(_:)), "t", [.command, .option]))
        file.addItem(item("New Terminal Tab", #selector(W.newTerminalTab(_:)), "T"))
        file.addItem(item("New Workspace…", #selector(W.newWorkspace(_:)), "n"))
        file.addItem(.separator())
        // Titled by the editor picked in Settings (validateMenuItem).
        file.addItem(item("Open in Editor", #selector(W.openInEditor(_:)), "O"))
        file.addItem(.separator())
        // Also a system-wide shortcut (ScreenshotCapture), unless that's turned off.
        let screenshot = item("Attach Screenshot", #selector(ScreenshotCapture.capture(_:)), "0", ScreenshotCapture.menuModifiers)
        screenshot.target = ScreenshotCapture.shared
        file.addItem(screenshot)
        file.addItem(.separator())
        file.addItem(item("Close Tab", #selector(W.closeTab(_:)), "w"))
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "W")
        add(file, to: main)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        // Text selected in a conversation, into the next message as a quote.
        edit.addItem(item("Quote in Reply", #selector(ClaudeOutputTextView.quoteSelection(_:)), "'"))
        edit.addItem(.separator())
        // In the conversation shown (ClaudeFind).
        let find = NSMenu(title: "Find")
        find.addItem(item("Find…", #selector(W.findInConversation(_:)), "f"))
        find.addItem(item("Find Next", #selector(W.findNextInConversation(_:)), "g"))
        find.addItem(item("Find Previous", #selector(W.findPreviousInConversation(_:)), "G"))
        find.addItem(item("Use Selection for Find", #selector(W.useSelectionForFind(_:)), "e"))
        let findItem = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        findItem.submenu = find
        edit.addItem(findItem)
        edit.addItem(.separator())
        edit.addItem(withTitle: "Clear Terminal", action: #selector(TerminalView.clearTerminal(_:)), keyEquivalent: "k")
        edit.addItem(.separator())
        edit.addItem(DictationController.menu())
        add(edit, to: main)

        let view = NSMenu(title: "View")
        view.addItem(item("Hide Workspaces", #selector(W.toggleWorkspaces(_:)), "s", [.command, .shift]))
        view.addItem(item("Hide Widgets", #selector(W.toggleWidgets(_:)), "i", [.command, .control]))
        // ⇧⌘D: the older shortcut for the right column, kept as an alternate.
        view.addItem(hidden(item("Hide Widgets", #selector(W.toggleWidgets(_:)), "d", [.command, .shift])))
        view.addItem(item("Edit Widgets…", #selector(W.editWidgets(_:)), "e", [.command, .option]))
        view.addItem(item("Add Widget…", #selector(W.addWidget(_:)), ""))
        view.addItem(item("New Space", #selector(W.newSpace(_:)), ""))
        view.addItem(item("Show Terminal", #selector(W.toggleTerminal(_:)), "t", [.command, .control]))
        view.addItem(item("Switch to Terminal Tab", #selector(W.toggleTerminalTab(_:)), "`", [.control]))
        view.addItem(item("Show Terminal Drawer", #selector(W.toggleTerminalDrawer(_:)), "j"))
        view.addItem(item("New Tee-Up Prompt", #selector(W.newTeeUp(_:)), "p", [.command, .control]))
        // Hidden (shortcut and all) while the browser is turned off. The
        // browser window answers them for itself while it's key
        // (`PreviewWindowController`).
        view.addItem(item("Show Browser", #selector(W.togglePreview(_:)), "b", [.command, .shift]))
        view.addItem(item("Show at Phone Size", #selector(W.togglePreviewSize(_:)), "m", [.command, .shift]))
        view.addItem(item("Comment on the Page", #selector(W.togglePreviewComment(_:)), "c", [.command, .shift]))
        view.addItem(item("Fill Window with Browser", #selector(W.toggleBrowserFill(_:)), "f", [.command, .shift]))
        view.addItem(.separator())
        // ⌃⌘1–9: the spaces, by their place (hidden past the last one).
        for i in 0..<9 {
            let t = item("Space \(i + 1)", #selector(W.showSpace(_:)), "\(i + 1)", [.command, .control])
            t.tag = i
            view.addItem(t)
        }
        view.addItem(item("Next Space", #selector(W.nextSpace(_:)), "]", [.command, .control]))
        view.addItem(item("Previous Space", #selector(W.previousSpace(_:)), "[", [.command, .control]))
        view.addItem(.separator())
        view.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))
        add(view, to: main)

        let workspace = NSMenu(title: "Workspace")
        workspace.addItem(item("New Workspace…", #selector(W.newWorkspace(_:)), ""))
        workspace.addItem(item("Rename Workspace", #selector(W.renameWorkspace(_:)), "r", [.command, .control]))
        workspace.addItem(item("New Heading", #selector(W.newHeading(_:)), "n", [.command, .option]))
        workspace.addItem(item("New Worktree…", #selector(W.newWorktree(_:)), "N"))
        workspace.addItem(item("Remove Worktree…", #selector(W.removeWorktree(_:)), ""))
        workspace.addItem(.separator())
        workspace.addItem(item("Change Folder…", #selector(W.changeWorkspaceFolder(_:)), ""))
        workspace.addItem(item("Open in Finder", #selector(W.openWorkspaceInFinder(_:)), ""))
        workspace.addItem(item("Open in Editor", #selector(W.openWorkspaceInEditor(_:)), ""))
        workspace.addItem(.separator())
        workspace.addItem(item("Next Workspace", #selector(W.selectNextWorkspace(_:)), arrow(NSDownArrowFunctionKey), [.command, .option]))
        workspace.addItem(item("Previous Workspace", #selector(W.selectPreviousWorkspace(_:)), arrow(NSUpArrowFunctionKey), [.command, .option]))
        // ⌃⌘J / ⌃⌘K: the older shortcuts, kept as hidden alternates.
        workspace.addItem(hidden(item("Next Workspace", #selector(W.selectNextWorkspace(_:)), "j", [.command, .control])))
        workspace.addItem(hidden(item("Previous Workspace", #selector(W.selectPreviousWorkspace(_:)), "k", [.command, .control])))
        workspace.addItem(item("Jump to Conversation Needing You", #selector(W.jumpToAttention(_:)), "u", [.command, .control]))
        workspace.addItem(item("Notifications", #selector(W.toggleNotifications(_:)), "n", [.command, .control]))
        for n in 1...9 {
            // ⌘1–9: the nth workspace with something for you (its row
            // shows the number).
            let i = item("Workspace Needing You \(n)", #selector(W.openNotification(_:)), "\(n)")
            i.tag = n
            workspace.addItem(hidden(i))
        }
        workspace.addItem(.separator())
        workspace.addItem(item("Close Workspace", #selector(W.closeWorkspace(_:)), ""))
        add(workspace, to: main)

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        // Every dev server running on this Mac, each with a Stop button.
        let servers = item("Local Servers", #selector(LocalServersWindowController.show(_:)), "")
        servers.target = LocalServersWindowController.shared
        window.addItem(servers)
        // (Browser windows, a tab's each, are listed by AppKit with the others.)
        window.addItem(.separator())
        window.addItem(item("Show Next Tab", #selector(W.selectNextTab(_:)), arrow(NSRightArrowFunctionKey), [.command, .option]))
        window.addItem(item("Show Previous Tab", #selector(W.selectPreviousTab(_:)), arrow(NSLeftArrowFunctionKey), [.command, .option]))
        // ⌘} / ⌘{: the macOS-standard tab shortcuts, kept as hidden alternates.
        window.addItem(hidden(item("Show Next Tab", #selector(W.selectNextTab(_:)), "}")))
        window.addItem(hidden(item("Show Previous Tab", #selector(W.selectPreviousTab(_:)), "{")))
        add(window, to: main)
        NSApp.windowsMenu = window

        let help = NSMenu(title: "Help")
        let shortcuts = item("Keyboard Shortcuts", #selector(KeyboardShortcuts.showKeyboardShortcuts(_:)), "/")
        shortcuts.target = KeyboardShortcuts.shared
        help.addItem(shortcuts)
        help.addItem(.separator())
        let setup = item("Check Claude Setup…", #selector(ClaudeSetupMenu.show(_:)), "")
        setup.target = ClaudeSetupMenu.shared
        help.addItem(setup)
        add(help, to: main)
        NSApp.helpMenu = help
        return main
    }

    static func item(_ title: String, _ action: Selector?, _ key: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        return i
    }

    /// A key equivalent for an arrow key (NSUpArrowFunctionKey, …).
    static func arrow(_ key: Int) -> String { String(UnicodeScalar(UInt16(key))!) }

    /// Hidden from the menu; the shortcut still works.
    static func hidden(_ i: NSMenuItem) -> NSMenuItem {
        i.isHidden = true
        i.allowsKeyEquivalentWhenHidden = true
        return i
    }

    private static func add(_ menu: NSMenu, to main: NSMenu) {
        let i = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        i.submenu = menu
        main.addItem(i)
    }
}

/// The standard About panel, with a line on what Toasty is built on.
final class AboutPanel: NSObject {
    static let shared = AboutPanel()

    @objc func show(_ sender: Any?) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: Theme.Size.caption), .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: { let p = NSMutableParagraphStyle(); p.alignment = .center; return p }(),
        ]
        let credits = NSMutableAttributedString(
            string: "\(ClaudeSDK.shared.summary)\nTerminal emulation by libghostty-vt.\n"
                + "Dictation by NVIDIA Parakeet, on this Mac.\n",
            attributes: attributes)
        // The full notices (Parakeet, Silero VAD, transcribe.cpp, ggml, miniz, Hex).
        if let url = Bundle.main.url(forResource: "Acknowledgements", withExtension: "txt") {
            var link = attributes
            link[.link] = url
            credits.append(NSAttributedString(string: "Acknowledgements", attributes: link))
        }
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate()
    }
}

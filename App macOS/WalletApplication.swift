import AppKit

@MainActor
enum WalletApplication {
    static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        installMenus(in: app, delegate: delegate)
        withExtendedLifetime(delegate) { app.run() }
    }

    static func installMenus(in app: NSApplication, delegate: AppDelegate) {
        let menu = NSMenu()
        let name = Strings.bigWallet
        let application = menu.submenu(name)
        application.command("About \(name)", #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        application.addItem(.separator())
        app.servicesMenu = application.submenu("Services")
        application.addItem(.separator())
        application.command("Hide \(name)", #selector(NSApplication.hide(_:)), "h")
        application.command("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        application.command("Show All", #selector(NSApplication.unhideAllApplications(_:)))
        application.addItem(.separator())
        application.command("Quit \(name)", #selector(NSApplication.terminate(_:)), "q")

        let file = menu.submenu("File")
        file.command("Open", #selector(AppDelegate.openWallet(_:)), "o").target = delegate
        file.addItem(.separator())
        file.command("Close", #selector(NSWindow.performClose(_:)), "w")
        file.addItem(.separator())
        file.command("Page Setup…", #selector(NSApplication.runPageLayout(_:)), "p", [.command, .shift])
        file.command("Print…", #selector(NSView.printView(_:)), "p")

        let edit = menu.submenu("Edit")
        edit.command("Undo", Selector(("undo:")), "z")
        edit.command("Redo", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        edit.command("Cut", #selector(NSText.cut(_:)), "x")
        edit.command("Copy", #selector(NSText.copy(_:)), "c")
        edit.command("Paste", #selector(NSText.paste(_:)), "v")
        edit.command("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift])
        edit.command("Delete", #selector(NSText.delete(_:)))
        edit.command("Select All", #selector(NSText.selectAll(_:)), "a")
        edit.addItem(.separator())
        let find = edit.submenu("Find")
        let search = #selector(NSTextView.performFindPanelAction(_:))
        find.command("Find…", search, "f").tag = NSTextFinder.Action.showFindInterface.rawValue
        find.command("Find and Replace…", search, "f", [.command, .option]).tag = NSTextFinder.Action.showReplaceInterface.rawValue
        find.command("Find Next", search, "g").tag = NSTextFinder.Action.nextMatch.rawValue
        find.command("Find Previous", search, "g", [.command, .shift]).tag = NSTextFinder.Action.previousMatch.rawValue
        find.command("Use Selection for Find", search, "e").tag = NSTextFinder.Action.setSearchString.rawValue
        find.command("Jump to Selection", #selector(NSResponder.centerSelectionInVisibleArea(_:)), "j")
        installTextMenus(in: edit)

        let view = menu.submenu("View")
        view.command("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
        let windows = menu.submenu("Window")
        windows.command("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        windows.command("Zoom", #selector(NSWindow.performZoom(_:)))
        windows.addItem(.separator())
        windows.command("Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
        app.windowsMenu = windows
        let help = menu.submenu("Help")
        help.command("\(name) Help", #selector(NSApplication.showHelp(_:)), "?")
        app.helpMenu = help
        app.mainMenu = menu
    }

    private static func installTextMenus(in edit: NSMenu) {
        let spelling = edit.submenu("Spelling and Grammar")
        spelling.command("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), ":")
        spelling.command("Check Document Now", #selector(NSText.checkSpelling(_:)), ";")
        spelling.addItem(.separator())
        spelling.command("Check Spelling While Typing", #selector(NSTextView.toggleContinuousSpellChecking(_:)))
        spelling.command("Check Grammar With Spelling", #selector(NSTextView.toggleGrammarChecking(_:)))
        spelling.command("Correct Spelling Automatically", #selector(NSTextView.toggleAutomaticSpellingCorrection(_:)))

        let substitutions = edit.submenu("Substitutions")
        substitutions.command("Show Substitutions", #selector(NSTextView.orderFrontSubstitutionsPanel(_:)))
        substitutions.addItem(.separator())
        substitutions.command("Smart Copy/Paste", #selector(NSTextView.toggleSmartInsertDelete(_:)))
        substitutions.command("Smart Quotes", #selector(NSTextView.toggleAutomaticQuoteSubstitution(_:)))
        substitutions.command("Smart Dashes", #selector(NSTextView.toggleAutomaticDashSubstitution(_:)))
        substitutions.command("Smart Links", #selector(NSTextView.toggleAutomaticLinkDetection(_:)))
        substitutions.command("Data Detectors", #selector(NSTextView.toggleAutomaticDataDetection(_:)))
        substitutions.command("Text Replacement", #selector(NSTextView.toggleAutomaticTextReplacement(_:)))

        let transformations = edit.submenu("Transformations")
        transformations.command("Make Upper Case", #selector(NSResponder.uppercaseWord(_:)))
        transformations.command("Make Lower Case", #selector(NSResponder.lowercaseWord(_:)))
        transformations.command("Capitalize", #selector(NSResponder.capitalizeWord(_:)))
        let speech = edit.submenu("Speech")
        speech.command("Start Speaking", #selector(NSTextView.startSpeaking(_:)))
        speech.command("Stop Speaking", #selector(NSTextView.stopSpeaking(_:)))
    }
}

private extension NSMenu {
    func submenu(_ title: String) -> NSMenu {
        let submenu = NSMenu(title: title)
        addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
        return submenu
    }

    @discardableResult
    func command(_ title: String, _ action: Selector, _ key: String = "",
                 _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = addItem(withTitle: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }
}

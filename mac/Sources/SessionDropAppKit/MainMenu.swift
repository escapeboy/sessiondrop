import AppKit
import SessionDropCore

/// The app's main menu. A menu-bar app shows no menu bar, but AppKit still routes ⌘A, ⌘C, ⌘V, ⌘X, ⌘Z
/// through `NSApp.mainMenu`: without an Edit menu these keys did nothing in the settings window and
/// in the search field (laptop acceptance of v0.1.1). The actions go to the first responder.
/// https://developer.apple.com/documentation/appkit/nsapplication/mainmenu
public enum MainMenu {
    public static func install() {
        NSApp.mainMenu = make()
    }

    static func make() -> NSMenu {
        let main = NSMenu()
        // the first item is always the application menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "SessionDrop")
        let update = NSMenuItem(title: tr("Провери за обновления…", "Check for Updates…"),
                                action: #selector(Updater.checkForUpdates(_:)), keyEquivalent: "")
        update.target = Updater.shared
        appMenu.addItem(update)
        appItem.submenu = appMenu
        main.addItem(appItem)

        let edit = NSMenu(title: tr("Редактиране", "Edit"))
        edit.addItem(item(tr("Отмени", "Undo"), Selector(("undo:")), "z"))
        edit.addItem(item(tr("Повтори", "Redo"), Selector(("redo:")), "z", [.command, .shift]))
        edit.addItem(.separator())
        edit.addItem(item(tr("Изрежи", "Cut"), #selector(NSText.cut(_:)), "x"))
        edit.addItem(item(tr("Копирай", "Copy"), #selector(NSText.copy(_:)), "c"))
        edit.addItem(item(tr("Вмъкни", "Paste"), #selector(NSText.paste(_:)), "v"))
        edit.addItem(item(tr("Избери всичко", "Select All"), #selector(NSText.selectAll(_:)), "a"))
        let editItem = NSMenuItem()
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    private static func item(_ title: String, _ action: Selector, _ key: String,
                             _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        return i
    }
}

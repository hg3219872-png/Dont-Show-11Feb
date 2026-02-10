import Cocoa
import SwiftUI

class MenuBarManager {
    static let shared = MenuBarManager()
    
    private init() {}
    
    func setupMenuBar() {
        let mainMenu = NSMenu()
        
        // App menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        
        let appSubmenu = NSMenu()
        appMenuItem.submenu = appSubmenu
        
        appSubmenu.addItem(
            withTitle: "About Screen Redactor Pro",
            action: #selector(showAbout),
            keyEquivalent: ""
        )
        appSubmenu.addItem(NSMenuItem.separator())
        appSubmenu.addItem(
            withTitle: "Preferences...",
            action: nil,
            keyEquivalent: ","
        )
        appSubmenu.addItem(NSMenuItem.separator())
        appSubmenu.addItem(
            withTitle: "Quit Screen Redactor Pro",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        
        // File menu
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        
        let fileSubmenu = NSMenu()
        fileMenuItem.submenu = fileSubmenu
        fileSubmenu.title = "File"
        
        fileSubmenu.addItem(
            withTitle: "Clear All Redactions",
            action: #selector(clearAllRedactions),
            keyEquivalent: "r"
        )
        
        // Window menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        
        let windowSubmenu = NSMenu()
        windowMenuItem.submenu = windowSubmenu
        windowSubmenu.title = "Window"
        
        windowSubmenu.addItem(
            withTitle: "Minimize",
            action: #selector(NSWindow.miniaturize(_:)),
            keyEquivalent: "m"
        )
        windowSubmenu.addItem(
            withTitle: "Zoom",
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowSubmenu.addItem(NSMenuItem.separator())
        windowSubmenu.addItem(
            withTitle: "Bring All to Front",
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        
        // Help menu
        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        
        let helpSubmenu = NSMenu()
        helpMenuItem.submenu = helpSubmenu
        helpSubmenu.title = "Help"
        
        helpSubmenu.addItem(
            withTitle: "Screen Redactor Pro Help",
            action: #selector(showHelp),
            keyEquivalent: "?"
        )
        
        NSApp.mainMenu = mainMenu
    }
    
    @objc func showAbout() {
        let alert = NSAlert()
        alert.messageText = "Screen Redactor Pro"
        alert.informativeText = "Version 1.0\n\nA professional screen redaction tool for macOS.\n\nRedacts sensitive content during screen sharing while keeping it visible to you."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
    
    @objc func showHelp() {
        if let url = URL(string: "https://github.com/example/screen-redactor") {
            NSWorkspace.shared.open(url)
        }
    }
    
    @objc func clearAllRedactions() {
        // Post notification to clear all redactions
        NotificationCenter.default.post(name: .clearAllRedactions, object: nil)
    }
}

// Notification names
extension Notification.Name {
    static let clearAllRedactions = Notification.Name("clearAllRedactions")
}

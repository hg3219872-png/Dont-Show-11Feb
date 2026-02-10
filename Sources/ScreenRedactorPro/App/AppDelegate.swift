import Cocoa
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    private let launchLogURL = URL(fileURLWithPath: "/tmp/ScreenRedactorPro.log")
    private let defaultContentSize = NSSize(width: 900, height: 600)
    private let minimumContentSize = NSSize(width: 840, height: 520)

    func applicationWillFinishLaunching(_ notification: Notification) {
        log("applicationWillFinishLaunching")
        NSApp.setActivationPolicy(.regular)
    }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        log("applicationDidFinishLaunching bundleURL=\(Bundle.main.bundleURL.path)")
        if AppRelauncher.redirectIfNeededOnLaunch() {
            log("redirectIfNeededOnLaunch returned true")
            return
        }
        // Create the main window
        let contentView = MainContentView()
        
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("Main Window")
        window.title = "Screen Redactor Pro"
        window.setContentSize(defaultContentSize)
        window.minSize = minimumContentSize
        window.contentView = NSHostingView(rootView: contentView)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        log("window created frame=\(window.frame) isVisible=\(window.isVisible)")
        clampWindowSize(window)
        ensureWindowVisible(window)
        NSApp.activate(ignoringOtherApps: true)
        log("activated app")
        
        // Setup menu bar
        MenuBarManager.shared.setupMenuBar()
        log("menu bar setup")
    }
    
    func applicationWillTerminate(_ notification: Notification) {
        // Cleanup
    }
    
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        log("applicationShouldHandleReopen hasVisibleWindows=\(flag)")
        if window == nil {
            let contentView = MainContentView()
            let newWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            newWindow.isReleasedWhenClosed = false
            newWindow.center()
            newWindow.setFrameAutosaveName("Main Window")
            newWindow.title = "Screen Redactor Pro"
            newWindow.setContentSize(defaultContentSize)
            newWindow.minSize = minimumContentSize
            newWindow.contentView = NSHostingView(rootView: contentView)
            newWindow.makeKeyAndOrderFront(nil)
            newWindow.orderFrontRegardless()
            log("recreated window frame=\(newWindow.frame) isVisible=\(newWindow.isVisible)")
            clampWindowSize(newWindow)
            ensureWindowVisible(newWindow)
            NSApp.activate(ignoringOtherApps: true)
            window = newWindow
            return true
        }
        guard let window = window else { return true }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        clampWindowSize(window)
        ensureWindowVisible(window)
        NSApp.activate(ignoringOtherApps: true)
        log("reopen brought window front isVisible=\(window.isVisible)")
        return true
    }

    private func ensureWindowVisible(_ window: NSWindow) {
        let frame = window.frame
        let screens = NSScreen.screens
        if screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            return
        }
        if let screen = screens.first {
            let visible = screen.visibleFrame
            let origin = NSPoint(
                x: visible.midX - frame.width / 2.0,
                y: visible.midY - frame.height / 2.0
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
    }

    private func clampWindowSize(_ window: NSWindow) {
        var size = window.contentLayoutRect.size
        var didAdjust = false
        if size.width < minimumContentSize.width {
            size.width = minimumContentSize.width
            didAdjust = true
        }
        if size.height < minimumContentSize.height {
            size.height = minimumContentSize.height
            didAdjust = true
        }
        if didAdjust {
            window.setContentSize(size)
        }
    }

    private func log(_ message: String) {
        let formatter = ISO8601DateFormatter()
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: launchLogURL.path) {
            if let handle = try? FileHandle(forWritingTo: launchLogURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            }
        } else {
            try? data.write(to: launchLogURL, options: .atomic)
        }
    }
}

import AppKit
import ApplicationServices

@MainActor
final class AccessibilityPermissionManager: ObservableObject {
    @Published var hasPermission: Bool = false
    private var pollTimer: Timer?

    init() {
        refresh()
    }

    func refresh() {
        hasPermission = AXIsProcessTrusted()
        if hasPermission {
            stopPolling()
        } else {
            startPolling()
        }
    }

    func requestPermission() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options: [String: Any] = [promptKey: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            self.refresh()
        }
    }

    func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func relaunchApp() {
        AppRelauncher.relaunch()
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                self?.refresh()
            }
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }
}

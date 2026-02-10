import AppKit
import CoreGraphics

@MainActor
final class ScreenRecordingPermissionManager: ObservableObject {
    @Published var hasPermission: Bool = false
    private var pollTimer: Timer?

    init() {
        refresh()
    }
    
    func refresh() {
        hasPermission = computePermission()
        if hasPermission {
            stopPolling()
        } else {
            startPolling()
        }
    }
    
    func requestPermission() {
        _ = CGRequestScreenCaptureAccess()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            self.refresh()
        }
    }
    
    func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func relaunchApp() {
        AppRelauncher.relaunch()
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func computePermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }
}

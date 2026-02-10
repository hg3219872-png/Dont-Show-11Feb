import AppKit

enum AppRelauncher {
    @discardableResult
    static func redirectIfNeededOnLaunch() -> Bool {
        let bundleURL = Bundle.main.bundleURL
        // Only redirect when launched from a build output, not from a user-facing app bundle.
        guard shouldRedirect(bundleURL: bundleURL) else { return false }
        let preferred = relaunchURL()
        guard preferred.path != bundleURL.path else { return false }
        let opened = NSWorkspace.shared.open(preferred)
        if opened {
            NSApp.terminate(nil)
            return true
        }
        return false
    }

    static func relaunch() {
        let url = relaunchURL()
        let escaped = url.path.replacingOccurrences(of: "\"", with: "\\\"")
        let command = "sleep 1.5; open -n \"\(escaped)\""

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        try? process.run()

        NSApp.terminate(nil)
    }

    private static func relaunchURL() -> URL {
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app",
           !shouldRedirect(bundleURL: bundleURL) {
            return bundleURL
        }

        if bundleURL.path.hasSuffix("/dist/ScreenRedactorPro.app") {
            return bundleURL
        }

        if let dist = findDistBundle(startingAt: bundleURL) {
            return dist
        }

        let applications = URL(fileURLWithPath: "/Applications/ScreenRedactorPro.app")
        if FileManager.default.fileExists(atPath: applications.path) {
            return applications
        }

        return bundleURL
    }

    private static func shouldRedirect(bundleURL: URL) -> Bool {
        let path = bundleURL.path
        if bundleURL.pathExtension != "app" { return false }
        return path.contains("/DerivedData/") ||
            path.contains("/.build/") ||
            path.contains("/Build/Products/")
    }

    private static func findDistBundle(startingAt url: URL) -> URL? {
        var dir = url
        if dir.pathExtension == "app" {
            dir = dir.deletingLastPathComponent()
        }

        while true {
            let candidate = dir.appendingPathComponent("dist/ScreenRedactorPro.app")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }
}

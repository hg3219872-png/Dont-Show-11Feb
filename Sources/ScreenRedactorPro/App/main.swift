import AppKit

private let launchLogURL = URL(fileURLWithPath: "/tmp/ScreenRedactorPro.log")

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

log("main start")

let app = NSApplication.shared
log("got NSApplication.shared")
app.setActivationPolicy(.regular)

let delegate = AppDelegate()
app.delegate = delegate
log("delegate set; starting run loop")

app.run()

log("app.run returned")

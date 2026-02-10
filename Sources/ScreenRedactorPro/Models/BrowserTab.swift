import Foundation

struct BrowserTab: Identifiable, Hashable {
    let id: String
    let bundleIdentifier: String
    let title: String
    let url: String
    let isActive: Bool
    let windowTitle: String?
    let windowIndex: Int?
    let tabIndex: Int?
    let tabID: Int?

    init(bundleIdentifier: String, title: String, url: String, isActive: Bool, windowTitle: String?, windowIndex: Int? = nil, tabIndex: Int? = nil, tabID: Int? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.url = url
        self.isActive = isActive
        self.windowTitle = windowTitle
        self.windowIndex = windowIndex
        self.tabIndex = tabIndex
        self.tabID = tabID
        let indexKey = [windowIndex.map(String.init) ?? "", tabIndex.map(String.init) ?? ""].joined(separator: ":")
        let tabIDKey = tabID.map(String.init) ?? ""
        self.id = [bundleIdentifier, windowTitle ?? "", title, url, indexKey, tabIDKey].joined(separator: "|")
    }
}

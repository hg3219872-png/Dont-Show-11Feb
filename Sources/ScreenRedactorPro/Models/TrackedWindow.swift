import SwiftUI
import AppKit
import CoreGraphics

@MainActor
class TrackedWindow: ObservableObject, Identifiable {
    nonisolated let windowID: CGWindowID
    nonisolated var id: CGWindowID { windowID }
    @Published var title: String
    @Published var ownerName: String
    var ownerPID: pid_t
    var axPID: pid_t
    var bundleIdentifier: String?
    @Published var bounds: CGRect
    @Published var windowLayer: Int
    @Published var isOnscreen: Bool
    @Published var isRedacted: Bool
    @Published var parentWindowID: CGWindowID?
    @Published var childWindowCount: Int
    
    init(windowID: CGWindowID, title: String, ownerName: String, ownerPID: pid_t = 0, axPID: pid_t? = nil, bundleIdentifier: String? = nil, bounds: CGRect, isRedacted: Bool, windowLayer: Int = 0, isOnscreen: Bool = true) {
        self.windowID = windowID
        self.title = title
        self.ownerName = ownerName
        self.ownerPID = ownerPID
        self.axPID = axPID ?? ownerPID
        self.bundleIdentifier = bundleIdentifier
        self.bounds = bounds
        self.isRedacted = isRedacted
        self.windowLayer = windowLayer
        self.isOnscreen = isOnscreen
        self.parentWindowID = nil
        self.childWindowCount = 0
    }
}

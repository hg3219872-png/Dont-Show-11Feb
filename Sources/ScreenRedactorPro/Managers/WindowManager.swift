import Foundation
import Combine
import AppKit
import CoreGraphics
import ApplicationServices

@MainActor
class WindowManager: ObservableObject {
    private enum RedactionSource {
        case manual
        case domainRule
        case tabRule
    }

    private enum AXRoles {
        static let tab = "AXTab"
        static let tabGroup = "AXTabGroup"
        static let radioGroup = "AXRadioGroup"
        static let radioButton = "AXRadioButton"
        static let button = "AXButton"
        static let toggleButton = "AXToggleButton"
        static let group = "AXGroup"
    }

    private enum AXSubroles {
        static let tabButton = "AXTabButton"
    }

    private enum Constants {
        static let windowListInterval: TimeInterval = 0.25
        static let overlayIntervalHigh: TimeInterval = 1.0 / 60.0
        static let overlayIntervalLow: TimeInterval = 1.0 / 30.0
        static let minWindowWidth: Double = 100
        static let minWindowHeight: Double = 80
        static let overlayAlpha: CGFloat = 1.0
        static let overlayLabel = "REDACTED"
        static let overlayFontSize: CGFloat = 24
        static let defaultCornerRadius: CGFloat = 12
        static let maxPreviewImages: Int = 80
        static let offscreenGraceSeconds: CFTimeInterval = 0.35
        static let previewRefreshInterval: CFAbsoluteTime = 2.0
        static let peekholeRadius: CGFloat = 80
        static let peekholeEdgeFeather: CGFloat = 18
        static let peekholeDebugAlwaysOn: Bool = false
        static let clickReorderDelay: TimeInterval = 0.08
        static let frameUpdateTolerance: CGFloat = 0.5
        static let redactionFadeDuration: TimeInterval = 0.0
    }

    static let domainRuleSupportedBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "com.opera.Opera",
        "com.vivaldi.Vivaldi",
        "company.thebrowser.Browser",
        "org.mozilla.firefox"
    ]

    static let tabListSupportedBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.microsoft.edgemac",
        "com.brave.Browser",
        "com.opera.Opera",
        "com.vivaldi.Vivaldi"
    ]

    private static let axTabSuggestedBundleIDs: Set<String> = [
        "com.figma.Desktop",
        "com.figma.DesktopBeta",
        "com.figma.DesktopDev"
    ]


    static func browserBundleID(for ownerName: String, bundleIdentifier: String?) -> String? {
        if let bundleIdentifier = bundleIdentifier,
           domainRuleSupportedBundleIDs.contains(bundleIdentifier) || tabListSupportedBundleIDs.contains(bundleIdentifier) {
            return bundleIdentifier
        }

        let name = ownerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.contains("safari") {
            return "com.apple.Safari"
        }
        if name.contains("chrome") {
            return "com.google.Chrome"
        }
        if name.contains("edge") {
            return "com.microsoft.edgemac"
        }
        if name.contains("brave") {
            return "com.brave.Browser"
        }
        if name.contains("opera") {
            return "com.opera.Opera"
        }
        if name.contains("vivaldi") {
            return "com.vivaldi.Vivaldi"
        }
        if name.contains("arc") {
            return "company.thebrowser.Browser"
        }
        return nil
    }

    func axTabSuggestedBundleID(ownerName: String, bundleIdentifier: String?) -> String? {
        if let bundleIdentifier = bundleIdentifier,
           Self.axTabSuggestedBundleIDs.contains(bundleIdentifier) {
            return bundleIdentifier
        }
        let lowered = ownerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered.contains("figma") {
            return bundleIdentifier
        }
        return nil
    }

    private func windowMatchesBundle(window: TrackedWindow, bundleID: String) -> Bool {
        if let windowBundleID = window.bundleIdentifier, windowBundleID == bundleID {
            return true
        }
        if window.bundleIdentifier == nil,
           bundleID.lowercased().contains("figma"),
           window.ownerName.lowercased().contains("figma") {
            return true
        }
        return WindowManager.browserBundleID(for: window.ownerName, bundleIdentifier: window.bundleIdentifier) == bundleID
    }

    @Published var availableWindows: [TrackedWindow] = []
    @Published var redactedCount: Int = 0
    @Published var previewImages: [CGWindowID: CGImage] = [:]
    @Published var domainRules: [String: String] = [:]
    @Published var browserTabsByBundleID: [String: [BrowserTab]] = [:]
    @Published var automationDeniedBundleIDs: Set<String> = []
    @Published var appleScriptErrorByBundleID: [String: Int] = [:]
    @Published var arcCDPConnected: Bool = false
    @Published var arcCDPPort: Int? = nil
    @Published var arcCDPDebugLine: String = ""
    @Published var tabRuleDebugLine: String = ""
    @Published var axTabbedBundleIDs: Set<String> = []
    @Published var axTabOptInBundleIDs: Set<String> = []
    
    private var overlays: [CGWindowID: NSWindow] = [:]
    private var windowMap: [CGWindowID: TrackedWindow] = [:]
    private var redactionSources: [CGWindowID: RedactionSource] = [:]
    private var windowListTimer: Timer?
    private var arcCDPConnectTimer: Timer?
    private var overlayTimer: Timer?
    private var arcDevToolsPortCache: (port: Int?, timestamp: CFTimeInterval)?
    private var lastOverlayFrames: [CGWindowID: CGRect] = [:]
    private var lastOnscreenState: [CGWindowID: Bool] = [:]
    private var lastPreviewTime: [CGWindowID: CFAbsoluteTime] = [:]
    private var previewInFlight: Set<CGWindowID> = []
    private var cornerRadiusByWindowID: [CGWindowID: CGFloat] = [:]
    private var cornerRadiusInFlight: Set<CGWindowID> = []
    private var offscreenSince: [CGWindowID: CFTimeInterval] = [:]
    private var peekholeVisible: [CGWindowID: Bool] = [:]
    private var peekholeCenter: [CGWindowID: CGPoint] = [:]
    private var pendingDragWindowID: CGWindowID?
    private var draggingWindowID: CGWindowID?
    private var postDragWindowID: CGWindowID?
    private var postDragUntil: CFTimeInterval = 0
    private let previewQueue = DispatchQueue(label: "screenredactor.preview.queue", qos: .userInitiated)
    private let appleScriptQueue = DispatchQueue(label: "screenredactor.applescript.queue", qos: .utility)
    private let appleScriptQueueKey = DispatchSpecificKey<Void>()
    private var axObservers: [pid_t: AXObserver] = [:]
    private var axElementToWindowID: [UnsafeRawPointer: CGWindowID] = [:]
    private var axTrackedByPID: [pid_t: Set<CGWindowID>] = [:]
    private var axObservedAppPIDs: Set<pid_t> = []
    private var axPIDToAppElementKey: [pid_t: UnsafeRawPointer] = [:]
    private var axWindowByWindowID: [CGWindowID: AXUIElement] = [:]
    private var parentWindowByID: [CGWindowID: CGWindowID] = [:]
    private var activeTabURLByBundleID: [String: String] = [:]
    private var animateOnAddWindowIDs: Set<CGWindowID> = []
    private var animateOnRemoveWindowIDs: Set<CGWindowID> = []
    private var frontmostWindowByPID: [pid_t: CGWindowID] = [:]
    private var needsApplyDomainRules = true
    private var overlayTimerInterval: TimeInterval = Constants.overlayIntervalLow
    private var overlayHighFpsUntil: CFAbsoluteTime = 0
    private var isCleaningUp = false
    private var mouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var keyMonitor: Any?
    private var localKeyMonitor: Any?
    private var appActivateObserver: Any?
    private let domainRulesKey = "domainRules.v1"
    private let tabRulesKey = "tabRules.v1"
    private let urlRulesKey = "urlRules.v1"
    private let axTabOptInKey = "axTabOptIn.v1"
    private var tabRules: [String: Set<String>] = [:]
    private var urlRules: [String: Set<String>] = [:]
    private var lastTabRefresh: CFAbsoluteTime = 0
    private let tabRefreshInterval: CFAbsoluteTime = 0.05
    private let tabQueue = DispatchQueue(label: "screenredactor.tabs.queue", qos: .utility)
    private var pendingTabRefresh: DispatchWorkItem?
    private var lastInputTabRefresh: CFAbsoluteTime = 0
    private let windowListQueue = DispatchQueue(label: "screenredactor.windowlist.queue", qos: .utility)
    private var windowListInFlight = false
    private var windowListPending = false

    private struct CGWindowSnapshot {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let ownerName: String
        let title: String
        let bounds: CGRect
        let windowLayer: Int
        let isOnscreen: Bool
    }

    private struct AppInfo {
        let pid: pid_t
        let name: String
        let bundleID: String?
        let isRegular: Bool
    }

    private struct ResolvedSnapshot {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let displayPID: pid_t
        let displayName: String
        let bundleIdentifier: String?
        let title: String
        let bounds: CGRect
        let windowLayer: Int
        let isOnscreen: Bool
    }

    private struct WindowListUpdate {
        let snapshots: [ResolvedSnapshot]
        let parentWindowByID: [CGWindowID: CGWindowID]
        let childCounts: [CGWindowID: Int]
        let frontmostWindowByPID: [pid_t: CGWindowID]
    }

    // MARK: - Public API

    init() {
        loadDomainRules()
        loadTabRules()
        loadURLRules()
        loadAXTabOptIn()
        appleScriptQueue.setSpecific(key: appleScriptQueueKey, value: ())
    }
    
    func startTracking() {
        stopTracking()
        updateWindowList()
        startWindowListTimer()
        startAppActivationMonitor()
    }
    
    func stopTracking() {
        windowListTimer?.invalidate()
        windowListTimer = nil
        stopOverlayTimer()
        stopMouseMonitor()
        stopAppActivationMonitor()
        clearAllRedactions()
    }

    func setPreviewsEnabled(_ enabled: Bool) {
        if !enabled {
            previewImages.removeAll()
            lastPreviewTime.removeAll()
            previewInFlight.removeAll()
        }
    }

    // MARK: - Window List
    private func startWindowListTimer() {
        let timer = Timer(timeInterval: Constants.windowListInterval, repeats: true) { _ in
            Task { @MainActor in
                self.updateWindowList()
            }
        }
        windowListTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    
    // MARK: - Overlay Updates
    private func startOverlayTimer() {
        let timer = Timer(timeInterval: overlayTimerInterval, repeats: true) { _ in
            Task { @MainActor in
                self.updateOverlayPositions()
            }
        }
        overlayTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopOverlayTimer() {
        overlayTimer?.invalidate()
        overlayTimer = nil
    }

    private func ensureOverlayTimerRunning() {
        if overlayTimer == nil {
            startOverlayTimer()
        }
    }

    private func setOverlayTimerInterval(_ interval: TimeInterval) {
        if abs(overlayTimerInterval - interval) < 0.0001 { return }
        overlayTimerInterval = interval
        if overlayTimer != nil {
            stopOverlayTimer()
            startOverlayTimer()
        }
    }

    private func boostOverlayFPS(duration: TimeInterval = 0.5) {
        let now = CFAbsoluteTimeGetCurrent()
        overlayHighFpsUntil = max(overlayHighFpsUntil, now + duration)
        setOverlayTimerInterval(Constants.overlayIntervalHigh)
    }
    
    private func updateWindowList() {
        if windowListInFlight {
            windowListPending = true
            return
        }
        windowListInFlight = true
        windowListQueue.async { [weak self] in
            guard let self = self else { return }
            let update = Self.buildWindowListUpdate()
            Task { @MainActor in
                self.applyWindowListUpdate(update)
            }
        }
    }

    private func applyWindowListUpdate(_ update: WindowListUpdate?) {
        defer {
            windowListInFlight = false
            if windowListPending {
                windowListPending = false
                updateWindowList()
            }
        }
        guard let update = update else { return }

        let previousIDs = Set(windowMap.keys)
        parentWindowByID = update.parentWindowByID
        frontmostWindowByPID = update.frontmostWindowByPID
        let childCounts = update.childCounts

        var seenIDs = Set<CGWindowID>()
        var shouldResort = false

        for snapshot in update.snapshots {
            let isRedacted = overlays[snapshot.windowID] != nil
            let effectiveLayer = snapshot.windowLayer <= 0 ? NSWindow.Level.normal.rawValue : snapshot.windowLayer
            seenIDs.insert(snapshot.windowID)

            if let existing = windowMap[snapshot.windowID] {
                if existing.title != snapshot.title { shouldResort = true }
                existing.title = snapshot.title
                existing.ownerName = snapshot.displayName
                existing.bounds = snapshot.bounds
                existing.windowLayer = effectiveLayer
                existing.isOnscreen = snapshot.isOnscreen
                existing.isRedacted = isRedacted
                existing.ownerPID = snapshot.ownerPID
                existing.axPID = snapshot.displayPID
                existing.bundleIdentifier = snapshot.bundleIdentifier
                existing.parentWindowID = parentWindowByID[snapshot.windowID]
                existing.childWindowCount = childCounts[snapshot.windowID] ?? 0
            } else {
                shouldResort = true
                let window = TrackedWindow(
                    windowID: snapshot.windowID,
                    title: snapshot.title,
                    ownerName: snapshot.displayName,
                    ownerPID: snapshot.ownerPID,
                    axPID: snapshot.displayPID,
                    bundleIdentifier: snapshot.bundleIdentifier,
                    bounds: snapshot.bounds,
                    isRedacted: isRedacted,
                    windowLayer: effectiveLayer,
                    isOnscreen: snapshot.isOnscreen
                )
                window.parentWindowID = parentWindowByID[snapshot.windowID]
                window.childWindowCount = childCounts[snapshot.windowID] ?? 0
                windowMap[snapshot.windowID] = window
            }
        }

        // Remove windows that no longer exist
        let removedIDs = Set(windowMap.keys).subtracting(seenIDs)
        for removedID in removedIDs {
            if overlays[removedID] != nil {
                removeRedaction(for: removedID)
            }
            windowMap.removeValue(forKey: removedID)
            lastOverlayFrames.removeValue(forKey: removedID)
            lastOnscreenState.removeValue(forKey: removedID)
            lastPreviewTime.removeValue(forKey: removedID)
            previewInFlight.remove(removedID)
            previewImages.removeValue(forKey: removedID)
            removeAXTracking(for: removedID)
        }

        let currentIDs = Set(windowMap.keys)
        if currentIDs != previousIDs {
            needsApplyDomainRules = true
            shouldResort = true
        }

        if shouldResort {
            let sorted = windowMap.values.sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
            let newOrder = sorted.map(\.windowID)
            let currentOrder = availableWindows.map(\.windowID)
            if newOrder != currentOrder {
                availableWindows = sorted
            }
        }

        redactedCount = overlays.count
        maybeRefreshBrowserTabs()
        applyDomainRulesIfNeeded()
    }

    private nonisolated static func buildWindowListUpdate() -> WindowListUpdate? {
        return autoreleasepool {
            guard let windowList = CGWindowListCopyWindowInfo(.excludeDesktopElements, kCGNullWindowID) as? [[String: Any]] else {
                return nil
            }

            let runningApps = NSWorkspace.shared.runningApplications
            var appInfoByPID: [pid_t: AppInfo] = [:]
            for app in runningApps {
                let info = AppInfo(
                    pid: app.processIdentifier,
                    name: app.localizedName ?? "",
                    bundleID: app.bundleIdentifier,
                    isRegular: app.activationPolicy == .regular
                )
                appInfoByPID[info.pid] = info
            }

            let regularApps = runningApps.filter { $0.activationPolicy == .regular }
            let cgSnapshots = Self.buildCGSnapshots(windowList)
            let axWindowIDs = Self.axWindowIDsByPID(regularApps)
            var windowIDToDisplayPID: [CGWindowID: pid_t] = [:]
            for (pid, ids) in axWindowIDs {
                for windowID in ids {
                    windowIDToDisplayPID[windowID] = pid
                }
            }
            let regularPIDs = Set(regularApps.map(\.processIdentifier))
            let parentWindowByID = Self.computeParentMap(
                snapshots: cgSnapshots,
                windowIDToDisplayPID: windowIDToDisplayPID,
                regularPIDs: regularPIDs
            )
            let childCounts = Self.childCountByParent(parentWindowByID)
            let frontmostWindowByPID = Self.frontmostWindowIDsByPID(windowList)

            var resolved: [ResolvedSnapshot] = []
            resolved.reserveCapacity(cgSnapshots.count)
            for snapshot in cgSnapshots {
                let displayPID: pid_t?
                if let info = appInfoByPID[snapshot.ownerPID], info.isRegular {
                    displayPID = snapshot.ownerPID
                } else if let mappedPID = windowIDToDisplayPID[snapshot.windowID] {
                    displayPID = mappedPID
                } else {
                    displayPID = nil
                }

                guard let displayPID = displayPID,
                      let displayInfo = appInfoByPID[displayPID] else {
                    continue
                }

                if let allowed = axWindowIDs[displayPID],
                   !allowed.isEmpty,
                   !allowed.contains(snapshot.windowID) {
                    continue
                }

                let displayName = displayInfo.name.isEmpty ? snapshot.ownerName : displayInfo.name
                let bundleIdentifier = displayInfo.bundleID
                resolved.append(
                    ResolvedSnapshot(
                        windowID: snapshot.windowID,
                        ownerPID: snapshot.ownerPID,
                        displayPID: displayPID,
                        displayName: displayName,
                        bundleIdentifier: bundleIdentifier,
                        title: snapshot.title,
                        bounds: snapshot.bounds,
                        windowLayer: snapshot.windowLayer,
                        isOnscreen: snapshot.isOnscreen
                    )
                )
            }

            return WindowListUpdate(
                snapshots: resolved,
                parentWindowByID: parentWindowByID,
                childCounts: childCounts,
                frontmostWindowByPID: frontmostWindowByPID
            )
        }
    }

    private nonisolated static func computeParentMap(
        snapshots: [CGWindowSnapshot],
        windowIDToDisplayPID: [CGWindowID: pid_t],
        regularPIDs: Set<pid_t>
    ) -> [CGWindowID: CGWindowID] {
        var result: [CGWindowID: CGWindowID] = [:]

        var snapshotsByDisplayPID: [pid_t: [CGWindowSnapshot]] = [:]
        for snapshot in snapshots {
            let displayPID: pid_t?
            if let mapped = windowIDToDisplayPID[snapshot.windowID] {
                displayPID = mapped
            } else if regularPIDs.contains(snapshot.ownerPID) {
                displayPID = snapshot.ownerPID
            } else {
                displayPID = nil
            }
            guard let displayPID = displayPID else { continue }
            snapshotsByDisplayPID[displayPID, default: []].append(snapshot)
        }

        for (_, candidates) in snapshotsByDisplayPID {
            
            guard candidates.count > 1 else { continue }

            for child in candidates {
                let childArea = child.bounds.width * child.bounds.height
                guard childArea > 0 else { continue }

                var bestParent: CGWindowSnapshot?
                var bestArea: CGFloat = 0

                for parent in candidates where parent.windowID != child.windowID {
                    if parent.windowLayer > child.windowLayer + 1 {
                        continue
                    }
                    let parentArea = parent.bounds.width * parent.bounds.height
                    if parentArea < childArea * 1.15 { continue }
                    let intersection = parent.bounds.intersection(child.bounds)
                    if intersection.isNull { continue }
                    let intersectionArea = intersection.width * intersection.height
                    let coverage = intersectionArea / childArea
                    let overlapOfParent = intersectionArea / max(parentArea, 1)
                    if coverage >= 0.9 && parentArea > bestArea {
                        if overlapOfParent < 0.2 && parentArea > childArea * 1.6 {
                            continue
                        }
                        bestArea = parentArea
                        bestParent = parent
                    }
                }

                if let bestParent = bestParent {
                    result[child.windowID] = bestParent.windowID
                }
            }
        }

        return result
    }

    private func canonicalWindowID(_ windowID: CGWindowID) -> CGWindowID {
        parentWindowByID[windowID] ?? windowID
    }

    private nonisolated static func childCountByParent(_ map: [CGWindowID: CGWindowID]) -> [CGWindowID: Int] {
        var counts: [CGWindowID: Int] = [:]
        for (_, parentID) in map {
            counts[parentID, default: 0] += 1
        }
        return counts
    }

    private nonisolated static func buildCGSnapshots(_ windowList: [[String: Any]]) -> [CGWindowSnapshot] {
        var snapshots: [CGWindowSnapshot] = []
        for windowInfo in windowList {
            guard let windowID = windowInfo[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = windowInfo[kCGWindowBounds as String] as? [String: Any],
                  let x = bounds["X"] as? Double,
                  let y = bounds["Y"] as? Double,
                  let width = bounds["Width"] as? Double,
                  let height = bounds["Height"] as? Double,
                  let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? pid_t else {
                continue
            }

            let ownerName = windowInfo[kCGWindowOwnerName as String] as? String ?? ""
            if ownerName.contains("ScreenRedactorPro") {
                continue
            }

            if width < Constants.minWindowWidth || height < Constants.minWindowHeight {
                continue
            }

            let title = windowInfo[kCGWindowName as String] as? String ?? ownerName
            let rect = CGRect(x: x, y: y, width: width, height: height)
            let windowLayer = windowInfo[kCGWindowLayer as String] as? Int ?? 0
            let isOnscreen = windowInfo[kCGWindowIsOnscreen as String] as? Bool ?? true
            let alpha = windowInfo[kCGWindowAlpha as String] as? Double ?? 1.0

            if alpha <= 0.01 {
                continue
            }

            snapshots.append(
                CGWindowSnapshot(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    ownerName: ownerName,
                    title: title,
                    bounds: rect,
                    windowLayer: windowLayer,
                    isOnscreen: isOnscreen
                )
            )
        }
        return snapshots
    }

    private nonisolated static func frontmostWindowIDsByPID(_ windowList: [[String: Any]]) -> [pid_t: CGWindowID] {
        var result: [pid_t: CGWindowID] = [:]
        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? Double,
                  let height = bounds["Height"] as? Double else {
                continue
            }
            if width < Constants.minWindowWidth || height < Constants.minWindowHeight {
                continue
            }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            if alpha <= 0.01 {
                continue
            }
            if result[ownerPID] == nil {
                result[ownerPID] = windowID
            }
        }
        return result
    }

    private nonisolated static func axWindowIDsByPID(_ regularApps: [NSRunningApplication]) -> [pid_t: Set<CGWindowID>] {
        guard AXIsProcessTrusted() else { return [:] }
        var result: [pid_t: Set<CGWindowID>] = [:]

        for app in regularApps {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
            guard status == .success, let axWindows = windowsRef as? [AXUIElement] else { continue }

            var ids: Set<CGWindowID> = []
            for axWindow in axWindows {
                if let id = Self.axWindowID(axWindow), id != 0 {
                    ids.insert(id)
                }
            }
            if !ids.isEmpty {
                result[app.processIdentifier] = ids
            }
        }

        return result
    }
    
    func toggleRedaction(for window: TrackedWindow) {
        if window.isRedacted {
            markAnimateOnRemove(windowID: window.windowID)
            removeRedaction(for: window.windowID)
            window.isRedacted = false
        } else {
            markAnimateOnAdd(windowID: window.windowID)
            addRedaction(for: window, source: .manual)
            window.isRedacted = true
        }
    }

    func tabs(forBundleID bundleIdentifier: String) -> [BrowserTab] {
        browserTabsByBundleID[bundleIdentifier] ?? []
    }

    func urlRules(for bundleIdentifier: String) -> [String] {
        let rules = urlRules[bundleIdentifier] ?? []
        let display = rules.compactMap { displayURLRule($0) }
        return display.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func addURLRule(bundleIdentifier: String, urlString: String) {
        guard let rule = normalizeURLRuleInput(urlString) else { return }
        var rules = urlRules[bundleIdentifier] ?? []
        if rules.contains(rule) { return }
        rules.insert(rule)
        urlRules[bundleIdentifier] = rules
        persistURLRules()
        needsApplyDomainRules = true
        applyDomainRulesIfNeeded()
    }

    func removeURLRule(bundleIdentifier: String, displayURL: String) {
        guard let rule = normalizeURLRuleInput(displayURL) else { return }
        guard var rules = urlRules[bundleIdentifier] else { return }
        rules.remove(rule)
        if rules.isEmpty {
            urlRules.removeValue(forKey: bundleIdentifier)
        } else {
            urlRules[bundleIdentifier] = rules
        }
        persistURLRules()
        needsApplyDomainRules = true
        applyDomainRulesIfNeeded()
    }

    func isAXTabEligible(bundleID: String) -> Bool {
        !Self.domainRuleSupportedBundleIDs.contains(bundleID)
            && !Self.tabListSupportedBundleIDs.contains(bundleID)
    }

    func isAXTabOptIn(bundleID: String) -> Bool {
        axTabOptInBundleIDs.contains(bundleID)
    }

    func setAXTabOptIn(bundleID: String, enabled: Bool) {
        let changed: Bool
        if enabled {
            changed = axTabOptInBundleIDs.insert(bundleID).inserted
        } else {
            changed = axTabOptInBundleIDs.remove(bundleID) != nil
        }

        guard changed else { return }
        persistAXTabOptIn()

        if !enabled {
            browserTabsByBundleID[bundleID] = []
            activeTabURLByBundleID.removeValue(forKey: bundleID)
            axTabbedBundleIDs.remove(bundleID)
        }

        forceRefreshBrowserTabs()
    }

    func isTabRuleEnabled(tab: BrowserTab) -> Bool {
        guard let rules = tabRules[tab.bundleIdentifier], !rules.isEmpty else { return false }
        let hasExplicit = rules.contains { rule in
            switch parseTabRule(rule) {
            case .tab?, .tabID?, .urlTitle?:
                return true
            default:
                return false
            }
        }
        if hasExplicit {
            return rulesMatchingTab(tab: tab, rules: rules).contains { rule in
                switch parseTabRule(rule) {
                case .tab?, .tabID?, .urlTitle?:
                    return true
                default:
                    return false
                }
            }
        }
        return tabRuleApplies(tab: tab, rules: rules)
    }

    func toggleTabRule(tab: BrowserTab) {
        guard let key = tabRuleKey(for: tab) else { return }
        let existingRules = tabRules[tab.bundleIdentifier] ?? []
        let existingMatching = rulesMatchingTab(tab: tab, rules: existingRules)
        let wasEnabled = existingRules.contains(key) || !existingMatching.isEmpty
        if var rules = tabRules[tab.bundleIdentifier] {
            let matching = rulesMatchingTab(tab: tab, rules: rules)
            if rules.contains(key) || !matching.isEmpty {
                rules.subtract(matching)
                rules.remove(key)
            } else {
                // If we are adding a per-tab rule, drop matching URL rules so other tabs don't mirror it.
                if case .tab = parseTabRule(key) ?? .url("") {
                    let toRemove = rules.filter { rule in
                        if case .url = parseTabRule(rule) {
                            return tabRuleApplies(tab: tab, rules: [rule])
                        }
                        return false
                    }
                    rules.subtract(toRemove)
                } else if case .tabID = parseTabRule(key) ?? .url("") {
                    let toRemove = rules.filter { rule in
                        if case .url = parseTabRule(rule) {
                            return tabRuleApplies(tab: tab, rules: [rule])
                        }
                        return false
                    }
                    rules.subtract(toRemove)
                } else if case .urlTitle = parseTabRule(key) ?? .url("") {
                    let toRemove = rules.filter { rule in
                        if case .url = parseTabRule(rule) {
                            return tabRuleApplies(tab: tab, rules: [rule])
                        }
                        return false
                    }
                    rules.subtract(toRemove)
                }
                rules.insert(key)
            }
            if rules.isEmpty {
                tabRules.removeValue(forKey: tab.bundleIdentifier)
            } else {
                tabRules[tab.bundleIdentifier] = rules
            }
        } else {
            tabRules[tab.bundleIdentifier] = [key]
        }
        let matchedWindowIDs = windowIDsForTabSelection(tab: tab)
        if wasEnabled {
            for windowID in matchedWindowIDs {
                markAnimateOnRemove(windowID: windowID)
            }
        } else {
            for windowID in matchedWindowIDs {
                markAnimateOnAdd(windowID: windowID)
            }
        }
        persistTabRules()
        needsApplyDomainRules = true
        applyDomainRulesIfNeeded()
    }

    func forceRefreshBrowserTabs() {
        lastTabRefresh = 0
        maybeRefreshBrowserTabs()
    }

    func relaunchArcWithCDP() {
        let arcBundleID = "company.thebrowser.Browser"
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: arcBundleID) else { return }

        let config = NSWorkspace.OpenConfiguration()
        config.arguments = ["--remote-debugging-port=9222", "--remote-allow-origins=*"]
        config.activates = true

        let running = NSRunningApplication.runningApplications(withBundleIdentifier: arcBundleID)
        if running.isEmpty {
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
            startArcCDPConnectProbe()
            return
        }

        for app in running {
            app.terminate()
        }

        var attempts = 0
        func launchWhenReady() {
            let stillRunning = NSRunningApplication
                .runningApplications(withBundleIdentifier: arcBundleID)
                .contains { !$0.isTerminated }
            if !stillRunning || attempts >= 15 {
                NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
                startArcCDPConnectProbe()
                return
            }
            attempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                launchWhenReady()
            }
        }
        launchWhenReady()
    }

    private func startArcCDPConnectProbe() {
        arcCDPConnectTimer?.invalidate()
        var remaining = 20
        arcCDPConnectTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self = self else {
                timer.invalidate()
                return
            }
            remaining -= 1
            self.forceRefreshBrowserTabs()
            if remaining <= 0 {
                timer.invalidate()
            }
        }
    }

    func bundleManualRedactionOn(bundleIdentifier: String) -> Bool {
        let windows = availableWindows.filter { $0.bundleIdentifier == bundleIdentifier }
        return windows.contains { redactionSources[$0.windowID] == .manual }
    }

    func toggleBundleManualRedaction(bundleIdentifier: String) {
        let windows = availableWindows.filter { $0.bundleIdentifier == bundleIdentifier }
        let hasManual = windows.contains { redactionSources[$0.windowID] == .manual }
        if hasManual {
            for window in windows where redactionSources[window.windowID] == .manual {
                markAnimateOnRemove(windowID: window.windowID)
                removeRedaction(for: window.windowID)
                window.isRedacted = false
            }
        } else {
            for window in windows where overlays[window.windowID] == nil {
                markAnimateOnAdd(windowID: window.windowID)
                addRedaction(for: window, source: .manual)
                window.isRedacted = true
            }
        }
    }

    func domainRule(for bundleIdentifier: String) -> String? {
        domainRules[bundleIdentifier]
    }

    func setDomainRule(bundleIdentifier: String, domain: String?) {
        let normalized = normalizeDomain(domain)
        if let value = normalized, !value.isEmpty {
            domainRules[bundleIdentifier] = value
        } else {
            domainRules.removeValue(forKey: bundleIdentifier)
        }
        persistDomainRules()
        needsApplyDomainRules = true
        applyDomainRulesIfNeeded()
    }
    
    private func addRedaction(for window: TrackedWindow, source: RedactionSource) {
        // Remove existing overlay if any
        removeRedaction(for: window.windowID)
        
        // Initial placement: use CG window bounds (includes title bar / standard framing)
        var sourceBounds = Self.windowInfoSnapshot(for: window.windowID)?.bounds ?? window.bounds
        sourceBounds = coverBounds(windowID: window.windowID, cgBounds: sourceBounds)
        let correctedBounds = correctedBounds(forBounds: sourceBounds)
        
        // Create overlay window with minimal configuration
        let overlay = NSWindow()
        overlay.setFrame(correctedBounds, display: false)
        overlay.styleMask = [.borderless]
        overlay.backingType = .buffered
        overlay.level = NSWindow.Level(rawValue: window.windowLayer)
        overlay.animationBehavior = .none
        // Keep the window itself transparent; the content view draws the rounded overlay
        overlay.backgroundColor = .clear
        overlay.isOpaque = false
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.isReleasedWhenClosed = false  // Prevent automatic release
        
        overlay.collectionBehavior = [.canJoinAllSpaces, .stationary]
        
        // Create peekhole-capable overlay view
        let view = PeekholeOverlayView(frame: CGRect(origin: .zero, size: correctedBounds.size))
        view.autoresizingMask = [.width, .height]
        view.overlayColor = NSColor.black.withAlphaComponent(Constants.overlayAlpha)
        view.cornerRadius = cornerRadius(for: window.windowID)
        
        // Add text
        let text = NSTextField(labelWithString: Constants.overlayLabel)
        text.textColor = .white
        text.backgroundColor = .clear
        text.alignment = .center
        text.font = NSFont.boldSystemFont(ofSize: Constants.overlayFontSize)
        text.isEditable = false
        text.isBordered = false
        text.translatesAutoresizingMaskIntoConstraints = false
        text.identifier = NSUserInterfaceItemIdentifier("redactionLabel")
        
        view.addSubview(text)
        NSLayoutConstraint.activate([
            text.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            text.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            text.widthAnchor.constraint(equalTo: view.widthAnchor)
        ])
        overlay.contentView = view
        updateOverlayAppearance(for: window.windowID)
        
        // Show overlay relative to the target window (avoid popping above other apps).
        orderOverlayInitial(windowID: window.windowID, overlay: overlay, ownerPID: window.ownerPID, isOnscreen: window.isOnscreen)
        let shouldAnimate = window.isOnscreen && shouldAnimateAdd(windowID: window.windowID)
        overlay.alphaValue = shouldAnimate ? 0.0 : 1.0
        lastOverlayFrames[window.windowID] = correctedBounds

        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Constants.redactionFadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                overlay.animator().alphaValue = 1.0
            }
        }
        
        // Store it
        overlays[window.windowID] = overlay
        redactionSources[window.windowID] = source
        redactedCount = overlays.count
        ensureOverlayTimerRunning()
        startMouseMonitor()
        startKeyMonitor()

        let attached = attachAXTracking(for: window)
        if !attached {
            retryAttachAXTracking(for: window.windowID, remainingAttempts: 3)
        }
        requestCornerRadius(for: window.windowID)
    }
    
    private func removeRedaction(for windowID: CGWindowID) {
        guard !isCleaningUp, let overlay = overlays[windowID] else { return }
        
        // Remove from dictionary first
        overlays.removeValue(forKey: windowID)
        lastOverlayFrames.removeValue(forKey: windowID)
        lastOnscreenState.removeValue(forKey: windowID)
        cornerRadiusByWindowID.removeValue(forKey: windowID)
        cornerRadiusInFlight.remove(windowID)
        offscreenSince.removeValue(forKey: windowID)
        peekholeVisible.removeValue(forKey: windowID)
        peekholeCenter.removeValue(forKey: windowID)
        redactionSources.removeValue(forKey: windowID)
        if pendingDragWindowID == windowID {
            pendingDragWindowID = nil
        }
        if draggingWindowID == windowID {
            draggingWindowID = nil
        }
        if postDragWindowID == windowID {
            postDragWindowID = nil
            postDragUntil = 0
        }
        axWindowByWindowID.removeValue(forKey: windowID)
        removeAXTracking(for: windowID)
        redactedCount = overlays.count
        if overlays.isEmpty {
            stopOverlayTimer()
            stopMouseMonitor()
            stopKeyMonitor()
        }
        
        let shouldAnimate = shouldAnimateRemove(windowID: windowID)
        // Fade out, then close
        if overlay.isVisible, shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Constants.redactionFadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                overlay.animator().alphaValue = 0.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Constants.redactionFadeDuration) { [weak overlay] in
                overlay?.orderOut(nil)
                overlay?.contentView = nil
                overlay?.close()
            }
        } else {
            overlay.orderOut(nil)
            overlay.alphaValue = 0.0
            DispatchQueue.main.async { [weak overlay] in
                overlay?.contentView = nil
                overlay?.close()
            }
        }
        
    }
    
    func clearAllRedactions() {
        isCleaningUp = true
        defer { isCleaningUp = false }
        
        // Get all overlays
        let allOverlays = Array(overlays.values)
        
        // Clear dictionary
        overlays.removeAll()
        lastOverlayFrames.removeAll()
        lastOnscreenState.removeAll()
        lastPreviewTime.removeAll()
        previewInFlight.removeAll()
        previewImages.removeAll()
        redactionSources.removeAll()
        cornerRadiusByWindowID.removeAll()
        cornerRadiusInFlight.removeAll()
        offscreenSince.removeAll()
        peekholeVisible.removeAll()
        peekholeCenter.removeAll()
        pendingDragWindowID = nil
        draggingWindowID = nil
        postDragWindowID = nil
        postDragUntil = 0
        axWindowByWindowID.removeAll()
        clearAXTracking()
        redactedCount = 0
        stopOverlayTimer()
        stopMouseMonitor()
        
        // Hide all overlays
        for overlay in allOverlays {
            overlay.orderOut(nil)
        }
        
        // Clean up after a delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            for overlay in allOverlays {
                overlay.contentView = nil
                overlay.close()
            }
        }
        
        // Update all windows
        for window in availableWindows {
            window.isRedacted = false
        }
    }
    
    private func updateOverlayPositions() {
        guard !overlays.isEmpty else { return }
        // REVERT POINT: Keep overlays visible even when ScreenRedactorPro is active.
        // Description: Avoid hiding redactions when the app is on top; hiding breaks core use-case.
        let appIsActive = NSApplication.shared.isActive
        let mouse = currentMouseLocation()
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let frontmostRedactedID = appIsActive ? nil : frontmostRedactedWindowID(frontmostPID: frontmostPID)
        let activeDragID = draggingWindowID ?? pendingDragWindowID
        let now = CFAbsoluteTimeGetCurrent()
        let isPostDragActive = now < postDragUntil
        let postDragID = isPostDragActive ? postDragWindowID : nil
        let isDraggingAny = activeDragID != nil || postDragID != nil
        if isDraggingAny || frontmostRedactedID != nil {
            boostOverlayFPS(duration: 0.3)
        } else if now >= overlayHighFpsUntil {
            setOverlayTimerInterval(Constants.overlayIntervalLow)
        }
        
        for (windowID, overlay) in overlays {
            let canonicalID = canonicalWindowID(windowID)
            if canonicalID != windowID, overlays[canonicalID] != nil {
                // Parent overlay is active; suppress child overlays to avoid peekhole glitches.
                overlay.orderOut(nil)
                lastOnscreenState[windowID] = false
                peekholeVisible[windowID] = false
                if let view = overlay.contentView as? PeekholeOverlayView {
                    view.holeCenter = nil
                }
                continue
            }
            let isFrontmostRedacted = windowID == frontmostRedactedID
            let isActiveDragWindow = windowID == activeDragID || windowID == postDragID
            let bounds: CGRect
            let windowLayer: Int
            let isOnscreen: Bool
            if (isActiveDragWindow || isFrontmostRedacted),
               let info = windowInfo(for: windowID) {
                // Use live window info during drags or when the redacted window just became frontmost
                // to avoid lag from cached list updates.
                bounds = info.bounds
                windowLayer = info.windowLayer
                isOnscreen = info.isOnscreen
            } else if let tracked = windowMap[windowID] {
                bounds = tracked.bounds
                windowLayer = tracked.windowLayer
                isOnscreen = tracked.isOnscreen
            } else if let info = windowInfo(for: windowID) {
                bounds = info.bounds
                windowLayer = info.windowLayer
                isOnscreen = info.isOnscreen
            } else {
                handlePossiblyOffscreen(windowID: windowID, overlay: overlay)
                continue
            }

            if !isBoundsVisible(bounds) {
                overlay.orderOut(nil)
                lastOnscreenState[windowID] = false
                offscreenSince[windowID] = now
                continue
            }

            if !isOnscreen {
                if isActiveDragWindow {
                    // Some windows report briefly offscreen at drag start; keep overlay alive.
                } else {
                handlePossiblyOffscreen(windowID: windowID, overlay: overlay)
                continue
                }
            }
            
            offscreenSince.removeValue(forKey: windowID)
            
            if let axWindow = axWindowByWindowID[windowID],
               let axFrame = axFrame(axWindow) {
                let axCover = coverBounds(windowID: windowID, cgBounds: bounds, axBounds: axFrame)
                let correctedBoundsRect = correctedBounds(forBounds: axCover)
                let tolerance = isDraggingAny ? 0 : Constants.frameUpdateTolerance
                if framesDiffer(lastOverlayFrames[windowID], correctedBoundsRect, tolerance: tolerance) {
                    overlay.setFrame(correctedBoundsRect, display: false)
                    lastOverlayFrames[windowID] = correctedBoundsRect
                }
            } else {
                let correctedBoundsRect = correctedBounds(forBounds: coverBounds(windowID: windowID, cgBounds: bounds))
                let tolerance = isDraggingAny ? 0 : Constants.frameUpdateTolerance
                if framesDiffer(lastOverlayFrames[windowID], correctedBoundsRect, tolerance: tolerance) {
                    overlay.setFrame(correctedBoundsRect, display: false)
                    lastOverlayFrames[windowID] = correctedBoundsRect
                }
            }
            updateOverlayAppearance(for: windowID)
            if frontmostRedactedID == windowID {
                updatePeekhole(for: windowID, overlay: overlay, mouse: mouse)
            } else {
                peekholeVisible[windowID] = false
                peekholeCenter[windowID] = nil
                if let view = overlay.contentView as? PeekholeOverlayView {
                    view.holeCenter = nil
                }
            }
            
            let baseLevel = NSWindow.Level(rawValue: windowLayer)
            let isDragging = windowID == activeDragID
            let targetLevel: NSWindow.Level = (isFrontmostRedacted || isDragging) ? .floating : baseLevel
            if overlay.level != targetLevel {
                overlay.level = targetLevel
            }

            if isFrontmostRedacted || isDragging {
                orderOverlay(windowID: windowID, overlay: overlay, reschedule: true)
            } else {
                let wasOnscreen = lastOnscreenState[windowID] ?? false
                if !wasOnscreen {
                    // Reassert when a window returns onscreen.
                    overlay.order(.above, relativeTo: Int(windowID))
                    lastOnscreenState[windowID] = true
                } else {
                    // Keep overlay attached to its window's z-order.
                    overlay.order(.above, relativeTo: Int(windowID))
                    lastOnscreenState[windowID] = true
                }
            }
        }
        forcePeekholeRefresh(targetWindowID: frontmostRedactedID)
    }

    private func orderOverlayInitial(windowID: CGWindowID, overlay: NSWindow, ownerPID: pid_t, isOnscreen: Bool) {
        guard isOnscreen else {
            overlay.orderOut(nil)
            return
        }
        overlay.order(.above, relativeTo: Int(windowID))
        lastOnscreenState[windowID] = true
    }

    private func orderOverlay(windowID: CGWindowID, overlay: NSWindow, reschedule: Bool = false) {
        // Never elevate overlays while our app is active (prevents popping above other apps)
        if NSApplication.shared.isActive {
            return
        }
        overlay.order(.above, relativeTo: Int(windowID))
        lastOnscreenState[windowID] = true

        guard reschedule else { return }
        let delay = Constants.clickReorderDelay
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak overlay] in
            guard let self = self, let overlay = overlay else { return }
            guard self.overlays[windowID] === overlay else { return }
            if NSApplication.shared.isActive {
                return
            }
            overlay.order(.above, relativeTo: Int(windowID))
            self.lastOnscreenState[windowID] = true
        }
    }

    private func boostedLevel(for base: NSWindow.Level) -> NSWindow.Level {
        NSWindow.Level(rawValue: base.rawValue + 1)
    }

    private func framesDiffer(_ previous: CGRect?, _ current: CGRect, tolerance: CGFloat) -> Bool {
        guard let previous = previous else { return true }
        return abs(previous.minX - current.minX) > tolerance
            || abs(previous.minY - current.minY) > tolerance
            || abs(previous.width - current.width) > tolerance
            || abs(previous.height - current.height) > tolerance
    }

    private func frontmostRedactedWindowID(frontmostPID: pid_t?) -> CGWindowID? {
        guard let frontmostPID = frontmostPID else { return nil }
        let myPID = ProcessInfo.processInfo.processIdentifier
        guard frontmostPID != myPID else { return nil }
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t else { continue }
            guard ownerPID == frontmostPID else { continue }
            guard let windowID = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            let canonicalID = canonicalWindowID(windowID)
            if overlays[canonicalID] != nil {
                return canonicalID
            }
        }
        return nil
    }


    private func handlePossiblyOffscreen(windowID: CGWindowID, overlay: NSWindow) {
        let now = CFAbsoluteTimeGetCurrent()
        let firstSeen = offscreenSince[windowID] ?? now
        offscreenSince[windowID] = firstSeen
        if now - firstSeen >= Constants.offscreenGraceSeconds {
            overlay.orderOut(nil)
            lastOnscreenState[windowID] = false
        }
    }
    
    // MARK: - Previews
    func previewImage(for windowID: CGWindowID) -> CGImage? {
        previewImages[windowID]
    }

    func requestPreview(for window: TrackedWindow, enabled: Bool) {
        guard enabled else { return }
        guard CGPreflightScreenCaptureAccess() else { return }
        let windowID = window.windowID
        let now = CFAbsoluteTimeGetCurrent()
        if let last = lastPreviewTime[windowID], now - last < Constants.previewRefreshInterval {
            return
        }
        if previewInFlight.contains(windowID) {
            return
        }

        previewInFlight.insert(windowID)
        let candidateIDs = previewCandidateIDs(for: windowID)
        previewQueue.async { [weak self] in
            guard let self = self else { return }
            let image = self.capturePreviewImage(candidateIDs: candidateIDs)
            DispatchQueue.main.async {
                self.previewInFlight.remove(windowID)
                if let image = image {
                    self.lastPreviewTime[windowID] = now
                    self.previewImages[windowID] = image
                    self.trimPreviewCacheIfNeeded()
                } else {
                    self.lastPreviewTime[windowID] = now - Constants.previewRefreshInterval + 0.1
                }
            }
        }
    }

    private func trimPreviewCacheIfNeeded() {
        let count = previewImages.count
        guard count > Constants.maxPreviewImages else { return }
        let excess = count - Constants.maxPreviewImages
        let sorted = lastPreviewTime.sorted { $0.value < $1.value }
        for (id, _) in sorted.prefix(excess) {
            previewImages.removeValue(forKey: id)
            lastPreviewTime.removeValue(forKey: id)
        }
    }

    private func previewCandidateIDs(for windowID: CGWindowID) -> [CGWindowID] {
        var candidates: [CGWindowID] = [windowID]
        if let parent = parentWindowByID[windowID], parent != windowID {
            candidates.append(parent)
        }
        let canonical = canonicalWindowID(windowID)
        if !candidates.contains(canonical) {
            candidates.append(canonical)
        }
        if let pid = windowMap[windowID]?.ownerPID {
            if let focused = focusedWindowID(for: pid), !candidates.contains(focused) {
                candidates.append(focused)
            }
            if let largest = largestWindowID(for: pid), !candidates.contains(largest) {
                candidates.append(largest)
            }
            if let frontmost = frontmostWindowIDsByPID()[pid], !candidates.contains(frontmost) {
                candidates.append(frontmost)
            }
        }
        return candidates
    }

    private nonisolated func capturePreviewImage(candidateIDs: [CGWindowID]) -> CGImage? {
        let optionSets: [CGWindowImageOption] = [
            [.boundsIgnoreFraming, .bestResolution],
            [.boundsIgnoreFraming, .nominalResolution],
            [.boundsIgnoreFraming],
            [.bestResolution],
            []
        ]
        for id in candidateIDs {
            for options in optionSets {
                if let image = CGWindowListCreateImage(.null, .optionIncludingWindow, id, options) {
                    return image
                }
            }
        }
        return nil
    }

    private func correctedBounds(forBounds bounds: CGRect) -> CGRect {
        let globalMaxY = NSScreen.screens.map(\.frame.maxY).max() ?? (NSScreen.main?.frame.maxY ?? 0)
        let convertedY = globalMaxY - bounds.height - bounds.minY
        return CGRect(x: bounds.minX, y: convertedY, width: bounds.width, height: bounds.height)
    }

    private func isBoundsVisible(_ bounds: CGRect) -> Bool {
        if bounds.width < Constants.minWindowWidth || bounds.height < Constants.minWindowHeight {
            return false
        }
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let inter = bounds.intersection(screen.frame)
            if !inter.isNull {
                bestArea = max(bestArea, inter.width * inter.height)
            }
        }
        let minArea = CGFloat(Constants.minWindowWidth * Constants.minWindowHeight) * 0.4
        return bestArea >= minArea
    }
    
    private func windowInfo(for windowID: CGWindowID) -> (bounds: CGRect, windowLayer: Int, isOnscreen: Bool)? {
        guard let windowList = CGWindowListCopyWindowInfo([.optionIncludingWindow, .excludeDesktopElements], windowID) as? [[String: Any]],
              let info = windowList.first,
              let bounds = info[kCGWindowBounds as String] as? [String: Any],
              let x = bounds["X"] as? Double,
              let y = bounds["Y"] as? Double,
              let width = bounds["Width"] as? Double,
              let height = bounds["Height"] as? Double else {
            return nil
        }
        
        let rect = CGRect(x: x, y: y, width: width, height: height)
        var layer = info[kCGWindowLayer as String] as? Int ?? 0
        if layer <= 0 {
            layer = NSWindow.Level.normal.rawValue
        }
        let onscreen = info[kCGWindowIsOnscreen as String] as? Bool ?? true
        return (rect, layer, onscreen)
    }

    // MARK: - Accessibility Tracking
    private static let axCallback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon = refcon else { return }
        let manager = Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue()
        Task { @MainActor in
            manager.handleAXNotification(element: element, notification: notification as String)
        }
    }
    
    @discardableResult
    private func attachAXTracking(for window: TrackedWindow) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        
        let appElement = AXUIElementCreateApplication(window.axPID)
        var windowsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard status == .success, let axWindows = windowsRef as? [AXUIElement] else { return false }
        
        let matched = bestMatchingAXWindow(for: window, in: axWindows)
        
        guard let axWindow = matched else { return false }
        
        if axObservers[window.axPID] == nil {
            var observer: AXObserver?
            let createStatus = AXObserverCreate(window.axPID, Self.axCallback, &observer)
            guard createStatus == .success, let observer = observer else { return false }
            axObservers[window.axPID] = observer
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        
        guard let observer = axObservers[window.axPID] else { return false }
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        if !axObservedAppPIDs.contains(window.axPID) {
            AXObserverAddNotification(observer, appElement, kAXFocusedWindowChangedNotification as CFString, refcon)
            axObservedAppPIDs.insert(window.axPID)
            let appKey = UnsafeRawPointer(Unmanaged.passUnretained(appElement).toOpaque())
            axPIDToAppElementKey[window.axPID] = appKey
        }
        
        AXObserverAddNotification(observer, axWindow, kAXMovedNotification as CFString, refcon)
        AXObserverAddNotification(observer, axWindow, kAXResizedNotification as CFString, refcon)
        AXObserverAddNotification(observer, axWindow, kAXWindowMiniaturizedNotification as CFString, refcon)
        AXObserverAddNotification(observer, axWindow, kAXWindowDeminiaturizedNotification as CFString, refcon)
        
        let key = Unmanaged.passUnretained(axWindow).toOpaque()
        axElementToWindowID[key] = window.windowID
        axTrackedByPID[window.axPID, default: []].insert(window.windowID)
        axWindowByWindowID[window.windowID] = axWindow
        applyCornerRadius(for: window.windowID)
        
        // Initial position update from AX
        if let axFrame = axFrame(axWindow), let overlay = overlays[window.windowID] {
            let resolved = coverBounds(windowID: window.windowID, cgBounds: window.bounds, axBounds: axFrame)
            let corrected = correctedBounds(forBounds: resolved)
            overlay.setFrame(corrected, display: false)
            overlay.order(.above, relativeTo: Int(window.windowID))
            lastOverlayFrames[window.windowID] = corrected
        }
        
        return true
    }

    private func retryAttachAXTracking(for windowID: CGWindowID, remainingAttempts: Int) {
        guard remainingAttempts > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self,
                  let window = self.windowMap[windowID] else { return }
            let attached = self.attachAXTracking(for: window)
            if !attached {
                self.retryAttachAXTracking(for: windowID, remainingAttempts: remainingAttempts - 1)
            }
        }
    }
    
    private func removeAXTracking(for windowID: CGWindowID) {
        guard let entry = axElementToWindowID.first(where: { $0.value == windowID }) else { return }
        axElementToWindowID.removeValue(forKey: entry.key)
        
        guard let window = windowMap[windowID] else { return }
        if var set = axTrackedByPID[window.axPID] {
            set.remove(windowID)
            axTrackedByPID[window.axPID] = set
            if set.isEmpty, let observer = axObservers[window.axPID] {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                axObservers.removeValue(forKey: window.axPID)
                axTrackedByPID.removeValue(forKey: window.axPID)
                axObservedAppPIDs.remove(window.axPID)
                if let key = axPIDToAppElementKey.removeValue(forKey: window.axPID) {
                    axElementToWindowID.removeValue(forKey: key)
                }
            }
        }
    }
    
    private func clearAXTracking() {
        for (_, observer) in axObservers {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObservers.removeAll()
        axTrackedByPID.removeAll()
        axElementToWindowID.removeAll()
        axObservedAppPIDs.removeAll()
        axPIDToAppElementKey.removeAll()
        axWindowByWindowID.removeAll()
    }
    
    private func handleAXNotification(element: AXUIElement, notification: String) {
        if notification == kAXFocusedWindowChangedNotification as String {
            handleFocusedWindowChange(appElement: element)
            return
        }

        let key = Unmanaged.passUnretained(element).toOpaque()
        guard let windowID = axElementToWindowID[key],
              let overlay = overlays[windowID] else { return }

        boostOverlayFPS()
        
        if notification == kAXWindowMiniaturizedNotification as String {
            overlay.orderOut(nil)
            lastOnscreenState[windowID] = false
            offscreenSince[windowID] = CFAbsoluteTimeGetCurrent()
            return
        }
        
        if let axFrame = axFrame(element),
           let window = windowMap[windowID] {
            let resolved = coverBounds(windowID: windowID, cgBounds: window.bounds, axBounds: axFrame)
            let corrected = correctedBounds(forBounds: resolved)
            if lastOverlayFrames[windowID] != corrected {
                overlay.setFrame(corrected, display: false)
                lastOverlayFrames[windowID] = corrected
            }
        }

        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let myPID = ProcessInfo.processInfo.processIdentifier
        if let frontmostPID = frontmostPID,
           let ownerPID = windowMap[windowID]?.ownerPID,
           frontmostPID == ownerPID {
            orderOverlay(windowID: windowID, overlay: overlay)
        } else if let frontmostPID = frontmostPID,
                  let ownerPID = windowMap[windowID]?.ownerPID,
                  frontmostPID != ownerPID,
                  frontmostPID != myPID,
                  let frontmostWindowID = frontmostWindowByPID[frontmostPID] {
            overlay.order(.below, relativeTo: Int(frontmostWindowID))
            lastOnscreenState[windowID] = true
        }
        offscreenSince.removeValue(forKey: windowID)
        let frontmostRedactedID = frontmostRedactedWindowID(frontmostPID: frontmostPID)
        if windowID == frontmostRedactedID {
            updatePeekhole(for: windowID, overlay: overlay, mouse: currentMouseLocation())
        } else {
            peekholeVisible[windowID] = false
            peekholeCenter[windowID] = nil
            if let view = overlay.contentView as? PeekholeOverlayView {
                view.holeCenter = nil
            }
        }
    }
    
    private func handleFocusedWindowChange(appElement: AXUIElement) {
        guard let focused = axFocusedWindow(appElement) else { return }
        guard let pid = axAppPID(appElement) else { return }
        
        let focusedKey = Unmanaged.passUnretained(focused).toOpaque()
        let windowID = axElementToWindowID[focusedKey] ?? mapAXWindowToRedactedWindowID(focused, pid: pid)
        guard let resolvedID = windowID,
              let overlay = overlays[resolvedID] else {
            return
        }
        
        if let axFrame = axFrame(focused),
           let window = windowMap[resolvedID] {
            let resolved = coverBounds(windowID: resolvedID, cgBounds: window.bounds, axBounds: axFrame)
            let corrected = correctedBounds(forBounds: resolved)
            if lastOverlayFrames[resolvedID] != corrected {
                overlay.setFrame(corrected, display: false)
                lastOverlayFrames[resolvedID] = corrected
            }
        }
        
        applyCornerRadius(for: resolvedID)
        updatePeekhole(for: resolvedID, overlay: overlay, mouse: currentMouseLocation())
    }
    
    private func axString(_ element: AXUIElement, attribute: String) -> String? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard status == .success else { return nil }
        return ref as? String
    }
    
    private func axFocusedWindow(_ app: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ref)
        guard status == .success, let ref = ref else { return nil }
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private func axMainWindow(_ app: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &ref)
        guard status == .success, let ref = ref else { return nil }
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private func axAppPID(_ app: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        let status = AXUIElementGetPid(app, &pid)
        return status == .success ? pid : nil
    }
    
    private func mapAXWindowToRedactedWindowID(_ axWindow: AXUIElement, pid: pid_t) -> CGWindowID? {
        guard let axFrame = axFrame(axWindow) else { return nil }
        let axTitle = axString(axWindow, attribute: kAXTitleAttribute) ?? ""
        
        var bestID: CGWindowID?
        var bestScore: CGFloat = .greatestFiniteMagnitude
        
        for (windowID, _) in overlays {
            guard let window = windowMap[windowID], window.ownerPID == pid else { continue }
            
            let titleMismatch: Bool
            if !axTitle.isEmpty, !window.title.isEmpty {
                titleMismatch = !axTitle.localizedCaseInsensitiveContains(window.title) &&
                    !window.title.localizedCaseInsensitiveContains(axTitle)
            } else {
                titleMismatch = false
            }
            
            let dx = abs(axFrame.minX - window.bounds.minX)
            let dy = abs(axFrame.minY - window.bounds.minY)
            let dw = abs(axFrame.width - window.bounds.width)
            let dh = abs(axFrame.height - window.bounds.height)
            let penalty: CGFloat = titleMismatch ? 200 : 0
            let score = dx + dy + dw + dh + penalty
            
            if dx < 140 && dy < 140 && dw < 220 && dh < 240 && score < bestScore {
                bestScore = score
                bestID = windowID
            }
        }
        
        guard let matchedID = bestID else { return nil }
        let key = Unmanaged.passUnretained(axWindow).toOpaque()
        axElementToWindowID[key] = matchedID
        axWindowByWindowID[matchedID] = axWindow
        applyCornerRadius(for: matchedID)
        return matchedID
    }

    private func bestMatchingAXWindow(for window: TrackedWindow, in axWindows: [AXUIElement]) -> AXUIElement? {
        var best: AXUIElement?
        var bestScore: CGFloat = .greatestFiniteMagnitude
        
        for axWindow in axWindows {
            guard let axFrame = axFrame(axWindow) else { continue }
            let axTitle = axString(axWindow, attribute: kAXTitleAttribute) ?? ""
            
            let dx = abs(axFrame.minX - window.bounds.minX)
            let dy = abs(axFrame.minY - window.bounds.minY)
            let dw = abs(axFrame.width - window.bounds.width)
            let dh = abs(axFrame.height - window.bounds.height)
            
            if dx > 140 || dy > 140 || dw > 220 || dh > 240 {
                continue
            }
            
            let titleMismatch: Bool
            if !axTitle.isEmpty, !window.title.isEmpty {
                titleMismatch = !axTitle.localizedCaseInsensitiveContains(window.title) &&
                    !window.title.localizedCaseInsensitiveContains(axTitle)
            } else {
                titleMismatch = false
            }
            
            let penalty: CGFloat = titleMismatch ? 200 : 0
            let score = dx + dy + dw + dh + penalty
            if score < bestScore {
                bestScore = score
                best = axWindow
            }
        }
        
        return best
    }
    
    private func axFrame(_ element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionVal = positionRef,
              let sizeVal = sizeRef else {
            return nil
        }
        
        var position = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(positionVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        AXValueGetValue((positionVal as! AXValue), .cgPoint, &position)
        AXValueGetValue((sizeVal as! AXValue), .cgSize, &size)
        return CGRect(origin: position, size: size)
    }

    private func axTitlebarFrame(_ element: AXUIElement) -> CGRect? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, "AXTitleBar" as CFString, &ref)
        guard status == .success, let ref = ref else { return nil }
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let titlebar = ref as! AXUIElement
        return axFrame(titlebar)
    }

    private func cornerRadius(for windowID: CGWindowID) -> CGFloat {
        if let cached = cornerRadiusByWindowID[windowID] {
            return cached
        }
        if let axWindow = axWindowByWindowID[windowID],
           let radius = axCornerRadius(axWindow) {
            return max(0, radius)
        }
        return Constants.defaultCornerRadius
    }
    
    private func applyCornerRadius(for windowID: CGWindowID) {
        guard let overlay = overlays[windowID],
              let view = overlay.contentView,
              let layer = view.layer else { return }
        let radius = cornerRadius(for: windowID)
        if layer.cornerRadius != radius {
            layer.cornerRadius = radius
        }
    }
    
    private func updateOverlayAppearance(for windowID: CGWindowID) {
        guard let overlay = overlays[windowID],
              let view = overlay.contentView else { return }
        
        let radius = cornerRadius(for: windowID)
        if let peekView = view as? PeekholeOverlayView {
            peekView.overlayColor = NSColor.black.withAlphaComponent(Constants.overlayAlpha)
            peekView.cornerRadius = radius
            peekView.displayIfNeeded()
        } else if let layer = view.layer {
            if layer.cornerRadius != radius {
                layer.cornerRadius = radius
            }
            if #available(macOS 11.0, *) {
                layer.cornerCurve = .continuous
            }
            layer.backgroundColor = NSColor.black.withAlphaComponent(Constants.overlayAlpha).cgColor
        }
    }

    private func updatePeekhole(for windowID: CGWindowID, overlay: NSWindow, mouse: CGPoint) {
        guard let view = overlay.contentView else { return }
        if redactionSources[windowID] == .domainRule {
            if let peekView = view as? PeekholeOverlayView {
                peekholeVisible[windowID] = false
                peekholeCenter[windowID] = nil
                if peekView.holeCenter != nil {
                    peekView.holeCenter = nil
                    peekView.displayIfNeeded()
                }
            }
            return
        }
        if Constants.peekholeDebugAlwaysOn, let peekView = view as? PeekholeOverlayView {
            peekView.holeCenter = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            peekView.displayIfNeeded()
            return
        }
        let local = overlay.convertPoint(fromScreen: mouse)
        let inside = view.bounds.contains(local)
        let wasVisible = peekholeVisible[windowID] ?? false

        if !inside && !wasVisible {
            return
        }

        if !inside {
            peekholeVisible[windowID] = false
            if let peekView = view as? PeekholeOverlayView {
                peekView.holeCenter = nil
                peekView.displayIfNeeded()
            }
            return
        }

        let lastCenter = peekholeCenter[windowID]
        if wasVisible, let lastCenter = lastCenter, abs(local.x - lastCenter.x) < 2, abs(local.y - lastCenter.y) < 2 {
            return
        }

        peekholeVisible[windowID] = true
        peekholeCenter[windowID] = local

        if let peekView = view as? PeekholeOverlayView {
            peekView.holeCenter = local
            peekView.displayIfNeeded()
        }
    }

    private func forcePeekholeRefresh(targetWindowID: CGWindowID?) {
        let mouse = currentMouseLocation()
        guard let targetWindowID = targetWindowID,
              let overlay = overlays[targetWindowID] else {
            return
        }
        updatePeekhole(for: targetWindowID, overlay: overlay, mouse: mouse)
    }

    private func startMouseMonitor() {
        guard mouseMonitor == nil else { return }
        // IMPORTANT (stability): Global NSEvent monitors deliver on a background thread.
        // All state/UI updates must be marshaled to main to avoid SwiftUI crashes/freezes.
        let handle: (NSEvent.EventType) -> Void = { [weak self] type in
            guard let self = self else { return }
            if Thread.isMainThread {
                self.handleMouseEvent(type: type)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.handleMouseEvent(type: type)
                }
            }
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .leftMouseUp],
            handler: { event in handle(event.type) }
        )
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .leftMouseUp]
        ) { event in
            handle(event.type)
            return event
        }
    }

    @MainActor
    private func handleMouseEvent(type: NSEvent.EventType) {
        let mouse = currentMouseLocation()
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if type == .leftMouseDown {
            boostOverlayFPS()
            pendingDragWindowID = frontmostRedactedWindowID(frontmostPID: frontmostPID)
            if let bundleID = frontmostBundleID, isSupportedBrowser(bundleID: bundleID) {
                forceRefreshBrowserTabsImmediate()
            }
        } else if type == .leftMouseDragged {
            boostOverlayFPS()
            if draggingWindowID == nil {
                let frontmost = frontmostRedactedWindowID(frontmostPID: frontmostPID)
                if frontmost == pendingDragWindowID {
                    draggingWindowID = frontmost
                } else if frontmost != nil {
                    draggingWindowID = frontmost
                }
            }
        } else if type == .leftMouseUp {
            if let dragged = draggingWindowID {
                postDragWindowID = dragged
                postDragUntil = CFAbsoluteTimeGetCurrent() + 0.35
            }
            pendingDragWindowID = nil
            draggingWindowID = nil
            if let bundleID = frontmostBundleID, isSupportedBrowser(bundleID: bundleID) {
                forceRefreshBrowserTabsImmediate()
                scheduleTabRefresh(after: 0.0)
            }
        }
        let allowPeekhole = !NSApplication.shared.isActive
        let frontmostRedactedID = allowPeekhole ? frontmostRedactedWindowID(frontmostPID: frontmostPID) : nil
        if let targetID = frontmostRedactedID, let overlay = overlays[targetID] {
            updatePeekhole(for: targetID, overlay: overlay, mouse: mouse)
        } else {
            for (windowID, overlay) in overlays {
                peekholeVisible[windowID] = false
                peekholeCenter[windowID] = nil
                if let view = overlay.contentView as? PeekholeOverlayView {
                    view.holeCenter = nil
                }
            }
        }
    }

    private func startKeyMonitor() {
        guard keyMonitor == nil else { return }
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard let self = self else { return }
            if Thread.isMainThread {
                self.handleKeyEvent(event)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.handleKeyEvent(event)
                }
            }
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { event in
            handle(event)
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handle(event)
            return event
        }
    }

    @MainActor
    private func handleKeyEvent(_ event: NSEvent) {
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              isSupportedBrowser(bundleID: bundleID) else {
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastInputTabRefresh < 0.08 {
            return
        }
        lastInputTabRefresh = now
        scheduleTabRefresh(after: 0.0)
    }

    private func stopKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    private func stopMouseMonitor() {
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func scheduleTabRefresh(after delay: TimeInterval) {
        pendingTabRefresh?.cancel()
        if delay <= 0 {
            forceRefreshBrowserTabsImmediate()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            self?.forceRefreshBrowserTabsImmediate()
        }
        pendingTabRefresh = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func startAppActivationMonitor() {
        guard appActivateObserver == nil else { return }
        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self else { return }
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = app.bundleIdentifier else { return }
            guard self.isSupportedBrowser(bundleID: bundleID) else { return }
            self.forceRefreshBrowserTabsImmediate()
        }
    }

    private func stopAppActivationMonitor() {
        if let observer = appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appActivateObserver = nil
        }
    }

    private func currentMouseLocation() -> CGPoint {
        return NSEvent.mouseLocation
    }
    
    private func overlayLayer(named name: String, in parent: CALayer) -> CALayer {
        if let existing = parent.sublayers?.first(where: { $0.name == name }) {
            return existing
        }
        let layer = CALayer()
        layer.name = name
        parent.addSublayer(layer)
        return layer
    }

    private func normalizeAXBounds(_ axBounds: CGRect, cgBounds: CGRect? = nil) -> CGRect {
        let optionA = axBounds
        let globalMaxY = NSScreen.screens.map(\.frame.maxY).max() ?? (NSScreen.main?.frame.maxY ?? 0)
        let optionB = CGRect(
            x: axBounds.minX,
            y: globalMaxY - axBounds.height - axBounds.minY,
            width: axBounds.width,
            height: axBounds.height
        )

        func intersectionArea(_ rect: CGRect) -> CGFloat {
            var best: CGFloat = 0
            for screen in NSScreen.screens {
                let inter = rect.intersection(screen.frame)
                if !inter.isNull {
                    best = max(best, inter.width * inter.height)
                }
            }
            return best
        }

        let areaA = intersectionArea(optionA)
        let areaB = intersectionArea(optionB)
        if abs(areaA - areaB) > 20 {
            return areaA >= areaB ? optionA : optionB
        }

        if let cgBounds = cgBounds {
            func score(_ rect: CGRect) -> CGFloat {
                abs(rect.minX - cgBounds.minX)
                + abs(rect.minY - cgBounds.minY)
                + abs(rect.width - cgBounds.width)
                + abs(rect.height - cgBounds.height)
            }
            return score(optionA) <= score(optionB) ? optionA : optionB
        }

        return optionA
    }

    private func coverBounds(windowID: CGWindowID, cgBounds: CGRect, axBounds: CGRect? = nil) -> CGRect {
        let resolvedAXBounds: CGRect?
        if let axBounds = axBounds {
            resolvedAXBounds = axBounds
        } else if let axWindow = axWindowByWindowID[windowID] {
            resolvedAXBounds = axFrame(axWindow)
        } else {
            resolvedAXBounds = nil
        }

        var baseBounds = cgBounds
        var normalizedAXBounds: CGRect?
        if let axBounds = resolvedAXBounds {
            let normalized = normalizeAXBounds(axBounds, cgBounds: cgBounds)
            normalizedAXBounds = normalized

            // If AX bounds disagree strongly with CG bounds, trust AX for sizing.
            let widthDelta = abs(normalized.width - cgBounds.width)
            let heightDelta = abs(normalized.height - cgBounds.height)
            if widthDelta > 80 || heightDelta > 80 {
                baseBounds = normalized
            }
        }

        var topInset: CGFloat = 0
        if let normalized = normalizedAXBounds {
            let widthDelta = abs(normalized.width - baseBounds.width)
            if widthDelta <= 60 {
                let inferredInset = max(0, baseBounds.minY - normalized.minY)
                if inferredInset > topInset {
                    topInset = inferredInset
                }
            }
        }

        if let axWindow = axWindowByWindowID[windowID],
           let titlebar = axTitlebarFrame(axWindow) {
            let normalizedTitlebar = normalizeAXBounds(titlebar, cgBounds: baseBounds)
            let titlebarHeight = max(0, normalizedTitlebar.height)
            if titlebarHeight > topInset {
                topInset = titlebarHeight
            }
        }

        topInset = min(max(topInset, 0), 80)
        guard topInset > 0 else { return baseBounds }
        return CGRect(
            x: baseBounds.minX,
            y: baseBounds.minY - topInset,
            width: baseBounds.width,
            height: baseBounds.height + topInset
        )
    }

    
    

    

    private func requestCornerRadius(for windowID: CGWindowID) {
        guard CGPreflightScreenCaptureAccess() else { return }
        guard cornerRadiusByWindowID[windowID] == nil else { return }
        if cornerRadiusInFlight.contains(windowID) { return }
        cornerRadiusInFlight.insert(windowID)

        previewQueue.async { [weak self] in
            guard let self = self else { return }
            guard let info = Self.windowInfoSnapshot(for: windowID) else {
                DispatchQueue.main.async { self.cornerRadiusInFlight.remove(windowID) }
                return
            }

            let framedOptions: CGWindowImageOption = [.bestResolution]
            let framedImage = CGWindowListCreateImage(.null, .optionIncludingWindow, windowID, framedOptions)
            guard let cgImage = framedImage else {
                DispatchQueue.main.async { self.cornerRadiusInFlight.remove(windowID) }
                return
            }

            let radiusPixels = Self.estimateCornerRadius(from: cgImage)
            let scale = info.bounds.width > 0 ? CGFloat(cgImage.width) / info.bounds.width : 1.0
            var radiusPoints = radiusPixels / max(1.0, scale)
            if radiusPoints < 4 {
                radiusPoints = Constants.defaultCornerRadius
            } else {
                radiusPoints = max(Constants.defaultCornerRadius, radiusPoints)
            }

            DispatchQueue.main.async {
                self.cornerRadiusInFlight.remove(windowID)
                self.cornerRadiusByWindowID[windowID] = radiusPoints
                self.applyCornerRadius(for: windowID)
                if let overlay = self.overlays[windowID],
                   let bounds = Self.windowInfoSnapshot(for: windowID)?.bounds {
                    let covered = self.coverBounds(windowID: windowID, cgBounds: bounds)
                    let corrected = self.correctedBounds(forBounds: covered)
                    overlay.setFrame(corrected, display: false)
                    self.lastOverlayFrames[windowID] = corrected
                }
            }
        }
    }

    private nonisolated static func estimateCornerRadius(from image: CGImage) -> CGFloat {
        let width = image.width
        let height = image.height
        guard width > 8, height > 8 else { return Constants.defaultCornerRadius }

        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * width
        let totalBytes = bytesPerRow * height
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let data = UnsafeMutableRawPointer.allocate(byteCount: totalBytes, alignment: 16)
        defer { data.deallocate() }

        guard let ctx = CGContext(
            data: data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return Constants.defaultCornerRadius }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let buffer = data.bindMemory(to: UInt8.self, capacity: totalBytes)

        func alphaAt(x: Int, y: Int) -> UInt8 {
            let idx = y * bytesPerRow + x * bytesPerPixel
            return buffer[idx + 3]
        }

        let maxSearch = min(80, min(width, height) / 2)
        let threshold: UInt8 = 200
        var radii: [CGFloat] = []

        func scanTopLeft() {
            for x in 0..<maxSearch {
                if alphaAt(x: x, y: 0) > threshold {
                    radii.append(CGFloat(x))
                    break
                }
            }
        }
        func scanTopRight() {
            for i in 0..<maxSearch {
                let x = width - 1 - i
                if alphaAt(x: x, y: 0) > threshold {
                    radii.append(CGFloat(i))
                    break
                }
            }
        }
        func scanBottomLeft() {
            let y = height - 1
            for x in 0..<maxSearch {
                if alphaAt(x: x, y: y) > threshold {
                    radii.append(CGFloat(x))
                    break
                }
            }
        }
        func scanBottomRight() {
            let y = height - 1
            for i in 0..<maxSearch {
                let x = width - 1 - i
                if alphaAt(x: x, y: y) > threshold {
                    radii.append(CGFloat(i))
                    break
                }
            }
        }

        scanTopLeft()
        scanTopRight()
        scanBottomLeft()
        scanBottomRight()

        guard !radii.isEmpty else { return Constants.defaultCornerRadius }
        let sorted = radii.sorted()
        return sorted[sorted.count / 2]
    }

    // Intentionally removed: pixel-based inset detection was unreliable when windows overlap.

    private nonisolated static func windowInfoSnapshot(for windowID: CGWindowID) -> (bounds: CGRect, windowLayer: Int, isOnscreen: Bool)? {
        guard let windowList = CGWindowListCopyWindowInfo([.optionIncludingWindow, .excludeDesktopElements], windowID) as? [[String: Any]],
              let info = windowList.first,
              let bounds = info[kCGWindowBounds as String] as? [String: Any],
              let x = bounds["X"] as? Double,
              let y = bounds["Y"] as? Double,
              let width = bounds["Width"] as? Double,
              let height = bounds["Height"] as? Double else {
            return nil
        }
        
        let rect = CGRect(x: x, y: y, width: width, height: height)
        let layer = info[kCGWindowLayer as String] as? Int ?? 0
        let onscreen = info[kCGWindowIsOnscreen as String] as? Bool ?? true
        return (rect, layer, onscreen)
    }

    // MARK: - Browser Tabs
    private func maybeRefreshBrowserTabs() {
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastTabRefresh < tabRefreshInterval {
            return
        }
        lastTabRefresh = now
        let windowsSnapshot = availableWindows
        tabQueue.async { [weak self] in
            guard let self = self else { return }
            let fetch = self.fetchAllBrowserTabs(windowsSnapshot: windowsSnapshot)
            let mapped = self.groupTabsByBundle(tabs: fetch.tabs)
            DispatchQueue.main.async {
                self.browserTabsByBundleID = mapped.tabsByBundle
                self.activeTabURLByBundleID = mapped.activeByBundleID
                self.automationDeniedBundleIDs = fetch.automationDenied
                self.appleScriptErrorByBundleID = fetch.appleScriptErrors
                self.arcCDPConnected = fetch.arcCDPConnected
                self.arcCDPPort = fetch.arcCDPPort
                self.arcCDPDebugLine = fetch.arcCDPDebugLine
                if !fetch.axBundleIDs.isEmpty || !self.axTabbedBundleIDs.isEmpty {
                    self.axTabbedBundleIDs = fetch.axBundleIDs
                }
                self.migrateTabRulesIfNeeded(tabsByBundle: mapped.tabsByBundle)
                self.needsApplyDomainRules = true
                self.applyDomainRulesIfNeeded()
            }
        }
    }

    private func migrateTabRulesIfNeeded(tabsByBundle: [String: [BrowserTab]]) {
        var didChange = false
        var updated = tabRules

        for (bundleID, tabs) in tabsByBundle {
            guard var rules = updated[bundleID], !rules.isEmpty else { continue }
            let hasTabID = tabs.contains { $0.tabID != nil }
            guard hasTabID else { continue }

            // Drop legacy tab-index rules once tab IDs are available.
            let filtered = rules.filter { rule in
                if case .tab = parseTabRule(rule) { return false }
                return true
            }

            if filtered != rules {
                rules = filtered
                didChange = true
            }

            updated[bundleID] = rules
        }

        // Safari: migrate index-based rules to URL/title rules to keep redaction stable when tabs reorder.
        for (bundleID, tabs) in tabsByBundle {
            guard bundleID == "com.apple.Safari" else { continue }
            guard var rules = updated[bundleID], !rules.isEmpty else { continue }
            var replacedAny = false
            for rule in rules {
                guard case .tab(let w, let t) = parseTabRule(rule) else { continue }
                if let tab = tabs.first(where: { $0.windowIndex == w && $0.tabIndex == t }),
                   let key = tabRuleKey(for: tab),
                   key != rule {
                    rules.remove(rule)
                    rules.insert(key)
                    replacedAny = true
                }
            }
            if replacedAny {
                updated[bundleID] = rules
                didChange = true
            }
        }

        for (bundleID, tabs) in tabsByBundle {
            guard var rules = updated[bundleID], !rules.isEmpty else { continue }
            let hasIndexRules = tabs.contains { ($0.windowIndex ?? 0) > 0 && ($0.tabIndex ?? 0) > 0 }
            guard hasIndexRules else { continue }

            let urlLikeRules = rules.filter { rule in
                switch parseTabRule(rule) {
                case .url?, .urlTitle?:
                    return true
                default:
                    return false
                }
            }
            guard !urlLikeRules.isEmpty else { continue }

            var replacedAny = false
            for rule in urlLikeRules {
                let matchingTabs = tabs.filter { tabRuleApplies(tab: $0, rules: [rule]) }
                guard !matchingTabs.isEmpty else { continue }
                rules.remove(rule)
                for tab in matchingTabs {
                    if let key = tabRuleKey(for: tab) {
                        rules.insert(key)
                    }
                }
                replacedAny = true
            }

            if replacedAny {
                updated[bundleID] = rules
                didChange = true
            }
        }

        if didChange {
            tabRules = updated
            persistTabRules()
            needsApplyDomainRules = true
        }
    }

    private func forceRefreshBrowserTabsImmediate() {
        lastTabRefresh = 0
        maybeRefreshBrowserTabs()
    }

    private func isSupportedBrowser(bundleID: String) -> Bool {
        Self.domainRuleSupportedBundleIDs.contains(bundleID)
            || Self.tabListSupportedBundleIDs.contains(bundleID)
            || axTabbedBundleIDs.contains(bundleID)
            || axTabOptInBundleIDs.contains(bundleID)
    }

    private func fetchAllBrowserTabs(windowsSnapshot: [TrackedWindow]) -> (tabs: [BrowserTab], automationDenied: Set<String>, appleScriptErrors: [String: Int], arcCDPConnected: Bool, arcCDPPort: Int?, arcCDPDebugLine: String, axBundleIDs: Set<String>) {
        var tabs: [BrowserTab] = []
        var automationDenied: Set<String> = []
        var appleScriptErrors: [String: Int] = [:]
        var arcCDPConnected = false
        var arcCDPPort: Int?
        var arcNeedsAX = false
        var arcCDPDebugLine = ""
        var arcPIDs: Set<pid_t> = []
        let supported = WindowManager.domainRuleSupportedBundleIDs.union(WindowManager.tabListSupportedBundleIDs)
        var bundleIDs: Set<String> = []
        var axCandidates: [String: Set<pid_t>] = [:]
        for window in windowsSnapshot {
            if let bundleID = window.bundleIdentifier, supported.contains(bundleID) {
                bundleIDs.insert(bundleID)
                continue
            }
            if let resolved = WindowManager.browserBundleID(for: window.ownerName, bundleIdentifier: nil) {
                bundleIDs.insert(resolved)
                continue
            }
            if let bundleID = window.bundleIdentifier, axTabOptInBundleIDs.contains(bundleID) {
                axCandidates[bundleID, default: []].insert(window.ownerPID)
            }
            if window.bundleIdentifier == "company.thebrowser.Browser" {
                arcPIDs.insert(window.ownerPID)
            }
        }

        for bundleID in bundleIDs {
            if bundleID == "company.thebrowser.Browser" {
                // Arc: attempt CDP; fallback to active tab only.
                let arcActiveURL = activeURLForBundleID(bundleID)
                let arcResult = fetchTabsViaCDPForArc(activeURL: arcActiveURL)
                if arcResult.connected {
                    arcCDPConnected = true
                    arcCDPPort = arcResult.port
                }
                arcCDPDebugLine = arcResult.debugLine
                if !arcResult.tabs.isEmpty {
                    tabs.append(contentsOf: arcResult.tabs)
                } else {
                    arcNeedsAX = true
                }
                continue
            }

            if WindowManager.tabListSupportedBundleIDs.contains(bundleID) {
                let result = fetchTabsViaAppleScript(bundleIdentifier: bundleID)
                tabs.append(contentsOf: result.tabs)
                if let errorNumber = result.errorNumber {
                    if errorNumber == -1743 {
                        automationDenied.insert(bundleID)
                    } else {
                        appleScriptErrors[bundleID] = errorNumber
                    }
                }
            }
        }

        if arcNeedsAX, !arcPIDs.isEmpty {
            axCandidates["company.thebrowser.Browser", default: []].formUnion(arcPIDs)
        }
        let axResult = fetchTabsViaAXForApps(candidates: axCandidates)
        tabs.append(contentsOf: axResult.tabs)
        if arcNeedsAX,
           !axResult.tabs.contains(where: { $0.bundleIdentifier == "company.thebrowser.Browser" }),
           let fallback = activeTabFromAX(bundleIdentifier: "company.thebrowser.Browser", windowsSnapshot: windowsSnapshot) {
            tabs.append(fallback)
        }
        return (tabs, automationDenied, appleScriptErrors, arcCDPConnected, arcCDPPort, arcCDPDebugLine, axResult.bundleIDs)
    }

    private func groupTabsByBundle(
        tabs: [BrowserTab]
    ) -> (tabsByBundle: [String: [BrowserTab]], activeByBundleID: [String: String]) {
        var result: [String: [BrowserTab]] = [:]
        var activeByBundle: [String: String] = [:]
        let tabBundles = Set(tabs.map(\.bundleIdentifier))

        for tab in tabs {
            if tab.isActive, activeByBundle[tab.bundleIdentifier] == nil {
                activeByBundle[tab.bundleIdentifier] = tab.url
            }

            result[tab.bundleIdentifier, default: []].append(tab)
        }

        for bundleID in tabBundles where activeByBundle[bundleID] == nil {
            if let url = activeURLForBundleID(bundleID) {
                activeByBundle[bundleID] = url
            }
        }

        return (result, activeByBundle)
    }

    private func fetchTabsViaAppleScript(bundleIdentifier: String) -> (tabs: [BrowserTab], errorNumber: Int?) {
        guard let target = appleScriptTarget(for: bundleIdentifier),
              let script = appleScriptTabQueryScript(bundleIdentifier: bundleIdentifier, target: target) else {
            return ([], nil)
        }

        let result = runAppleScript(script)
        if let errorNumber = result.errorNumber {
            return ([], errorNumber)
        }
        guard let output = result.output else { return ([], -1) }
        return (parseAppleScriptTabs(output: output, bundleIdentifier: bundleIdentifier), nil)
    }

    func requestAutomationPrompt(bundleIdentifier: String) {
        guard WindowManager.tabListSupportedBundleIDs.contains(bundleIdentifier) else { return }
        guard let target = appleScriptTarget(for: bundleIdentifier),
              let script = appleScriptPromptScript(bundleIdentifier: bundleIdentifier, target: target) else { return }
        appleScriptQueue.async {
            _ = Self.executeAppleScript(script)
        }
    }

    private func parseAppleScriptTabs(output: String, bundleIdentifier: String) -> [BrowserTab] {
        var tabs: [BrowserTab] = []
        let lines = output.split(separator: "\n")
        for line in lines {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 4 else { continue }
            let windowTitle = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let title = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let url = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            let windowIndex: Int?
            let tabIndex: Int?
            let tabID: Int?
            if parts.count >= 6 {
                windowIndex = Int(parts[4].trimmingCharacters(in: .whitespacesAndNewlines))
                tabIndex = Int(parts[5].trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                windowIndex = nil
                tabIndex = nil
            }
            if parts.count >= 7 {
                let rawTabID = parts[6].trimmingCharacters(in: .whitespacesAndNewlines)
                tabID = rawTabID.isEmpty ? nil : Int(rawTabID)
            } else {
                tabID = nil
            }
            let isActive = String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
            tabs.append(
                BrowserTab(
                    bundleIdentifier: bundleIdentifier,
                    title: title,
                    url: url,
                    isActive: isActive,
                    windowTitle: windowTitle,
                    windowIndex: windowIndex,
                    tabIndex: tabIndex,
                    tabID: tabID
                )
            )
        }
        return tabs
    }

    private func fetchTabsViaAXForApps(candidates: [String: Set<pid_t>]) -> (tabs: [BrowserTab], bundleIDs: Set<String>) {
        guard AXIsProcessTrusted() else { return ([], []) }
        var allTabs: [BrowserTab] = []
        var bundleIDs: Set<String> = []

        for (bundleID, pids) in candidates {
            var bundleTabs: [BrowserTab] = []
            for pid in pids {
                bundleTabs.append(contentsOf: fetchTabsViaAX(bundleIdentifier: bundleID, pid: pid))
            }
            if !bundleTabs.isEmpty {
                allTabs.append(contentsOf: bundleTabs)
                bundleIDs.insert(bundleID)
            }
        }

        return (allTabs, bundleIDs)
    }

    private func fetchTabsViaAX(bundleIdentifier: String, pid: pid_t) -> [BrowserTab] {
        let isFigma = isFigmaBundle(bundleIdentifier)
        let appElement = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard status == .success, let axWindows = windowsRef as? [AXUIElement] else { return [] }

        var tabs: [BrowserTab] = []
        var sawStrictTabs = false
        let appLevelTabs = findAXTabs(in: appElement, maxDepth: 10, maxNodes: 1600)
        let figmaCandidates = isFigma ? collectFigmaTabCandidates(in: appElement, maxDepth: 14, maxNodes: 4200) : []
        var windowIndex = 0
        for axWindow in axWindows {
            windowIndex += 1
            let windowTitle = axStringAttribute(axWindow, kAXTitleAttribute as String) ?? ""
            let windowFrame = axFrame(axWindow)
            let appLevelFiltered: [AXUIElement]
            if let frame = windowFrame {
                let topBandMinY = frame.maxY - 140
                let filtered = appLevelTabs.filter { element in
                    guard let elementFrame = axFrame(element) else { return false }
                    return elementFrame.maxY >= topBandMinY
                }
                appLevelFiltered = filtered.isEmpty ? appLevelTabs : filtered
            } else {
                appLevelFiltered = appLevelTabs
            }
            var tabElements: [AXUIElement] = []
            if isFigma, let frame = windowFrame {
                tabElements = pickFigmaTabRow(from: figmaCandidates, windowFrame: frame)
                if tabElements.count <= 1 {
                    tabElements = []
                }
            }
            if tabElements.isEmpty {
                tabElements = findAXTabs(in: axWindow, maxDepth: 10, maxNodes: 1200)
                let topBandTabs = windowFrame.flatMap { findTopBandTabs(in: axWindow, windowFrame: $0, maxDepth: 10, maxNodes: 1500) } ?? []
                if !topBandTabs.isEmpty {
                    tabElements = topBandTabs
                } else if let frame = windowFrame {
                    let topBandMinY = frame.maxY - 140
                    let filtered = tabElements.filter { element in
                        guard let elementFrame = axFrame(element) else { return false }
                        return elementFrame.maxY >= topBandMinY
                    }
                    if !filtered.isEmpty {
                        tabElements = filtered
                    }
                }
                if tabElements.count <= 1, appLevelFiltered.count > tabElements.count {
                    tabElements = appLevelFiltered
                }
                if tabElements.count > 30 {
                    tabElements = []
                }
                if isFigma, tabElements.count <= 1 {
                    tabElements = []
                }
            }
            guard !tabElements.isEmpty else { continue }
            sawStrictTabs = true

            var tabIndex = 0
            for tabElement in tabElements {
                tabIndex += 1
                let title = tabTitle(for: tabElement)
                var isSelected = axBoolAttribute(tabElement, kAXSelectedAttribute as String)
                    ?? axBoolAttribute(tabElement, kAXValueAttribute as String)
                    ?? axBoolAttribute(tabElement, kAXFocusedAttribute as String)
                    ?? false
                if isFigma, !isSelected {
                    let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let normalizedWindow = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !normalizedTitle.isEmpty,
                       (!normalizedWindow.isEmpty && (normalizedWindow.contains(normalizedTitle) || normalizedTitle.contains(normalizedWindow))) {
                        isSelected = true
                    }
                }
                let resolvedTitle = title.isEmpty ? "Tab \(tabIndex)" : title
                tabs.append(
                    BrowserTab(
                        bundleIdentifier: bundleIdentifier,
                        title: resolvedTitle,
                        url: "",
                        isActive: isSelected,
                        windowTitle: windowTitle,
                        windowIndex: windowIndex,
                        tabIndex: tabIndex,
                        tabID: nil
                    )
                )
            }
        }

        if sawStrictTabs {
            return tabs
        }

        // Fallback: treat each window as the active document/tab to avoid noisy AX guesses.
        var fallback: [BrowserTab] = []
        windowIndex = 0
        for axWindow in axWindows {
            windowIndex += 1
            let windowTitle = axStringAttribute(axWindow, kAXTitleAttribute as String) ?? ""
            let docURL = axStringAttribute(axWindow, kAXDocumentAttribute as String) ?? ""
            let isFocused = axBoolAttribute(axWindow, kAXFocusedAttribute as String) ?? false
            let resolvedTitle = windowTitle.isEmpty ? "Window \(windowIndex)" : windowTitle
            fallback.append(
                BrowserTab(
                    bundleIdentifier: bundleIdentifier,
                    title: resolvedTitle,
                    url: docURL,
                    isActive: isFocused,
                    windowTitle: windowTitle,
                    windowIndex: windowIndex,
                    tabIndex: nil,
                    tabID: nil
                )
            )
        }
        return fallback
    }

    private func tabTitle(for element: AXUIElement) -> String {
        if let title = axStringAttribute(element, kAXTitleAttribute as String), !title.isEmpty {
            return title
        }
        if let label = axStringAttribute(element, "AXLabel"), !label.isEmpty {
            return label
        }
        if let desc = axStringAttribute(element, kAXDescriptionAttribute as String), !desc.isEmpty {
            return desc
        }
        if let help = axStringAttribute(element, kAXHelpAttribute as String), !help.isEmpty {
            return help
        }
        if let value = axStringAttribute(element, kAXValueAttribute as String), !value.isEmpty {
            return value
        }
        return ""
    }

    private func findAXTabs(in root: AXUIElement, maxDepth: Int, maxNodes: Int) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var seenTabs: Set<UnsafeRawPointer> = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0

        while !queue.isEmpty, visited < maxNodes {
            let (element, depth) = queue.removeFirst()
            visited += 1
            if depth > maxDepth { continue }

            if let tabsAttr = axTabsAttribute(element) {
                for tab in tabsAttr {
                    let key = Unmanaged.passUnretained(tab).toOpaque()
                    if seenTabs.insert(key).inserted {
                        result.append(tab)
                    }
                }
            }

            if let role = axStringAttribute(element, kAXRoleAttribute as String) {
                if role == "AXTab" || role == "AXRadioButton" {
                    let key = Unmanaged.passUnretained(element).toOpaque()
                    if seenTabs.insert(key).inserted {
                        result.append(element)
                    }
                }

                if role == "AXTabGroup" || role == "AXRadioGroup" {
                    if let groupTabs = tabsFromGroup(element) {
                        for tab in groupTabs {
                            let key = Unmanaged.passUnretained(tab).toOpaque()
                            if seenTabs.insert(key).inserted {
                                result.append(tab)
                            }
                        }
                    }
                }

                if role == "AXButton" || role == "AXToggleButton" {
                    if let subrole = axStringAttribute(element, kAXSubroleAttribute as String),
                       subrole == "AXTabButton" {
                        let key = Unmanaged.passUnretained(element).toOpaque()
                        if seenTabs.insert(key).inserted {
                            result.append(element)
                        }
                    }
                }
            }

            if let containerTabs = tabsFromContainer(element) {
                for tab in containerTabs {
                    let key = Unmanaged.passUnretained(tab).toOpaque()
                    if seenTabs.insert(key).inserted {
                        result.append(tab)
                    }
                }
            }

            if let children = axChildren(element) {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }

        return result
    }

    private func isFigmaBundle(_ bundleIdentifier: String) -> Bool {
        bundleIdentifier.lowercased().contains("figma")
    }

    private func isFigmaTabCandidate(_ element: AXUIElement) -> Bool {
        let role = axStringAttribute(element, kAXRoleAttribute as String) ?? ""
        if role == "AXTab" || role == "AXRadioButton" {
            return true
        }
        if let subrole = axStringAttribute(element, kAXSubroleAttribute as String),
           subrole == "AXTabButton" {
            return true
        }
        if role == "AXStaticText" {
            let title = tabTitle(for: element)
            return title.count > 1
        }
        if role == "AXButton" || role == "AXToggleButton" || role == "AXGroup" {
            let title = tabTitle(for: element)
            guard !title.isEmpty else { return false }
            if title.count <= 1 { return false }
            return true
        }
        return false
    }

    private struct FigmaTabCandidate {
        let element: AXUIElement
        let frame: CGRect
        let title: String
    }

    private func collectFigmaTabCandidates(in root: AXUIElement, maxDepth: Int, maxNodes: Int) -> [FigmaTabCandidate] {
        var candidates: [FigmaTabCandidate] = []
        var seen: Set<UnsafeRawPointer> = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0

        while !queue.isEmpty, visited < maxNodes {
            let (element, depth) = queue.removeFirst()
            visited += 1
            if depth > maxDepth { continue }

            if let frame = axFrame(element),
               isFigmaTabCandidate(element) {
                let title = tabTitle(for: element)
                if !title.isEmpty {
                    let key = Unmanaged.passUnretained(element).toOpaque()
                    if seen.insert(key).inserted {
                        candidates.append(FigmaTabCandidate(element: element, frame: frame, title: title))
                    }
                }
            }

            if let children = axChildren(element) {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }

        return candidates
    }

    private func pickFigmaTabRow(from candidates: [FigmaTabCandidate], windowFrame: CGRect) -> [AXUIElement] {
        guard !candidates.isEmpty else { return [] }

        let topBandMinY = windowFrame.maxY - 160
        let filtered = candidates.filter { candidate in
            let frame = candidate.frame
            guard frame.width >= 60,
                  frame.height >= 14,
                  frame.height <= 44,
                  frame.width <= windowFrame.width * 0.7 else {
                return false
            }
            if frame.maxY < topBandMinY || frame.minY > windowFrame.maxY + 6 {
                return false
            }
            return frame.intersects(windowFrame)
        }

        guard !filtered.isEmpty else { return [] }

        let sortedByY = filtered.sorted { $0.frame.midY < $1.frame.midY }
        var clusters: [[FigmaTabCandidate]] = []
        let yTolerance: CGFloat = 8.0
        for candidate in sortedByY {
            if var last = clusters.popLast() {
                if let anchor = last.last, abs(anchor.frame.midY - candidate.frame.midY) <= yTolerance {
                    last.append(candidate)
                    clusters.append(last)
                } else {
                    clusters.append(last)
                    clusters.append([candidate])
                }
            } else {
                clusters.append([candidate])
            }
        }

        let bestRow = clusters.max { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count < rhs.count }
            let lhsSpan = (lhs.map { $0.frame.maxX }.max() ?? 0) - (lhs.map { $0.frame.minX }.min() ?? 0)
            let rhsSpan = (rhs.map { $0.frame.maxX }.max() ?? 0) - (rhs.map { $0.frame.minX }.min() ?? 0)
            return lhsSpan < rhsSpan
        } ?? []

        if bestRow.isEmpty {
            return []
        }

        let rowToUse: [FigmaTabCandidate]
        if bestRow.count >= 2 {
            rowToUse = bestRow
        } else if filtered.count >= 2 {
            // If clustering collapses to a single element, use all filtered candidates.
            rowToUse = filtered
        } else {
            rowToUse = bestRow
        }

        let sorted = rowToUse.sorted { $0.frame.minX < $1.frame.minX }
        var deduped: [AXUIElement] = []
        var seenKeys: Set<String> = []
        for candidate in sorted {
            let key = "\(candidate.title.lowercased())|\(Int(candidate.frame.minX / 6.0))"
            if seenKeys.insert(key).inserted {
                deduped.append(candidate.element)
            }
        }
        return deduped
    }

    private func axTabsAttribute(_ element: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, "AXTabs" as CFString, &ref)
        guard status == .success, let tabs = ref as? [AXUIElement], !tabs.isEmpty else { return nil }
        return tabs
    }

    private func tabsFromGroup(_ element: AXUIElement) -> [AXUIElement]? {
        if let tabs = axTabsAttribute(element) {
            return tabs
        }
        if let children = axChildren(element) {
            let matches = children.filter { child in
                if let role = axStringAttribute(child, kAXRoleAttribute as String) {
                    return role == "AXTab" || role == "AXRadioButton"
                }
                return false
            }
            return matches.isEmpty ? nil : matches
        }
        return nil
    }

    private func tabsFromContainer(_ element: AXUIElement) -> [AXUIElement]? {
        guard let children = axChildren(element), children.count >= 2 else { return nil }
        let candidates = children.filter { isTabCandidate($0) }
        if candidates.count >= 2 {
            return candidates
        }
        return nil
    }

    private func isTabCandidate(_ element: AXUIElement) -> Bool {
        let role = axStringAttribute(element, kAXRoleAttribute as String) ?? ""
        if role == "AXTab" || role == "AXRadioButton" {
            return true
        }
        if let subrole = axStringAttribute(element, kAXSubroleAttribute as String),
           subrole == "AXTabButton" {
            return true
        }
        return false
    }


    private func findTopBandTabs(in root: AXUIElement, windowFrame: CGRect, maxDepth: Int, maxNodes: Int) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var seen: Set<UnsafeRawPointer> = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        let topBandMinY = windowFrame.maxY - 140

        while !queue.isEmpty, visited < maxNodes {
            let (element, depth) = queue.removeFirst()
            visited += 1
            if depth > maxDepth { continue }

            let title = tabTitle(for: element)
            if !title.isEmpty,
               let frame = axFrame(element),
               frame.maxY >= topBandMinY,
               frame.width >= 60,
               frame.width <= windowFrame.width * 0.7,
               isTabCandidate(element) {
                let key = Unmanaged.passUnretained(element).toOpaque()
                if seen.insert(key).inserted {
                    result.append(element)
                }
            }

            if let children = axChildren(element) {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }

        return result
    }


    private func axChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref)
        guard status == .success, let children = ref as? [AXUIElement] else { return nil }
        return children
    }

    private func axStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard status == .success else { return nil }
        return ref as? String
    }

    private func axBoolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard status == .success else { return nil }
        if let boolValue = ref as? Bool {
            return boolValue
        }
        if let number = ref as? NSNumber {
            return number.boolValue
        }
        return nil
    }

    private func appleScriptAppName(for bundleIdentifier: String) -> String? {
        switch bundleIdentifier {
        case "com.apple.Safari":
            return "Safari"
        case "com.google.Chrome":
            return "Google Chrome"
        case "com.microsoft.edgemac":
            return "Microsoft Edge"
        case "com.brave.Browser":
            return "Brave Browser"
        case "com.opera.Opera":
            return "Opera"
        case "com.vivaldi.Vivaldi":
            return "Vivaldi"
        default:
            return nil
        }
    }

    private func appleScriptTarget(for bundleIdentifier: String) -> String? {
        if let name = appleScriptAppName(for: bundleIdentifier) {
            return "\"\(name)\""
        }
        return "id \"\(bundleIdentifier)\""
    }

    private func appleScriptPromptScript(bundleIdentifier: String, target: String) -> String? {
        if bundleIdentifier == "com.apple.Safari" {
            return """
            tell application \(target)
              try
                set _url to URL of current tab of front window
              end try
            end tell
            """
        }
        return """
        tell application \(target)
          try
            set _url to URL of active tab of front window
          end try
        end tell
        """
    }

    private func appleScriptTabQueryScript(bundleIdentifier: String, target: String) -> String? {
        if bundleIdentifier == "com.apple.Safari" {
            return """
            tell application \(target)
              set output to ""
              repeat with w in windows
                set wIndex to index of w
                set winTitle to name of w
                set activeIndex to index of current tab of w
                repeat with t in tabs of w
                  set tIndex to index of t
                  try
                    set tID to id of t
                  on error
                    set tID to ""
                  end try
                  set tabTitle to name of t
                  set tabURL to URL of t
                  set isActive to (tIndex = activeIndex)
                  set output to output & winTitle & "\t" & tabTitle & "\t" & tabURL & "\t" & (isActive as string) & "\t" & wIndex & "\t" & tIndex & "\t" & tID & "\n"
                end repeat
              end repeat
              return output
            end tell
            """
        }
        return """
        tell application \(target)
          set output to ""
          set winList to {}
          try
            set winList to windows
          end try
          set wCounter to 0
          repeat with w in winList
            set wCounter to wCounter + 1
            set wIndex to wCounter
            set winTitle to ""
            try
              set winTitle to title of active tab of w
            on error
              try
                set winTitle to name of w
              end try
            end try
            set tabList to {}
            try
              set tabList to tabs of w
            end try
            set activeIndex to 0
            try
              set activeIndex to index of active tab of w
            end try
            set activeURL to ""
            try
              set activeURL to URL of active tab of w
            end try
            set tCounter to 0
            repeat with t in tabList
              set tCounter to tCounter + 1
              set tIndex to tCounter
              set tabTitle to ""
              set tabURL to ""
              try
                set tabTitle to title of t
              end try
              try
                set tabURL to URL of t
              end try
              set tabID to ""
              try
                set tabID to id of t
              end try
              set isActive to false
              if activeIndex is not 0 then
                set isActive to (tIndex = activeIndex)
              end if
              if isActive is false then
                if activeURL is not "" then
                  set isActive to (tabURL = activeURL)
                end if
              end if
              set output to output & winTitle & "\t" & tabTitle & "\t" & tabURL & "\t" & (isActive as string) & "\t" & wIndex & "\t" & tIndex & "\t" & tabID & "\n"
            end repeat
          end repeat
          return output
        end tell
        """
    }

    private nonisolated static func executeAppleScript(_ script: String) -> (output: String?, errorNumber: Int?) {
        guard let appleScript = NSAppleScript(source: script) else { return (nil, nil) }
        var error: NSDictionary?
        let output = appleScript.executeAndReturnError(&error)
        if let error = error, let number = error[NSAppleScript.errorNumber] as? Int {
            return (nil, number)
        }
        return (output.stringValue, nil)
    }

    private func runAppleScript(_ script: String) -> (output: String?, errorNumber: Int?) {
        let work: () -> (output: String?, errorNumber: Int?) = {
            Self.executeAppleScript(script)
        }

        // IMPORTANT (stability): Do NOT hop to main synchronously here.
        // Using DispatchQueue.main.sync can deadlock with background tab refreshes
        // and freeze the app after permissions/minimize cycles.
        if DispatchQueue.getSpecific(key: appleScriptQueueKey) != nil {
            return work()
        }

        var result: (output: String?, errorNumber: Int?) = (nil, nil)
        appleScriptQueue.sync {
            result = work()
        }
        return result
    }

    private func fetchTabsViaCDPForArc(activeURL: String?) -> (tabs: [BrowserTab], connected: Bool, port: Int?, debugLine: String) {
        let preferredPort = arcDevToolsPortCached()
        let ports = arcCDPPorts()
        let normalizedActive = activeURL.flatMap { normalizeTabRuleURL($0) }
        var lastDebug = "ports=\(ports) devtoolsPort=\(preferredPort.map(String.init) ?? "nil")"
        for port in ports {
            let isPreferred = preferredPort != nil && port == preferredPort
            var looksLikeArc = false
            let listURL = URL(string: "http://127.0.0.1:\(port)/json/list")
            let jsonURL = URL(string: "http://127.0.0.1:\(port)/json")
            let entries = listURL.flatMap { fetchJSON(url: $0) as? [[String: Any]] }
                ?? jsonURL.flatMap { fetchJSON(url: $0) as? [[String: Any]] }
            if entries == nil {
                lastDebug = "ports=\(ports) devtoolsPort=\(preferredPort.map(String.init) ?? "nil") | port \(port) /json/list and /json failed"
                continue
            }

            if let versionURL = URL(string: "http://127.0.0.1:\(port)/json/version"),
               let version = fetchJSON(url: versionURL) as? [String: Any] {
                let browserLower = (version["Browser"] as? String)?.lowercased() ?? ""
                let userAgentLower = (version["User-Agent"] as? String)?.lowercased() ?? ""
                looksLikeArc = browserLower.contains("arc") || userAgentLower.contains("arc")
            } else if isPreferred {
                lastDebug = "port \(port) /json ok, version failed"
            }

            guard let entries = entries else {
                lastDebug = "port \(port) /json failed"
                continue
            }

            var tabs: [BrowserTab] = []
            var matchedActive = false
            var typeCounts: [String: Int] = [:]
            for entry in entries {
                let type = (entry["type"] as? String)?.lowercased() ?? "page"
                typeCounts[type, default: 0] += 1
                if type != "page" && type != "tab" && type != "webview" { continue }
                let url = entry["url"] as? String ?? ""
                if url.isEmpty { continue }
                if url.hasPrefix("devtools://") || url.hasPrefix("chrome-devtools://") { continue }
                let title = entry["title"] as? String ?? url
                let isActive = normalizedActive != nil && normalizeTabRuleURL(url) == normalizedActive
                if isActive { matchedActive = true }
                tabs.append(BrowserTab(bundleIdentifier: "company.thebrowser.Browser", title: title, url: url, isActive: isActive, windowTitle: nil))
            }

            let hasArcScheme = tabs.contains { $0.url.lowercased().hasPrefix("arc://") }
            lastDebug = "port \(port) targets=\(entries.count) tabs=\(tabs.count) types=\(typeCounts)"
            if !isPreferred && !looksLikeArc && !matchedActive && !hasArcScheme {
                continue
            }
            return (tabs, true, port, lastDebug)
        }
        if lastDebug.isEmpty {
            lastDebug = "arc ports checked, no /json response"
        }
        return ([], false, nil, lastDebug)
    }

    private func arcCDPPorts() -> [Int] {
        var ports: [Int] = []
        if let port = arcDevToolsPort() {
            ports.append(port)
        }
        ports.append(contentsOf: [9222, 9223, 9224])
        var seen: Set<Int> = []
        return ports.filter { seen.insert($0).inserted }
    }

    private func arcDevToolsPortCached() -> Int? {
        let now = CFAbsoluteTimeGetCurrent()
        if let cached = arcDevToolsPortCache, now - cached.timestamp < 2.0 {
            return cached.port
        }
        let port = arcDevToolsPort()
        arcDevToolsPortCache = (port: port, timestamp: now)
        return port
    }

    private func arcDevToolsPort() -> Int? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent("Library/Application Support/Arc/DevToolsActivePort"),
            home.appendingPathComponent("Library/Application Support/Arc/Default/DevToolsActivePort"),
            home.appendingPathComponent("Library/Application Support/Arc/User Data/DevToolsActivePort"),
            home.appendingPathComponent("Library/Application Support/Arc/User Data/Default/DevToolsActivePort")
        ]
        for url in candidates {
            guard FileManager.default.fileExists(atPath: url.path),
                  let contents = try? String(contentsOf: url),
                  let firstLine = contents.split(whereSeparator: \.isNewline).first,
                  let port = Int(firstLine) else {
                continue
            }
            return port
        }
        // Fallback: search Arc support directory for any DevToolsActivePort file.
        let arcSupport = home.appendingPathComponent("Library/Application Support/Arc")
        if let enumerator = FileManager.default.enumerator(
            at: arcSupport,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            var inspected = 0
            for case let fileURL as URL in enumerator {
                if fileURL.lastPathComponent != "DevToolsActivePort" { continue }
                inspected += 1
                if inspected > 20 { break }
                guard let contents = try? String(contentsOf: fileURL),
                      let firstLine = contents.split(whereSeparator: \.isNewline).first,
                      let port = Int(firstLine) else {
                    continue
                }
                return port
            }
        }
        return nil
    }

    private func fetchJSON(url: URL) -> Any? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Any?
        let task = URLSession.shared.dataTask(with: url) { data, _, _ in
            defer { semaphore.signal() }
            guard let data = data else { return }
            result = try? JSONSerialization.jsonObject(with: data)
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 0.8)
        return result
    }

    private func activeTabFromAX(bundleIdentifier: String, windowsSnapshot: [TrackedWindow]) -> BrowserTab? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else { return nil }
        guard let url = documentURL(forPID: app.processIdentifier) else { return nil }
        let title = app.localizedName ?? "Active Tab"
        return BrowserTab(bundleIdentifier: bundleIdentifier, title: title, url: url, isActive: true, windowTitle: nil)
    }

    private func activeURLForBundleID(_ bundleIdentifier: String) -> String? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else { return nil }
        return documentURL(forPID: app.processIdentifier)
    }

    private func normalizeTabRuleURL(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        components?.query = nil
        guard var normalized = components?.string?.lowercased() else { return nil }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private func normalizeURLRuleInput(_ input: String) -> String? {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }
        guard let normalized = normalizeTabRuleURL(trimmed),
              !isGenericTabURL(normalized) else {
            return nil
        }
        return "url:\(normalized)"
    }

    private func displayURLRule(_ rule: String) -> String? {
        guard let parsed = parseTabRule(rule) else { return nil }
        switch parsed {
        case .url(let url):
            return url
        case .urlTitle(let url, _):
            return url
        default:
            return nil
        }
    }

    private enum TabRule {
        case url(String)
        case tab(Int, Int)
        case tabID(Int)
        case urlTitle(String, String)
    }

    private func parseTabRule(_ rule: String) -> TabRule? {
        if rule.hasPrefix("url:") {
            return .url(String(rule.dropFirst(4)))
        }
        if rule.hasPrefix("urltitle:") {
            let payload = String(rule.dropFirst(9))
            let parts = payload.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                return .urlTitle(String(parts[0]), String(parts[1]))
            }
            return .url(payload)
        }
        if rule.hasPrefix("tab:") {
            let parts = rule.dropFirst(4).split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2,
               let w = Int(parts[0]),
               let t = Int(parts[1]) {
                return .tab(w, t)
            }
            return nil
        }
        if rule.hasPrefix("tabid:") {
            if let id = Int(rule.dropFirst(6)) {
                return .tabID(id)
            }
            return nil
        }
        // Backward compatibility: plain URL rules without prefix.
        return .url(rule)
    }

    private func isGenericTabURL(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased() else {
            return true
        }
        return scheme == "favorites" || scheme == "about" || scheme == "chrome" || scheme == "devtools"
    }

    private func tabRuleKey(for tab: BrowserTab) -> String? {
        if let tabID = tab.tabID {
            return "tabid:\(tabID)"
        }

        let isSafari = tab.bundleIdentifier == "com.apple.Safari"
        let normalized = normalizeTabRuleURL(tab.url)
        let isGeneric = normalized.map(isGenericTabURL) ?? true
        let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Safari: prefer URL/title rules over index so tab reordering doesn't move redaction.
        if isSafari, let normalized, !isGeneric {
            if !title.isEmpty {
                return "urltitle:\(normalized)|\(title)"
            }
            return "url:\(normalized)"
        }

        if let w = tab.windowIndex, let t = tab.tabIndex {
            if w > 0, t > 0 {
                return "tab:\(w):\(t)"
            }
        }

        if let normalized, !isGeneric {
            if !title.isEmpty {
                return "urltitle:\(normalized)|\(title)"
            }
            return "url:\(normalized)"
        }
        return nil
    }

    private func tabRuleApplies(tab: BrowserTab, rules: Set<String>) -> Bool {
        let normalizedURL = normalizeTabRuleURL(tab.url) ?? tab.url.lowercased()
        let isGeneric = isGenericTabURL(normalizedURL)
        let normalizedTitle = tab.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for rule in rules {
            guard let parsed = parseTabRule(rule) else { continue }
            switch parsed {
            case .url(let ruleURL):
                if isGeneric { continue }
                if tabRuleMatches(activeURL: tab.url, rule: ruleURL) {
                    return true
                }
            case .tab(let w, let t):
                if tab.tabID != nil { continue }
                if tab.windowIndex == w && tab.tabIndex == t {
                    return true
                }
            case .tabID(let id):
                if let tabID = tab.tabID, tabID == id {
                    return true
                }
            case .urlTitle(let ruleURL, let ruleTitle):
                if isGeneric { continue }
                if tabRuleMatches(activeURL: tab.url, rule: ruleURL) {
                    let ruleTitleNorm = ruleTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !ruleTitleNorm.isEmpty,
                       (!normalizedTitle.isEmpty &&
                        (normalizedTitle == ruleTitleNorm || normalizedTitle.contains(ruleTitleNorm) || ruleTitleNorm.contains(normalizedTitle))) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func rulesMatchingTab(tab: BrowserTab, rules: Set<String>) -> Set<String> {
        var matches: Set<String> = []
        let normalizedURL = normalizeTabRuleURL(tab.url) ?? tab.url.lowercased()
        let isGeneric = isGenericTabURL(normalizedURL)
        let normalizedTitle = tab.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for rule in rules {
            guard let parsed = parseTabRule(rule) else { continue }
            switch parsed {
            case .url(let ruleURL):
                if isGeneric { continue }
                if tabRuleMatches(activeURL: tab.url, rule: ruleURL) {
                    matches.insert(rule)
                }
            case .tab(let w, let t):
                if tab.windowIndex == w && tab.tabIndex == t {
                    matches.insert(rule)
                }
            case .tabID(let id):
                if let tabID = tab.tabID, tabID == id {
                    matches.insert(rule)
                }
            case .urlTitle(let ruleURL, let ruleTitle):
                if isGeneric { continue }
                if tabRuleMatches(activeURL: tab.url, rule: ruleURL) {
                    let ruleTitleNorm = ruleTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !ruleTitleNorm.isEmpty,
                       (!normalizedTitle.isEmpty &&
                        (normalizedTitle == ruleTitleNorm || normalizedTitle.contains(ruleTitleNorm) || ruleTitleNorm.contains(normalizedTitle))) {
                        matches.insert(rule)
                    }
                }
            }
        }
        return matches
    }

    private func rulesContainURLMatch(_ rules: Set<String>, activeURL: String) -> Bool {
        for rule in rules {
            if case .url(let ruleURL) = parseTabRule(rule) {
                if tabRuleMatches(activeURL: activeURL, rule: ruleURL) {
                    return true
                }
            }
        }
        return false
    }

    private func windowIDsForTabSelection(tab: BrowserTab) -> Set<CGWindowID> {
        let bundleIdentifier = tab.bundleIdentifier
        let targetTitle = (tab.windowTitle ?? tab.title).trimmingCharacters(in: .whitespacesAndNewlines)
        var matchedIDs: Set<CGWindowID> = []

        if !targetTitle.isEmpty {
            for window in windowMap.values {
                guard windowMatchesBundle(window: window, bundleID: bundleIdentifier) else { continue }
                let windowTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if windowTitle == targetTitle || windowTitle.contains(targetTitle) || targetTitle.contains(windowTitle) {
                    matchedIDs.insert(canonicalWindowID(window.windowID))
                }
            }
        }

        if !matchedIDs.isEmpty {
            return matchedIDs
        }

        let frontmostByPID = frontmostWindowIDsByPID()
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        for app in runningApps {
            if let bestID = bestWindowID(for: app.processIdentifier, frontmostByPID: frontmostByPID) {
                matchedIDs.insert(canonicalWindowID(bestID))
            }
        }
        return matchedIDs
    }

    private func tabRuleMatches(activeURL: String, rule: String) -> Bool {
        let activeNorm = normalizeTabRuleURL(activeURL) ?? activeURL.lowercased()
        let ruleNorm = normalizeTabRuleURL(rule) ?? rule.lowercased()

        if let activeHost = URLComponents(string: activeNorm)?.host?.lowercased(),
           let ruleHost = URLComponents(string: ruleNorm)?.host?.lowercased(),
           activeHost == ruleHost {
            return true
        }

        if activeNorm == ruleNorm {
            return true
        }
        if activeNorm.hasPrefix(ruleNorm) || ruleNorm.hasPrefix(activeNorm) {
            return true
        }
        return false
    }

    private func applyDomainRulesIfNeeded() {
        guard needsApplyDomainRules else { return }
        needsApplyDomainRules = false
        applyDomainRules()
    }

    private func windowIDsForTabRules(bundleIdentifier: String) -> Set<CGWindowID> {
        let rules = (tabRules[bundleIdentifier] ?? []).union(urlRules[bundleIdentifier] ?? [])
        guard !rules.isEmpty else { return [] }

        if bundleIdentifier == "company.thebrowser.Browser" {
            guard let activeURL = activeTabURLByBundleID[bundleIdentifier],
                  let normalized = normalizeTabRuleURL(activeURL),
                  rulesContainURLMatch(rules, activeURL: activeURL) else {
                return []
            }
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
                return []
            }
            let pid = app.processIdentifier
            let frontmostByPID = frontmostWindowIDsByPID()
            let focusedID = focusedWindowID(for: pid)
            let largestID = largestWindowID(for: pid)
            var targetID: CGWindowID?
            if let focusedID = focusedID, windowInfo(for: focusedID) != nil {
                targetID = focusedID
                if let largestID = largestID,
                   focusedID != largestID,
                   let focusedArea = windowArea(for: focusedID),
                   let largestArea = windowArea(for: largestID),
                   focusedArea < (largestArea * 0.7) {
                    targetID = largestID
                }
            } else {
                targetID = largestID ?? frontmostByPID[pid]
            }
            if let windowID = targetID {
                if bundleIdentifier == "com.apple.Safari" {
                    tabRuleDebugLine = "Safari: Arc path matched window \(windowID)"
                }
                return [canonicalWindowID(windowID)]
            }
            return []
        }

        let tabs = browserTabsByBundleID[bundleIdentifier] ?? []
        guard !tabs.isEmpty else { return [] }

        if bundleIdentifier == "com.apple.Safari" {
            tabRuleDebugLine = "Safari: tabs=\(tabs.count)"
        }

        var activeByWindow: [String: BrowserTab] = [:]
        for tab in tabs where tab.isActive {
            let key = (tab.windowTitle ?? tab.title).trimmingCharacters(in: .whitespacesAndNewlines)
            if activeByWindow[key] == nil {
                activeByWindow[key] = tab
            }
        }

        if activeByWindow.isEmpty {
            let fallbackURL = activeTabURLByBundleID[bundleIdentifier] ?? activeURLForBundleID(bundleIdentifier)
            let normalizedFallback = fallbackURL.flatMap { normalizeTabRuleURL($0) ?? $0.lowercased() }
            if let normalizedFallback = normalizedFallback {
                for tab in tabs {
                    let normalizedTab = normalizeTabRuleURL(tab.url) ?? tab.url.lowercased()
                    if normalizedTab == normalizedFallback {
                        let key = (tab.windowTitle ?? tab.title).trimmingCharacters(in: .whitespacesAndNewlines)
                        if activeByWindow[key] == nil {
                            activeByWindow[key] = tab
                        }
                    }
                }
            }
        }

        // CRITICAL (Chrome tab isolation): Only use active-tab matches to derive window IDs.
        // Do NOT fall back to "any matching tab" for Chrome, or a single tab toggle will
        // redact the entire window (all tabs). Ask before changing this behavior.
        var titlesToRedact: [String] = []
        for (title, tab) in activeByWindow {
            if tabRuleApplies(tab: tab, rules: rules) {
                titlesToRedact.append(title)
            }
        }

        if titlesToRedact.isEmpty {
            if bundleIdentifier == "com.apple.Safari" {
                tabRuleDebugLine = "Safari: no active tab match (titles empty)"
            }
            return []
        }

        var matchedIDs = Set<CGWindowID>()
        for window in windowMap.values {
            guard windowMatchesBundle(window: window, bundleID: bundleIdentifier) else { continue }
            let windowTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
            for title in titlesToRedact {
                if title.isEmpty { continue }
                if windowTitle == title || windowTitle.contains(title) || title.contains(windowTitle) {
                    matchedIDs.insert(canonicalWindowID(window.windowID))
                    break
                }
            }
        }
        if !matchedIDs.isEmpty {
            if bundleIdentifier == "com.apple.Safari" {
                tabRuleDebugLine = "Safari: title match -> windows=\(matchedIDs)"
            }
            return matchedIDs
        }

        // Fallback: if we can't match window titles, use the best candidate window for this app.
        let frontmostByPID = frontmostWindowIDsByPID()
        var fallbackIDs = Set<CGWindowID>()
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        for app in runningApps {
            if let bestID = bestWindowID(for: app.processIdentifier, frontmostByPID: frontmostByPID) {
                fallbackIDs.insert(canonicalWindowID(bestID))
            }
        }
        if bundleIdentifier == "com.apple.Safari" {
            tabRuleDebugLine = "Safari: title miss, fallback windows=\(fallbackIDs)"
        }
        return fallbackIDs
    }

    private func bestWindowID(for pid: pid_t, frontmostByPID: [pid_t: CGWindowID]) -> CGWindowID? {
        let focusedID = focusedWindowID(for: pid)
        let largestID = largestWindowID(for: pid)
        if let focusedID = focusedID, windowInfo(for: focusedID) != nil {
            var targetID: CGWindowID? = focusedID
            if let largestID = largestID,
               focusedID != largestID,
               let focusedArea = windowArea(for: focusedID),
               let largestArea = windowArea(for: largestID),
               focusedArea < (largestArea * 0.7) {
                targetID = largestID
            }
            return targetID
        }
        return largestID ?? frontmostByPID[pid]
    }

    // MARK: - Domain Rules
    private func applyDomainRules() {
        let hasRules = !(domainRules.isEmpty && tabRules.isEmpty && urlRules.isEmpty)

        var shouldBeRedacted: Set<CGWindowID> = []
        let frontmostByPID = frontmostWindowIDsByPID()

        if hasRules {
            // Tab rules: redact windows whose active tab URL matches a saved rule.
            for bundleID in Set(tabRules.keys).union(urlRules.keys) {
                let targetIDs = windowIDsForTabRules(bundleIdentifier: bundleID)
                for windowID in targetIDs {
                    let resolvedID = canonicalWindowID(windowID)
                    shouldBeRedacted.insert(resolvedID)
                    if overlays[resolvedID] != nil, redactionSources[resolvedID] != .manual {
                        redactionSources[resolvedID] = .tabRule
                    }
                    guard overlays[resolvedID] == nil,
                          redactionSources[resolvedID] != .manual else {
                        continue
                    }

                    let existing = windowMap[resolvedID]
                    let pid = existing?.ownerPID ?? ownerPID(for: resolvedID)
                    let axFrame = pid.flatMap { focusedAXWindow(forPID: $0).flatMap { self.axFrame($0) } }

                    if let pid = pid,
                       let window = existing ?? makeTrackedWindow(windowID: resolvedID, pid: pid, bundleID: bundleID, axFrame: axFrame) {
                        markAnimateOnAdd(windowID: resolvedID)
                        addRedaction(for: window, source: .tabRule)
                        window.isRedacted = true
                    }
                }
            }

            let bundlesToCheck = Set(domainRules.keys).union(tabRules.keys).union(urlRules.keys)
            for bundleID in bundlesToCheck {
                guard WindowManager.domainRuleSupportedBundleIDs.contains(bundleID) || tabRules[bundleID] != nil else { continue }
                let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                for app in runningApps {
                    let pid = app.processIdentifier
                    let focusedID = focusedWindowID(for: pid)
                    let largestID = largestWindowID(for: pid)
                    var targetID: CGWindowID?
                    if let focusedID = focusedID, windowInfo(for: focusedID) != nil {
                        targetID = focusedID
                        if let largestID = largestID,
                           focusedID != largestID,
                           let focusedArea = windowArea(for: focusedID),
                           let largestArea = windowArea(for: largestID),
                           focusedArea < (largestArea * 0.7) {
                            targetID = largestID
                        }
                    } else {
                        targetID = largestID ?? frontmostByPID[pid]
                    }
                    guard let windowID = targetID else {
                        continue
                    }

                    var shouldRedact = false
                    if let rule = domainRules[bundleID],
                       let host = documentHost(forPID: pid),
                       hostMatchesRule(host, rule: rule) {
                        shouldRedact = true
                    }

                    // Tab rules handled via windowIDsForTabRules

                    if shouldRedact {
                        let resolvedID = canonicalWindowID(windowID)
                        shouldBeRedacted.insert(resolvedID)
                        if overlays[resolvedID] == nil,
                           redactionSources[resolvedID] != .manual {
                            let axFrame = focusedAXWindow(forPID: pid).flatMap { self.axFrame($0) }
                            if let window = windowMap[resolvedID] ?? makeTrackedWindow(windowID: resolvedID, pid: pid, bundleID: bundleID, axFrame: axFrame) {
                                markAnimateOnAdd(windowID: resolvedID)
                                addRedaction(for: window, source: .domainRule)
                                window.isRedacted = true
                            }
                        }
                    }
                }
            }
        }

        let autoRedactedIDs = overlays.keys.filter { redactionSources[$0] != .manual }
        for windowID in autoRedactedIDs {
            if !shouldBeRedacted.contains(windowID) {
                markAnimateOnRemove(windowID: windowID)
                removeRedaction(for: windowID)
                if let window = windowMap[windowID] {
                    window.isRedacted = false
                }
            }
        }
    }

    private func frontmostWindowIDsByPID() -> [pid_t: CGWindowID] {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }

        var result: [pid_t: CGWindowID] = [:]
        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? Double,
                  let height = bounds["Height"] as? Double else {
                continue
            }

            if result[ownerPID] != nil { continue }
            if width < Constants.minWindowWidth || height < Constants.minWindowHeight { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            result[ownerPID] = windowID
        }
        return result
    }


    private func ownerPID(for windowID: CGWindowID) -> pid_t? {
        guard let windowList = CGWindowListCopyWindowInfo([.optionIncludingWindow, .excludeDesktopElements], windowID) as? [[String: Any]],
              let info = windowList.first,
              let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t else {
            return nil
        }
        return ownerPID
    }

    private func largestWindowID(for pid: pid_t) -> CGWindowID? {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var bestID: CGWindowID?
        var bestArea: Double = 0
        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? Double,
                  let height = bounds["Height"] as? Double else {
                continue
            }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            if width < Constants.minWindowWidth || height < Constants.minWindowHeight { continue }
            let area = width * height
            if area > bestArea {
                bestArea = area
                bestID = windowID
            }
        }
        return bestID
    }

    private func windowArea(for windowID: CGWindowID) -> Double? {
        guard let info = windowInfo(for: windowID) else { return nil }
        return Double(info.bounds.width * info.bounds.height)
    }

    private func focusedWindowID(for pid: pid_t) -> CGWindowID? {
        guard AXIsProcessTrusted() else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        let focused = axFocusedWindow(appElement)
        let main = axMainWindow(appElement) ?? focused
        guard let candidate = main ?? focused,
              let axFrame = axFrame(candidate) else {
            return nil
        }
        if let axID = Self.axWindowID(candidate), windowInfo(for: axID) != nil {
            let key = Unmanaged.passUnretained(candidate).toOpaque()
            axElementToWindowID[key] = axID
            axWindowByWindowID[axID] = candidate
            return axID
        }
        let axTitle = axString(candidate, attribute: kAXTitleAttribute) ?? ""

        var bestID: CGWindowID?
        var bestScore: CGFloat = .greatestFiniteMagnitude
        for window in windowMap.values where window.ownerPID == pid {
            if window.bounds.width < Constants.minWindowWidth || window.bounds.height < Constants.minWindowHeight {
                continue
            }
            let titleMismatch: Bool
            if !axTitle.isEmpty, !window.title.isEmpty {
                titleMismatch = !axTitle.localizedCaseInsensitiveContains(window.title) &&
                    !window.title.localizedCaseInsensitiveContains(axTitle)
            } else {
                titleMismatch = false
            }

            let dx = abs(axFrame.minX - window.bounds.minX)
            let dy = abs(axFrame.minY - window.bounds.minY)
            let dw = abs(axFrame.width - window.bounds.width)
            let dh = abs(axFrame.height - window.bounds.height)
            let penalty: CGFloat = titleMismatch ? 200 : 0
            let score = dx + dy + dw + dh + penalty

            if dx < 180 && dy < 180 && dw < 280 && dh < 300 && score < bestScore {
                bestScore = score
                bestID = window.windowID
            }
        }

        guard let matchedID = bestID else { return nil }
        let key = Unmanaged.passUnretained(candidate).toOpaque()
        axElementToWindowID[key] = matchedID
        axWindowByWindowID[matchedID] = candidate
        return matchedID
    }

    private nonisolated static func axWindowID(_ window: AXUIElement) -> CGWindowID? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(window, "AXWindowNumber" as CFString, &ref)
        guard status == .success, let number = ref as? NSNumber else { return nil }
        return CGWindowID(number.intValue)
    }

    private func focusedAXWindow(forPID pid: pid_t) -> AXUIElement? {
        guard AXIsProcessTrusted() else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        return axMainWindow(appElement) ?? axFocusedWindow(appElement)
    }

    private func documentHost(forPID pid: pid_t) -> String? {
        guard let window = focusedAXWindow(forPID: pid),
              let raw = axString(window, attribute: kAXDocumentAttribute as String) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let host = url.host {
            return normalizeHost(host)
        }
        return normalizeHost(trimmed)
    }

    private func documentURL(forPID pid: pid_t) -> String? {
        guard let window = focusedAXWindow(forPID: pid),
              let raw = axString(window, attribute: kAXDocumentAttribute as String) else {
            return nil
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeTrackedWindow(windowID: CGWindowID, pid: pid_t, bundleID: String?, axFrame: CGRect? = nil) -> TrackedWindow? {
        let info = windowInfo(for: windowID)
        let bounds: CGRect
        let windowLayer: Int
        let isOnscreen: Bool
        if let info = info {
            bounds = info.bounds
            windowLayer = info.windowLayer
            isOnscreen = info.isOnscreen
        } else if let axFrame = axFrame {
            let normalized = normalizeAXBounds(axFrame, cgBounds: nil)
            bounds = normalized
            windowLayer = NSWindow.Level.normal.rawValue
            isOnscreen = true
        } else {
            return nil
        }
        let ownerName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? (bundleID ?? "Unknown App")
        var title = windowTitle(for: windowID)
        if title.isEmpty {
            title = ownerName
        }
        return TrackedWindow(
            windowID: windowID,
            title: title,
            ownerName: ownerName,
            ownerPID: pid,
            axPID: pid,
            bundleIdentifier: bundleID,
            bounds: bounds,
            isRedacted: overlays[windowID] != nil,
            windowLayer: windowLayer,
            isOnscreen: isOnscreen
        )
    }

    private func windowTitle(for windowID: CGWindowID) -> String {
        guard let windowList = CGWindowListCopyWindowInfo([.optionIncludingWindow, .excludeDesktopElements], windowID) as? [[String: Any]],
              let info = windowList.first else {
            return ""
        }
        return info[kCGWindowName as String] as? String ?? ""
    }

    private func documentHost(for window: TrackedWindow) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        if axWindowByWindowID[window.windowID] == nil {
            _ = attachAXTracking(for: window)
        }
        guard let axWindow = axWindowByWindowID[window.windowID],
              let raw = axString(axWindow, attribute: kAXDocumentAttribute as String) else {
            return nil
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let host = url.host {
            return normalizeHost(host)
        }

        return normalizeHost(trimmed)
    }

    private func normalizeDomain(_ input: String?) -> String? {
        guard let raw = input?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        if let url = URL(string: raw), let host = url.host {
            return normalizeHost(host)
        }
        return normalizeHost(raw)
    }

    private func normalizeHost(_ host: String) -> String {
        let lowered = host.lowercased()
        if lowered.hasPrefix("www.") {
            return String(lowered.dropFirst(4))
        }
        return lowered
    }

    private func hostMatchesRule(_ host: String, rule: String) -> Bool {
        let normalizedHost = normalizeHost(host)
        let normalizedRule = normalizeHost(rule)
        if normalizedHost == normalizedRule {
            return true
        }
        return normalizedHost.hasSuffix("." + normalizedRule)
    }

    private func loadDomainRules() {
        guard let data = UserDefaults.standard.data(forKey: domainRulesKey),
              let stored = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        domainRules = stored
        needsApplyDomainRules = true
    }

    private func persistDomainRules() {
        guard let data = try? JSONEncoder().encode(domainRules) else { return }
        UserDefaults.standard.set(data, forKey: domainRulesKey)
    }

    private func loadTabRules() {
        guard let data = UserDefaults.standard.data(forKey: tabRulesKey),
              let stored = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return
        }
        var rules: [String: Set<String>] = [:]
        for (bundleID, urls) in stored {
            rules[bundleID] = Set(urls)
        }
        tabRules = rules
        needsApplyDomainRules = true
    }

    private func persistTabRules() {
        var stored: [String: [String]] = [:]
        for (bundleID, rules) in tabRules {
            stored[bundleID] = Array(rules)
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        UserDefaults.standard.set(data, forKey: tabRulesKey)
    }

    private func loadURLRules() {
        guard let data = UserDefaults.standard.data(forKey: urlRulesKey),
              let stored = try? JSONDecoder().decode([String: [String]].self, from: data) else {
            return
        }
        var rules: [String: Set<String>] = [:]
        for (bundleID, urls) in stored {
            rules[bundleID] = Set(urls)
        }
        urlRules = rules
        needsApplyDomainRules = true
    }

    private func persistURLRules() {
        var stored: [String: [String]] = [:]
        for (bundleID, rules) in urlRules {
            stored[bundleID] = Array(rules)
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        UserDefaults.standard.set(data, forKey: urlRulesKey)
    }

    private func loadAXTabOptIn() {
        guard let data = UserDefaults.standard.data(forKey: axTabOptInKey),
              let stored = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        axTabOptInBundleIDs = Set(stored)
    }

    private func persistAXTabOptIn() {
        let stored = Array(axTabOptInBundleIDs)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        UserDefaults.standard.set(data, forKey: axTabOptInKey)
    }
    
    private func axCornerRadius(_ element: AXUIElement) -> CGFloat? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, "AXCornerRadius" as CFString, &ref)
        guard status == .success, let number = ref as? NSNumber else { return nil }
        return CGFloat(truncating: number)
    }

    private func markAnimateOnAdd(windowID: CGWindowID) {
        animateOnAddWindowIDs.insert(canonicalWindowID(windowID))
    }

    private func markAnimateOnRemove(windowID: CGWindowID) {
        animateOnRemoveWindowIDs.insert(canonicalWindowID(windowID))
    }

    private func shouldAnimateAdd(windowID: CGWindowID) -> Bool {
        let resolved = canonicalWindowID(windowID)
        if animateOnAddWindowIDs.contains(resolved) {
            animateOnAddWindowIDs.remove(resolved)
            return true
        }
        return false
    }

    private func shouldAnimateRemove(windowID: CGWindowID) -> Bool {
        let resolved = canonicalWindowID(windowID)
        if animateOnRemoveWindowIDs.contains(resolved) {
            animateOnRemoveWindowIDs.remove(resolved)
            return true
        }
        return false
    }
}

final class PeekholeOverlayView: NSView {
    private enum Defaults {
        static let holeRadius: CGFloat = 80
        static let overlayAlpha: CGFloat = 1.0
        static let cornerRadius: CGFloat = 12
        static let debugRing: Bool = false
        static let introTileAlpha: CGFloat = 0.55
        static let introGridAlpha: CGFloat = 0.1
        static let introBaseAlpha: CGFloat = 0.0
        static let introTileMinSize: CGFloat = 8
        static let introTileMaxSize: CGFloat = 16
        static let introTileSpacingRatio: CGFloat = 0.22
    }

    var holeCenter: CGPoint? {
        didSet {
            updateLabelVisibility()
            needsDisplay = true
        }
    }
    var holeRadius: CGFloat = Defaults.holeRadius {
        didSet { needsDisplay = true }
    }
    var overlayColor: NSColor = NSColor.black.withAlphaComponent(Defaults.overlayAlpha) {
        didSet { needsDisplay = true }
    }
    var cornerRadius: CGFloat = Defaults.cornerRadius {
        didSet {
            needsDisplay = true
        }
    }

    private var introAnimationStart: CFTimeInterval?
    private var introAnimationDuration: CFTimeInterval = 0.1
    private var introTimer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    deinit {
        introTimer?.invalidate()
    }

    override var isOpaque: Bool {
        false
    }

    func playIntroAnimation(duration: TimeInterval = 0.1) {
        introTimer?.invalidate()
        introAnimationDuration = max(0.01, duration)
        introAnimationStart = CACurrentMediaTime()
        updateLabelVisibility()

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            if self.introProgress >= 1.0 {
                timer.invalidate()
                self.introTimer = nil
                self.introAnimationStart = nil
                self.updateLabelVisibility()
            }
            self.needsDisplay = true
        }
        timer.tolerance = 0.005
        introTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let progress = introProgress
        let suppressHole = progress < 1.0
        let activeHoleCenter = suppressHole ? nil : holeCenter

        if progress >= 1.0 || Defaults.introBaseAlpha > 0.001 {
            let baseColor: NSColor
            if progress < 1.0 {
                baseColor = overlayColor.withAlphaComponent(Defaults.introBaseAlpha)
            } else {
                baseColor = overlayColor
            }
            ctx.setFillColor(baseColor.cgColor)
        }
        let rounded = CGPath(
            roundedRect: bounds,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )

        if let holeCenter = activeHoleCenter {
            let holeRect = CGRect(
                x: holeCenter.x - holeRadius,
                y: holeCenter.y - holeRadius,
                width: holeRadius * 2,
                height: holeRadius * 2
            )
            let holePath = CGPath(ellipseIn: holeRect, transform: nil)
            let combined = CGMutablePath()
            combined.addPath(rounded)
            combined.addPath(holePath)
            ctx.addPath(combined)
            ctx.drawPath(using: .eoFill)

            if Defaults.debugRing {
                ctx.setStrokeColor(NSColor.systemYellow.cgColor)
                ctx.setLineWidth(2)
                ctx.strokeEllipse(in: holeRect.insetBy(dx: -1, dy: -1))
            }
        } else if progress >= 1.0 || Defaults.introBaseAlpha > 0.001 {
            ctx.addPath(rounded)
            ctx.fillPath()
        }
        if progress < 1.0 {
            drawIntroTiles(ctx: ctx, progress: progress, holeCenter: activeHoleCenter)
        }
    }

    private func setLabelVisible(_ visible: Bool) {
        for subview in subviews {
            if subview.identifier?.rawValue == "redactionLabel" {
                subview.isHidden = !visible
            }
        }
    }

    private func updateLabelVisibility() {
        // Hide label during intro animation or when peekhole is active.
        let introActive = introAnimationStart != nil
        let shouldShow = !introActive && holeCenter == nil
        setLabelVisible(shouldShow)
    }

    private var introProgress: CGFloat {
        guard let start = introAnimationStart else { return 1.0 }
        let elapsed = max(0.0, CACurrentMediaTime() - start)
        let raw = min(1.0, elapsed / introAnimationDuration)
        let t = CGFloat(raw)
        return t * t * (3 - 2 * t)
    }

    private func drawIntroTiles(ctx: CGContext, progress: CGFloat, holeCenter: CGPoint?) {
        if progress <= 0.02 { return }
        let fade = max(0.0, 1.0 - progress)
        let tileAlpha = Defaults.introTileAlpha * fade
        let gridAlpha = Defaults.introGridAlpha
        guard tileAlpha > 0.001 || gridAlpha > 0.001 else { return }

        let sizeReference = min(bounds.width, bounds.height)
        let tileSize = min(Defaults.introTileMaxSize, max(Defaults.introTileMinSize, sizeReference / 28))
        let spacing = max(2.0, tileSize * Defaults.introTileSpacingRatio)
        let step = tileSize + spacing
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let maxRadius = hypot(bounds.width, bounds.height) * 0.55
        let circleProgress = pow(progress, 0.85)
        let radius = maxRadius * circleProgress
        if radius < 1.0 { return }

        ctx.saveGState()

        let rounded = CGPath(
            roundedRect: bounds,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
        if let holeCenter = holeCenter {
            let holeRect = CGRect(
                x: holeCenter.x - holeRadius,
                y: holeCenter.y - holeRadius,
                width: holeRadius * 2,
                height: holeRadius * 2
            )
            let holePath = CGPath(ellipseIn: holeRect, transform: nil)
            let combined = CGMutablePath()
            combined.addPath(rounded)
            combined.addPath(holePath)
            ctx.addPath(combined)
            ctx.clip(using: .evenOdd)
        } else {
            ctx.addPath(rounded)
            ctx.clip()
        }

        if gridAlpha > 0.001 {
            ctx.setFillColor(NSColor.black.withAlphaComponent(gridAlpha).cgColor)
            var y: CGFloat = 0
            while y < bounds.height {
                var x: CGFloat = 0
                while x < bounds.width {
                    let tileRect = CGRect(x: x, y: y, width: tileSize, height: tileSize)
                    let path = CGPath(roundedRect: tileRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
                    ctx.addPath(path)
                    ctx.fillPath()
                    x += step
                }
                y += step
            }
        }

        var y: CGFloat = 0
        while y < bounds.height {
            var x: CGFloat = 0
            while x < bounds.width {
                let tileRect = CGRect(x: x, y: y, width: tileSize, height: tileSize)
                let tileCenter = CGPoint(x: x + tileSize * 0.5, y: y + tileSize * 0.5)
                let dist = hypot(tileCenter.x - center.x, tileCenter.y - center.y)
                if dist <= radius + step {
                    let norm = min(1.0, dist / max(radius, 1.0))
                    let localAlpha = tileAlpha * (0.35 + (1.0 - norm) * 0.65)
                    if localAlpha > 0.001 {
                        let color = NSColor(white: 0.0, alpha: localAlpha)
                        ctx.setFillColor(color.cgColor)
                        let path = CGPath(roundedRect: tileRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
                        ctx.addPath(path)
                        ctx.fillPath()
                    }
                }
                x += step
            }
            y += step
        }

        ctx.restoreGState()
    }
}

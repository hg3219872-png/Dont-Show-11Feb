import SwiftUI
import AppKit

enum WindowFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case redacted = "Redacted"
    case active = "Active"
    
    var id: String { rawValue }
}

struct MainContentView: View {
    @StateObject private var windowManager = WindowManager()
    @StateObject private var permissionManager = ScreenRecordingPermissionManager()
    @StateObject private var accessibilityPermissionManager = AccessibilityPermissionManager()
    @State private var selectedFilter: WindowFilter = .all
    @AppStorage("previewsEnabled") private var previewsEnabled = true
    @State private var editingDomainRule: DomainRuleEditorState?

    private let buildID: String = {
        let bundle = Bundle.main
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "Build \(version) (\(build))"
    }()
    
    private var filteredWindows: [TrackedWindow] {
        switch selectedFilter {
        case .all:
            return windowManager.availableWindows
        case .redacted:
            return windowManager.availableWindows.filter { $0.isRedacted }
        case .active:
            return windowManager.availableWindows.filter { $0.isOnscreen }
        }
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HeaderView(redactedCount: windowManager.redactedCount, buildID: buildID)

            if !permissionManager.hasPermission {
                PermissionBanner(
                    requestAction: { permissionManager.requestPermission() },
                    settingsAction: { permissionManager.openSystemSettings() },
                    relaunchAction: { permissionManager.relaunchApp() }
                )
            }

            if !accessibilityPermissionManager.hasPermission {
                AccessibilityPermissionBanner(
                    requestAction: { accessibilityPermissionManager.requestPermission() },
                    settingsAction: { accessibilityPermissionManager.openSystemSettings() },
                    relaunchAction: { accessibilityPermissionManager.relaunchApp() }
                )
            }

            AccessibilityStatusRow(
                hasPermission: accessibilityPermissionManager.hasPermission,
                requestAction: { accessibilityPermissionManager.requestPermission() },
                settingsAction: { accessibilityPermissionManager.openSystemSettings() },
                relaunchAction: { accessibilityPermissionManager.relaunchApp() }
            )

            if !windowManager.automationDeniedBundleIDs.isEmpty {
                AutomationPermissionBanner(
                    appNames: automationDeniedAppNames(),
                    settingsAction: { openAutomationSettings() },
                    retryAction: { windowManager.forceRefreshBrowserTabs() }
                )
            }
            
            Divider()
            
            // Main content
            HStack(spacing: 0) {
                // Sidebar
                SidebarView(
                    windowManager: windowManager,
                    selectedFilter: $selectedFilter,
                    previewsEnabled: $previewsEnabled
                )
                    .frame(width: 200)
                    .background(Color(NSColor.controlBackgroundColor))
                
                Divider()
                
                // Window list
                WindowListView(
                    windowManager: windowManager,
                    windows: filteredWindows,
                    hasPermission: permissionManager.hasPermission,
                    previewsEnabled: previewsEnabled,
                    onEditDomainRule: { window in
                        guard let bundleID = window.bundleIdentifier else { return }
                        editingDomainRule = DomainRuleEditorState(
                            bundleIdentifier: bundleID,
                            appName: window.ownerName
                        )
                    }
                )
            }
            
            Divider()
            
            // Status bar
            StatusBarView(
                windowManager: windowManager,
                hasPermission: permissionManager.hasPermission
            )
        }
        .sheet(item: $editingDomainRule) { state in
            DomainRuleEditorView(
                windowManager: windowManager,
                appName: state.appName,
                bundleIdentifier: state.bundleIdentifier
            )
        }
        .onAppear {
            permissionManager.refresh()
            accessibilityPermissionManager.refresh()
            if permissionManager.hasPermission {
                windowManager.startTracking()
                windowManager.setPreviewsEnabled(previewsEnabled)
            }
        }
        .onDisappear {
            windowManager.stopTracking()
        }
        .onReceive(NotificationCenter.default.publisher(for: .clearAllRedactions)) { _ in
            windowManager.clearAllRedactions()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissionManager.refresh()
            accessibilityPermissionManager.refresh()
        }
        .onChange(of: permissionManager.hasPermission) { hasPermission in
            if hasPermission {
                windowManager.startTracking()
                windowManager.setPreviewsEnabled(previewsEnabled)
            } else {
                windowManager.stopTracking()
            }
        }
        .onChange(of: previewsEnabled) { enabled in
            windowManager.setPreviewsEnabled(enabled)
        }
    }

    private func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    private func automationDeniedAppNames() -> [String] {
        let bundleIDs = windowManager.automationDeniedBundleIDs
        let names = bundleIDs.map { bundleID -> String in
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
               let name = app.localizedName, !name.isEmpty {
                return name
            }
            return bundleID
        }
        return names.sorted { $0.localizedCompare($1) == .orderedAscending }
    }
}

struct DomainRuleEditorState: Identifiable {
    let id = UUID()
    let bundleIdentifier: String
    let appName: String
}

struct HeaderView: View {
    let redactedCount: Int
    let buildID: String
    
    var body: some View {
        HStack {
            Image(systemName: "eye.slash.fill")
                .font(.title2)
                .foregroundColor(.accentColor)
            
            VStack(alignment: .leading, spacing: 2) {
                Text("Screen Redactor Pro")
                    .font(.title2)
                    .fontWeight(.bold)
                Text(buildID)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            HStack(spacing: 15) {
                Label("\(redactedCount)", systemImage: "eye.slash.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Button {
                    NSApp.keyWindow?.miniaturize(nil)
                } label: {
                    Image(systemName: "minus")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Minimize")
                
                Button {
                    NSApp.terminate(nil)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help("Quit")
            }
        }
        .padding()
        .background(Color(NSColor.windowBackgroundColor))
    }
}

struct SidebarView: View {
    @ObservedObject var windowManager: WindowManager
    @Binding var selectedFilter: WindowFilter
    @Binding var previewsEnabled: Bool
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Filters")
                .font(.headline)
                .padding()
            
            List(WindowFilter.allCases) { filter in
                Button {
                    selectedFilter = filter
                } label: {
                    HStack {
                        Text(filter.rawValue)
                        Spacer()
                        if selectedFilter == filter {
                            Image(systemName: "checkmark")
                                .font(.caption)
                                .foregroundColor(.accentColor)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .listStyle(SidebarListStyle())
            
            Divider()
            
            VStack(alignment: .leading, spacing: 10) {
                Text("Quick Actions")
                    .font(.headline)
                    .padding()
                
                Toggle("Show Previews", isOn: $previewsEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .padding(.horizontal)
                
                Button("Redact All") {
                    redactAll()
                }
                .padding(.horizontal)
                
                Button("Clear All") {
                    windowManager.clearAllRedactions()
                }
                .padding(.horizontal)
                
                Spacer()
            }
        }
    }
    
    private func redactAll() {
        for window in windowManager.availableWindows {
            if !window.isRedacted {
                windowManager.toggleRedaction(for: window)
            }
        }
    }
}

struct WindowListView: View {
    @ObservedObject var windowManager: WindowManager
    let windows: [TrackedWindow]
    let hasPermission: Bool
    let previewsEnabled: Bool
    let onEditDomainRule: (TrackedWindow) -> Void

    private var browserEntries: [BrowserGroupEntry] {
        let supported = WindowManager.domainRuleSupportedBundleIDs
            .union(WindowManager.tabListSupportedBundleIDs)
            .union(windowManager.axTabbedBundleIDs)
            .union(windowManager.axTabOptInBundleIDs)
        var grouped: [String: [TrackedWindow]] = [:]
        for window in windows {
            if let bundleID = window.bundleIdentifier,
               supported.contains(bundleID) {
                grouped[bundleID, default: []].append(window)
                continue
            }
            if let mapped = WindowManager.browserBundleID(for: window.ownerName, bundleIdentifier: nil) {
                grouped[mapped, default: []].append(window)
                continue
            }
            if let axBundle = windowManager.axTabSuggestedBundleID(ownerName: window.ownerName, bundleIdentifier: window.bundleIdentifier) {
                grouped[axBundle, default: []].append(window)
            }
        }

        var entries: [BrowserGroupEntry] = []
        for (bundleID, groupedWindows) in grouped {
            guard let sample = groupedWindows.first else { continue }
            let appName = sample.ownerName.isEmpty ? bundleID : sample.ownerName
            entries.append(BrowserGroupEntry(id: bundleID, bundleIdentifier: bundleID, appName: appName, windows: groupedWindows))
        }
        return entries.sorted { $0.appName.localizedCompare($1.appName) == .orderedAscending }
    }

    private var browserWindowIDs: Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        for entry in browserEntries {
            entry.windows.forEach { ids.insert($0.windowID) }
        }
        return ids
    }

    private var nonBrowserTopLevel: [TrackedWindow] {
        windows.filter { $0.parentWindowID == nil && !browserWindowIDs.contains($0.windowID) }
    }
    
    var body: some View {
        VStack(spacing: 0) {
            if !hasPermission {
                VStack(spacing: 20) {
                    Spacer()
                    
                    Image(systemName: "lock.slash")
                        .font(.system(size: 50))
                        .foregroundColor(.secondary)
                    
                    Text("Screen Recording Permission Required")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    
                    Text("Grant permission to list other app windows")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    Spacer()
                }
            } else if windows.isEmpty {
                VStack(spacing: 20) {
                    Spacer()
                    
                    Image(systemName: "window.stack")
                        .font(.system(size: 50))
                        .foregroundColor(.secondary)
                    
                    Text("No Windows Detected")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    
                    Text("Open other applications to see them here")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    Spacer()
                }
            } else {
                List {
                    ForEach(browserEntries) { entry in
                        BrowserAppGroupRow(
                            entry: entry,
                            windowManager: windowManager,
                            previewsEnabled: previewsEnabled,
                            onEditDomainRule: onEditDomainRule
                        )
                    }

                    ForEach(nonBrowserTopLevel) { window in
                        WindowGroupRow(
                            window: window,
                            windowManager: windowManager,
                            previewsEnabled: previewsEnabled,
                            onEditDomainRule: onEditDomainRule
                        )
                    }
                }
                .listStyle(PlainListStyle())
                .transaction { txn in
                    txn.animation = nil
                }
            }
        }
    }
}

struct BrowserGroupEntry: Identifiable {
    let id: String
    let bundleIdentifier: String
    let appName: String
    let windows: [TrackedWindow]
}

struct BrowserAppGroupRow: View {
    let entry: BrowserGroupEntry
    @ObservedObject var windowManager: WindowManager
    let previewsEnabled: Bool
    let onEditDomainRule: (TrackedWindow) -> Void
    @State private var isExpanded: Bool = false
    @State private var newURLRule: String = ""

    var body: some View {
        let tabs = windowManager.tabs(forBundleID: entry.bundleIdentifier)
        let sampleWindow = entry.windows.first!
        let hasTabs = !tabs.isEmpty
        let usesAppleScript = WindowManager.tabListSupportedBundleIDs.contains(entry.bundleIdentifier)
        let automationDenied = usesAppleScript && windowManager.automationDeniedBundleIDs.contains(entry.bundleIdentifier)
        let scriptError = usesAppleScript ? windowManager.appleScriptErrorByBundleID[entry.bundleIdentifier] : nil

        DisclosureGroup(isExpanded: $isExpanded) {
            if hasTabs {
                VStack(spacing: 6) {
                    ForEach(tabs) { tab in
                        BrowserTabRow(
                            tab: tab,
                            isEnabled: windowManager.isTabRuleEnabled(tab: tab)
                        ) {
                            windowManager.toggleTabRule(tab: tab)
                        }
                        .padding(.leading, 22)
                    }
                }
                .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(usesAppleScript ? "No tabs detected (allow Automation if prompted)." : "No tabs detected.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if usesAppleScript {
                        Button("Request Automation") {
                            windowManager.requestAutomationPrompt(bundleIdentifier: entry.bundleIdentifier)
                        }
                        .font(.caption)
                    }
                }
                .padding(.leading, 22)
                .padding(.vertical, 4)
            }

            URLRuleSection(
                bundleIdentifier: entry.bundleIdentifier,
                rules: windowManager.urlRules(for: entry.bundleIdentifier),
                newRule: $newURLRule,
                onAdd: { value in
                    windowManager.addURLRule(bundleIdentifier: entry.bundleIdentifier, urlString: value)
                },
                onRemove: { value in
                    windowManager.removeURLRule(bundleIdentifier: entry.bundleIdentifier, displayURL: value)
                }
            )
            .padding(.leading, 22)
            .padding(.vertical, 4)
        } label: {
            BrowserAppRow(
                bundleIdentifier: entry.bundleIdentifier,
                appName: entry.appName,
                windowCount: entry.windows.count,
                tabCount: tabs.count,
                automationDenied: automationDenied,
                scriptError: scriptError,
                sampleWindow: sampleWindow,
                windowManager: windowManager,
                previewsEnabled: previewsEnabled,
                onEditDomainRule: onEditDomainRule
            )
        }
        .onAppear {
            windowManager.forceRefreshBrowserTabs()
        }
    }
}

struct URLRuleSection: View {
    let bundleIdentifier: String
    let rules: [String]
    @Binding var newRule: String
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Redact URLs")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 6) {
                TextField("https://example.com/path", text: $newRule)
                    .textFieldStyle(.roundedBorder)
                Button("Add") {
                    let trimmed = newRule.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    onAdd(trimmed)
                    newRule = ""
                }
                .disabled(newRule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if rules.isEmpty {
                Text("No URL rules yet.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else {
                ForEach(rules, id: \.self) { rule in
                    HStack(spacing: 8) {
                        Text(rule)
                            .font(.caption2)
                            .lineLimit(1)
                        Spacer()
                        Button("Remove") {
                            onRemove(rule)
                        }
                        .font(.caption2)
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }
}

struct BrowserAppRow: View {
    let bundleIdentifier: String
    let appName: String
    let windowCount: Int
    let tabCount: Int
    let automationDenied: Bool
    let scriptError: Int?
    @ObservedObject var sampleWindow: TrackedWindow
    @ObservedObject var windowManager: WindowManager
    let previewsEnabled: Bool
    let onEditDomainRule: (TrackedWindow) -> Void

    var body: some View {
        HStack(spacing: 12) {
            WindowPreviewView(
                window: sampleWindow,
                windowManager: windowManager,
                previewsEnabled: previewsEnabled
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(appName)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text("\(windowCount) window\(windowCount == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text("Tabs detected: \(tabCount)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                if automationDenied {
                    Text("Automation permission required")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                if let scriptError = scriptError, !automationDenied {
                    Text("Tab query error: \(scriptError)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                if bundleIdentifier == "company.thebrowser.Browser" {
                    let status = windowManager.arcCDPConnected
                    let portText = windowManager.arcCDPPort != nil ? ":\(windowManager.arcCDPPort!)" : ""
                    Text(status ? "Arc CDP: Connected\(portText)" : "Arc CDP: Not connected")
                        .font(.caption2)
                        .foregroundColor(status ? .green : .secondary)
                    if !windowManager.arcCDPDebugLine.isEmpty {
                        Text("Arc CDP debug: \(windowManager.arcCDPDebugLine)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    if !status {
                        Button("Enable Arc CDP") {
                            windowManager.relaunchArcWithCDP()
                        }
                        .font(.caption2)
                        .buttonStyle(.link)
                    }
                }

                if windowManager.isAXTabEligible(bundleID: bundleIdentifier) {
                    Text("Tabs via Accessibility")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            Spacer()

            if WindowManager.domainRuleSupportedBundleIDs.contains(bundleIdentifier) {
                Button("Domain…") {
                    onEditDomainRule(sampleWindow)
                }
                .font(.caption)
                .buttonStyle(.bordered)
            }

            if windowManager.isAXTabEligible(bundleID: bundleIdentifier) {
                Toggle("Tabs", isOn: Binding(
                    get: { windowManager.isAXTabOptIn(bundleID: bundleIdentifier) },
                    set: { enabled in windowManager.setAXTabOptIn(bundleID: bundleIdentifier, enabled: enabled) }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
            }

            Toggle("", isOn: Binding(
                get: { windowManager.bundleManualRedactionOn(bundleIdentifier: bundleIdentifier) },
                set: { _ in windowManager.toggleBundleManualRedaction(bundleIdentifier: bundleIdentifier) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
        .padding(.vertical, 4)
    }
}

struct WindowGroupRow: View {
    @ObservedObject var window: TrackedWindow
    @ObservedObject var windowManager: WindowManager
    let previewsEnabled: Bool
    let onEditDomainRule: (TrackedWindow) -> Void
    @State private var isExpanded: Bool = false

    var body: some View {
        let children = windowManager.availableWindows.filter { $0.parentWindowID == window.windowID }
        let hasChildren = !children.isEmpty

        if hasChildren {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(spacing: 6) {
                    ForEach(children) { child in
                        WindowListRow(
                        window: child,
                        windowManager: windowManager,
                        previewsEnabled: previewsEnabled,
                        onEditDomainRule: onEditDomainRule,
                        showDomainButton: false
                        ) {
                            windowManager.toggleRedaction(for: child)
                        }
                        .padding(.leading, 22)
                    }
                }
                .padding(.vertical, 4)
            } label: {
                WindowListRow(
                    window: window,
                    windowManager: windowManager,
                    previewsEnabled: previewsEnabled,
                    onEditDomainRule: onEditDomainRule,
                    showDomainButton: true
                ) {
                    windowManager.toggleRedaction(for: window)
                }
            }
        } else {
            WindowListRow(
                window: window,
                windowManager: windowManager,
                previewsEnabled: previewsEnabled,
                onEditDomainRule: onEditDomainRule,
                showDomainButton: true
            ) {
                windowManager.toggleRedaction(for: window)
            }
        }
    }
}

struct WindowListRow: View {
    @ObservedObject var window: TrackedWindow
    @ObservedObject var windowManager: WindowManager
    let previewsEnabled: Bool
    let onEditDomainRule: (TrackedWindow) -> Void
    let showDomainButton: Bool
    let onToggle: () -> Void
    
    var body: some View {
        HStack(spacing: 12) {
            // App icon
            WindowPreviewView(
                window: window,
                windowManager: windowManager,
                previewsEnabled: previewsEnabled
            )
            
            // Window info
            VStack(alignment: .leading, spacing: 4) {
                Text(window.title.isEmpty ? "Untitled Window" : window.title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(1)
                
                Text(window.ownerName)
                    .font(.caption)
                    .foregroundColor(.secondary)

                if let bundleID = window.bundleIdentifier,
                   WindowManager.domainRuleSupportedBundleIDs.contains(bundleID),
                   let rule = windowManager.domainRule(for: bundleID) {
                    Text("Domain rule: \(rule)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                if window.childWindowCount > 0 {
                    Text("Grouped: \(window.childWindowCount) subwindow\(window.childWindowCount == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                
                Text("\(Int(window.bounds.width)) × \(Int(window.bounds.height))")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            // Toggle
            VStack(alignment: .trailing, spacing: 6) {
                if showDomainButton,
                   let bundleID = window.bundleIdentifier,
                   WindowManager.domainRuleSupportedBundleIDs.contains(bundleID) {
                    Button("Domain…") {
                        onEditDomainRule(window)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }

                Toggle("", isOn: Binding(
                    get: { window.isRedacted },
                    set: { _ in onToggle() }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(window.isRedacted ? Color.red.opacity(0.1) : Color.clear)
        )
        .onAppear {
            windowManager.requestPreview(for: window, enabled: previewsEnabled)
        }
        .onChange(of: window.bounds) { _ in
            windowManager.requestPreview(for: window, enabled: previewsEnabled)
        }
    }
}

struct BrowserTabRow: View {
    let tab: BrowserTab
    let isEnabled: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            FaviconView(url: tab.url)

            VStack(alignment: .leading, spacing: 4) {
                Text(tab.title.isEmpty ? "Untitled Tab" : tab.title)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(tab.url)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if tab.isActive {
                Text("Active")
                    .font(.caption2)
                    .foregroundColor(.green)
            }

            Toggle("", isOn: Binding(
                get: { isEnabled },
                set: { _ in onToggle() }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
        .padding(.vertical, 2)
    }
}

struct FaviconView: View {
    let url: String
    @ObservedObject private var manager = FaviconManager.shared

    private let size = CGSize(width: 32, height: 24)

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.accentColor.opacity(0.12))

            if let image = manager.image(for: url) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(3)
            } else {
                Image(systemName: "globe")
                    .font(.caption)
                    .foregroundColor(.accentColor)
            }
        }
        .frame(width: size.width, height: size.height)
        .onAppear {
            manager.load(for: url)
        }
        .onChange(of: url) { _ in
            manager.load(for: url)
        }
    }
}

struct StatusBarView: View {
    @ObservedObject var windowManager: WindowManager
    let hasPermission: Bool

    private let buildID: String = {
        let bundle = Bundle.main
        let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "Build \(version) (\(build))"
    }()
    
    var body: some View {
        HStack {
            if hasPermission {
                Text("\(windowManager.availableWindows.count) windows detected")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Text("Screen Recording permission required")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Text("• \(buildID)")
                .font(.caption2)
                .foregroundColor(.secondary)
            
            Spacer()
            
            if windowManager.redactedCount > 0 {
                Text("\(windowManager.redactedCount) redacted")
                    .font(.caption)
                    .foregroundColor(.red)
            }

            if !windowManager.tabRuleDebugLine.isEmpty {
                Text("• \(windowManager.tabRuleDebugLine)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
        .background(Color(NSColor.controlBackgroundColor))
    }
}

struct DomainRuleEditorView: View {
    @ObservedObject var windowManager: WindowManager
    let appName: String
    let bundleIdentifier: String
    @Environment(\.dismiss) private var dismiss
    @State private var domain: String

    init(windowManager: WindowManager, appName: String, bundleIdentifier: String) {
        self.windowManager = windowManager
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        _domain = State(initialValue: windowManager.domainRule(for: bundleIdentifier) ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Domain Rule")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Automatically redact \(appName) when the active tab matches this domain.")
                .font(.subheadline)
                .foregroundColor(.secondary)

            TextField("example.com", text: $domain)
                .textFieldStyle(.roundedBorder)

            HStack {
                Button("Clear") {
                    windowManager.setDomainRule(bundleIdentifier: bundleIdentifier, domain: nil)
                    dismiss()
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    windowManager.setDomainRule(bundleIdentifier: bundleIdentifier, domain: domain)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

struct WindowPreviewView: View {
    @ObservedObject var window: TrackedWindow
    @ObservedObject var windowManager: WindowManager
    let previewsEnabled: Bool
    
    private let size = CGSize(width: 64, height: 44)
    
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.accentColor.opacity(0.15))
            
            if previewsEnabled, let cgImage = windowManager.previewImage(for: window.windowID) {
                Image(nsImage: NSImage(cgImage: cgImage, size: .zero))
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "app.fill")
                    .foregroundColor(.accentColor)
                    .font(.title3)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
        .onAppear {
            windowManager.requestPreview(for: window, enabled: previewsEnabled)
        }
        .onChange(of: window.bounds) { _ in
            windowManager.requestPreview(for: window, enabled: previewsEnabled)
        }
        .onChange(of: window.title) { _ in
            windowManager.requestPreview(for: window, enabled: previewsEnabled)
        }
        .onReceive(windowManager.$browserTabsByBundleID) { _ in
            guard previewsEnabled else { return }
            guard let bundleID = window.bundleIdentifier else { return }
            let isBrowser = WindowManager.domainRuleSupportedBundleIDs.contains(bundleID)
                || WindowManager.tabListSupportedBundleIDs.contains(bundleID)
            guard isBrowser else { return }
            windowManager.requestPreview(for: window, enabled: previewsEnabled)
        }
    }
}

struct PermissionBanner: View {
    let requestAction: () -> Void
    let settingsAction: () -> Void
    let relaunchAction: () -> Void
    
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "shield.lefthalf.filled")
                .foregroundColor(.yellow)
            
            VStack(alignment: .leading, spacing: 2) {
                Text("Permission Needed")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("Allow Screen Recording to list and redact other app windows.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("After enabling, you must relaunch this app.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            
            Spacer()
            
            Button("Request") {
                requestAction()
            }
            .buttonStyle(.borderedProminent)
            
            Button("Open Settings") {
                settingsAction()
            }
            .buttonStyle(.bordered)
            
            Button("Relaunch") {
                relaunchAction()
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor))
    }
}

struct AccessibilityPermissionBanner: View {
    let requestAction: () -> Void
    let settingsAction: () -> Void
    let relaunchAction: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .foregroundColor(.yellow)

            VStack(alignment: .leading, spacing: 2) {
                Text("Accessibility Permission Needed")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("Allow Accessibility to track and align redaction overlays.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("After enabling, you may need to relaunch this app.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button("Request") {
                requestAction()
            }
            .buttonStyle(.borderedProminent)

            Button("Open Settings") {
                settingsAction()
            }
            .buttonStyle(.bordered)

            Button("Relaunch") {
                relaunchAction()
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor))
    }
}

struct AccessibilityStatusRow: View {
    let hasPermission: Bool
    let requestAction: () -> Void
    let settingsAction: () -> Void
    let relaunchAction: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill")
                .foregroundColor(hasPermission ? .green : .yellow)

            VStack(alignment: .leading, spacing: 2) {
                Text("Accessibility")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text(hasPermission ? "Granted" : "Not granted")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if !hasPermission {
                Button("Request") {
                    requestAction()
                }
                .buttonStyle(.borderedProminent)

                Button("Open Settings") {
                    settingsAction()
                }
                .buttonStyle(.bordered)

                Button("Relaunch") {
                    relaunchAction()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(Color(NSColor.controlBackgroundColor))
    }
}

struct AutomationPermissionBanner: View {
    let appNames: [String]
    let settingsAction: () -> Void
    let retryAction: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "bolt.badge.xmark")
                .foregroundColor(.yellow)

            VStack(alignment: .leading, spacing: 2) {
                Text("Automation Permission Needed")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("Allow ScreenRedactorPro to control: \(appNames.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("This is required to list browser tabs.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button("Open Settings") {
                settingsAction()
            }
            .buttonStyle(.bordered)

            Button("Retry") {
                retryAction()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(NSColor.controlBackgroundColor))
    }
}

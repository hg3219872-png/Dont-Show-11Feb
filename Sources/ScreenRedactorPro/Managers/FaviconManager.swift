import AppKit
import Foundation

@MainActor
final class FaviconManager: ObservableObject {
    static let shared = FaviconManager()

    @Published private(set) var images: [String: NSImage] = [:]
    private var inFlight: Set<String> = []
    private var lastAccess: [String: CFAbsoluteTime] = [:]
    private let maxImages: Int = 200

    private init() {}

    func image(for urlString: String) -> NSImage? {
        guard let key = hostKey(from: urlString) else { return nil }
        lastAccess[key] = CFAbsoluteTimeGetCurrent()
        return images[key]
    }

    func load(for urlString: String) {
        guard let key = hostKey(from: urlString) else { return }
        if images[key] != nil { return }
        if inFlight.contains(key) { return }

        inFlight.insert(key)
        let candidates = faviconCandidates(forHost: key)

        Task.detached { [weak self] in
            guard let self = self else { return }
            for url in candidates {
                if let image = await Self.fetchImage(url: url) {
                    await MainActor.run {
                        self.images[key] = image
                        self.lastAccess[key] = CFAbsoluteTimeGetCurrent()
                        self.inFlight.remove(key)
                        self.trimCacheIfNeeded()
                    }
                    return
                }
            }
            await MainActor.run {
                self.inFlight.remove(key)
            }
        }
    }

    private func trimCacheIfNeeded() {
        let count = images.count
        guard count > maxImages else { return }
        let excess = count - maxImages
        let sorted = lastAccess.sorted { $0.value < $1.value }
        for (key, _) in sorted.prefix(excess) {
            images.removeValue(forKey: key)
            lastAccess.removeValue(forKey: key)
        }
    }

    private nonisolated static func fetchImage(url: URL) async -> NSImage? {
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                return nil
            }
            guard let image = NSImage(data: data) else { return nil }
            return image
        } catch {
            return nil
        }
    }

    private func hostKey(from urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        guard var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") {
            host.removeFirst(4)
        }
        return host
    }

    private func faviconCandidates(forHost host: String) -> [URL] {
        var urls: [URL] = []
        if let direct = URL(string: "https://\(host)/favicon.ico") {
            urls.append(direct)
        }
        if let google = URL(string: "https://www.google.com/s2/favicons?domain=\(host)&sz=64") {
            urls.append(google)
        }
        return urls
    }
}

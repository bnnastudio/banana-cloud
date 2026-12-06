import Foundation
import CryptoKit

struct LibrarySnapshot: Codable {
    let media: [Media]
    let albums: [Album]
    let stats: LibraryStats?
    let sharedAlbums: Bool
    let files: Bool
    let familyAdmin: Bool
    let fileColors: Bool
    let mediaTrash: Bool?
    let familyLibrary: Bool?
    let familyStorage: FamilyLibraryStorage?
}

actor RecentMediaDiskStore {
    static let shared = RecentMediaDiskStore()
    private struct Video: Codable {
        let id: String
        let version: String
        let filename: String
        let bytes: Int64
        let capturedAt: Date
    }
    private var revoked = Set<UUID>()
    private var policies: [String: [String: String]] = [:]
    private var manifests: [String: [Video]] = [:]
    static let videoBudget: Int64 = 960 * 1024 * 1024
    static let fileLimit: Int64 = 256 * 1024 * 1024
    private var root: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("RecentMedia", isDirectory: true) }
    private func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func directory(_ account: String) -> URL { root.appendingPathComponent(digest(account), isDirectory: true) }
    private func prepare(_ account: String) throws {
        let url = directory(account)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var writable = url; try writable.setResourceValues(values)
    }
    private func videos(_ account: String) -> [Video] {
        if let values = manifests[account] { return values }
        let url = directory(account).appendingPathComponent("videos.json")
        let values = ((try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([Video].self, from: $0) } ?? []).filter {
            $0.filename.count == 68 && [".mp4", ".mov", ".m4v"].contains(where: $0.filename.hasSuffix) && $0.filename.prefix(64).allSatisfy(\.isHexDigit)
        }
        manifests[account] = values
        return values
    }
    private func save(_ values: [Video], account: String) throws {
        try prepare(account)
        try JSONEncoder().encode(values).write(to: directory(account).appendingPathComponent("videos.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        manifests[account] = values
    }
    func snapshot(account: String, lease: UUID, scope: LibraryScope = .personal) -> LibrarySnapshot? {
        guard !revoked.contains(lease) else { return nil }
        let url = directory(account).appendingPathComponent(scope == .family ? "family-library.json" : "library.json")
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024 * 1024,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LibrarySnapshot.self, from: data)
    }
    func store(_ snapshot: LibrarySnapshot, account: String, lease: UUID, scope: LibraryScope = .personal) {
        guard !revoked.contains(lease) else { return }
        do {
            try prepare(account)
            let data = try JSONEncoder().encode(snapshot)
            guard data.count <= 16 * 1024 * 1024 else { return }
            try data.write(to: directory(account).appendingPathComponent(scope == .family ? "family-library.json" : "library.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { }
    }
    func reconcile(_ items: [Media], account: String, lease: UUID) {
        guard !revoked.contains(lease) else { return }
        let allowed = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.sha256 + "|original-v2") })
        policies[account] = allowed
        var values = videos(account)
        let removed = values.filter { allowed[$0.id] != $0.version }
        for entry in removed { try? FileManager.default.removeItem(at: directory(account).appendingPathComponent(entry.filename)) }
        values.removeAll { allowed[$0.id] != $0.version }
        try? save(values, account: account)
    }
    func video(_ item: Media, account: String, lease: UUID) -> (URL, Int64)? {
        guard !revoked.contains(lease), let entry = videos(account).first(where: { $0.id == item.id && $0.version == item.sha256 + "|original-v2" }) else { return nil }
        let url = directory(account).appendingPathComponent(entry.filename)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == entry.bytes else { return nil }
        return (url, entry.bytes)
    }
    func commit(_ temporary: URL, item: Media, account: String, lease: UUID) {
        guard !revoked.contains(lease), policies[account]?[item.id] == item.sha256 + "|original-v2",
              let size = try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, Int64(size) <= Self.fileLimit else { return }
        do {
            try prepare(account)
            var values = videos(account)
            let suffix = item.mediaType == "video/quicktime" ? ".mov" : item.mediaType == "video/x-m4v" ? ".m4v" : ".mp4"
            let filename = digest(item.id + "|" + item.sha256 + "|original-v2") + suffix
            let destination = directory(account).appendingPathComponent(filename)
            let existingSize = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
            if existingSize != size {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            values.removeAll { $0.id == item.id }
            values.append(Video(id: item.id, version: item.sha256 + "|original-v2", filename: filename, bytes: Int64(size), capturedAt: item.capturedAt))
            values.sort { $0.capturedAt > $1.capturedAt }
            while values.count > 20 || values.reduce(Int64(0), { $0 + $1.bytes }) > Self.videoBudget {
                let removed = values.removeLast()
                try? FileManager.default.removeItem(at: directory(account).appendingPathComponent(removed.filename))
            }
            try save(values, account: account)
        } catch { }
    }
    func invalidate(_ lease: UUID, erase: Bool) {
        revoked.insert(lease)
        if erase {
            manifests = [:]; policies = [:]
            try? FileManager.default.removeItem(at: root)
        }
    }
}

@MainActor
final class RecentMediaCache {
    static let shared = RecentMediaCache()
    private var api: APIClient?
    private var context: String?
    private var lease = UUID()
    private var recent: [Media] = []
    private var recentByScope: [LibraryScope: [Media]] = [:]
    private var signature = ""
    private var warmer: Task<Void, Never>?
    private var foreground = true
    private var viewerOpen = false
    private let network: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 600
        configuration.networkServiceType = .background
        return URLSession(configuration: configuration)
    }()
    private func key(_ api: APIClient) -> String { "\(api.userID ?? "")|\(api.server)|\(api.token ?? "")" }
    func activate(_ api: APIClient) {
        guard context != key(api) else { return }
        warmer?.cancel(); warmer = nil
        let old = lease; lease = UUID()
        Task { await RecentMediaDiskStore.shared.invalidate(old, erase: false) }
        self.api = api; context = key(api); recent = []; recentByScope = [:]; signature = ""
    }
    func restore(api: APIClient, scope: LibraryScope = .personal) async -> LibrarySnapshot? {
        guard context == key(api), let account = api.userID else { return nil }
        let current = lease
        let result = await RecentMediaDiskStore.shared.snapshot(account: account, lease: current, scope: scope)
        return current == lease ? result : nil
    }
    func update(_ snapshot: LibrarySnapshot, api: APIClient, scope: LibraryScope = .personal) {
        guard context == key(api), let account = api.userID else { return }
        let current = lease
        Task { await RecentMediaDiskStore.shared.store(snapshot, account: account, lease: current, scope: scope) }
        recentByScope[scope] = snapshot.media.filter { $0.status == "ready" && $0.canFavorite }
        let combined = Dictionary(recentByScope.values.flatMap { $0 }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let next = Array(combined.values.sorted {
            $0.capturedAt == $1.capturedAt ? $0.id > $1.id : $0.capturedAt > $1.capturedAt
        }.prefix(20))
        let nextSignature = next.map { $0.id + $0.sha256 }.joined(separator: "|")
        guard signature != nextSignature || warmer == nil else { return }
        signature = nextSignature; recent = next
        warmer?.cancel(); warmer = nil
        resume()
    }
    func setForeground(_ value: Bool) { foreground = value; reschedule() }
    func setViewerOpen(_ value: Bool) { viewerOpen = value; reschedule() }
    private func reschedule() {
        if !foreground || viewerOpen { warmer?.cancel(); warmer = nil }
        else { resume() }
    }
    private func resume() {
        guard foreground, !viewerOpen, warmer == nil, !recent.isEmpty, let api, let account = api.userID else { return }
        let items = recent, current = lease
        warmer = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled, self?.lease == current else { return }
            await PreviewDiskCache.shared.pin(Set(items.map(\.id)), account: account)
            await RecentMediaDiskStore.shared.reconcile(items, account: account, lease: current)
            for item in items {
                guard !Task.isCancelled, self?.lease == current else { return }
                _ = try? await ImagePipeline.shared.load(id: item.id, kind: "thumb", version: item.status, api: api)
            }
            for item in items where !item.isVideo {
                guard !Task.isCancelled, self?.lease == current else { return }
                _ = try? await ImagePipeline.shared.load(id: item.id, kind: "display", version: item.status, api: api)
            }
            // Retry copies still being prepared on the Pi, without blocking UI.
            while !Task.isCancelled, self?.lease == current {
                var pending = false
                var remaining = RecentMediaDiskStore.videoBudget
                for item in items where item.isVideo {
                    guard !Task.isCancelled, self?.lease == current else { return }
                    if let saved = await RecentMediaDiskStore.shared.video(item, account: account, lease: current) { remaining -= saved.1; continue }
                    guard let self else { return }
                    do {
                        let (data, response) = try await network.data(for: api.request("/api/media/\(item.id)/playback", method: "POST"))
                        try APIClient.check(response, data: data)
                        let ticket = try APIClient.decoder().decode(PlaybackResponse.self, from: data)
                        let (_, head) = try await network.data(for: api.request(ticket.originalPath, method: "HEAD"))
                        try APIClient.check(head)
                        let count = head.expectedContentLength
                        guard count > 0, count <= min(RecentMediaDiskStore.fileLimit, remaining) else { continue }
                        let (file, download) = try await network.download(for: api.request(ticket.originalPath))
                        defer { try? FileManager.default.removeItem(at: file) }
                        try APIClient.check(download)
                        try Task.checkCancellation()
                        guard self.lease == current,
                              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                              Int64(size) == count else { continue }
                        await RecentMediaDiskStore.shared.commit(file, item: item, account: account, lease: current)
                        remaining -= count
                    } catch is CancellationError { return }
                    catch { if Task.isCancelled { return }; pending = true }
                }
                guard pending else { return }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }
    func videoURL(_ item: Media, api: APIClient) async -> URL? {
        guard context == key(api), let account = api.userID else { return nil }
        let current = lease
        let saved = await RecentMediaDiskStore.shared.video(item, account: account, lease: current)
        return current == lease ? saved?.0 : nil
    }
    func endSession() async {
        warmer?.cancel(); warmer = nil
        let old = lease; lease = UUID(); context = nil; api = nil; recent = []; recentByScope = [:]; signature = ""
        await RecentMediaDiskStore.shared.invalidate(old, erase: true)
    }
}

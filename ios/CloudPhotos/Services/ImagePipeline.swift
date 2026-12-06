import SwiftUI
import ImageIO

@MainActor
final class ImagePipeline {
    static let shared = ImagePipeline()
    private let cache = NSCache<NSString, UIImage>()
    private var epoch = 0
    private var activeSession: String?
    private var requests: [String: (epoch: Int, task: Task<UIImage, Error>, waiters: Set<UUID>)] = [:]
    private let thumbnails = ImagePipeline.networkSession(connections: 4)
    private let viewer = ImagePipeline.networkSession(connections: 2)
    private static func networkSession(connections: Int) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = connections
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 120
        return URLSession(configuration: configuration)
    }
    init() { cache.totalCostLimit = 96 * 1024 * 1024 }
    private func sessionKey(_ api: APIClient) -> String { "\(api.userID ?? "")|\(api.server)|\(api.token ?? "")" }
    func activate(_ api: APIClient) {
        guard activeSession != sessionKey(api) else { return }
        activeSession = sessionKey(api)
        epoch += 1
        requests.values.forEach { $0.task.cancel() }
        requests = [:]
        cache.removeAllObjects()
        FilePreviewPipeline.shared.clear()
        RecentMediaCache.shared.activate(api)
    }
    func clear(endSession: Bool = false) async {
        if endSession { activeSession = nil }
        epoch += 1
        requests.values.forEach { $0.task.cancel() }
        requests = [:]
        cache.removeAllObjects()
        FilePreviewPipeline.shared.clear()
        await PreviewDiskCache.shared.clear(epoch: epoch)
        if endSession { await RecentMediaCache.shared.endSession() }
    }

    func cached(id: String, kind: String = "thumb", version: String, api: APIClient) -> UIImage? {
        guard activeSession == sessionKey(api) else { return nil }
        return cache.object(forKey: "\(api.server)|\(api.token ?? "")|\(id)|\(kind)|\(version)" as NSString)
    }
    func invalidate(_ ids: Set<String>, api: APIClient) async {
        guard activeSession == sessionKey(api), let account = api.userID else { return }
        epoch += 1
        requests.values.forEach { $0.task.cancel() }; requests = [:]
        cache.removeAllObjects()
        await PreviewDiskCache.shared.remove(ids, account: account, epoch: epoch)
    }

    private func release(_ waiter: UUID, key: String, generation: Int) {
        guard var request = requests[key], request.epoch == generation,
              request.waiters.remove(waiter) != nil else { return }
        if request.waiters.isEmpty {
            request.task.cancel()
            requests.removeValue(forKey: key)
        } else { requests[key] = request }
    }

    func load(id: String, kind: String, version: String, api: APIClient) async throws -> UIImage {
        try Task.checkCancellation()
        guard activeSession == sessionKey(api) else { throw CancellationError() }
        let key = "\(api.server)|\(api.token ?? "")|\(id)|\(kind)|\(version)"
        if let image = cache.object(forKey: key as NSString) { return image }
        let generation = epoch
        let waiter = UUID()
        let task: Task<UIImage, Error>
        if var existing = requests[key] {
            existing.waiters.insert(waiter)
            requests[key] = existing
            task = existing.task
        } else {
            task = Task { @MainActor in
                let data: Data
                if let account = api.userID, let saved = await PreviewDiskCache.shared.read(account: account, id: id, kind: kind, version: version, epoch: generation) {
                    data = saved
                } else {
                    let request = try api.request("/api/media/\(id)/thumbnail", query: [URLQueryItem(name: "kind", value: kind)])
                    let session = kind == "thumb" ? self.thumbnails : self.viewer
                    let (received, response) = try await session.data(for: request)
                    try APIClient.check(response, data: received)
                    data = received
                }
                try Task.checkCancellation()
                guard generation == self.epoch else { throw CancellationError() }
                let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let bitmap = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
                    return UIImage(cgImage: bitmap)
                }.value
                try Task.checkCancellation()
                guard generation == self.epoch else { throw CancellationError() }
                guard let image = decoded else { throw CloudError.message("Image could not be decoded.") }
                if let account = api.userID { await PreviewDiskCache.shared.store(data, account: account, id: id, kind: kind, version: version, epoch: generation) }
                guard generation == self.epoch else { throw CancellationError() }
                self.cache.setObject(image, forKey: key as NSString, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
                return image
            }
            requests[key] = (generation, task, [waiter])
        }
        do {
            let image = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { @MainActor in self.release(waiter, key: key, generation: generation) }
            }
            release(waiter, key: key, generation: generation)
            try Task.checkCancellation()
            return image
        } catch {
            release(waiter, key: key, generation: generation)
            throw error
        }
    }

    func prefetch(_ items: [Media], api: APIClient) async {
        for item in items where !item.isVideo && item.status == "ready" {
            guard !Task.isCancelled, activeSession == sessionKey(api) else { return }
            _ = try? await load(id: item.id, kind: "display", version: item.status, api: api)
        }
    }

    func localDisplay(_ item: Media, api: APIClient) async -> UIImage? {
        if let image = cached(id: item.id, kind: "display", version: item.status, api: api) { return image }
        guard activeSession == sessionKey(api), let account = api.userID,
              await PreviewDiskCache.shared.read(account: account, id: item.id, kind: "display", version: item.status, epoch: epoch) != nil else { return nil }
        return try? await load(id: item.id, kind: "display", version: item.status, api: api)
    }

    func warmRecent(_ items: [Media], api: APIClient) async {
        let generation = epoch
        for item in items.sorted(by: { $0.capturedAt > $1.capturedAt }).prefix(20) where item.status == "ready" {
            guard !Task.isCancelled, epoch == generation, activeSession == sessionKey(api) else { return }
            _ = try? await load(id: item.id, kind: "thumb", version: item.status, api: api)
        }
    }
}

struct CloudImage: View {
    let id: String
    let api: APIClient
    var kind = "thumb"
    var version = "ready"
    var fit = false
    var fallbackURL: URL? = nil
    var onPreview: ((UIImage?) -> Void)? = nil
    @State private var image: UIImage?
    @State private var loadedKey: String?
    @State private var failed = false
    private var imageKey: String { "\(api.server)|\(id)|\(kind)" }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color(uiColor: .tertiarySystemFill)
                if let image, loadedKey == imageKey {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: fit ? .fit : .fill)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                } else if failed {
                    Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .clipped()
            .contentShape(.interaction, Rectangle())
        }
        .contentShape(.interaction, Rectangle())
        .task(id: "\(imageKey)|\(version)") {
            let key = imageKey
            if loadedKey != key { image = nil; loadedKey = nil }
            onPreview?(image)
            failed = false
            if image == nil, let fallbackURL {
                let preview = await Task.detached(priority: .utility) { UIImage(contentsOfFile: fallbackURL.path) }.value
                guard !Task.isCancelled else { return }
                image = preview
                loadedKey = key
                onPreview?(image)
            }
            do {
                let preview = try await ImagePipeline.shared.load(id: id, kind: kind, version: version, api: api)
                try Task.checkCancellation()
                image = preview
                loadedKey = key
                onPreview?(image)
            }
            catch is CancellationError { }
            catch { if !Task.isCancelled { failed = image == nil } }
        }
        .accessibilityLabel("Photo preview")
        .onDisappear { onPreview?(nil) }
    }
}

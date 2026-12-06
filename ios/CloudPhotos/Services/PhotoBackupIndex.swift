import Foundation
import CryptoKit
import Observation
import Photos

struct PhotoImportSource: Codable, Equatable {
    let assetIdentifier: String
    let revision: String
    let resourceKey: String
    let capturedAt: Date?
    let automatic: Bool
}

struct PhotoResourceReceipt: Codable, Equatable {
    let source: PhotoImportSource
    let sha256: String
    let cloudID: String
    let isFile: Bool
    var cloudDeleted: Bool? = nil
}
private struct PhotoAssetReceipt: Codable {
    let assetIdentifier: String
    var resources: [String: PhotoResourceReceipt] = [:]
}

@MainActor @Observable
final class PhotoBackupIndex {
    let directory: URL
    private(set) var receipts: [String: [String: PhotoResourceReceipt]] = [:]
    private(set) var loaded = false
    var error: String?
    init(directory: URL) { self.directory = directory }
    private func url(_ id: String) -> URL {
        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".json")
    }
    private func read(_ id: String) throws -> [String: PhotoResourceReceipt] {
        let path = url(id)
        guard FileManager.default.fileExists(atPath: path.path) else { return [:] }
        return try JSONDecoder().decode(PhotoAssetReceipt.self, from: Data(contentsOf: path)).resources
    }
    func load() async {
        guard !loaded else { return }
        let directory = directory
        let result = await Task.detached(priority: .utility) { () -> ([String: [String: PhotoResourceReceipt]], Int) in
            let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            var records: [String: [String: PhotoResourceReceipt]] = [:]
            var failures = 0
            for file in files where file.pathExtension == "json" {
                do {
                    let record = try JSONDecoder().decode(PhotoAssetReceipt.self, from: Data(contentsOf: file))
                    records[record.assetIdentifier] = record.resources
                } catch { failures += 1 }
            }
            return (records, failures)
        }.value
        receipts = result.0.merging(receipts) { _, recent in recent }
        loaded = true
        if result.1 > 0 { error = "Some saved backup marks could not be read. Checking existing backups can rebuild them." }
    }
    func record(_ source: PhotoImportSource, hash: String, cloudID: String, isFile: Bool = false) throws {
        let receipt = PhotoResourceReceipt(source: source, sha256: hash, cloudID: cloudID, isFile: isFile)
        var entries = receipts[source.assetIdentifier] ?? ((try? read(source.assetIdentifier)) ?? [:])
        if entries[source.resourceKey] == receipt { return }
        entries[source.resourceKey] = receipt
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Per-asset records bound write amplification for large libraries.
        try JSONEncoder().encode(PhotoAssetReceipt(assetIdentifier: source.assetIdentifier, resources: entries))
            .write(to: url(source.assetIdentifier), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        receipts[source.assetIdentifier] = entries
    }
    func contains(_ source: PhotoImportSource) -> Bool {
        guard let receipt = receipts[source.assetIdentifier]?[source.resourceKey] else { return false }
        return receipt.source.revision == source.revision && receipt.cloudDeleted != true
    }
    func isSuppressed(_ source: PhotoImportSource) -> Bool {
        guard let receipt = receipts[source.assetIdentifier]?[source.resourceKey] else { return false }
        return receipt.source.revision == source.revision && receipt.cloudDeleted == true
    }
    func markCloudItems(_ ids: Set<String>, deleted: Bool) async throws {
        await load()
        for (asset, resources) in receipts {
            var updated = resources
            for (key, receipt) in resources where !receipt.isFile && ids.contains(receipt.cloudID) {
                var value = receipt; value.cloudDeleted = deleted ? true : nil; updated[key] = value
            }
            guard updated != resources else { continue }
            try JSONEncoder().encode(PhotoAssetReceipt(assetIdentifier: asset, resources: updated))
                .write(to: url(asset), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            receipts[asset] = updated
        }
    }
}

struct PhotoBackupPreferences: Codable {
    var enabled = false
    var wifiOnly = true
    var backgroundWhileCharging = true
    var includeVideos = true
    var includeHidden = true
    var manualAssets: [String] = []
    static func url(userID: String) -> URL {
        BackgroundUploads.root.appendingPathComponent(userID).appendingPathComponent("photo-backup.json")
    }
    static func read(userID: String) -> Self {
        guard let data = try? Data(contentsOf: url(userID: userID)), let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }
    func save(userID: String) throws {
        let file = Self.url(userID: userID)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

struct PhotoLibraryItem: Identifiable {
    let asset: PHAsset
    let resources: [PHAssetResource]
    let revision: String
    private let resourceKeys: [String]
    var id: String { asset.localIdentifier }
    var date: Date { asset.creationDate ?? Date.distantPast }
    var isVideo: Bool { asset.mediaType == .video }
    init(_ asset: PHAsset) {
        self.asset = asset
        let all = PHAssetResource.assetResources(for: asset)
        let originals = all.filter { [.photo, .video, .alternatePhoto, .pairedVideo, .audio].contains($0.type) }
        resources = originals.isEmpty ? all.filter { [.fullSizePhoto, .fullSizeVideo].contains($0.type) } : originals
        revision = Self.revision(asset)
        resourceKeys = resources.enumerated().map { "\($0.element.type.rawValue)|\($0.element.originalFilename)|\($0.element.uniformTypeIdentifier)|\($0.offset)" }
    }
    static func revision(_ asset: PHAsset) -> String {
        "\(asset.modificationDate?.timeIntervalSince1970 ?? asset.creationDate?.timeIntervalSince1970 ?? 0)|\(asset.pixelWidth)x\(asset.pixelHeight)|\(asset.duration)"
    }
    func source(for index: Int, automatic: Bool) -> PhotoImportSource {
        return PhotoImportSource(assetIdentifier: id, revision: revision,
                                 resourceKey: resourceKeys[index],
                                 capturedAt: asset.creationDate, automatic: automatic)
    }
}

/// Stream PhotoKit resources to disk without loading a video into memory.
/// The cancellation handler ends iCloud requests when iOS expires a background task.
private final class PhotoResourceWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    private var request: PHAssetResourceDataRequestID?
    private var completion: CheckedContinuation<String, Error>?
    private var hasher = SHA256()
    private var finished = false
    private var cancelled = false
    init(url: URL?) throws {
        guard let url else { return }
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
            throw CloudError.message("Could not prepare this photo. Free up space on your iPhone.")
        }
        handle = try FileHandle(forWritingTo: url)
    }
    func start(resource: PHAssetResource, continuation: CheckedContinuation<String, Error>) {
        lock.lock()
        if cancelled { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
        completion = continuation
        lock.unlock()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let id = PHAssetResourceManager.default().requestData(for: resource, options: options) { [self] data in
            lock.lock()
            guard !finished else { lock.unlock(); return }
            do { hasher.update(data: data); try handle?.write(contentsOf: data); lock.unlock() }
            catch { lock.unlock(); finish(error); cancelRequest() }
        } completionHandler: { [self] error in finish(error) }
        lock.lock(); request = id; let shouldCancel = cancelled || finished; lock.unlock()
        if shouldCancel { PHAssetResourceManager.default().cancelDataRequest(id) }
    }
    private func cancelRequest() {
        lock.lock(); let id = request; lock.unlock()
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }
    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        finish(CancellationError())
        cancelRequest()
    }
    private func finish(_ failure: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        var result = failure
        if result == nil { do { try handle?.synchronize() } catch { result = error } }
        try? handle?.close(); handle = nil
        let callback = completion; completion = nil
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        lock.unlock()
        if let result { callback?.resume(throwing: result) } else { callback?.resume(returning: hash) }
    }
    static func export(_ resource: PHAssetResource, to url: URL?) async throws -> String {
        let writer = try PhotoResourceWriter(url: url)
        let hash = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                writer.start(resource: resource, continuation: continuation)
            }
        } onCancel: { writer.cancel() }
        try Task.checkCancellation()
        return hash
    }
}

func exportPhotoResource(_ resource: PHAssetResource, to url: URL?) async throws -> String {
    try await PhotoResourceWriter.export(resource, to: url)
}

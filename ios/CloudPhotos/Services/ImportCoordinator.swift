import Foundation
import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import CryptoKit
import Observation
import ImageIO
import AVFoundation

struct ImportedFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            try await Task.detached(priority: .userInitiated) { try copy(received.file) }.value
        }
        FileRepresentation(importedContentType: .movie) { received in
            try await Task.detached(priority: .userInitiated) { try copy(received.file) }.value
        }
    }
    nonisolated static func copy(_ source: URL) throws -> ImportedFile {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: destination)
        return ImportedFile(url: destination)
    }
}

enum ImportPhase: String, Codable {
    case preparing, queued, checking, uploading, uploaded, failed, paused
    var label: String {
        switch self {
        case .preparing: return "Preparing"
        case .queued: return "Waiting to upload"
        case .checking: return "Checking for duplicates"
        case .uploading: return "Uploading"
        case .uploaded: return "Uploaded"
        case .failed: return "Needs attention"
        case .paused: return "Paused"
        }
    }
}

enum UploadOperation: String, Codable { case check, upload, lookup, copyFamily }

struct PendingImport: Codable, Identifiable {
    let id: String
    var filename: String
    var createdAt: Date
    var phase: ImportPhase
    var error: String?
    var hash: String?
    var taskIdentifier: Int?
    var attempts: Int
    var progress: Double
    var uploadedMedia: Media?
    var lastHTTPStatus: Int?
    var operation: UploadOperation = .check
    var isDocument = false
    var folderID: String?
    var uploadedFile: CloudFile?
    var completedAt: Date?
    var photoSource: PhotoImportSource?
    var pausedByPhotoBackup = false
    var shareWithFamily = false
    var sourceMediaID: String?
    var isComplete: Bool { uploadedMedia != nil || uploadedFile != nil }

    init(filename: String, isDocument: Bool = false, folderID: String? = nil, shareWithFamily: Bool = false) {
        id = UUID().uuidString
        self.filename = filename
        self.isDocument = isDocument
        self.folderID = folderID
        self.shareWithFamily = shareWithFamily
        createdAt = Date()
        phase = .preparing
        attempts = 0
        progress = 0
    }
    private enum CodingKeys: String, CodingKey {
        case id, filename, createdAt, phase, error, hash, taskIdentifier, attempts, progress, uploadedMedia, lastHTTPStatus, operation, isDocument, folderID, uploadedFile, completedAt, photoSource, pausedByPhotoBackup, shareWithFamily, sourceMediaID
    }
    init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(String.self, forKey: .id)
        filename = try value.decode(String.self, forKey: .filename)
        createdAt = try value.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        phase = try value.decodeIfPresent(ImportPhase.self, forKey: .phase) ?? .queued
        error = try value.decodeIfPresent(String.self, forKey: .error)
        hash = try value.decodeIfPresent(String.self, forKey: .hash)
        taskIdentifier = try value.decodeIfPresent(Int.self, forKey: .taskIdentifier)
        attempts = try value.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        progress = try value.decodeIfPresent(Double.self, forKey: .progress) ?? 0
        uploadedMedia = try value.decodeIfPresent(Media.self, forKey: .uploadedMedia)
        lastHTTPStatus = try value.decodeIfPresent(Int.self, forKey: .lastHTTPStatus)
        operation = try value.decodeIfPresent(UploadOperation.self, forKey: .operation) ?? .check
        isDocument = try value.decodeIfPresent(Bool.self, forKey: .isDocument) ?? false
        folderID = try value.decodeIfPresent(String.self, forKey: .folderID)
        uploadedFile = try value.decodeIfPresent(CloudFile.self, forKey: .uploadedFile)
        completedAt = try value.decodeIfPresent(Date.self, forKey: .completedAt)
        photoSource = try value.decodeIfPresent(PhotoImportSource.self, forKey: .photoSource)
        pausedByPhotoBackup = try value.decodeIfPresent(Bool.self, forKey: .pausedByPhotoBackup) ?? false
        shareWithFamily = try value.decodeIfPresent(Bool.self, forKey: .shareWithFamily) ?? false
        sourceMediaID = try value.decodeIfPresent(String.self, forKey: .sourceMediaID)
    }
}

fileprivate struct UploadAccount: Codable {
    var server: URL
    let userID: String
    let identifier: String
    var paused: Bool
}

/// One retained coordinator per account keeps the OS background session alive across view changes.
@MainActor
final class BackgroundUploads {
    static let shared = BackgroundUploads()
    private var coordinators: [String: ImportCoordinator] = [:]
    private var completions: [String: () -> Void] = [:]
    nonisolated static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Imports", isDirectory: true)
    }

    func coordinator(api: APIClient, userID: String) -> ImportCoordinator {
        if let existing = coordinators.values.first(where: { $0.userID == userID }) {
            existing.configure(api: api)
            return existing
        }
        let result = ImportCoordinator(api: api, userID: userID)
        coordinators[result.identifier] = result
        result.connect()
        return result
    }

    func restoreAll() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        let credentials = SessionKeychain.read()
        for folder in folders {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("account.json")),
                  let account = try? JSONDecoder().decode(UploadAccount.self, from: data),
                  coordinators[account.identifier] == nil else { continue }
            let api = credentials.flatMap { $0.user.id == account.userID ? APIClient(server: $0.server, token: $0.token) : nil }
            let coordinator = ImportCoordinator(api: api, userID: account.userID, account: account)
            coordinators[account.identifier] = coordinator
            coordinator.connect()
        }
    }

    func handleEvents(identifier: String, completion: @escaping () -> Void) {
        completions[identifier] = completion
        restoreAll()
        if coordinators[identifier] == nil { finishEvents(identifier: identifier) }
    }

    func finishEvents(identifier: String) {
        // Delegate writes are synchronous on the main queue, before this callback is delivered.
        guard let completion = completions.removeValue(forKey: identifier) else { return }
        completion()
    }

    func pause(userID: String) async {
        for coordinator in coordinators.values where coordinator.userID == userID { await coordinator.pause() }
    }
}

@MainActor @Observable
final class ImportCoordinator: NSObject {
    let userID: String
    let directory: URL
    let photoIndex: PhotoBackupIndex
    var pending: [PendingImport] = []
    var isPreparing = false
    var revision = 0
    var batchID = UUID()
    var storageError: String?
    @ObservationIgnored private var account: UploadAccount
    @ObservationIgnored private var api: APIClient?
    @ObservationIgnored private var preparingIDs = Set<String>()
    @ObservationIgnored private var responses: [Int: Data] = [:]
    @ObservationIgnored private var knownMedia: [String: Media] = [:]
    @ObservationIgnored private var preparationTime: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var manifestReadable = true
    @ObservationIgnored private lazy var backgroundSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: account.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.waitsForConnectivity = true
        config.allowsCellularAccess = true
        config.httpMaximumConnectionsPerHost = 2
        config.timeoutIntervalForResource = 7 * 24 * 3600
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    var identifier: String { account.identifier }
    var placeholders: [PendingImport] { pending.filter { !$0.isDocument && !$0.isComplete } }
    var activeCount: Int { pending.filter { !$0.isComplete && $0.phase != .failed && $0.phase != .paused }.count }
    var failureCount: Int { pending.filter { !$0.isComplete && $0.phase == .failed }.count }
    var completedMedia: [Media] { pending.compactMap(\.uploadedMedia) }
    var preparedPhotoBytes: Int64 {
        pending.filter { $0.photoSource != nil && !$0.isComplete && $0.phase != .failed && $0.phase != .paused }.reduce(0) {
            $0 + Int64((try? fileURL($1).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }
    var isBusy: Bool { isPreparing || activeCount > 0 }
    var allowsCellular: Bool {
        get { UserDefaults.standard.object(forKey: "uploadsUseCellular") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "uploadsUseCellular") }
    }

    fileprivate init(api: APIClient?, userID: String, account restored: UploadAccount? = nil) {
        self.api = api
        self.userID = userID
        directory = BackgroundUploads.root.appendingPathComponent(userID, isDirectory: true)
        photoIndex = PhotoBackupIndex(directory: directory.appendingPathComponent("photo-index", isDirectory: true))
        let suffix = SHA256.hash(data: Data(userID.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let prefix = Bundle.main.bundleIdentifier ?? "com.cloudphotos"
        account = restored ?? UploadAccount(server: api!.server, userID: userID, identifier: prefix + ".uploads." + suffix, paused: false)
        super.init()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var folder = directory
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try folder.setResourceValues(attributes)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: folder.path)
            if let data = try? Data(contentsOf: directory.appendingPathComponent("queue.json")) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                pending = try decoder.decode([PendingImport].self, from: data)
            }
            try persist()
        } catch { manifestReadable = false; storageError = error.localizedDescription }
    }

    func configure(api: APIClient) {
        let changedEndpoint = account.server != api.server
        let wasPaused = account.paused
        self.api = api
        if changedEndpoint || wasPaused {
            account.server = api.server
            account.paused = false
            for index in pending.indices where !pending[index].isComplete && !pending[index].pausedByPhotoBackup {
                if pending[index].phase != .failed || pending[index].lastHTTPStatus == 401 {
                    pending[index].phase = .queued
                    pending[index].taskIdentifier = nil
                    pending[index].error = nil
                }
            }
            saveChanges()
            Task {
                if changedEndpoint { for task in await backgroundSession.allTasks { task.cancel() } }
                await recover()
            }
        }
    }

    func connect() {
        _ = backgroundSession
        Task { await recover() }
    }

    private func persist() throws {
        guard manifestReadable else { throw CloudError.message("The saved upload queue could not be read. Its files have been preserved.") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        try encoder.encode(account).write(to: directory.appendingPathComponent("account.json"), options: options)
        try encoder.encode(pending).write(to: directory.appendingPathComponent("queue.json"), options: options)
    }

    private func saveChanges() {
        do { try persist(); storageError = nil }
        catch { storageError = error.localizedDescription }
        revision += 1
    }

    func seedKnownMedia(_ media: [Media]) {
        for item in media where item.familyItem != true { knownMedia[item.sha256] = item }
    }
    func forgetCloudMedia(_ ids: Set<String>) {
        knownMedia = knownMedia.filter { !ids.contains($0.value.id) }
        let removable = pending.filter { $0.uploadedMedia.map { ids.contains($0.id) } ?? false }
        guard !removable.isEmpty else { return }
        let previous = pending
        do {
            for item in removable { try savePhotoReceipt(item) }
            pending.removeAll { item in removable.contains { $0.id == item.id } }
            try persist()
            for item in removable { try? FileManager.default.removeItem(at: directory.appendingPathComponent(item.id)) }
            revision += 1
        } catch { pending = previous; storageError = error.localizedDescription }
    }

    func acknowledge(_ media: [Media]) {
        seedKnownMedia(media)
        let ready = Set(media.filter { $0.status == "ready" }.map(\.id))
        let removable = pending.filter { $0.uploadedMedia.map { ready.contains($0.id) } ?? false }
        guard !removable.isEmpty else { return }
        let previous = pending
        do { for item in removable { try savePhotoReceipt(item) } }
        catch { storageError = error.localizedDescription; return }
        pending.removeAll { item in removable.contains { $0.id == item.id } }
        do {
            try persist()
            for item in removable { try? FileManager.default.removeItem(at: directory.appendingPathComponent(item.id)) }
            revision += 1
        } catch { pending = previous; storageError = error.localizedDescription }
    }

    func preview(for mediaID: String) -> URL? {
        guard let item = pending.first(where: { $0.uploadedMedia?.id == mediaID }) else { return nil }
        let url = previewURL(item.id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func fileURL(_ item: PendingImport) -> URL {
        let folder = directory.appendingPathComponent(item.id)
        let current = folder.appendingPathComponent("original").appendingPathComponent(item.filename)
        // Upgrade the previous app's queue without discarding staged originals.
        if FileManager.default.fileExists(atPath: current.path) { return current }
        return folder.appendingPathComponent(item.filename)
    }
    private func previewURL(_ id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathComponent("preview/thumbnail.jpg")
    }

    func recover() async {
        guard manifestReadable else { return }
        let tasks = await backgroundSession.allTasks
        let live = Dictionary(tasks.compactMap { task -> (String, URLSessionTask)? in
            guard task.state == .running || task.state == .suspended else { return nil }
            guard let id = task.taskDescription else { return nil }
            return (id, task)
        }, uniquingKeysWith: { first, _ in first })
        for index in pending.indices where !pending[index].isComplete {
            let item = pending[index]
            if item.pausedByPhotoBackup {
                live[item.id]?.cancel()
                continue
            }
            if let task = live[item.id] {
                if account.paused { task.cancel(); continue }
                pending[index].taskIdentifier = task.taskIdentifier
                pending[index].phase = item.operation == .upload ? .uploading : .checking
                if task.countOfBytesExpectedToSend > 0 {
                    pending[index].progress = Double(task.countOfBytesSent) / Double(task.countOfBytesExpectedToSend)
                }
                if task.state == .suspended { task.resume() }
            } else if item.phase == .uploading || item.phase == .checking || item.phase == .preparing && !preparingIDs.contains(item.id) {
                if item.sourceMediaID != nil || FileManager.default.fileExists(atPath: fileURL(item).path) {
                    pending[index].phase = account.paused ? .paused : .queued
                    pending[index].taskIdentifier = nil
                } else {
                    pending[index].phase = .failed
                    pending[index].error = "This file was not fully prepared. Select it again from Photos or Files."
                }
            }
        }
        saveChanges()
        guard !account.paused, api != nil else { return }
        for item in pending where item.phase == .queued { await schedule(item.id) }
    }

    func importPhotos(_ selections: [PhotosPickerItem], store: LibraryStore, shareWithFamily: Bool = false) async {
        guard !isPreparing else { return }
        beginPreparing()
        defer { endPreparing() }
        seedKnownMedia(store.media)
        let items = selections.indices.map { PendingImport(filename: "Photo \($0 + 1)", shareWithFamily: shareWithFamily) }
        pending.append(contentsOf: items)
        preparingIDs.formUnion(items.map(\.id))
        batchID = UUID()
        saveChanges()
        for (selection, item) in zip(selections, items) {
            defer { preparingIDs.remove(item.id) }
            do {
                guard let result = try await selection.loadTransferable(type: ImportedFile.self) else {
                    throw CloudError.message("Select this item again, or export its original to Files.")
                }
                defer { try? FileManager.default.removeItem(at: result.url.deletingLastPathComponent()) }
                try await stage(result.url, id: item.id, move: true)
                await schedule(item.id)
            } catch { fail(item.id, error.localizedDescription) }
        }
    }

    func importFiles(_ urls: [URL], store: LibraryStore, shareWithFamily: Bool = false) async {
        guard !isPreparing else { return }
        beginPreparing()
        defer { endPreparing() }
        seedKnownMedia(store.media)
        let items = urls.map { PendingImport(filename: $0.lastPathComponent, shareWithFamily: shareWithFamily) }
        pending.append(contentsOf: items)
        preparingIDs.formUnion(items.map(\.id))
        batchID = UUID()
        saveChanges()
        for (source, item) in zip(urls, items) {
            defer { preparingIDs.remove(item.id) }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            do {
                try await stage(source, id: item.id, move: false)
                await schedule(item.id)
            } catch { fail(item.id, error.localizedDescription) }
        }
    }

    func copyToFamily(_ media: [Media]) async {
        guard !isPreparing else { return }
        let items = media.filter { $0.familyItem != true && $0.isOwned }.map { source in
            var item = PendingImport(filename: source.filename, shareWithFamily: true)
            item.sourceMediaID = source.id; item.hash = source.sha256; item.phase = .queued
            return item
        }
        pending.append(contentsOf: items); batchID = UUID(); saveChanges()
        for item in items { await schedule(item.id) }
    }

    func enqueuePreparedPhoto(_ file: URL, hash: String, source: PhotoImportSource, archiveFolderID: String? = nil) async throws {
        guard !isPreparing else { throw CloudError.message("Another import is being prepared. Try again shortly.") }
        beginPreparing()
        defer { endPreparing() }
        var item = PendingImport(filename: file.lastPathComponent, isDocument: archiveFolderID != nil, folderID: archiveFolderID)
        item.photoSource = source
        item.hash = hash
        pending.append(item)
        preparingIDs.insert(item.id)
        defer { preparingIDs.remove(item.id) }
        batchID = UUID()
        try persist()
        do {
            try await stage(file, id: item.id, move: true, makeThumbnail: false)
            await schedule(item.id)
        } catch { fail(item.id, error.localizedDescription); throw error }
    }

    func resumeSelectedPhotos(_ ids: Set<String>) async {
        for i in pending.indices where !pending[i].isComplete {
            guard let source = pending[i].photoSource, ids.contains(source.assetIdentifier) else { continue }
            pending[i].photoSource = PhotoImportSource(assetIdentifier: source.assetIdentifier, revision: source.revision,
                resourceKey: source.resourceKey, capturedAt: source.capturedAt, automatic: false)
            pending[i].pausedByPhotoBackup = false
            if pending[i].phase == .paused || pending[i].phase == .failed {
                pending[i].phase = .queued; pending[i].taskIdentifier = nil; pending[i].attempts = 0; pending[i].error = nil
            }
        }
        saveChanges()
        await recover()
    }

    func setAutomaticPhotosPaused(_ paused: Bool) async {
        let ids = Set(pending.filter { !$0.isComplete && $0.photoSource?.automatic == true && $0.pausedByPhotoBackup != paused }.map(\.id))
        guard !ids.isEmpty else { return }
        for index in pending.indices where ids.contains(pending[index].id) {
            pending[index].pausedByPhotoBackup = paused
            pending[index].taskIdentifier = nil
            pending[index].phase = paused ? .paused : .queued
        }
        saveChanges()
        for task in await backgroundSession.allTasks where task.taskDescription.map(ids.contains) == true { task.cancel() }
        if !paused { await recover() }
    }

    func importDocuments(_ urls: [URL], folderID: String?) async {
        guard !isPreparing else { return }
        beginPreparing()
        defer { endPreparing() }
        let items = urls.map { PendingImport(filename: $0.lastPathComponent, isDocument: true, folderID: folderID) }
        pending.append(contentsOf: items)
        preparingIDs.formUnion(items.map(\.id))
        saveChanges()
        for (source, item) in zip(urls, items) {
            defer { preparingIDs.remove(item.id) }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            do {
                try await stage(source, id: item.id, move: false, makeThumbnail: false)
                await schedule(item.id)
            } catch { fail(item.id, error.localizedDescription) }
        }
    }

    func acknowledgeFiles(_ entries: [CloudFile], parentID: String? = nil, listedAfter: Date? = nil) {
        let ids = Set(entries.map(\.id))
        let removable = pending.filter { item in
            guard let file = item.uploadedFile else { return false }
            if ids.contains(file.id) { return true }
            // A listing begun after this receipt is authoritative: the file may
            // have been moved or deleted from another device in the meantime.
            return listedAfter.map { file.parentId == parentID && (item.completedAt ?? item.createdAt) <= $0 } ?? false
        }
        guard !removable.isEmpty else { return }
        let previous = pending
        do { for item in removable { try savePhotoReceipt(item) } }
        catch { storageError = error.localizedDescription; return }
        pending.removeAll { item in removable.contains { $0.id == item.id } }
        do {
            try persist()
            for item in removable { try? FileManager.default.removeItem(at: directory.appendingPathComponent(item.id)) }
            revision += 1
        } catch { pending = previous; storageError = error.localizedDescription }
    }

    private func beginPreparing() {
        isPreparing = true
        preparationTime = UIApplication.shared.beginBackgroundTask(withName: "Prepare selected photos") { [weak self] in
            Task { @MainActor in self?.endBackgroundTime() }
        }
    }
    private func endPreparing() { isPreparing = false; endBackgroundTime() }
    private func endBackgroundTime() {
        guard preparationTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(preparationTime)
        preparationTime = .invalid
    }

    private func stage(_ source: URL, id: String, move: Bool, makeThumbnail: Bool = true) async throws {
        let root = directory.appendingPathComponent(id)
        let preview = previewURL(id)
        let staged = try await Task.detached(priority: .userInitiated) {
            guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CloudError.message("Choose individual files. Create folders inside the app.")
            }
            let originals = root.appendingPathComponent("original")
            try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
            let file = originals.appendingPathComponent(source.lastPathComponent)
            if move { try FileManager.default.moveItem(at: source, to: file) }
            else { try FileManager.default.copyItem(at: source, to: file) }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.path)
            if makeThumbnail { try? await Self.makePreview(file: file, output: preview) }
            return file
        }.value
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending[index].filename = staged.lastPathComponent
        pending[index].phase = .queued
        try persist()
        revision += 1
    }

    private func schedule(_ id: String) async {
        guard !account.paused, let api, let index = pending.firstIndex(where: { $0.id == id }),
              !pending[index].isComplete, !pending[index].pausedByPhotoBackup, pending[index].taskIdentifier == nil else { return }
        // Each record is claimed before any suspension to prevent duplicate scheduling.
        if preparingIDs.contains("schedule:" + id) { return }
        preparingIDs.insert("schedule:" + id)
        defer { preparingIDs.remove("schedule:" + id) }
        let original = pending[index]
        do {
            if let sourceID = original.sourceMediaID {
                let checkFile = directory.appendingPathComponent(id).appendingPathComponent("check.json")
                try FileManager.default.createDirectory(at: checkFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: ["source_id": sourceID]).write(to: checkFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                var request = try api.request("/api/family/library/copy", method: "POST")
                request.timeoutInterval = 1800
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                applyNetworkPolicy(&request, item: original)
                try enqueue(id: id, request: request, operation: .copyFamily)
                return
            }
            let file = fileURL(original)
            let hash: String
            if let saved = original.hash { hash = saved }
            else { hash = try await Task.detached(priority: .utility) { try Self.checksum(file) }.value }
            guard let current = pending.firstIndex(where: { $0.id == id }), !account.paused else { return }
            pending[current].hash = hash
            try persist()
            if pending[current].isDocument {
                try enqueue(id: id, request: uploadRequest(item: pending[current], api: api), operation: .upload)
                return
            }
            let checkFile = directory.appendingPathComponent(id).appendingPathComponent("check.json")
            let body = try JSONSerialization.data(withJSONObject: ["hashes": [hash]])
            try body.write(to: checkFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var request = try api.request(original.shareWithFamily ? "/api/family/library/check" : "/api/media/check", method: "POST")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            applyNetworkPolicy(&request, item: pending[current])
            try enqueue(id: id, request: request, operation: .check)
        } catch { fail(id, error.localizedDescription) }
    }

    private func uploadRequest(item: PendingImport, api: APIClient) throws -> URLRequest {
        guard let hash = item.hash else { throw CloudError.message("File checksum is not ready.") }
        let file = fileURL(item)
        let date = item.photoSource?.capturedAt ?? (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? item.createdAt
        var query = [URLQueryItem(name: "filename", value: item.filename), URLQueryItem(name: "sha256", value: hash),
                     URLQueryItem(name: "captured_at", value: ISO8601DateFormatter().string(from: date))]
        if item.isDocument {
            query.removeAll { $0.name == "captured_at" }
            query.append(URLQueryItem(name: "client_id", value: item.id))
            if let folderID = item.folderID { query.append(URLQueryItem(name: "parent_id", value: folderID)) }
        }
        var request = try api.request(item.isDocument ? "/api/files/upload" : item.shareWithFamily ? "/api/family/library/upload" : "/api/media/upload", method: "POST", query: query)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        request.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
        applyNetworkPolicy(&request, item: item)
        return request
    }

    private func enqueue(id: String, request: URLRequest, operation: UploadOperation, delay: TimeInterval = 0) throws {
        guard let index = pending.firstIndex(where: { $0.id == id }), !account.paused, !pending[index].pausedByPhotoBackup else { return }
        let task: URLSessionTask
        if operation == .lookup {
            task = backgroundSession.downloadTask(with: request)
        } else {
            let file = operation == .check || operation == .copyFamily ? directory.appendingPathComponent(id).appendingPathComponent("check.json") : fileURL(pending[index])
            task = backgroundSession.uploadTask(with: request, fromFile: file)
        }
        task.taskDescription = id
        if delay > 0 { task.earliestBeginDate = Date().addingTimeInterval(delay) }
        let previous = pending[index]
        pending[index].taskIdentifier = task.taskIdentifier
        pending[index].phase = operation == .upload ? .uploading : .checking
        pending[index].operation = operation
        pending[index].error = nil
        pending[index].progress = 0
        do { try persist() }
        catch { pending[index] = previous; task.cancel(); throw error }
        revision += 1
        task.resume()
    }

    private func finish(_ id: String, media: Media) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let original = fileURL(pending[index])
        pending[index].uploadedMedia = media
        pending[index].phase = .uploaded
        pending[index].taskIdentifier = nil
        pending[index].progress = 1
        pending[index].error = nil
        if media.familyItem != true { knownMedia[media.sha256] = media }
        do {
            try persist() // The server receipt is durable before deleting the local original.
            try savePhotoReceipt(pending[index])
            try? FileManager.default.removeItem(at: original)
        } catch { storageError = error.localizedDescription }
        revision += 1
    }

    private func finishFile(_ id: String, file: CloudFile) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let original = fileURL(pending[index])
        pending[index].uploadedFile = file
        pending[index].completedAt = Date()
        pending[index].phase = .uploaded
        pending[index].taskIdentifier = nil
        pending[index].progress = 1
        pending[index].error = nil
        do {
            try persist()
            try savePhotoReceipt(pending[index])
            try? FileManager.default.removeItem(at: original)
        } catch { storageError = error.localizedDescription }
        revision += 1
    }

    private func savePhotoReceipt(_ item: PendingImport) throws {
        guard let source = item.photoSource else { return }
        if let media = item.uploadedMedia {
            try photoIndex.record(source, hash: media.sha256, cloudID: media.id)
        } else if let file = item.uploadedFile, let hash = item.hash {
            try photoIndex.record(source, hash: hash, cloudID: file.id, isFile: true)
        }
    }

    private func applyNetworkPolicy(_ request: inout URLRequest, item: PendingImport) {
        let automaticWifi = item.photoSource?.automatic == true && PhotoBackupPreferences.read(userID: userID).wifiOnly
        request.allowsCellularAccess = allowsCellular && !automaticWifi
        request.allowsExpensiveNetworkAccess = allowsCellular && !automaticWifi
        if automaticWifi { request.allowsConstrainedNetworkAccess = false }
    }

    private func fail(_ id: String, _ message: String, status: Int? = nil) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending[index].phase = .failed
        pending[index].taskIdentifier = nil
        pending[index].error = message
        pending[index].lastHTTPStatus = status
        saveChanges()
    }

    func retry(_ id: String? = nil) async {
        guard !account.paused else { return }
        for index in pending.indices where pending[index].phase == .failed && !pending[index].pausedByPhotoBackup && (id == nil || pending[index].id == id) {
            pending[index].phase = .queued
            pending[index].attempts = 0
            pending[index].error = nil
        }
        saveChanges()
        await recover()
    }

    func discard(_ item: PendingImport) async throws {
        guard item.phase != .preparing else { return }
        for task in await backgroundSession.allTasks where task.taskDescription == item.id { task.cancel() }
        let previous = pending
        pending.removeAll { $0.id == item.id }
        do { try persist() }
        catch { pending = previous; throw error }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(item.id))
        revision += 1
    }

    func pause() async {
        account.paused = true
        api = nil
        for index in pending.indices where !pending[index].isComplete {
            pending[index].phase = .paused
            pending[index].taskIdentifier = nil
        }
        saveChanges()
        for task in await backgroundSession.allTasks { task.cancel() }
    }

    private func complete(task: URLSessionTask, error: Error?) {
        let body = responses.removeValue(forKey: task.taskIdentifier) ?? Data()
        guard let id = task.taskDescription,
              let index = pending.firstIndex(where: { $0.id == id }),
              pending[index].taskIdentifier == task.taskIdentifier else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        if error == nil, let response = task.response {
            do {
                try APIClient.check(response, data: body)
                let record = pending[index]
                switch record.operation {
                case .upload, .copyFamily:
                    if record.isDocument {
                        let result = try APIClient.decoder().decode(FileUploadResponse.self, from: body)
                        finishFile(id, file: result.file)
                    } else {
                        let result = try APIClient.decoder().decode(UploadResponse.self, from: body)
                        finish(id, media: result.media)
                    }
                case .check:
                    let check = try APIClient.decoder().decode(HashResponse.self, from: body)
                    let authenticated = try clientForCallback(task)
                    if let hash = record.hash, check.existing.contains(hash) {
                        if !record.shareWithFamily, let existing = knownMedia[hash] { finish(id, media: existing) }
                        else { try lookup(id: id, api: authenticated, offset: 0) }
                    } else {
                        try enqueue(id: id, request: uploadRequest(item: record, api: authenticated), operation: .upload)
                    }
                case .lookup:
                    let page = try APIClient.decoder().decode(MediaPage.self, from: body)
                    if let media = page.items.first(where: { $0.sha256 == record.hash }) {
                        finish(id, media: media)
                    } else if let next = page.nextOffset {
                        try lookup(id: id, api: clientForCallback(task), offset: next)
                    } else {
                        try enqueue(id: id, request: uploadRequest(item: record, api: clientForCallback(task)), operation: .upload)
                    }
                }
                return
            } catch {
                if let status, ![429, 500, 502, 503, 504].contains(status) {
                    fail(id, error.localizedDescription, status: status)
                    return
                }
            }
        }
        if account.paused || pending[index].pausedByPhotoBackup { return }
        let network = (error as? URLError).map { [.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed, .notConnectedToInternet].contains($0.code) } ?? false
        let cancelled = (error as? URLError)?.code == .cancelled
        let retryable = cancelled || network || [429, 500, 502, 503, 504].contains(status ?? 0)
        if retryable, pending[index].attempts < 5, let request = task.originalRequest {
            pending[index].attempts += 1
            pending[index].taskIdentifier = nil
            do {
                try enqueue(id: id, request: request, operation: pending[index].operation, delay: cancelled ? 0 : min(1800, pow(2, Double(pending[index].attempts)) * 30))
                return
            } catch { storageError = error.localizedDescription }
        }
        fail(id, error?.localizedDescription ?? "The server could not confirm this upload. Tap to retry safely.", status: status)
    }

    private func clientForCallback(_ task: URLSessionTask) throws -> APIClient {
        // Existing OS-managed requests retain their credentials while Keychain is locked.
        // Do not copy the token into our on-disk queue.
        guard let header = task.originalRequest?.value(forHTTPHeaderField: "Authorization"), header.hasPrefix("Bearer ") else {
            throw CloudError.unauthorized
        }
        return APIClient(server: account.server, token: String(header.dropFirst(7)))
    }

    private func lookup(id: String, api: APIClient, offset: Int) throws {
        let family = pending.first { $0.id == id }?.shareWithFamily == true
        var request = try api.request(family ? "/api/family/library" : "/api/media", query: [URLQueryItem(name: "limit", value: "500"), URLQueryItem(name: "offset", value: String(offset))])
        if let item = pending.first(where: { $0.id == id }) { applyNetworkPolicy(&request, item: item) }
        try enqueue(id: id, request: request, operation: .lookup)
    }

    nonisolated static func checksum(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func makePreview(file: URL, output: URL) async throws {
        let image: CGImage
        if let source = CGImageSourceCreateWithURL(file as CFURL, nil),
           let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 640, kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) {
            image = thumbnail
        } else {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            image = try await generator.image(at: .zero).image
        }
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        if !CGImageDestinationFinalize(destination) { throw CloudError.message("Could not save preview.") }
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: output.path)
    }
}

// The session delegate queue is explicitly .main. Synchronous actor entry ensures
// receipts are saved before UIKit receives its background-events completion handler.
extension ImportCoordinator: URLSessionDataDelegate, URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        MainActor.assumeIsolated {
            let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size <= 4 * 1024 * 1024 { responses[downloadTask.taskIdentifier] = try? Data(contentsOf: location) }
        }
    }
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated {
            if (responses[dataTask.taskIdentifier]?.count ?? 0) + data.count <= 512 * 1024 {
                responses[dataTask.taskIdentifier, default: Data()].append(data)
            }
        }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        MainActor.assumeIsolated { complete(task: task, error: error) }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        MainActor.assumeIsolated {
            guard totalBytesExpectedToSend > 0, let id = task.taskDescription,
                  let index = pending.firstIndex(where: { $0.id == id }),
                  pending[index].taskIdentifier == task.taskIdentifier, pending[index].operation == .upload else { return }
            pending[index].progress = min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
        }
    }
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated { BackgroundUploads.shared.finishEvents(identifier: identifier) }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        MainActor.assumeIsolated {
            let sameHost = request.url?.host == account.server.host
            let downgrade = account.server.scheme == "https" && request.url?.scheme != "https"
            completionHandler(sameHost && !downgrade ? request : nil)
        }
    }
}

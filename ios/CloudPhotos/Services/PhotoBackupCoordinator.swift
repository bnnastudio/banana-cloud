import SwiftUI
import Observation
import Photos
import BackgroundTasks
import Network
import Security

@MainActor @Observable
final class PhotoBackupCoordinator: NSObject, PHPhotoLibraryChangeObserver {
    let userID: String
    let importer: ImportCoordinator
    var api: APIClient
    private(set) var preferences: PhotoBackupPreferences
    private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var assets: [PhotoLibraryItem] = []
    private(set) var status = "Automatic backup is off"
    private(set) var running = false
    private(set) var checked = 0
    private(set) var total = 0
    var error: String?
    private(set) var preparationErrors: [String: String] = [:]
    @ObservationIgnored private var fetched: PHFetchResult<PHAsset>?
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var changeTask: Task<Void, Never>?
    @ObservationIgnored private var assetsDirty = true
    @ObservationIgnored private var browserVisible = false
    @ObservationIgnored private var scan: Task<PhotoScanResult, Never>?
    private struct PhotoScanResult: @unchecked Sendable {
        let fetched: PHFetchResult<PHAsset>
        let items: [PhotoLibraryItem]
    }
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var archiveFolderID: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var rejectedToken: String?
    private enum Work: Equatable { case backup, candidates, identify }
    var canReadPhotos: Bool { authorization == .authorized || authorization == .limited }
    var index: PhotoBackupIndex { importer.photoIndex }
    var backedUpCount: Int { assets.filter(isBackedUp).count }
    var pendingSelectedCount: Int { preferences.manualAssets.count }
    var failedCount: Int { importer.pending.filter { $0.photoSource != nil && $0.phase == .failed }.count + preparationErrors.count }
    var hasWork: Bool { preferences.enabled || !preferences.manualAssets.isEmpty }
    var eligibleCount: Int { assets.filter { preferences.includeVideos || !$0.isVideo }.count }

    init(api: APIClient, userID: String, importer: ImportCoordinator) {
        self.api = api; self.userID = userID; self.importer = importer
        preferences = PhotoBackupPreferences.read(userID: userID)
        super.init()
        // Scratch exports have no server receipt and are never the user's Photos
        // originals. Only a new coordinator/process removes interrupted exports.
        try? FileManager.default.removeItem(at: importer.directory.appendingPathComponent("photo-scratch"))
    }
    func prepare() async {
        await index.load()
        await refreshAssets()
    }
    func requestAccess() async {
        authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        assetsDirty = true
        await prepare()
    }
    func setBrowserVisible(_ visible: Bool) { browserVisible = visible }
    func refreshAssets() async {
        let permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if permission != authorization { authorization = permission; assetsDirty = true }
        guard canReadPhotos else { assets = []; fetched = nil; return }
        if let scan { _ = await scan.value; return }
        guard assetsDirty else { return }
        if !observing { PHPhotoLibrary.shared().register(self); observing = true }
        assetsDirty = false
        let includeHidden = preferences.includeHidden
        let existing = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let task = Task.detached(priority: .utility) { () -> PhotoScanResult in
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.includeAllBurstAssets = true
            options.includeHiddenAssets = includeHidden
            let result = PHAsset.fetchAssets(with: options)
            var items: [PhotoLibraryItem] = []
            result.enumerateObjects { asset, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                if let old = existing[asset.localIdentifier], old.revision == PhotoLibraryItem.revision(asset), !old.resources.isEmpty { items.append(old) }
                else { items.append(PhotoLibraryItem(asset)) }
            }
            return PhotoScanResult(fetched: result, items: items)
        }
        scan = task
        let result = await task.value
        scan = nil
        guard !task.isCancelled else { assetsDirty = true; return }
        let previous = Dictionary(assets.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
        let revisions = Dictionary(result.items.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
        preparationErrors = preparationErrors.filter { id, _ in revisions[id] != nil && previous[id] == revisions[id] }
        fetched = result.fetched; assets = result.items
    }
    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.changeTask?.cancel()
            self.changeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { return }
                self.assetsDirty = true
                if self.foreground && (self.hasWork || self.browserVisible) { await self.refreshAssets() }
                if self.foreground { self.nudge() }
                PhotoBackupCenter.shared.schedule()
            }
        }
    }
    func isBackedUp(_ item: PhotoLibraryItem) -> Bool {
        !item.resources.isEmpty && item.resources.indices.allSatisfy { index.contains(item.source(for: $0, automatic: false)) }
    }
    func isQueued(_ item: PhotoLibraryItem) -> Bool {
        preferences.manualAssets.contains(item.id) || importer.pending.contains { !$0.isComplete && $0.photoSource?.assetIdentifier == item.id && $0.photoSource?.revision == item.revision }
    }
    func hasFailure(_ item: PhotoLibraryItem) -> Bool {
        preparationErrors[item.id] != nil || importer.pending.contains { $0.photoSource?.assetIdentifier == item.id && $0.phase == .failed }
    }
    func canSelect(_ item: PhotoLibraryItem) -> Bool {
        !isBackedUp(item) && !importer.pending.contains {
            $0.photoSource?.assetIdentifier == item.id && !$0.isComplete && $0.phase != .failed && $0.phase != .paused
        }
    }
    func setForeground(_ active: Bool) async {
        foreground = active
        suspended = false
        if active {
            let permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if permission != authorization { assetsDirty = true }
            authorization = permission
            guard hasWork else { return }
            await prepare()
            updateBackgroundCredential()
            nudge()
        } else {
            await stop()
            PhotoBackupCenter.shared.schedule()
        }
    }
    func setEnabled(_ enabled: Bool) async {
        if enabled && !canReadPhotos { await requestAccess() }
        guard !enabled || canReadPhotos else { error = "Allow Photos access in Settings to use automatic backup."; return }
        await stop()
        let previous = preferences
        preferences.enabled = enabled
        guard savePreferences() else { preferences = previous; return }
        await importer.setAutomaticPhotosPaused(!enabled)
        updateBackgroundCredential()
        PhotoBackupCenter.shared.schedule()
        status = enabled ? "Ready to back up" : "Automatic backup is off"
        nudge()
    }
    func updateOptions(wifiOnly: Bool? = nil, charging: Bool? = nil, videos: Bool? = nil, hidden: Bool? = nil) async {
        await stop()
        if let wifiOnly { preferences.wifiOnly = wifiOnly }
        if let charging { preferences.backgroundWhileCharging = charging }
        if let videos { preferences.includeVideos = videos }
        if let hidden { preferences.includeHidden = hidden; assetsDirty = true; await refreshAssets() }
        guard savePreferences() else { return }
        // Recreate only automatic requests so their network restrictions match.
        if preferences.enabled {
            await importer.setAutomaticPhotosPaused(true)
            await importer.setAutomaticPhotosPaused(false)
        }
        PhotoBackupCenter.shared.schedule()
        nudge()
    }
    func importSelected(_ identifiers: [String]) async {
        await stop()
        preferences.manualAssets = Array(Set(preferences.manualAssets + identifiers))
        guard savePreferences() else { return }
        for id in identifiers { preparationErrors.removeValue(forKey: id) }
        await importer.resumeSelectedPhotos(Set(identifiers))
        updateBackgroundCredential()
        PhotoBackupCenter.shared.schedule()
        start(.backup)
    }
    func cancelSelectedPreparation() async {
        await stop()
        preferences.manualAssets = []
        _ = savePreferences()
        updateBackgroundCredential()
        nudge()
    }
    func identifyExisting(all: Bool) {
        guard !running else { return }
        start(all ? .identify : .candidates)
    }
    func retry() async {
        error = nil
        preparationErrors = [:]
        await importer.retry()
        nudge()
    }
    func nudge() {
        guard !suspended, foreground, hasWork, !running else { return }
        guard rejectedToken == nil || rejectedToken != api.token else { return }
        start(.backup)
    }
    func networkChanged() {
        guard foreground else { return }
        if !networkAllowed(automatic: preferences.manualAssets.isEmpty) {
            worker?.cancel()
        } else { nudge() }
    }
    func suspend() async {
        suspended = true
        foreground = false
        await stop()
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self); observing = false }
    }
    func stop() async {
        let old = worker
        old?.cancel()
        await old?.value
    }
    func runInBackground() async -> Bool {
        await prepare()
        guard canReadPhotos, hasWork else { return true }
        start(.backup)
        let work = worker
        await withTaskCancellationHandler { await work?.value } onCancel: { work?.cancel() }
        return !Task.isCancelled && error == nil
    }
    private func start(_ mode: Work) {
        guard !running, !suspended else { return }
        generation += 1
        let token = generation
        running = true
        worker = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.generation == token { self.running = false; self.worker = nil }
                self.updateBackgroundCredential()
                PhotoBackupCenter.shared.schedule()
            }
            do { try await self.perform(mode) }
            catch is CancellationError { self.status = self.hasWork ? "Preparation paused; queued uploads can continue" : "Automatic backup is off" }
            catch CloudError.unauthorized {
                self.status = "Sign in again to continue backup"
                self.error = CloudError.unauthorized.localizedDescription
                self.rejectedToken = self.api.token
                PhotoBackupCredential.delete(userID: self.userID)
            }
            catch { self.error = error.localizedDescription; self.status = "Backup needs attention" }
        }
    }
    private func savePreferences() -> Bool {
        do { try preferences.save(userID: userID); return true }
        catch { self.error = error.localizedDescription; return false }
    }
    private func updateBackgroundCredential() {
        guard !suspended, rejectedToken == nil || rejectedToken != api.token else { return }
        if hasWork, let session = SessionKeychain.read(), session.user.id == userID {
            do { try PhotoBackupCredential.save(session) } catch { self.error = error.localizedDescription }
        } else if !hasWork { PhotoBackupCredential.delete(userID: userID) }
    }
    private func networkAllowed(automatic: Bool) -> Bool {
        let path = PhotoBackupCenter.shared.network
        return path.connected && (!(automatic && preferences.wifiOnly) || path.unmetered) && (importer.allowsCellular || path.unmetered)
    }
    private func pending(_ source: PhotoImportSource) -> Bool {
        importer.pending.contains { $0.photoSource.map { $0.assetIdentifier == source.assetIdentifier && $0.resourceKey == source.resourceKey && $0.revision == source.revision } ?? false }
    }
    private func perform(_ mode: Work) async throws {
        error = nil
        await prepare()
        guard canReadPhotos else { status = "Photos access is needed"; return }
        for _ in 0..<20 where !PhotoBackupCenter.shared.network.ready { try await Task.sleep(for: .milliseconds(100)) }
        guard networkAllowed(automatic: mode != .identify && preferences.manualAssets.isEmpty) else { status = "Waiting for Wi-Fi / network"; return }
        status = "Checking your cloud"
        let remote = try await api.allMedia()
        importer.seedKnownMedia(remote)
        var byHash = Dictionary(remote.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        let names = Set(remote.map { $0.filename.lowercased() })
        let selected = Set(preferences.manualAssets)
        var items: [PhotoLibraryItem]
        switch mode {
        case .backup:
            items = assets.filter { selected.contains($0.id) } + assets.filter { !selected.contains($0.id) && preferences.enabled && (preferences.includeVideos || !$0.isVideo) }
        case .identify: items = assets
        case .candidates: items = assets.filter { $0.resources.contains { names.contains($0.originalFilename.lowercased()) } }
        }
        checked = 0; total = items.count
        archiveFolderID = nil
        for item in items {
            try Task.checkCancellation()
            if checked % 40 == 0 { await Task.yield() }
            let automatic = !selected.contains(item.id)
            guard networkAllowed(automatic: mode == .backup && automatic) else { status = "Waiting for Wi-Fi / network"; return }
            if mode == .backup && importer.pending.contains(where: { $0.photoSource != nil && $0.phase == .failed && [401, 413, 507].contains($0.lastHTTPStatus ?? 0) }) {
                status = "Sign-in or storage needs attention. Resolve it, then retry backup."
                return
            }
            if isBackedUp(item) { completeSelection(item.id); checked += 1; continue }
            if preparationErrors[item.id] != nil { checked += 1; continue }
            if item.resources.isEmpty { checked += 1; continue }
            var prepared = true
            do {
            for i in item.resources.indices {
                try Task.checkCancellation()
                let source = item.source(for: i, automatic: automatic)
                if index.contains(source) || (source.automatic && index.isSuppressed(source)) || pending(source) { continue }
                while importer.isPreparing || (mode == .backup && (preparedCount >= 4 || preparedBytes >= 512 * 1024 * 1024)) {
                    status = "Uploading prepared photos…"
                    try await Task.sleep(for: .seconds(2))
                }
                let resource = item.resources[i]
                status = mode == .backup ? "Preparing \(checked + 1) of \(total)" : "Checking existing backups: \(checked + 1) of \(total)"
                let scratch = importer.directory.appendingPathComponent("photo-scratch").appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: scratch) }
                let name = (resource.originalFilename as NSString).lastPathComponent
                let file = scratch.appendingPathComponent(name.isEmpty ? "original" : name)
                // Checking old imports needs no full-size scratch copy. During
                // backup the same stream is hashed while being written for URLSession.
                let hash = try await exportPhotoResource(resource, to: mode == .backup ? file : nil)
                try Task.checkCancellation()
                if let existing = byHash[hash] {
                    try index.record(source, hash: hash, cloudID: existing.id)
                } else if mode == .backup {
                    let supported = Self.mediaExtensions.contains(file.pathExtension.lowercased())
                    let folder = supported ? nil : try await originalArchiveFolder()
                    try await importer.enqueuePreparedPhoto(file, hash: hash, source: source, archiveFolderID: folder)
                }
            }
            } catch is CancellationError { throw CancellationError() }
            catch CloudError.unauthorized { throw CloudError.unauthorized }
            catch {
                prepared = false
                preparationErrors[item.id] = error.localizedDescription
                self.error = error.localizedDescription
            }
            if prepared { completeSelection(item.id) }
            checked += 1
            for media in importer.completedMedia { byHash[media.sha256] = media }
        }
        let unavailable = preferences.manualAssets.filter { id in !assets.contains { $0.id == id } }
        if !unavailable.isEmpty { status = "Some selected photos are no longer available. Review Photos access or cancel their preparation." }
        else if mode == .backup {
            if failedCount > 0 { status = "Some items need attention; other backups can continue" }
            else if preparedCount > 0 { status = "Prepared items are uploading" }
            else if !preferences.manualAssets.isEmpty || items.contains(where: { $0.resources.isEmpty }) { status = "Waiting for Photos to make originals available" }
            else { status = "Included photos are backed up" }
        } else { status = "Existing backup check finished" }
    }
    private var preparedCount: Int {
        importer.pending.filter { $0.photoSource != nil && !$0.isComplete && $0.phase != .failed && $0.phase != .paused }.count
    }
    private var preparedBytes: Int64 { importer.preparedPhotoBytes }
    private func completeSelection(_ id: String) {
        guard preferences.manualAssets.contains(id) else { return }
        preferences.manualAssets.removeAll { $0 == id }
        _ = savePreferences()
    }
    private static let mediaExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tif", "tiff", "avif", "mp4", "mov", "m4v"]
    private func originalArchiveFolder() async throws -> String {
        if let archiveFolderID { return archiveFolderID }
        let entries = try await api.allFiles(parentID: nil)
        let name = entries.contains { $0.name == "Photo Originals" && !$0.isFolder } ? "Photo Originals (Backup)" : "Photo Originals"
        if let folder = entries.first(where: { $0.isFolder && $0.name == name }) { archiveFolderID = folder.id; return folder.id }
        do {
            let folder: CloudFile = try await api.fetch("/api/files/folders", method: "POST", json: ["name": name])
            archiveFolderID = folder.id
            return folder.id
        } catch {
            if let folder = try? await api.allFiles(parentID: nil).first(where: { $0.isFolder && $0.name == name }) { archiveFolderID = folder.id; return folder.id }
            throw error
        }
    }
}

@MainActor @Observable
final class PhotoBackupNetwork {
    var ready = false
    var connected = false
    var unmetered = false
    @ObservationIgnored private let monitor = NWPathMonitor()
    init() {
        monitor.pathUpdateHandler = { path in
            let connected = path.status == .satisfied
            let unmetered = connected && !path.isExpensive && !path.isConstrained
            Task { @MainActor [weak self] in
                self?.ready = true; self?.connected = connected; self?.unmetered = unmetered
                PhotoBackupCenter.shared.networkChanged()
            }
        }
        monitor.start(queue: DispatchQueue(label: "CloudPhotos.BackupNetwork"))
    }
}

/// Separate opt-in credential for preparing new backups while the phone is locked.
/// The normal login item keeps its WhenUnlocked protection.
enum PhotoBackupCredential {
    private static var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "CloudPhotos.PhotoBackup", kSecAttrAccount as String: "current"] }
    static func read() -> StoredSession? {
        var query = query; query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data)
    }
    static func save(_ session: StoredSession) throws {
        let data = try JSONEncoder().encode(session)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var entry = query; entry[kSecValueData as String] = data; entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw CloudError.message("Could not enable secure background access.") }
        } else if status != errSecSuccess { throw CloudError.message("Could not update secure background access.") }
    }
    static func delete(userID: String) { if read()?.user.id == userID { SecItemDelete(query as CFDictionary) } }
}

@MainActor
final class PhotoBackupCenter {
    static let shared = PhotoBackupCenter()
    static var taskIdentifier: String { (Bundle.main.bundleIdentifier ?? "app.bananacloud") + ".photo-backup" }
    let network = PhotoBackupNetwork()
    private var coordinators: [String: PhotoBackupCoordinator] = [:]
    private var currentUserID: String?
    private var backgroundRunning = false
    func coordinator(api: APIClient, userID: String) -> PhotoBackupCoordinator {
        currentUserID = userID
        if let coordinator = coordinators[userID] { coordinator.api = api; return coordinator }
        let importer = BackgroundUploads.shared.coordinator(api: api, userID: userID)
        let coordinator = PhotoBackupCoordinator(api: api, userID: userID, importer: importer)
        coordinators[userID] = coordinator
        return coordinator
    }
    func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { task in
            guard let task = task as? BGProcessingTask else { task.setTaskCompleted(success: false); return }
            Task { @MainActor in await self.handle(task) }
        }
        schedule()
    }
    func schedule() {
        guard let session = PhotoBackupCredential.read() else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
            return
        }
        let prefs = PhotoBackupPreferences.read(userID: session.user.id)
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard (prefs.enabled || !prefs.manualAssets.isEmpty), authorization == .authorized || authorization == .limited else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = prefs.backgroundWhileCharging
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        // One request per account/session; iOS still chooses when it can run.
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        try? BGTaskScheduler.shared.submit(request)
    }
    private func handle(_ task: BGProcessingTask) async {
        guard !backgroundRunning, let session = PhotoBackupCredential.read() else { task.setTaskCompleted(success: true); return }
        backgroundRunning = true
        defer { backgroundRunning = false; schedule() }
        let coordinator = coordinator(api: APIClient(server: session.server, token: session.token), userID: session.user.id)
        let work = Task { @MainActor in await coordinator.runInBackground() }
        task.expirationHandler = { work.cancel() }
        let success = await work.value
        task.setTaskCompleted(success: success)
    }
    func networkChanged() { if let currentUserID { coordinators[currentUserID]?.networkChanged() } }
    func pause(userID: String) async {
        PhotoBackupCredential.delete(userID: userID)
        await coordinators[userID]?.suspend()
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        if currentUserID == userID { currentUserID = nil }
    }
}

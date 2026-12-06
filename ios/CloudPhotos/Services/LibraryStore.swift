import Foundation
import Observation

@MainActor @Observable
final class LibraryStore {
    let api: APIClient
    let scope: LibraryScope
    var familyLibraryEnabled = false
    var familyStorage: FamilyLibraryStorage?
    var media: [Media] = []
    var albums: [Album] = []
    var stats: LibraryStats?
    var isLoading = false
    var hasLoaded = false
    var error: String?
    var invitations: [AlbumInvitation] = []
    var sharedAlbumsEnabled = false
    var filesEnabled = false
    var familyAdminEnabled = false
    var fileColorsEnabled = false
    var mediaTrashEnabled = false
    var cloudRemovedIDs = Set<String>()
    private var restored = false
    private var receiptIDs = Set<String>()
    private var mutation = 0

    init(api: APIClient, scope: LibraryScope = .personal) { self.api = api; self.scope = scope }
    func canRemove(_ item: Media) -> Bool { scope == .family ? item.canRemove == true : item.isOwned }
    var trashQuery: String { scope == .family ? "?family=true" : "" }
    var favorites: [Media] { media.filter(\.favorite) }
    var located: [Media] { media.filter { $0.coordinate != nil } }
    var hasProcessing: Bool { media.contains { $0.status == "processing" } }

    func absorbUploads(_ uploads: [Media]) {
        let uploads = uploads.filter { ($0.familyItem == true) == (scope == .family) }
        receiptIDs.formUnion(uploads.map(\.id).filter { !cloudRemovedIDs.contains($0) })
        let existing = Set(media.map(\.id))
        media.append(contentsOf: uploads.filter { !existing.contains($0.id) && !cloudRemovedIDs.contains($0.id) })
        media.sort { $0.capturedAt > $1.capturedAt }
    }

    func restoreCache() async {
        guard !restored else { return }
        restored = true
        guard let saved = await RecentMediaCache.shared.restore(api: api, scope: scope), !hasLoaded else { return }
        media = saved.media
        albums = saved.albums; stats = saved.stats
        sharedAlbumsEnabled = saved.sharedAlbums; filesEnabled = saved.files
        familyAdminEnabled = saved.familyAdmin; fileColorsEnabled = saved.fileColors
        mediaTrashEnabled = saved.mediaTrash == true
        familyLibraryEnabled = saved.familyLibrary == true; familyStorage = saved.familyStorage
        hasLoaded = true
        RecentMediaCache.shared.update(saved, api: api, scope: scope)
    }
    private func persistCache() {
        let snapshot = LibrarySnapshot(media: Array(media.prefix(10000)), albums: albums, stats: stats,
                                       sharedAlbums: sharedAlbumsEnabled, files: filesEnabled,
                                       familyAdmin: familyAdminEnabled, fileColors: fileColorsEnabled, mediaTrash: mediaTrashEnabled,
                                       familyLibrary: familyLibraryEnabled, familyStorage: familyStorage)
        RecentMediaCache.shared.update(snapshot, api: api, scope: scope)
    }

    func refresh(silently: Bool = false) async {
        await restoreCache()
        guard !isLoading else { return }
        isLoading = true
        let revision = mutation
        defer { isLoading = false }
        do {
            if scope == .family {
                let capabilities: ServerCapabilities = try await api.fetch("/api/capabilities")
                familyLibraryEnabled = capabilities.familyLibrary == true
                guard familyLibraryEnabled else { hasLoaded = true; return }
            }
            async let items = api.allMedia(scope: scope)
            async let collections: [Album] = api.fetch("/api/albums")
            async let totals: LibraryStats = api.fetch("/api/stats")
            async let sharing = sharingState()
            let result = try await (items, collections, totals, sharing)
            if scope == .family { familyStorage = try await api.fetch("/api/family/library/storage") }
            guard revision == mutation else {
                Task { await refresh(silently: true) }
                return
            }
            let freshIDs = Set(result.0.map(\.id))
            // An upload may commit after the listing request started; retain its receipt.
            let removed = Set(media.map(\.id)).subtracting(freshIDs).subtracting(receiptIDs)
            let restoredIDs = cloudRemovedIDs.intersection(freshIDs)
            cloudRemovedIDs.formUnion(removed); cloudRemovedIDs.subtract(freshIDs)
            receiptIDs.subtract(freshIDs)
            media = (result.0 + media.filter { receiptIDs.contains($0.id) && !freshIDs.contains($0.id) }).sorted { $0.capturedAt > $1.capturedAt }
            albums = result.1
            stats = result.2
            sharedAlbumsEnabled = result.3.0?.sharedAlbums == true
            filesEnabled = result.3.0?.files == true
            familyAdminEnabled = result.3.0?.familyAdmin == true
            fileColorsEnabled = result.3.0?.fileColors == true
            mediaTrashEnabled = result.3.0?.mediaTrash == true
            familyLibraryEnabled = result.3.0?.familyLibrary == true
            invitations = result.3.1
            hasLoaded = true
            persistCache()
            if !removed.isEmpty { await removedLocally(removed) }
            if scope == .personal, !restoredIDs.isEmpty, let userID = api.userID {
                try? await BackgroundUploads.shared.coordinator(api: api, userID: userID).photoIndex.markCloudItems(restoredIDs, deleted: false)
            }
        } catch is CancellationError {
        } catch {
            if !silently { self.error = error.localizedDescription }
        }
    }

    private func removedLocally(_ ids: Set<String>) async {
        if scope == .family { await ImagePipeline.shared.invalidate(ids, api: api); return }
        guard let userID = api.userID else { return }
        let importer = BackgroundUploads.shared.coordinator(api: api, userID: userID)
        importer.forgetCloudMedia(ids)
        try? await importer.photoIndex.markCloudItems(ids, deleted: true)
        await ImagePipeline.shared.invalidate(ids, api: api)
    }
    func trash(_ ids: [String]) async throws {
        guard mediaTrashEnabled else { throw CloudError.message("Update the Pi backend to use Recently Deleted.") }
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start..<min(start + 500, ids.count)])
            try await api.perform("/api/media/trash" + trashQuery, method: "POST", json: ["media_ids": chunk])
            mutation += 1
            let removed = Set(chunk)
            cloudRemovedIDs.formUnion(removed); receiptIDs.subtract(removed)
            media.removeAll { removed.contains($0.id) }
            persistCache()
            await removedLocally(removed)
        }
        Task { await refresh(silently: true) }
    }
    func restore(_ ids: [String]) async throws {
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start..<min(start + 500, ids.count)])
            try await api.perform("/api/trash/restore" + trashQuery, method: "POST", json: ["media_ids": chunk])
            mutation += 1
            cloudRemovedIDs.subtract(chunk)
            if scope == .personal, let userID = api.userID {
                let importer = BackgroundUploads.shared.coordinator(api: api, userID: userID)
                try? await importer.photoIndex.markCloudItems(Set(chunk), deleted: false)
            }
        }
        await refresh(silently: true)
    }

    func toggleFavorite(_ item: Media) async {
        guard item.canFavorite else { return }
        do {
            let updated: Media = try await api.fetch(scope == .family ? "/api/family/library/media/\(item.id)" : "/api/media/\(item.id)", method: "PATCH", json: ["favorite": !item.favorite])
            mutation += 1
            if let index = media.firstIndex(where: { $0.id == item.id }) { media[index] = updated }; persistCache()
        } catch { self.error = error.localizedDescription }
    }

    private func sharingState() async -> (ServerCapabilities?, [AlbumInvitation]) {
        guard let capabilities: ServerCapabilities = try? await api.fetch("/api/capabilities") else { return (nil, []) }
        guard capabilities.sharedAlbums else { return (capabilities, []) }
        let invitations: [AlbumInvitation] = (try? await api.fetch("/api/album-invitations")) ?? []
        return (capabilities, invitations)
    }

    func refreshSharing() async {
        guard sharedAlbumsEnabled else { return }
        do {
            async let albums: [Album] = api.fetch("/api/albums")
            async let invitations: [AlbumInvitation] = api.fetch("/api/album-invitations")
            let values = try await (albums, invitations)
            self.albums = values.0
            self.invitations = values.1
        } catch { }
    }

    func respond(to invitation: AlbumInvitation, accept: Bool) async {
        do {
            try await api.perform("/api/albums/\(invitation.id)/\(accept ? "accept" : "leave")", method: "POST")
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    func leave(_ album: Album) async throws {
        try await api.perform("/api/albums/\(album.id)/leave", method: "POST")
        await ImagePipeline.shared.clear()
        await refresh()
    }

    func createAlbum(name: String) async {
        do {
            let _: Album = try await api.fetch("/api/albums", method: "POST", json: ["name": name])
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    func add(_ mediaIds: [String], to album: Album) async throws {
        // The API caps each atomic membership operation at 1,000 items.
        for start in stride(from: 0, to: mediaIds.count, by: 1000) {
            let chunk = Array(mediaIds[start..<min(start + 1000, mediaIds.count)])
            try await api.perform("/api/albums/\(album.id)/media", method: "POST", json: ["media_ids": chunk])
        }
        await refresh()
    }
}

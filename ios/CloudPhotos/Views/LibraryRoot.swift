import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct LibraryRoot: View {
    let session: SessionStore
    let user: CloudUser
    @State private var family: LibraryStore
    @State private var store: LibraryStore
    @State private var importer: ImportCoordinator
    @State private var backup: PhotoBackupCoordinator
    @State private var showsPhotoPicker = false
    @State private var showsFilePicker = false
    @State private var showsSettings = false
    @State private var gridColumns = 3
    @State private var tab = Destination.library
    @Environment(\.scenePhase) private var scenePhase
    private enum Destination: Hashable { case library, family, collections, files }

    init(session: SessionStore, api: APIClient, user: CloudUser) {
        ImagePipeline.shared.activate(api)
        self.session = session
        self.user = user
        _store = State(initialValue: LibraryStore(api: api))
        _family = State(initialValue: LibraryStore(api: api, scope: .family))
        _importer = State(initialValue: BackgroundUploads.shared.coordinator(api: api, userID: user.id))
        _backup = State(initialValue: PhotoBackupCenter.shared.coordinator(api: api, userID: user.id))
    }

    var body: some View {
        @Bindable var store = store
        TabView(selection: $tab) {
            Tab("Library", systemImage: "photo.on.rectangle", value: .library) {
                NavigationStack {
                    MediaGrid(store: store, title: "Library", items: store.media, columns: $gridColumns,
                              emptyTitle: "Your Library", emptySymbol: "photo.on.rectangle",
                              emptyMessage: "Add the photos and videos you want to keep on your cloud.",
                              importer: importer, isLibrary: true,
                              onImportPhotos: { showsPhotoPicker = true }, onImportFiles: { showsFilePicker = true },
                              onSettings: { showsSettings = true })
                }
            }
            Tab("Family", systemImage: "person.2.fill", value: .family) {
                NavigationStack { FamilyLibraryView(personal: store, family: family, importer: importer, onSettings: { showsSettings = true }) }
            }
            Tab("Collections", systemImage: "rectangle.stack.fill", value: .collections) {
                NavigationStack {
                    CollectionsView(store: store, columns: $gridColumns)
                        .toolbar { accountToolbar }
                }
            }
            Tab("Files", systemImage: "folder", value: .files) {
                NavigationStack {
                    FilesView(store: store, importer: importer, onSettings: { showsSettings = true })
                }
            }
        }
        .sheet(isPresented: $showsPhotoPicker) {
            PhotoImportView(backup: backup, onAdd: { ids in
                tab = .library
                Task { await backup.importSelected(ids) }
            }, onPrivatePicker: { items in
                tab = .library
                Task { await importer.importPhotos(items, store: store) }
            })
        }
        .fileImporter(isPresented: $showsFilePicker, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                tab = .library
                Task { await importer.importFiles(urls, store: store) }
            case .failure(let error): store.error = error.localizedDescription
            }
        }
        .sheet(isPresented: $showsSettings) { SettingsView(session: session, store: store, importer: importer, backup: backup, user: user) }
        .alert("Couldn’t Complete Request", isPresented: Binding(get: { store.error != nil && !PhotoPresentationActivity.shared.active }, set: { if !$0 { store.error = nil } })) {
            Button("OK") { store.error = nil }
        } message: { Text(store.error ?? "") }
        .task {
            RecentMediaCache.shared.setForeground(scenePhase == .active)
            await store.restoreCache()
            store.absorbUploads(importer.completedMedia)
            async let recovered: Void = importer.recover()
            await store.refresh()
            await recovered
            syncUploads()
            if scenePhase == .active { await backup.setForeground(true) }
        }
        .task {
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if Task.isCancelled { break }
                if scenePhase == .active && (store.hasProcessing || !importer.completedMedia.isEmpty) {
                    await store.refresh(silently: true)
                    if store.familyLibraryEnabled && tab == .family { await family.refresh(silently: true) }
                    syncUploads()
                }
                if scenePhase == .active && store.familyLibraryEnabled && (tab == .family || importer.pending.contains { $0.shareWithFamily }) && (family.hasProcessing || ticks % 3 == 0 || !importer.completedMedia.isEmpty) {
                    await family.refresh(silently: true); syncUploads()
                }
                ticks += 1
                if scenePhase == .active && ticks % 12 == 0 { backup.nudge() }
                if scenePhase == .active && tab == .collections && ticks % 3 == 0 { await store.refreshSharing() }
            }
        }
        .onChange(of: tab) { _, destination in
            if destination == .collections || destination == .files { Task { await store.refresh(silently: true) } }
        }
        .onChange(of: importer.revision) { _, _ in store.absorbUploads(importer.completedMedia); family.absorbUploads(importer.completedMedia); backup.nudge() }
        .onChange(of: scenePhase) { old, phase in
            RecentMediaCache.shared.setForeground(phase == .active)
            if phase == .active {
                Task {
                    await importer.recover()
                    await store.refresh(silently: true)
                    if store.familyLibraryEnabled && tab == .family { await family.refresh(silently: true) }
                    syncUploads()
                    await backup.setForeground(true)
                }
            } else if old == .active { Task { await backup.setForeground(false) } }
        }
    }

    private func syncUploads() {
        store.absorbUploads(importer.completedMedia)
        family.absorbUploads(importer.completedMedia)
        importer.acknowledge(store.media + family.media)
    }
    @ToolbarContentBuilder private var accountToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("Photo Library", systemImage: "photo.on.rectangle") { showsPhotoPicker = true }
                Button("Choose Files", systemImage: "folder") { showsFilePicker = true }
            } label: { Image(systemName: "plus") }.disabled(importer.isPreparing)
        }
        if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
        ToolbarItem(placement: .topBarTrailing) {
            Button { showsSettings = true } label: { Image(systemName: "person.crop.circle") }.accessibilityLabel("Settings")
        }
    }
}

private struct CollectionsView: View {
    let store: LibraryStore
    @Binding var columns: Int
    @State private var viewer: PhotoViewerRequest?
    @State private var sourceFrames = PhotoSourceFrames()
    private var videos: [Media] {
        store.media.filter(\.isVideo).sorted {
            $0.capturedAt == $1.capturedAt ? $0.id < $1.id : $0.capturedAt > $1.capturedAt
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                invitations
                favourites
                albums
                videoShelf
                places
                NavigationLink { AlbumsView(store: store, sharedOnly: true) } label: {
                    HStack {
                        Image(systemName: "person.2.fill").foregroundStyle(.blue)
                        Text("Shared Albums").font(.headline)
                        Spacer()
                        Text(store.albums.filter(\.isShared).count.formatted()).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }.padding(16).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                }.buttonStyle(.plain)
                if store.mediaTrashEnabled {
                    NavigationLink { RecentlyDeletedView(store: store) } label: {
                        HStack {
                            Label("Recently Deleted", systemImage: "trash").font(.headline)
                            Spacer()
                            Text((store.stats?.trashCount ?? 0).formatted()).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }.padding(16).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                    }.buttonStyle(.plain)
                }
            }.padding(20)
        }
        .navigationTitle("Collections")
        .background(Color(uiColor: .systemGroupedBackground))
        .background(PhotoViewerPresenter(request: $viewer))
        .refreshable { await store.refresh() }
    }

    @ViewBuilder private var invitations: some View {
        if !store.invitations.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Album Invitations").font(.title2.bold())
                ForEach(store.invitations) { invitation in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(invitation.name).font(.headline)
                        Text("From \(invitation.ownerEmail)").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Accept") { Task { await store.respond(to: invitation, accept: true) } }.buttonStyle(.borderedProminent)
                            Button("Decline") { Task { await store.respond(to: invitation, accept: false) } }.buttonStyle(.bordered)
                        }
                    }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }
    }

    private var favourites: some View {
        NavigationLink {
            MediaGrid(store: store, title: "Favourites", items: store.favorites, columns: $columns,
                      emptyTitle: "Favourites", emptySymbol: "heart", emptyMessage: "Your favourite photos and videos appear here.")
        } label: {
            ZStack(alignment: .bottomLeading) {
                Color(uiColor: .secondarySystemGroupedBackground)
                if let cover = store.favorites.first {
                    CloudImage(id: cover.id, api: store.api, kind: "display", version: cover.status)
                        .allowsHitTesting(false)
                }
                LinearGradient(colors: [.black.opacity(0.05), .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
                HStack(alignment: .bottom, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "heart.fill").font(.system(size: 26)).foregroundStyle(.pink)
                        Text("Favourites").font(.title2.bold())
                    }
                    Spacer(minLength: 12)
                    Text(store.favorites.count.formatted()).font(.subheadline.weight(.medium))
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                }.foregroundStyle(.white).padding(20)
            }
            .frame(maxWidth: .infinity).frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 20))
        }.buttonStyle(.plain).foregroundStyle(Color.primary)
    }

    private var albums: some View {
        VStack(alignment: .leading, spacing: 14) {
            NavigationLink { AlbumsView(store: store) } label: { sectionTitle("Albums") }
                .buttonStyle(.plain).foregroundStyle(Color.primary)
            if store.albums.isEmpty {
                NavigationLink { AlbumsView(store: store) } label: { emptyShelf("rectangle.stack", title: "Create an Album") }
                    .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(store.albums) { album in
                            NavigationLink { AlbumDetailView(store: store, album: album) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    RoundedRectangle(cornerRadius: 16).fill(.quaternary)
                                        .frame(width: 150, height: 150)
                                        .overlay {
                                            if let cover = album.coverId {
                                                CloudImage(id: cover, api: store.api, version: album.coverStatus ?? "ready")
                                                    .frame(width: 150, height: 150).clipShape(RoundedRectangle(cornerRadius: 16))
                                            } else { Image(systemName: "rectangle.stack").font(.title).foregroundStyle(.secondary) }
                                        }
                                    Text(album.name).font(.subheadline).lineLimit(1)
                                    Text(album.count.formatted()).font(.caption).foregroundStyle(.secondary)
                                }.frame(width: 150, alignment: .leading)
                            }.buttonStyle(.plain)
                                .modifier(AlbumContextActions(store: store, album: album))
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
    }

    private var places: some View {
        VStack(alignment: .leading, spacing: 14) {
            NavigationLink { PlacesView(store: store) } label: { sectionTitle("Places") }
                .buttonStyle(.plain).foregroundStyle(Color.primary)
            NavigationLink { PlacesView(store: store) } label: {
                PlacesPreview(items: store.located)
                    .frame(height: 220).clipShape(RoundedRectangle(cornerRadius: 20))
            }.buttonStyle(.plain).accessibilityLabel("Places. Open the photo map.")
        }
    }

    private var videoShelf: some View {
        VStack(alignment: .leading, spacing: 14) {
            NavigationLink {
                MediaGrid(store: store, title: "Videos", items: videos, columns: $columns,
                          emptyTitle: "Videos", emptySymbol: "video", emptyMessage: "Your uploaded videos appear here.")
            } label: { sectionTitle("Videos") }
                .buttonStyle(.plain).foregroundStyle(Color.primary)
            if videos.isEmpty {
                emptyShelf("video", title: "No Videos Yet")
            } else {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(videos.prefix(10))) { video in
                            Button {
                                viewer = PhotoViewerRequest(store: store, items: videos, selectedID: video.id,
                                                            sourceFrame: sourceFrames.values[video.id], sourceFrames: sourceFrames,
                                                            previewProvider: nil, sourceImage: sourceFrames.preview(for: video.id))
                            } label: {
                                CloudImage(id: video.id, api: store.api, version: video.status, onPreview: { sourceFrames.remember($0, for: video.id) })
                                    .frame(width: 150, height: 150)
                                    .overlay(alignment: .bottomTrailing) {
                                        Text(video.durationLabel).font(.caption.weight(.semibold)).monospacedDigit()
                                            .foregroundStyle(.white).padding(7)
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                            .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                                            .allowsHitTesting(false)
                                    }.clipShape(RoundedRectangle(cornerRadius: 16))
                                    .contentShape(.interaction, RoundedRectangle(cornerRadius: 16))
                                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { sourceFrames.values[video.id] = $0 }
                            }.buttonStyle(.plain).accessibilityLabel("Video, \(video.durationLabel), \(video.capturedAt.formatted(date: .abbreviated, time: .omitted))")
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.title2.bold()).foregroundStyle(Color.primary)
            Image(systemName: "chevron.right").font(.headline).foregroundStyle(.tertiary)
        }.foregroundStyle(Color.primary)
    }

    private func emptyShelf(_ symbol: String, title: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.title)
            Text(title).font(.subheadline)
        }.foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: 150)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
    }
}

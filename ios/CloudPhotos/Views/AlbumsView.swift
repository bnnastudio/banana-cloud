import SwiftUI

struct AlbumContextActions: ViewModifier {
    let store: LibraryStore
    let album: Album
    @State private var name = ""
    @State private var renaming = false
    @State private var deleting = false
    @State private var leaving = false
    @State private var sharing = false
    func body(content: Content) -> some View {
        content
            .contentShape(.interaction, Rectangle())
            .contextMenu {
                if album.canManage {
                    Button("Rename", systemImage: "pencil") { name = album.name; renaming = true }
                    Button(album.isShared ? "Manage Sharing" : "Share Album", systemImage: "person.badge.plus") { sharing = true }
                    Button("Delete Album", systemImage: "trash", role: .destructive) { deleting = true }
                } else {
                    Button("Leave Album", systemImage: "person.badge.minus", role: .destructive) { leaving = true }
                }
            }
            .sheet(isPresented: $sharing) { AlbumSharingView(store: store, album: album) }
            .alert("Rename Album", isPresented: $renaming) {
                TextField("Album name", text: $name)
                Button("Cancel", role: .cancel) { }
                Button("Save") { perform { try await store.api.perform("/api/albums/\(album.id)", method: "PATCH", json: ["name": name]) } }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .confirmationDialog("Delete Album?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete Album", role: .destructive) { perform { try await store.api.perform("/api/albums/\(album.id)", method: "DELETE") } }
            } message: { Text("Members will lose access to this album. Originals stay in their owners’ libraries.") }
            .confirmationDialog("Leave Album?", isPresented: $leaving, titleVisibility: .visible) {
                Button("Leave Album", role: .destructive) { perform { try await store.leave(album) } }
            } message: { Text("Your contributions will be removed from this album. Your originals remain in your personal library.") }
    }
    private func perform(_ action: @escaping () async throws -> Void) {
        Task { do { try await action(); await store.refresh() } catch { store.error = error.localizedDescription } }
    }
}

struct AlbumsView: View {
    let store: LibraryStore
    var sharedOnly = false
    @State private var showsCreate = false
    @State private var name = ""
    @State private var renaming: Album?
    @State private var deleting: Album?
    @State private var leaving: Album?
    @State private var filter = "all"
    private var albums: [Album] {
        store.albums.filter { sharedOnly || filter == "shared" ? $0.isShared : filter == "mine" ? $0.canManage : true }
    }
    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                if albums.isEmpty {
                    ContentUnavailableView {
                        Label(sharedOnly ? "Shared Albums" : "Your Albums", systemImage: sharedOnly ? "person.2" : "rectangle.stack")
                    } description: {
                        Text(sharedOnly ? "Albums you share or accept an invitation to will appear here." : "Create an album for the moments you want to keep together.")
                    } actions: {
                        Button("New Album") { name = ""; showsCreate = true }.buttonStyle(.borderedProminent)
                    }.padding(.top, 60)
                } else {
                    LazyVStack(spacing: 3) {
                        ForEach(Array(stride(from: 0, to: albums.count, by: 8)), id: \.self) { start in
                            PhotoMosaicGroup(items: Array(albums[start..<min(start + 8, albums.count)]), width: geometry.size.width) { album, size in
                                NavigationLink { AlbumDetailView(store: store, album: album) } label: { albumTile(album, size: size) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        if album.canManage {
                                            Button("Rename", systemImage: "pencil") { name = album.name; renaming = album }
                                            Button("Delete Album", systemImage: "trash", role: .destructive) { deleting = album }
                                        } else {
                                            Button("Leave Album", systemImage: "person.badge.minus", role: .destructive) { leaving = album }
                                        }
                                    }
                            }
                        }
                    }.padding(.vertical, 3)
                }
            }
            .scrollBounceBehavior(.always, axes: .vertical)
            .refreshable { await store.refresh() }
        }
        .navigationTitle(sharedOnly ? "Shared Albums" : "Albums")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack {
                    if !sharedOnly {
                        Menu {
                            Picker("Show", selection: $filter) {
                                Text("All Albums").tag("all")
                                Text("My Albums").tag("mine")
                                Text("Shared Albums").tag("shared")
                            }
                        } label: { Image(systemName: "chevron.down") }.accessibilityLabel("Filter albums")
                    }
                    Button("New Album", systemImage: "plus") { name = ""; showsCreate = true }
                }
            }
        }
        .alert("New Album", isPresented: $showsCreate) {
            TextField("Album name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Create") { Task { await store.createAlbum(name: name) } }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Rename Album", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Album name", text: $name)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Save") {
                guard let album = renaming else { return }
                renaming = nil
                Task {
                    do { try await store.api.perform("/api/albums/\(album.id)", method: "PATCH", json: ["name": name]); await store.refresh() }
                    catch { store.error = error.localizedDescription }
                }
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog("Delete Album?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete Album", role: .destructive) {
                guard let album = deleting else { return }
                deleting = nil
                Task {
                    do { try await store.api.perform("/api/albums/\(album.id)", method: "DELETE"); await store.refresh() }
                    catch { store.error = error.localizedDescription }
                }
            }
        } message: { Text("Members will lose access to this album. Original photos stay in their owners’ libraries.") }
        .confirmationDialog("Leave Album?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }), titleVisibility: .visible) {
            Button("Leave Album", role: .destructive) {
                guard let album = leaving else { return }
                leaving = nil
                Task { do { try await store.leave(album) } catch { store.error = error.localizedDescription } }
            }
        } message: { Text("Your contributions will be removed from this album. Your originals remain in your personal library.") }
    }
    private func albumTile(_ album: Album, size: CGSize) -> some View {
        ZStack(alignment: .bottomLeading) {
            Color(uiColor: .secondarySystemGroupedBackground)
            if let cover = album.coverId {
                CloudImage(id: cover, api: store.api, version: album.coverStatus ?? store.media.first { $0.id == cover }?.status ?? "ready")
            } else {
                Image(systemName: "rectangle.stack").font(.largeTitle).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 3) {
                Text(album.name).font(size.width < 160 ? .caption.weight(.semibold) : .headline).lineLimit(2)
                HStack(spacing: 4) {
                    if album.isShared { Image(systemName: "person.2.fill") }
                    Text(album.count.formatted())
                }.font(.caption2).foregroundStyle(.white.opacity(0.8))
            }.padding(size.width < 160 ? 8 : 13).foregroundStyle(.white)
        }.frame(width: size.width, height: size.height).clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

struct AlbumDetailView: View {
    let store: LibraryStore
    let album: Album
    @State private var photos: [Media] = []
    @State private var columns = 3
    @State private var showsAdd = false
    @State private var loaded = false
    @State private var showsRemove = false
    @State private var showsSharing = false
    @State private var confirmsLeave = false
    @Environment(\.dismiss) private var dismiss
    private var currentAlbum: Album { store.albums.first { $0.id == album.id } ?? album }
    private var removable: [Media] { currentAlbum.canManage ? photos : photos.filter(\.canFavorite) }
    var body: some View {
        MediaGrid(store: store, title: currentAlbum.name, items: photos, columns: $columns, mosaic: true, onRefresh: { await loadPhotos() })
            .overlay { if !loaded { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(.background) } }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if currentAlbum.canAdd { Button("Add Photos", systemImage: "plus") { showsAdd = true } }
                        if !removable.isEmpty { Button("Remove Photos from Album", systemImage: "minus.circle") { showsRemove = true } }
                        if currentAlbum.canManage { Button(currentAlbum.isShared ? "Manage Sharing" : "Share Album", systemImage: "person.badge.plus") { showsSharing = true } }
                        else { Button("Leave Album", systemImage: "person.badge.minus", role: .destructive) { confirmsLeave = true } }
                    } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Album actions")
                }
            }
            .task { await loadPhotos() }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(8))
                    if Task.isCancelled { break }
                    if photos.contains(where: { $0.status == "processing" }) { await loadPhotos() }
                }
            }
            .sheet(isPresented: $showsAdd, onDismiss: { Task { await loadPhotos() } }) {
                let ids = Set(photos.map(\.id))
                AlbumMembershipSheet(store: store, album: currentAlbum, items: store.media.filter { !ids.contains($0.id) }, removing: false)
            }
            .sheet(isPresented: $showsRemove, onDismiss: { Task { await loadPhotos() } }) {
                AlbumMembershipSheet(store: store, album: currentAlbum, items: removable, removing: true)
            }
            .sheet(isPresented: $showsSharing, onDismiss: { Task { await loadPhotos() } }) { AlbumSharingView(store: store, album: currentAlbum) }
            .onChange(of: store.albums) { _, values in
                if loaded && !values.contains(where: { $0.id == album.id }) {
                    photos = []
                    Task { await ImagePipeline.shared.clear(); dismiss() }
                } else if values.first(where: { $0.id == album.id })?.count != photos.count {
                    Task { await loadPhotos() }
                }
            }
            .confirmationDialog("Leave Album?", isPresented: $confirmsLeave, titleVisibility: .visible) {
                Button("Leave Album", role: .destructive) {
                    Task {
                        do { try await store.leave(currentAlbum); dismiss() }
                        catch { store.error = error.localizedDescription }
                    }
                }
            } message: { Text("Your contributions will be withdrawn from this album. Originals stay in your library.") }
    }
    private func loadPhotos() async {
        defer { loaded = true }
        do { photos = try await store.api.allMedia(albumId: album.id) }
        catch { store.error = error.localizedDescription; await ImagePipeline.shared.clear() }
    }
}

private struct AlbumSharingView: View {
    let store: LibraryStore
    let album: Album
    @Environment(\.dismiss) private var dismiss
    @State private var members: [AlbumMember] = []
    @State private var email = ""
    @State private var role = "contributor"
    @State private var busy = false
    @State private var error: String?
    @State private var removing: AlbumMember?
    var body: some View {
        NavigationStack {
            Group {
                if !store.sharedAlbumsEnabled {
                    ContentUnavailableView("Server Update Required", systemImage: "server.rack", description: Text("Install the prepared version 1.2 backend update on your Pi to enable shared albums. Your personal albums continue to work."))
                } else {
                    Form {
                        Section {
                            Text(album.name).font(.headline)
                            Text("Invite an existing Banana Cloud account. Invitations appear in Collections; no email is sent.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Section {
                            TextField("Email address", text: $email).keyboardType(.emailAddress).textContentType(.emailAddress)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Picker("Permission", selection: $role) {
                                Text("Can Add Photos").tag("contributor")
                                Text("View Only").tag("viewer")
                            }
                            Button("Invite Person", systemImage: "person.badge.plus") {
                                perform {
                                    try await store.api.perform("/api/albums/\(album.id)/members", method: "POST", json: ["email": email.trimmingCharacters(in: .whitespacesAndNewlines), "role": role])
                                    email = ""
                                }
                            }.disabled(busy || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        } header: { Text("Invite") } footer: { Text("Photos are visible only after the person accepts. People can add only their own originals; viewing an image does not allow re-sharing it into another album.") }
                        Section("People") {
                            ForEach(members) { member in
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(member.email).font(.subheadline)
                                        Text(member.role == "owner" ? "Owner" : member.status == "invited" ? "Invited" : member.role == "viewer" ? "View Only" : "Can Add Photos")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if member.role != "owner" {
                                        Menu {
                                            Button("View Only") { update(member, role: "viewer") }
                                            Button("Can Add Photos") { update(member, role: "contributor") }
                                            Button("Remove Person", role: .destructive) { removing = member }
                                        } label: { Image(systemName: "ellipsis.circle") }.disabled(busy)
                                    }
                                }
                            }
                        }
                        if let error { Section { Text(error).font(.footnote).foregroundStyle(.red) } }
                    }.disabled(busy)
                }
            }
            .navigationTitle("Share Album").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(busy) } }
            .task { if store.sharedAlbumsEnabled { await loadMembers() } }
            .overlay { if busy { ProgressView().padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) } }
            .confirmationDialog("Remove Person?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                Button("Remove Person", role: .destructive) {
                    guard let member = removing else { return }
                    removing = nil
                    perform { try await store.api.perform("/api/albums/\(album.id)/members/\(member.id)", method: "DELETE") }
                }
            } message: { Text("They will lose access. Their contributions will be withdrawn from this album, while originals remain in their library.") }
        }.interactiveDismissDisabled(busy)
    }
    private func loadMembers() async {
        do { members = try await store.api.fetch("/api/albums/\(album.id)/members") }
        catch { self.error = error.localizedDescription }
    }
    private func perform(_ action: @escaping () async throws -> Void) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await action(); await loadMembers(); await store.refresh() }
            catch { self.error = error.localizedDescription }
        }
    }
    private func update(_ member: AlbumMember, role: String) {
        perform { try await store.api.perform("/api/albums/\(album.id)/members/\(member.id)", method: "PATCH", json: ["role": role]) }
    }
}
struct AlbumPicker: View {
    let store: LibraryStore
    let mediaIDs: [String]
    let onAdded: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var showsCreate = false
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            List {
                Section { Button("New Album", systemImage: "plus") { showsCreate = true } }
                Section("Albums") {
                    ForEach(store.albums.filter(\.canAdd)) { album in
                        Button {
                            busy = true
                            Task {
                                defer { busy = false }
                                do { try await store.add(mediaIDs, to: album); onAdded(); dismiss() }
                                catch { self.error = error.localizedDescription }
                            }
                        } label: {
                            HStack(spacing: 12) {
                                if let cover = album.coverId {
                                    CloudImage(id: cover, api: store.api, version: album.coverStatus ?? "ready").frame(width: 48, height: 48).clipShape(RoundedRectangle(cornerRadius: 6))
                                } else { Image(systemName: "rectangle.stack").frame(width: 48, height: 48).background(.quaternary, in: RoundedRectangle(cornerRadius: 6)) }
                                VStack(alignment: .leading) {
                                    Text(album.name).foregroundStyle(.primary)
                                    Text("\(album.count) items").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                        }.disabled(busy)
                    }
                }
            }
            .navigationTitle("Add to Album").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) } }
            .overlay { if busy { ProgressView().padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) } }
            .alert("New Album", isPresented: $showsCreate) {
                TextField("Album name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Create") { Task { await store.createAlbum(name: name); name = "" } }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .alert("Couldn’t Add Photos", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }
    }
}

private struct AlbumMembershipSheet: View {
    let store: LibraryStore
    let album: Album
    let items: [Media]
    let removing: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                    ForEach(items) { item in
                        Button {
                            if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
                        } label: {
                            Color.clear.aspectRatio(1, contentMode: .fit)
                                .overlay { CloudImage(id: item.id, api: store.api, version: item.status) }
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title2).symbolRenderingMode(.palette).foregroundStyle(.white, .blue).padding(6).shadow(radius: 2)
                                }.clipped()
                        }.buttonStyle(.plain)
                    }
                }
            }
            .overlay { if items.isEmpty { ContentUnavailableView("No Photos to Add", systemImage: "photo") } }
            .navigationTitle(removing ? "Remove from Album" : "Add Photos").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(removing ? "Remove (\(selected.count))" : "Add (\(selected.count))") { save() }.disabled(selected.isEmpty || busy)
                }
            }
            .overlay { if busy { ProgressView().padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16)) } }
            .alert("Couldn’t Update Album", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") { error = nil }
            } message: { Text(error ?? "") }
        }.interactiveDismissDisabled(busy)
    }
    private func save() {
        busy = true
        Task {
            defer { busy = false }
            do {
                if removing {
                    for id in selected { try await store.api.perform("/api/albums/\(album.id)/media/\(id)", method: "DELETE") }
                    await store.refresh()
                } else { try await store.add(Array(selected), to: album) }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

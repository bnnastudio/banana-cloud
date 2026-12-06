import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct FamilyLibraryView: View {
    let personal: LibraryStore
    let family: LibraryStore
    let importer: ImportCoordinator
    let onSettings: () -> Void
    @State private var columns = 3
    @State private var pickingPhotos = false
    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var pickingFiles = false
    @State private var choosingExisting = false
    @State private var collection: String?
    var body: some View {
        Group {
            if !personal.hasLoaded || (personal.isLoading && !personal.familyLibraryEnabled) {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !personal.familyLibraryEnabled {
                ContentUnavailableView("Family Library Needs a Server Update", systemImage: "person.2", description: Text("Install backend 1.9 on your Pi to enable a shared Family library and its separate storage allowance."))
            } else {
                MediaGrid(store: family, title: "Family", items: family.media, columns: $columns,
                          emptyTitle: "Family Library", emptySymbol: "person.2",
                          emptyMessage: family.familyStorage?.quotaBytes == 0 ? "An administrator needs to allocate Family storage. Open the library options, then Family Storage." : "Photos added here are visible to everyone in your family. Family uses its own storage allowance.",
                          importer: importer, isLibrary: true,
                          onImportPhotos: { pickingPhotos = true }, onImportFiles: { pickingFiles = true },
                          onSettings: onSettings, onAddExisting: { choosingExisting = true },
                          onFamilyCollection: { collection = $0 })
            }
        }
        .task(id: personal.familyLibraryEnabled) {
            await family.restoreCache()
            if personal.familyLibraryEnabled { await family.refresh() }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoSelection, maxSelectionCount: 500,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: photoSelection) { _, selected in
            guard !selected.isEmpty else { return }
            photoSelection = []
            Task { await importer.importPhotos(selected, store: personal, shareWithFamily: true) }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await importer.importFiles(urls, store: personal, shareWithFamily: true) }
            case .failure(let error): family.error = error.localizedDescription
            }
        }
        .sheet(isPresented: $choosingExisting) {
            FamilyPersonalPicker(personal: personal, family: family) { items in
                choosingExisting = false
                Task { await importer.copyToFamily(items) }
            }
        }
        .sheet(isPresented: Binding(get: { collection != nil }, set: { if !$0 { collection = nil } })) {
            NavigationStack {
                Group {
                    switch collection {
                    case "favorites": MediaGrid(store: family, title: "Family Favourites", items: family.favorites, columns: $columns, emptyTitle: "No Favourites Yet", emptySymbol: "heart")
                    case "places": PlacesView(store: family)
                    case "trash": RecentlyDeletedView(store: family)
                    default: FamilyStorageEditor(api: family.api, canEdit: personal.stats?.isAdmin == true, onSave: { await family.refresh(silently: true); await personal.refresh(silently: true) })
                    }
                }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { collection = nil } } }
            }
        }
        .alert("Couldn’t Complete Request", isPresented: Binding(get: { family.error != nil && !PhotoPresentationActivity.shared.active }, set: { if !$0 { family.error = nil } })) {
            Button("OK") { family.error = nil }
        } message: { Text(family.error ?? "") }
    }
}

private struct FamilyPersonalPicker: View {
    let personal: LibraryStore
    let family: LibraryStore
    let onAdd: ([Media]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    private var available: [Media] {
        let hashes = Set(family.media.map(\.sha256))
        return personal.media.filter { $0.isOwned && !hashes.contains($0.sha256) }.sorted { $0.capturedAt > $1.capturedAt }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                    ForEach(available) { item in
                        Button {
                            if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
                        } label: {
                            CloudImage(id: item.id, api: personal.api, version: item.status)
                                .aspectRatio(1, contentMode: .fit).clipped()
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(.white, .blue).font(.title3).padding(6).shadow(radius: 2)
                                }
                        }.buttonStyle(.plain)
                    }
                }
            }
            .overlay { if available.isEmpty { ContentUnavailableView("No More Photos to Add", systemImage: "photo.on.rectangle", description: Text("Your personal photos are already in Family, or your personal library is empty.")) } }
            .navigationTitle("Add to Family").navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Text("Adds an independent copy using the Family allowance. Your personal original stays in your library.")
                    .font(.footnote).foregroundStyle(.secondary).padding(16).background(.regularMaterial)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add \(selected.count)") { onAdd(available.filter { selected.contains($0.id) }) }.disabled(selected.isEmpty)
                }
            }
            .task { await personal.refresh(silently: true); await family.refresh(silently: true) }
        }
    }
}

struct FamilyStorageEditor: View {
    let api: APIClient
    let canEdit: Bool
    var onSave: (() async -> Void)? = nil
    @State private var storage: FamilyLibraryStorage?
    @State private var quota = ""
    @State private var busy = false
    @State private var error: String?
    private var quotaBytes: Int64? {
        guard let value = Double(quota.replacingOccurrences(of: ",", with: ".")), value.isFinite, value >= 0, value <= 1_000_000 else { return nil }
        return Int64(value * 1_000_000_000)
    }
    var body: some View {
        Form {
            if let storage {
                Section {
                    LabeledContent("Allowance", value: storageSize(storage.quotaBytes))
                    LabeledContent("Used", value: storageSize(storage.usedBytes))
                    LabeledContent("Available", value: storageSize(storage.remainingBytes))
                    if storage.reservedBytes > 0 { LabeledContent("Uploading", value: storageSize(storage.reservedBytes)) }
                    if storage.trashBytes > 0 { LabeledContent("Recently Deleted", value: storageSize(storage.trashBytes)) }
                    ProgressView(value: Double(min(storage.usedBytes + storage.reservedBytes, storage.quotaBytes)), total: Double(max(1, storage.quotaBytes)))
                } header: { Text("Family Library") } footer: {
                    Text("This allowance is separate from personal libraries and Files. Every family member can add and view Family photos. Duplicates already in Family use no additional allowance.")
                }
                if canEdit {
                    Section {
                        TextField("Allowance in GB", text: $quota).keyboardType(.decimalPad)
                        Button("Save Allowance") {
                            guard let bytes = quotaBytes else { return }
                            busy = true
                            Task {
                                defer { busy = false }
                                do {
                                    self.storage = try await api.fetch("/api/family/library/storage", method: "PATCH", json: ["quota_bytes": bytes])
                                    await onSave?()
                                } catch { self.error = error.localizedDescription }
                            }
                        }.disabled(busy || quotaBytes == nil)
                    } header: { Text("Administrator Allocation (GB)") } footer: { Text("A new Family library starts at 0 GB until an administrator allocates space. Existing personal allowances are unchanged.") }
                } else { Text("An administrator can change the Family allowance in Manage Family.").font(.footnote).foregroundStyle(.secondary) }
            } else { ProgressView() }
        }
        .disabled(busy)
        .navigationTitle("Family Storage").navigationBarTitleDisplayMode(.inline)
        .task {
            do { let value: FamilyLibraryStorage = try await api.fetch("/api/family/library/storage"); storage = value; quota = String(format: "%g", Double(value.quotaBytes) / 1_000_000_000) }
            catch { self.error = error.localizedDescription }
        }
        .alert("Couldn’t Complete Request", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}

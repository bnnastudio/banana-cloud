import SwiftUI
import Observation
import UniformTypeIdentifiers
import QuickLook

@MainActor @Observable
private final class FileBrowserModel {
    let api: APIClient
    let parentID: String?
    var entries: [CloudFile] = []
    var loading = false
    var loaded = false
    var lastListingStarted: Date?
    var error: String?
    init(api: APIClient, parentID: String?) { self.api = api; self.parentID = parentID }
    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let started = Date()
        do { entries = try await api.allFiles(parentID: parentID); lastListingStarted = started; loaded = true }
        catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }
}

struct FilesView: View {
    let store: LibraryStore
    let importer: ImportCoordinator
    let folder: CloudFile?
    var onSettings: (() -> Void)?
    @State private var model: FileBrowserModel
    @State private var picking = false
    @State private var creatingFolder = false
    @State private var newName = ""
    @State private var renaming: CloudFile?
    @State private var moving: CloudFile?
    @State private var deleting: CloudFile?
    @State private var pendingAction: PendingImport?
    @State private var openingID: String?
    @State private var preview: LocalFilePreview?
    @State private var saving = false

    init(store: LibraryStore, importer: ImportCoordinator, folder: CloudFile? = nil, onSettings: (() -> Void)? = nil) {
        self.store = store; self.importer = importer; self.folder = folder; self.onSettings = onSettings
        _model = State(initialValue: FileBrowserModel(api: store.api, parentID: folder?.id))
    }
    private var waiting: [PendingImport] {
        importer.pending.filter { $0.isDocument && !$0.isComplete && $0.folderID == folder?.id }
    }
    private var entries: [CloudFile] {
        let ids = Set(model.entries.map(\.id))
        let receipts = importer.pending.compactMap(\.uploadedFile).filter { $0.parentId == folder?.id && !ids.contains($0.id) }
        return (model.entries + receipts).sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
    var body: some View {
        Group {
            if !store.hasLoaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !store.filesEnabled {
                ContentUnavailableView("Server Update Required", systemImage: "externaldrive", description: Text("Install the prepared version 1.3 backend update to use Files, folders and family storage allowances."))
            } else {
                browser
            }
        }
        .navigationTitle(folder?.name ?? "Files")
        .navigationBarTitleDisplayMode(folder == nil ? .large : .inline)
        .toolbar {
            if store.filesEnabled {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("New Folder", systemImage: "folder.badge.plus") { newName = ""; creatingFolder = true }
                        Button("Upload Files", systemImage: "arrow.up.doc") { picking = true }
                    } label: { Image(systemName: "plus") }.disabled(importer.isPreparing || saving)
                }
            }
            if let onSettings {
                if store.filesEnabled {
                    if #available(iOS 26, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onSettings) { Image(systemName: "person.crop.circle") }.accessibilityLabel("Settings")
                }
            }
        }
        .task(id: store.filesEnabled) {
            guard store.filesEnabled else { return }
            await importer.recover()
            await refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                if importer.pending.contains(where: { $0.isDocument && $0.folderID == folder?.id }) { await refresh() }
            }
        }
        .onChange(of: importer.revision) { _, _ in
            guard store.filesEnabled else { return }
            Task { await refresh() }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await importer.importDocuments(urls, folderID: folder?.id) }
            case .failure(let error): model.error = error.localizedDescription
            }
        }
        .alert("New Folder", isPresented: $creatingFolder) {
            TextField("Name", text: $newName)
            Button("Create") { Task { await createFolder() } }.disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { }
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Save") { if let item = renaming { Task { await rename(item) } } }
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Delete \(deleting?.name ?? "item")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            if let item = deleting { Button("Delete", role: .destructive) { Task { await remove(item) } } }
        } message: { Text("This permanently deletes this item from Files. Folders must be empty. Photos in your Library are separate.") }
        .confirmationDialog(pendingAction?.filename ?? "Upload", isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }), titleVisibility: .visible) {
            if let item = pendingAction {
                if item.phase == .failed { Button("Retry Upload") { Task { await importer.retry(item.id) } } }
                if item.phase != .preparing {
                    Button("Remove from Queue", role: .destructive) {
                        Task { do { try await importer.discard(item) } catch { model.error = error.localizedDescription } }
                    }
                }
            }
        } message: { Text(pendingAction?.error ?? "Uploads continue after preparation when you switch apps or lock your iPhone.") }
        .sheet(item: $moving) { item in
            NavigationStack {
                FolderDestinationView(api: store.api, moving: item, parentID: nil, title: "Move to…", onCancel: { moving = nil }) { destination in
                    do {
                        var json: [String: Any] = ["move": true]
                        json["parent_id"] = destination.map { $0 as Any } ?? NSNull()
                        try await store.api.perform("/api/files/\(item.id)", method: "PATCH", json: json)
                        importer.acknowledgeFiles([item])
                        moving = nil
                        await refresh()
                    } catch { model.error = error.localizedDescription; moving = nil }
                }
            }
        }
        .fullScreenCover(item: $preview, onDismiss: clearPreview) { item in
            FullScreenFilePreview(url: item.url)
        }
        .alert("Couldn’t Complete Request", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private var browser: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if folder == nil, let stats = store.stats, let quota = stats.quotaBytes {
                    VStack(alignment: .leading, spacing: 8) {
                        let used = stats.usedBytes ?? stats.bytes
                        HStack {
                            Text("Your Storage").font(.subheadline.weight(.semibold))
                            Spacer()
                            Text("\(storageSize(used)) of \(storageSize(quota))").font(.caption).foregroundStyle(.secondary)
                        }
                        ProgressView(value: Double(min(used + (stats.reservedBytes ?? 0), quota)), total: Double(max(1, quota)))
                            .tint(used >= quota ? .orange : .blue)
                        if let reserved = stats.reservedBytes, reserved > 0 {
                            Text("\(storageSize(reserved)) reserved for uploads").font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(16).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 3), alignment: .leading, spacing: 24) {
                    ForEach(entries) { item in
                        Group {
                            if item.isFolder {
                                NavigationLink { FilesView(store: store, importer: importer, folder: item, onSettings: onSettings) } label: { fileTile(item) }
                            } else {
                                Button { Task { await open(item) } } label: { fileTile(item) }.disabled(openingID != nil)
                            }
                        }.buttonStyle(.plain).contextMenu { actions(item) }
                    }
                    ForEach(waiting) { item in
                        Button { pendingAction = item } label: {
                            VStack(spacing: 8) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: .secondarySystemGroupedBackground))
                                    VStack(spacing: 10) {
                                        if item.phase == .failed { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).font(.title2) }
                                        else if item.phase == .paused { Image(systemName: "pause.circle").foregroundStyle(.secondary).font(.title2) }
                                        else { ProgressView() }
                                        if item.phase == .uploading { ProgressView(value: item.progress).padding(.horizontal, 12) }
                                    }
                                }.aspectRatio(1, contentMode: .fit)
                                Text(item.filename).font(.system(size: 13, weight: .medium)).lineLimit(2).multilineTextAlignment(.center)
                                Text(item.phase.label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .overlay {
            if model.loading && !model.loaded { ProgressView() }
            else if model.loaded && entries.isEmpty && waiting.isEmpty {
                ContentUnavailableView { Label("No Files", systemImage: "folder") } description: { Text("Create a folder or upload files to your cloud.") }
                    actions: { Button("Upload Files") { picking = true }.buttonStyle(.borderedProminent).disabled(importer.isPreparing) }
            }
        }
        .refreshable { await refresh() }
    }
    private func fileTile(_ item: CloudFile) -> some View {
        VStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: .secondarySystemGroupedBackground))
                FileGridPreview(file: item, api: store.api)
                if openingID == item.id { ProgressView().padding(12).background(.regularMaterial, in: Circle()) }
            }
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .topTrailing) {
                if let tag = item.color.flatMap(FileColorTag.init(rawValue:)) {
                    Circle().fill(tag.color).frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2)).padding(8)
                        .accessibilityLabel("\(tag.title) tag")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            Text(item.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.primary)
                .lineLimit(2).multilineTextAlignment(.center).frame(maxWidth: .infinity)
            if item.isFolder {
                if let count = item.childCount { Text("\(count) \(count == 1 ? "item" : "items")").font(.caption2).foregroundStyle(.secondary) }
            } else { Text(item.sizeLabel).font(.caption2).foregroundStyle(.secondary) }
        }.contentShape(.interaction, Rectangle())
    }
    @ViewBuilder private func actions(_ item: CloudFile) -> some View {
        if !item.isFolder { Button("Open / Save a Copy", systemImage: "arrow.down.doc") { Task { await open(item) } } }
        Button("Rename", systemImage: "pencil") { newName = item.name; renaming = item }
        Button("Move", systemImage: "folder") { moving = item }
        if store.fileColorsEnabled {
            Menu("Color", systemImage: "circle.fill") {
                ForEach(FileColorTag.allCases) { tag in
                    Button { Task { await setColor(tag.rawValue, for: item) } } label: {
                        Label(tag.title, systemImage: item.color == tag.rawValue ? "checkmark.circle.fill" : "circle.fill").tint(tag.color)
                    }
                }
                Button("Remove Color", systemImage: "circle") { Task { await setColor(nil, for: item) } }
            }
        }
        Button("Delete", systemImage: "trash", role: .destructive) { deleting = item }
    }
    private func setColor(_ color: String?, for item: CloudFile) async {
        do {
            let json: [String: Any] = ["set_color": true, "color": color.map { $0 as Any } ?? NSNull()]
            let _: CloudFile = try await store.api.fetch("/api/files/\(item.id)", method: "PATCH", json: json)
            await refresh()
        } catch { model.error = error.localizedDescription }
    }
    private func refresh() async {
        await model.refresh()
        importer.acknowledgeFiles(model.entries, parentID: folder?.id, listedAfter: model.lastListingStarted)
        await store.refresh(silently: true)
    }
    private func createFolder() async {
        saving = true
        defer { saving = false }
        do {
            var json: [String: Any] = ["name": newName]
            if let id = folder?.id { json["parent_id"] = id }
            let _: CloudFile = try await store.api.fetch("/api/files/folders", method: "POST", json: json)
            await refresh()
        } catch { model.error = error.localizedDescription }
    }
    private func rename(_ item: CloudFile) async {
        do {
            try await store.api.perform("/api/files/\(item.id)", method: "PATCH", json: ["name": newName])
            importer.acknowledgeFiles([item])
            await refresh()
        }
        catch { model.error = error.localizedDescription }
        renaming = nil
    }
    private func remove(_ item: CloudFile) async {
        do {
            try await store.api.perform("/api/files/\(item.id)", method: "DELETE")
            importer.acknowledgeFiles([item])
            await refresh()
        }
        catch { model.error = error.localizedDescription }
        deleting = nil
    }
    private func open(_ item: CloudFile) async {
        guard openingID == nil else { return }
        openingID = item.id
        defer { openingID = nil }
        do {
            let url = try await store.api.downloadFile(item)
            previousPreviewURL = url
            preview = LocalFilePreview(url: url)
        }
        catch { model.error = error.localizedDescription }
    }
    @State private var previousPreviewURL: URL?
    private func clearPreview() {
        if let url = previousPreviewURL { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        previousPreviewURL = nil
    }
}

private struct LocalFilePreview: Identifiable {
    let id = UUID()
    let url: URL
}
private struct FullScreenFilePreview: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var sharing = false
    var body: some View {
        NavigationStack {
            QuickLookFile(url: url)
                .navigationTitle(url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { sharing = true } label: { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("Share file")
                    }
                }
        }
        .sheet(isPresented: $sharing) { FileShareSheet(url: url) }
    }
}
private struct FileShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) { }
}
private struct QuickLookFile: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController(); controller.dataSource = context.coordinator; return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) { }
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { url as NSURL }
    }
}

private struct FolderDestinationView: View {
    let api: APIClient
    let moving: CloudFile
    let parentID: String?
    let title: String
    let onCancel: () -> Void
    let onMove: (String?) async -> Void
    @State private var folders: [CloudFile] = []
    @State private var loading = true
    @State private var saving = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        List {
            Section {
                Button("Move Here", systemImage: "folder.badge.plus") {
                    saving = true
                    Task { await onMove(parentID); saving = false }
                }.disabled(saving || parentID == moving.parentId)
            }
            Section {
                ForEach(folders) { folder in
                    NavigationLink {
                        FolderDestinationView(api: api, moving: moving, parentID: folder.id, title: folder.name, onCancel: onCancel, onMove: onMove)
                    } label: { Label(folder.name, systemImage: "folder.fill") }
                }
            }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.red) } }
        }
        .disabled(saving)
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .overlay { if loading || saving { ProgressView() } }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel).disabled(saving) } }
        .task {
            defer { loading = false }
            do { folders = try await api.allFiles(parentID: parentID).filter { $0.isFolder && $0.id != moving.id } }
            catch { self.error = error.localizedDescription }
        }
    }
}

func storageSize(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

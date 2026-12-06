import SwiftUI

struct MediaGrid: View {
    let store: LibraryStore
    let title: String
    let items: [Media]
    @Binding var columns: Int
    var emptyTitle = "No Photos Yet"
    var emptySymbol = "photo.on.rectangle"
    var emptyMessage = "Add photos to this album to see them here."
    var importer: ImportCoordinator? = nil
    var isLibrary = false
    var onImportPhotos: (() -> Void)? = nil
    var onImportFiles: (() -> Void)? = nil
    var onSettings: (() -> Void)? = nil
    var onAddExisting: (() -> Void)? = nil
    var onFamilyCollection: ((String) -> Void)? = nil
    var mosaic = false
    var onRefresh: (() async -> Void)? = nil
    @State private var viewer: PhotoViewerRequest?
    @State private var sourceFrames = PhotoSourceFrames()
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var showsAlbumPicker = false
    @State private var trashIDs: [String] = []
    @State private var confirmsTrash = false
    @State private var deleting = false
    @State private var pendingAction: PendingImport?

    private var orderedItems: [Media] {
        items.sorted { $0.capturedAt == $1.capturedAt ? $0.id < $1.id : $0.capturedAt < $1.capturedAt }
    }
    private var waiting: [PendingImport] { isLibrary ? (importer?.placeholders ?? []).filter { $0.shareWithFamily == (store.scope == .family) } : [] }
    private var hasContent: Bool { !orderedItems.isEmpty || !waiting.isEmpty }
    private var months: [(date: Date, items: [Media])] {
        Dictionary(grouping: orderedItems) { Calendar.current.dateInterval(of: .month, for: $0.capturedAt)?.start ?? $0.capturedAt }
            .map { (date: $0.key, items: $0.value) }.sorted { $0.date < $1.date }
    }

    var body: some View {
        GeometryReader { geometry in
            let gap: CGFloat = 1.5
            let width = max(1, (geometry.size.width - gap * CGFloat(columns - 1)) / CGFloat(columns))
            ScrollViewReader { reader in
                ScrollView {
                    if hasContent {
                        if mosaic && !selecting {
                            LazyVStack(spacing: 3) {
                                ForEach(Array(stride(from: 0, to: orderedItems.count, by: 8)), id: \.self) { start in
                                    PhotoMosaicGroup(items: Array(orderedItems[start..<min(start + 8, orderedItems.count)]), width: geometry.size.width) { item, size in
                                        photoButton(item, size: size).clipShape(RoundedRectangle(cornerRadius: 3))
                                    }
                                }
                            }
                        } else if columns >= 5 {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(months, id: \.date) { month in
                                    Text(month.date.formatted(.dateTime.month(.wide).year()))
                                        .font(.title3.weight(.semibold)).padding(.horizontal, 14).padding(.top, 20).padding(.bottom, 10)
                                    photoGrid(month.items, side: width, gap: gap)
                                }
                            }
                        } else {
                            photoGrid(orderedItems, side: width, gap: gap)
                        }
                        if !waiting.isEmpty {
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(width), spacing: gap), count: columns), spacing: gap) {
                                ForEach(waiting) { item in
                                    Button { pendingAction = item } label: { PendingTile(item: item).frame(width: width, height: width) }
                                        .buttonStyle(.plain).id(item.id)
                                }
                            }.padding(.top, gap)
                        }
                        libraryFooter
                        Color.clear.frame(height: 1).id("latest")
                    } else {
                        emptyState.frame(minHeight: max(250, geometry.size.height - 180))
                    }
                }
                .contentMargins(.top, isLibrary ? 104 : 0, for: .scrollContent)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
                .scrollBounceBehavior(.always, axes: .vertical)
                .refreshable {
                    await store.refresh()
                    await onRefresh?()
                    syncUploads()
                }
                .onChange(of: importer?.batchID) { _, _ in
                    withAnimation(.smooth) { reader.scrollTo("latest", anchor: .bottom) }
                }
            }
            .overlay(alignment: .top) { if isLibrary { libraryHeader } }
        }
        .background(Color(uiColor: .systemBackground))
        .navigationTitle(isLibrary ? "" : title)
        .toolbar(isLibrary ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            if !isLibrary {
                ToolbarItem(placement: .topBarTrailing) {
                    if !items.isEmpty {
                        Button(selecting ? "Done" : "Select") { toggleSelection() }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting { selectionActions }
        }
        .background(PhotoViewerPresenter(request: $viewer))
        .onChange(of: items.map(\.id)) { _, ids in
            selected.formIntersection(ids)
            if let viewer, !ids.contains(viewer.selectedID) { self.viewer = nil }
        }
        .confirmationDialog("Delete from Cloud?", isPresented: $confirmsTrash, titleVisibility: .visible) {
            Button("Delete \(trashIDs.count) \(trashIDs.count == 1 ? "Item" : "Items")", role: .destructive) {
                deleting = true
                Task {
                    defer { deleting = false }
                    do {
                        try await store.trash(trashIDs)
                        selected.subtract(trashIDs)
                        if let onRefresh { await onRefresh() }
                    } catch { store.error = error.localizedDescription }
                }
            }
        } message: { Text(store.scope == .family ? "These Family copies will move to Family Recently Deleted for 30 days. Personal-library originals and copies in iPhone Photos are unaffected." : "Items will be removed from your library and shared albums. Restore them from Recently Deleted for 30 days. Copies in iPhone Photos stay on your iPhone.") }
        .sheet(isPresented: $showsAlbumPicker) {
            AlbumPicker(store: store, mediaIDs: Array(selected)) {
                selecting = false
                selected.removeAll()
            }
        }
        .confirmationDialog(pendingAction?.filename ?? "Upload", isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }), titleVisibility: .visible) {
            if let item = pendingAction {
                if item.phase == .failed {
                    Button("Retry Upload") { Task { await importer?.retry(item.id) } }
                }
                if item.phase != .preparing {
                    Button("Remove from Queue", role: .destructive) {
                        Task {
                            do { try await importer?.discard(item) }
                            catch { store.error = error.localizedDescription }
                        }
                    }
                }
            }
        } message: { Text(pendingAction?.error ?? "This item will appear here when its upload finishes. You can keep browsing.") }
    }

    private var selectionActions: some View {
        let cannotAdd = selected.isEmpty || orderedItems.contains { selected.contains($0.id) && !$0.canAddToAlbum }
        let cannotRemove = selected.isEmpty || orderedItems.contains { selected.contains($0.id) && !store.canRemove($0) }
        return HStack(spacing: 12) {
            Text("\(selected.count) Selected").font(.subheadline.weight(.medium))
                .padding(.horizontal, 18).frame(height: 48).photosGlass(Capsule())
            Spacer(minLength: 0)
            if store.scope == .personal { Button { showsAlbumPicker = true } label: {
                Image(systemName: "rectangle.stack.badge.plus").frame(width: 48, height: 48).photosGlass(Circle(), interactive: true)
            }.disabled(cannotAdd || deleting).accessibilityLabel("Add selected items to album") }
            if store.mediaTrashEnabled {
                Button(role: .destructive) { trashIDs = Array(selected); confirmsTrash = true } label: {
                    Group { if deleting { ProgressView() } else { Image(systemName: "trash") } }
                        .frame(width: 48, height: 48).photosGlass(Circle(), interactive: true)
                }.disabled(cannotRemove || deleting).accessibilityLabel("Delete selected items from cloud")
            }
        }
        .buttonStyle(.plain).font(.system(size: 21)).foregroundStyle(Color.primary)
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private var libraryHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 34, weight: .bold)).tracking(-0.9).lineLimit(1).minimumScaleFactor(0.8)
                Text("\((items.count + waiting.count).formatted()) Items").font(.subheadline.weight(.semibold)).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                Button("Photo Library", systemImage: "photo.on.rectangle", action: { onImportPhotos?() })
                Button("Choose Files", systemImage: "folder", action: { onImportFiles?() })
                if let onAddExisting { Button("Add from Personal Library", systemImage: "photo.badge.plus", action: onAddExisting) }
            } label: {
                Image(systemName: "plus").font(.system(size: 21, weight: .medium)).frame(width: 44, height: 44)
                    .photosGlass(Circle())
            }.disabled(importer?.isPreparing == true).accessibilityLabel("Import photos and videos")
            Menu {
                Picker("Grid Size", selection: $columns) {
                    Text("Large").tag(1)
                    Text("Medium").tag(3)
                    Text("Small").tag(5)
                }
                if let importer, importer.failureCount > 0 {
                    Button("Retry Uploads", systemImage: "arrow.clockwise") { Task { await importer.retry() } }
                }
                Button("Settings", systemImage: "person.crop.circle", action: { onSettings?() })
                if let onFamilyCollection {
                    Button("Favourites", systemImage: "heart") { onFamilyCollection("favorites") }
                    Button("Places", systemImage: "map") { onFamilyCollection("places") }
                    Button("Recently Deleted", systemImage: "trash") { onFamilyCollection("trash") }
                    Button("Family Storage", systemImage: "externaldrive") { onFamilyCollection("storage") }
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease").font(.system(size: 19, weight: .medium)).frame(width: 44, height: 44)
                    .photosGlass(Circle())
            }.accessibilityLabel("Library options")
            Button(selecting ? "Done" : "Select") { toggleSelection() }
                .font(.subheadline.weight(.semibold)).padding(.horizontal, 16).frame(height: 44).photosGlass(Capsule())
                .disabled(items.isEmpty)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 18)
        .background {
            LinearGradient(colors: [Color(uiColor: .systemBackground).opacity(0.92), Color(uiColor: .systemBackground).opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
                .padding(.top, -70).allowsHitTesting(false)
        }
    }

    @ViewBuilder private var emptyState: some View {
        if store.isLoading && !store.hasLoaded {
            ProgressView("Connecting to your library…")
        } else {
            ContentUnavailableView {
                Label(emptyTitle, systemImage: emptySymbol)
            } description: { Text(emptyMessage) } actions: {
                if isLibrary {
                    Button("Add Photos", systemImage: "plus") { onImportPhotos?() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var libraryFooter: some View {
        VStack(spacing: 5) {
            if let importer, importer.isPreparing {
                Label("Preparing selected items…", systemImage: "circle.dotted").foregroundStyle(.secondary)
            } else if let importer, importer.activeCount > 0 {
                Label("\(importer.activeCount) Uploading", systemImage: "arrow.up.circle").foregroundStyle(.secondary)
            } else if let importer, importer.failureCount > 0 {
                Label("\(importer.failureCount) Need Attention", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            } else if store.hasProcessing {
                Label("Preparing previews…", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
            } else {
                Label("Updated", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
        }
        .font(.caption).padding(.vertical, 24).frame(maxWidth: .infinity)
    }

    private func tile(_ item: Media, size: CGSize) -> some View {
        CloudImage(id: item.id, api: store.api, version: item.status, fallbackURL: importer?.preview(for: item.id),
                   onPreview: { sourceFrames.remember($0, for: item.id) })
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .bottom) {
                if item.favorite || item.isVideo {
                    HStack {
                        if item.favorite { Image(systemName: "heart.fill") }
                        Spacer(minLength: 0)
                        if item.isVideo { Text(item.durationLabel).monospacedDigit() }
                    }
                    .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                    .padding(5).background(LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom))
                }
            }
            .clipped()
            .contentShape(.interaction, Rectangle())
            .accessibilityLabel("\(item.isVideo ? "Video" : "Photo"), \(item.capturedAt.formatted(date: .abbreviated, time: .omitted))\(item.favorite ? ", favourite" : "")")
    }
    private func photoGrid(_ values: [Media], side: CGFloat, gap: CGFloat) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: gap), count: columns), spacing: gap) {
            ForEach(values) { item in photoButton(item, size: CGSize(width: side, height: side)) }
        }.frame(maxWidth: .infinity)
    }
    private func photoButton(_ item: Media, size: CGSize) -> some View {
        Button {
            if selecting { toggle(item.id) }
            else {
                viewer = PhotoViewerRequest(store: store, items: orderedItems, selectedID: item.id,
                                            sourceFrame: sourceFrames.values[item.id], sourceFrames: sourceFrames,
                                            previewProvider: { importer?.preview(for: $0) }, sourceImage: sourceFrames.preview(for: item.id))
            }
        } label: {
            // A cropped aspect-fill image can extend beyond its visible tile.
            // Constrain the label's hit area so an adjacent row cannot win a tap.
            tile(item, size: size)
                .overlay(alignment: .bottomTrailing) { if selecting { selectionBadge(item.id) } }
                .frame(width: size.width, height: size.height)
                .contentShape(.interaction, Rectangle())
        }
        .buttonStyle(.plain).id(item.id)
        .contextMenu {
            if item.canFavorite {
                Button(item.favorite ? "Remove from Favourites" : "Favourite", systemImage: item.favorite ? "heart.slash" : "heart") { Task { await store.toggleFavorite(item) } }
            }
            if store.mediaTrashEnabled && store.canRemove(item) {
                    Button("Delete from Cloud", systemImage: "trash", role: .destructive) {
                        trashIDs = [item.id]; confirmsTrash = true
                    }.disabled(deleting)
            }
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { sourceFrames.values[item.id] = $0 }
    }
    private func selectionBadge(_ id: String) -> some View {
        Image(systemName: selected.contains(id) ? "checkmark.circle.fill" : "circle")
            .symbolRenderingMode(.palette).foregroundStyle(.white, .blue)
            .font(.title3).padding(6).shadow(radius: 2)
    }
    private func toggle(_ id: String) { if selected.contains(id) { selected.remove(id) } else { selected.insert(id) } }
    private func toggleSelection() { selecting.toggle(); selected.removeAll() }
    private func syncUploads() {
        guard let importer else { return }
        store.absorbUploads(importer.completedMedia)
        importer.acknowledge(store.media)
    }
}

private struct PendingTile: View {
    let item: PendingImport
    var body: some View {
        ZStack {
            Color(uiColor: .tertiarySystemFill)
            VStack(spacing: 9) {
                if item.phase == .failed {
                    Image(systemName: "exclamationmark.arrow.circlepath").font(.title2).foregroundStyle(.secondary)
                } else if item.phase == .paused {
                    Image(systemName: "pause.circle").font(.title2).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.regular)
                }
                if item.phase == .uploading && item.progress > 0 {
                    Text(item.progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.filename), \(item.phase.label)")
        .accessibilityHint(item.phase == .failed ? "Tap to retry or remove." : "You can keep browsing while this uploads.")
    }
}

extension View {
    @ViewBuilder func photosGlass<S: Shape>(_ shape: S, interactive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.stroke(.primary.opacity(0.08), lineWidth: 0.5))
        }
    }
}

/// Repeating editorial mosaic; the incomplete last group is packed without holes.
struct PhotoMosaicGroup<Item: Identifiable, Tile: View>: View {
    let items: [Item]
    let width: CGFloat
    @ViewBuilder let tile: (Item, CGSize) -> Tile
    private var frames: [CGRect] {
        let gap: CGFloat = 3
        let side = (width - 2 * gap) / 3
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: x * (side + gap), y: y * (side + gap), width: w * side + (w - 1) * gap, height: h * side + (h - 1) * gap)
        }
        switch items.count {
        case 0: return []
        case 1: return [CGRect(x: 0, y: 0, width: width, height: width * 0.72)]
        case 2:
            let half = (width - gap) / 2
            return [CGRect(x: 0, y: 0, width: half, height: half * 1.15), CGRect(x: half + gap, y: 0, width: half, height: half * 1.15)]
        case 3: return [rect(0, 0, 1, 1), rect(1, 0, 1, 1), rect(2, 0, 1, 1)]
        case 4:
            let half = (width - gap) / 2
            return (0..<4).map { CGRect(x: CGFloat($0 % 2) * (half + gap), y: CGFloat($0 / 2) * (half + gap), width: half, height: half) }
        case 5: return [rect(0, 0, 1, 1), rect(1, 0, 1, 1), rect(2, 0, 1, 1), rect(0, 1, 2, 2), rect(2, 1, 1, 2)]
        case 6: return [rect(0, 0, 1, 1), rect(1, 0, 1, 1), rect(2, 0, 1, 1), rect(0, 1, 2, 2), rect(2, 1, 1, 1), rect(2, 2, 1, 1)]
        case 7: return [rect(0, 0, 1, 1), rect(1, 0, 1, 1), rect(2, 0, 1, 1), rect(0, 1, 2, 2), rect(2, 1, 1, 1), rect(2, 2, 1, 2), rect(0, 3, 2, 1)]
        default: return [rect(0, 0, 1, 1), rect(1, 0, 1, 1), rect(2, 0, 1, 1), rect(0, 1, 2, 2), rect(2, 1, 1, 1), rect(2, 2, 1, 2), rect(0, 3, 1, 1), rect(1, 3, 1, 1)]
        }
    }
    var body: some View {
        let frames = frames
        ZStack(alignment: .topLeading) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let frame = frames[index]
                tile(item, frame.size).frame(width: frame.width, height: frame.height).clipped()
                    .contentShape(.interaction, Rectangle())
                    .offset(x: frame.minX, y: frame.minY)
            }
        }.frame(width: width, height: frames.map(\.maxY).max() ?? 0, alignment: .topLeading)
    }
}

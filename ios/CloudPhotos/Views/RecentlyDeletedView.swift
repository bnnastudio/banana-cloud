import SwiftUI

struct RecentlyDeletedView: View {
    let store: LibraryStore
    @State private var items: [TrashedMedia] = []
    @State private var selected = Set<String>()
    @State private var loading = true
    @State private var busy = false
    @State private var error: String?
    @State private var purgeIDs: [String] = []
    @State private var confirmsPurge = false

    var body: some View {
        List(selection: $selected) {
            Section {
                Text("Photos and videos stay here for 30 days, then are permanently deleted from this library. They continue to use this library’s allowance. Copies in other libraries and iPhone Photos are unaffected.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                ForEach(items) { item in
                    HStack(spacing: 12) {
                        TrashThumbnail(item: item, api: store.api).frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 7))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.media.filename).font(.subheadline).lineLimit(1)
                            Text("\(daysRemaining(item)) days remaining · \(item.media.sizeLabel)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tag(item.id)
                    .swipeActions(edge: .leading) {
                        Button("Restore", systemImage: "arrow.uturn.backward") { restore([item.id]) }.tint(.blue)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("Delete", systemImage: "trash", role: .destructive) { askToPurge([item.id]) }
                    }
                    .contextMenu {
                        Button("Restore", systemImage: "arrow.uturn.backward") { restore([item.id]) }
                        Button("Delete Permanently", systemImage: "trash", role: .destructive) { askToPurge([item.id]) }
                    }
                    .disabled(busy)
                }
            }
        }
        .overlay {
            if loading && items.isEmpty { ProgressView() }
            else if items.isEmpty { ContentUnavailableView("No Recently Deleted Items", systemImage: "trash") }
        }
        .navigationTitle("Recently Deleted").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { EditButton().disabled(items.isEmpty || busy) }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Restore All", systemImage: "arrow.uturn.backward") { restore(items.map(\.id)) }
                    Button("Delete All Permanently", systemImage: "trash", role: .destructive) { askToPurge(items.map(\.id)) }
                } label: { Image(systemName: "ellipsis.circle") }.disabled(items.isEmpty || busy)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !selected.isEmpty {
                HStack {
                    Button("Restore") { restore(Array(selected)) }
                    Spacer()
                    if busy { ProgressView() } else { Text("\(selected.count) Selected").font(.subheadline).foregroundStyle(.secondary) }
                    Spacer()
                    Button("Delete", role: .destructive) { askToPurge(Array(selected)) }
                }.disabled(busy).padding(16).background(.regularMaterial)
            }
        }
        .task { await load() }
        .refreshable { if !busy { await load() } }
        .confirmationDialog("Permanently Delete \(purgeIDs.count) \(purgeIDs.count == 1 ? "Item" : "Items")?", isPresented: $confirmsPurge, titleVisibility: .visible) {
            Button("Delete Permanently", role: .destructive) { purge() }
        } message: { Text("This removes the cloud originals and frees their storage. This cannot be undone.") }
        .alert("Couldn’t Complete Request", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func daysRemaining(_ item: TrashedMedia) -> Int { max(0, Int(ceil(item.expiresAt.timeIntervalSinceNow / 86400))) }
    private func load() async {
        loading = true
        defer { loading = false }
        do {
            var result: [TrashedMedia] = []
            var offset: Int? = 0
            while let current = offset {
                try Task.checkCancellation()
                let page: TrashPage = try await store.api.fetch("/api/trash" + store.trashQuery, query: [URLQueryItem(name: "offset", value: String(current))])
                result.append(contentsOf: page.items); offset = page.nextOffset
            }
            items = result; selected.formIntersection(result.map(\.id))
        } catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }
    private func askToPurge(_ ids: [String]) { purgeIDs = ids; confirmsPurge = true }
    private func restore(_ ids: [String]) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await store.restore(ids); await load() }
            catch { self.error = error.localizedDescription }
        }
    }
    private func purge() {
        guard !busy else { return }
        busy = true
        let ids = purgeIDs
        Task {
            defer { busy = false }
            do {
                for start in stride(from: 0, to: ids.count, by: 500) {
                    try await store.api.perform("/api/trash/purge" + store.trashQuery, method: "POST", json: ["media_ids": Array(ids[start..<min(start + 500, ids.count)])])
                }
                await load(); await store.refresh(silently: true)
            } catch { self.error = error.localizedDescription; await load() }
        }
    }
}

private struct TrashThumbnail: View {
    let item: TrashedMedia
    let api: APIClient
    @State private var image: UIImage?
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color(uiColor: .tertiarySystemFill)
                if let image { Image(uiImage: image).resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height) }
                else { Image(systemName: item.media.isVideo ? "video" : "photo").foregroundStyle(.secondary) }
            }.clipped()
        }
        .task(id: item.id) {
            do {
                let (data, response) = try await APIClient.session.data(for: api.request("/api/trash/\(item.id)/thumbnail" + (item.media.familyItem == true ? "?family=true" : "")))
                try APIClient.check(response, data: data); try Task.checkCancellation()
                image = UIImage(data: data)
            } catch { }
        }
    }
}

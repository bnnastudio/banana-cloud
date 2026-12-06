import SwiftUI
import Photos
import PhotosUI

struct PhotoImportView: View {
    let backup: PhotoBackupCoordinator
    let onAdd: ([String]) -> Void
    let onPrivatePicker: ([PhotosPickerItem]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var privatePicker = false
    @State private var privateSelection: [PhotosPickerItem] = []
    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 2)]
    var body: some View {
        NavigationStack {
            Group {
                if backup.canReadPhotos { photoGrid }
                else { accessChoice }
            }
            .navigationTitle("Add Photos").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if backup.canReadPhotos {
                        Button("Add \(selected.count)") { onAdd(Array(selected)); dismiss() }.disabled(selected.isEmpty)
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    if backup.canReadPhotos {
                        HStack {
                            Label("Already added", systemImage: "checkmark.icloud.fill").foregroundStyle(.green).font(.caption)
                            Spacer()
                            Menu {
                                Button("Check All Existing Backups", systemImage: "checkmark.icloud") { backup.identifyExisting(all: true) }.disabled(backup.running)
                                Button("Use Private System Picker", systemImage: "photo") { privatePicker = true }
                                Button("Photos Access Settings", systemImage: "gear") { openPhotoAccessSettings() }
                            } label: { Image(systemName: "ellipsis.circle") }
                        }
                    }
                }
            }
            .photosPicker(isPresented: $privatePicker, selection: $privateSelection, maxSelectionCount: 500,
                          matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
            .onChange(of: privateSelection) { _, items in
                guard !items.isEmpty else { return }
                onPrivatePicker(items); dismiss()
            }
            .onDisappear { backup.setBrowserVisible(false) }
            .task {
                backup.setBrowserVisible(true)
                await backup.prepare()
                if backup.canReadPhotos { backup.identifyExisting(all: false) }
            }
            .alert("Photo Backup", isPresented: Binding(get: { backup.error != nil }, set: { if !$0 { backup.error = nil } })) {
                Button("OK") { backup.error = nil }
            } message: { Text(backup.error ?? "") }
        }
    }
    private var photoGrid: some View {
        ScrollView {
            if backup.authorization == .limited {
                HStack {
                    Text("Showing the photos you allowed").font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("Manage Access") { openPhotoAccessSettings() }.font(.footnote)
                }.padding(.horizontal, 16).padding(.vertical, 10)
            }
            if backup.running {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(backup.status).font(.caption).foregroundStyle(.secondary); Spacer() }
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(backup.assets) { item in
                    Button {
                        guard backup.canSelect(item) else { return }
                        if selected.contains(item.id) { selected.remove(item.id) }
                        else if selected.count < 500 { selected.insert(item.id) }
                    } label: {
                        PhotoLibraryThumbnail(asset: item.asset)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(alignment: .topTrailing) {
                                if selected.contains(item.id) {
                                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .blue)
                                        .font(.title2).padding(5).shadow(radius: 2)
                                }
                            }
                            .overlay(alignment: .bottomLeading) {
                                if backup.isBackedUp(item) {
                                    Label("Added", systemImage: "checkmark.icloud.fill").foregroundStyle(.white).padding(5)
                                        .background(.green.opacity(0.9), in: Capsule()).font(.system(size: 10, weight: .semibold)).padding(4)
                                } else if backup.hasFailure(item) {
                                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).padding(5).background(.black.opacity(0.5), in: Circle()).padding(4)
                                } else if backup.isQueued(item) {
                                    Image(systemName: "icloud.and.arrow.up").foregroundStyle(.white).padding(5).background(.black.opacity(0.5), in: Circle()).padding(4)
                                }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if item.isVideo { Text(duration(item.asset.duration)).font(.caption2.weight(.semibold)).foregroundStyle(.white).shadow(radius: 2).padding(5) }
                            }
                            .clipped().contentShape(.interaction, Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("\(item.isVideo ? "Video" : "Photo"), \(item.date.formatted(date: .abbreviated, time: .shortened)), \(backup.isBackedUp(item) ? "already on your cloud" : backup.isQueued(item) ? "queued" : "not backed up")")
                }
            }
            if backup.assets.isEmpty { ContentUnavailableView("No Accessible Photos", systemImage: "photo", description: Text("Allow access to more photos in Settings, or add photos to Apple Photos.")) }
        }.background(Color(uiColor: .systemBackground))
    }
    private var accessChoice: some View {
        VStack(spacing: 20) {
            Image(systemName: "photo.on.rectangle.angled").font(.system(size: 58)).foregroundStyle(.blue)
            Text("See What’s Already Added").font(.title2.bold())
            Text("Allow Photos access to see backup badges and select photos here. Full access also enables automatic backup of your library.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Allow Photos Access") {
                Task {
                    if backup.authorization == .notDetermined { await backup.requestAccess(); backup.identifyExisting(all: false) }
                    else { openPhotoAccessSettings() }
                }
            }.buttonStyle(.borderedProminent)
            Button("Choose Photos Without Library Access") { privatePicker = true }.font(.subheadline)
            Text("The private system picker cannot show backup badges. Duplicate checks still run before uploading.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func duration(_ time: Double) -> String { String(format: "%d:%02d", max(0, Int(time)) / 60, max(0, Int(time)) % 60) }
}

private struct PhotoLibraryThumbnail: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var request: PHImageRequestID?
    @State private var loadToken = UUID()
    private static let manager = PHCachingImageManager()
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color(uiColor: .tertiarySystemFill)
                if let image { Image(uiImage: image).resizable().scaledToFill().frame(width: geometry.size.width, height: geometry.size.height) }
                else { Image(systemName: "photo").foregroundStyle(.tertiary) }
            }.clipped().contentShape(.interaction, Rectangle())
        }
        .task(id: "\(asset.localIdentifier)|\(asset.modificationDate?.timeIntervalSince1970 ?? 0)") {
            if let request { Self.manager.cancelImageRequest(request) }
            image = nil
            let options = PHImageRequestOptions(); options.deliveryMode = .opportunistic; options.resizeMode = .fast; options.isNetworkAccessAllowed = false
            let token = UUID()
            loadToken = token
            request = Self.manager.requestImage(for: asset, targetSize: CGSize(width: 360, height: 360), contentMode: .aspectFill, options: options) { value, _ in
                Task { @MainActor in if loadToken == token, let value { image = value } }
            }
        }
        .onDisappear { loadToken = UUID(); if let request { Self.manager.cancelImageRequest(request) }; request = nil }
    }
}

func openPhotoAccessSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
}

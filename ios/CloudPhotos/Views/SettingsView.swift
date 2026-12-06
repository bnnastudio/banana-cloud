import SwiftUI

struct SettingsView: View {
    let session: SessionStore
    let store: LibraryStore
    let importer: ImportCoordinator
    let backup: PhotoBackupCoordinator
    let user: CloudUser
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsSignOut = false
    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: "person.crop.circle.fill").font(.system(size: 42)).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(user.email).font(.headline)
                            Text("Personal Library").foregroundStyle(.secondary).font(.subheadline)
                        }
                    }.padding(.vertical, 6)
                }
                if store.familyAdminEnabled && store.stats?.isAdmin == true {
                    Section {
                        NavigationLink { FamilyAdminView(store: store, currentUserID: user.id) } label: {
                            Label("Manage Family", systemImage: "person.2")
                        }
                    }
                }
                Section {
                    NavigationLink {
                        ServerAddressView(session: session, currentAddress: store.api.server.absoluteString)
                    } label: {
                        LabeledContent("Server Address") {
                            Text(store.api.server.host ?? store.api.server.absoluteString).font(.subheadline).lineLimit(1).foregroundStyle(.secondary)
                        }
                    }.disabled(importer.isPreparing)
                    if store.api.server.scheme == "https" {
                        Label("Secure Connection", systemImage: "lock.fill").foregroundStyle(.secondary).font(.footnote)
                    } else {
                        Label("Local Network", systemImage: "wifi").foregroundStyle(.secondary).font(.footnote)
                    }
                } header: { Text("Connection") } footer: {
                    Text("Use your public HTTPS address to view and upload away from home. A .local address works on your home network only.")
                }
                Section {
                    NavigationLink { PhotoBackupSettings(backup: backup, store: store) } label: {
                        LabeledContent("Photo Backup", value: backup.preferences.enabled ? "On" : "Off")
                    }
                }
                Section {
                    Toggle("Use Mobile Data", isOn: Binding(get: { importer.allowsCellular }, set: { importer.allowsCellular = $0 }))
                    if importer.isPreparing { Label("Preparing selected items…", systemImage: "circle.dotted").foregroundStyle(.secondary) }
                    LabeledContent("In Progress", value: "\(importer.activeCount)")
                    if importer.failureCount > 0 {
                        Button("Retry \(importer.failureCount) Failed Uploads", systemImage: "arrow.clockwise") { Task { await importer.retry() } }
                    }
                    ForEach(importer.pending.filter { !$0.isComplete && $0.phase == .failed }) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.filename).font(.subheadline)
                            Text(item.error ?? "Tap the tile in your library to retry.").font(.caption).foregroundStyle(.secondary)
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) {
                                Task {
                                    do { try await importer.discard(item) }
                                    catch { store.error = error.localizedDescription }
                                }
                            }
                        }
                    }
                    if let error = importer.storageError { Text(error).font(.footnote).foregroundStyle(.orange) }
                } header: { Text("Uploads") } footer: {
                    Text("After files are prepared, uploads can continue when you switch apps or lock your iPhone. Swiping the app away stops transfers until you reopen it. Mobile data changes apply to new uploads.")
                }
                if let stats = store.stats {
                    Section {
                        LabeledContent("Photos", value: "\(stats.count - stats.videos)")
                        LabeledContent("Videos", value: "\(stats.videos)")
                        LabeledContent("Photo / Video Originals", value: bytes(stats.bytes))
                        if let fileBytes = stats.fileBytes { LabeledContent("Files", value: bytes(fileBytes)) }
                        if let trashBytes = stats.trashBytes { LabeledContent("Recently Deleted", value: bytes(trashBytes)) }
                        if let quota = stats.quotaBytes {
                            let used = stats.usedBytes ?? stats.bytes
                            LabeledContent("Your Allowance", value: bytes(quota))
                            LabeledContent("Used", value: bytes(used))
                            if let reserved = stats.reservedBytes, reserved > 0 { LabeledContent("Uploading", value: bytes(reserved)) }
                            LabeledContent("Available", value: bytes(stats.remainingBytes ?? max(0, quota - used)))
                            ProgressView(value: Double(min(used + (stats.reservedBytes ?? 0), quota)), total: Double(max(1, quota)))
                                .tint(used >= quota ? .orange : .blue)
                        } else {
                            LabeledContent("Drive Free Space", value: bytes(stats.diskFreeBytes))
                        }
                    } header: { Text("Storage") } footer: { Text("Your allowance covers photo/video originals, Files and Recently Deleted. Items in Recently Deleted use space until permanently removed. Shared album items count toward their owner's allowance.") }
                }
                Section {
                    Button("Refresh Library", systemImage: "arrow.clockwise") { Task { await store.refresh() } }.disabled(store.isLoading)
                    LabeledContent("Banana Cloud", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                }
                Section {
                    Button("Sign Out", role: .destructive) { confirmsSignOut = true }.disabled(importer.isPreparing)
                }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .task { await store.refresh(silently: true) }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Sign out of your library?", isPresented: $confirmsSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { dismiss(); Task { await session.signOut() } }
            } message: { Text("Pending uploads will pause until you sign in again. Your originals will stay on your cloud.") }
        }
    }
    private func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
}

private struct ServerAddressView: View {
    let session: SessionStore
    @State private var address: String
    @State private var saving = false
    @State private var error: String?
    init(session: SessionStore, currentAddress: String) {
        self.session = session
        _address = State(initialValue: currentAddress)
    }
    var body: some View {
        Form {
            Section {
                TextField("https://photos.example.com", text: $address)
                    .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                if let saved = UserDefaults.standard.string(forKey: "lastServer"), !saved.isEmpty {
                    Button("Use Saved Server Address") { address = saved }
                }
            } header: { Text("Server Address") } footer: { Text("Enter the base address without /api. For access outside your home network, use HTTPS with a trusted certificate.") }
            Section {
                Button {
                    saving = true
                    error = nil
                    Task {
                        defer { saving = false }
                        do { try await session.changeServer(address) }
                        catch { self.error = error.localizedDescription }
                    }
                } label: {
                    HStack { Text("Connect"); Spacer(); if saving { ProgressView() } }
                }.disabled(saving || address.isEmpty)
            } footer: { Text("Your account is checked before the address changes. Pending uploads will reconnect to the same library at its new address.") }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.red) } }
        }
        .navigationTitle("Server Address").navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(saving)
    }
}

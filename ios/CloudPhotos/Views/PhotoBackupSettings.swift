import SwiftUI
import Photos

struct PhotoBackupSettings: View {
    let backup: PhotoBackupCoordinator
    let store: LibraryStore
    @State private var changing = false
    var body: some View {
        Form {
            Section {
                Toggle("Automatic Photo Backup", isOn: Binding(get: { backup.preferences.enabled }, set: { value in
                    changing = true
                    Task { await backup.setEnabled(value); changing = false }
                })).disabled(changing)
                LabeledContent("Photos Access", value: access)
                if backup.authorization != .authorized {
                    Button(backup.authorization == .notDetermined ? "Allow Photos Access" : "Manage Photos Access") {
                        Task { if backup.authorization == .notDetermined { await backup.requestAccess() } else { openPhotoAccessSettings() } }
                    }
                }
            } footer: {
                Text("Copies your accessible photos and videos to your cloud. Full Photos access is needed for the entire library. Deleting a photo in Apple Photos keeps its cloud backup. Turning this off pauses automatic uploads; manually added items can continue.")
            }
            Section {
                Toggle("Wi-Fi Only for Automatic Backup", isOn: Binding(get: { backup.preferences.wifiOnly }, set: { value in Task { await backup.updateOptions(wifiOnly: value) } }))
                Toggle("Background Preparation While Charging", isOn: Binding(get: { backup.preferences.backgroundWhileCharging }, set: { value in Task { await backup.updateOptions(charging: value) } }))
                Toggle("Include Videos", isOn: Binding(get: { backup.preferences.includeVideos }, set: { value in Task { await backup.updateOptions(videos: value) } }))
                Toggle("Include Hidden Photos", isOn: Binding(get: { backup.preferences.includeHidden }, set: { value in Task { await backup.updateOptions(hidden: value) } }))
            } header: { Text("Options") } footer: {
                Text("Prepared uploads can continue after switching apps or locking the phone. iOS chooses when to prepare more items in the background. Keep the app open for the first large backup. Force-quitting stops background work until you reopen it.")
            }
            Section {
                Text(backup.status).font(.subheadline)
                LabeledContent("Accessible Items", value: backup.assets.count.formatted())
                LabeledContent("Already Backed Up", value: backup.backedUpCount.formatted())
                if backup.running && backup.total > 0 { ProgressView(value: Double(backup.checked), total: Double(backup.total)) }
                if backup.pendingSelectedCount > 0 { LabeledContent("Selected Items to Prepare", value: backup.pendingSelectedCount.formatted()) }
                if backup.failedCount > 0 { LabeledContent("Uploads Needing Attention", value: backup.failedCount.formatted()) }
                if let stats = store.stats, let quota = stats.quotaBytes {
                    LabeledContent("Your Cloud Storage", value: "\(storageSize(stats.usedBytes ?? stats.bytes)) / \(storageSize(quota))")
                }
                if backup.canReadPhotos {
                    Button("Back Up Now", systemImage: "arrow.triangle.2.circlepath.icloud") { backup.nudge() }.disabled(!backup.hasWork || backup.running)
                    Button("Check Existing Backups", systemImage: "checkmark.icloud") { backup.identifyExisting(all: true) }.disabled(backup.running)
                }
                if backup.failedCount > 0 { Button("Retry Failed Uploads") { Task { await backup.retry() } } }
                if backup.pendingSelectedCount > 0 { Button("Cancel Selected Preparation", role: .destructive) { Task { await backup.cancelSelectedPreparation() } } }
                if let error = backup.error ?? backup.index.error { Text(error).font(.footnote).foregroundStyle(.orange) }
            } header: { Text("Status") } footer: {
                Text("Older imports are identified by their checksum. The first existing-backup check may take time and may download originals from iCloud. A green Added badge appears after an original is confirmed on your cloud.")
            }
            Section {
                Text("Live Photos keep their still image and motion clip as separate cloud items. RAW and other formats the photo viewer cannot display are preserved in Files → Photo Originals. Apple Photos edits, favourites and albums are not mirrored.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("Background preparation becomes available after you unlock your phone following a restart.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Photo Backup").navigationBarTitleDisplayMode(.inline)
        .task { await backup.prepare() }
    }
    private var access: String {
        switch backup.authorization {
        case .authorized: return "Full Access"
        case .limited: return "Selected Photos Only"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        default: return "Not Requested"
        }
    }
}

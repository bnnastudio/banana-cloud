import SwiftUI
import Observation

@MainActor @Observable
private final class FamilyModel {
    let api: APIClient
    var family: FamilyStorage?
    var loading = false
    var error: String?
    init(api: APIClient) { self.api = api }
    func refresh() async {
        loading = true
        defer { loading = false }
        do { family = try await api.fetch("/api/family") }
        catch { self.error = error.localizedDescription }
    }
}

struct FamilyAdminView: View {
    let store: LibraryStore
    let currentUserID: String
    @State private var model: FamilyModel
    @State private var adding = false
    init(store: LibraryStore, currentUserID: String) {
        self.store = store; self.currentUserID = currentUserID
        _model = State(initialValue: FamilyModel(api: store.api))
    }
    var body: some View {
        List {
            if let family = model.family {
                Section {
                    LabeledContent("Available to Family", value: storageSize(family.capacityBytes))
                    LabeledContent("Allocated", value: storageSize(family.allocatedBytes))
                    LabeledContent("Used", value: storageSize(family.usedBytes))
                    ProgressView(value: Double(min(family.allocatedBytes, family.capacityBytes)), total: Double(max(1, family.capacityBytes)))
                    LabeledContent("Drive Free Space", value: storageSize(family.diskFreeBytes))
                } header: { Text("Family Storage") } footer: {
                    Text("Each person's allowance covers their personal photo/video originals and Files. The Family library has a separate administrator allocation. Previews and other drive contents also need free disk space.")
                }
                if store.familyLibraryEnabled {
                    Section { NavigationLink { FamilyStorageEditor(api: store.api, canEdit: true, onSave: { await model.refresh() }) } label: {
                        LabeledContent("Family Library Allowance", value: storageSize(family.sharedLibrary?.quotaBytes ?? 0))
                    } } footer: { Text("Shared Family photos have their own allowance, separate from each person’s allowance.") }
                }
                Section {
                    ForEach(family.users.filter { !$0.disabled }) { person in member(person) }
                } header: { Text("Family Members") }
                if family.users.contains(where: \.disabled) {
                    Section {
                        ForEach(family.users.filter(\.disabled)) { person in member(person) }
                    } header: { Text("Removed Accounts") } footer: { Text("Removed accounts cannot sign in. Stored data is retained. Open an account to restore access.") }
                }
            } else if model.loading { ProgressView() }
        }
        .navigationTitle("Family").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Add Person", systemImage: "person.badge.plus") { adding = true }.disabled(model.family == nil) } }
        .sheet(isPresented: $adding) {
            NavigationStack {
                AddFamilyMember(api: store.api, defaultQuota: model.family?.defaultQuotaBytes ?? 200_000_000_000) {
                    adding = false
                    await model.refresh()
                    await store.refresh(silently: true)
                }
            }
        }
        .task { await model.refresh() }
        .refreshable { await model.refresh(); await store.refresh(silently: true) }
        .alert("Couldn’t Load Family", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
    private func member(_ person: FamilyMember) -> some View {
        NavigationLink {
            FamilyMemberEditor(api: store.api, person: person, isSelf: person.id == currentUserID) {
                await model.refresh()
                await store.refresh(silently: true)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: person.isAdmin ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                    .font(.title2).foregroundStyle(person.disabled ? Color.secondary : Color.blue)
                VStack(alignment: .leading, spacing: 5) {
                    Text(person.email).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(person.disabled ? "Access removed" : (person.isAdmin ? "Administrator" : "Family member"))
                        .font(.caption).foregroundStyle(.secondary)
                    Text("\(storageSize(person.usedBytes)) of \(storageSize(person.quotaBytes))")
                        .font(.caption).foregroundStyle(person.usedBytes > person.quotaBytes ? Color.orange : Color.secondary)
                }
            }.padding(.vertical, 4)
        }
    }
}

private struct AddFamilyMember: View {
    let api: APIClient
    let defaultQuota: Int64
    let onSaved: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var quota = "200"
    @State private var admin = false
    @State private var saving = false
    @State private var error: String?
    var body: some View {
        Form {
            Section("Account") {
                TextField("Email", text: $email).keyboardType(.emailAddress).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.newPassword)
                SecureField("Confirm Password", text: $confirmation).textContentType(.newPassword)
            }
            Section {
                LabeledContent("Allowance (GB)") { TextField("200", text: $quota).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 100) }
                Toggle("Family Administrator", isOn: $admin)
            } header: { Text("Storage and Access") } footer: { Text("The default allowance is 200 GB. Administrators can add/remove accounts and change allocations. Passwords must contain at least 12 characters.") }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.red) } }
        }
        .navigationTitle("Add Family Member").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { Task { await save() } }.disabled(saving || !valid)
            }
        }
        .overlay { if saving { ProgressView() } }
        .interactiveDismissDisabled(saving)
        .onAppear { quota = String(defaultQuota / 1_000_000_000) }
    }
    private var valid: Bool { email.contains("@") && password.count >= 12 && password == confirmation && quotaValue(quota) != nil }
    private func save() async {
        guard let bytes = quotaValue(quota) else { return }
        saving = true
        defer { saving = false }
        do {
            let _: FamilyMember = try await api.fetch("/api/family/users", method: "POST", json: ["email": email, "password": password, "quota_bytes": bytes, "is_admin": admin])
            password = ""; confirmation = ""
            await onSaved()
        } catch { self.error = error.localizedDescription }
    }
}

private struct FamilyMemberEditor: View {
    let api: APIClient
    let person: FamilyMember
    let isSelf: Bool
    let onSaved: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var quota: String
    @State private var admin: Bool
    @State private var saving = false
    @State private var error: String?
    @State private var removing = false
    @State private var resettingPassword = false
    init(api: APIClient, person: FamilyMember, isSelf: Bool, onSaved: @escaping () async -> Void) {
        self.api = api; self.person = person; self.isSelf = isSelf; self.onSaved = onSaved
        _quota = State(initialValue: String(person.quotaBytes / 1_000_000_000))
        _admin = State(initialValue: person.isAdmin)
    }
    var body: some View {
        Form {
            Section {
                Text(person.email).textSelection(.enabled)
                LabeledContent("Used", value: storageSize(person.usedBytes))
                if person.reservedBytes > 0 { LabeledContent("Uploading", value: storageSize(person.reservedBytes)) }
                LabeledContent("Status", value: person.disabled ? "Removed" : "Active")
            }
            Section {
                LabeledContent("Allowance (GB)") { TextField("200", text: $quota).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 100) }
                Toggle("Family Administrator", isOn: $admin).disabled(isSelf)
            } header: { Text("Allocation") } footer: { Text("Lowering an allowance does not delete data. New uploads stop when used and reserved space reaches the allowance. Zero prevents additional storage use.") }
            if !isSelf {
                Section { Button("Reset Password", systemImage: "key") { resettingPassword = true } }
                if !person.disabled {
                    Section { Button("Remove from Family", role: .destructive) { removing = true } }
                }
            }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.red) } }
            if person.disabled {
                Section { Button("Restore Account") { Task { await save(restore: true) } }.disabled(saving || quotaValue(quota) == nil) }
            }
        }
        .navigationTitle("Family Member").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !person.disabled { ToolbarItem(placement: .confirmationAction) { Button("Save") { Task { await save() } }.disabled(saving || quotaValue(quota) == nil) } }
        }
        .overlay { if saving { ProgressView() } }
        .confirmationDialog("Remove \(person.email)?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove from Family", role: .destructive) { Task { await remove() } }
        } message: { Text("They will be signed out and album sharing to/from this account will be withdrawn. Their private photos and files stay on the drive. You can restore their access later.") }
        .sheet(isPresented: $resettingPassword) { NavigationStack { FamilyPasswordReset(api: api, person: person) } }
    }
    private func save(restore: Bool = false) async {
        guard let bytes = quotaValue(quota) else { return }
        saving = true
        defer { saving = false }
        do {
            var json: [String: Any] = ["quota_bytes": bytes, "is_admin": admin]
            if restore { json["disabled"] = false }
            let _: FamilyMember = try await api.fetch("/api/family/users/\(person.id)", method: "PATCH", json: json)
            await onSaved(); dismiss()
        } catch { self.error = error.localizedDescription }
    }
    private func remove() async {
        saving = true
        defer { saving = false }
        do { try await api.perform("/api/family/users/\(person.id)", method: "DELETE"); await onSaved(); dismiss() }
        catch { self.error = error.localizedDescription }
    }
}

private struct FamilyPasswordReset: View {
    let api: APIClient
    let person: FamilyMember
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var saving = false
    @State private var error: String?
    var body: some View {
        Form {
            Section {
                Text(person.email)
                SecureField("New Password", text: $password).textContentType(.newPassword)
                SecureField("Confirm Password", text: $confirmation).textContentType(.newPassword)
            } footer: { Text("Use at least 12 characters. Resetting the password signs this person out on all devices.") }
            if let error { Section { Text(error).font(.footnote).foregroundStyle(.red) } }
        }
        .navigationTitle("Reset Password").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Reset") {
                    saving = true
                    Task {
                        defer { saving = false }
                        do {
                            try await api.perform("/api/family/users/\(person.id)/password", method: "POST", json: ["password": password])
                            password = ""; confirmation = ""; dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }.disabled(saving || password.count < 12 || password != confirmation)
            }
        }.interactiveDismissDisabled(saving)
    }
}

private func quotaValue(_ text: String) -> Int64? {
    guard let gb = Int64(text), (0...1_000_000).contains(gb) else { return nil }
    return gb * 1_000_000_000
}

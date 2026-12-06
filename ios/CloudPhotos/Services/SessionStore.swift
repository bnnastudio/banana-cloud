import Foundation
import Observation
import Security

enum SessionKeychain {
    static let service = "CloudPhotos.Session"
    static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: "session"]
    }
    static func read() -> StoredSession? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data)
    }
    static func save(_ session: StoredSession) throws {
        let data = try JSONEncoder().encode(session)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var entry = query
            entry[kSecValueData as String] = data
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else {
                throw CloudError.message("Could not securely save your session on this device.")
            }
        } else if status != errSecSuccess {
            throw CloudError.message("Could not update your saved session.")
        }
    }
    static func delete() { SecItemDelete(query as CFDictionary) }
}

@MainActor @Observable
final class SessionStore {
    private(set) var session: StoredSession? = SessionKeychain.read()
    var isSigningIn = false
    var api: APIClient? { session.map { APIClient(server: $0.server, token: $0.token, userID: $0.user.id) } }

    func restoreIfNeeded() {
        if session == nil { session = SessionKeychain.read() }
    }

    func changeServer(_ address: String) async throws {
        guard let current = session else { throw CloudError.unauthorized }
        let server = try APIClient.validateServer(address)
        let client = APIClient(server: server, token: current.token)
        let user: CloudUser = try await client.fetch("/api/auth/me")
        guard user.id == current.user.id else { throw CloudError.message("That address belongs to a different library. Sign out to connect to another account.") }
        let updated = StoredSession(server: server, token: current.token, user: user)
        try SessionKeychain.save(updated)
        UserDefaults.standard.set(server.absoluteString, forKey: "lastServer")
        session = updated
    }

    func signIn(server: String, email: String, password: String) async throws {
        isSigningIn = true
        defer { isSigningIn = false }
        let base = try APIClient.validateServer(server)
        let api = APIClient(server: base)
        let response: LoginResponse
        do {
            response = try await api.fetch("/api/auth/login", method: "POST", json: ["email": email.trimmingCharacters(in: .whitespacesAndNewlines), "password": password])
        } catch CloudError.unauthorized {
            throw CloudError.message("Incorrect email or password.")
        }
        guard UUID(uuidString: response.user.id) != nil else { throw CloudError.message("The server returned an invalid account identifier.") }
        let saved = StoredSession(server: base, token: response.token, user: response.user)
        try SessionKeychain.save(saved)
        UserDefaults.standard.set(base.absoluteString, forKey: "lastServer")
        UserDefaults.standard.set(email, forKey: "lastEmail")
        session = saved
    }

    func signOut() async {
        let client = api
        if let userID = session?.user.id {
            await PhotoBackupCenter.shared.pause(userID: userID)
            await BackgroundUploads.shared.pause(userID: userID)
        }
        session = nil
        SessionKeychain.delete()
        await ImagePipeline.shared.clear(endSession: true)
        if let client { try? await client.perform("/api/auth/logout", method: "POST") }
    }
}

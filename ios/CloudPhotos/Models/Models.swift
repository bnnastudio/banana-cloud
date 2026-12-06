import Foundation
import CoreLocation

enum LibraryScope: String, Codable, Sendable { case personal, family }

struct CloudUser: Codable, Equatable {
    let id: String
    let email: String
    let isAdmin: Bool?
}

struct Media: Codable, Identifiable, Hashable {
    let id: String
    let sha256: String
    let filename: String
    let mediaType: String
    let size: Int64
    let createdAt: Date
    let capturedAt: Date
    let width: Int?
    let height: Int?
    let duration: Double?
    let latitude: Double?
    let longitude: Double?
    let camera: String?
    var favorite: Bool
    let status: String
    let processingError: String?
    let isOwner: Bool?
    let familyItem: Bool?
    let canRemove: Bool?
    var isOwned: Bool { isOwner != false }
    var canFavorite: Bool { isOwned || familyItem == true }
    var canAddToAlbum: Bool { isOwned && familyItem != true }

    var isVideo: Bool { mediaType.hasPrefix("video/") }
    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
    var durationLabel: String {
        let seconds = max(0, Int(duration ?? 0))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    var sizeLabel: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
}

struct Album: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    let createdAt: Date
    let count: Int
    let coverId: String?
    let coverStatus: String?
    let role: String?
    let ownerEmail: String?
    let shared: Bool?
    let memberCount: Int?
    var canManage: Bool { role == nil || role == "owner" }
    var canAdd: Bool { canManage || role == "contributor" }
    var isShared: Bool { shared == true }
}

struct AlbumInvitation: Decodable, Identifiable {
    let id: String
    let name: String
    let ownerEmail: String
    let role: String
    let createdAt: Date
}
struct AlbumMember: Decodable, Identifiable {
    let userId: String
    let email: String
    let role: String
    let status: String
    var id: String { userId }
}
struct ServerCapabilities: Decodable {
    let sharedAlbums: Bool
    let files: Bool?
    let familyAdmin: Bool?
    let storageQuotas: Bool?
    let fileColors: Bool?
    let filePreviews: Bool?
    let mediaTrash: Bool?
    let familyLibrary: Bool?
}

struct FamilyLibraryStorage: Codable {
    let quotaBytes: Int64
    let usedBytes: Int64
    let reservedBytes: Int64
    let remainingBytes: Int64
    let trashCount: Int
    let trashBytes: Int64
}

struct LibraryStats: Codable {
    let count: Int
    let bytes: Int64
    let favorites: Int
    let videos: Int
    let diskFreeBytes: Int64
    let diskTotalBytes: Int64
    let quotaBytes: Int64?
    let usedBytes: Int64?
    let reservedBytes: Int64?
    let remainingBytes: Int64?
    let fileBytes: Int64?
    let fileCount: Int?
    let isAdmin: Bool?
    let trashCount: Int?
    let trashBytes: Int64?
}

struct TrashedMedia: Decodable, Identifiable {
    let media: Media
    let deletedAt: Date
    let expiresAt: Date
    var id: String { media.id }
}
struct TrashPage: Decodable {
    let items: [TrashedMedia]
    let nextOffset: Int?
}

struct CloudFile: Codable, Identifiable, Hashable {
    let id: String
    let parentId: String?
    let name: String
    let isFolder: Bool
    let size: Int64
    let mediaType: String
    let createdAt: Date
    let updatedAt: Date
    let color: String?
    let sha256: String?
    let childCount: Int?
    var sizeLabel: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
    var symbol: String {
        if isFolder { return "folder.fill" }
        if mediaType.hasPrefix("image/") { return "photo" }
        if mediaType.hasPrefix("video/") { return "play.rectangle" }
        if mediaType.hasPrefix("audio/") { return "music.note" }
        if mediaType == "application/pdf" { return "doc.richtext" }
        if mediaType.contains("zip") || mediaType.contains("compressed") { return "doc.zipper" }
        return "doc"
    }
}
struct FilePage: Decodable { let items: [CloudFile]; let nextOffset: Int? }
struct FileUploadResponse: Decodable { let duplicate: Bool; let file: CloudFile }

struct FamilyMember: Decodable, Identifiable {
    let id: String
    let email: String
    let createdAt: Date
    let disabled: Bool
    let isAdmin: Bool
    let quotaBytes: Int64
    let usedBytes: Int64
    let reservedBytes: Int64
    let remainingBytes: Int64
}
struct FamilyStorage: Decodable {
    let sharedLibrary: FamilyLibraryStorage?
    let capacityBytes: Int64
    let allocatedBytes: Int64
    let usedBytes: Int64
    let diskFreeBytes: Int64
    let diskTotalBytes: Int64
    let defaultQuotaBytes: Int64
    let users: [FamilyMember]
}

struct MediaPage: Decodable {
    let items: [Media]
    let nextOffset: Int?
}

struct LoginResponse: Decodable {
    let token: String
    let user: CloudUser
}

struct StoredSession: Codable {
    let server: URL
    let token: String
    let user: CloudUser
}

struct UploadResponse: Decodable {
    let duplicate: Bool
    let media: Media
}

struct PlaybackResponse: Decodable {
    let path: String
    var originalPath: String { path.hasSuffix("/stream") ? String(path.dropLast(6)) + "original" : path }
}
struct HashResponse: Decodable { let existing: [String] }

enum CloudError: LocalizedError {
    case message(String)
    case unauthorized
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .unauthorized: return "Your session has expired. Sign out in Settings and sign in again."
        }
    }
}

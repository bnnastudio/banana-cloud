import Foundation
import CryptoKit

actor PreviewDiskCache {
    static let shared = PreviewDiskCache()
    private struct Entry: Codable {
        let id: String
        let kind: String
        let version: String
        let filename: String
        let bytes: Int
        var accessed: Date
    }
    private var epoch = 0
    private let maxBytes = 64 * 1024 * 1024
    private var manifests: [String: [Entry]] = [:]
    private var pinned: [String: Set<String>] = [:]
    private var root: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("RecentPhotoPreviews", isDirectory: true) }
    private func digest(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func directory(_ account: String) -> URL { root.appendingPathComponent(digest(account), isDirectory: true) }
    private func entries(_ account: String) -> [Entry] {
        if let values = manifests[account] { return values }
        let url = directory(account).appendingPathComponent("manifest.json")
        let values = ((try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []).filter {
            $0.filename.count == 68 && $0.filename.hasSuffix(".jpg") && $0.filename.prefix(64).allSatisfy { $0.isHexDigit }
        }
        manifests[account] = values
        return values
    }
    private func save(_ values: [Entry], account: String) throws {
        let dir = directory(account)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(values).write(to: dir.appendingPathComponent("manifest.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        manifests[account] = values
    }
    func pin(_ ids: Set<String>, account: String) { pinned[account] = ids }
    func read(account: String, id: String, kind: String, version: String, epoch requestedEpoch: Int) -> Data? {
        guard requestedEpoch >= epoch else { return nil }
        var values = entries(account)
        guard let index = values.firstIndex(where: { $0.id == id && $0.kind == kind && $0.version == version }),
              let data = try? Data(contentsOf: directory(account).appendingPathComponent(values[index].filename)) else { return nil }
        values[index].accessed = Date()
        try? save(values, account: account)
        return data
    }
    func store(_ data: Data, account: String, id: String, kind: String, version: String, epoch requestedEpoch: Int) {
        guard requestedEpoch >= epoch, data.count <= 12 * 1024 * 1024 else { return }
        var values = entries(account)
        let filename = digest(id + "|" + kind + "|" + version) + ".jpg"
        let dir = directory(account)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent(filename), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            let replaced = values.filter { $0.id == id && $0.kind == kind && $0.filename != filename }
            for entry in replaced { try? FileManager.default.removeItem(at: dir.appendingPathComponent(entry.filename)) }
            values.removeAll { $0.id == id && $0.kind == kind }
            values.append(Entry(id: id, kind: kind, version: version, filename: filename, bytes: data.count, accessed: Date()))
            while Set(values.map(\.id)).count > 20 || values.reduce(0, { $0 + $1.bytes }) > maxBytes {
                let recent = Dictionary(grouping: values, by: \.id).mapValues { $0.map(\.accessed).max() ?? .distantPast }
                let unpinned = recent.filter { !(pinned[account] ?? []).contains($0.key) }
                guard let oldest = (unpinned.isEmpty ? recent : unpinned).min(by: { $0.value < $1.value })?.key else { break }
                for entry in values where entry.id == oldest { try? FileManager.default.removeItem(at: dir.appendingPathComponent(entry.filename)) }
                values.removeAll { $0.id == oldest }
            }
            try save(values, account: account)
        } catch { /* Regenerable cache failures must not break photo viewing. */ }
    }
    func remove(_ ids: Set<String>, account: String, epoch newEpoch: Int) {
        epoch = max(epoch, newEpoch)
        var values = entries(account)
        for entry in values where ids.contains(entry.id) { try? FileManager.default.removeItem(at: directory(account).appendingPathComponent(entry.filename)) }
        values.removeAll { ids.contains($0.id) }
        pinned[account]?.subtract(ids)
        try? save(values, account: account)
    }
    func clear(epoch newEpoch: Int) {
        epoch = max(epoch, newEpoch)
        manifests = [:]
        pinned = [:]
        try? FileManager.default.removeItem(at: root)
    }
}

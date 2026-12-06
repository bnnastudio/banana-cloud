import SwiftUI
import QuickLookThumbnailing

@MainActor
final class FilePreviewPipeline {
    static let shared = FilePreviewPipeline()
    private let cache = NSCache<NSString, UIImage>()
    private var requests: [String: Task<UIImage?, Never>] = [:]
    private var generation = 0
    init() { cache.totalCostLimit = 32 * 1024 * 1024 }
    private func key(_ file: CloudFile, api: APIClient) -> String { "\(api.server)|\(api.token ?? "")|\(file.id)|\(file.sha256 ?? file.updatedAt.ISO8601Format())" }
    func cached(_ file: CloudFile, api: APIClient) -> UIImage? { cache.object(forKey: key(file, api: api) as NSString) }
    func clear() { generation += 1; requests.values.forEach { $0.cancel() }; requests = [:]; cache.removeAllObjects() }
    func load(_ file: CloudFile, api: APIClient) async -> UIImage? {
        let key = key(file, api: api)
        if let image = cache.object(forKey: key as NSString) { return image }
        if let request = requests[key] { return await request.value }
        let epoch = generation
        let task = Task { @MainActor in
            var image: UIImage?
            for attempt in 0..<3 {
                do {
                    let (data, response) = try await APIClient.session.data(for: api.request("/api/files/\(file.id)/thumbnail"))
                    if (response as? HTTPURLResponse)?.statusCode == 429 && attempt < 2 { try await Task.sleep(for: .seconds(2)); continue }
                    try APIClient.check(response, data: data)
                    image = UIImage(data: data)
                } catch { }
                break
            }
            // Native previews cover small Office/text documents without fetching
            // multi-gigabyte originals merely to draw a grid thumbnail.
            if image == nil, !Task.isCancelled, file.size <= 12 * 1024 * 1024,
               Self.nativeExtensions.contains((file.name as NSString).pathExtension.lowercased()) {
                do {
                    let url = try await api.downloadFile(file)
                    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                    let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 320, height: 320), scale: 1, representationTypes: .thumbnail)
                    let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
                    image = representation.uiImage
                } catch { }
            }
            guard !Task.isCancelled, epoch == self.generation else { return nil as UIImage? }
            if let image { self.cache.setObject(image, forKey: key as NSString, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4)) }
            return image
        }
        requests[key] = task
        let result = await task.value
        requests.removeValue(forKey: key)
        return result
    }
    private static let nativeExtensions: Set<String> = ["pdf", "doc", "docx", "pages", "xls", "xlsx", "numbers", "ppt", "pptx", "key", "txt", "rtf", "csv", "jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp"]
}

struct FileGridPreview: View {
    let file: CloudFile
    let api: APIClient
    @State private var image: UIImage?
    @State private var loading = false
    private var folderColor: Color? { file.color.flatMap(FileColorTag.init(rawValue:))?.color }
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if file.isFolder {
                    Image(systemName: "folder.fill").resizable().scaledToFit()
                        .foregroundStyle(LinearGradient(colors: [folderColor?.opacity(0.8) ?? .cyan.opacity(0.8), folderColor ?? .blue], startPoint: .top, endPoint: .bottom))
                        .frame(width: geometry.size.width * 0.72, height: geometry.size.height * 0.68)
                        .shadow(color: (folderColor ?? .blue).opacity(0.12), radius: 3, y: 3)
                } else if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else {
                    Image(systemName: file.symbol).font(.system(size: 38, weight: .light)).foregroundStyle(.secondary)
                    if loading { ProgressView().controlSize(.small).offset(y: 32) }
                }
            }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .task(id: "\(file.id)|\(file.sha256 ?? file.updatedAt.ISO8601Format())") {
            guard !file.isFolder else { return }
            image = FilePreviewPipeline.shared.cached(file, api: api)
            loading = image == nil
            image = await FilePreviewPipeline.shared.load(file, api: api)
            loading = false
        }
        .contentShape(.interaction, Rectangle())
    }
}

enum FileColorTag: String, CaseIterable, Identifiable {
    case red, orange, yellow, green, blue, purple, pink, gray
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var color: Color {
        switch self {
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .blue: return .blue
        case .purple: return .purple
        case .pink: return .pink
        case .gray: return .gray
        }
    }
}

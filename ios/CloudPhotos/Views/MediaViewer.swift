import SwiftUI
import AVKit
import MapKit
import Observation

@MainActor @Observable final class PhotoPresentationActivity {
    static let shared = PhotoPresentationActivity()
    var active = false {
        didSet { RecentMediaCache.shared.setViewerOpen(active) }
    }
}

@MainActor final class PhotoSourceFrames {
    var values: [String: CGRect] = [:]
    private final class Preview {
        weak var image: UIImage?
        init(_ image: UIImage) { self.image = image }
    }
    private var previews: [String: Preview] = [:]
    func remember(_ image: UIImage?, for id: String) {
        if let image { previews[id] = Preview(image) } else { previews.removeValue(forKey: id) }
    }
    func preview(for id: String) -> UIImage? { previews[id]?.image }
}

struct PhotoViewerRequest: Identifiable {
    let id = UUID()
    let store: LibraryStore
    let items: [Media]
    var selectedID: String
    let sourceFrame: CGRect?
    let sourceFrames: PhotoSourceFrames
    let previewProvider: ((String) -> URL?)?
    var sourceImage: UIImage? = nil
}

/// An over-full-screen host preserves the real library underneath. UIKit's whole-
/// controller zoom/dismiss gesture is deliberately not installed on this host.
struct PhotoViewerPresenter: UIViewControllerRepresentable {
    @Binding var request: PhotoViewerRequest?
    func makeCoordinator() -> Coordinator { Coordinator(binding: $request) }
    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        return controller
    }
    func updateUIViewController(_ controller: UIViewController, context: Context) {
        context.coordinator.binding = $request
        if request == nil && context.coordinator.presentedID != nil { context.coordinator.close(); return }
        guard let request, context.coordinator.presentedID == nil, controller.view.window != nil else { return }
        context.coordinator.present(request, from: controller)
    }
    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) {
        coordinator.host?.dismiss(animated: false)
        if coordinator.host != nil { PhotoPresentationActivity.shared.active = false }
    }
    @MainActor final class Coordinator {
        var binding: Binding<PhotoViewerRequest?>
        var presentedID: UUID?
        var host: UIViewController?
        private var closing = false
        init(binding: Binding<PhotoViewerRequest?>) { self.binding = binding }
        func present(_ request: PhotoViewerRequest, from anchor: UIViewController) {
            closing = false
            presentedID = request.id
            PhotoPresentationActivity.shared.active = true
            let insets = anchor.view.window?.safeAreaInsets ?? .zero
            let viewer = MediaViewer(request: request, safeInsets: insets, onSelect: { [weak self] id in
                self?.binding.wrappedValue?.selectedID = id
            }, onClose: { [weak self] in
                self?.close()
            })
            let host = PhotoHostingController(rootView: viewer)
            host.modalPresentationStyle = .overFullScreen
            host.modalPresentationCapturesStatusBarAppearance = true
            host.isModalInPresentation = true
            host.view.backgroundColor = .clear
            host.view.isOpaque = false
            self.host = host
            var presenter = anchor
            while let parent = presenter.parent { presenter = parent }
            presenter.present(host, animated: false)
        }
        func close() {
            guard host != nil, !closing else { return }
            closing = true
            host?.dismiss(animated: false) {
                self.host = nil
                self.presentedID = nil
                self.closing = false
                self.binding.wrappedValue = nil
                PhotoPresentationActivity.shared.active = false
            }
        }
    }
}

private final class PhotoHostingController: UIHostingController<MediaViewer> {
    override var preferredStatusBarStyle: UIStatusBarStyle { traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent }
}

struct MediaViewer: View {
    let request: PhotoViewerRequest
    let onSelect: (String) -> Void
    let onClose: () -> Void
    @State private var selectedID: String
    @State private var requestedPage: PhotoPageSelection?
    @State private var safeInsets: UIEdgeInsets
    @State private var showsInfo = false
    @State private var showsAlbumPicker = false
    @State private var showsChrome = true
    @State private var shareURL: URL?
    @State private var downloading = false
    @State private var confirmsTrash = false
    @State private var deleting = false
    @State private var showsShare = false
    @State private var drag = CGSize.zero
    @State private var backdrop = 0.0
    @State private var pageOpacity = 0.0
    @State private var chromeOpacity = 0.0
    @State private var transition = PhotoTransitionDriver()
    @State private var surfaces = PhotoSurfaceRegistry()
    @State private var isClosing = false
    @State private var opening = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var store: LibraryStore { request.store }
    private var current: Media? { store.media.first { $0.id == selectedID } ?? request.items.first { $0.id == selectedID } }

    init(request: PhotoViewerRequest, safeInsets: UIEdgeInsets, onSelect: @escaping (String) -> Void, onClose: @escaping () -> Void) {
        self.request = request
        self.onSelect = onSelect
        self.onClose = onClose
        _selectedID = State(initialValue: request.selectedID)
        _safeInsets = State(initialValue: safeInsets)
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let viewport = mediaViewport(in: size)
            let progress = min(1, max(0, drag.height) / max(1, size.height * 0.55))
            ZStack {
                Color(uiColor: .systemBackground).opacity(backdrop * (1 - progress)).ignoresSafeArea().allowsHitTesting(false)
                PhotoPager(items: request.items, selectedID: $selectedID, selection: requestedPage,
                           surfaces: surfaces, reduceMotion: reduceMotion) { original, active in
                    let item = store.media.first { $0.id == original.id } ?? original
                    return AnyView(page(item: item, active: active, size: size, viewport: viewport).id(item.id))
                }
                .frame(width: size.width, height: size.height)
                .ignoresSafeArea()
                .clipped()
                .opacity(pageOpacity)
                .position(x: size.width / 2, y: size.height / 2)
                .allowsHitTesting(!isClosing && !opening)
                .transaction { if isClosing { $0.animation = nil; $0.disablesAnimations = true } }
                PhotoTransitionLayer(driver: transition)
                    .frame(width: size.width, height: size.height).allowsHitTesting(false).accessibilityHidden(true)
                chrome(size: size)
                    .opacity(showsChrome ? chromeOpacity * max(0, 1 - max(0, drag.height) / 100) : 0)
                    .allowsHitTesting(showsChrome && !isClosing && !opening && !surfaces.isPaging && drag == .zero)
            }
            .coordinateSpace(name: "photoViewer")
            .onAppear { transition.whenReady { open(size: transition.canvasSize ?? size) } }
            .accessibilityAction(.escape) { close(size: size) }
            .onChange(of: size) { _, _ in
                if opening { animateOpening(size: size, duration: 0.2) }
                drag = .zero
                if let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) {
                    safeInsets = window.safeAreaInsets
                }
            }
        }
        .ignoresSafeArea()
        .background(Color.clear)
        .onChange(of: selectedID) { _, id in
            if opening { finishOpening(immediately: true) }
            withoutAnimation { drag = .zero }
            onSelect(id)
        }
        .onDisappear { transition.cancel() }
        .task(id: selectedID) {
            guard let index = request.items.firstIndex(where: { $0.id == selectedID }), !request.items[index].isVideo else { return }
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            let item = request.items[index]
            _ = try? await ImagePipeline.shared.load(id: item.id, kind: "display", version: item.status, api: store.api)
            guard !Task.isCancelled else { return }
            let neighbours = [index + 1, index - 1].filter { request.items.indices.contains($0) }.map { request.items[$0] }
            await ImagePipeline.shared.prefetch(neighbours, api: store.api)
        }
        .sheet(isPresented: $showsInfo) {
            if let current { MediaInfoView(item: current).presentationDetents([.medium, .large]).presentationDragIndicator(.visible) }
        }
        .sheet(isPresented: $showsAlbumPicker) { AlbumPicker(store: store, mediaIDs: [selectedID]) {} }
        .confirmationDialog("Delete from Cloud?", isPresented: $confirmsTrash, titleVisibility: .visible) {
            Button("Delete from Cloud", role: .destructive) {
                deleting = true
                Task {
                    defer { deleting = false }
                    do { try await store.trash([selectedID]); onClose() }
                    catch { store.error = error.localizedDescription }
                }
            }
        } message: { Text(store.scope == .family ? "This Family copy will move to Family Recently Deleted for 30 days. Personal-library originals and copies in iPhone Photos are unaffected." : "This item will be removed from your library and shared albums. You can restore it from Recently Deleted for 30 days. The copy in iPhone Photos stays on your iPhone.") }
        .sheet(isPresented: $showsShare, onDismiss: {
            if let shareURL { try? FileManager.default.removeItem(at: shareURL.deletingLastPathComponent()) }
            shareURL = nil
        }) { if let shareURL { ShareSheet(url: shareURL) } }
        .alert("Couldn’t Complete Request", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("OK") { store.error = nil }
        } message: { Text(store.error ?? "") }
    }

    @ViewBuilder private func page(item: Media, active: Bool, size: CGSize, viewport: CGRect) -> some View {
        Group {
            if item.isVideo {
                VideoSurface(item: item, api: store.api, active: active,
                             controlsVisible: showsChrome && drag == .zero && !isClosing && !surfaces.isPaging,
                             interacting: drag != .zero || isClosing || surfaces.isPaging,
                             bottomClearance: safeInsets.bottom + 148, surfaces: surfaces,
                             onTap: { withAnimation(.easeInOut(duration: 0.18)) { showsChrome.toggle() } },
                             onDrag: updateDrag,
                             onDragEnd: { translation, velocity in endDrag(translation, velocity: velocity, size: size) },
                             onInfo: { showsInfo = true })
            } else {
                PhotoSurface(item: item, api: store.api, fallbackURL: request.previewProvider?(item.id),
                             active: active, viewport: viewport, surfaces: surfaces,
                             onTap: { withAnimation(.easeInOut(duration: 0.18)) { showsChrome.toggle() } },
                             onDrag: updateDrag,
                             onDragEnd: { translation, velocity in endDrag(translation, velocity: velocity, size: size) },
                             onInfo: { showsInfo = true })
                    .scaleEffect(active ? photoScale(size: size) : 1).offset(active ? drag : .zero)
            }
        }.frame(width: size.width, height: size.height).ignoresSafeArea()
    }

    private func chrome(size: CGSize) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button { close(size: size) } label: { Image(systemName: "chevron.left").font(.system(size: 23, weight: .semibold)).frame(width: 46, height: 46).photosGlass(Circle()) }
                    .accessibilityLabel("Close photo")
                Spacer()
                if let current {
                    VStack(spacing: 2) {
                        Text(Calendar.current.isDateInToday(current.capturedAt) ? "Today" : current.capturedAt.formatted(.dateTime.month(.abbreviated).day().year())).font(.subheadline.weight(.semibold))
                        Text(current.capturedAt.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }.padding(.horizontal, 22).padding(.vertical, 8).photosGlass(Capsule())
                }
                Spacer()
                Menu {
                    Button("Info", systemImage: "info.circle") { showsInfo = true }
                    if current?.canAddToAlbum == true { Button("Add to Album", systemImage: "rectangle.stack.badge.plus") { showsAlbumPicker = true } }
                    if let current { Button("Share Original", systemImage: "square.and.arrow.up") { share(current) }.disabled(downloading) }
                    if let current, store.canRemove(current) && store.mediaTrashEnabled {
                        Button("Delete from Cloud", systemImage: "trash", role: .destructive) { confirmsTrash = true }.disabled(deleting)
                    }
                } label: { Image(systemName: "ellipsis").font(.title3).frame(width: 46, height: 46).photosGlass(Circle()) }
            }
            .frame(height: 50)
            .padding(.leading, max(18, safeInsets.left + 12)).padding(.trailing, max(18, safeInsets.right + 12)).padding(.top, safeInsets.top + 8)
            Spacer(minLength: 0)
            if let current {
                VStack(spacing: 14) {
                    filmstrip
                    HStack {
                        Button { share(current) } label: {
                            Group { if downloading { ProgressView() } else { Image(systemName: "square.and.arrow.up") } }
                                .frame(width: 48, height: 48).photosGlass(Circle())
                        }.disabled(downloading).accessibilityLabel("Share original")
                        Spacer()
                        HStack(spacing: 0) {
                            if current.canFavorite {
                                Button { Task { await store.toggleFavorite(current) } } label: {
                                    Image(systemName: current.favorite ? "heart.fill" : "heart").contentTransition(.symbolEffect(.replace)).frame(width: 56, height: 48)
                                }.accessibilityLabel("Favourite")
                            }
                            Button { showsInfo = true } label: { Image(systemName: "info.circle").frame(width: 56, height: 48) }.accessibilityLabel("Photo information")
                        }.photosGlass(Capsule())
                        Spacer()
                        if store.canRemove(current) && store.mediaTrashEnabled {
                            Button(role: .destructive) { confirmsTrash = true } label: {
                                Group { if deleting { ProgressView() } else { Image(systemName: "trash") } }
                                    .frame(width: 48, height: 48).photosGlass(Circle())
                            }.disabled(deleting).accessibilityLabel("Delete from cloud").tint(.primary)
                        } else { Color.clear.frame(width: 48, height: 48) }
                    }
                    .font(.system(size: 22)).padding(.horizontal, 28)
                }.padding(.bottom, safeInsets.bottom + 10)
            }
        }.foregroundStyle(Color.primary)
    }

    private var filmstrip: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 2) {
                    ForEach(request.items) { item in
                        Button { requestedPage = PhotoPageSelection(mediaID: item.id) } label: {
                            CloudImage(id: item.id, api: store.api, version: store.media.first { $0.id == item.id }?.status ?? item.status, fallbackURL: request.previewProvider?(item.id))
                                .frame(width: filmstripWidth(item), height: selectedID == item.id ? 40 : 32)
                                .clipShape(RoundedRectangle(cornerRadius: 3)).padding(.horizontal, selectedID == item.id ? 5 : 0)
                                .opacity(selectedID == item.id ? 1 : 0.7)
                        }.buttonStyle(.plain).id(item.id).accessibilityLabel(item.capturedAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }.padding(.horizontal, 28).frame(height: 44)
            }
            .scrollIndicators(.hidden)
            .onAppear { reader.scrollTo(selectedID, anchor: .center) }
            .onChange(of: selectedID) { _, id in withAnimation(.snappy) { reader.scrollTo(id, anchor: .center) } }
        }.frame(height: 44)
    }

    private func filmstripWidth(_ item: Media) -> CGFloat {
        let ratio = CGFloat(max(1, item.width ?? 3)) / CGFloat(max(1, item.height ?? 4))
        let selected = selectedID == item.id
        return min(selected ? 58 : 48, max(selected ? 20 : 16, (selected ? 40 : 32) * ratio))
    }

    private func cachedImage(_ item: Media) -> UIImage? {
        ImagePipeline.shared.cached(id: item.id, kind: "display", version: item.status, api: store.api)
        ?? ImagePipeline.shared.cached(id: item.id, version: item.status, api: store.api)
        ?? request.previewProvider?(item.id).flatMap { UIImage(contentsOfFile: $0.path) }
    }
    private func mediaViewport(in size: CGSize) -> CGRect {
        // Keep this area stable when the controls fade, so tapping a photo doesn't
        // resize the pager or reset a pinch. Both transitions use this same rect.
        let top = min(size.height, safeInsets.top + 58)
        let bottom = max(top + 1, size.height - safeInsets.bottom - 116)
        return CGRect(x: 0, y: top, width: size.width, height: max(1, bottom - top))
    }
    private func fitted(_ image: UIImage, in viewport: CGRect) -> CGRect {
        let scale = min(viewport.width / max(1, image.size.width), viewport.height / max(1, image.size.height))
        let fitted = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return CGRect(x: viewport.midX - fitted.width / 2, y: viewport.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
    }
    private func withoutAnimation(_ action: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, action)
    }
    private func finishOpening(immediately: Bool = false) {
        opening = false
        withoutAnimation { pageOpacity = 1; backdrop = 1; chromeOpacity = 1 }
        if immediately { transition.cancel() } else { transition.fadeOut() }
    }
    private func open(size: CGSize) {
        guard backdrop == 0, !isClosing else { return }
        let captured = request.sourceImage ?? current.flatMap(cachedImage)
        if !reduceMotion, current != nil {
            let image = captured ?? openingPlaceholder()
            let source = request.sourceFrames.values[selectedID] ?? request.sourceFrame
                ?? CGRect(x: size.width / 2 - 36, y: size.height / 2 - 36, width: 72, height: 72)
            if transition.show(image, at: source) {
                opening = true
                withAnimation(.easeOut(duration: 0.25)) { backdrop = 1; chromeOpacity = 1 }
                animateOpening(size: size, duration: 0.34)
                return
            }
        }
        pageOpacity = 1
        withAnimation(.easeOut(duration: 0.18)) { backdrop = 1; chromeOpacity = 1 }
    }
    private func openingPlaceholder() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { context in
            UIColor.tertiarySystemFill.setFill(); context.cgContext.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
    }
    private func animateOpening(size: CGSize, duration: TimeInterval) {
        guard opening, !isClosing, size.width > 1, size.height > 1, let current else { return }
        let area = current.isVideo ? CGRect(origin: .zero, size: size) : mediaViewport(in: size)
        let image = request.sourceImage ?? cachedImage(current)
        let width = CGFloat(current.width ?? Int(image?.size.width ?? 3))
        let height = CGFloat(current.height ?? Int(image?.size.height ?? 4))
        let scale = min(area.width / max(1, width), area.height / max(1, height))
        let target = CGRect(x: area.midX - width * scale / 2, y: area.midY - height * scale / 2, width: width * scale, height: height * scale)
        transition.animate(to: target, radius: 0, duration: duration, spring: true) {
            guard opening, !isClosing else { return }
            finishOpening()
        }
    }
    private func photoScale(size: CGSize) -> CGFloat { 1 - min(0.35, max(0, drag.height) / max(1, size.height * 1.6)) }
    private func updateDrag(_ value: CGSize) {
        guard !isClosing, !surfaces.isPaging else { return }
        if opening { finishOpening(immediately: true) }
        drag = CGSize(width: value.width * 0.85, height: max(0, value.height))
    }
    private func endDrag(_ value: CGSize, velocity: CGFloat, size: CGSize) {
        guard !isClosing else { return }
        if value.height > 110 || (value.height > 24 && velocity > 700) { close(size: size) }
        else { withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { drag = .zero } }
    }
    private func close(size: CGSize) {
        guard !isClosing, !surfaces.isPaging else { return }
        let wasOpening = opening
        isClosing = true
        opening = false
        if !reduceMotion, current?.isVideo == true {
            let source = request.sourceFrames.values[selectedID]
            let visible = source.map { $0.width > 0 && $0.intersects(CGRect(origin: .zero, size: size)) } ?? false
            if surfaces.dismissVideo(for: selectedID, to: visible ? source : nil, duration: 0.26, completion: onClose) {
                transition.cancel()
                withAnimation(.easeInOut(duration: 0.26)) { backdrop = 0; chromeOpacity = 0 }
                return
            }
        }
        // Capture the actual displayed preview and its transformed position. A
        // cache lookup can return a different resolution while a swipe finishes.
        let rendered = surfaces.photo(for: selectedID)
        let image = rendered?.image ?? current.flatMap(cachedImage)
        if !reduceMotion, let image {
            let fit = fitted(image, in: current?.isVideo == true ? CGRect(origin: .zero, size: size) : mediaViewport(in: size))
            let scale = photoScale(size: size)
            let dragged = fit.insetBy(dx: fit.width * (1 - scale) / 2, dy: fit.height * (1 - scale) / 2).offsetBy(dx: drag.width, dy: drag.height)
            let start = (wasOpening ? transition.visiblePhoto : nil) ?? rendered ?? PhotoRender(image: image, frame: dragged)
            guard transition.show(start.image, at: start.frame, radius: 0) else { fadeClosed(); return }
            // Hide the UIKit photo immediately and retain the drag. Resetting it
            // here can flash the faded controls/backdrop back to full opacity.
            surfaces.hide(selectedID)
            withoutAnimation { pageOpacity = 0 }
            animateClosed(from: start.frame, size: size)
        } else { fadeClosed() }
    }
    private func animateClosed(from frame: CGRect, size: CGSize) {
        let source = request.sourceFrames.values[selectedID]
        let visible = source.map { $0.width > 0 && $0.intersects(CGRect(origin: .zero, size: size)) } ?? false
        withAnimation(.easeInOut(duration: 0.26)) { backdrop = 0; chromeOpacity = 0 }
        transition.animate(to: visible ? source! : frame.offsetBy(dx: 0, dy: size.height * 0.35),
                           radius: 3, opacity: visible ? 1 : 0, duration: 0.26) { onClose() }
    }
    private func fadeClosed() {
        transition.cancel()
        withAnimation(.easeOut(duration: 0.18), completionCriteria: .removed) {
            backdrop = 0; chromeOpacity = 0; pageOpacity = 0
        } completion: {
            onClose()
        }
    }
    private func share(_ item: Media) {
        downloading = true
        Task {
            defer { downloading = false }
            do { shareURL = try await store.api.download(item); showsShare = true }
            catch { store.error = error.localizedDescription }
        }
    }
}

private struct PhotoPageSelection: Identifiable {
    let id = UUID()
    let mediaID: String
}

/// UIKit owns interactive progress and commits selection only when paging ends.
/// SwiftUI updates must not reset an outgoing image or stop its player mid-swipe.
private struct PhotoPager: UIViewControllerRepresentable {
    let items: [Media]
    @Binding var selectedID: String
    let selection: PhotoPageSelection?
    let surfaces: PhotoSurfaceRegistry
    let reduceMotion: Bool
    let content: (Media, Bool) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                         options: [.interPageSpacing: 14])
        pager.view.backgroundColor = .clear
        pager.view.isOpaque = false
        pager.view.clipsToBounds = true
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        context.coordinator.pager = pager
        if let page = context.coordinator.host(selectedID) {
            pager.setViewControllers([page], direction: .forward, animated: false)
        }
        surfaces.onZoomChange = { [weak coordinator = context.coordinator] in coordinator?.updatePagingLock() }
        return pager
    }
    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.refreshHosts()
        if let selection, selection.id != coordinator.handledSelection {
            coordinator.handledSelection = selection.id
            // Start outside SwiftUI's representable update transaction. UIKit's
            // completion/delegate callbacks own the observable paging state.
            DispatchQueue.main.async { [weak coordinator] in
                coordinator?.navigate(to: selection.mediaID)
            }
        }
        coordinator.updatePagingLock()
    }
    static func dismantleUIViewController(_ pager: UIPageViewController, coordinator: Coordinator) {
        coordinator.stopped = true
        coordinator.parent.surfaces.onZoomChange = nil
        pager.delegate = nil; pager.dataSource = nil
    }
    final class Host: UIHostingController<AnyView> {
        let mediaID: String
        init(mediaID: String, rootView: AnyView) {
            self.mediaID = mediaID
            super.init(rootView: rootView)
            safeAreaRegions = []
            view.backgroundColor = .clear
            view.isOpaque = false
        }
        @MainActor required dynamic init?(coder aDecoder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PhotoPager
        weak var pager: UIPageViewController?
        var handledSelection: UUID?
        var stopped = false
        private var currentID: String
        private var transitioning = false
        private var pendingID: String?
        private var hosts: [String: Host] = [:]
        private let indices: [String: Int]
        init(parent: PhotoPager) {
            self.parent = parent; currentID = parent.selectedID
            indices = Dictionary(uniqueKeysWithValues: parent.items.enumerated().map { ($0.element.id, $0.offset) })
        }
        func host(_ id: String) -> Host? {
            if let existing = hosts[id] { return existing }
            guard let index = indices[id] else { return nil }
            let page = Host(mediaID: id, rootView: parent.content(parent.items[index], id == currentID))
            hosts[id] = page
            return page
        }
        func refreshHosts() {
            guard !stopped else { return }
            for (id, host) in hosts {
                guard let index = indices[id] else { continue }
                host.rootView = parent.content(parent.items[index], id == currentID)
            }
        }
        func updatePagingLock() {
            guard !stopped, !transitioning, let pager else { return }
            let enabled = parent.surfaces.canPage(currentID)
            for case let scroll as UIScrollView in pager.view.subviews {
                if scroll.isScrollEnabled != enabled { scroll.isScrollEnabled = enabled }
            }
        }
        func navigate(to id: String) {
            guard !stopped, let index = indices[id], let current = indices[currentID] else { return }
            guard !transitioning else { pendingID = id; return }
            guard id != currentID else { return }
            guard let page = host(id), let pager else { return }
            transitioning = true; parent.surfaces.isPaging = true
            pager.setViewControllers([page], direction: index > current ? .forward : .reverse, animated: !parent.reduceMotion) { [weak self] finished in
                guard let self, !self.stopped else { return }
                if finished { self.commit(id) }
                self.finishTransition()
            }
        }
        private func commit(_ id: String) {
            currentID = id
            var transaction = Transaction(animation: nil); transaction.disablesAnimations = true
            withTransaction(transaction) { parent.selectedID = id }
        }
        private func finishTransition() {
            transitioning = false; parent.surfaces.isPaging = false
            refreshHosts()
            if let center = indices[currentID] {
                let keep = Set([center - 1, center, center + 1].filter { parent.items.indices.contains($0) }.map { parent.items[$0].id })
                hosts = hosts.filter { keep.contains($0.key) }
            }
            updatePagingLock()
            if let id = pendingID { pendingID = nil; navigate(to: id) }
        }
        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let page = viewController as? Host, let index = indices[page.mediaID], index > 0 else { return nil }
            return host(parent.items[index - 1].id)
        }
        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let page = viewController as? Host, let index = indices[page.mediaID], index + 1 < parent.items.count else { return nil }
            return host(parent.items[index + 1].id)
        }
        func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
            transitioning = true; parent.surfaces.isPaging = true
        }
        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard !stopped else { return }
            if completed, let page = pageViewController.viewControllers?.first as? Host { commit(page.mediaID) }
            finishTransition()
        }
    }
}

private struct PhotoRender {
    let image: UIImage
    let frame: CGRect
}

/// UIKit owns the transition image throughout a dismissal. Installing a new
/// SwiftUI Image and resetting the drag in one transaction can flash the pager.
@MainActor private final class PhotoTransitionDriver {
    weak var view: PhotoTransitionView?
    private var generation = 0
    private var readiness: (() -> Void)?
    var canvasSize: CGSize? { view?.bounds.size }
    func whenReady(_ action: @escaping () -> Void) {
        readiness = action
        reportReady()
    }
    func reportReady() {
        guard let view, view.window != nil, view.bounds.width > 0, view.bounds.height > 0,
              let action = readiness else { return }
        readiness = nil
        action()
    }
    var visiblePhoto: PhotoRender? {
        guard let view, !view.imageView.isHidden, view.imageView.alpha > 0.01,
              let image = view.imageView.image else { return nil }
        let frame = view.imageView.layer.presentation()?.frame ?? view.imageView.frame
        return PhotoRender(image: image, frame: view.convert(frame, to: view.window))
    }
    @discardableResult func show(_ image: UIImage, at frame: CGRect, radius: CGFloat = 3) -> Bool {
        guard let view else { return false }
        generation += 1
        view.imageView.layer.removeAllAnimations()
        UIView.performWithoutAnimation {
            view.imageView.image = image
            view.imageView.frame = view.convert(frame, from: view.window)
            view.imageView.layer.cornerRadius = radius
            view.imageView.alpha = 1
            view.imageView.isHidden = false
            view.layoutIfNeeded()
        }
        return true
    }
    func animate(to frame: CGRect, radius: CGFloat, opacity: CGFloat = 1, duration: TimeInterval,
                 spring: Bool = false, completion: @escaping () -> Void) {
        guard let view else { completion(); return }
        generation += 1
        let token = generation
        let changes = {
            view.imageView.frame = view.convert(frame, from: view.window)
            view.imageView.layer.cornerRadius = radius
            view.imageView.alpha = opacity
        }
        let finished: (Bool) -> Void = { [weak self] _ in
            guard self?.generation == token else { return }
            completion()
        }
        if spring {
            UIView.animate(withDuration: duration, delay: 0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0,
                           options: [.allowUserInteraction, .beginFromCurrentState], animations: changes, completion: finished)
        } else {
            UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState],
                           animations: changes, completion: finished)
        }
    }
    func fadeOut() {
        guard let view else { return }
        generation += 1
        let token = generation
        // Let the SwiftUI pager become visible underneath before releasing the
        // transition image. This also covers a thumbnail-to-display upgrade.
        UIView.animate(withDuration: 0.1, delay: 0.03, options: [.beginFromCurrentState, .allowUserInteraction]) {
            view.imageView.alpha = 0
        } completion: { [weak self] _ in
            guard self?.generation == token else { return }
            view.imageView.isHidden = true
            view.imageView.image = nil
        }
    }
    func cancel() {
        readiness = nil
        generation += 1
        view?.imageView.layer.removeAllAnimations()
        view?.imageView.isHidden = true
        view?.imageView.image = nil
    }
}

private final class PhotoTransitionView: UIView {
    let imageView = UIImageView()
    var onReady: (() -> Void)?
    private var scheduled = false
    override func didMoveToWindow() { super.didMoveToWindow(); scheduleReady() }
    override func layoutSubviews() { super.layoutSubviews(); scheduleReady() }
    private func scheduleReady() {
        guard !scheduled, window != nil, bounds.width > 0, bounds.height > 0 else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }; self.scheduled = false; self.onReady?()
        }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.isHidden = true
        addSubview(imageView)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct PhotoTransitionLayer: UIViewRepresentable {
    let driver: PhotoTransitionDriver
    func makeUIView(context: Context) -> PhotoTransitionView {
        let view = PhotoTransitionView()
        driver.view = view
        view.onReady = { [weak driver] in driver?.reportReady() }
        return view
    }
    func updateUIView(_ uiView: PhotoTransitionView, context: Context) { driver.view = uiView }
}

@MainActor @Observable private final class PhotoSurfaceRegistry {
    var isPaging = false
    @ObservationIgnored var onZoomChange: (() -> Void)?
    func canPage(_ id: String) -> Bool {
        guard let view = views[id]?.view else { return true }
        return !view.isZooming && view.zoomScale <= view.minimumZoomScale * 1.02
    }
    private final class Reference {
        weak var view: PhotoScrollView?
        init(_ view: PhotoScrollView) { self.view = view }
    }
    private var views: [String: Reference] = [:]
    private final class VideoReference {
        weak var view: InlinePlayerView?
        weak var playback: InlinePlayback?
        var poster: UIImage?
        init(view: InlinePlayerView, playback: InlinePlayback, poster: UIImage?) {
            self.view = view; self.playback = playback; self.poster = poster
        }
    }
    private var videos: [String: VideoReference] = [:]
    func register(_ view: PhotoScrollView, for id: String) { views[id] = Reference(view) }
    func registerVideo(_ view: InlinePlayerView, playback: InlinePlayback, poster: UIImage?, for id: String) {
        videos[id] = VideoReference(view: view, playback: playback, poster: poster)
    }
    func hide(_ id: String) { views[id]?.view?.isHidden = true; videos[id]?.view?.isHidden = true }
    func dismissVideo(for id: String, to target: CGRect?, duration: TimeInterval, completion: @escaping () -> Void) -> Bool {
        guard let video = videos[id], let view = video.view, view.window != nil,
              view.videoLayer.isReadyForDisplay else { return false }
        video.playback?.pauseForDismiss()
        return view.dismiss(to: target, duration: duration, completion: completion)
    }
    func photo(for id: String) -> PhotoRender? {
        guard let view = views[id]?.view, let image = view.imageView.image, let window = view.window else { return nil }
        view.layoutIfNeeded()
        let frame = view.imageView.convert(view.imageView.bounds, to: view)
        let visible = frame.intersection(view.bounds)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return nil }
        if view.zoomScale <= view.minimumZoomScale * 1.02 {
            return PhotoRender(image: image, frame: view.convert(frame, to: window))
        }
        // Closing with the back button while zoomed retains the exact visible crop.
        let format = UIGraphicsImageRendererFormat()
        format.scale = view.traitCollection.displayScale
        let crop = UIGraphicsImageRenderer(size: visible.size, format: format).image { _ in
            image.draw(in: frame.offsetBy(dx: -visible.minX, dy: -visible.minY))
        }
        return PhotoRender(image: crop, frame: view.convert(visible, to: window))
    }
}

private struct PhotoSurface: View {
    let item: Media
    let api: APIClient
    let fallbackURL: URL?
    let active: Bool
    let viewport: CGRect
    let surfaces: PhotoSurfaceRegistry
    let onTap: () -> Void
    let onDrag: (CGSize) -> Void
    let onDragEnd: (CGSize, CGFloat) -> Void
    let onInfo: () -> Void
    @State private var image: UIImage?
    @State private var error: String?
    @State private var attempt = 0
    init(item: Media, api: APIClient, fallbackURL: URL?, active: Bool, viewport: CGRect, surfaces: PhotoSurfaceRegistry,
         onTap: @escaping () -> Void, onDrag: @escaping (CGSize) -> Void, onDragEnd: @escaping (CGSize, CGFloat) -> Void, onInfo: @escaping () -> Void) {
        self.item = item; self.api = api; self.fallbackURL = fallbackURL
        self.active = active; self.viewport = viewport; self.surfaces = surfaces
        self.onTap = onTap; self.onDrag = onDrag; self.onDragEnd = onDragEnd; self.onInfo = onInfo
        _image = State(initialValue: ImagePipeline.shared.cached(id: item.id, kind: "display", version: item.status, api: api)
                       ?? ImagePipeline.shared.cached(id: item.id, version: item.status, api: api))
    }
    var body: some View {
        ZStack {
            if let image {
                ZoomablePhoto(id: item.id, image: image, active: active, viewport: viewport,
                              canvasSize: CGSize(width: CGFloat(item.width ?? Int(image.size.width)), height: CGFloat(item.height ?? Int(image.size.height))), surfaces: surfaces,
                              onTap: onTap, onDrag: onDrag, onDragEnd: onDragEnd, onInfo: onInfo)
            } else {
                Color.clear.contentShape(Rectangle())
                    .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { value in
                        if value.translation.height > 0 && abs(value.translation.height) > abs(value.translation.width) * 1.25 { onDrag(value.translation) }
                    }.onEnded { value in onDragEnd(value.translation, value.velocity.height) })
                if let error {
                    ContentUnavailableView { Label("Preview Unavailable", systemImage: "photo") } description: { Text(error) }
                        actions: { Button("Try Again") { attempt += 1 }.buttonStyle(.bordered) }
                } else { ProgressView().tint(Color.primary).allowsHitTesting(false) }
            }
        }
        .task(id: "\(active)-\(item.status)-\(attempt)") {
            guard active else {
                // Retain a detailed image while it slides out; never replace it
                // with an evicted thumbnail before the page transition finishes.
                if image == nil {
                    image = ImagePipeline.shared.cached(id: item.id, kind: "display", version: item.status, api: api)
                        ?? ImagePipeline.shared.cached(id: item.id, version: item.status, api: api)
                    if image == nil { image = try? await ImagePipeline.shared.load(id: item.id, kind: "thumb", version: item.status, api: api) }
                }
                return
            }
            error = nil
            if image == nil, let fallbackURL { image = await Task.detached(priority: .utility) { UIImage(contentsOfFile: fallbackURL.path) }.value }
            if let cached = await ImagePipeline.shared.localDisplay(item, api: api) {
                if !Task.isCancelled { image = cached }
                return
            }
            do {
                if let screen = try? await ImagePipeline.shared.load(id: item.id, kind: "screen", version: item.status, api: api) {
                    try Task.checkCancellation()
                    image = screen
                }
                let detailed = try await ImagePipeline.shared.load(id: item.id, kind: "display", version: item.status, api: api)
                try Task.checkCancellation()
                image = detailed
            }
            catch is CancellationError { }
            catch { if !Task.isCancelled { self.error = item.processingError ?? (item.status == "processing" ? "Your original is saved. Its preview is still being prepared." : error.localizedDescription) } }
        }
    }
}

private final class PlaybackResources {
    var player: AVPlayer?
    var observations: [NSKeyValueObservation] = []
    var notifications: [NSObjectProtocol] = []
    var clock: Any?
    func release() {
        player?.pause()
        if let clock { player?.removeTimeObserver(clock) }
        clock = nil
        observations.removeAll()
        notifications.forEach { NotificationCenter.default.removeObserver($0) }
        notifications.removeAll()
        player?.currentItem?.asset.cancelLoading()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
    deinit { release() }
}

@MainActor @Observable
private final class InlinePlayback {
    var player: AVPlayer?
    var loading = false
    var hasFrame = false
    var error: String?
    var time = 0.0
    var duration = 0.0
    var playing = false
    var muted = true
    var playRequested: Bool { wantsPlayback }
    private var active = false
    private var dismissing = false
    private var wantsPlayback = true
    private var scrubbing = false
    private var generation = 0
    private var recoveries = 0
    private let resources = PlaybackResources()
    private var recovery: Task<Void, Never>?

    func start(item: Media, api: APIClient) async {
        active = true
        dismissing = false
        generation += 1
        let version = generation
        loading = true
        error = nil
        duration = max(duration, item.duration ?? 0)
        do {
            let cached = await RecentMediaCache.shared.videoURL(item, api: api)
            let source: URL
            if let cached { source = cached }
            else {
                let ticket: PlaybackResponse = try await api.fetch("/api/media/\(item.id)/playback", method: "POST")
                source = try api.url(ticket.originalPath)
            }
            try Task.checkCancellation()
            guard active, !dismissing, version == generation else { return }
            let asset = AVURLAsset(url: source)
            let entry = AVPlayerItem(asset: asset)
            entry.preferredForwardBufferDuration = cached == nil ? 5 : 0
            let playback = AVPlayer(playerItem: entry)
            playback.automaticallyWaitsToMinimizeStalling = true
            playback.isMuted = muted
            player = playback
            resources.player = playback
            resources.observations = [
                entry.observe(\.status, options: [.initial, .new]) { [weak self, weak playback] entry, _ in
                    Task { @MainActor in
                        guard let self, let playback, self.player === playback else { return }
                        if entry.status == .readyToPlay {
                            if entry.duration.seconds.isFinite { self.duration = max(0, entry.duration.seconds) }
                            self.seek(to: self.time)
                        } else if entry.status == .failed {
                            self.error = "Video unavailable. Try again."
                            self.scheduleRecovery(item: item, api: api, immediate: true)
                        }
                    }
                },
                playback.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] playback, _ in
                    Task { @MainActor in
                        guard let self, self.player === playback else { return }
                        self.playing = playback.timeControlStatus == .playing
                        self.loading = playback.currentItem?.status != .readyToPlay || (self.wantsPlayback && playback.timeControlStatus == .waitingToPlayAtSpecifiedRate)
                        if self.playing { self.recovery?.cancel(); self.recovery = nil; self.error = nil }
                        else if self.loading { self.scheduleRecovery(item: item, api: api, immediate: false) }
                    }
                }
            ]
            resources.clock = playback.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self, weak playback] value in
                Task { @MainActor in
                    guard let self, let playback, self.player === playback, !self.scrubbing else { return }
                    if value.seconds.isFinite { self.time = max(0, value.seconds) }
                }
            }
            resources.notifications = [
                NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: entry, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.wantsPlayback = false; self?.playing = false; self?.loading = false }
                },
                NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: entry, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.scheduleRecovery(item: item, api: api, immediate: false) }
                }
            ]
        } catch is CancellationError { }
        catch { if active, version == generation { loading = false; self.error = error.localizedDescription } }
    }
    func suspend() {
        active = false
        generation += 1
        recovery?.cancel(); recovery = nil
        releasePlayer()
    }
    func pauseForDismiss() {
        active = false; dismissing = true; generation += 1
        recovery?.cancel(); recovery = nil
        player?.pause()
    }
    private func releasePlayer() {
        resources.release()
        player = nil
        hasFrame = false
        playing = false
        loading = false
    }
    func togglePlayback() {
        guard !dismissing else { return }
        wantsPlayback.toggle()
        if wantsPlayback {
            if duration > 0, time >= duration - 0.1 { time = 0; seek(to: 0) }
            else { player?.play() }
        } else { player?.pause(); loading = false; recovery?.cancel(); recovery = nil }
    }
    func toggleMute() { muted.toggle(); player?.isMuted = muted }
    func scrub(_ editing: Bool) {
        guard !dismissing else { return }
        scrubbing = editing
        if editing { player?.pause() }
        else { seek(to: time) }
    }
    private func seek(to seconds: Double) {
        guard let player else { return }
        let destination = CMTime(seconds: max(0, min(seconds, duration > 0 ? duration : seconds)), preferredTimescale: 600)
        player.seek(to: destination, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] _ in
            Task { @MainActor in
                guard let self, let player, self.active, self.player === player else { return }
                self.loading = false
                if self.wantsPlayback { player.play() }
            }
        }
    }
    private func scheduleRecovery(item: Media, api: APIClient, immediate: Bool) {
        guard active, wantsPlayback, recovery == nil else { return }
        let version = generation
        recovery = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(immediate ? 1 : 15)) } catch { return }
            guard let self, self.active, self.generation == version, !self.playing else { return }
            self.recovery = nil
            guard self.recoveries < 2 else {
                self.loading = false
                self.error = "Playback interrupted. Check your connection and try again."
                return
            }
            self.recoveries += 1
            self.releasePlayer()
            await self.start(item: item, api: api)
        }
    }
    func retry(item: Media, api: APIClient) async {
        recoveries = 0
        wantsPlayback = true
        recovery?.cancel(); recovery = nil
        releasePlayer()
        await start(item: item, api: api)
    }

}

/// Keep the same AVPlayerLayer, its bounds and its rendering hierarchy for the
/// entire drag/dismiss. Only this surrounding view's transform and crop animate.
private final class VideoCanvas: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
private final class InlinePlayerView: UIView {
    private let surface = UIView()
    private let posterView = UIImageView()
    private let canvas = VideoCanvas()
    private let crop = CAShapeLayer()
    private var lastSize = CGSize.zero
    var active = false
    private(set) var dismissing = false
    var videoLayer: AVPlayerLayer { canvas.videoLayer }
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear; isOpaque = false
        surface.backgroundColor = .clear; surface.isOpaque = false
        canvas.backgroundColor = .clear; canvas.isOpaque = false
        posterView.contentMode = .scaleAspectFit
        posterView.isUserInteractionEnabled = false
        surface.layer.allowsEdgeAntialiasing = false
        crop.fillColor = UIColor.black.cgColor
        surface.layer.mask = crop
        surface.addSubview(posterView); surface.addSubview(canvas); addSubview(surface)
        videoLayer.backgroundColor = UIColor.clear.cgColor
        videoLayer.videoGravity = .resizeAspect
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard !dismissing, bounds.size != lastSize, bounds.width > 0, bounds.height > 0 else { return }
        lastSize = bounds.size
        CATransaction.begin(); CATransaction.setDisableActions(true)
        surface.transform = .identity
        surface.frame = bounds
        canvas.frame = surface.bounds
        posterView.frame = surface.bounds
        crop.frame = surface.bounds
        crop.path = cropPath(surface.bounds, radius: 0)
        CATransaction.commit()
    }
    func setPoster(_ image: UIImage?) {
        guard !dismissing else { return }
        posterView.image = image
        updatePosterVisibility()
    }
    func updatePosterVisibility() {
        guard !dismissing else { return }
        posterView.isHidden = videoLayer.isReadyForDisplay
    }
    func showDrag(_ translation: CGSize) {
        guard active, !dismissing else { return }
        surface.layer.removeAnimation(forKey: "transform")
        let scale = 1 - min(0.35, max(0, translation.height) / max(1, bounds.height * 1.6))
        UIView.performWithoutAnimation {
            surface.transform = CGAffineTransform(translationX: translation.width * 0.85, y: max(0, translation.height)).scaledBy(x: scale, y: scale)
        }
    }
    func resetDrag(animated: Bool) {
        guard !dismissing else { return }
        if animated {
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) { self.surface.transform = .identity }
        } else { UIView.performWithoutAnimation { surface.transform = .identity } }
    }
    func dismiss(to globalTarget: CGRect?, duration: TimeInterval, completion: @escaping () -> Void) -> Bool {
        let source = videoLayer.videoRect
        guard !dismissing, window != nil, source.width > 0, source.height > 0 else { return false }
        dismissing = true
        let current = canvas.convert(source, to: self)
        let target = globalTarget.map { convert($0, from: window) }
            ?? current.offsetBy(dx: 0, dy: bounds.height * 0.3)
        let scale = max(target.width / source.width, target.height / source.height)
        let sourceCenter = CGPoint(x: surface.center.x + (source.midX - surface.bounds.midX) * scale,
                                   y: surface.center.y + (source.midY - surface.bounds.midY) * scale)
        let transform = CGAffineTransform(translationX: target.midX - sourceCenter.x, y: target.midY - sourceCenter.y)
            .scaledBy(x: scale, y: scale)
        let endCrop = CGRect(x: source.midX - target.width / scale / 2, y: source.midY - target.height / scale / 2,
                             width: target.width / scale, height: target.height / scale)
        let previousPath = crop.presentation()?.path ?? crop.path
        let finalPath = cropPath(endCrop, radius: globalTarget == nil ? 0 : 3 / scale)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        crop.path = finalPath
        CATransaction.commit()
        let cropping = CABasicAnimation(keyPath: "path")
        cropping.fromValue = previousPath; cropping.toValue = finalPath
        cropping.duration = duration; cropping.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        crop.add(cropping, forKey: "dismissCrop")
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.surface.transform = transform
            self.surface.alpha = globalTarget == nil ? 0 : 1
        } completion: { _ in completion() }
        return true
    }
    private func cropPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        // Identical path segments at both ends prevent a mask jump when the
        // starting rectangle has square corners and the thumbnail is rounded.
        let r = min(radius, rect.width / 2, rect.height / 2)
        let path = UIBezierPath()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), controlPoint: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), controlPoint: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), controlPoint: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), controlPoint: CGPoint(x: rect.minX, y: rect.minY))
        path.close()
        return path.cgPath
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
private struct InlinePlayerLayer: UIViewRepresentable {
    let id: String
    let playback: InlinePlayback
    let active: Bool
    let surfaces: PhotoSurfaceRegistry
    let poster: UIImage?
    let onDrag: (CGSize) -> Void
    let onDragEnd: (CGSize, CGFloat) -> Void
    let onInfo: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> InlinePlayerView {
        let view = InlinePlayerView()
        view.active = active
        surfaces.registerVideo(view, playback: playback, poster: poster, for: id)
        let vertical = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.verticalPan(_:)))
        vertical.delegate = context.coordinator; vertical.maximumNumberOfTouches = 1
        vertical.cancelsTouchesInView = false
        view.addGestureRecognizer(vertical)
        context.coordinator.observation = view.videoLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak playback, weak view] layer, _ in
            Task { @MainActor in
                guard view?.dismissing != true else { return }
                view?.updatePosterVisibility()
                playback?.hasFrame = layer.isReadyForDisplay
            }
        }
        return view
    }
    func updateUIView(_ view: InlinePlayerView, context: Context) {
        context.coordinator.parent = self
        guard !view.dismissing else { return }
        view.active = active
        if !active { view.resetDrag(animated: false) }
        if view.videoLayer.player !== playback.player { view.videoLayer.player = playback.player }
        view.setPoster(poster)
        surfaces.registerVideo(view, playback: playback, poster: poster, for: id)
    }
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: InlinePlayerLayer
        var observation: NSKeyValueObservation?
        private var downward = true
        init(parent: InlinePlayerLayer) { self.parent = parent }
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard parent.active, !parent.surfaces.isPaging, let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view as? InlinePlayerView, !view.dismissing else { return false }
            let velocity = pan.velocity(in: view.window)
            let direction = abs(velocity.x) + abs(velocity.y) > 1 ? velocity : pan.translation(in: view.window)
            return abs(direction.y) > abs(direction.x) * 1.25
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard otherGestureRecognizer is UIPanGestureRecognizer, let ancestor = otherGestureRecognizer.view,
                  ancestor is UIScrollView, let child = gestureRecognizer.view else { return false }
            return child === ancestor || child.isDescendant(of: ancestor)
        }
        @objc func verticalPan(_ gesture: UIPanGestureRecognizer) {
            guard parent.active, let view = gesture.view as? InlinePlayerView, !view.dismissing else { return }
            let translation = gesture.translation(in: view.window)
            let value = CGSize(width: translation.x, height: translation.y)
            switch gesture.state {
            case .began:
                let speed = gesture.velocity(in: view.window).y
                downward = abs(speed) > 1 ? speed > 0 : translation.y >= 0
                if downward { view.showDrag(value); parent.onDrag(value) }
            case .changed:
                if downward { view.showDrag(value); parent.onDrag(value) }
            case .ended:
                if downward {
                    parent.onDragEnd(value, gesture.velocity(in: view.window).y)
                    view.resetDrag(animated: true)
                } else if translation.y < -70 { parent.onInfo() }
            case .cancelled, .failed:
                if downward { parent.onDragEnd(.zero, 0); view.resetDrag(animated: true) }
            default: break
            }
        }
    }
}
private struct VideoSurface: View {
    let item: Media
    let api: APIClient
    let active: Bool
    let controlsVisible: Bool
    let interacting: Bool
    let bottomClearance: CGFloat
    let surfaces: PhotoSurfaceRegistry
    let onTap: () -> Void
    let onDrag: (CGSize) -> Void
    let onDragEnd: (CGSize, CGFloat) -> Void
    let onInfo: () -> Void
    @State private var playback = InlinePlayback()
    @State private var poster: UIImage?
    var body: some View {
        ZStack {
            InlinePlayerLayer(id: item.id, playback: playback, active: active, surfaces: surfaces, poster: poster,
                              onDrag: onDrag, onDragEnd: onDragEnd, onInfo: onInfo)
                .contentShape(Rectangle()).onTapGesture(perform: onTap)
            if playback.loading && !interacting { ProgressView().padding(16).photosGlass(Circle()).allowsHitTesting(false) }
            if let error = playback.error, !interacting {
                VStack(spacing: 12) {
                    Text(error).font(.footnote).multilineTextAlignment(.center)
                    Button("Try Again") { Task { await playback.retry(item: item, api: api) } }.buttonStyle(.bordered)
                }.padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18)).padding(30)
            }
            VStack {
                Spacer()
                HStack(spacing: 10) {
                    Button(action: playback.togglePlayback) { Image(systemName: playback.playRequested ? "pause.fill" : "play.fill").frame(width: 24, height: 28) }
                        .accessibilityLabel(playback.playRequested ? "Pause" : "Play")
                    VideoScrubber(value: $playback.time, duration: playback.duration, onEditing: playback.scrub)
                        .frame(height: 28)
                    Button(action: playback.toggleMute) { Image(systemName: playback.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 24, height: 28) }
                        .accessibilityLabel(playback.muted ? "Unmute" : "Mute")
                }.font(.system(size: 21)).foregroundStyle(Color.primary)
                    .padding(.horizontal, 16).padding(.vertical, 10).photosGlass(Capsule())
                    .padding(.horizontal, 28).padding(.bottom, bottomClearance)
                    .opacity(controlsVisible ? 1 : 0).allowsHitTesting(controlsVisible)
            }
        }
        .task(id: active) {
            if active { await playback.start(item: item, api: api) }
            else { playback.suspend() }
        }
        .task(id: active) {
            if poster != nil && !active { return }
            poster = ImagePipeline.shared.cached(id: item.id, kind: "display", version: item.status, api: api)
                ?? ImagePipeline.shared.cached(id: item.id, version: item.status, api: api)
            if poster == nil { poster = try? await ImagePipeline.shared.load(id: item.id, kind: "thumb", version: item.status, api: api) }
        }
        .onDisappear { playback.suspend() }
        .ignoresSafeArea()
    }
}

private struct VideoScrubber: View {
    @Binding var value: Double
    let duration: Double
    let onEditing: (Bool) -> Void
    @State private var seeking = false
    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 6)
            let progress = min(1, max(0, value / max(0.01, duration)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.2)).frame(height: 4)
                Capsule().fill(Color.primary.opacity(0.45)).frame(width: width * progress + 3, height: 4)
                if seeking { Circle().fill(Color.primary).frame(width: 6, height: 6).offset(x: width * progress) }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                if !seeking { seeking = true; onEditing(true) }
                value = min(1, max(0, (gesture.location.x - 3) / width)) * max(0, duration)
            }.onEnded { _ in seeking = false; onEditing(false) })
        }
        .accessibilityElement()
        .accessibilityLabel("Video position")
        .accessibilityValue("\(Int(max(0, value))) of \(Int(max(0, duration))) seconds")
        .accessibilityAdjustableAction { direction in
            onEditing(true)
            switch direction {
            case .increment: value = min(duration, value + 5)
            case .decrement: value = max(0, value - 5)
            @unknown default: break
            }
            onEditing(false)
        }
        .onDisappear { if seeking { seeking = false; onEditing(false) } }
    }
}

private struct ZoomablePhoto: UIViewRepresentable {
    let id: String
    let image: UIImage
    let active: Bool
    let viewport: CGRect
    let canvasSize: CGSize
    let surfaces: PhotoSurfaceRegistry
    let onTap: () -> Void
    let onDrag: (CGSize) -> Void
    let onDragEnd: (CGSize, CGFloat) -> Void
    let onInfo: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIView(context: Context) -> PhotoScrollView {
        let view = PhotoScrollView()
        view.delegate = context.coordinator
        view.configure(image: image, viewport: viewport, canvas: canvasSize)
        view.active = active
        surfaces.register(view, for: id)
        let double = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.singleTap))
        single.require(toFail: double)
        let vertical = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.verticalPan(_:)))
        vertical.delegate = context.coordinator
        vertical.maximumNumberOfTouches = 1
        vertical.cancelsTouchesInView = false
        view.panGestureRecognizer.require(toFail: vertical)
        view.addGestureRecognizer(vertical)
        view.addGestureRecognizer(double)
        view.addGestureRecognizer(single)
        return view
    }
    func updateUIView(_ uiView: PhotoScrollView, context: Context) {
        context.coordinator.parent = self
        uiView.configure(image: image, viewport: viewport, canvas: canvasSize)
        uiView.active = active
        surfaces.register(uiView, for: id)
    }
    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: ZoomablePhoto
        var downward = true
        init(parent: ZoomablePhoto) { self.parent = parent }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { (scrollView as? PhotoScrollView)?.imageView }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? PhotoScrollView)?.centerImage()
            parent.surfaces.onZoomChange?()
        }
        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) { parent.surfaces.onZoomChange?() }
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard parent.active, !parent.surfaces.isPaging, let pan = gestureRecognizer as? UIPanGestureRecognizer, let scroll = pan.view as? PhotoScrollView else { return false }
            let velocity = pan.velocity(in: scroll)
            let direction = abs(velocity.x) + abs(velocity.y) > 1 ? velocity : pan.translation(in: scroll)
            return scroll.zoomScale <= scroll.minimumZoomScale * 1.02 && abs(direction.y) > abs(direction.x) * 1.25
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            guard otherGestureRecognizer is UIPanGestureRecognizer, let parent = otherGestureRecognizer.view,
                  parent is UIScrollView, let child = gestureRecognizer.view else { return false }
            // Dynamic per-touch priority avoids horizontal paging stealing a vertical
            // dismiss, without accumulating dependencies on offscreen photo pages.
            return child === parent || child.isDescendant(of: parent)
        }
        @objc func verticalPan(_ gesture: UIPanGestureRecognizer) {
            let translation = gesture.translation(in: gesture.view?.window)
            let size = CGSize(width: translation.x, height: translation.y)
            switch gesture.state {
            case .began:
                let speed = gesture.velocity(in: gesture.view).y
                downward = abs(speed) > 1 ? speed > 0 : translation.y >= 0
                if downward { parent.onDrag(size) }
            case .changed:
                if downward { parent.onDrag(size) }
            case .ended:
                if downward { parent.onDragEnd(size, gesture.velocity(in: gesture.view).y) }
                else if translation.y < -70 { parent.onInfo() }
            case .cancelled, .failed:
                if downward { parent.onDragEnd(.zero, 0) }
            default: break
            }
        }
        @objc func singleTap() { parent.onTap() }
        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scroll = gesture.view as? PhotoScrollView else { return }
            if scroll.zoomScale > scroll.minimumZoomScale * 1.1 { scroll.setZoomScale(scroll.minimumZoomScale, animated: true) }
            else {
                let scale = scroll.minimumZoomScale * 2.5
                let point = gesture.location(in: scroll.imageView)
                let size = CGSize(width: scroll.bounds.width / scale, height: scroll.bounds.height / scale)
                scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}

private final class PhotoScrollView: UIScrollView {
    let imageView = UIImageView()
    var active = false
    private var lastSize = CGSize.zero
    private var viewport = CGRect.zero
    private var canvas = CGSize.zero
    private var needsFit = true
    private var fitting = false
    private struct Position { let zoom: CGFloat; let point: CGPoint }
    private var pendingPosition: Position?
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        automaticallyAdjustsScrollIndicatorInsets = false
        clipsToBounds = true
        bounces = false
        bouncesZoom = false
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.allowsEdgeAntialiasing = false
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = "Photo. Pinch or double tap to zoom. Pull down to close."
        addSubview(imageView)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(image: UIImage, viewport: CGRect, canvas: CGSize) {
        let reference = canvas.width > 0 && canvas.height > 0 ? canvas : image.size
        let longest = max(1, reference.width, reference.height)
        let stable = CGSize(width: reference.width / longest * 1024, height: reference.height / longest * 1024)
        let changed = self.viewport != viewport || self.canvas != stable
        if changed, pendingPosition == nil { pendingPosition = position() }
        imageView.image = image
        self.viewport = viewport
        self.canvas = stable
        if changed || lastSize == .zero { needsFit = true; setNeedsLayout() }
    }

    private func position() -> Position? {
        guard lastSize != .zero, imageView.bounds.width > 0, imageView.bounds.height > 0 else { return nil }
        let zoom = zoomScale / max(minimumZoomScale, 0.00001)
        guard zoom > 1.02 else { return Position(zoom: 1, point: CGPoint(x: 0.5, y: 0.5)) }
        let center = CGPoint(x: contentOffset.x + lastSize.width / 2, y: contentOffset.y + lastSize.height / 2)
        let point = imageView.convert(center, from: self)
        return Position(zoom: zoom, point: CGPoint(x: min(1, max(0, point.x / imageView.bounds.width)),
                                                  y: min(1, max(0, point.y / imageView.bounds.height))))
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard !fitting else { return }
        if (needsFit || lastSize != bounds.size), bounds.width > 0, bounds.height > 0, imageView.image != nil,
           canvas.width > 0, canvas.height > 0 {
            fitting = true
            let saved = pendingPosition ?? position()
            pendingPosition = nil
            lastSize = bounds.size
            needsFit = false
            UIView.performWithoutAnimation {
                let area = viewport.isEmpty ? CGRect(origin: .zero, size: bounds.size) : viewport
                let fit = min(area.width / canvas.width, area.height / canvas.height)
                minimumZoomScale = min(1, minimumZoomScale, fit)
                maximumZoomScale = max(1, maximumZoomScale, fit * 8)
                setZoomScale(1, animated: false)
                imageView.transform = .identity
                imageView.bounds = CGRect(origin: .zero, size: canvas)
                imageView.center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
                contentInset = .zero
                contentSize = canvas
                minimumZoomScale = fit
                maximumZoomScale = fit * 8
                setZoomScale(fit * min(8, max(1, saved?.zoom ?? 1)), animated: false)
                centerImage()
                if let saved, saved.zoom > 1.02 {
                    let point = imageView.convert(CGPoint(x: saved.point.x * canvas.width, y: saved.point.y * canvas.height), to: self)
                    let desired = CGPoint(x: point.x - bounds.width / 2, y: point.y - bounds.height / 2)
                    contentOffset = CGPoint(x: min(max(-contentInset.left, desired.x), max(-contentInset.left, contentSize.width - bounds.width + contentInset.right)),
                                            y: min(max(-contentInset.top, desired.y), max(-contentInset.top, contentSize.height - bounds.height + contentInset.bottom)))
                } else { contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top) }
            }
            fitting = false
        }
        centerImage()
    }
    func centerImage() {
        // Fit between the controls initially, but let a zoomed image cover the
        // whole window. The pager itself never changes size during a pinch.
        let area = viewport.isEmpty ? CGRect(origin: .zero, size: bounds.size) : viewport
        let spaceY = max(0, bounds.height - imageView.frame.height)
        let top = min(spaceY, max(0, area.midY - imageView.frame.height / 2))
        let spaceX = max(0, bounds.width - imageView.frame.width)
        let insets = UIEdgeInsets(top: top, left: spaceX / 2, bottom: spaceY - top, right: spaceX / 2)
        if contentInset != insets { contentInset = insets }
    }
}

struct MediaInfoView: View {
    let item: Media
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(item.capturedAt.formatted(date: .complete, time: .shortened)).font(.headline)
                    Text(item.filename).font(.subheadline).textSelection(.enabled)
                }
                Section("File Details") {
                    LabeledContent("Format", value: item.mediaType)
                    if let width = item.width, let height = item.height { LabeledContent("Dimensions", value: "\(width) × \(height)") }
                    LabeledContent("Size", value: item.sizeLabel)
                    if item.isVideo { LabeledContent("Duration", value: item.durationLabel) }
                    if let camera = item.camera { LabeledContent("Camera", value: camera) }
                    LabeledContent("Imported", value: item.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                if let coordinate = item.coordinate {
                    Section("Location") {
                        Map(initialPosition: .region(MKCoordinateRegion(center: coordinate, span: MKCoordinateSpan(latitudeDelta: 0.015, longitudeDelta: 0.015)))) {
                            Marker("Photo location", coordinate: coordinate)
                        }.frame(height: 200).listRowInsets(EdgeInsets())
                        Text(String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude)).font(.caption).textSelection(.enabled)
                        Button("Open in Maps", systemImage: "map") {
                            MKMapItem(placemark: MKPlacemark(coordinate: coordinate)).openInMaps()
                        }
                    }
                } else { Section { Text("No location saved in this file.").foregroundStyle(.secondary) } }
                Section("Original") {
                    Text("Your original file is stored unchanged on your cloud. Sharing downloads the original.").font(.footnote).foregroundStyle(.secondary)
                    LabeledContent("SHA-256") { Text(item.sha256).font(.caption.monospaced()).lineLimit(2).textSelection(.enabled) }
                    if let error = item.processingError { Text(error).font(.footnote).foregroundStyle(.orange) }
                }
            }.navigationTitle("Info").navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

import SwiftUI
import MapKit

struct PlacesView: View {
    let store: LibraryStore
    @State private var selectedIDs: [String] = []
    @State private var showsPhotos = false
    @State private var satellite = false
    @State private var columns = 3
    var body: some View {
        Group {
            if store.located.isEmpty {
                ContentUnavailableView("A World of Memories", systemImage: "map", description: Text("Photos and videos with saved GPS locations will appear here. Location data must be included in the original file."))
            } else {
                PhotoMap(items: store.located, satellite: satellite) { ids in
                    selectedIDs = ids
                    showsPhotos = true
                }
                .ignoresSafeArea(edges: [.top, .bottom])
                .overlay(alignment: .bottomLeading) {
                    Label("\(store.located.count) moments on the map", systemImage: "photo")
                        .font(.footnote.weight(.medium)).padding(12).background(.regularMaterial, in: Capsule()).padding()
                }
            }
        }
        .navigationTitle("Places").navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { satellite.toggle() } label: { Image(systemName: satellite ? "map" : "globe.americas.fill") }
                    .accessibilityLabel(satellite ? "Standard map" : "Satellite map")
            }
        }
        .navigationDestination(isPresented: $showsPhotos) {
            MediaGrid(store: store, title: "At This Location", items: store.media.filter { selectedIDs.contains($0.id) }, columns: $columns)
        }
    }
}

struct PlacesPreview: View {
    let items: [Media]
    var body: some View {
        PhotoMap(items: items, satellite: false) { _ in }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay {
                if items.isEmpty {
                    Text("No locations yet").font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial, in: Capsule())
                }
            }
    }
}

private final class PhotoAnnotation: NSObject, MKAnnotation {
    let item: Media
    var coordinate: CLLocationCoordinate2D { item.coordinate! }
    var title: String? { item.capturedAt.formatted(date: .abbreviated, time: .omitted) }
    init(item: Media) { self.item = item }
}

private struct PhotoMap: UIViewRepresentable {
    let items: [Media]
    let satellite: Bool
    let onSelect: ([String]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }
    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: "photo")
        map.register(MKMarkerAnnotationView.self, forAnnotationViewWithReuseIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier)
        map.showsUserLocation = false
        map.setRegion(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 20, longitude: 0),
                                        span: MKCoordinateSpan(latitudeDelta: 130, longitudeDelta: 300)), animated: false)
        return map
    }
    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.onSelect = onSelect
        map.mapType = satellite ? .hybrid : .standard
        let ids = Set(items.map(\.id))
        if ids != context.coordinator.ids {
            context.coordinator.ids = ids
            map.removeAnnotations(map.annotations)
            let annotations = items.map(PhotoAnnotation.init)
            map.addAnnotations(annotations)
            if !context.coordinator.fitted {
                context.coordinator.fitted = true
                if annotations.count == 1, let coordinate = annotations.first?.coordinate {
                    map.setRegion(MKCoordinateRegion(center: coordinate, span: MKCoordinateSpan(latitudeDelta: 0.1, longitudeDelta: 0.1)), animated: false)
                } else { map.showAnnotations(annotations, animated: false) }
            }
        }
    }
    final class Coordinator: NSObject, MKMapViewDelegate {
        var ids = Set<String>()
        var fitted = false
        var onSelect: ([String]) -> Void
        init(onSelect: @escaping ([String]) -> Void) { self.onSelect = onSelect }
        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if let cluster = annotation as? MKClusterAnnotation {
                let view = mapView.dequeueReusableAnnotationView(withIdentifier: MKMapViewDefaultClusterAnnotationViewReuseIdentifier, for: annotation) as! MKMarkerAnnotationView
                view.markerTintColor = .systemBlue
                view.glyphText = "\(cluster.memberAnnotations.count)"
                view.glyphImage = nil
                view.canShowCallout = false
                view.accessibilityLabel = "\(cluster.memberAnnotations.count) photos. Tap to view."
                return view
            }
            guard annotation is PhotoAnnotation else { return nil }
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: "photo", for: annotation) as! MKMarkerAnnotationView
            view.clusteringIdentifier = "photos"
            view.glyphText = nil
            view.glyphImage = UIImage(systemName: "photo.fill")
            view.markerTintColor = .systemBlue
            view.canShowCallout = false
            view.accessibilityLabel = "Photo location. Tap to view."
            return view
        }
        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            if let cluster = view.annotation as? MKClusterAnnotation {
                onSelect(cluster.memberAnnotations.compactMap { ($0 as? PhotoAnnotation)?.item.id })
            } else if let photo = view.annotation as? PhotoAnnotation {
                onSelect([photo.item.id])
            }
            if let annotation = view.annotation { mapView.deselectAnnotation(annotation, animated: false) }
        }
    }
}

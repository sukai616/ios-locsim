// MKMapView 的 SwiftUI 封装：支持点击地图移动大头针，以及由外部（收藏地点）程序化移动选点。

import SwiftUI
import MapKit
import AppKit

struct MapView: NSViewRepresentable {
    @Binding var pin: CLLocationCoordinate2D
    var focusToken: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.delegate = context.coordinator
        map.showsZoomControls = true
        map.showsCompass = true
        map.showsScale = true
        map.pointOfInterestFilter = .includingAll

        let ann = MKPointAnnotation()
        ann.coordinate = pin
        ann.title = "目标位置"
        map.addAnnotation(ann)

        let click = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleClick(_:)))
        map.addGestureRecognizer(click)

        context.coordinator.mapView = map
        context.coordinator.annotation = ann
        context.coordinator.lastFocus = focusToken

        map.setRegion(
            MKCoordinateRegion(center: pin, latitudinalMeters: 2000, longitudinalMeters: 2000),
            animated: false
        )
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if let ann = c.annotation {
            if abs(ann.coordinate.latitude - pin.latitude) > 1e-9 ||
                abs(ann.coordinate.longitude - pin.longitude) > 1e-9 {
                ann.coordinate = pin
            }
        }
        if c.lastFocus != focusToken {
            c.lastFocus = focusToken
            map.setRegion(
                MKCoordinateRegion(center: pin, latitudinalMeters: 1500, longitudinalMeters: 1500),
                animated: true
            )
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: MapView
        weak var mapView: MKMapView?
        var annotation: MKPointAnnotation?
        var lastFocus: Int

        init(_ parent: MapView) {
            self.parent = parent
            self.lastFocus = parent.focusToken
        }

        @objc func handleClick(_ gesture: NSClickGestureRecognizer) {
            guard let map = mapView else { return }
            let point = gesture.location(in: map)
            let coord = map.convert(point, toCoordinateFrom: map)
            DispatchQueue.main.async {
                self.parent.pin = coord
            }
        }
    }
}

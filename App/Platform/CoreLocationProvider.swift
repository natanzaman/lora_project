import CoreLocation
import Foundation
import MeshKit

/// The phone's GPS for `PhoneLocationSource`. "When in use" only: the app never asks for
/// background location (the node supplies the position while it feeds). Started and stopped by
/// `LocationSourceSelector`: on at launch, off only while MeshKit's location policy lets the paired
/// node feed "my location".
///
/// The manager lives on the main thread (its delegate callbacks arrive there).
final class CoreLocationProvider: NSObject, PhoneLocationProvider, CLLocationManagerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [Int: AsyncStream<LocationFix>.Continuation] = [:]
    private var nextId = 0
    private var manager: CLLocationManager?
    /// Metres the phone must move before a new fix; the field-test instance passes
    /// `kCLDistanceFilterNone`, so a phone standing still keeps delivering fixes.
    private let distanceFilter: CLLocationDistance

    init(distanceFilter: CLLocationDistance = 5) {
        self.distanceFilter = distanceFilter
        super.init()
    }

    func start() async {
        await MainActor.run {
            let manager = self.manager ?? CLLocationManager()
            if self.manager == nil {
                manager.delegate = self
                manager.desiredAccuracy = kCLLocationAccuracyBest
                manager.distanceFilter = distanceFilter
                self.manager = manager
            }
            if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
            manager.startUpdatingLocation()
        }
    }

    func stop() async {
        await MainActor.run { self.manager?.stopUpdatingLocation() }
    }

    func fixes() async -> AsyncStream<LocationFix> {
        var continuation: AsyncStream<LocationFix>.Continuation!
        let stream = AsyncStream<LocationFix> { continuation = $0 }
        let id = lock.withLock { () -> Int in
            let id = nextId
            nextId += 1
            subscribers[id] = continuation
            return id
        }
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    // MARK: CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last, location.horizontalAccuracy >= 0 else { return }
        let fix = LocationFix(
            lat: location.coordinate.latitude, lng: location.coordinate.longitude,
            altitudeM: location.verticalAccuracy >= 0 ? location.altitude : nil,
            accuracyM: location.horizontalAccuracy,
            fixTimeMs: Int64((location.timestamp.timeIntervalSince1970 * 1000).rounded(.down)), source: .phone)
        let targets = lock.withLock { Array(subscribers.values) }
        for continuation in targets { continuation.yield(fix) }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // A denied permission or a failed fix just means no phone dot; the Status screen shows "none".
    }
}

import CoreLocation

/// Whether the user refused the phone's location (or a profile restricts it). Read on demand;
/// `.notDetermined` is not a refusal (the prompt has not been answered yet).
enum LocationPermission {
    @MainActor static func isDenied() -> Bool {
        switch CLLocationManager().authorizationStatus {
        case .denied, .restricted: true
        case .notDetermined, .authorizedAlways, .authorizedWhenInUse: false
        @unknown default: false
        }
    }
}

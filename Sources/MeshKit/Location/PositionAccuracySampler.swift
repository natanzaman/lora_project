import Foundation

/// Compares the node's fix with the phone's at the same moment, for the field tests: how far
/// apart they are, as one number. Pure; keeps only the time of the last sample, never a
/// coordinate. Both fixes must be fresh, so a stale node fix does not read as an error.
public struct PositionAccuracySampler: Sendable {
    public static let maxNodeFixAgeMs: Int64 = 60_000
    public static let maxPhoneFixAgeMs: Int64 = 10_000
    public static let minSpacingMs: Int64 = 10_000
    static let earthRadiusM = 6_371_000.0

    private var lastSampleMs: Int64?

    public init() {}

    /// Nil unless the node fix is at most 60 s old, the phone fix at most 10 s old with a known
    /// accuracy above 0, and the last sample at least 10 s ago.
    public mutating func sample(node: NodePosition?, phone: LocationFix?, nowMs: Int64) -> DiagnosticKind? {
        guard let node, let phone, let accuracy = phone.accuracyM, accuracy.isFinite, accuracy > 0 else { return nil }
        if let last = lastSampleMs, nowMs - last < Self.minSpacingMs { return nil }
        // The GPS time first, else the trusted fix time: a NodeDB copy with no node time has none.
        let gps = node.gpsTimestampMs.flatMap { $0 > 0 ? $0 : nil }
        guard let fixMs = gps ?? node.trustedFixTimeMs, fixMs > 0, phone.fixTimeMs > 0 else { return nil }
        // A node clock ahead of the phone's must not pass as fresh: the same limit applies both ways.
        let rawAgeMs = nowMs - fixMs
        guard abs(rawAgeMs) <= Self.maxNodeFixAgeMs, nowMs - phone.fixTimeMs <= Self.maxPhoneFixAgeMs else { return nil }
        let nodeAgeMs = max(0, rawAgeMs)
        guard let distance = Self.distanceM(node.lat, node.lng, phone.lat, phone.lng) else { return nil }
        lastSampleMs = nowMs
        return .positionAccuracy(
            node: NodeTag(node.nodeNum), distanceM: Int(distance.rounded()), phoneAccuracyM: Int(min(accuracy, 1e9).rounded()),
            nodeFixAgeSec: Int(nodeAgeMs / 1000))
    }

    /// Haversine distance in metres; nil for a coordinate outside WGS84.
    static func distanceM(_ lat1: Double, _ lng1: Double, _ lat2: Double, _ lng2: Double) -> Double? {
        guard abs(lat1) <= 90, abs(lat2) <= 90, abs(lng1) <= 180, abs(lng2) <= 180 else { return nil }
        let rad = Double.pi / 180
        let dLat = (lat2 - lat1) * rad
        let dLng = (lng2 - lng1) * rad
        let a = sin(dLat / 2) * sin(dLat / 2) + cos(lat1 * rad) * cos(lat2 * rad) * sin(dLng / 2) * sin(dLng / 2)
        return 2 * earthRadiusM * asin(min(1, sqrt(a)))
    }
}

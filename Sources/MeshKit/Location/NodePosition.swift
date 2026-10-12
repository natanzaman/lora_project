import Foundation
import MeshProto

/// One position of a node, from its native `POSITION_APP` packets or its NodeDB
/// entry. Both our own node (the "my dot" source) and friends' nodes use it.
public struct NodePosition: Sendable, Equatable, Codable {
    public var nodeNum: UInt32
    public var lat: Double
    public var lng: Double
    public var altitudeM: Int32?
    /// When the node says the fix was taken, ms since epoch. 0 when the node had no time.
    public var fixTimeMs: Int64
    /// Local clock when we learned of it. Use this for "newest wins" when `fixTimeMs` is 0.
    public var receivedAtMs: Int64
    public var satsInView: UInt32?
    /// Meshtastic position precision (bits kept of lat/lng); 0 = unspecified.
    public var precisionBits: UInt32
    /// When the GPS solution was taken (`Position.timestamp`), ms since epoch; nil when the node sent
    /// none. `fixTimeMs` may be only the send time.
    public var gpsTimestampMs: Int64?

    public init(
        nodeNum: UInt32, lat: Double, lng: Double, altitudeM: Int32? = nil,
        fixTimeMs: Int64 = 0, receivedAtMs: Int64 = 0, satsInView: UInt32? = nil,
        precisionBits: UInt32 = 0, gpsTimestampMs: Int64? = nil
    ) {
        self.nodeNum = nodeNum
        self.lat = lat
        self.lng = lng
        self.altitudeM = altitudeM
        self.fixTimeMs = fixTimeMs
        self.receivedAtMs = receivedAtMs
        self.satsInView = satsInView
        self.precisionBits = precisionBits
        self.gpsTimestampMs = gpsTimestampMs
    }

    /// The timestamp to order positions by: the node's fix time if it has one.
    public var orderingTimeMs: Int64 { fixTimeMs > 0 ? fixTimeMs : receivedAtMs }

    /// Nil when the position carries no usable fix (both coordinates absent or zero:
    /// firmware sends 0/0 before its first GPS fix).
    public init?(nodeNum: UInt32, position p: Position, receivedAtMs: Int64) {
        guard p.latitudeI != 0 || p.longitudeI != 0 else { return nil }
        self.init(
            nodeNum: nodeNum,
            lat: Double(p.latitudeI) * 1e-7,
            lng: Double(p.longitudeI) * 1e-7,
            altitudeM: p.hasAltitude ? p.altitude : nil,
            fixTimeMs: Int64(p.time) * 1000,
            receivedAtMs: receivedAtMs,
            satsInView: p.satsInView > 0 ? p.satsInView : nil,
            precisionBits: p.precisionBits,
            gpsTimestampMs: p.timestamp > 0 ? Int64(p.timestamp) * 1000 : nil
        )
    }
}

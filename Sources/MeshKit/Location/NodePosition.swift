import Foundation
import MeshProto

/// Where a `NodePosition` came from, so a host can tell a stale NodeDB copy from a new fix.
public enum PositionOrigin: String, Sendable, Codable, Equatable {
    /// Out of a NodeDB record: the handshake dump (our own node) or a live `NodeInfo` push.
    /// The node may have held it for a long time.
    case nodeInfo
    /// A live `POSITION_APP` packet: new information, received now.
    case packet
    /// A NodeDB position re-delivered on subscribe (`Session.positions(replayCurrent: true)`):
    /// not new information.
    case replayed
}

/// One position of a node, from its native `POSITION_APP` packets or its NodeDB
/// entry. Both our own node (the "my dot" source) and friends' nodes use it.
public struct NodePosition: Sendable, Equatable, Codable {
    public var nodeNum: UInt32
    public var lat: Double
    public var lng: Double
    public var altitudeM: Double?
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
    /// Where it came from. A JSON written before 0.4.0 has none and decodes as `.nodeInfo`
    /// (provenance unknown, so the weaker claim).
    public var origin: PositionOrigin
    /// Draft 10: the person (uid) whose personal key decrypted the packet, or whose own channel
    /// carried it (spec 15.4, 16.3). nil: not attributed (a Draft 9 packet, a NodeDB entry, or one
    /// the node decoded on another channel). Unauthenticated native data: never a security input.
    public var attributedTo: String?

    public init(
        nodeNum: UInt32, lat: Double, lng: Double, altitudeM: Double? = nil,
        fixTimeMs: Int64 = 0, receivedAtMs: Int64 = 0, satsInView: UInt32? = nil,
        precisionBits: UInt32 = 0, gpsTimestampMs: Int64? = nil, origin: PositionOrigin = .packet,
        attributedTo: String? = nil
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
        self.origin = origin
        self.attributedTo = attributedTo
    }

    /// The timestamp to order positions by: the node's fix time if it has one.
    public var orderingTimeMs: Int64 { fixTimeMs > 0 ? fixTimeMs : receivedAtMs }

    /// When the fix was taken, as far as we can trust it; nil when we cannot say. A `.packet` position
    /// is `orderingTimeMs` (its `receivedAtMs` really is "now"). A NodeDB position (`.nodeInfo`,
    /// `.replayed`) without a node time falls back to `gpsTimestampMs`, never to `receivedAtMs`: the node
    /// may have held it for hours, and the receive time would pass a stale fix off as fresh.
    public var trustedFixTimeMs: Int64? {
        if fixTimeMs > 0 { return fixTimeMs }
        switch origin {
        case .packet: return orderingTimeMs
        case .nodeInfo, .replayed:
            guard let gps = gpsTimestampMs, gps > 0 else { return nil }
            return gps
        }
    }

    /// Rule 10: a live packet's send time (`fixTimeMs`) is trusted from this long before the packet
    /// arrived: a node clock can run slow. Not its GPS stamp, which is the real fix time (see
    /// `stampSanityEpochMs`).
    public static let stampPastToleranceMs: Int64 = 15 * 60_000
    /// Rule 10: a live packet's GPS stamp from this time on (2023-01-01T00:00:00Z) is trusted however
    /// old. Earlier than any MeshKit build, so an earlier stamp is an unset or garbage clock. Rule 17
    /// sets every festy radio's clock and GPS time sets any radio with lock, so an old stamp above it is
    /// a genuinely old fix (a radio that lost lock keeps sending it), not a slow clock.
    public static let stampSanityEpochMs: Int64 = 1_672_531_200_000
    /// Rule 10: ... up to this long after the earlier of its arrival and now. A node clock without
    /// GPS lock may run ahead, and an old fix must not look fresh.
    public static let stampFutureToleranceMs: Int64 = 60_000
    /// Rule 10, my own seed only: my node's NodeDB position older than this does not stand in for
    /// "my location" (festy's `MeshSeedPolicy`). Crew positions keep their age (rule 15).
    public static let storedFixMaxAgeMs: Int64 = 10 * 60_000

    /// When the fix was taken, checked against the phone's clock (rule 10); nil when it cannot be
    /// trusted. Pure: `nowMs` is the phone's clock. For any node, so hosts use it for crew markers:
    /// an old position keeps its time and reads "last seen" (rule 15), never "just now".
    ///
    /// No stamp may be later than `min(receivedAtMs, nowMs) + stampFutureToleranceMs` (an arrival of
    /// 0, unknown, counts as now).
    /// - `.packet`: the GPS stamp if no earlier than `stampSanityEpochMs`, however old (a crew marker
    ///   then shows the real age, and agrees with the same packet once replayed); else the node time if
    ///   no earlier than `receivedAtMs - stampPastToleranceMs` (the send time can be a slow clock); else
    ///   `receivedAtMs` (the arrival really is "now" for a live packet).
    /// - `.nodeInfo`, `.replayed`: the node may have held it for hours, so there is no earlier bound
    ///   and `receivedAtMs` never stands in. The GPS stamp decides alone when present, else the node
    ///   time; nil when it is missing or later than the bound.
    ///
    /// `trustedFixTimeMs` keeps its 0.4.0 meaning (no clock check); this is the stricter reading.
    /// For my own "my location" fix use `myFixTimeMs(nowMs:)`.
    public func checkedFixTimeMs(nowMs: Int64) -> Int64? {
        let arrival = receivedAtMs > 0 ? receivedAtMs : nowMs
        let upper = min(arrival, nowMs) + Self.stampFutureToleranceMs
        let gps = gpsTimestampMs.flatMap { $0 > 0 ? $0 : nil }
        switch origin {
        case .packet:
            if let gps, gps >= Self.stampSanityEpochMs, gps <= upper { return gps }
            let lower = arrival - Self.stampPastToleranceMs
            if fixTimeMs > 0, fixTimeMs >= lower, fixTimeMs <= upper { return fixTimeMs }
            return arrival
        case .nodeInfo, .replayed:
            guard let stamp = gps ?? (fixTimeMs > 0 ? fixTimeMs : nil), stamp <= upper else { return nil }
            return stamp
        }
    }

    /// The time to use when this is my own node's position, as "my location" (rule 10 and festy's
    /// `MeshSeedPolicy`): `checkedFixTimeMs(nowMs:)`, except
    /// - `.packet`: a present GPS stamp decides alone, in both directions: no later than the upper
    ///   bound it is the time however old, later than it the position is nil. A radio that lost lock
    ///   keeps sending its last fix with a fresh send time; letting the send time or the arrival stand
    ///   in for an old or future-dated stamp would hold "my location" on the radio (rules 4, 10).
    ///   Without a GPS stamp it is `checkedFixTimeMs(nowMs:)` when the node sent a time, else nil: the
    ///   arrival alone says nothing about when the fix was taken.
    /// - `.nodeInfo`, `.replayed`: must also be at most `storedFixMaxAgeMs` old, else nil.
    /// `NodeLocationSource` uses it.
    public func myFixTimeMs(nowMs: Int64) -> Int64? {
        switch origin {
        case .packet:
            let arrival = receivedAtMs > 0 ? receivedAtMs : nowMs
            let upper = min(arrival, nowMs) + Self.stampFutureToleranceMs
            if let gps = gpsTimestampMs, gps > 0 { return gps <= upper ? gps : nil }
            guard fixTimeMs > 0 else { return nil }
            return checkedFixTimeMs(nowMs: nowMs)
        case .nodeInfo, .replayed:
            guard let time = checkedFixTimeMs(nowMs: nowMs) else { return nil }
            return time >= nowMs - Self.storedFixMaxAgeMs ? time : nil
        }
    }

    /// Radius in metres of the circle around the reported point that holds the cell a reduced
    /// `precisionBits` leaves; nil for 0 (unspecified) or 32 and above (full precision, no claim).
    ///
    /// The firmware keeps the top `precisionBits` bits of the 1e-7 degree lat/lng integers and reports
    /// the cell centre, so a cell is `2^(32 - bits) * 1e-7` degrees on each axis; this is half its
    /// diagonal (111 320 m per degree of latitude, `cos(lat)` for longitude, clamped to 0.01).
    /// UNVERIFIED against real firmware: read from the Meshtastic docs and proto comments.
    public var coarseAccuracyM: Double? {
        Self.coarseAccuracyM(precisionBits: precisionBits, lat: lat)
    }

    static func coarseAccuracyM(precisionBits: UInt32, lat: Double) -> Double? {
        guard (1...31).contains(precisionBits) else { return nil }
        let cellDeg = pow(2, Double(32 - precisionBits)) * 1e-7
        let metresPerDeg = 111_320.0
        let latM = cellDeg * metresPerDeg
        let cosLat = lat.isFinite ? max(0.01, cos(lat * Double.pi / 180)) : 0.01
        let lngM = cellDeg * metresPerDeg * cosLat
        return (latM * latM + lngM * lngM).squareRoot() / 2
    }

    /// Nil when the position carries no usable fix (both coordinates absent or zero:
    /// firmware sends 0/0 before its first GPS fix).
    public init?(nodeNum: UInt32, position p: Position, receivedAtMs: Int64, origin: PositionOrigin) {
        guard p.latitudeI != 0 || p.longitudeI != 0 else { return nil }
        self.init(
            nodeNum: nodeNum,
            lat: Double(p.latitudeI) * 1e-7,
            lng: Double(p.longitudeI) * 1e-7,
            altitudeM: p.hasAltitude ? Double(p.altitude) : nil,
            fixTimeMs: Int64(p.time) * 1000,
            receivedAtMs: receivedAtMs,
            satsInView: p.satsInView > 0 ? p.satsInView : nil,
            precisionBits: p.precisionBits,
            gpsTimestampMs: p.timestamp > 0 ? Int64(p.timestamp) * 1000 : nil,
            origin: origin
        )
    }

    private enum CodingKeys: String, CodingKey {
        case nodeNum, lat, lng, altitudeM, fixTimeMs, receivedAtMs, satsInView, precisionBits, gpsTimestampMs, origin, attributedTo
    }

    /// Reads the 0.3.0 shape too (no `origin`, an integer `altitudeM`), which a host may have persisted.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nodeNum = try c.decode(UInt32.self, forKey: .nodeNum)
        lat = try c.decode(Double.self, forKey: .lat)
        lng = try c.decode(Double.self, forKey: .lng)
        altitudeM = try c.decodeIfPresent(Double.self, forKey: .altitudeM)
        fixTimeMs = try c.decode(Int64.self, forKey: .fixTimeMs)
        receivedAtMs = try c.decode(Int64.self, forKey: .receivedAtMs)
        satsInView = try c.decodeIfPresent(UInt32.self, forKey: .satsInView)
        precisionBits = try c.decode(UInt32.self, forKey: .precisionBits)
        gpsTimestampMs = try c.decodeIfPresent(Int64.self, forKey: .gpsTimestampMs)
        // An unknown origin (a later build) reads as `.nodeInfo`, like JSON without one.
        origin = (try? c.decodeIfPresent(PositionOrigin.self, forKey: .origin)) ?? .nodeInfo
        attributedTo = try c.decodeIfPresent(String.self, forKey: .attributedTo)
    }
}

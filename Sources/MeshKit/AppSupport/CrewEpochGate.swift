import Foundation

/// The host rule on `MeshClientEvent`'s crew epochs, as a value a host keeps next to its event
/// pump and feeds every event in stream order: `observe(snapshot:)`, `observe(pairingChanged:...)`,
/// `accept(_:)` for `.delivery`/`.connectGuard`. A `.pairingChanged` above `latest` is the crew
/// switch point: what came before it in the stream is the old crew's, what comes after the new
/// one's, so the host clears the old crew's data right there (not after `setCrew` returns, by
/// which time the new engine may already have sent its first events).
///
/// `isCurrent(_:)` re-checks a stamp after a handler has awaited, without raising `latest`.
public struct CrewEpochGate: Sendable, Equatable {
    /// A crew switch, read at its place in the stream.
    public struct Switch: Sendable, Equatable {
        public var crewEpoch: Int
        /// The crew mirror's key id before and after the switch (nil: no crew).
        public var fromKeyId: UInt32?
        public var toKeyId: UInt32?

        public init(crewEpoch: Int, fromKeyId: UInt32? = nil, toKeyId: UInt32? = nil) {
            self.crewEpoch = crewEpoch
            self.fromKeyId = fromKeyId
            self.toKeyId = toKeyId
        }

        /// The crew whose host data goes at this switch: nil when there was none, or when the same
        /// crew comes back on its mirror (key lost, then joined again), whose data stays.
        public var leftCrewKeyId: UInt32? {
            guard let fromKeyId, fromKeyId != toKeyId else { return nil }
            return fromKeyId
        }
    }

    /// The newest crew epoch read so far.
    public private(set) var latest: Int
    /// The crew the host's data belongs to: seeded by the host, then the mirror of every
    /// `.pairingChanged` at or above `latest`.
    public private(set) var crewKeyId: UInt32?

    /// `crewKeyId`: the key id the host's stored crew data belongs to (its saved pairing's mirror),
    /// not the first snapshot's: a stream opened before `start` shows the client's empty pairing.
    public init(latest: Int = 0, crewKeyId: UInt32? = nil) {
        self.latest = latest
        self.crewKeyId = crewKeyId
    }

    /// The stream's first element: where `latest` starts. Never a switch.
    public mutating func observe(snapshot: MeshClientSnapshot) {
        latest = max(latest, snapshot.crewEpoch)
    }

    /// A `.pairingChanged`: the switch when its epoch is above `latest`, else nil (the node or a name
    /// changed, not the crew).
    public mutating func observe(pairingChanged pairing: PairingState, crewEpoch: Int) -> Switch? {
        guard crewEpoch >= latest else { return nil }
        let from = crewKeyId
        crewKeyId = pairing.crewKeyId
        guard crewEpoch > latest else { return nil }
        latest = crewEpoch
        return Switch(crewEpoch: crewEpoch, fromKeyId: from, toKeyId: pairing.crewKeyId)
    }

    /// A `.delivery`/`.connectGuard` stamp: raises `latest`; false for a crew left since (drop it).
    public mutating func accept(_ crewEpoch: Int) -> Bool {
        latest = max(latest, crewEpoch)
        return crewEpoch >= latest
    }

    /// Whether a stamp accepted earlier is still the current crew's.
    public func isCurrent(_ crewEpoch: Int) -> Bool {
        crewEpoch >= latest
    }
}

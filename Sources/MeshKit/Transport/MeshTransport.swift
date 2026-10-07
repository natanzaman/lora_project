import Foundation

/// Link state as the transport sees it. "Connected" means bytes can flow both
/// ways (serial port open; for BLE: characteristics discovered and subscribed),
/// not that the Meshtastic handshake has happened: that is the Session's job.
public enum TransportState: Sendable, Equatable {
    case disconnected(reason: String?)
    case connecting
    case connected
}

/// One ordered stream so a state change can never overtake the data before it
/// (matters when a node restarts mid-session).
public enum TransportEvent: Sendable, Equatable {
    case state(TransportState)
    /// One whole serialized `FromRadio` protobuf, exactly as the node produced it.
    case fromRadio(Data)
    /// Non-protobuf bytes the node printed (serial only), decoded lossily as text.
    case debugText(String)
}

public enum TransportError: Error, Sendable, Equatable {
    case notConnected
    case connectFailed(String)
    case writeFailed(String)
}

/// A pipe to one node that moves **whole protobuf messages** in both directions.
///
/// Framing is not visible here: the `0x94 0xC3` length framing belongs to the
/// serial transport; BLE (one characteristic read or write per message, plus
/// its own FromNum/FromRadio drain) hides its details the same way. The
/// transport does no Meshtastic logic: no handshake, no reconnect policy. The
/// Session owns both, so one implementation of them serves every transport.
public protocol MeshTransport: Sendable {
    /// Single consumer (the Session). Never finishes just because the link
    /// drops: the same transport is reused by `connect()` after a drop. Must not
    /// lose or reorder events (unbounded buffering).
    var events: AsyncStream<TransportEvent> { get }

    /// Opens the link. Emits `.state(.connecting)` then `.state(.connected)`
    /// before returning; throws `TransportError.connectFailed` otherwise (and
    /// emits `.state(.disconnected)`). Calling it while connected is a no-op.
    func connect() async throws

    /// Closes the link and emits `.state(.disconnected(reason: nil))`. Idempotent.
    func disconnect() async

    /// Writes one whole serialized `ToRadio`. Throws `.notConnected` when the
    /// link is down. Returns once the bytes are handed to the OS or BLE stack.
    func send(_ toRadio: Data) async throws
}

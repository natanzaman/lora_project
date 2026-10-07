import Foundation
import MeshProto
import SwiftProtobuf

/// In-memory `MeshTransport` for tests and the demo app's "no hardware" mode.
///
/// It behaves like a real transport (ordered state events, `notConnected` on a
/// dead link) and records everything written to it. A scripted `responder`
/// plays the node's side of the conversation; a test can also push events by
/// hand with `emit`, `emitRaw`, `simulateDrop`.
public final class MockTransport: MeshTransport, @unchecked Sendable {
    /// What a scripted node does in answer to a write (or when told to by a test).
    public enum Reply: Sendable, Equatable {
        /// A well-formed `FromRadio`, serialized for you.
        case fromRadio(FromRadio)
        /// Arbitrary bytes delivered as a `.fromRadio` event (to test garbage handling).
        case rawFromRadio(Data)
        case debugText(String)
        /// The link dies right here, in order with the other replies.
        case disconnect(reason: String?)
    }

    public let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation

    private let lock = NSLock()
    private var state: TransportState = .disconnected(reason: nil)
    private var _sent: [Data] = []
    private var _sentToRadio: [ToRadio] = []
    private var _connectError: String?
    private var _writeError: String?
    private var _responder: (@Sendable (ToRadio) -> [Reply])?
    private var _connectCount = 0
    private var _disconnectCount = 0
    private var _dropCount = 0

    public init() {
        var c: AsyncStream<TransportEvent>.Continuation!
        // Unbounded: the protocol promises no event is ever lost or reordered.
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
    }

    deinit { continuation.finish() }

    // MARK: Configuration

    /// When set, `connect()` fails with `.connectFailed(message)`.
    public var connectError: String? {
        get { locked { _connectError } }
        set { locked { _connectError = newValue } }
    }

    /// When set, `send` fails with `.writeFailed(message)` (after the link check).
    public var writeError: String? {
        get { locked { _writeError } }
        set { locked { _writeError = newValue } }
    }

    /// Plays the node: called with every decodable `ToRadio` written; its replies
    /// are emitted, in order, before `send` returns.
    public var responder: (@Sendable (ToRadio) -> [Reply])? {
        get { locked { _responder } }
        set { locked { _responder = newValue } }
    }

    // MARK: Inspection

    public var isConnected: Bool { locked { state == .connected } }
    public var currentState: TransportState { locked { state } }

    /// Raw bytes of every successful `send`, in order.
    public var sent: [Data] { locked { _sent } }
    /// The same writes decoded as `ToRadio` (undecodable ones are skipped, so the
    /// counts can differ from `sent`).
    public var sentToRadio: [ToRadio] { locked { _sentToRadio } }

    /// Number of `connect()` calls that actually brought the link up.
    public var connectCount: Int { locked { _connectCount } }
    /// Number of `disconnect()` calls that actually took a live link down.
    public var disconnectCount: Int { locked { _disconnectCount } }
    /// Number of `simulateDrop` calls (and `.disconnect` replies) that killed a live link.
    public var dropCount: Int { locked { _dropCount } }

    public func resetSentLog() {
        locked {
            _sent.removeAll()
            _sentToRadio.removeAll()
        }
    }

    /// Polls (real time) until at least `count` writes were recorded or `timeout` passes.
    @discardableResult
    public func waitForSent(count: Int, timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if locked({ _sent.count }) >= count { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    // MARK: MeshTransport

    public func connect() async throws {
        let failure: String? = locked {
            if state == .connected { return nil }
            if let message = _connectError {
                state = .disconnected(reason: message)
                continuation.yield(.state(state))
                return message
            }
            continuation.yield(.state(.connecting))
            state = .connected
            _connectCount += 1
            continuation.yield(.state(.connected))
            return nil
        }
        if let failure { throw TransportError.connectFailed(failure) }
    }

    public func disconnect() async {
        locked {
            guard state == .connected || state == .connecting else { return }
            state = .disconnected(reason: nil)
            _disconnectCount += 1
            continuation.yield(.state(state))
        }
    }

    public func send(_ toRadio: Data) async throws {
        let (responder, decoded): ((@Sendable (ToRadio) -> [Reply])?, ToRadio?) = try locked {
            guard state == .connected else { throw TransportError.notConnected }
            if let message = _writeError { throw TransportError.writeFailed(message) }
            _sent.append(toRadio)
            let decoded = try? ToRadio(serializedBytes: toRadio)
            if let decoded { _sentToRadio.append(decoded) }
            return (_responder, decoded)
        }
        // Outside the lock: a responder may call back into the transport.
        if let responder, let decoded { emit(responder(decoded)) }
    }

    // MARK: Test driver

    /// Delivers a well-formed `FromRadio` as if the node had just sent it.
    public func emit(_ fromRadio: FromRadio) {
        emit([.fromRadio(fromRadio)])
    }

    /// Delivers arbitrary bytes as a `.fromRadio` event.
    public func emitRaw(_ data: Data) {
        emit([.rawFromRadio(data)])
    }

    public func emitDebugText(_ text: String) {
        emit([.debugText(text)])
    }

    /// Plays several replies in order (what `MockNode` returns from `ack`, `restart`, `inject`).
    public func emit(_ replies: [Reply]) {
        for reply in replies {
            switch reply {
            case .fromRadio(let message):
                if let data = try? message.serializedData() { yield(.fromRadio(data)) }
            case .rawFromRadio(let data):
                yield(.fromRadio(data))
            case .debugText(let text):
                yield(.debugText(text))
            case .disconnect(let reason):
                simulateDrop(reason: reason)
            }
        }
    }

    /// Same as `emit(_ replies:)`, spelled out for call sites that read better with it.
    public func emitReplies(_ replies: [Reply]) {
        emit(replies)
    }

    /// The link dies without a `disconnect()` call (cable yanked, BLE out of range).
    /// A no-op if the link is already down.
    public func simulateDrop(reason: String?) {
        locked {
            guard state == .connected || state == .connecting else { return }
            state = .disconnected(reason: reason)
            _dropCount += 1
            continuation.yield(.state(state))
        }
    }

    // MARK: Private

    private func yield(_ event: TransportEvent) {
        locked { _ = continuation.yield(event) }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

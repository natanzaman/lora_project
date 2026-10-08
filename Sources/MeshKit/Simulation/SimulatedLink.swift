import Foundation

/// The link to one `SimulatedNode`, one transport per pairing. A node has a single `MockTransport`
/// whose event stream has a single reader, and a `Session` never lets go of that stream: a second
/// session on the same transport loses events and never handshakes. So every pairing gets its own
/// transport here, fed from one reader of the node's stream; the previous one ends.
///
/// The demo app's simulated world hands these out. UNVERIFIED against a real node.
public final class SimulatedLink: @unchecked Sendable {
    private let node: SimulatedNode
    private let lock = NSLock()
    private var current: Pairing?
    private var pump: Task<Void, Never>?

    public init(node: SimulatedNode) {
        self.node = node
    }

    /// A new transport for a new pairing. The previous pairing's transport ends (its event stream
    /// finishes, its writes fail). The returned transport reconnects after the node's own drops,
    /// as the node's `MockTransport` does.
    public func makeTransport() -> MeshTransport {
        let pairing = Pairing(link: self, node: node)
        let previous: Pairing? = lock.withLock {
            let old = current
            current = pairing
            if pump == nil {
                let stream = node.makeTransport().events
                pump = Task.detached { [weak self] in
                    for await event in stream { self?.deliver(event) }
                }
            }
            return old
        }
        previous?.retire()
        return pairing
    }

    private func deliver(_ event: TransportEvent) {
        lock.withLock { current }?.yield(event)
    }

    fileprivate func isCurrent(_ pairing: Pairing) -> Bool {
        lock.withLock { current === pairing }
    }

    fileprivate final class Pairing: MeshTransport, @unchecked Sendable {
        let events: AsyncStream<TransportEvent>
        private let continuation: AsyncStream<TransportEvent>.Continuation
        private unowned let link: SimulatedLink
        private let node: SimulatedNode

        init(link: SimulatedLink, node: SimulatedNode) {
            self.link = link
            self.node = node
            var c: AsyncStream<TransportEvent>.Continuation!
            events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
            continuation = c
        }

        func yield(_ event: TransportEvent) { continuation.yield(event) }

        /// A newer pairing took over: this one's session sees its stream end.
        func retire() { continuation.finish() }

        func connect() async throws {
            guard link.isCurrent(self) else { throw TransportError.connectFailed("replaced by a newer pairing") }
            // A link left up by a session that was stopped without a disconnect would swallow the
            // `.connected` event this session waits for.
            if node.transport.isConnected { await node.transport.disconnect() }
            try await node.transport.connect()
        }

        func disconnect() async {
            guard link.isCurrent(self) else { return }
            await node.transport.disconnect()
        }

        func send(_ toRadio: Data) async throws {
            guard link.isCurrent(self) else { throw TransportError.notConnected }
            try await node.transport.send(toRadio)
        }
    }
}

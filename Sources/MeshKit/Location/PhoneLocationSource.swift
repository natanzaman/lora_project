import Foundation

/// "My location" from the phone's GPS, via a `PhoneLocationProvider`. It exists so
/// the selector can treat both sources alike; the provider only gets start/stop on
/// real transitions, because starting it is what turns the phone GPS on.
public actor PhoneLocationSource: LocationSource {
    public nonisolated let kind: LocationSourceKind = .phone

    private let provider: PhoneLocationProvider
    private let queue = LocationSerialQueue()
    private let output = LocationFanOut<LocationFix>()

    private var running = false
    private var task: Task<Void, Never>?

    public init(provider: PhoneLocationProvider) {
        self.provider = provider
    }

    deinit { task?.cancel() }

    public func start() async {
        await queue.run { [self] in await self.doStart() }
    }

    public func stop() async {
        await queue.run { [self] in await self.doStop() }
    }

    public func fixes() async -> AsyncStream<LocationFix> {
        output.subscribe()
    }

    private func doStart() async {
        guard !running else { return }
        running = true
        // Subscribe before starting so a fix delivered right at start is not missed.
        let stream = await provider.fixes()
        task = Task { [weak self] in
            for await fix in stream {
                guard let self else { return }
                await self.forward(fix)
            }
        }
        await provider.start()
    }

    private func doStop() async {
        guard running else { return }
        running = false
        task?.cancel()
        task = nil
        await provider.stop()
    }

    private func forward(_ fix: LocationFix) {
        guard running else { return }
        output.yield(fix)
    }
}

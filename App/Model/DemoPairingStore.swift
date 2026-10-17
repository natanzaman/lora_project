import Foundation
import MeshKit

/// The demo's `PairingStateStore`. The pairing lives inside `AppState` (same keys, same file), so
/// the client's saves go through the runtime's own `persistState()`: one writer owns
/// `app-state.json`, and no second file can drift from it.
@MainActor
final class DemoPairingStore: PairingStateStore {
    weak var runtime: MeshRuntime?

    /// What the runtime's state load read. Never throws: when that load failed, the runtime has
    /// already logged and shown it, and its `stateWritable` keeps the file untouched, so the
    /// client's later saves only update the state in memory.
    func load() async throws -> PairingState? {
        runtime?.appState.pairing
    }

    func save(_ state: PairingState) async throws {
        runtime?.pairingSaved(state)
    }
}

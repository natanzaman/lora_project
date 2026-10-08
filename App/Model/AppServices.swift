import Foundation
import MeshKit

/// Builds the services of a run mode. Real and simulated runs share nothing on disk or in the
/// Keychain.
enum AppServices {
    static let realKeychainService = "com.natanzaman.meshkitdemo"
    static let simulatedKeychainService = "com.natanzaman.meshkitdemo.simulated"

    static func make(launch: LaunchOptions, ble: BLENodeDiscovery?) async -> MeshRuntime.Services {
        #if DEBUG
        if launch.simulated { return await makeSimulated(launch) }
        return MeshRuntime.Services(
            mode: .real, storage: .standard(simulated: false),
            secrets: AppSecrets(store: KeychainSecretStore(service: realKeychainService)),
            discovery: ble ?? BLENodeDiscovery(), phone: CoreLocationProvider(), clock: SystemClock(),
            world: nil, driver: nil)
        #else
        return MeshRuntime.Services(
            mode: .real, storage: .standard(simulated: false),
            secrets: AppSecrets(store: KeychainSecretStore(service: realKeychainService)),
            discovery: ble ?? BLENodeDiscovery(), phone: CoreLocationProvider(), clock: SystemClock())
        #endif
    }

    #if DEBUG
    private static func makeSimulated(_ launch: LaunchOptions) async -> MeshRuntime.Services {
        let storage = AppStorage.standard(simulated: true)
        let keychain = KeychainSecretStore(service: simulatedKeychainService)
        if launch.reset {
            storage.wipe()
            try? keychain.removeEverything()
        }
        let secrets = AppSecrets(store: SimulatedSecretStore(keychain: keychain))
        // `configured` and `othercrew` need a crew the app already holds; make a throwaway one (fake
        // key, fake PIN, simulated Keychain service only).
        var invite = (try? await secrets.loadInvite()) ?? nil
        if launch.scenario != .factory, invite == nil {
            let demo = CrewInvite(crewKey: CrewKey.generate(), crewName: "Demo crew")
            try? await secrets.saveInvite(demo)
            invite = demo
        }
        var pin: Int?
        if launch.scenario == .configured, invite != nil {
            pin = (try? await secrets.loadPIN(forNode: SimulatedNode.ownNodeNum)) ?? nil
            if pin == nil {
                var rng = SystemRandomNumberGenerator()
                var fresh = Int.random(in: 100_000...999_999, using: &rng)
                while fresh == 123_456 { fresh = Int.random(in: 100_000...999_999, using: &rng) }
                try? await secrets.savePIN(fresh, forNode: SimulatedNode.ownNodeNum)
                pin = fresh
            }
        }
        let clock = SystemClock()
        let world = SimulatedWorld(scenario: launch.scenario, demoInvite: invite, demoPin: pin, clock: clock)
        let driver = await SimulationDriver(world: world, autoScript: launch.autoScript)
        return MeshRuntime.Services(
            mode: launch.runMode, storage: storage, secrets: secrets, discovery: world,
            phone: SimulatedPhoneLocationProvider(), clock: clock, world: world, driver: driver)
    }
    #endif
}

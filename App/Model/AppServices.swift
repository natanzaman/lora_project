import CoreLocation
import Foundation
import MeshKit

/// Builds the services of a run mode. Real and simulated runs share nothing on disk or in the
/// Keychain.
enum AppServices {
    static let realKeychainService = "com.natanzaman.meshkitdemo"
    static let simulatedKeychainService = "com.natanzaman.meshkitdemo.simulated"
    /// The demo's one Bluetooth central: iOS hands a node it kept connected back to the central made
    /// with this identifier.
    static let bleRestoreIdentifier = "com.natanzaman.meshkitdemo.central"

    static func make(launch: LaunchOptions, ble: BLENodeDiscovery?) async -> MeshRuntime.Services {
        #if DEBUG
        if launch.simulated { return await makeSimulated(launch) }
        #endif
        let storage = AppStorage.standard(simulated: false)
        let clock = SystemClock()
        let log = makeLog(storage: storage, clock: clock)
        #if DEBUG
        return MeshRuntime.Services(
            mode: .real, storage: storage,
            secrets: AppSecrets(store: SystemKeychainSecretStore(service: realKeychainService)),
            discovery: ble ?? BLENodeDiscovery.shared(restoreIdentifier: bleRestoreIdentifier), phone: CoreLocationProvider(),
            fieldTestPhone: CoreLocationProvider(distanceFilter: kCLDistanceFilterNone), clock: clock, log: log, world: nil, driver: nil)
        #else
        return MeshRuntime.Services(
            mode: .real, storage: storage,
            secrets: AppSecrets(store: SystemKeychainSecretStore(service: realKeychainService)),
            discovery: ble ?? BLENodeDiscovery.shared(restoreIdentifier: bleRestoreIdentifier), phone: CoreLocationProvider(),
            fieldTestPhone: CoreLocationProvider(distanceFilter: kCLDistanceFilterNone), clock: clock, log: log)
        #endif
    }

    /// One recorder per app run, on its own folder (leaving a crew does not touch it). The logs live
    /// only there (no `os.Logger` copy), so "Delete logs" removes all of them. The launch event goes
    /// in first; the version strings are the app's own, never user data.
    static func makeLog(storage: AppStorage, clock: MeshClock) -> DiagnosticLog {
        let prepareFailure: Error?
        do {
            try storage.prepareLogs()
            prepareFailure = nil
        } catch {
            prepareFailure = error
        }
        // A share file left by an earlier run (the app was killed with the share sheet open).
        LogExports.removeAll()
        let appInfo = DiagnosticAppInfo.current()
        let log = DiagnosticLog(
            store: FileDiagnosticStore(directory: storage.logsDirectory), clock: clock, appInfo: appInfo)
        log.record(.appLaunch(appVersion: appInfo.appVersion, build: appInfo.build, os: appInfo.os))
        if let prepareFailure {
            log.record(.storageFailure(file: .diagnostics, operation: .save, code: DiagnosticCode(describing: prepareFailure)))
        }
        return log
    }

    #if DEBUG
    private static func makeSimulated(_ launch: LaunchOptions) async -> MeshRuntime.Services {
        let storage = AppStorage.standard(simulated: true)
        let keychain = SystemKeychainSecretStore(service: simulatedKeychainService)
        if launch.reset {
            storage.wipe()
            storage.wipeLogs()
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
        let log = makeLog(storage: storage, clock: clock)
        let world = DemoWorld.make(scenario: launch.scenario, demoInvite: invite, demoPin: pin, clock: clock)
        let driver = await SimulationDriver(world: world, autoScript: launch.autoScript)
        return MeshRuntime.Services(
            mode: launch.runMode, storage: storage, secrets: secrets, discovery: world,
            phone: SimulatedPhoneLocationProvider(), fieldTestPhone: SimulatedPhoneLocationProvider(),
            clock: clock, log: log, world: world, driver: driver)
    }
    #endif
}

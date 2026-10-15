import Foundation
import MeshKit

/// Launch arguments. Everything simulated is Debug-only: a Release build ignores these flags and
/// is always a real run.
struct LaunchOptions {
    var simulated = false
    var scenario: SimScenarioName = .factory
    /// `-SimReset`: wipe the simulated storage and Keychain items at launch.
    var reset = false
    /// `-SimAutoScript 1`: play the short story once the crew is configured.
    var autoScript = false
    /// `-SimQuickJoin 1`: create a throwaway crew and configure the simulated node by itself.
    var quickJoin = false
    /// `-SimFieldTest 1`: switch field-test mode on at launch, so the simulated run needs no tap.
    var fieldTest = false
    /// `-SimGps off|nofix|fix`: nil keeps the simulator's default GPS behaviour.
    var simGps: SimGpsName?
    /// `-ReceiptJitterMs`, `-ReceiptWantAck`, `-ReceiptRepeatAfterMs`, `-ReceiptPriority`: the 4c receipt
    /// bench knobs. They apply to real runs too (the bench sets them through devicectl); Debug only.
    var receiptKnobs = ReceiptKnobs()
    /// One line per receipt argument that was ignored.
    var receiptWarnings: [String] = []

    var runMode: RunMode { simulated ? .simulated(scenario) : .real }

    static let current: LaunchOptions = {
        let options = LaunchOptions.parse(ProcessInfo.processInfo.arguments)
        #if DEBUG
        // Once per launch, to the console (`devicectl ... --console`); no secrets in it.
        for warning in options.receiptWarnings { print("[MeshKitDemo] \(warning)") }
        if !options.receiptKnobs.isEmpty { print("[MeshKitDemo] \(options.receiptKnobs.summary)") }
        #endif
        return options
    }()

    static func parse(_ arguments: [String]) -> LaunchOptions {
        var options = LaunchOptions()
        #if DEBUG
        func flag(_ name: String) -> Bool {
            guard let i = arguments.firstIndex(of: name) else { return false }
            guard i + 1 < arguments.count, !arguments[i + 1].hasPrefix("-") else { return true }
            return !["0", "no", "false"].contains(arguments[i + 1].lowercased())
        }
        options.simulated = flag("-SimulatedNode")
        options.reset = flag("-SimReset")
        options.autoScript = flag("-SimAutoScript")
        options.quickJoin = flag("-SimQuickJoin")
        options.fieldTest = flag("-SimFieldTest")
        if let i = arguments.firstIndex(of: "-SimScenario"), i + 1 < arguments.count,
           let scenario = SimScenarioName(rawValue: arguments[i + 1].lowercased())
        {
            options.scenario = scenario
        }
        if let i = arguments.firstIndex(of: "-SimGps"), i + 1 < arguments.count {
            options.simGps = SimGpsName(rawValue: arguments[i + 1].lowercased())
        }
        let receipt = ReceiptKnobs.parse(arguments)
        options.receiptKnobs = receipt.knobs
        options.receiptWarnings = receipt.warnings
        #endif
        return options
    }
}

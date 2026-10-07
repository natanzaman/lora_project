import Foundation
import MeshKit

// Wiring only: the CLI logic lives in the CLI*.swift files.
let cliStop = CLIStopSignal()
let cliSignals = CLISignalHandler(stop: cliStop)

#if os(macOS)
let cliMain = CLIMain(
    out: CLIStandardOutput(), clock: SystemClock(), stop: cliStop,
    environment: ProcessInfo.processInfo.environment,
    scanPorts: { SerialTransport.availablePorts() },
    makeTransport: { path, baud in
        baud.map { SerialTransport(path: path, baudRate: $0) } ?? SerialTransport(path: path)
    },
    makeCentral: { CoreBluetoothCentral() },
    makeBLETransport: { central, peripheral in BLETransport(central: central, peripheralID: peripheral) })
let cliExitCode = await cliMain.run(Array(CommandLine.arguments.dropFirst()))
withExtendedLifetime(cliSignals) { exit(cliExitCode) }
#else
FileHandle.standardError.write(Data("meshctl only runs on macOS\n".utf8))
exit(1)
#endif

import Foundation
import MeshKit

enum CLIDecodeCommand {
    /// One summary line per capture entry; reads files only.
    static func run(_ o: DecodeOptions, env: CLIEnvironment) -> Int32 {
        let directory = URL(fileURLWithPath: (o.directory as NSString).expandingTildeInPath, isDirectory: true)
        let entries: [CaptureEntry]
        do {
            entries = try RecordingTransport.readCapture(directory: directory)
        } catch {
            env.out.err("error: cannot read a capture in \(directory.path): \(error)")
            return 1
        }
        let cipher = o.crew.map { CrewCipher(crewKey: $0.crewKey) }
        for entry in entries { env.out.out(CLIFormat.captureLine(entry, cipher: cipher)) }
        return 0
    }
}

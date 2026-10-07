import Foundation
import MeshKit

enum CLINodesCommand {
    /// Connects, prints my node and the NodeDB, disconnects.
    static func run(_ options: NodesOptions, transport: MeshTransport, env: CLIEnvironment) async -> Int32 {
        let session: Session
        switch await CLISession.connect(transport: transport, env: env, timeoutSeconds: options.timeoutSeconds) {
        case .failure(let failure):
            env.out.err("error: \(failure.message)")
            return 1
        case .success(let connected):
            session = connected
        }
        let me = await session.myNode()
        let nodes = await session.nodes()
        let channels = await session.channels()
        let now = env.clock.nowMs()
        // Read while the link is up: stop() drops it. Only a Bluetooth transport has limits.
        let link = (transport as? BLETransport)?.linkInfo
        await session.stop()

        if options.json {
            var object: [String: Any] = [
                "myNode": CLIFormat.myNodeJSON(me),
                "channels": channels.map(CLIFormat.channelJSON),
                "nodes": nodes.map(CLIFormat.nodeJSON),
            ]
            if let link { object["bluetooth"] = CLIFormat.bluetoothJSON(link) }
            env.out.out(CLIFormat.jsonLine(object))
        } else {
            env.out.out(CLIFormat.myNodeLine(me))
            if let link { env.out.out(CLIFormat.bluetoothLine(link)) }
            env.out.out("\(nodes.count) nodes in the NodeDB (* is the connected node)")
            for line in CLIFormat.nodeTable(nodes, nowMs: now) { env.out.out(line) }
        }
        return 0
    }
}

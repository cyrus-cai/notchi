import Foundation

/// A tool server that runs inside Notchi instead of over the network: the
/// connection speaks MCP to it the same way, so its tools are listed, deferred
/// and confirmed like any connector's.
protocol MCPLocalServer: Sendable {
    /// `tools/list` entries: name, description, inputSchema, annotations.
    var tools: [[String: Any]] { get }
    func call(_ name: String, _ arguments: [String: Any]) async throws -> String
}

final class MCPLocalTransport: MCPTransport, @unchecked Sendable {
    private let server: MCPLocalServer

    init(_ server: MCPLocalServer) {
        self.server = server
    }

    /// The local server for a connector that has one.
    static func server(for spec: MCPServerSpec) -> MCPLocalServer? {
        if spec.oauthConnector == "mijia" { return MijiaServer() }
        if spec.oauthConnector == "midea" { return MideaServer() }
        if spec.oauthConnector == "homeassistant" { return HomeAssistantServer() }
        return nil
    }

    func request(_ method: String, params: [String: Any]?, timeout: TimeInterval) async throws -> [String: Any] {
        switch method {
        case "initialize":
            return ["protocolVersion": MCPConnection.protocolVersion,
                    "capabilities": ["tools": [String: Any]()],
                    "serverInfo": ["name": "Notchi", "version": "1"]]
        case "tools/list":
            return ["tools": server.tools]
        case "tools/call":
            let name = params?["name"] as? String ?? ""
            let arguments = params?["arguments"] as? [String: Any] ?? [:]
            do {
                let text = try await server.call(name, arguments)
                return ["content": [["type": "text", "text": text]]]
            } catch {
                return ["content": [["type": "text", "text": error.localizedDescription]], "isError": true]
            }
        default:
            throw MCPError("Unknown method \(method).")
        }
    }

    func notify(_ method: String, params: [String: Any]?) async {}
    func setProtocolVersion(_ version: String) {}
    func close() {}
}

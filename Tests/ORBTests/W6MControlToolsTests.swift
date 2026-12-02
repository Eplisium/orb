import Foundation
import Testing

@testable import ORB
@testable import ORBCore

/// Track M: `orb_list_mcp_servers` shows where a remote server lives instead
/// of its empty command, without leaking tokens carried in the URL.
@Suite("W6M ORB control: MCP server listing")
@MainActor
struct W6MControlToolsTests {
    @Test("remote servers list their endpoint; stdio servers keep their command")
    func listsRemoteEndpoint() {
        let host = ORBControlTests.Host([])
        host.configs = [
            MCPServerConfig(name: "files", command: "npx"),
            MCPServerConfig(
                name: "remote", command: "", isEnabled: false,
                url: "https://user:hunter2@mcp.example.com:8443/mcp?api_key=SECRET-W6M#frag"
            ),
        ]
        let result = ORBControlTools.execute(name: "orb_list_mcp_servers", argumentsJSON: "{}", host: host)
        #expect(!result.isError)
        let rows = result.content.split(separator: "\n").map(String.init)
        #expect(rows.contains("files — enabled — npx"))
        #expect(rows.contains("remote — disabled — https://mcp.example.com:8443/mcp"))
        #expect(!result.content.contains("SECRET-W6M"))
        #expect(!result.content.contains("hunter2"))
    }

    @Test("an endpoint that does not parse as a URL is not echoed")
    func unparsableEndpointIsHidden() {
        #expect(ORBControlTools.displayEndpoint("not a url with token=abc") == "remote server")
        #expect(ORBControlTools.displayEndpoint("http://127.0.0.1:3000/mcp") == "http://127.0.0.1:3000/mcp")
    }
}

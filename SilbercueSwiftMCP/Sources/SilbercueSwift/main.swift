import Foundation
import MCP
import Logging
import SilbercueSwiftCore

#if canImport(SilbercueSwiftPro)
import SilbercueSwiftPro
#endif

let logger = Logger(label: "com.silbercue.mcp")

// Handle CLI subcommands before starting MCP server
let cliArgs = CommandLine.arguments
if cliArgs.count >= 2 {
    switch cliArgs[1] {
    case "status":
        ToolRegistry.registerFreeTools()
        #if canImport(SilbercueSwiftPro)
        SilbercueSwiftPro.register()
        #endif
        let toolCount = ToolRegistry.allTools().count
        fputs("SilbercueSwift v\(SilbercueSwiftVersion.current) — \(toolCount) tools available\n", stderr)
        Foundation.exit(0)

    case "version", "--version", "-v":
        fputs("SilbercueSwift v\(SilbercueSwiftVersion.current)\n", stderr)
        Foundation.exit(0)

    default:
        break  // Unknown arg — fall through to MCP server
    }
}

// Register all tools
ToolRegistry.registerFreeTools()

#if canImport(SilbercueSwiftPro)
SilbercueSwiftPro.register()
#endif

let server = Server(
    name: "SilbercueSwift",
    version: SilbercueSwiftVersion.current,
    capabilities: .init(tools: .init(listChanged: true))
)

// List tools
await server.withMethodHandler(ListTools.self) { _ in
    .init(tools: ToolRegistry.allTools())
}

// Dispatch tool calls
await server.withMethodHandler(CallTool.self) { params in
    await ToolRegistry.dispatch(params.name, params.arguments)
}

// Run on stdio
let transport = StdioTransport(logger: logger)
try await server.start(transport: transport)
await server.waitUntilCompleted()

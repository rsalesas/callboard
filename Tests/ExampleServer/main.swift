// A server built on the kit and nothing else, for the Checker to start
// (SPEC §10): `callboard-check -- .build/debug/callboard-example-server`.
// It is not a product and no library target depends on it; it exists so
// that the Swift kit is judged by the same Checker as the Rust kit (P1).

import CallboardJSON
import CallboardMCP
import CallboardTools

var table = ToolTable(prefix: "example_")
table.add(Tool("example_echo", title: "Echo", description: "Returns what it is given.", kind: .read)
    .input(Schema.object.required("text", Schema.string.described("What to say back.")))) { arguments in
    ["text": .string(try arguments.requireString("text"))]
}
table.add(Tool("example_forget", title: "Forget", description: "Forgets everything.", kind: .destroy)) { _ in
    [:]
}

let engine = ToolEngine(table, name: "example", version: "1.0.0", instructions: "An example server.")
await StdioTransport().run(MCPServer(engine: engine, name: "example", version: "1.0.0"))

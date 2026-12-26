// What the old helper did between a host and an app, and had no tests for
// because it took a running app to see it: a call's envelope on its way to
// the host, the frame `look` returns, a resource, a subscription, a prompt.
// With the engine behind a protocol (D54) each of them is a few lines.

import Foundation
import Testing
import CallboardJSON
@testable import CallboardMCP

@Suite("tools/call")
struct ToolCallTests {
    @Test("a success is a text block holding the envelope, keys in the engine's order")
    func success() async throws {
        let engine = FakeEngine()
        let envelope: JSON = [
            "ok": true,
            "summary": ["project": "Rooftop", "scene": "sc1", "shot": "sh1"],
            "changed": ["standins.hero"],
            "warnings": [],
            "data": ["id": "hero", "at": [0, 0, 1.5]],
        ]
        await engine.answer("place", with: envelope)
        let server = await initialisedServer(engine)

        let reply = try #require(await server.handle(line:
            request(1, "tools/call", ["name": "place", "arguments": ["kind": "capsule", "zeta": 1, "alpha": 2]])))
        let result = try #require(reply["result"])
        #expect(result["isError"] == false)
        #expect(result["content"]?.arrayValue?.count == 1)
        #expect(result["content"]?[0]?["type"]?.stringValue == "text")

        // Verbatim: parsing the text gives the envelope back, order and all
        // (`==` on JSON is order-sensitive), and it opens with `ok` the way
        // §10.4 draws it rather than with whatever sorts first.
        let text = try #require(result["content"]?[0]?["text"]?.stringValue)
        #expect(try JSON.parse(text) == envelope)
        #expect(text.hasPrefix("{\n  \"ok\": true,\n  \"summary\""))

        // The arguments reach the engine untouched, in the host's order.
        let calls = await engine.calls
        #expect(calls.count == 1)
        #expect(calls[0].name == "place")
        #expect(calls[0].arguments.objectValue?.keys == ["kind", "zeta", "alpha"])
    }

    @Test("a refusal is a result with isError, carrying the envelope verbatim")
    func refusal() async throws {
        let engine = FakeEngine()
        // Deliberately not the order `fail()` builds: whatever the engine
        // wrote is what the host reads, and the MCP layer has no opinion.
        let envelope: JSON = [
            "ok": false,
            "hint": "use one of: red, blue, yellow",
            "code": "E_DUP_COLOR",
            "error": "red is already hero's colour",
        ]
        await engine.answer("place", with: envelope)
        let server = await initialisedServer(engine)

        let reply = try #require(await server.handle(line: request(1, "tools/call", ["name": "place"])))
        // A result, not a JSON-RPC error: the model reads the code and the
        // hint and adjusts (§10.4).
        #expect(reply["error"] == nil)
        #expect(reply["result"]?["isError"] == true)
        let text = try #require(reply["result"]?["content"]?[0]?["text"]?.stringValue)
        #expect(try JSON.parse(text) == envelope)
        #expect(try JSON.parse(text).objectValue?.keys == ["ok", "hint", "code", "error"])
    }

    @Test("a call with no tool name is the caller's mistake, and says so")
    func missingName() async throws {
        let server = await initialisedServer(FakeEngine())
        let reply = try #require(await server.handle(line: request(1, "tools/call", ["arguments": [:]])))
        #expect(reply["error"]?["code"]?.numberValue == -32602)
    }

    @Test("an image in the envelope is lifted into an image block, and out of the text")
    func imageLifting() async throws {
        let engine = FakeEngine()
        let jpeg = Data((0..<1000).map { UInt8($0 % 251) })
        let base64 = jpeg.base64EncodedString()
        await engine.answer("look", with: [
            "ok": true,
            "summary": ["shot": "sh1"],
            "data": ["view": "camera", "mimeType": "image/jpeg", "data": .string(base64),
                     "bytes": 1000, "width": 768, "height": 432],
        ])
        let server = await initialisedServer(engine)

        let reply = try #require(await server.handle(line: request(1, "tools/call", ["name": "look"])))
        let content = try #require(reply["result"]?["content"]?.arrayValue)
        #expect(content.count == 2)
        #expect(content[1] == ["type": "image", "data": .string(base64), "mimeType": "image/jpeg"])
        #expect(reply["result"]?["isError"] == false)

        // The bytes are in the image block once, not in the transcript too.
        let text = try #require(content[0]["text"]?.stringValue)
        #expect(!text.contains(base64))
        let stripped = try JSON.parse(text)
        #expect(stripped["data"]?["data"]?.stringValue == "<1000 bytes, returned as an image>")
        // Everything else about the frame is still there, where it was.
        #expect(stripped["data"]?.objectValue?.keys == ["view", "mimeType", "data", "bytes", "width", "height"])
        #expect(stripped["data"]?["width"]?.numberValue == 768)
    }

    @Test("counts the bytes itself when the engine did not say")
    func imageWithoutAByteCount() async throws {
        let engine = FakeEngine()
        // 1000 bytes is 1336 characters, the last two of them padding.
        let base64 = Data(repeating: 7, count: 1000).base64EncodedString()
        await engine.answer("look", with: ["ok": true, "data": ["mimeType": "image/png", "data": .string(base64)]])
        let server = await initialisedServer(engine)
        let reply = try #require(await server.handle(line: request(1, "tools/call", ["name": "look"])))
        let text = try #require(reply["result"]?["content"]?[0]?["text"]?.stringValue)
        #expect(try JSON.parse(text)["data"]?["data"]?.stringValue == "<1000 bytes, returned as an image>")
    }

    @Test("leaves alone a `data` that is not an image, whatever it is called")
    func notAnImage() async throws {
        let engine = FakeEngine()
        let envelope: JSON = ["ok": true, "data": ["mimeType": "application/json", "data": "e30="]]
        await engine.answer("export", with: envelope)
        let server = await initialisedServer(engine)
        let reply = try #require(await server.handle(line: request(1, "tools/call", ["name": "export"])))
        #expect(reply["result"]?["content"]?.arrayValue?.count == 1)
        #expect(try JSON.parse(#require(reply["result"]?["content"]?[0]?["text"]?.stringValue)) == envelope)
    }
}

@Suite("resources")
struct ResourceTests {
    @Test("resources/read returns the body as text, under the catalogue's mime type")
    func read() async throws {
        let engine = FakeEngine()
        let body: JSON = ["title": "Rooftop", "id": "p-1", "scenes": [["id": "sc1"]]]
        await engine.serve("example://project", body: body)
        await engine.serve("example://script", body: "INT. ROOFTOP — NIGHT")
        let server = await initialisedServer(engine)

        let project = try #require(await server.handle(line:
            request(1, "resources/read", ["uri": "example://project"])))
        let contents = try #require(project["result"]?["contents"]?[0])
        #expect(contents["uri"]?.stringValue == "example://project")
        #expect(contents["mimeType"]?.stringValue == "application/json")
        #expect(try JSON.parse(#require(contents["text"]?.stringValue)) == body)

        // A body that is already text goes through as text, not as a JSON
        // string with quotes round it.
        let script = try #require(await server.handle(line:
            request(2, "resources/read", ["uri": "example://script"])))
        #expect(script["result"]?["contents"]?[0]?["mimeType"]?.stringValue == "text/markdown")
        #expect(script["result"]?["contents"]?[0]?["text"]?.stringValue == "INT. ROOFTOP — NIGHT")
    }

    @Test("an unknown resource is an error that carries the engine's hint")
    func unknownResource() async throws {
        let server = await initialisedServer(FakeEngine())
        let reply = try #require(await server.handle(line: request(1, "resources/read", ["uri": "example://nope"])))
        #expect(reply["error"]?["code"]?.numberValue == -32602)
        #expect(reply["error"]?["message"]?.stringValue?.contains("available: example://project") == true)
    }

    @Test("announces a change to the URIs a client subscribed to, and to no others")
    func subscriptions() async throws {
        let engine = FakeEngine()
        let server = await initialisedServer(engine)
        #expect(await server.hasSubscriptions == false)

        let subscribed = try #require(await server.handle(line:
            request(1, "resources/subscribe", ["uri": "example://project"])))
        #expect(subscribed["result"] == [:])
        #expect(await server.hasSubscriptions)

        await engine.changed("example://project", "example://warnings", "example://project")
        let notifications = await server.flushNotifications()
        // One, not two: the second says nothing the first did not. And
        // nothing for the URI nobody asked about.
        #expect(notifications == [
            ["jsonrpc": "2.0", "method": "notifications/resources/updated",
             "params": ["uri": "example://project"]],
        ])
        // A notification has no id: it is not something to answer.
        #expect(notifications[0]["id"] == nil)

        // Drained means drained.
        #expect(await server.flushNotifications().isEmpty)

        _ = await server.handle(line: request(2, "resources/unsubscribe", ["uri": "example://project"]))
        await engine.changed("example://project")
        #expect(await server.flushNotifications().isEmpty)
        #expect(await server.hasSubscriptions == false)
    }

    @Test("says nothing before the handshake, and loses nothing by waiting")
    func nothingBeforeInitialize() async throws {
        let engine = FakeEngine()
        let server = MCPServer(engine: engine)
        _ = await server.handle(line: request(1, "resources/subscribe", ["uri": "example://project"]))
        await engine.changed("example://project")
        #expect(await server.flushNotifications().isEmpty)

        _ = await server.handle(line: request(2, "initialize", ["protocolVersion": "2025-06-18"]))
        #expect(await server.flushNotifications().count == 1)
    }
}

@Suite("prompts")
struct PromptTests {
    @Test("prompts/get renders through the engine and wraps the text as a user message")
    func get() async throws {
        let engine = FakeEngine()
        let server = await initialisedServer(engine)
        let reply = try #require(await server.handle(line: request(1, "prompts/get", [
            "name": "start_a_scene",
            "arguments": ["note": "two people argue on a roof", "count": 3],
        ])))
        #expect(reply["result"]?["messages"] == [
            ["role": "user", "content": ["type": "text", "text": "Block this: two people argue on a roof"]],
        ])
        // MCP's prompt arguments are strings; the number never reached the
        // template.
        let asked = await engine.prompts
        #expect(asked.first?.arguments == ["note": "two people argue on a roof"])
    }

    @Test("an unknown prompt is an error naming the ones there are")
    func unknownPrompt() async throws {
        let server = await initialisedServer(FakeEngine())
        let reply = try #require(await server.handle(line: request(1, "prompts/get", ["name": "nope"])))
        #expect(reply["error"]?["code"]?.numberValue == -32602)
        #expect(reply["error"]?["message"]?.stringValue == "no prompt \"nope\" — available: start_a_scene")
    }
}

@Suite("what a host is told, and what is not a request")
struct ContractTests {
    @Test("a tool's title, output schema and annotations reach the host; a private field does not")
    func annotationsPassThrough() async throws {
        let engine = FakeEngine()
        await engine.offer(tools: [[
            "name": "look", "title": "Look", "description": "Reads the frame.",
            "inputSchema": ["type": "object"],
            "outputSchema": ["type": "object"],
            "annotations": ["readOnlyHint": true, "destructiveHint": false,
                            "idempotentHint": true, "openWorldHint": false],
            "private": "not for a host",
        ]])
        let server = await initialisedServer(engine)
        let reply = try #require(await server.handle(line: request(1, "tools/list", [:])))
        let tool = try #require(reply["result"]?["tools"]?[0])
        #expect(tool.objectValue?.keys == ["name", "title", "description", "inputSchema", "outputSchema", "annotations"])
        #expect(tool["annotations"]?["readOnlyHint"] == true)
        #expect(tool["annotations"]?["destructiveHint"] == false)
    }

    @Test("a call past the deadline is refused with E_TIMEOUT and told to stop, whatever the engine")
    func deadline() async throws {
        let engine = Dawdler()
        let server = MCPServer(engine: engine, deadline: .milliseconds(40))
        let began = ContinuousClock.now
        let reply = try #require(await server.handle(line: request(1, "tools/call", ["name": "heeds"])))
        #expect(ContinuousClock.now - began < .seconds(2))
        #expect(reply["result"]?["isError"] == true)
        #expect(reply["result"]?["structuredContent"]?["code"] == "E_TIMEOUT")
        // Told to stop, it stopped, and the moment is quiet again.
        #expect(await server.quiet(within: .seconds(2)))
        #expect(await engine.stopped == 1)
        // A call that keeps the deadline is answered as ever.
        let quick = try #require(await server.handle(line: request(2, "tools/call", ["name": "quick"])))
        #expect(quick["result"]?["isError"] == false)
    }

    @Test("no call starts beside one that passed its deadline and has not stopped; while it runs on, the moment is not quiet")
    func deafPastDeadline() async throws {
        let engine = Dawdler()
        let server = MCPServer(engine: engine, deadline: .milliseconds(40))
        let late = try #require(await server.handle(line: request(1, "tools/call", ["name": "deaf"])))
        #expect(late["result"]?["structuredContent"]?["code"] == "E_TIMEOUT")
        #expect(await server.isQuiet == false)

        let refused = try #require(await server.handle(line: request(2, "tools/call", ["name": "quick"])))
        #expect(refused["result"]?["isError"] == true)
        #expect(refused["result"]?["structuredContent"]?["code"] == "E_BUSY")
        #expect(await engine.started == 1, "the second call never reached the engine")
        // Everything but a call is answered meanwhile.
        #expect(await server.handle(line: request(3, "ping"))?["result"] != nil)

        #expect(await server.quiet(within: .seconds(3)))
        let after = try #require(await server.handle(line: request(4, "tools/call", ["name": "quick"])))
        #expect(after["result"]?["isError"] == false)
    }

    @Test("a call the host cancels is told to stop, and its answer is still the engine's")
    func cancelledBeforeDeadline() async throws {
        let engine = Dawdler()
        let server = MCPServer(engine: engine, deadline: .seconds(30))
        let call = Task { await server.handle(line: request(1, "tools/call", ["name": "heeds"])) }
        while await engine.started < 1 { try await Task.sleep(for: .milliseconds(2)) }
        call.cancel()
        let reply = try #require(await call.value)
        #expect(reply["result"]?["structuredContent"]?["code"] == "E_STOPPED")
        #expect(await engine.stopped == 1)
    }

    @Test("the envelope is sent as structured content as well as text, on the revisions that have the field")
    func structuredContent() async throws {
        for (revision, has) in [("2025-11-25", true), ("2025-06-18", true), ("2025-03-26", false), ("2024-11-05", false)] {
            let engine = FakeEngine()
            await engine.answer("look", with: ["ok": true, "zeta": 1, "alpha": ["b": 2]])
            await engine.answer("place", with: ["ok": false, "code": "E_NOT_TODAY", "error": "Not today.", "hint": ""])
            let server = MCPServer(engine: engine)
            _ = await server.handle(line: request(1, "initialize", ["protocolVersion": .string(revision)]))
            for (id, name, failed) in [(2, "look", false), (3, "place", true)] {
                let reply = try #require(await server.handle(line: request(id, "tools/call", ["name": .string(name)])))
                let result = try #require(reply["result"])
                #expect(result["isError"] == .bool(failed), "\(revision)")
                let text = try JSON.parse(try #require(result["content"]?[0]?["text"]?.stringValue))
                #expect(text["ok"] == .bool(!failed))
                #expect((result["structuredContent"] != nil) == has, "\(revision)")
                if has {
                    // The same value, keys in the order the engine wrote them.
                    #expect(result["structuredContent"] == text)
                    #expect(result["structuredContent"]?.objectValue?.keys == text.objectValue?.keys)
                    #expect(result.objectValue?.keys == ["content", "structuredContent", "isError"])
                }
            }
        }
    }

    @Test("outside a session, statelessly, and when the engine is gone, the result is structured too; an image is not in it twice")
    func structuredContentElsewhere() async throws {
        let engine = FakeEngine()
        await engine.answer("look", with: ["ok": true, "data": ["data": "QUJD", "mimeType": "image/png", "bytes": 3]])
        let server = MCPServer(engine: engine)
        // No handshake: answered under the newest revision.
        let early = try #require(await server.handle(line: request(1, "tools/call", ["name": "look"]))?["result"])
        #expect(early["structuredContent"]?["data"]?["data"] == "<3 bytes, returned as an image>")
        #expect(early["content"]?[1]?["type"] == "image")
        #expect(try JSON.parse(try #require(early["content"]?[0]?["text"]?.stringValue)) == early["structuredContent"])

        let meta: JSON = ["io.modelcontextprotocol/protocolVersion": "2026-07-28",
                          "io.modelcontextprotocol/clientCapabilities": [:]]
        let stateless = try #require(await server.handle(line:
            request(2, "tools/call", ["_meta": meta, "name": "look"]))?["result"])
        #expect(stateless["structuredContent"]?["ok"] == true)
        #expect(stateless["resultType"] == "complete")

        // An engine that does not answer: no answer at all is still an
        // Envelope, in both places.
        let absent = MCPServer(engine: FakeEngine(ready: false))
        let gone = try #require(await absent.handle(line: request(3, "tools/call", ["name": "export"]))?["result"])
        #expect(gone["isError"] == true)
        #expect(gone["structuredContent"]?["ok"] == false)
        #expect(gone["structuredContent"]?["code"] == .string(EngineError.gone))
    }

    @Test("each sessioned revision is agreed when asked for, and an unknown one gets the newest")
    func revisions() async throws {
        for revision in ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"] {
            let server = MCPServer(engine: FakeEngine())
            let hello = try #require(await server.handle(line: request(1, "initialize", ["protocolVersion": .string(revision)])))
            #expect(hello["result"]?["protocolVersion"]?.stringValue == revision)
        }
        let server = MCPServer(engine: FakeEngine())
        let hello = try #require(await server.handle(line: request(1, "initialize", ["protocolVersion": "1999-01-01"])))
        #expect(hello["result"]?["protocolVersion"] == "2025-11-25")
    }

    @Test("icons the engine gives for a tool, a resource or a prompt reach the host; anything else called icons does not")
    func icons() async throws {
        let icon: JSON = [["src": "https://example.com/icon.png", "mimeType": "image/png", "sizes": ["48x48"]]]
        let engine = FakeEngine()
        await engine.offer(tools: [
            ["name": "look", "description": "Reads the frame.", "inputSchema": ["type": "object"], "icons": icon],
            ["name": "place", "description": "Places.", "inputSchema": ["type": "object"], "icons": "not a list"],
        ])
        let server = await initialisedServer(engine)
        let tools = try #require(await server.handle(line: request(1, "tools/list"))?["result"]?["tools"])
        #expect(tools[0]?["icons"] == icon)
        #expect(tools[0]?.objectValue?.keys == ["name", "description", "inputSchema", "icons"])
        #expect(tools[1]?["icons"] == nil)

        let catalogue = Catalogue([
            "resources": [["uri": "example://project", "name": "project", "icons": icon]],
            "prompts": [["name": "start", "icons": icon], ["name": "plain"]],
        ])
        #expect(catalogue.resources[0]["icons"] == icon)
        #expect(catalogue.prompts[0]["icons"] == icon)
        #expect(catalogue.prompts[1].objectValue?.keys == ["name", "description", "arguments"])
    }

    @Test("a tool the engine never listed is a protocol error, and the engine is not asked")
    func unknownTool() async throws {
        let engine = FakeEngine()
        let server = await initialisedServer(engine)
        let reply = try #require(await server.handle(line:
            request(1, "tools/call", ["name": "no_such_tool", "arguments": [:]])))
        #expect(reply["error"]?["code"]?.numberValue == -32602)
        #expect(reply["result"] == nil)
        #expect(await engine.calls.isEmpty)
    }

    @Test("a batch and an object with no method are answered as invalid requests")
    func notARequest() async throws {
        let server = await initialisedServer(FakeEngine())
        let batch = try #require(await server.handle(line: #"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#))
        #expect(batch["error"]?["code"]?.numberValue == -32600)
        #expect(batch["id"]?.isNull == true)
        let bare = try #require(await server.handle(line: #"{"jsonrpc":"2.0","id":7}"#))
        #expect(bare["error"]?["code"]?.numberValue == -32600)
        #expect(bare["id"]?.numberValue == 7)
        // A reply, and a notification with no method, take no answer.
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","id":7,"result":{}}"#) == nil)
        #expect(await server.handle(line: #"{"jsonrpc":"2.0"}"#) == nil)
    }
}

/// An engine that is not a tool table, with three tools: one answers at
/// once, one waits and heeds being told to stop, one waits and does not.
private actor Dawdler: EngineClient {
    private(set) var started = 0
    private(set) var stopped = 0

    func catalogue() -> JSON {
        let tool = { (name: String) -> JSON in ["name": .string(name), "description": "Waits.", "inputSchema": ["type": "object"]] }
        return ["server": ["name": "example", "version": "1"], "instructions": "",
                "tools": [tool("quick"), tool("heeds"), tool("deaf")], "resources": [], "prompts": []]
    }

    func call(name: String, arguments: JSON) async -> JSON {
        started += 1
        switch name {
        case "heeds":
            do { try await Task.sleep(for: .seconds(30)) } catch {
                stopped += 1
                return ["ok": false, "code": "E_STOPPED", "error": "stopped", "hint": ""]
            }
        case "deaf":
            await withCheckedContinuation { done in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { done.resume() }
            }
        default: break
        }
        return ["ok": true]
    }

    func read(uri: String) throws -> JSON { throw EngineError("no resource") }
    func prompt(name: String, arguments: JSON) throws -> JSON { throw EngineError("no prompt") }
    func drainUpdates() -> [String] { [] }
}

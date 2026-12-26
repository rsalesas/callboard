// A Model Context Protocol server — newline-delimited JSON-RPC 2.0 (§10.1,
// D9). Cloned from an earlier product's proven implementation and extended with what
// §10 needs that it did not have: resources, resource subscriptions,
// prompts, logging, and notifications.
//
// Hand-rolled rather than taken from an SDK, per PD1 and PD13: that
// version is already in service against the same hosts, and `kit` has no
// dependencies. When this was written it was a bridge with no engine in it;
// D54 moved the engine into the same process, and the one thing that
// changed here is what the server is handed — an `EngineClient` rather than
// a connection to an app. It still knows no tool by name. Swapping in the
// official Swift MCP SDK later is a change inside this file.
//
// This file does not touch stdout. It turns one line into at most one
// reply, and says which notifications are owed; `StdioTransport` owns the
// pipe. That is what lets every behaviour below be tested without one.
//
// Everything is `CallboardJSON`, not `JSONSerialization` (PD14): an
// envelope's keys reach the host in the order the engine wrote them, and a
// reply is `JSON.stringify`'s compact form, which has no raw newline in it.
// One consequence worth knowing: a JSON-RPC id is a `Double` on its way
// through, so an integer id above 2⁵³ would not come back as it went in.
// Hosts count from zero or send strings.

import Synchronization
import CallboardJSON
import CallboardTools

public actor MCPServer {
    private let engine: any EngineClient
    private var catalogue: Catalogue?
    /// URIs a client has asked to be told about. MCP wants a subscription
    /// per resource; the engine tells us about all of them, so this is the
    /// filter rather than anything the engine needs to know.
    private var subscribed = Set<String>()
    private var initialised = false
    /// The open `subscriptions/listen` requests of the stateless revision,
    /// oldest first: each one's id, which is its subscription's, and the
    /// resources it asked to hear about.
    private var listening: [(key: String, id: JSON, uris: [String], tools: Bool)] = []
    /// Changes a session subscribed to that could not be announced yet,
    /// because its handshake had not happened when they were drained.
    private var held: [String] = []
    /// Notices decided on and not yet written: the pipe is the transport's.
    private var owed: [JSON] = []

    private let name: String
    private let version: String
    private let deadline: Duration
    /// Calls that passed the deadline and have not yet returned.
    private var lingering = 0

    // Hand-over (SPEC §8.5). What a session agreed and what the host was
    // last told are kept so that they can be carried to another server.
    /// Whether this server's product hands over, and so says that a
    /// changed tool list is announced.
    private let handsOver: Bool
    private var agreed: String?
    private var client = JSON.null
    private var clientCapabilities = JSON.null
    /// What this session was told at its handshake, which holds for its life.
    private var announcesTools = false
    /// The digest of the tool list the host was last given.
    private var listed: String?
    /// Whether `listed` came from another server and is yet to be compared.
    private var carried = false
    /// Messages being answered at this moment.
    private var inFlight = 0
    /// Set while holding: how many messages may be held.
    private var holding: Int?
    /// The hand-over was called off, and the transport has yet to take
    /// what was held (`takeReleased`).
    private var releasing = false
    /// Whether whoever owns the pipe answers what a hand-over called off
    /// had held. See `whenOwed`.
    private var takesHeld = false
    private var heldMessages: [JSON] = []
    /// Held messages this server is to answer itself.
    private var backlog: [JSON] = []
    /// Tells the transport that something is owed while the host is quiet.
    private var wake: (@Sendable () -> Void)?

    /// - Parameters:
    ///   - name, version: what `serverInfo` says when the engine's catalogue
    ///     does not say otherwise — typically the product's command and version.
    ///   - handsOver: whether the product may hand a connection to a newer
    ///     build of itself. A server that does tells its host that a changed
    ///     tool list is announced, since after a hand-over it may be.
    ///   - resuming: what another server left for this one.
    ///   - deadline: how long a tool call may take, whatever the engine
    ///     (SPEC §5.4). Past it the host is sent a refusal with `E_TIMEOUT`
    ///     and the call is told to stop.
    public init(engine: any EngineClient, name: String = "mcp-server", version: String = "0",
                deadline: Duration = .seconds(200), handsOver: Bool = false, resuming: HandOver? = nil) {
        self.deadline = deadline
        self.engine = engine
        self.name = name
        self.version = version
        self.handsOver = handsOver
        guard let resuming else { return }
        initialised = resuming.revision != nil
        agreed = resuming.revision
        client = resuming.client
        clientCapabilities = resuming.capabilities
        announcesTools = resuming.announcesTools
        subscribed = Set(resuming.subscriptions)
        listening = resuming.listening.map { ($0.id.stringified(), $0.id, $0.resources, $0.tools) }
        listed = resuming.fingerprint
        carried = true
        backlog = resuming.held
    }

    /// Whether anybody is waiting to hear about a change — which is the
    /// only time it is worth asking the engine while the host is quiet.
    public var hasSubscriptions: Bool { (initialised && !subscribed.isEmpty) || !listening.isEmpty }

    /// Handles one line. Returns the reply, or nil for a notification —
    /// which must never be answered.
    ///
    /// An actor is re-entrant across an `await`, and the engine is awaited
    /// below; what keeps requests one at a time is the transport, which
    /// hands over the next only when this has returned. The one thing it
    /// lets in while a call is running is `ping`, which touches neither
    /// the engine nor anything kept here.
    public func handle(line: String) async -> JSON? {
        guard let message = try? JSON.parse(line) else {
            return ["jsonrpc": "2.0", "id": nil, "error": ["code": -32700, "message": "parse error"]]
        }
        return await handle(message: message)
    }

    /// Handles one line that has already been read as JSON. The transport
    /// reads a line once, to see whether it may be answered out of turn,
    /// and hands over what it read.
    public func handle(message: JSON) async -> JSON? {
        if let limit = holding {
            // Held, not refused: whoever serves this host next answers it.
            if heldMessages.count < limit {
                heldMessages.append(message)
                return nil
            }
            // Past the limit a request is refused, so that the host is
            // not left waiting for an answer nobody will give; a
            // notification, which is owed none, is dropped.
            guard let id = message["id"], !id.isNull, message["method"] != nil else { return nil }
            return reply(id: id, code: -32000,
                         message: "the server is handing over to a new build and is holding all it can; ask again")
        }
        inFlight += 1
        defer { inFlight -= 1 }
        return await respond(to: message)
    }

    private func respond(to message: JSON) async -> JSON? {
        // JSON, but not a request: a batch (an array, which no revision
        // this server speaks allows), a bare value, or an object with no
        // method. It is answered, so that a host is not left waiting.
        guard message.objectValue != nil else {
            return ["jsonrpc": "2.0", "id": nil, "error": ["code": -32600, "message": "invalid request"]]
        }
        guard let method = message["method"]?.stringValue else {
            guard let id = message["id"], !id.isNull else { return nil }
            // A reply to something this server never asked.
            if message["result"] != nil || message["error"] != nil { return nil }
            return reply(id: id, code: -32600, message: "invalid request")
        }
        let params = message["params"]?.objectValue == nil ? JSON.object(JSONObject()) : message["params"]!
        diagnostic("← \(method)")

        guard let id = message["id"], !id.isNull else {
            // Notifications, which are never answered. `initialized` means
            // "carry on". A cancellation means something for one kind of
            // request only, the one that stays open: it ends the
            // subscription a listening request began. Calls are answered
            // one at a time, so there is never another in flight to stop.
            if method == "notifications/cancelled", let cancelled = params["requestId"] {
                let key = cancelled.stringified()
                listening.removeAll { $0.key == key }
            }
            return nil
        }

        // Mode is read from the request (§5.1): one that names a revision
        // in its metadata is answered statelessly, with no session and no
        // opening exchange; anything else is answered as it always was. A
        // revision this server does not speak is refused with the ones it
        // does, so a host can pick one and ask again.
        let named = params["_meta"]?[Self.versionKey]?.stringValue
        if let named, !MCP_STATELESS_VERSIONS.contains(named) {
            return ["jsonrpc": "2.0", "id": id, "error": [
                "code": -32022, "message": "Unsupported protocol version",
                "data": ["supported": .array((MCP_STATELESS_VERSIONS + MCP_PROTOCOL_VERSIONS).map(JSON.string)),
                         "requested": .string(named)],
            ]]
        }
        // A stateless request missing a required field is malformed, and
        // the client's capabilities are required on every one (revision
        // 2026-07-28, which exempts no method).
        if named != nil, params["_meta"]?[Self.capabilitiesKey]?.objectValue == nil {
            return reply(id: id, code: -32602,
                         message: "every request must carry \(Self.capabilitiesKey) in _meta")
        }
        // A probe without a revision is answered in the stateless shape.
        let stateless = named != nil || method == "server/discover"

        let answer = await answer(method, id: id, params: params, stateless: stateless)
        guard stateless, let result = answer["result"] else { return answer }
        return reply(id: id, result: await complete(result, lifetime: lifetime(of: method)))
    }

    /// One request, answered as a session would answer it. What the
    /// stateless revision took away is not answered under it, and what it
    /// added to every result is added by the caller.
    private func answer(_ method: String, id: JSON, params: JSON, stateless: Bool) async -> JSON {
        switch method {
        // The stateless revision has no opening exchange, so there
        // `initialize` is a method that does not exist. The revisions that
        // do exist are named, for a host with nothing else to go on.
        case "initialize" where stateless:
            return ["jsonrpc": "2.0", "id": id, "error": [
                "code": -32601, "message": "method 'initialize' is not supported: this revision has no opening exchange",
                "data": ["supported": .array((MCP_STATELESS_VERSIONS + MCP_PROTOCOL_VERSIONS).map(JSON.string))],
            ]]
        case "initialize":   return await handleInitialize(id: id, params: params)
        case "server/discover": return await discover(id: id)
        case "ping" where !stateless: return reply(id: id, result: [:])
        case "subscriptions/listen" where stateless: return await listen(id: id, params: params)
        case "tools/list":
            let answer = await listing(id: id, key: "tools") { $0.tools }
            if answer["result"] != nil, let catalogue { listed = Self.fingerprint(of: catalogue) }
            return answer
        case "tools/call":   return await callTool(id: id, params: params)
        case "resources/list": return await listing(id: id, key: "resources") { $0.resources }
        case "resources/templates/list": return reply(id: id, result: ["resourceTemplates": []])
        case "resources/read": return await readResource(id: id, params: params)
        case "resources/subscribe" where !stateless:
            // What changed before this was asked is not this subscriber's.
            await settle()
            if let uri = params["uri"]?.stringValue { subscribed.insert(uri) }
            return reply(id: id, result: [:])
        case "resources/unsubscribe" where !stateless:
            if let uri = params["uri"]?.stringValue { subscribed.remove(uri) }
            return reply(id: id, result: [:])
        case "prompts/list": return await listing(id: id, key: "prompts") { $0.prompts }
        case "prompts/get":  return await getPrompt(id: id, params: params)
        case "logging/setLevel" where !stateless: return reply(id: id, result: [:])
        default:
            return reply(id: id, code: -32601, message: "method '\(method)' is not supported")
        }
    }

    // MARK: - The stateless revision

    /// Where a stateless request names its revision, and where a result
    /// names who answered: both under `_meta`.
    static let versionKey = "io.modelcontextprotocol/protocolVersion"
    static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    static let serverInfoKey = "io.modelcontextprotocol/serverInfo"
    /// Where a notification names the listening request it belongs to.
    static let subscriptionKey = "io.modelcontextprotocol/subscriptionId"

    /// The stateless revision's one long-lived request. It is acknowledged
    /// with a notification and not answered: what comes back from here is
    /// the line owed to the host, which for once is not a reply. The
    /// subscription then stays open until the host cancels the request or
    /// goes, and its id is the request's.
    ///
    /// The acknowledgement names only what will be sent. What a server
    /// offers is fixed when it starts, so no list changes while it runs;
    /// the tool list is agreed to only by a server whose product hands
    /// over, since the build that takes over may list other tools. A
    /// resource is announced when the engine says it changed.
    private func listen(id: JSON, params: JSON) async -> JSON {
        guard let filter = params["notifications"]?.objectValue else {
            return reply(id: id, code: -32602, message: "subscriptions/listen needs notifications")
        }
        // What changed before this was asked is not this subscription's.
        await settle()
        var agreed = JSONObject()
        let tools = handsOver && filter["toolsListChanged"]?.boolValue == true
        if tools { agreed["toolsListChanged"] = true }
        var uris: [String] = []
        if let asked = filter["resourceSubscriptions"]?.arrayValue {
            uris = asked.compactMap(\.stringValue)
            agreed["resourceSubscriptions"] = .array(uris.map(JSON.string))
        }
        // An id used again replaces the subscription it named before.
        let key = id.stringified()
        listening.removeAll { $0.key == key }
        listening.append((key, id, uris, tools))
        return ["jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
                "params": ["_meta": [Self.subscriptionKey: id], "notifications": .object(agreed)]]
    }

    /// What a host learns without a session: the revisions spoken, newest
    /// first, and what `initialize` would have told it.
    private func discover(id: JSON) async -> JSON {
        let catalogue = try? await loadCatalogue()
        return reply(id: id, result: [
            "supportedVersions": .array((MCP_STATELESS_VERSIONS + MCP_PROTOCOL_VERSIONS).map(JSON.string)),
            "capabilities": capabilities,
            "instructions": .string(catalogue?.instructions ?? ""),
        ])
    }

    /// How long a host may keep a result, in milliseconds, for the results
    /// the revision wants it said of: discovery, the listings and a read.
    /// A listing that only changes with the build is kept five minutes;
    /// what can change between two calls is not kept at all. A tool call
    /// and a prompt say nothing.
    private func lifetime(of method: String) -> Int? {
        switch method {
        // Discovery answered without the engine carries a name made up
        // here, which is not one to keep.
        case "server/discover": catalogue == nil ? 0 : 300_000
        case "tools/list", "prompts/list", "resources/templates/list": 300_000
        case "resources/list", "resources/read": 0
        default: nil
        }
    }

    /// A stateless result says it is complete and who answered; with a
    /// lifetime it also says how long it may be kept, and that it is this
    /// host's alone to keep (revision 2026-07-28: `resultType` on every
    /// result; `ttlMs` and `cacheScope` on discovery, the listings and
    /// `resources/read`, and on nothing else).
    private func complete(_ result: JSON, lifetime: Int?) async -> JSON {
        var object = result.objectValue ?? JSONObject()
        object["resultType"] = "complete"
        var meta = object["_meta"]?.objectValue ?? JSONObject()
        meta[Self.serverInfoKey] = await serverInfo()
        object["_meta"] = .object(meta)
        if let lifetime {
            object["ttlMs"] = .number(Double(lifetime))
            object["cacheScope"] = "private"
        }
        return .object(object)
    }

    /// The engine's own name and version, or — when it cannot say yet —
    /// the ones this server was made with.
    private func serverInfo() async -> JSON {
        (try? await loadCatalogue())?.server ?? ["name": .string(name), "version": .string(version)]
    }

    /// What `initialize` and discovery both say this server can do. A
    /// change to a resource is announced in either mode: to a session that
    /// subscribed, and on a listening request that named it.
    private var capabilities: JSON {
        ["tools": ["listChanged": .bool(handsOver)],
         "resources": ["subscribe": true, "listChanged": false],
         "prompts": ["listChanged": false]]
    }

    // MARK: - Handshake

    private func handleInitialize(id: JSON, params: JSON) async -> JSON {
        let requested = params["protocolVersion"]?.stringValue ?? ""
        let version = MCP_PROTOCOL_VERSIONS.contains(requested) ? requested : MCP_PROTOCOL_VERSIONS[0]
        initialised = true
        agreed = version
        client = params["clientInfo"] ?? .null
        clientCapabilities = params["capabilities"] ?? .null
        announcesTools = handsOver

        // The instructions come from the engine, not from here (PD1): the
        // MCP layer knows no tool by name, and §10.2's text lives with the
        // vocabulary it quotes. If the engine cannot answer yet, answer the
        // handshake anyway and ask again on the first real call — refusing
        // to initialize would make the host give up on the server entirely.
        let catalogue = try? await loadCatalogue()
        return reply(id: id, result: [
            "protocolVersion": .string(version),
            "capabilities": capabilities,
            "serverInfo": await serverInfo(),
            "instructions": .string(catalogue?.instructions ?? ""),
        ])
    }

    // MARK: - Catalogue-driven listings

    /// Asked for once and kept: what a server offers is decided by what it
    /// was started with (Q15), which is why no list changes while it runs.
    /// Only a hand-over to another build can change one, and only the tool
    /// list is then announced. A failure is *not* kept, so the next request
    /// asks again.
    private func loadCatalogue() async throws -> Catalogue {
        if let catalogue { return catalogue }
        let loaded = Catalogue(try await engine.catalogue())
        catalogue = loaded
        return loaded
    }

    private func listing(id: JSON, key: String, _ pick: (Catalogue) -> [JSON]) async -> JSON {
        do { return reply(id: id, result: .object(JSONObject([(key, .array(pick(try await loadCatalogue())))]))) }
        catch let error as EngineError {
            // A readable message beats an empty list here: the host shows
            // the server as broken either way, and this way the reason is
            // in the transcript.
            diagnostic("catalogue unavailable: \(error.description)")
            return reply(id: id, code: -32603, message: error.sentence)
        } catch {
            return reply(id: id, code: -32603, message: "\(error)")
        }
    }

    // MARK: - Tools

    private func callTool(id: JSON, params: JSON) async -> JSON {
        guard let name = params["name"]?.stringValue else {
            return reply(id: id, code: -32602, message: "missing tool name")
        }
        // Passed through untouched when it is an object; validation is the
        // engine's, which is what keeps "forwards unchanged" true for the
        // part that matters.
        let arguments = params["arguments"]?.objectValue == nil ? JSON.object(JSONObject()) : params["arguments"]!
        // A tool the engine never listed is a mistake in the request, not a
        // refusal by a tool (MCP: -32602). With no catalogue to consult the
        // engine is asked, and says what it says.
        if let catalogue = try? await loadCatalogue(), !catalogue.hasTool(name) {
            return reply(id: id, code: -32602, message: "unknown tool '\(name)'")
        }
        do {
            let envelope = try await call(name, arguments: arguments)
            // §10.4: a refusal is a result the model can read and act on,
            // not a JSON-RPC error. The envelope goes through as it came —
            // the MCP layer "never rewrites them" (PD1) — and `isError` is
            // read off it rather than decided here.
            let said = strippingImage(envelope)
            return reply(id: id, result: content(pretty(said), structured: said,
                                                 isError: envelope["ok"]?.boolValue == false,
                                                 image: imageIn(envelope)))
        } catch let error as EngineError {
            // No answer at all is still reported the way a refusal is, so
            // the model reads a code and a hint instead of a transport
            // error it can do nothing with.
            return reply(id: id, result: content(pretty(error.envelope), structured: error.envelope, isError: true))
        } catch {
            return reply(id: id, result: content("\(error)", isError: true))
        }
    }

    /// The Envelope is sent twice on purpose (SPEC §7.1): as text and as
    /// structured content, because hosts differ in which they pass to the
    /// model. The two say the same thing: the structured copy is the value
    /// the text prints. Structured content came with revision 2025-06-18, so
    /// a session that agreed an earlier one is sent the text alone.
    /// Asks the engine, and waits for it no longer than the deadline. Past
    /// it the call is told to stop and the host is answered with a refusal;
    /// a call that does not stop is left to return in its own time, and
    /// until it has, no other is started beside it (SPEC §5.4: in turn),
    /// since it may still be changing what the next would read.
    private func call(_ name: String, arguments: JSON) async throws -> JSON {
        guard lingering == 0 else {
            return ["ok": false, "code": .string(Code.busy), "error": "an earlier call is still stopping",
                    "hint": "Try again in a moment."]
        }
        let engine = engine
        let work = Task { try await engine.call(name: name, arguments: arguments) }
        // Whichever comes first, the answer or the deadline, is taken once.
        let taken = Mutex<CheckedContinuation<Result<JSON, any Error>?, Never>?>(nil)
        let take: @Sendable (Result<JSON, any Error>?) -> Void = { outcome in
            taken.withLock { waiting in
                waiting?.resume(returning: outcome)
                waiting = nil
            }
        }
        let timer = Task { [deadline] in
            if (try? await Task.sleep(for: deadline)) != nil { take(nil) }
        }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                taken.withLock { $0 = continuation }
                Task { take(await work.result) }
            }
        } onCancel: {
            // The host cancelled: the engine is told, and its answer, or
            // the deadline, still ends the wait.
            work.cancel()
        }
        timer.cancel()
        guard let outcome else {
            work.cancel()
            lingering += 1
            Task {
                _ = await work.result
                self.returned()
            }
            return ["ok": false, "code": .string(Code.timeout),
                    "error": .string("\(name) did not finish within \(deadline.components.seconds) s"),
                    "hint": ""]
        }
        return try outcome.get()
    }

    private func returned() { lingering -= 1 }

    private func content(_ text: String, structured: JSON? = nil, isError: Bool,
                         image: (data: String, mimeType: String)? = nil) -> JSON {
        var blocks: [JSON] = [["type": "text", "text": .string(text)]]
        // PD1: "`look` additionally returns a JPEG the helper wraps as an
        // image content block." The wrapping is the server's now, and it
        // still knows no tool by name — it looks for an image in the
        // envelope, not for a tool called look, so a later tool that
        // returns a frame needs nothing here.
        if let image {
            blocks.append(["type": "image", "data": .string(image.data), "mimeType": .string(image.mimeType)])
        }
        var result = JSONObject([("content", .array(blocks))])
        if let structured, structured.objectValue != nil, hasStructuredContent {
            result["structuredContent"] = structured
        }
        result["isError"] = .bool(isError)
        return .object(result)
    }

    /// Whether the revision this host speaks has structured content: every
    /// one but the two sessioned revisions before 2025-06-18. A request
    /// outside a session is answered under the newest, which has it.
    private var hasStructuredContent: Bool {
        guard initialised, let agreed else { return true }
        return agreed >= "2025-06-18"
    }

    /// An envelope's `data` carrying base64 image bytes, if it has one.
    private func imageIn(_ envelope: JSON) -> (data: String, mimeType: String)? {
        guard let data = envelope["data"],
              let base64 = data["data"]?.stringValue,
              let mimeType = data["mimeType"]?.stringValue,
              mimeType.hasPrefix("image/") else { return nil }
        return (base64, mimeType)
    }

    /// The same envelope with the image bytes taken out of the text block.
    /// Base64 in the transcript as well as in the image block would double
    /// what the frame costs the agent's context, which is the one thing
    /// §16.3 budgets `look` against. The note stands where the bytes stood,
    /// so the rest of the envelope reads in the order it was written.
    private func strippingImage(_ envelope: JSON) -> JSON {
        guard let image = imageIn(envelope),
              var outer = envelope.objectValue, var data = outer["data"]?.objectValue else { return envelope }
        // The engine says how many bytes the frame is; if one ever does
        // not, the base64 says it too — four characters to three bytes,
        // less the padding.
        let count = data["bytes"]?.numberValue.map(JS.string)
            ?? String(image.data.utf8.count / 4 * 3 - image.data.utf8.reversed().prefix { $0 == 0x3D }.count)
        data["data"] = .string("<\(count) bytes, returned as an image>")
        outer["data"] = .object(data)
        return .object(outer)
    }

    // MARK: - Resources

    private func readResource(id: JSON, params: JSON) async -> JSON {
        guard let uri = params["uri"]?.stringValue else {
            return reply(id: id, code: -32602, message: "missing resource uri")
        }
        do {
            let body = try await engine.read(uri: uri)
            let mime = (try? await loadCatalogue())?.mimeType(for: uri) ?? "application/json"
            return reply(id: id, result: [
                "contents": [["uri": .string(uri), "mimeType": .string(mime), "text": .string(pretty(body))]],
            ])
        } catch let error as EngineError {
            return reply(id: id, code: -32602, message: error.sentence)
        } catch {
            return reply(id: id, code: -32603, message: "\(error)")
        }
    }

    /// Turns what the engine says has changed into MCP notifications, for
    /// the URIs a client actually asked about, and hands them to whoever
    /// owns the pipe. Whether a host forwards them to its agent is the
    /// host's business (S4) — the design assumes it does not, and the agent
    /// rereads.
    ///
    /// A URI named twice in one drain is announced once. The notification
    /// says "this changed, read it again", and saying so twice in a row
    /// tells a host nothing the first did not; a run of edits between two
    /// flushes used to cost one line each.
    ///
    /// A session is told of the URIs it subscribed to, once its handshake
    /// has happened. A listening request is told of the ones it named,
    /// each notification carrying that request's id, and is never told of
    /// anything else.
    ///
    /// Who is told is settled when the engine is asked, not when the pipe
    /// is next free: a change belongs to whoever was listening when it was
    /// learned of, and nothing is owed to a listener who came later.
    public func flushNotifications() async -> [JSON] {
        await settle()
        let notifications = owed
        owed = []
        return notifications
    }

    /// Asks the engine what changed and decides who is owed a notice of it,
    /// among those listening now. Called before anybody new starts
    /// listening, so that what happened before they asked is not theirs,
    /// and whenever the pipe is free to carry what is owed.
    ///
    /// A change nobody asked about is dropped, as the crate drops it. The
    /// one thing kept is a session's: a URI it subscribed to before its
    /// handshake is announced once the handshake has happened, since it
    /// did ask and may not be told yet.
    private func settle() async {
        let drained = await engine.drainUpdates()
        var seen = Set<String>()
        let changed = drained.filter { seen.insert($0).inserted }

        let sessioned = changed.filter(subscribed.contains)
        if initialised {
            var told = Set<String>()
            owed += (held + sessioned).filter { told.insert($0).inserted }.map {
                ["jsonrpc": "2.0", "method": "notifications/resources/updated", "params": ["uri": .string($0)]]
            }
            held = []
        } else {
            held += sessioned.filter { !held.contains($0) }
        }
        for stream in listening {
            owed += changed.filter(stream.uris.contains).map {
                ["jsonrpc": "2.0", "method": "notifications/resources/updated",
                 "params": ["_meta": [Self.subscriptionKey: stream.id], "uri": .string($0)]]
            }
        }
    }

    // MARK: - Hand-over

    /// Whether this is a moment at which nothing would be lost by stopping:
    /// no message is being answered, and no tool is still running past the
    /// deadline its call was given.
    public var isQuiet: Bool {
        get async {
            guard inFlight == 0, lingering == 0 else { return false }
            return await engine.isSettled()
        }
    }

    /// Waits for a quiet moment. False if none came in time, or the caller
    /// was cancelled.
    public func quiet(within patience: Duration) async -> Bool {
        let until = ContinuousClock.now + patience
        while !(await isQuiet) {
            guard ContinuousClock.now < until,
                  (try? await Task.sleep(for: .milliseconds(10))) != nil else { return false }
        }
        return true
    }

    /// From now on, what arrives is kept and not answered, up to `limit`
    /// messages. What is already being answered is answered.
    public func hold(limit: Int = 64) {
        if holding == nil { holding = max(0, limit) }
        // Called off and not yet let go of: the hand-over is on again,
        // and what was held is still held.
        releasing = false
    }

    /// The state of this connection, for the server that takes it over.
    /// Nil unless the server is holding and the moment is quiet. Taking it
    /// changes nothing: the server goes on holding, and a later value
    /// holds whatever arrived in between.
    public func handOver() async -> HandOver? {
        guard holding != nil, !releasing, await isQuiet, !releasing else { return nil }
        return HandOver(
            revision: initialised ? agreed : nil, client: client, capabilities: clientCapabilities,
            announcesTools: announcesTools, subscriptions: subscribed.sorted(),
            listening: listening.map { HandOver.Listening(id: $0.id, resources: $0.uris, tools: $0.tools) },
            fingerprint: listed, held: heldMessages + backlog)
    }

    /// The hand-over is off: this server answers what it held, and
    /// carries on.
    ///
    /// Behind a transport that takes what was held itself (`whenOwed`
    /// with `takesHeld`), this only says so and returns: the transport
    /// asks for it with `takeReleased` when it is next free, and answers
    /// it as it answers lines, a call beside its loop, so that a ping or
    /// a cancellation that arrives while a held call runs is served.
    /// Without one, what was held is answered here and left with what is
    /// owed.
    public func release() async {
        guard holding != nil else { return }
        if takesHeld {
            releasing = true
            wake?()
            return
        }
        // Still holding while what was held is answered, so that a line
        // arriving meanwhile takes its place behind it and not before.
        while !heldMessages.isEmpty {
            backlog += heldMessages
            heldMessages = []
            await resume()
        }
        holding = nil
        wake?()
    }

    /// What a hand-over that was called off had held, for the transport
    /// to answer; from this moment the server holds nothing more. Empty
    /// unless `release` was called since the server began holding.
    ///
    /// Until this is called the server goes on holding, so a line that
    /// reaches it meanwhile is given here behind those before it. The
    /// transport calls it only when nothing it handed on is still on its
    /// way to the server, for the same reason.
    public func takeReleased() -> [JSON] {
        guard releasing else { return [] }
        releasing = false
        holding = nil
        defer { heldMessages = [] }
        return heldMessages
    }

    /// What a server says before it is asked anything more: that the tool
    /// list changed, if it took over from a server whose host was given a
    /// different one, and the answers to what was held. Both are left for
    /// `flushNotifications`, as the pipe is the transport's; the transport
    /// calls this when it starts. A server that took nothing over and held
    /// nothing says nothing; the answer is whether anything is owed.
    @discardableResult
    public func resume() async -> Bool {
        let waiting = await takeOver()
        for message in waiting {
            inFlight += 1
            let reply = await respond(to: message)
            inFlight -= 1
            if let reply { owed.append(reply) }
        }
        return !owed.isEmpty
    }

    /// The first half of `resume`, for a transport that answers what was
    /// held itself, in turn and with calls beside its loop: decides the
    /// notice, which is left with what is owed, and gives up what another
    /// server held. Empty for a server that took nothing over.
    public func takeOver() async -> [JSON] {
        if carried {
            carried = false
            await announceTools()
        }
        let waiting = backlog
        backlog = []
        return waiting
    }

    /// What is owed at this moment, without asking the engine what changed.
    public func owedNow() -> [JSON] {
        defer { owed = [] }
        return owed
    }

    /// The transport's way of hearing that something is owed although the
    /// host has said nothing.
    /// `takesHeld` is a transport's promise to ask for what a hand-over
    /// called off had held (`takeReleased`) whenever it is woken, and to
    /// answer it itself.
    public func whenOwed(takesHeld: Bool = false, _ wake: @escaping @Sendable () -> Void) {
        self.wake = wake
        self.takesHeld = takesHeld
    }

    /// Tells the host that the tool list is not the one it was given, on
    /// the paths its revision allows: a session that was told at its
    /// handshake that this is announced, and each listening request that
    /// asked for it and was told the same. A host that never asked for the
    /// list holds none to be stale, and is told nothing.
    private func announceTools() async {
        guard let was = listed, let catalogue = try? await loadCatalogue() else { return }
        let now = Self.fingerprint(of: catalogue)
        guard was != now else { return }
        var told = false
        if initialised, announcesTools {
            owed.append(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
            told = true
        }
        for stream in listening where stream.tools {
            owed.append(["jsonrpc": "2.0", "method": "notifications/tools/list_changed",
                         "params": ["_meta": [Self.subscriptionKey: stream.id]]])
            told = true
        }
        // Told once. A host that could not be told still holds the old list.
        if told { listed = now }
    }

    /// A short digest of the tool list as a host is given it.
    static func fingerprint(of catalogue: Catalogue) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in JSON.array(catalogue.tools).stringified().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let digits = String(hash, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }

    // MARK: - Prompts

    private func getPrompt(id: JSON, params: JSON) async -> JSON {
        guard let name = params["name"]?.stringValue else {
            return reply(id: id, code: -32602, message: "missing prompt name")
        }
        // MCP's prompt arguments are strings; anything else a host sends is
        // dropped here rather than handed to a template that would print it.
        let arguments = JSONObject((params["arguments"]?.objectValue?.pairs ?? [])
            .filter { $0.value.stringValue != nil }
            .map { ($0.key, $0.value) })
        do {
            let result = try await engine.prompt(name: name, arguments: .object(arguments))
            guard let text = result["text"]?.stringValue else {
                throw EngineError("the prompt came back in a shape this server does not understand")
            }
            return reply(id: id, result: [
                "messages": [["role": "user", "content": ["type": "text", "text": .string(text)]]],
            ])
        } catch let error as EngineError {
            return reply(id: id, code: -32602, message: error.sentence)
        } catch {
            return reply(id: id, code: -32603, message: "\(error)")
        }
    }

    // MARK: - Shared

    private func reply(id: JSON, result: JSON) -> JSON {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func reply(id: JSON, code: Int, message: String) -> JSON {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]]
    }

    /// What goes in a text block: a string as it is, anything else as the
    /// two-space `JSON.stringify` the project file itself is written in —
    /// keys in the engine's order, not the alphabet's, so an envelope reads
    /// `ok` first the way §10.4 draws it.
    private func pretty(_ value: JSON) -> String {
        value.stringValue ?? value.stringified(indent: 2)
    }
}

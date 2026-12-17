import Foundation
import TandemCore

/// `tandem mcp`: the service as MCP tools over stdio (newline-delimited
/// JSON-RPC 2.0).
///
/// It speaks both eras of MCP. Clients on 2025-11-25 and earlier open with
/// `initialize` and `notifications/initialized`; clients on 2026-07-28 send
/// the protocol version, capabilities and client info in each request's
/// `_meta` (and may probe with `server/discover`). Every tool call goes
/// through `ProjectClient`, so it reaches the app when the app has the
/// project open and opens the file directly otherwise.
public final class MCPServer: @unchecked Sendable {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static var supportedVersions: [String] { modernVersions + legacyVersions }

    public struct Options: Sendable {
        /// `--project`: the project to use when a call doesn't name one.
        public var project: String?
        /// Where to look for a project when none is named.
        public var directory: URL
        /// `--author` or `$TANDEM_AUTHOR`. Otherwise edits are credited to
        /// the client's name (claude, codex...).
        public var author: String?
        public var environment: [String: String]

        public init(project: String? = nil, directory: URL, author: String? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
            self.project = project
            self.directory = directory
            self.author = author
            self.environment = environment
        }
    }

    public let options: Options
    /// Makes the client for a project; tests swap in fakes.
    var makeClient: (URL, String) -> ProjectClient = { ProjectClient(projectURL: $0, author: $1) }

    private let output: FileHandle
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var legacyClientName: String?
    private var assets: AssetService?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var cancelled: Set<String> = []

    public init(options: Options, output: FileHandle = .standardOutput) {
        self.options = options
        self.output = output
    }

    /// Reads requests from `input` until it closes.
    public func run(input: FileHandle = .standardInput) async {
        for await line in LineReader.lines(input) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            receive(trimmed)
        }
        await drain()
    }

    /// Handles one message. Requests run concurrently; responses are
    /// written as each finishes.
    func receive(_ line: String) {
        guard let data = line.data(using: .utf8), let message = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            write(Self.error(id: .null, code: -32700, message: "Parse error: each line must be one JSON-RPC message."))
            return
        }
        if case .array(let messages) = message {
            batch(messages)
            return
        }
        guard case .object(let fields) = message else {
            write(Self.error(id: .null, code: -32600, message: "Invalid request: expected a JSON-RPC object."))
            return
        }
        guard case .string(let method)? = fields["method"] else {
            // A response or something else we never asked for.
            return
        }
        let params = fields["params"] ?? .object([:])
        guard let id = fields["id"], id != .null else {
            notification(method, params)
            return
        }
        let key = Self.key(id)
        // Registered under the lock so a quick call can't finish (and
        // unregister) before it's registered.
        stateLock.withLock {
            tasks[key] = Task { [weak self] in
                guard let self else { return }
                let response = await self.request(method, params: params, id: id)
                let dropped = self.stateLock.withLock { () -> Bool in
                    self.tasks.removeValue(forKey: key)
                    return self.cancelled.remove(key) != nil
                }
                if !dropped { self.write(response) }
            }
        }
    }

    /// A JSON-RPC batch (allowed by the 2025-03-26 revision): the requests
    /// run together and their responses go back as one array.
    private func batch(_ messages: [JSONValue]) {
        guard !messages.isEmpty else {
            write(Self.error(id: .null, code: -32600, message: "Invalid request: empty batch."))
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let responses = await withTaskGroup(of: (Int, JSONValue?).self) { group in
                for (index, message) in messages.enumerated() {
                    group.addTask {
                        guard case .object(let fields) = message, case .string(let method)? = fields["method"] else {
                            return (index, Self.error(id: .null, code: -32600, message: "Invalid request."))
                        }
                        let params = fields["params"] ?? .object([:])
                        guard let id = fields["id"], id != .null else {
                            self.notification(method, params)
                            return (index, nil)
                        }
                        return (index, await self.request(method, params: params, id: id))
                    }
                }
                var collected: [(Int, JSONValue)] = []
                for await (index, response) in group {
                    if let response { collected.append((index, response)) }
                }
                return collected.sorted { $0.0 < $1.0 }.map(\.1)
            }
            if !responses.isEmpty { self.write(.array(responses)) }
        }
    }

    private func notification(_ method: String, _ params: JSONValue) {
        switch method {
        case "notifications/cancelled":
            guard case .object(let fields) = params, let id = fields["requestId"] else { return }
            let key = Self.key(id)
            stateLock.lock()
            let task = tasks[key]
            if task != nil { cancelled.insert(key) }
            stateLock.unlock()
            task?.cancel()
        default:
            // notifications/initialized and anything else need no answer.
            break
        }
    }

    /// Waits for running calls when input ends, cancelling slow ones.
    private func drain() async {
        let running = stateLock.withLock { Array(tasks.values) }
        let deadline = Date().addingTimeInterval(5)
        for task in running {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { task.cancel(); continue }
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                task.cancel()
            }
            await task.value
            timer.cancel()
        }
    }

    // MARK: - Requests

    func request(_ method: String, params: JSONValue, id: JSONValue) async -> JSONValue {
        let meta = Self.meta(params)
        var modern = false
        if case .string(let version)? = meta["io.modelcontextprotocol/protocolVersion"] {
            if Self.modernVersions.contains(version) {
                modern = true
                guard meta["io.modelcontextprotocol/clientCapabilities"] != nil else {
                    return Self.error(id: id, code: -32602, message: "Missing _meta[\"io.modelcontextprotocol/clientCapabilities\"].")
                }
            } else if !Self.legacyVersions.contains(version) {
                return Self.error(id: id, code: -32022, message: "Unsupported protocol version", data: .object([
                    "supported": .array(Self.supportedVersions.map(JSONValue.string)),
                    "requested": .string(version)
                ]))
            }
        }
        let clientName = Self.clientName(meta["io.modelcontextprotocol/clientInfo"]) ?? stateLocked { legacyClientName }

        var result: JSONValue
        switch method {
        case "initialize":
            return Self.response(id: id, result: initialize(params))
        case "ping":
            result = .object([:])
        case "server/discover":
            result = discover()
        case "tools/list":
            var fields: [String: JSONValue] = ["tools": .array(MCPTools.all.map(\.definition))]
            if modern {
                fields["ttlMs"] = .number(3_600_000)
                fields["cacheScope"] = .string("public")
            }
            result = .object(fields)
        case "tools/call":
            do {
                result = try await callTool(params, clientName: clientName)
            } catch let error as MCPProtocolError {
                return Self.error(id: id, code: error.code, message: error.message)
            } catch {
                return Self.error(id: id, code: -32603, message: error.localizedDescription)
            }
        default:
            return Self.error(id: id, code: -32601, message: "Method not found: \(method)")
        }
        if modern, case .object(var fields) = result {
            fields["resultType"] = .string("complete")
            var resultMeta: [String: JSONValue] = [:]
            if case .object(let existing)? = fields["_meta"] { resultMeta = existing }
            resultMeta["io.modelcontextprotocol/serverInfo"] = Self.serverInfo
            fields["_meta"] = .object(resultMeta)
            result = .object(fields)
        }
        return Self.response(id: id, result: result)
    }

    private func initialize(_ params: JSONValue) -> JSONValue {
        var requested: String?
        if case .object(let fields) = params {
            if case .string(let version)? = fields["protocolVersion"] { requested = version }
            if let name = Self.clientName(fields["clientInfo"]) {
                stateLocked { legacyClientName = name }
            }
        }
        let version = requested.flatMap { Self.legacyVersions.contains($0) ? $0 : nil } ?? Self.legacyVersions[0]
        return .object([
            "protocolVersion": .string(version),
            "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
            "serverInfo": Self.serverInfo,
            "instructions": .string(Self.instructions)
        ])
    }

    private func discover() -> JSONValue {
        .object([
            "supportedVersions": .array(Self.supportedVersions.map(JSONValue.string)),
            "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
            "instructions": .string(Self.instructions),
            "ttlMs": .number(3_600_000),
            "cacheScope": .string("public")
        ])
    }

    static let serverInfo: JSONValue = .object([
        "name": .string("tandem"),
        "title": .string("Tandem video editor"),
        "version": .string(TandemAPI.version)
    ])

    static let instructions = """
    Tandem is Mike's video editor, built for working in turns: you edit, then Mike reviews what you changed in the app, where your edits \
    stay highlighted until he plays through them or marks them reviewed. Before changing anything, check `status`: if edits are still \
    waiting for his review, stop and ask him whether to continue with N unreviewed changes. These tools read and edit a .tandem project: the app's copy when the app has it open, \
    otherwise the file. Start with `timeline` (add words: true to see what's said in each voice clip). Change things with `apply`, a batch \
    of edit commands applied atomically as one undo step credited to you; label it with what it does (Mike reads the labels), pass \
    expectedRevision from the read you based the edit on (not a fresh status right before applying) so you never edit a timeline that \
    changed under you; Tandem finding new media in the folder doesn't count as a change. Try dryRun: true when unsure. `undo` \
    reverts your last edit (count: n for several); only undo your own. `search` finds a phrase's timeline time, `cut` takes words out with both edges in real pauses (never cut \
    words at search times yourself), `pauses` lists silences and `tighten` shortens them (`cut` and `tighten` are dry runs unless apply: true). Look at your work with `frame` and `clip` (a review MP4), and before handing back run `check` with \
    changed: true and fix what it finds (black frames, flickers, green screen that didn't key, B-roll a few frames off a camera cut); its notes (dead air, page changes with no \
    transition, soft zooms, outro stings and wipes) are judgement calls: fix each or give a reason for it in `handback`. Mike's saved segments (his intro, outro and \
    calls to action) are in `segments_list` and go in with `segments_insert`. Mike leaves comments on the timeline for the next round \
    ("cut the umm here"): when he asks you to look at them, `comments` lists them; do each, then remove it with removeMarker in the same \
    batch. Before your final message, `handback` the two to five places he should look at first (a stretch each, a few words on what's \
    there): Tandem walks him through them before the rest of your changes, and `handback` alone next round says which he hasn't watched. It refuses \
    until a rendering `check` (and, if you cut the take, `check` with cuts and listen) has covered your changes since your last edit, and \
    every problem and note they left is fixed or answered in `reasons`, and says what to run. A camera's picture lags its mic: `sync` sets how late (never slip clips by hand for it); `sync` with files lines \
    another angle or an external mic up with the camera by sound and places it. Transcripts, mattes and proxies are \
    made in the background: `wait` waits for them (never poll in a loop), and `transcribe` makes a transcript of any file with sound. Only change the project through \
    these tools, and never quit \
    or restart the app. Times are seconds or mm:ss.mmm. Pass `project` (a .tandem path) when the server wasn't started in the video's folder.
    """

    private func callTool(_ params: JSONValue, clientName: String?) async throws -> JSONValue {
        guard case .object(let fields) = params, case .string(let name)? = fields["name"] else {
            throw MCPProtocolError(code: -32602, message: "tools/call needs a tool name.")
        }
        guard let tool = MCPTools.named(name) else {
            throw MCPProtocolError(code: -32602, message: "Unknown tool: \(name)")
        }
        var arguments: [String: JSONValue] = [:]
        if case .object(let given)? = fields["arguments"] { arguments = given }
        let asJSON = arguments["json"] == .bool(true)
        var projectPath: String?
        if case .string(let path)? = arguments["project"] { projectPath = path }
        arguments.removeValue(forKey: "project")
        arguments.removeValue(forKey: "json")
        let author = EditAuthor.given(options.author) ?? EditAuthor.given(options.environment["TANDEM_AUTHOR"])
            ?? clientName.map(Self.author(fromClient:)) ?? "agent"
        do {
            let body = try JSONEncoder().encode(JSONValue.object(tool.defaults.merging(arguments) { _, given in given }))
            let content: [JSONValue]
            if let asset = tool.asset {
                content = try await runAsset(asset, body: body, projectPath: projectPath, author: author, asJSON: asJSON)
            } else if let operation = tool.operation {
                content = try await run(operation, body: body, projectPath: projectPath, author: author, asJSON: asJSON)
            } else {
                throw MCPProtocolError(code: -32603, message: "Tool \(name) has nothing to run.")
            }
            return .object(["content": .array(content), "isError": .bool(false)])
        } catch let error as MCPProtocolError {
            throw error
        } catch {
            let message = ServiceError.wrap(error).message
            return .object(["content": .array([.object(["type": .string("text"), "text": .string(message)])]), "isError": .bool(true)])
        }
    }

    /// The asset library, opened on first use: the per-user one, or
    /// `$TANDEM_ASSETS_ROOT`. Tests set it.
    var assetService: AssetService? {
        get { stateLock.withLock { assets } }
        set { stateLock.withLock { assets = newValue } }
    }

    private func openAssets() throws -> AssetService {
        try stateLock.withLock {
            if let assets { return assets }
            let opened = try AssetService.standard(environment: options.environment)
            assets = opened
            return opened
        }
    }

    private func runAsset(_ operation: AssetOperation, body: Data, projectPath: String?, author: String, asJSON: Bool) async throws -> [JSONValue] {
        let assets = try openAssets()
        let result = try await assets.handle(operation, body: body) {
            let url = try ProjectLocator.find(projectPath ?? self.options.project, in: self.options.directory, environment: self.options.environment)
            return self.makeClient(url, author)
        }
        let text = asJSON ? String(decoding: try ServiceJSON.encoder(pretty: true).encode(result), as: UTF8.self) : result.readableText
        return [.object(["type": .string("text"), "text": .string(text)])]
    }

    private func run(_ operation: ServiceOperation, body: Data, projectPath: String?, author: String, asJSON: Bool) async throws -> [JSONValue] {
        try await run(operation.callType, body: body, projectPath: projectPath, author: author, asJSON: asJSON)
    }

    private func run<C: ServiceCall>(_ type: C.Type, body: Data, projectPath: String?, author: String, asJSON: Bool) async throws -> [JSONValue] {
        let call = try ServiceJSON.decodeRequest(C.self, from: body)
        let result: C.Result
        if let effects = call as? EffectsRequest {
            // The catalogue doesn't need a project.
            result = try EffectsResult.catalog(type: effects.type) as! C.Result
        } else {
            let url = try ProjectLocator.find(projectPath ?? options.project, in: options.directory, environment: options.environment)
            let client = makeClient(url, author)
            // A stale app, or a hand-back nothing will show (AppBuild.noting).
            result = AppBuild.noting(try await client.call(call), route: client.route, projectURL: url)
        }
        var content: [JSONValue] = []
        if let image = result as? ImageResult, let png = image.png {
            content.append(.object(["type": .string("image"), "data": .string(png), "mimeType": .string("image/png")]))
        }
        let text: String
        if asJSON, var image = result as? ImageResult, image.png != nil {
            // The picture is already the image content; don't send it twice.
            image.png = nil
            text = String(decoding: try ServiceJSON.encoder(pretty: true).encode(image), as: UTF8.self)
        } else if asJSON {
            text = String(decoding: try ServiceJSON.encoder(pretty: true).encode(result), as: UTF8.self)
        } else {
            text = result.readableText
        }
        content.append(.object(["type": .string("text"), "text": .string(text)]))
        return content
    }

    // MARK: - Helpers

    /// A short author name from the client's name: "claude-code" is
    /// credited as "claude".
    static func author(fromClient name: String) -> String {
        let lower = name.lowercased()
        for known in ["claude", "codex", "cursor", "gemini"] where lower.contains(known) { return known }
        return name
    }

    static func clientName(_ info: JSONValue?) -> String? {
        guard case .object(let fields)? = info, case .string(let name)? = fields["name"] else { return nil }
        return EditAuthor.given(name)
    }

    static func meta(_ params: JSONValue) -> [String: JSONValue] {
        guard case .object(let fields) = params, case .object(let meta)? = fields["_meta"] else { return [:] }
        return meta
    }

    static func key(_ id: JSONValue) -> String {
        switch id {
        case .string(let s): return "s:\(s)"
        case .number(let n): return "n:\(n)"
        default: return "other"
        }
    }

    static func response(id: JSONValue, result: JSONValue) -> JSONValue {
        .object(["jsonrpc": .string("2.0"), "id": id, "result": result])
    }

    static func error(id: JSONValue, code: Int, message: String, data: JSONValue? = nil) -> JSONValue {
        var error: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        if let data { error["data"] = data }
        return .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(error)])
    }

    private func stateLocked<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    func write(_ message: JSONValue) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(message) else { return }
        data.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            try output.write(contentsOf: data)
        } catch {
            log("couldn't write a response: \(error.localizedDescription)")
        }
    }

    private func log(_ text: String) {
        FileHandle.standardError.write(Data("tandem mcp: \(text)\n".utf8))
    }
}

struct MCPProtocolError: Error {
    var code: Int
    var message: String
}

/// The MCP tool list: one tool per service operation.
enum MCPTools {
    struct Tool {
        var name: String
        var title: String
        var description: String
        /// A project operation, run through `ProjectClient`...
        var operation: ServiceOperation?
        /// ...or an asset library operation.
        var asset: AssetOperation? = nil
        var properties: [String: JSONValue]
        var required: [String] = []
        var readOnly: Bool
        var idempotent = false
        /// Reaches outside the Mac (asset providers).
        var openWorld = false
        /// Arguments filled in when the caller leaves them out.
        var defaults: [String: JSONValue] = [:]

        /// Asset and segment tools other than use, credits, save and insert
        /// don't touch a project.
        var usesProject: Bool {
            asset.map { $0.callType.needsProject } ?? true
        }

        var definition: JSONValue {
            var properties = self.properties
            if usesProject {
                properties["project"] = S.string("Path to the .tandem file (or its folder). Defaults to the one the server was started with, or the one in its folder.")
            }
            properties["json"] = S.boolean("Return the raw JSON result instead of readable text.")
            var schema: [String: JSONValue] = [
                "type": .string("object"),
                "properties": .object(properties),
                "additionalProperties": .bool(false)
            ]
            if !required.isEmpty { schema["required"] = .array(required.map(JSONValue.string)) }
            // The edit command schemas share model definitions by reference.
            if operation == .apply { schema["$defs"] = .object(CommandSchema.definitions) }
            return .object([
                "name": .string(name),
                "title": .string(title),
                "description": .string(description),
                "inputSchema": .object(schema),
                "annotations": .object([
                    "title": .string(title),
                    "readOnlyHint": .bool(readOnly),
                    "destructiveHint": .bool(false),
                    "idempotentHint": .bool(idempotent),
                    "openWorldHint": .bool(openWorld)
                ])
            ])
        }
    }

    static func named(_ name: String) -> Tool? {
        all.first { $0.name == name }
    }

    static func time(_ description: String) -> JSONValue {
        .object(["type": .array([.string("number"), .string("string")]), "description": .string(description + " Seconds or mm:ss.mmm.")])
    }

    static var applyProperties: [String: JSONValue] {
        CommandSchema.batchProperties
    }

    static let all: [Tool] = [
        Tool(
            name: "status", title: "Project status",
            description: "The project's name, revision, length, unsaved changes, who has it open, undo and redo, background jobs, and agent edits still waiting for Mike's review (reviewPending).",
            operation: .status, properties: [:], readOnly: true, idempotent: true
        ),
        Tool(
            name: "timeline", title: "Read the timeline",
            description: "The edit as compact text: tracks top to bottom as the app shows them, one line per clip with its ID, timeline range, media and source range, link group and settings, plus transitions, gaps and markers. On a long project start with summary: true (one line per track), then read a part with from/to. words: true shows what's said in each voice clip; format: json gives the project JSON.",
            operation: .timeline,
            properties: [
                "from": time("Only clips overlapping from this time."),
                "to": time("Only clips overlapping up to this time."),
                "words": S.boolean("Show the words each voice clip plays."),
                "summary": S.boolean("Just one line per track and the markers."),
                "format": S.enumeration(["text", "json"], "text (default) or json.")
            ],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "media", title: "List media",
            description: "Media files in the project with their role, length, how many clips use them and analysis status (transcript, loudness, proxy, cutout matte). refresh: true scans the project folder for new files first. replace with file points a media item at another file within a frame of its length (a processed copy of a voice), keeping every clip where it is and analysing the new file afresh.",
            operation: .media, properties: [
                "refresh": S.boolean("Scan the folder for new files first."),
                "replace": S.string("A media ID to point at file instead, as one undo step."),
                "file": S.string("With replace: the new file, absolute or relative to the project folder."),
                "label": S.string("Undo label for replace."), "author": S.string("Who made the edit.")
            ], readOnly: false
        ),
        Tool(
            name: "transcript", title: "Read a transcript",
            description: "Word timings. With a clip ID the words that clip plays in timeline time; with a media ID the whole file in file time; with no ID everything said on the timeline.",
            operation: .transcript,
            properties: ["id": S.string("A clip ID or media ID. Leave out for the whole timeline."), "from": time("Start of the range."), "to": time("End of the range.")],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "transcribe", title: "Transcribe a file",
            description: "Makes a transcript of any media with sound, whatever its role or track (a generated clip to check for made-up speech, a sound effect), with the same on-device engine as camera takes (Bark 3.0 Pro, or SpeechAnalyzer when Bark can't). Camera takes and what's on a speech track are transcribed anyway. Marks the file (transcribe: true, one undo step) so the transcript is made wherever the project is open. With wait: true it waits and returns each file's state and word count (0 words: no speech); then `transcript` reads it. Use this instead of Whisper or an online model.",
            operation: .transcribe,
            properties: [
                "media": S.array(S.string("A media ID, clip ID or path."), "The files to transcribe."),
                "wait": S.boolean("Wait for the transcripts. With the app closed nothing else makes them, so wait."),
                "timeout": S.number("Seconds to wait. Default 600."),
                "label": S.string("Undo label.")
            ],
            required: ["media"], readOnly: false, idempotent: true
        ),
        Tool(
            name: "search", title: "Find a phrase",
            description: "Finds where a phrase is said, as timeline ranges with the clips that play it (ignoring case and punctuation). Also lists matches in material that isn't on the timeline.",
            operation: .search,
            properties: ["phrase": S.string("Words to find."), "limit": S.integer("At most this many hits.")],
            required: ["phrase"], readOnly: true, idempotent: true
        ),
        Tool(
            name: "pauses", title: "List pauses",
            description: "Silences between words on the voice tracks, in timeline time, with the words either side and what the sound has in each (sound: the gap as it's heard on every unmuted take track, its real pauses, and heard: sound no word accounts for, with its tracks).",
            operation: .pauses,
            properties: [
                "min": time("Shortest pause to list. Default 0.6 s."), "from": time("Start of the range."), "to": time("End of the range."),
                "learn": S.boolean("Read the pauses Mike trimmed himself in this project into his pause taste, and say what it is now, instead of listing pauses."),
                "taste": S.boolean("Say what his pause taste is, instead of listing pauses.")
            ],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "tighten", title: "Tighten pauses",
            description: "Shortens pauses with frame-aligned ripple deletes that cut the whole take and let B-roll, music and titles follow: by volume as Mike's old Filmora silence detection did (filmora: true, his pick), or by what each pause follows (mike: true for Mike's rules, 0.4 s after a sentence, 0.12 s after a comma, 0.08 s mid-sentence, only pauses of 0.5 s or more; or sentence, comma and mid keeps of your own), or every pause longer than min down to keep. protect leaves pauses containing those times alone; widen: true also widens joins between speech clips that leave less than the keep, from silence in the take either side. Each cut goes in a real pause in the sound of every unmuted take track there, with the keep measured from the words' sound, never through sound no word accounts for (someone off mic, an app, a breath; faint sound with no voice or breath in it, like a foot tapping or a fan, counts as quiet), and only with a clean join; skipped lists the pauses it left alone and why. A dry run that returns the plan and the commands unless apply: true.",
            operation: .tighten,
            properties: [
                "filmora": S.boolean("Find pauses by volume (under threshold -35 dB and quiet above 4 kHz, for min 0.3 s or more) and cut each to a gap by its kind: mid 0.12 s, clause 0.2 s, sentence 0.4 s, topic 0.8 s (twice buffer), keep left alone. The kind comes from `kinds`, read from the words (Bark's punctuation can't say); a dry run returns every pause with a guess in `pauses`, and apply needs a kind for every one. Not with mike, keep, sentence, comma, mid, midMin or widen."),
                "threshold": S.number("With filmora: peak level in dBFS under which the take is silent. Default -35."),
                "buffer": time("With filmora: half of what a topic pause keeps (twice buffer, split by lead). Default 0.4 s. Other kinds keep their own length."),
                "kinds": S.array(S.object(["at": time("A time in the pause."), "kind": S.string("mid (0.12 s), clause (0.2 s), sentence (0.4 s, same train of thought), topic (0.8 s, new topic or paragraph) or keep (deliberate: left alone).")], required: ["at", "kind"]), "With filmora: each pause's kind, read from its words (Bark's punctuation can't say). The dry run lists every pause with a guess in `pauses`; apply needs a kind for every one."),
                "minClip": time("With filmora: the shortest clip a cut may leave; a shorter one gets the pause beside it put back if that adds 1 s or less and it's a sentence or topic pause. Off unless given."),
                "mike": S.boolean("Mike's older rules, by the transcript: sentence 0.4, comma 0.12, mid 0.08, min 0.5, midMin 0.5. The other fields override them."),
                "sentence": time("Keep this much after a word ending . ? or !"),
                "comma": time("Keep this much after a word ending , ; or : (default: the mid keep)."),
                "mid": time("Keep this much of a mid-sentence pause."),
                "midMin": time("Comma and mid-sentence pauses at least this long change, so breaths stay. Default 0.5 s."),
                "protect": S.array(time("A timeline time."), "Leave the pauses containing these times alone."),
                "widen": S.boolean("Also widen joins that leave less than the keep, with ripple trims into silence the take has either side (never past a transcribed word)."),
                "lead": time("What each join leaves before the word after it. Default 0.05 s: the rest of the pause goes on the end of the clip before, so the clip coming in starts a frame or two before Mike speaks, never on his face waiting to talk."),
                "leadOnly": S.boolean("Cut nothing: roll the take's existing joins so each clip starts lead before his first word, and the clip before runs on through the quiet after its last word. For an edit cut before tighten did this. Only lead, from and to go with it; leads lists every join with its wait and roll."),
                "min": time("Pauses at least this long (in the sound) get shortened. Default 0.6 s, or 0.5 s for sentence pauses with the keeps by kind."),
                "keep": time("How much of every pause to keep. Default 0.15 s. Not with sentence, comma, mid or mike."),
                "apply": S.boolean("Make the cut. Without it nothing changes."),
                "from": time("Only pauses after this time."), "to": time("Only pauses before this time."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit."),
                "expectedRevision": S.integer("Refuse unless the project is at this revision.")
            ],
            readOnly: false
        ),
        Tool(
            name: "cut", title: "Cut words pause to pause",
            description: "Cuts words out of the whole take (camera, screen and voice; B-roll, music and titles follow) with both edges of each cut in a real pause found in the voice's sound, so nothing that stays is clipped. Use it instead of rippleDeleteRange or cutRanges at search times, which are 30 to 200 ms off the sound. Each stretch is a phrase (found as search finds it; one said more than once needs at) or a timeline start and end. The join keeps 0.4 s after a sentence, round a false start or at the take's start, and Mike's tighter pauses after a comma (0.12 s), mid-sentence (0.08 s) or where only fillers are cut, and both of its sides are judged as check cuts would. A stretch with no pause round it (a filler in running speech) is left in with the reason; a long false start (over 2 s, or falseStart: true) is cut pause to pause even if a word of it comes back. fillers: true also cuts every um, uh, uhm, erm, er, ah, mm and hmm the transcript has between from and to, each like a phrase (so one in running speech is left in, fluent), side-by-side fillers and a filler beside a stretch being cut as one, never one with a protect time in it or its pauses; the result counts found, cut, left in and why, and seconds removed. Cut fillers before tighten. One cutRanges, one undo step. A dry run that returns the plan and the command unless apply: true.",
            operation: .cut,
            properties: [
                "remove": S.array(S.object([
                    "phrase": S.string("Words to cut, ignoring case and punctuation."),
                    "at": time("For a phrase said more than once: the timeline time of the one to cut."),
                    "start": time("A timeline range to cut instead of a phrase: roughly where its words start."),
                    "end": time("And where they end."),
                    "falseStart": S.boolean("Cut it as a long false start: pause to pause even if a word of it comes back.")
                ]), "The stretches to cut, in any order. Can be left out with fillers."),
                "fillers": S.boolean("Also cut every filler (um, uh, uhm, erm, er, ah, mm, hmm) the transcript has between from and to."),
                "from": time("With fillers: only fillers after this time."), "to": time("With fillers: only fillers before this time."),
                "protect": S.array(time("A timeline time."), "With fillers: leave in a filler with one of these times in it or in the pauses round it."),
                "falseStart": S.boolean("Cut every stretch asked for as a long false start (not fillers on their own). Without it (or a stretch's own), stretches over 2 s are."),
                "lead": time("What each join leaves before the word after it. Default 0.05 s: the rest of the pause goes on the end of the clip before the cut."),
                "apply": S.boolean("Make the cut. Without it nothing changes."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit."),
                "expectedRevision": S.integer("Refuse unless the project is at this revision.")
            ],
            readOnly: false
        ),
        Tool(
            name: "join", title: "Join through-edits",
            description: "Finds through-edits, cuts where a clip carries straight on into the next piece of the same file with the same settings (putting cuts back with ripple trims leaves them), and joins each into one clip together with its linked camera, screen and voice clips, so the take is one clip again. What plays doesn't change. Cuts that would play differently joined (a transition or a fade on the cut, different settings, animation that wouldn't carry on) are listed with the reason and left. A dry run that returns the plan and the command unless apply: true. To join one cut, apply {\"join\": {\"clipID\": \"<the clip before the cut>\"}}.",
            operation: .join,
            properties: [
                "from": time("Only cuts at or after this time."), "to": time("Only cuts at or before this time."),
                "apply": S.boolean("Join them. Without it nothing changes."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit."),
                "expectedRevision": S.integer("Refuse unless the project is at this revision.")
            ],
            readOnly: false
        ),
        Tool(
            name: "captions", title: "Add word captions",
            description: "Adds word-by-word captions from the transcripts (a few words at a time, the spoken word highlighted, Mike's shorts style; style plain for white words with no highlight) on a Captions track. A dry run that returns the plan and the commands unless apply: true.",
            operation: .captions,
            properties: [
                "from": time("Only speech after this time."), "to": time("Only speech before this time."),
                "words": S.integer("Most words on screen at once. Default 3."),
                "y": S.number("Height on screen, 0 top to 1 bottom. Default 0.42, between screen and camera in a short."),
                "track": S.string("Video track name (not an ID), made if missing. Default Captions."),
                "style": S.string("caption (Tilt Warp, the spoken word highlighted, the default) or plain (white Helvetica Neue bold, no highlight)."),
                "color": S.string("Text colour as #RRGGBB, over the style's."),
                "font": S.string("Font family, over the style's."),
                "size": S.number("Font size in points at 1080p, over the style's (plain is 120; about 150 for one big word)."),
                "apply": S.boolean("Add them. Without it nothing changes."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit."),
                "expectedRevision": S.integer("Refuse unless the project is at this revision.")
            ],
            readOnly: false
        ),
        Tool(
            name: "short", title: "Lay out a 9:16 short",
            description: "Adds the portrait output format and places every video clip in it the way Mike's shorts look: screen, B-roll and graphics in the top half, the camera in the bottom half with its background, full-frame camera moments filling the frame. The landscape edit is untouched. With copy: true the short becomes its own 1080x1920 project instead, which the app shows portrait. A dry run unless apply: true. Then export with the short preset.",
            operation: .short,
            properties: [
                "apply": S.boolean("Lay it out. Without it nothing changes."),
                "copy": S.boolean("Make the short a 1080x1920 project of its own beside this one (\"<Name> Short.tandem\"), laid out and made portrait, so the app shows it portrait. This project isn't edited. What you usually want."),
                "copyPath": S.string("The copy's file name or path, relative to the project's folder."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit."),
                "expectedRevision": S.integer("Refuse unless the project is at this revision.")
            ],
            readOnly: false
        ),
        Tool(
            name: "cards", title: "Add section cards",
            description: "Puts a numbered section card at every section marker after the start (or at markers): Convex's bands wipe in, the card holds the number, the marker's name as the title, its note as the subtitle and progress bars for the count, and the bands wipe out, with a soft whoosh on each sweep from the asset library. Each card is as long as its words need to be read. A card already at a marker is renumbered and keeps its words. A dry run that returns the plan and the commands unless apply: true.",
            operation: .cards,
            properties: [
                "markers": S.ids("Marker IDs to put cards at. Default: every section marker after 0:00."),
                "kicker": S.string("Words beside the number, like Tip, shown as TIP 1 OF 3. Default none, which Mike prefers: leave it off unless he asks."),
                "duration": time("Every card's length. Default: each fitted to its words, 4 to 7 s; the wipes keep their length."),
                "track": S.string("Video track ID for the cards. Default Graphics."),
                "insert": S.boolean("Make room at each marker so the card is a pause and its wipes show the shots either side (the whole take moves). The take is cut in the pause before the section's first word: a marker on a word moves the cut into the pause beside it (up to 0.3 s), so the word isn't clipped, and the plan says so."),
                "sounds": S.boolean("A whoosh on each sweep, from the asset library. Default true."),
                "apply": S.boolean("Add them. Without it nothing changes."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit."),
                "expectedRevision": S.integer("Refuse unless the project is at this revision.")
            ],
            readOnly: false
        ),
        Tool(
            name: "apply", title: "Edit the project",
            description: "Applies a batch of edit commands atomically as one undo step. If any command fails nothing changes and the error says which one and why. Returns the new revision, created IDs and warnings. See the command list in the schema; times are seconds.",
            operation: .apply, properties: applyProperties, required: ["commands"], readOnly: false
        ),
        Tool(
            name: "undo", title: "Undo",
            description: "Undoes the last edit, or the last `count` edits in one go. It undoes nothing if a step is someone else's edit (it names it; Tandem's media scans aside) unless others is true, or if there are fewer than count. If the project changes in between it stops early and `stopped` says why. Each undo makes a new revision, so undo several with count rather than one call after another. Pass expectedRevision so you only undo your own edit if nothing changed since.",
            operation: .undo, properties: [
                "expectedRevision": S.integer("Refuse unless the project is at this revision."),
                "count": S.integer("How many steps to undo. Default 1."),
                "others": S.boolean("Undo edits someone else made too. Default false.")
            ], readOnly: false
        ),
        Tool(
            name: "redo", title: "Redo",
            description: "Redoes the last undone edit, or the last `count`. Like undo, it redoes nothing if a step is someone else's edit unless others is true, or if there are fewer than count. If the project changes in between it stops early and `stopped` says why.",
            operation: .redo, properties: [
                "expectedRevision": S.integer("Refuse unless the project is at this revision."),
                "count": S.integer("How many steps to redo. Default 1."),
                "others": S.boolean("Redo edits someone else made too. Default false.")
            ], readOnly: false
        ),
        Tool(
            name: "history", title: "Edit history",
            description: "What undo would undo (newest first, with who made each edit), and the edit history, which lasts across restarts: each edit's revision, who made it, and where it was (times and tracks).",
            operation: .history, properties: ["limit": S.integer("How many entries. Default 20.")], readOnly: true, idempotent: true
        ),
        Tool(
            name: "diff", title: "What changed since",
            description: "What changed on the timeline since a revision, a backup or an export, clip by clip: added, removed, moved, trimmed, and changed settings (transform, gain, keyframes, effects...), with timeline times and track names. Since a revision, it's grouped by edit with who made it (the edit history lasts across restarts). An export is read from the .mp4.tandem snapshot beside it. Use it to find what Mike changed since you last looked, instead of diffing timeline JSON yourself. Pass json: true for each clip before and after.",
            operation: .diff,
            properties: [
                "since": S.string("A revision (95), a .tandem file (a backup in .tandem/backups or an export's .mp4.tandem snapshot), or an export (exports/v3.mp4). Paths are absolute or relative to the project folder.")
            ],
            required: ["since"], readOnly: true, idempotent: true
        ),
        Tool(
            name: "restore", title: "Restore clips",
            description: "Puts clips back as they were in a revision, a backup or an export's snapshot: their place, trims, settings and keyframes. Name the clips, or give fromTime and toTime (and track) for every clip that was in that stretch; clips that weren't there come out. One undo step through the usual edit path. A dry run that returns the plan and the commands unless apply: true. Transitions, media and markers aren't restored.",
            operation: .restore,
            properties: [
                "from": S.string("A revision (95), a .tandem file, or an export (exports/v3.mp4)."),
                "clips": S.ids("Clip IDs to restore."),
                "fromTime": time("With toTime: every clip there in this stretch (in that timeline's times)."),
                "toTime": time("End of the stretch."),
                "track": S.string("Keep the stretch to one track: an ID, a name or a label like V3."),
                "apply": S.boolean("Restore them. Without it nothing changes."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit."),
                "expectedRevision": S.integer("Refuse unless the project is at this revision.")
            ],
            required: ["from"], readOnly: false
        ),
        Tool(
            name: "clips", title: "Find clips",
            description: "Lists clips with their ID, track, start, end and what they play, filtered by track, time and media, so you can find IDs without reading the whole timeline.",
            operation: .clips,
            properties: [
                "track": S.string("A track ID, name (Camera) or label (V2)."),
                "from": time("Clips that end after this time."),
                "to": time("Clips that start before this time."),
                "media": S.string("A media ID, path or file name."),
                "ids": S.boolean("Just the IDs, one a line.")
            ],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "validate", title: "Check the project",
            description: "Checks the project for problems: overlaps, clips past the end of their media, missing files, broken transitions.",
            operation: .validate, properties: [:], readOnly: true, idempotent: true
        ),
        Tool(
            name: "check", title: "Check for problems",
            description: "Looks for what Mike would otherwise catch in review: black frames and gaps, one-frame flickers, green screens that didn't key, white blocks that come and go, double jumps (full-frame B-roll starting just after a cut in the take or ending just before one, within 0.75 s, or under 1.5 s of camera between two shots; each problem's fix is the updateClip that runs the shot out to the cut, and commands holds them all), and pictureOffVoice, a camera clip playing its file at a different moment from its take's sound under it (lips out of step), with the slip that fixes it. Notes, which don't fail it, are judgement calls: pictures zoomed past their own pixels; dead air (0.8 s or more of a still picture with nothing said and no sound effect or music swell: cut it, or keep it if the pause earns it); and page changes on the screen recording with no transition (push them if they're pages in an explainer or slides); slivers, clips or gaps between clips on a track shorter than a frame; and on a Short (taller than wide), its first 12 s quoted when they start on a back-reference (\"And...\", \"The other area...\", \"Like I said...\") or a Q&A Short has no question in them (open on the question it answers); pauses heard 0.5 s or longer in the middle of a sentence or after a comma, going by the words as well as the punctuation (close them with tighten filmora over the pause, its kind given as mid in kinds); and a camera clip shown small that isn't pipRight or pipLeft with the cutout on (a framed face box, the cutout off), with the applyLayout that fixes it. Renders the frames small, so a minute takes seconds (privacy reads frames 1920 wide, and can take many minutes: estimate says how long). Run it with changed: true on what you changed before handing back. With cuts: true it checks only for words clipped at cuts, and gives the trims that fix them; listen: true also hears each join. With privacy: true it reads the frames for private text instead. ok is false when it finds a problem.",
            operation: .check,
            properties: [
                "from": time("Start. Default 0."),
                "to": time("End. Default the end of the timeline."),
                "changed": S.boolean("Only the stretches agents changed that are waiting for Mike's review."),
                "quick": S.boolean("Only the checks that need no rendering: gaps, slivers, double jumps, the same shot twice, pictures off their voice, pictures zoomed past their own pixels, clips levelled to a loudness not measured yet, swells off their section cards, picture-in-picture off style, how a Short opens, talk cut from the take, how much B-roll covers the camera, pauses mid-sentence or longer than Mike leaves them, his face waiting before he speaks, bare claims (lines from claims with nothing over the camera and no skip) and the outro's stings and wipe. No dead air or page changes."),
                "cuts": S.boolean("Only the cuts on the speech tracks, from the files' own sound (nothing rendered), never the transcript's times: a clippedWord problem where voice at speech level runs on past a cut before a pause (a consonant's burst, the rest of a word, fluent speech), or the clip's 25 ms beside it is under 9 dB below the speech around it; a marginalJoin note at 9 to 15 dB. cut.margin is that dB; cut.fixKind is trimToPause (a trim into a real pause, 0.08 s quiet in both bands, within 0.5 s, never bringing a cut word back), putBack (the cut of 2 s or less put back) or nothingNearby; cut.fix is the trim. cut.lastWordCut, firstWordCut, fragment and beforeFiller name the word when a cut leaves the sentence wrong however clean it sounds. commands holds them all but the putBack fixes (they bring cut words back, which may have been cut on purpose: apply one on its own once you've heard the join), latest first, to apply with expectedRevision: revision. Run it after cutting the take."),
                "listen": S.boolean("With cuts (or on its own): render the voice 3 s either side of each join, transcribe it with Bark 3.0 Pro (SpeechAnalyzer without it) and compare it with the take's kept words. A heardCutOff problem where a kept word near the join isn't heard or is heard cut short, or part of a cut word is heard; a heardDifferently note where the mismatch is a short word, filler or near spelling the engine slips on. listened.joins has every join's said and heard text (\" | \" at the join): read them all for anything that doesn't run on. With cuts, a heard join weighs both: a clippedWord whose kept words are all heard whole (and isn't within 6 dB of the speech at the cut), or whose lastWordCut, firstWordCut or beforeFiller word is heard, becomes a heardWhole note; a finding the take's transcript explains is marked slip, with why; a join with both is one clippedWord that says both. About a second a join the first time, cached by the sound rendered after that."),
                "width": S.integer("How wide frames are rendered for the scan: 64 to 1920, default 384; with privacy 640 to 3840, default 1920, or a format's own width (1080 for a Short)."),
                "privacy": S.boolean("Only private text a viewer could read: renders frames as export does (blurs in place, from the original files, not proxies), every half second, the first frame of each change in what's on screen and every frame of each transition, and every frame round anything it finds; skips stretches showing only camera footage (with Tandem's own titles and captions), which coverage lists. Reads them with Vision on this Mac (identical frames are read once), and flags emails, phone numbers, addresses, booking references, ID, money, crypto, travel, keys and tokens, notes marked private or awaiting approval, lists of names and QR codes. Each privateText problem has its edges to the frame and a fix: a redact to look at, widen and apply on its own (commands stays empty). readableText notes are stretches of 40 or more readable words a frame to look through as well. Not for every video: when one may well show private information (screen recordings of apps, an inbox, messages, dashboards, terminals, browser tabs, documents), run it with estimate first and ask Mike whether to run it, saying why and how long it would take. A camera-only video doesn't need it, unless something readable is held up to the camera (then all)."),
                "everyFrame": S.boolean("With privacy: every output frame, which finds text shown for under half a second inside one picture, and takes far longer (over half an hour for 17 minutes of 4K)."),
                "all": S.boolean("With privacy: read the stretches that show only the camera too."),
                "estimate": S.boolean("With privacy: check nothing; say how much it would read and skip, and about how long it would take on this Mac, from timing about 10 s of that read."),
                "format": S.string("With privacy: an alternate output format to read instead of the main layout, like portrait (a Short), in its own frame. Check each format the project exports.")
            ],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "sync", title: "Sync picture and sound",
            description: "Three jobs. With check: measures how far the voice really is from the lips on each camera file (mouth opening against the voice as it plays, on a short sample), says which are more than 30 ms from the 13 ms in-sync footage reads, and gives the delay that fixes each; changes nothing. With delay: a webcam's picture lags its mic (Mike's by about 0.08 s), so lips and voice drift apart; every camera take (or the media files named) shows its picture that much later in the file, in the app, frames, review clips, check and exports, rounded to whole frames of the file (the result's rounded says what it landed on); the sound, the cuts and word times stay put. 0 puts it back as recorded. Never slip clips by hand as well, or the delay doubles. Without delay or files it lists each file's delay and the default new camera takes get. With files (another camera angle, an external mic): lines each up with the camera take by sound, however much of the take it covers, and reports how much further into the file the same moment is (offset, positive when it started first), how far the clocks drift apart over the overlap, and a confidence (unrelated sound scores under 10; under 15 is refused and nothing changes). Then, as one undo step, it puts each file in the camera's take and places it beside the take's clips, linked (placeSynced): an angle on its own track above the camera's (\"Angle 2\"), off until the showAngle edit command shows it over a range, its own sound not placed; a sound file on Voice, with the camera's own sound there moved to a muted \"Camera sound\" track. Matching takes about 20 s for a 46 min camera take, and the lip sync measurement after it about 45 s a picture file.",
            operation: .sync,
            properties: [
                "delay": time("How late the picture is against the sound, in seconds (0.08 for 80 ms). 0 puts it back."),
                "media": S.array(S.string("A media ID."), "The files to set the delay on. Default: every camera take."),
                "makeDefault": S.boolean("Make it the delay new camera takes get, in Tandem's settings."),
                "files": S.array(S.string("A media ID or path."), "Files to line up with the camera take by sound, instead of a delay."),
                "to": S.string("With files: the media ID or path of the file to line them up with. Default: the camera take."),
                "place": S.boolean("With files: place each beside the take. Default true; false only sets their takes."),
                "dryRun": S.boolean("With files: measure and check the edit without changing anything."),
                "check": S.boolean("True: measure lip sync and change nothing. With files, false skips the measurement that follows lining them up."),
                "from": time("With check: where on the timeline to start measuring. Default: a sample of each file."),
                "until": time("With check: where on the timeline to stop."),
                "label": S.string("Undo label."),
                "expectedRevision": S.integer("Refuse unless the project is at this revision.")
            ],
            readOnly: false
        ),
        Tool(
            name: "comments", title: "Mike's comments",
            description: "The comments Mike left on the timeline for you, earliest first: each one's ID, time and what he asked, with what's said a few seconds either side and the clips playing there. Do what each asks, label the edit with what you did, and remove the comment in the same apply batch with {\"removeMarker\": {\"markerID\": \"<id>\"}}. Comments move with ripple edits, so read them again after one.",
            operation: .comments, properties: [:], readOnly: true, idempotent: true
        ),
        Tool(
            name: "claims", title: "Proof list: what shows each claim",
            description: "Every line Mike says on the timeline that names something or makes a checkable claim (a product, company or person, a number, money, a percentage, a version, the docs, a PR, a pricing page, a post): each with an ID, its times, the line, the words that made it a claim and what's on screen over it now (the clips, or camera only). Writes them to <name>.claims.json beside the project, keeping the answers already in it, matched by the line's words so they survive cuts. Fill each in that file: shot (what will show it: a file or clip you placed, or a description) and link (the real page), or skip (why nothing needs showing), then call this again. Run it after the take is placed and cut, answer every claim, and pin the markdown list for Mike before building the B-roll. check notes each bareClaim: on camera full screen with nothing over most of it, and no skip.",
            operation: .claims,
            properties: [
                "markdown": S.string("Also write the list for Mike here, as a .md file (absolute, or relative to the project folder): each line's time, what he says and what will show it, with its link.")
            ],
            readOnly: false, idempotent: true
        ),
        Tool(
            name: "handback", title: "Hand back: what to look at",
            description: "Hands a round back: the two to five places Mike should look at first, a stretch each with a few words on what's there (and one short line of note for the trade-off, what to listen for, or a question). Mike reads them off a small card at a glance: the name is at most 40 characters and the note at most 80, or the call is refused; the detail goes in your final message. The review chip in Tandem walks him through them before the rest of your highlighted changes, playing each stretch; one goes once he's watched it, Mark reviewed clears them all. They take the place of what you handed back before. Without notes, lists what he hasn't watched yet, with any comment he left beside one (his answer to a question). Call it after check, before your final message, then tell him in a line that Tandem will walk him through them. While your edits wait for review it refuses until, since the last agent edit, a rendering check (not quick) covered every changed stretch with no problems, a check with cuts and listen did the same for any cut in the take, and every note those checks left is fixed or answered in reasons; the refusal lists what to run and each note. unchecked hands back anyway with your reason, kept in the history: say so to Mike.",
            operation: .handback,
            properties: [
                "notes": S.array(S.object([
                    "at": time("Where the stretch starts."),
                    "to": time("Where it ends. Default 5 s after at."),
                    "name": S.string("A few words on what's there to see, at most 40 characters."),
                    "note": S.string("One short line more, at most 80 characters: the trade-off, what to listen for, or the question."),
                    "question": S.boolean("True when you want his answer; he leaves a comment there.")
                ], required: ["at", "name"]), "The things to look at, in any order. An empty list withdraws yours. Leave it out to list what's waiting."),
                "reasons": S.array(S.object([
                    "kind": S.string("The note's or problem's kind, as the refusal lists it, like deadAir."),
                    "at": time("A time within about a second of the note's stretch."),
                    "why": S.string("Why it stays as it is.")
                ], required: ["kind", "at", "why"]), "Why each note the checks left stays, for the ones you keep rather than fix, and why a problem you looked at or listened to is a false alarm (kept in the history; tell Mike which)."),
                "unchecked": S.string("Hand back without the checks, for this reason (kept in the history). Tell Mike so in your message.")
            ],
            readOnly: false, idempotent: true
        ),
        Tool(
            name: "frame", title: "Look at a frame",
            description: "Renders the timeline at a time and returns the picture. Default 1280 px wide; pass output to save a PNG instead.",
            operation: .frame,
            properties: [
                "time": time("Timeline time."),
                "maxWidth": S.integer("Largest width in pixels. Default 1280."),
                "maxHeight": S.integer("Largest height in pixels."),
                "output": S.string("Save the PNG here instead of returning it (absolute, or relative to the project folder)."),
                "format": S.string("An alternate output format ID, like portrait.")
            ],
            required: ["time"], readOnly: true, idempotent: true, defaults: ["maxWidth": .number(1280)]
        ),
        Tool(
            name: "frames", title: "Look at several frames",
            description: "Renders the timeline at several times and returns one contact sheet, each frame labelled with its time underneath. Give times, or every (seconds) with from and to, or both. At most 48 frames; each 480 px wide by default. Pass output to save the PNG instead.",
            operation: .frames,
            properties: [
                "times": S.array(time("Timeline time."), "The times to show."),
                "every": time("A frame every this many seconds, from from to to."),
                "from": time("Where every starts. Default 0."),
                "to": time("Where every stops (shown). Default the end of the timeline (not shown)."),
                "width": S.integer("Each frame's width in pixels, 64 to 1920. Default 480."),
                "output": S.string("Save the PNG here instead of returning it (absolute, or relative to the project folder)."),
                "format": S.string("An alternate output format ID, like portrait.")
            ],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "screenshot", title: "Screenshot the app",
            description: "Captures the Tandem app's window, to see what Mike sees. Needs the app open.",
            operation: .screenshot, properties: ["output": S.string("Save the PNG here instead of returning it.")], readOnly: true
        ),
        Tool(
            name: "clip", title: "Render a review clip",
            description: "Renders part of the timeline to an MP4 (720p review preset by default) so the edit can be watched. tracks plays only those audio tracks (solo or stems), at the timeline's own level rather than mastered; audioOnly (or an output ending .m4a or .wav) writes the sound alone. Returns the file path.",
            operation: .clip,
            properties: [
                "start": time("Timeline start."), "end": time("Timeline end."),
                "output": S.string("Where to write it. Default: exports/review <start>-<end>.mp4 (with the track names, and .m4a for audioOnly)."),
                "preset": S.string("Export preset: review (default), youtube1080, youtube4k, short."),
                "tracks": S.array(S.string(), "Only these audio tracks play, by name or ID, like [\"Music\"]."),
                "audioOnly": S.boolean("Write the sound alone, as a .m4a.")
            ],
            required: ["start", "end"], readOnly: false
        ),
        Tool(
            name: "export", title: "Export the video",
            description: "Renders the timeline (or a range) with an export preset, loudness-matched to the project target. A preset sets the quality (codec, bitrate, resolution class) and the frame keeps the canvas's shape, so youtube1080 of a 1080x1920 project is 1080x1920. Returns the file path, the size, codec and bitrate used, and the measured loudness. While agent edits wait for Mike's review (status reviewPending), every preset but review refuses, naming them: he checks them first. review exports with a warning, and unreviewed: true makes a check export that isn't for publishing.",
            operation: .export,
            properties: [
                "preset": S.string("youtube4k, youtube1080, review or short. Default: the one that fits the canvas, youtube1080 up to 1080 pixels on the short side (1920x1080, 1080x1920), youtube4k above. short renders the portrait format, or the canvas when it's 9:16."),
                "output": S.string("Where to write the file. Default: exports/<name> r<revision>.mp4."),
                "from": time("Start of the range."), "to": time("End of the range."),
                "format": S.string("An alternate output format ID, like portrait."),
                "unreviewed": S.boolean("Export anyway while agent edits wait for Mike's review: a check export, never one to publish.")
            ],
            readOnly: false
        ),
        Tool(
            name: "archive", title: "Archive the project",
            description: "Makes the project standalone so it opens on another Mac. Without `to`, the media, LUTs and fonts it uses from outside its folder are copied into it (media/<folder they were in>/, assets/lut/, assets/font/) and the project is pointed at the copies as one undo step. With `to`, a standalone copy of the whole project folder is written inside that folder (proxies and mattes left out unless withCache), and the original is left alone. Copies are checked, never replace a different file, and are recorded in archive.json; missing files are listed and left as they are. dryRun: true lists what would be copied and the sizes first.",
            operation: .archive,
            properties: [
                "to": S.string("Folder to write a standalone copy into (absolute, or relative to the project folder). Leave out to make the project's own folder standalone."),
                "withCache": S.boolean("With to: also copy proxies, mattes, thumbnails and isolated voice. Transcripts, waveforms and loudness always go."),
                "dryRun": S.boolean("List what would be copied, and the sizes, without changing anything."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit.")
            ],
            readOnly: false, idempotent: true
        ),
        Tool(
            name: "relink", title: "Relink missing media",
            description: "Finds media files that aren't where the project says (moved, or the project opened on another Mac) by name in the project folder and any search folders, checking their content against what the project knew, and points the project at them as one undo step. dryRun: true only reports.",
            operation: .relink,
            properties: [
                "search": S.array(S.string(), "Folders to look in as well as the project's own, subfolders included."),
                "dryRun": S.boolean("Say what would be relinked without changing anything."),
                "label": S.string("Undo label."), "author": S.string("Who made the edit.")
            ],
            readOnly: false, idempotent: true
        ),
        Tool(
            name: "loudness", title: "Loudness",
            description: "Measured loudness of each file with sound, the project's speech level (-20 LUFS unless changed) and master target (-14 LUFS), the gain each levelled clip gets, and how many speech clips aren't at the speech level, and which ones a limiter holds or would peak over the true peak ceiling once levelled (apply normalizeSpeech to level them and hold those peaks). With from, to, step or tracks it renders the mix instead and gives its loudness over time (momentary and short-term LUFS and peak at each step, as the timeline plays it, before export's master gain): use it for music swells, fades and sound effects against the voice. gains also checks each track's render against its gain lane and says where a gain change lands late or not at all. over lists where the mix peaks over a level, as stretches.",
            operation: .loudness,
            properties: [
                "mediaID": S.string("Just this file."),
                "from": time("Measure the mix from here. Default 0."),
                "to": time("...to here. Default: the end."),
                "step": time("A row every this many seconds (at least 0.1). Default: about 50 rows."),
                "tracks": S.array(S.string(), "Only these audio tracks play, by name or ID, like [\"Music\", \"SFX\"]."),
                "gains": S.boolean("Also check each track's render follows its gain lane (the tracks given, or every one that plays)."),
                "over": S.number("List only the 400 ms windows whose highest sample is over this many dBFS, merged into stretches (0 for clipping, -1 for the true peak ceiling). Without step it measures every 0.4 s so nothing is missed.")
            ],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "watch", title: "Wait for a change",
            description: "Waits until the project moves past a revision (default: now), for example to react when Mike edits in the app. Returns the changes, or changed: false after the timeout.",
            operation: .watch,
            properties: ["revision": S.integer("Wait for a revision after this one."), "timeout": S.number("Seconds to wait. Default 30, at most 600.")],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "wait", title: "Wait for background work",
            description: "Waits until background work is done and says what finished: transcript, matte or proxy (the ones the project makes, or one file's with media), jobs (every analysis job, the default) or export (exports running through the app or tandem serve). With the app closed it makes the work itself while it waits. Use it instead of polling media or status. A file nothing makes a transcript for is an error pointing at `transcribe`. On timeout it returns what's still going; call it again to keep waiting.",
            operation: .wait,
            properties: [
                "what": S.enumeration(WaitTarget.allCases.map(\.rawValue), "What to wait for. Default jobs."),
                "media": S.array(S.string("A media ID, clip ID or path."), "Just these files."),
                "timeout": S.number("Seconds to wait. Default 600; keep it shorter if your client times tool calls out, and call again.")
            ],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "assets_search", title: "Find assets",
            description: "Searches Mike's asset library (music, sound effects, stickers, icons, logos, fonts, stock) by words, kind and source. online: true asks the providers too (Noto emoji, Iconify, SVGL, Fontsource, Pexels, Pixabay); what they find joins the library, so its ID works with assets_use right away.",
            asset: .search,
            properties: [
                "text": S.string("Words to match, like whoosh or rocket."),
                "kind": S.string("Kinds, comma separated: music, sfx, sticker, overlay, video, image, font, icon, logo, lut, title, transition."),
                "provider": S.string("Only these sources, comma separated, like noto or import."),
                "online": S.boolean("Ask the providers too, not just the library."),
                "limit": S.integer("At most this many results. Default 20."),
                "maxDuration": time("Only sounds and clips up to this long.")
            ],
            readOnly: true, openWorld: true
        ),
        Tool(
            name: "assets_use", title: "Use an asset",
            description: "Downloads and normalises an asset if needed, copies it into the project's assets folder (a shared library asset, shared:..., is used where it is instead, and archiving copies it in), records the use for the credits and adds it to the project's media. With at it's also placed on the track for its kind (sound effects on SFX at -15 dB, music on Music at -31 dB with a fade out, stickers and logos on Graphics). One undo step, credited to you.",
            asset: .use,
            properties: [
                "id": S.string("An asset ID from assets_search, like noto:1f680 or import:..."),
                "at": time("Place it here on the timeline. Leave out to only add it to the media."),
                "duration": time("How long the clip lasts. Default: all of it (5 s for a still, at least 2 s for a sticker). A sticker held longer than its file holds its last frame."),
                "mode": S.enumeration(["place", "overwrite", "insert"], "place (default) fails if its track is taken there."),
                "anchor": S.enumeration(StickerAnchor.allCases.map(\.rawValue), "Where a picture sits: fitted to 40% of the frame's width and 30% of its height at this edge or corner. Stickers default to bottom."),
                "pop": S.boolean("Pop it in at the start and out at the end."),
                "label": S.string("Undo label.")
            ],
            required: ["id"], readOnly: false, openWorld: true
        ),
        Tool(
            name: "assets_show", title: "Show an asset",
            description: "What the library knows about one asset, without downloading anything: its name, kind, provider (and model), the prompt a generated one was made from, duration, loudness, licence and credit, and the file it plays from. Use it instead of reading meta.json.",
            asset: .show,
            properties: ["id": S.string("An asset ID, like elevenlabs:music_2p839smz.")],
            required: ["id"], readOnly: true, idempotent: true
        ),
        Tool(
            name: "assets_credits", title: "Description credits",
            description: "The credits block for the video description, built from the assets the project uses and their recorded licences, plus anything to sort out before publishing (unknown licences, subscriptions to keep).",
            asset: .credits,
            properties: ["includeOptional": S.boolean("Also list courtesy credits nobody requires.")],
            readOnly: true, idempotent: true
        ),
        Tool(
            name: "assets_generate", title: "Generate a sound or music",
            description: "Makes a sound effect (0.5 to 30 s) or a music cue (3 to 600 s, instrumental) with ElevenLabs and adds it to the library. Each take is a paid request, so make one unless asked for more. Check assets_providers first if it fails.",
            asset: .generate,
            properties: [
                "kind": S.enumeration(["sfx", "music"]),
                "prompt": S.string("What it should sound like, like \"short airy whoosh, left to right\"."),
                "duration": time("Length."),
                "variations": S.integer("Takes to make, each paid. Default 1, at most 4."),
                "loop": S.boolean("Sound effects: loop seamlessly."),
                "vocals": S.boolean("Music: allow vocals (instrumental by default).")
            ],
            required: ["kind", "prompt"], readOnly: false, openWorld: true
        ),
        Tool(
            name: "segments_list", title: "List saved segments",
            description: "Mike's saved segments (an intro, an outro, like and subscribe, comment below) in the shared library's Segments folder: each one's name, length, clips, the tracks it goes on and the fields it asks for.",
            asset: .segments, properties: [:], readOnly: true, idempotent: true
        ),
        Tool(
            name: "segments_save", title: "Save clips as a segment",
            description: "Saves clips from the timeline as a reusable segment in the shared library (Segments/<name>/), with copies of the files they play beside it so it stands on its own. Name the clips exactly (clipIDs, linked partners aren't added) or give a range (from and to: every clip wholly inside). fields turns titles into words asked for on insert, each {\"clipID\": ..., \"label\": ...}. Doesn't change the project.",
            asset: .saveSegment,
            properties: [
                "name": S.string("What it's called in the library, like Intro."),
                "clipIDs": S.array(S.string(), "The clips to save."),
                "from": time("Or: every clip wholly after this time..."),
                "to": time("...and before this one."),
                "fields": S.array(S.object(["clipID": S.string(), "key": S.string(), "label": S.string()], required: ["clipID"]), "Titles whose words are asked for on insert; the words now are the default."),
                "replace": S.boolean("Replace a segment already called that. Files only the old one had stay (projects play them); the rest goes to the Trash.")
            ],
            required: ["name"], readOnly: false
        ),
        Tool(
            name: "segments_insert", title: "Insert a segment",
            description: "Puts a saved segment on the timeline at a time: its clips go on tracks of the same names (made if missing), linked, as one undo step credited to you. Its files are used where they are in the library, added to the project's media as needed; archiving the project copies them in. values fills its fields.",
            asset: .insertSegment,
            properties: [
                "name": S.string("The segment's name, from segments_list."),
                "at": time("Where it starts."),
                "values": S.map(S.string(), "Words for its fields, by key."),
                "mode": S.enumeration(["place", "overwrite", "insert"], "place (default) fails where a track is taken; overwrite replaces what's there; insert pushes later clips right."),
                "label": S.string("Undo label.")
            ],
            required: ["name", "at"], readOnly: false
        ),
        Tool(
            name: "assets_providers", title: "Asset sources",
            description: "Every asset source and whether it works now, with what to fix: a missing key, an ElevenLabs key without the sound_generation permission, a source that's off until its licence is agreed.",
            asset: .providers, properties: [:], readOnly: true, idempotent: true
        ),
        Tool(
            name: "effects", title: "Effects and layouts",
            description: "The effects addEffect accepts with their parameters and defaults, the transition types, the layout presets and the parameters setKeyframes can animate.",
            operation: .effects, properties: ["type": S.string("Just this effect type.")], readOnly: true, idempotent: true
        )
    ]
}

/// Lines from a file handle, read on a thread of their own so a blocking
/// read never ties up a thread of Swift's concurrency pool.
public enum LineReader {
    public static func lines(_ handle: FileHandle) -> AsyncStream<String> {
        AsyncStream { continuation in
            let thread = Thread {
                var buffer = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        var line = buffer[buffer.startIndex..<newline]
                        if line.last == 0x0D { line = line.dropLast() }
                        continuation.yield(String(decoding: line, as: UTF8.self))
                        buffer.removeSubrange(buffer.startIndex...newline)
                    }
                }
                if !buffer.isEmpty { continuation.yield(String(decoding: buffer, as: UTF8.self)) }
                continuation.finish()
            }
            thread.name = "tandem line reader"
            thread.start()
        }
    }
}

import Foundation
import TandemAPI
import TandemAssets
import TandemCore

/// `tandem assets`: the asset library. Searching, fetching and generating
/// work anywhere; `use` and `credits` work on the project, through the app
/// when it has the project open.
struct AssetsCommand {
    let directory: URL
    let environment: [String: String]

    static let subcommands = ["providers", "search", "fetch", "show", "use", "credits", "generate", "install-starter"]

    /// The options each subcommand takes.
    static let options: [String: Set<String>] = [
        "providers": [],
        "search": ["kind", "provider", "online", "limit"],
        "fetch": [],
        "show": [],
        "use": ["at", "duration", "anchor", "pop", "label"],
        "credits": ["optional"],
        "generate": ["duration", "variations"],
        "install-starter": []
    ]

    /// Checks the subcommand exists and takes the options given, and
    /// returns its name.
    static func checkOptions(_ args: Arguments) throws -> String {
        guard let name = args.positionals.first else {
            throw UsageError(message: "`tandem assets` needs one of \(subcommands.joined(separator: ", ")), like tandem assets search \"whoosh\" --kind sfx.")
        }
        guard let allowed = options[name] else {
            let hint = Arguments.closest(name, in: subcommands).map { " Did you mean `tandem assets \($0)`?" } ?? ""
            throw UsageError(message: "`tandem assets` can do \(subcommands.joined(separator: ", ")), not \(name).\(hint)")
        }
        try args.check(allowed: allowed, command: "assets \(name)")
        return name
    }

    func run(_ args: Arguments, author: String, project: () throws -> URL) async throws -> Int32 {
        let name = try Self.checkOptions(args)
        let json = args.has("json")
        let assets = try AssetService.standard(environment: environment)
        switch name {
        case "providers":
            try args.expectPositionals(atMost: 1, command: "assets providers")
            return show(await assets.providers(), json: json)
        case "search":
            let request = AssetSearchRequest(
                text: args.positionals.dropFirst().joined(separator: " "),
                kinds: try AssetNames.parse(kinds: args.options["kind"]),
                providers: AssetNames.split(args.options["provider"]),
                online: args.has("online"),
                limit: try args.integer("limit")
            )
            return show(try await assets.search(request), json: json)
        case "fetch":
            try args.expectPositionals(atMost: 2, command: "assets fetch")
            let id = try args.positional(1, "an asset ID from a search, like tandem assets fetch noto:1f680", command: "assets fetch")
            return show(try await assets.fetch(AssetFetchRequest(id: id)), json: json)
        case "show":
            try args.expectPositionals(atMost: 2, command: "assets show")
            let id = try args.positional(1, "an asset ID, like tandem assets show elevenlabs:music_2p839smz", command: "assets show")
            return show(try await assets.show(AssetShowRequest(id: id)), json: json)
        case "use":
            try args.expectPositionals(atMost: 2, command: "assets use")
            let id = try args.positional(1, "an asset ID from a search, like tandem assets use noto:1f680 --at 1:23", command: "assets use")
            var anchor: StickerAnchor?
            if let name = args.options["anchor"] {
                guard let parsed = StickerAnchor(rawValue: name) else {
                    let names = StickerAnchor.allCases.map(\.rawValue)
                    let hint = Arguments.closest(name, in: names).map { " Did you mean \($0)?" } ?? ""
                    throw UsageError(message: "--anchor is one of \(names.joined(separator: ", ")), not \(name).\(hint)")
                }
                anchor = parsed
            }
            let request = AssetUseRequest(
                id: id, at: try time(args, "at"), duration: try time(args, "duration"),
                anchor: anchor, pop: args.has("pop") ? true : nil, label: args.options["label"]
            )
            let client = ProjectClient(projectURL: try project(), author: author)
            return show(try await assets.use(request, project: client), json: json)
        case "credits":
            try args.expectPositionals(atMost: 1, command: "assets credits")
            let client = ProjectClient(projectURL: try project(), author: author)
            return show(try await assets.credits(AssetCreditsRequest(includeOptional: args.has("optional")), project: client), json: json)
        case "generate":
            try args.expectPositionals(atMost: 3, command: "assets generate")
            let kindName = try args.positional(1, "sfx or music and a prompt, like tandem assets generate sfx \"soft whoosh\"", command: "assets generate")
            guard let kind = try AssetNames.parse(kinds: kindName).first, kind == .sfx || kind == .music else {
                throw UsageError(message: "`tandem assets generate` makes sfx or music, not \(kindName).")
            }
            let prompt = try args.positional(2, "a prompt in quotes, like tandem assets generate sfx \"soft whoosh\"", command: "assets generate")
            let request = AssetGenerateRequest(kind: kind, prompt: prompt, duration: try time(args, "duration")?.seconds, variations: try args.integer("variations"))
            return show(try await assets.generate(request), json: json)
        default:
            try args.expectPositionals(atMost: 1, command: "assets install-starter")
            return show(try assets.installStarter(), json: json)
        }
    }

    private func time(_ args: Arguments, _ name: String) throws -> Time? {
        guard let text = args.options[name] else { return nil }
        guard let time = TimeText.parse(text), time >= .zero else {
            throw UsageError(message: "\"\(text)\" isn't a time. Use seconds (83.5) or mm:ss.mmm (01:23.500).")
        }
        return time
    }

    private func show<R: Encodable & ReadableResult>(_ result: R, json: Bool) -> Int32 {
        if json {
            guard let data = try? ServiceJSON.encoder(pretty: true).encode(result) else { return 1 }
            StandardOutput.line(String(decoding: data, as: UTF8.self))
        } else {
            StandardOutput.line(result.readableText)
        }
        return 0
    }
}

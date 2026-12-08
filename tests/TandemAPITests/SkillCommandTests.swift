import XCTest
@testable import TandemAPI
@testable import TandemCLI

/// Every `tandem` command line that the tandem skill, the README and the
/// agent guide teach goes through the CLI's own usage check: the command
/// exists and takes every option on the line. The skill is the file agents
/// read most and it changes almost daily, and a sweep in December 2026
/// (#146, then 646cb45) found it and the docs telling agents to use
/// options and steps the CLI no longer had. DocsTests checks the guide's
/// JSON and links; this checks its command lines.
final class SkillCommandTests: XCTestCase {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The files agents and Mike learn commands from.
    static func taughtFiles() throws -> [URL] {
        let topics = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("docs/agents"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return ["skills/tandem/SKILL.md", "README.md", "AGENTS.md", "docs/AGENTS.md"].map { root.appendingPathComponent($0) } + topics
    }

    /// Commands the `tandem` launcher script handles itself before the CLI
    /// sees them (`tandem app`, `tandem url` and so on), read from its case
    /// labels so a new one doesn't need adding here.
    static func launcherCommands() throws -> Set<String> {
        let script = try String(contentsOf: root.appendingPathComponent("tandem"), encoding: .utf8)
        let labels = script.split(separator: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("  "), !line.hasPrefix("   "), trimmed.hasSuffix(")"), !trimmed.contains(" ") else { return nil }
            return String(trimmed.dropLast())
        }
        return Set(labels.filter { $0 != "*" && $0 != "\"\"" })
    }

    struct Taught {
        var file: String
        var line: Int
        var text: String
    }

    /// Each `tandem ...` command line in a file: inline code spans that start
    /// with it, and lines of fenced code blocks that run it (after a
    /// prompt, `VAR=value`, `do` or a pipe into it).
    static func commandLines(in text: String, file: String) -> [Taught] {
        var found: [Taught] = []
        var inBlock = false
        // Prose between code blocks, one paragraph at a time, so an inline
        // command that wraps onto the next line is read whole.
        var paragraph: [String] = []
        var paragraphLine = 0
        func readParagraph() {
            let joined = paragraph.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            for span in codeSpans(in: joined) where span.hasPrefix("tandem ") {
                found.append(Taught(file: file, line: paragraphLine, text: span))
            }
            paragraph = []
        }
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                readParagraph()
                inBlock.toggle()
                continue
            }
            if inBlock {
                for start in commandStarts(in: line) {
                    found.append(Taught(file: file, line: index + 1, text: String(line[start...])))
                }
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                readParagraph()
            } else {
                if paragraph.isEmpty { paragraphLine = index + 1 }
                paragraph.append(line)
            }
        }
        readParagraph()
        return found
    }

    static func codeSpans(in text: String) -> [String] {
        let parts = text.components(separatedBy: "`")
        return stride(from: 1, to: parts.count - 1, by: 2).map { parts[$0] }
    }

    /// Where `tandem <command>` runs in a line of a code block: at the
    /// start of the line, or after a prompt, `VAR=value`, `do`, `&&`, `;`, a
    /// pipe or `$(`. Not mid-sentence in sample output ("listen to it with
    /// tandem clip."), a path like ~/dev/me/tandem or a name like tandem-app.
    static func commandStarts(in line: String) -> [String.Index] {
        let leads = ["$", "do", "&&", "||", ";", "|", "(", "$(", "then"]
        var starts: [String.Index] = []
        var search = line.startIndex
        while let range = line.range(of: "tandem ", range: search..<line.endIndex) {
            search = range.upperBound
            guard let next = line[range.upperBound...].first, next.isLetter, next.isLowercase else { continue }
            let before = line[..<range.lowerBound]
            let lead = before.trimmingCharacters(in: .whitespaces)
            let words = lead.split(separator: " ")
            let afterLead = lead.isEmpty || leads.contains { lead.hasSuffix($0) && (lead == $0 || before.hasSuffix($0 + " ") || $0 == "(" || $0 == "$(") }
            let afterVariables = !words.isEmpty && words.allSatisfy { $0.contains("=") && !$0.hasPrefix("-") }
            guard (afterLead || afterVariables), before.isEmpty || before.last == " " || before.last == "(" else { continue }
            starts.append(range.lowerBound)
        }
        return starts
    }

    /// Splits a command line into the words the shell would pass, and drops
    /// what isn't part of the command: usage brackets and alternatives
    /// (`[--quick | --cuts]`), and anything after a pipe, `;`, `&&`, a
    /// redirect or a comment.
    static func words(_ line: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var hasWord = false
        func finish() {
            if hasWord { words.append(current) }
            current = ""
            hasWord = false
        }
        for character in line.replacingOccurrences(of: "\\|", with: "|") {
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
                continue
            }
            switch character {
            case "\"", "'":
                quote = character
                hasWord = true
            case " ", "\t":
                finish()
            default:
                current.append(character)
                hasWord = true
            }
        }
        finish()

        var kept: [String] = []
        var depth = 0
        for word in words {
            let opens = word.filter { $0 == "[" }.count
            let closes = word.filter { $0 == "]" }.count
            if word == "|" && depth > 0 { continue }
            if depth == 0 && ["|", ";", "&&", "||", ">", ">>", "2>", "2>&1", "<", "#"].contains(word) { break }
            if depth == 0 && (word.hasPrefix(">") || word.hasPrefix("2>") || word.hasPrefix("#")) { break }
            if depth == 0 && (word.hasSuffix(";") || word.hasSuffix(")") && !word.contains("(")) {
                kept.append(String(word.dropLast()))
                break
            }
            depth = max(0, depth + opens - closes)
            // Usage notation, not part of a real word: [--json], (--a | --b),
            // and an option's value spelled out as one of a list.
            var bare = word
            while bare.hasSuffix("...") { bare = String(bare.dropLast(3)) }
            bare = bare.trimmingCharacters(in: CharacterSet(charactersIn: "[]()"))
            while bare.hasSuffix("...") { bare = String(bare.dropLast(3)) }
            if !bare.isEmpty && bare != "..." { kept.append(bare) }
        }
        return kept
    }

    /// What's wrong with a taught command line, or nil. Only names are
    /// checked, not values: the guide's summaries list options without
    /// their values (`tandem timeline [--from] [--to]`), which is fine.
    static func problem(_ taught: Taught, launcher: Set<String>) -> String? {
        let words = words(taught.text)
        guard words.count >= 2, words[0] == "tandem" else { return nil }
        let name = words[1]
        if launcher.contains(name) { return nil }
        // Placeholders for a command, as in "tandem <command> --help".
        if name.hasPrefix("<") { return nil }
        var parsed = Arguments()
        parsed.command = name
        for word in words.dropFirst(2) {
            if word.hasPrefix("--") {
                let option = word.dropFirst(2).split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
                if !option.isEmpty { parsed.flags.insert(option) }
            } else if word.hasPrefix("-"), word.count > 1, Double(word) == nil {
                guard let option = Arguments.shortOptions[String(word.dropFirst())] else { return "Unknown option \(word)." }
                parsed.flags.insert(option)
            } else {
                parsed.positionals.append(word)
            }
        }
        if name == "help" {
            guard let topic = parsed.positionals.first, !topic.hasPrefix("<") else { return nil }
            return Help.topic(topic) == nil ? "`tandem help \(topic)` has no help: there's no such command or edit command." : nil
        }
        // A subcommand written as a list of choices (`segments
        // list|save|insert`) or left open (`assets ...`): check each.
        // A subcommand left open (`assets ...`, `segments <name>`) can take
        // any subcommand's options, but only those.
        let subcommandOptions: [String: Set<String>] = ["assets": AssetsCommand.options.values.reduce([], { $0.union($1) }), "segments": SegmentsCommand.options.values.reduce([], { $0.union($1) })]
        if let any = subcommandOptions[name], parsed.positionals.first.map({ $0.hasPrefix("<") }) ?? taught.text.contains("...") {
            do {
                try parsed.check(allowed: any, command: name)
                return nil
            } catch let error as UsageError {
                return error.message
            } catch {
                return "\(error)"
            }
        }
        var choices = [parsed]
        if let first = parsed.positionals.first, subcommandOptions[name] != nil {
            if first.contains("|") {
                choices = first.split(separator: "|").map { choice in
                    var one = parsed
                    one.positionals[0] = String(choice)
                    return one
                }
            }
        }
        for choice in choices {
            do {
                try CLI.checkUsage(choice)
            } catch let error as UsageError {
                return error.message
            } catch {
                return "\(error)"
            }
        }
        return nil
    }

    func testEveryTaughtCommandLineIsOneTheCLITakes() throws {
        let launcher = try Self.launcherCommands()
        XCTAssertTrue(launcher.isSuperset(of: ["app", "url", "quit-app"]), "couldn't read the launcher's commands: \(launcher.sorted())")
        var checked = 0
        var problems: [String] = []
        for url in try Self.taughtFiles() {
            let file = String(url.path.dropFirst(Self.root.path.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            for taught in Self.commandLines(in: text, file: file) {
                checked += 1
                if let problem = Self.problem(taught, launcher: launcher) {
                    problems.append("\(taught.file):\(taught.line): `\(taught.text)`: \(problem)")
                }
            }
        }
        // The skill alone teaches several hundred; far fewer means the
        // scan stopped finding them, not that the docs got shorter.
        XCTAssertGreaterThan(checked, 400, "only found \(checked) tandem command lines")
        XCTAssert(problems.isEmpty, "These tandem command lines in the docs don't work with the CLI. Fix the line, or the command if the docs are right:\n" + problems.joined(separator: "\n"))
    }

    func testTheCheckCatchesWhatItShould() throws {
        let launcher: Set<String> = ["app", "url"]
        func problem(_ text: String) -> String? {
            Self.problem(Taught(file: "x", line: 1, text: text), launcher: launcher)
        }
        XCTAssertNil(problem("tandem check --changed --cuts --listen"))
        XCTAssertNil(problem("tandem check [--changed] [--quick | --cuts]"))
        XCTAssertNil(problem("tandem transcribe <id or path>... [--wait | --no-wait]"))
        XCTAssertNil(problem("tandem timeline --from 1:20 --to 1:40 | head -20"))
        XCTAssertNil(problem("tandem assets search \"whoosh\" --kind sfx"))
        XCTAssertNil(problem("tandem app Video.tandem"))
        XCTAssertNil(problem("tandem help addTransition"))
        XCTAssertNotNil(problem("tandem check --changed --loud"), "an option check doesn't take")
        XCTAssertNotNil(problem("tandem chekc --changed"), "a command that doesn't exist")
        XCTAssertNotNil(problem("tandem assets search \"whoosh\" --at 3"), "an option only another subcommand takes")
        XCTAssertNotNil(problem("tandem segments insert \"Intro\" --clips a,b"), "an option only save takes")
        XCTAssertNotNil(problem("tandem help addTransiton"), "help for something that doesn't exist")
        XCTAssertNil(problem("tandem timeline [--summary] [--from] [--to] [--json]"))
        XCTAssertNil(problem("tandem segments list\\|save\\|insert"))
        XCTAssertNil(problem("tandem cut \"<phrase>\"... [--at]... [--range]... [--apply]"))
        XCTAssertNotNil(problem("tandem segments list|save|delete"), "one choice of a list that doesn't exist")
        XCTAssertNil(problem("tandem assets <subcommand> --kind sfx"))
        XCTAssertNotNil(problem("tandem assets <subcommand> --bogus"), "an option no subcommand takes")
        XCTAssertNotNil(problem("tandem assets ... --bogus"), "an option no subcommand takes")

        let block = "```bash\nfor t in 1 2; do tandem frame $t -o f$t.png; done\ncd ~/dev/me/tandem && tandem status\nTANDEM_AUTHOR=codex tandem undo\n  00:42.500  Listen to it with tandem clip.  On: clip_voc2\n```\nRun `tandem wait transcript` first.\nThen `tandem check\n--changed` wraps."
        XCTAssertEqual(Self.commandLines(in: block, file: "x").map(\.text), [
            "tandem frame $t -o f$t.png; done",
            "tandem status",
            "tandem undo",
            "tandem wait transcript",
            "tandem check --changed"
        ])
    }
}

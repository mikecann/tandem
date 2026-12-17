import Foundation
import TandemCrashReports
import TandemRender

// Before anything can load a library that prints to stdout.
StandardOutput.claim()
StandardOutput.printStrayLinesForTests(environment: ProcessInfo.processInfo.environment)
// Crashes of the installed release command only (see CrashReports). After
// claim(), so nothing it might print lands in an agent's JSON.
CrashReports.start(component: "cli")

// Not a command: the process a privacy check reads its frames' text in
// (see TextReaderProcess), on the stdout claim() kept.
if CommandLine.arguments.dropFirst().first == TextReaderProcess.command {
    exit(TextReaderProcess.serve(input: .standardInput, output: StandardOutput.handle))
}

// `tandem`: see Help.swift for the commands and CLI.swift for how they run.
let status = await CLI(
    arguments: Array(CommandLine.arguments.dropFirst()),
    directory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
    environment: ProcessInfo.processInfo.environment
).run()
exit(status)

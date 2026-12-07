import Foundation
import RigCore

// rig-snapshot [--json] [--cpu]
//   Prints what runs now, grouped: development resources and who started them, agent sessions
//   and their state, big apps, other big processes. Read-only.
//   --json  the snapshot as JSON (labels and numbers only, never command lines)
//   --cpu   sample twice, one second apart, to show CPU use

let args = Set(CommandLine.arguments.dropFirst())
if args.contains("-h") || args.contains("--help") {
    print("usage: rig-snapshot [--json] [--cpu]")
    exit(0)
}
let unknown = args.subtracting(["--json", "--cpu"])
guard unknown.isEmpty else {
    FileHandle.standardError.write("rig-snapshot: unknown option \(unknown.sorted().joined(separator: " "))\n".data(using: .utf8)!)
    exit(2)
}

let config = RigConfig.load()
var previous: SystemSample?
if args.contains("--cpu") {
    previous = SystemProbe.sample(dockerSocket: config.config.dockerSocket)
    Thread.sleep(forTimeInterval: 1)
}
let sample = SystemProbe.sample(previous: previous, rescanDetails: previous == nil, dockerSocket: config.config.dockerSocket)
let records = SessionRecords.load(configDirs: SessionRecords.configDirs(extra: config.config.claudeConfigDirs))
let udids = Set(sample.processes.values.compactMap { p -> String? in
    if case .iosSimulator(let udid)? = Recognizers.kind(of: p) { return udid }
    return nil
})
var book = OwnerBook()
var builder = SnapshotBuilder()
builder.resumeOverrides = config.config.resumeLaunchers
builder.resumeTemplates = config.config.resumeTemplates
var snapshot = builder.build(sample: sample, records: records, previous: previous, ownerBook: &book,
                             simulatorNames: Recognizers.simulatorNames(udids: udids))
if let problem = config.problem { snapshot.notes.append(problem) }
if args.contains("--json") {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    print(String(decoding: try encoder.encode(snapshot), as: UTF8.self))
} else {
    print(Format.report(snapshot))
    print(String(format: "\n(collected in %.0f ms)", sample.collectSeconds * 1000))
}

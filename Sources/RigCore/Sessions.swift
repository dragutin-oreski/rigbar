import Foundation

/// What a session is doing, from the holder's point of view.
public enum HolderState: String, Codable, Sendable {
    /// A turn is running.
    case working
    /// The turn ended but a background job of the session still runs; it will wake the session.
    case ownJob
    /// The turn ended and nothing runs: the session waits for the human.
    case waitingForYou
    /// The record exists but says something RigBar does not know.
    case unknown
    /// The session's process is gone.
    case gone

    /// Claude Code's `status` field in `sessions/<pid>.json` (observed in 2.1.33x: busy, shell, idle).
    public init(claudeStatus: String?) {
        switch claudeStatus {
        case "busy": self = .working
        case "shell": self = .ownJob
        case "idle": self = .waitingForYou
        default: self = .unknown
        }
    }

    public var label: String {
        switch self {
        case .working: return "working"
        case .ownJob: return "waiting on its own job"
        case .waitingForYou: return "waiting for you"
        case .unknown: return "state unknown"
        case .gone: return "ended"
        }
    }
}

/// One `<config dir>/sessions/<pid>.json` record written by a running Claude Code process.
/// The file is internal to Claude Code: every field is optional except pid, and unknown status
/// values map to `.unknown` instead of a guess.
public struct SessionRecord: Codable, Sendable, Equatable {
    public var pid: Int32
    public var sessionId: String?
    public var cwd: String?
    public var kind: String?
    public var entrypoint: String?
    public var name: String?
    public var status: String?
    /// Milliseconds since 1970.
    public var statusUpdatedAt: Double?
    public var startedAt: Double?
    public var version: String?
    /// Set by the loader: the config dir the record was found in (e.g. ~/.claude-work).
    public var configDir: String = ""

    enum CodingKeys: String, CodingKey {
        case pid, sessionId, cwd, kind, entrypoint, name, status, statusUpdatedAt, startedAt, version
    }

    public init(pid: Int32, sessionId: String? = nil, cwd: String? = nil, kind: String? = nil, entrypoint: String? = nil,
                name: String? = nil, status: String? = nil, statusUpdatedAt: Double? = nil, startedAt: Double? = nil,
                version: String? = nil, configDir: String = "") {
        self.pid = pid
        self.sessionId = sessionId
        self.cwd = cwd
        self.kind = kind
        self.entrypoint = entrypoint
        self.name = name
        self.status = status
        self.statusUpdatedAt = statusUpdatedAt
        self.startedAt = startedAt
        self.version = version
        self.configDir = configDir
    }

    public var state: HolderState { HolderState(claudeStatus: status) }
    public var stateSince: Date? { statusUpdatedAt.map { Date(timeIntervalSince1970: $0 / 1000) } }
    public var isDesktop: Bool { entrypoint == "claude-desktop" }
}

public enum SessionRecords {
    /// `~/.claude` and every `~/.claude-*`, then `CLAUDE_CONFIG_DIR` (set when RigBar or
    /// rig-snapshot is started from a shell) and the `claudeConfigDirs` from config.json: each once,
    /// and only when it has a `sessions` folder.
    public static func configDirs(home: URL = FileManager.default.homeDirectoryForCurrentUser, extra: [String] = [],
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        var paths = names.filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.sorted().map { home.appendingPathComponent($0).path }
        if let env = environment["CLAUDE_CONFIG_DIR"], let path = RigConfig.absolutePath(env, home: home.path) { paths.append(path) }
        paths += extra
        var seen = Set<String>()
        return paths
            .filter { seen.insert(($0 as NSString).resolvingSymlinksInPath).inserted }
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("sessions").path) }
    }

    public static func load(configDirs: [URL]) -> [SessionRecord] {
        var records: [SessionRecord] = []
        let decoder = JSONDecoder()
        for dir in configDirs {
            let folder = dir.appendingPathComponent("sessions")
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for file in files where file.hasSuffix(".json") && Int32(file.dropLast(5)) != nil {
                guard let data = try? Data(contentsOf: folder.appendingPathComponent(file)),
                      var record = try? decoder.decode(SessionRecord.self, from: data) else { continue }
                record.configDir = dir.path
                records.append(record)
            }
        }
        return records
    }

    /// Keeps records whose pid is alive and is the same process that wrote the record: the
    /// executable looks like Claude Code and it started within two minutes of `startedAt`.
    /// A stale file from a crashed session, or a reused pid, is dropped.
    public static func live(_ records: [SessionRecord], processes: [Int32: ProcessSample]) -> [SessionRecord] {
        var byPid: [Int32: SessionRecord] = [:]
        for record in records {
            guard let process = processes[record.pid], looksLikeClaude(process) else { continue }
            if let started = record.startedAt, abs(process.startTime - started / 1000) > 120 { continue }
            // Two config dirs can never share a live pid; keep the most recently updated if they do.
            if let existing = byPid[record.pid], (existing.statusUpdatedAt ?? 0) >= (record.statusUpdatedAt ?? 0) { continue }
            byPid[record.pid] = record
        }
        return byPid.values.sorted { $0.pid < $1.pid }
    }

    /// Claude Code's own process, by executable path: the native CLI (installed as
    /// `~/.local/share/claude/versions/<version>`, so its file name is a version number), a binary
    /// named exactly `claude`, or the desktop app's worker (`…/claude-code/<v>/<hash>/claude.app/…/claude`).
    /// The desktop app itself (`/Applications/Claude.app/Contents/MacOS/Claude`) is not a session.
    /// The native binary also runs its bundled tools under other names (seen: a left-over `ugrep`
    /// child with the same executable), so a versions-path process counts only when started as `claude`.
    public static func looksLikeClaude(_ process: ProcessSample) -> Bool {
        let path = process.path
        if path.contains("/claude/versions/") {
            guard let argv0 = process.args.first else { return process.name == "claude" || process.args.isEmpty }
            return (argv0 as NSString).lastPathComponent == "claude"
        }
        if path.hasSuffix("/claude.app/Contents/MacOS/claude") { return true }
        return (path as NSString).lastPathComponent == "claude" && !path.contains("/Claude.app/")
    }
}

/// Builds the command that reopens a terminal session where it left off.
public enum ResumeCommand {
    /// Launcher for a session. With no settings: `claude` for the default `~/.claude`, and
    /// `CLAUDE_CONFIG_DIR=<dir> claude` for any other config dir. Settings (see RigConfig) can name
    /// a launcher per case (`overrides`, keys like "<config dir name>|sandboxed|skip") or per kind
    /// of session (`templates`, e.g. "sandboxed": "safe-claude{profile}").
    /// nil when no launcher can be named safely: a resume must never quietly drop the session's
    /// sandbox, so a sandboxed session needs a launcher from the settings.
    public static func launcher(configDir: String, sandboxed: Bool?, skipsPermissions: Bool,
                                home: String = NSHomeDirectory(), overrides: [String: String] = [:],
                                templates: [String: String] = [:]) -> String? {
        // Whether the session ran sandboxed is unknown: guessing could resume it outside its sandbox.
        guard let sandboxed else { return nil }
        let dirName = (configDir as NSString).lastPathComponent
        let key = "\(dirName)|\(sandboxed ? "sandboxed" : "plain")|\(skipsPermissions ? "skip" : "ask")"
        if let custom = overrides[key], RigConfig.isCommandName(custom) { return custom }
        let kind = sandboxed ? "sandboxed" : "plain"
        // A template for "-skip" sessions falls back to the one for the same kind without it: the
        // resumed session then asks for permissions again, never the other way round.
        if let template = templates[kind + (skipsPermissions ? "-skip" : "")] ?? templates[kind] {
            let profile = dirName.hasPrefix(".claude-") ? "-" + dirName.dropFirst(".claude-".count) : ""
            let derived = template.replacingOccurrences(of: "{profile}", with: profile)
            if RigConfig.isCommandName(derived) { return derived }
        }
        if sandboxed { return nil }
        let isDefault = (configDir as NSString).standardizingPath == ((home as NSString).appendingPathComponent(".claude") as NSString).standardizingPath
        return isDefault ? "claude" : "CLAUDE_CONFIG_DIR=\(shellQuote(configDir)) claude"
    }

    public static func build(record: SessionRecord, process: ProcessSample?, home: String = NSHomeDirectory(),
                             overrides: [String: String] = [:], templates: [String: String] = [:]) -> String? {
        guard !record.isDesktop, let id = record.sessionId, isSafeToken(id) else { return nil }
        let skip = process?.args.contains("--dangerously-skip-permissions") ?? false
        guard let launcher = launcher(configDir: record.configDir, sandboxed: process?.sandboxed, skipsPermissions: skip,
                                      home: home, overrides: overrides, templates: templates) else { return nil }
        let cd = record.cwd.map { "cd \(shellQuote($0)) && " } ?? ""
        return "\(cd)\(launcher) --resume \(id)"
    }

    static func isSafeToken(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    public static func shellQuote(_ value: String) -> String {
        if !value.isEmpty, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/._-".contains($0)) }) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

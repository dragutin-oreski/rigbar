import Foundation

/// Optional per-machine settings: `~/Library/Application Support/RigBar/config.json`. Every key is
/// optional; RigBar never writes this file.
///
///     {
///       "resumeTemplates": { "plain": "claude{profile}", "sandboxed": "safe-claude{profile}" },
///       "resumeLaunchers": { ".claude-work|sandboxed|skip": "my-sandboxed-claude" },
///       "claudeConfigDirs": ["~/work/claude-config"],
///       "dockerSocket": "~/.docker/run/docker.sock"
///     }
///
/// - `resumeTemplates`: launcher name per kind of session (`plain`, `plain-skip`, `sandboxed`,
///   `sandboxed-skip`); `{profile}` becomes `-<name>` for `~/.claude-<name>`, nothing for `~/.claude`.
/// - `resumeLaunchers`: exact launcher per "<config dir name>|sandboxed|skip" case (`plain` / `ask`
///   as the alternatives). Wins over a template.
/// - `claudeConfigDirs`: Claude Code config folders outside `~/.claude*` to read sessions from.
/// - `dockerSocket`: the only socket to ask Docker Desktop's API on.
///
/// A key that is missing, of the wrong type or unusable is left at its default; the menu says so.
public struct RigConfig: Codable, Sendable, Equatable {
    public var resumeLaunchers: [String: String] = [:]
    public var resumeTemplates: [String: String] = [:]
    public var claudeConfigDirs: [String] = []
    public var dockerSocket: String?

    public static let templateKeys: Set<String> = ["plain", "plain-skip", "sandboxed", "sandboxed-skip"]

    public init(resumeLaunchers: [String: String] = [:], resumeTemplates: [String: String] = [:],
                claudeConfigDirs: [String] = [], dockerSocket: String? = nil) {
        self.resumeLaunchers = resumeLaunchers
        self.resumeTemplates = resumeTemplates
        self.claudeConfigDirs = claudeConfigDirs
        self.dockerSocket = dockerSocket
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RigBar/config.json")
    }

    /// Launcher names must be plain command names, so a copied command cannot carry extra shell syntax.
    public static func load(from url: URL = defaultURL, home: String = NSHomeDirectory()) -> (config: RigConfig, problem: String?) {
        guard let data = try? Data(contentsOf: url) else { return (RigConfig(), nil) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (RigConfig(), "config.json could not be read; using defaults")
        }
        var config = RigConfig()
        var ignored: [String] = []
        for (key, value) in object {
            switch key {
            case "resumeLaunchers":
                guard let map = value as? [String: String] else { ignored.append(key); continue }
                config.resumeLaunchers = map.filter { isCommandName($0.value) }
                if config.resumeLaunchers.count != map.count { ignored.append("launcher names that are not plain command names") }
            case "resumeTemplates":
                guard let map = value as? [String: String] else { ignored.append(key); continue }
                config.resumeTemplates = map.filter { templateKeys.contains($0.key) && isTemplate($0.value) }
                if config.resumeTemplates.count != map.count { ignored.append("unusable resume templates") }
            case "claudeConfigDirs":
                guard let list = value as? [String] else { ignored.append(key); continue }
                config.claudeConfigDirs = list.compactMap { absolutePath($0, home: home) }
                if config.claudeConfigDirs.count != list.count { ignored.append("config dirs that are not absolute or ~ paths") }
            case "dockerSocket":
                guard let raw = value as? String, let path = absolutePath(raw, home: home) else { ignored.append(key); continue }
                config.dockerSocket = path
            default:
                ignored.append(key)
            }
        }
        return (config, ignored.isEmpty ? nil : "config.json: ignored \(ignored.sorted().joined(separator: ", "))")
    }

    static func isCommandName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 64 && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    /// A template must make a plain command name, with or without a profile.
    static func isTemplate(_ value: String) -> Bool {
        isCommandName(value.replacingOccurrences(of: "{profile}", with: ""))
            && isCommandName(value.replacingOccurrences(of: "{profile}", with: "-x"))
    }

    /// "~/x", "/x" or "unix:///x" → "/x"; anything relative → nil.
    static func absolutePath(_ value: String, home: String) -> String? {
        var v = value
        if v.hasPrefix("unix://") { v = String(v.dropFirst("unix://".count)) }
        if v == "~" { v = home } else if v.hasPrefix("~/") { v = home + v.dropFirst(1) }
        guard v.hasPrefix("/") else { return nil }
        return (v as NSString).standardizingPath
    }
}

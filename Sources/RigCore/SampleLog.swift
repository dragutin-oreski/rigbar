import Foundation

/// One JSON line per sample, for tuning later rules ("how often did a resource sit there while
/// its session waited for you, and how big was it?"). Labels and numbers only: no command lines,
/// no session names (those are conversation titles), no paths beyond a folder name.
public struct SampleLine: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable {
        public var kind: String
        public var id: String
        public var title: String
        public var mb: Int
        public var ageMin: Int
        public var cpu: Int?
        /// Resource: the owner's state; session: its own state.
        public var state: String?
        public var stateMin: Int?
        /// Short session id (first 8 characters) of the owner or of the session itself.
        public var session: String?
        /// Members whose memory the kernel would not give (not in `mb`); nil when none.
        public var unmeasured: Int?
    }

    public var t: String
    public var pressure: String
    /// nil when the kernel refused the reading.
    public var usedMB: Int?
    public var swapMB: Int?
    public var collectMs: Int
    public var items: [Item]

    public init(snapshot s: Snapshot, collectSeconds: Double) {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        t = iso.string(from: s.time)
        pressure = s.memory.pressure.rawValue
        usedMB = s.memory.used.map { Int($0 >> 20) }
        swapMB = s.memory.swapUsed.map { Int($0 >> 20) }
        collectMs = Int(collectSeconds * 1000)
        let now = s.time
        func minutes(_ d: Date?) -> Int? { d.map { Int(now.timeIntervalSince($0) / 60) } }
        func short(_ id: String?) -> String? { id.map { String($0.prefix(8)) } }
        func unmeasured(_ g: Group) -> Int? { g.unmeasured > 0 ? g.unmeasured : nil }
        var items: [Item] = []
        for g in s.resources {
            items.append(Item(kind: "resource", id: Recognizers.sanitizedLabel(g.id), title: Recognizers.sanitizedLabel(g.title),
                              mb: Int(g.footprint >> 20), ageMin: Int(now.timeIntervalSince(g.started) / 60),
                              cpu: g.cpuPercent.map { Int($0.rounded()) }, state: g.owner?.state.rawValue ?? "none",
                              stateMin: minutes(g.owner?.stateSince), session: short(g.owner?.sessionId),
                              unmeasured: unmeasured(g)))
        }
        for g in s.sessions {
            let info = g.session
            items.append(Item(kind: "session", id: short(info?.sessionId) ?? "?",
                              title: Recognizers.sanitizedLabel(info?.folder ?? "?") + (info?.desktop == true ? " desktop" : ""),
                              mb: Int(g.footprint >> 20), ageMin: Int(now.timeIntervalSince(g.started) / 60),
                              cpu: g.cpuPercent.map { Int($0.rounded()) }, state: info?.state.rawValue,
                              stateMin: minutes(info?.stateSince), session: short(info?.sessionId),
                              unmeasured: unmeasured(g)))
        }
        for g in s.apps + s.other where g.footprint >= 300 << 20 {
            items.append(Item(kind: g.kind.rawValue, id: Recognizers.sanitizedLabel(g.title), title: Recognizers.sanitizedLabel(g.title),
                              mb: Int(g.footprint >> 20), ageMin: Int(now.timeIntervalSince(g.started) / 60),
                              cpu: g.cpuPercent.map { Int($0.rounded()) }, state: nil, stateMin: nil, session: nil,
                              unmeasured: unmeasured(g)))
        }
        self.items = items
    }
}

/// Appends sample lines to `<folder>/YYYY-MM-DD.jsonl` and deletes files older than `keepDays`.
public struct SampleLog: Sendable {
    public var folder: URL
    public var keepDays: Int = 30

    public init(folder: URL) { self.folder = folder }

    public static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RigBar/samples")
    }

    public func append(_ line: SampleLine, now: Date = Date()) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(Self.dayName(now) + ".jsonl")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(line)
        data.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: file, options: .atomic)
        }
    }

    public func prune(now: Date = Date()) {
        let cutoff = Self.dayName(now.addingTimeInterval(-Double(keepDays) * 86400))
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in files where name.hasSuffix(".jsonl") && name.count == 16 && String(name.prefix(10)) < cutoff {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    static func dayName(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}

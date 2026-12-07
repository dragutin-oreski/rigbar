import Foundation

/// Who started a resource: a Claude session (possibly through a Codex child), Codex alone, or nobody known.
public struct Owner: Codable, Sendable, Hashable {
    public var sessionId: String?
    public var label: String
    public var configDir: String?
    public var state: HolderState
    public var stateSince: Date?
    /// Started by a Codex process inside that session.
    public var viaCodex: Bool
    /// Known only from an earlier sample: the process has since been re-parented to launchd.
    public var remembered: Bool
    /// The owner's own process (the Claude or Codex process), so "ended" can be checked against it.
    public var process: ProcessIdentity?

    public init(sessionId: String?, label: String, configDir: String?, state: HolderState, stateSince: Date?,
                viaCodex: Bool = false, remembered: Bool = false, process: ProcessIdentity? = nil) {
        self.sessionId = sessionId
        self.label = label
        self.configDir = configDir
        self.state = state
        self.stateSince = stateSince
        self.viaCodex = viaCodex
        self.remembered = remembered
        self.process = process
    }

    /// Names one logical session across `--resume` (same id, new pid). The id alone is not enough:
    /// two config dirs could in principle hold the same id.
    public static func sessionKey(configDir: String?, sessionId: String?) -> String? {
        sessionId.map { "\(configDir ?? "")|\($0)" }
    }
}

public enum GroupKind: String, Codable, Sendable {
    case resource, session, app, other
}

public struct SessionInfo: Codable, Sendable, Hashable {
    public var sessionId: String?
    public var name: String?
    public var folder: String?
    public var cwd: String?
    public var configDir: String?
    public var desktop: Bool
    public var sandboxed: Bool?
    public var state: HolderState
    public var stateSince: Date?
    public var resumeCommand: String?
    public var codexChildren: Int
    /// "claude" for a Claude Code session, "codex" for a Codex process with no Claude parent.
    public var agent: String
}

/// One line in the menu: a resource, a session with what it runs, an app, or a lone process.
public struct Group: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var kind: GroupKind
    public var title: String
    public var detail: String?
    /// Sum of the members' footprints. Each process belongs to exactly one group, so groups add up.
    public var footprint: UInt64
    /// Members whose footprint the kernel would not give (not counted in `footprint`).
    public var unmeasured: Int
    public var cpuPercent: Double?
    public var started: Date
    public var processCount: Int
    public var owner: Owner?
    public var session: SessionInfo?
    public var resourceKind: ResourceKind?
    /// Resources: the top process, which "Stop" asks to end.
    public var root: ProcessIdentity? = nil
    /// Apps: how many agent sessions run inside it (a terminal app), so quitting it is not a surprise.
    public var hostsSessions: Int = 0
    /// Docker Desktop: the containers running inside it and the memory its Linux machine was given.
    public var containers: [ContainerInfo]? = nil
    public var machineMemory: UInt64? = nil
    /// A shared service nothing uses right now (no simulator, no container): safe to stop.
    public var unused: Bool = false
    /// One plain sentence about what the row holds or why it can go.
    public var hint: String? = nil
}

public struct Snapshot: Codable, Sendable {
    public var time: Date
    public var memory: MemoryStatus
    public var resources: [Group]
    public var sessions: [Group]
    public var apps: [Group]
    public var other: [Group]
    /// Plain-text caveats, e.g. "2 Claude processes have no state record".
    public var notes: [String]

    public var allGroups: [Group] { resources + sessions + apps + other }
}

/// Remembers who started a process, so ownership survives the parent's exit (the child is then
/// re-parented to launchd and its ancestry is gone).
///
/// The owner's state is looked up again on every sample, and "ended" needs proof: the session is
/// not running under any pid (a `--resume` brings the same session back under a new pid) and its
/// own process is gone. A missing or unreadable state record alone gives "state unknown".
public struct OwnerBook: Sendable {
    struct Entry: Sendable {
        var sessionId: String?
        var label: String
        var configDir: String?
        var viaCodex: Bool
        var process: ProcessIdentity?
    }
    private var entries: [ProcessIdentity: Entry] = [:]

    public init() {}

    mutating func remember(_ identity: ProcessIdentity, _ owner: Owner) {
        guard !owner.remembered else { return }
        // The same owner process seen without its record (unreadable this time) keeps the session
        // it was known by: a later `--resume` of that session must still count as alive.
        if let old = entries[identity], old.process != nil, old.process == owner.process,
           old.sessionId != nil, owner.sessionId == nil {
            return
        }
        entries[identity] = Entry(sessionId: owner.sessionId, label: owner.label, configDir: owner.configDir,
                                  viaCodex: owner.viaCodex, process: owner.process)
    }

    /// A process started by a remembered process (a detached shell that outlived its session)
    /// inherits that owner, so the attribution survives when the middle process exits too.
    mutating func inherit(_ identity: ProcessIdentity, from ancestor: ProcessIdentity) -> Bool {
        guard entries[identity] == nil, let e = entries[ancestor] else { return entries[identity] != nil }
        entries[identity] = e
        return true
    }

    /// - liveSessions: live session records keyed by `Owner.sessionKey`.
    /// - alive: identities of every process in this sample.
    func lookup(_ identity: ProcessIdentity, liveSessions: [String: SessionRecord], alive: Set<ProcessIdentity>) -> Owner? {
        guard let e = entries[identity] else { return nil }
        var state = HolderState.gone
        var since: Date?
        if let key = Owner.sessionKey(configDir: e.configDir, sessionId: e.sessionId), let live = liveSessions[key] {
            state = live.state
            since = live.stateSince
        } else if e.process.map({ alive.contains($0) }) ?? true {
            // Its process still runs (or was never known) but no record says what it does.
            state = .unknown
        }
        return Owner(sessionId: e.sessionId, label: e.label, configDir: e.configDir, state: state, stateSince: since,
                     viaCodex: e.viaCodex, remembered: true, process: e.process)
    }

    mutating func prune(keeping alive: Set<ProcessIdentity>) {
        entries = entries.filter { alive.contains($0.key) }
    }

    public var count: Int { entries.count }
}

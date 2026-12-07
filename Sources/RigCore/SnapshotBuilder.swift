import Foundation

/// Turns one system sample plus the session records into the grouped snapshot the menu shows.
/// Pure: everything it needs comes in through its arguments.
public struct SnapshotBuilder {
    public var appThreshold: UInt64 = 200 << 20
    public var otherThreshold: UInt64 = 150 << 20
    public var resumeOverrides: [String: String] = [:]
    public var resumeTemplates: [String: String] = [:]

    public init() {}

    public func build(sample: SystemSample, records: [SessionRecord], previous: SystemSample?,
                      ownerBook: inout OwnerBook, simulatorNames: [String: String] = [:]) -> Snapshot {
        let procs = sample.processes
        let tree = ProcessTree(procs)
        let live = SessionRecords.live(records, processes: procs)
        let sessionByPid = Dictionary(uniqueKeysWithValues: live.map { ($0.pid, $0) })
        let liveByKey = Dictionary(live.compactMap { r in Owner.sessionKey(configDir: r.configDir, sessionId: r.sessionId).map { ($0, r) } },
                                   uniquingKeysWith: { a, _ in a })
        let alive = Set(procs.values.map(\.identity))
        let codexPids = Set(procs.values.filter(Self.isCodex).map(\.pid))
        // Claude processes with no record of their own and no session above them still count as sessions.
        let orphanClaude = Set(procs.values.filter { p in
            SessionRecords.looksLikeClaude(p) && sessionByPid[p.pid] == nil
                && tree.ancestors(of: p.pid).allSatisfy { sessionByPid[$0] == nil }
        }.map(\.pid))
        let orphanCodex = codexPids.filter { pid in
            tree.ancestors(of: pid).allSatisfy { sessionByPid[$0] == nil && !orphanClaude.contains($0) && !codexPids.contains($0) }
        }
        let sessionRoots = Set(sessionByPid.keys).union(orphanClaude).union(orphanCodex)
        let ctx = OwnerContext(tree: tree, procs: procs, sessionByPid: sessionByPid, codexPids: codexPids,
                               orphanClaude: orphanClaude)

        var assigned = Set<Int32>()
        var notes: [String] = []
        if !orphanClaude.isEmpty {
            notes.append("\(orphanClaude.count) Claude process\(orphanClaude.count == 1 ? " has" : "es have") no state record")
        }

        // Remember who started every process below a session, so a child that outlives its session
        // (or the shell between them) still names it.
        for p in procs.values where !sessionRoots.contains(p.pid) {
            if let o = owner(of: p.pid, ctx) {
                ownerBook.remember(p.identity, o)
            } else {
                for a in tree.ancestors(of: p.pid) {
                    if let ap = procs[a], ownerBook.inherit(p.identity, from: ap.identity) { break }
                }
            }
        }

        // 1. Resources: the top-most recognized process below any session, with its descendants.
        var resourceMembers: [String: (kind: ResourceKind, root: Int32, members: [Int32])] = [:]
        let sortedPids = procs.keys.sorted()
        let simHelpers = Recognizers.simulatorHelperOwners(procs)
        for pid in sortedPids where !sessionRoots.contains(pid) && simHelpers[pid] == nil {
            guard let p = procs[pid], var kind = Recognizers.kind(of: p) else { continue }
            let underSession = tree.ancestors(of: pid).contains { sessionRoots.contains($0) }
            // A session's own `docker` or `simctl` client is part of that session, not of the
            // machine-wide service it talks to.
            if kind.isHostService && underSession { continue }
            guard topMostResource(pid, tree: tree, procs: procs, sessionRoots: sessionRoots,
                                  ignoreHostServices: underSession) == pid else { continue }
            var key: String
            switch kind {
            case .dockerDesktop, .simulatorService:
                key = kind.id
            case .virtualMachine:
                if let r = p.responsiblePid, let rp = procs[r], Recognizers.kind(of: rp) == .dockerDesktop {
                    kind = .dockerDesktop
                    key = kind.id
                } else {
                    key = "vm:\(p.responsiblePid.flatMap { procs[$0]?.executableName } ?? "?")"
                }
            default:
                key = "\(kind.id)#\(pid)"
            }
            let members = [pid] + tree.descendants(of: pid, stoppingAt: sessionRoots)
            if var existing = resourceMembers[key] {
                existing.members += members
                resourceMembers[key] = existing
            } else {
                resourceMembers[key] = (kind, pid, members)
            }
        }

        // A simulator's drawing helpers belong to that simulator; unmatched ones stay with the service.
        for (helper, sim) in simHelpers.sorted(by: { $0.key < $1.key }) {
            guard let simProcess = procs[sim], let simKind = Recognizers.kind(of: simProcess) else { continue }
            let members = [helper] + tree.descendants(of: helper, stoppingAt: sessionRoots)
            let simKey = "\(simKind.id)#\(sim)"
            let key = resourceMembers[simKey] != nil ? simKey : ResourceKind.simulatorService.id
            if var existing = resourceMembers[key] {
                existing.members += members
                resourceMembers[key] = existing
            } else {
                resourceMembers[key] = (.simulatorService, helper, members)
            }
        }

        var resources: [Group] = []
        for (key, entry) in resourceMembers.sorted(by: { $0.key < $1.key }) {
            // `insert` also drops a pid listed twice by two merged roots, so nothing is counted twice.
            let members = entry.members.filter { assigned.insert($0).inserted }
            guard let root = procs[entry.root] else { continue }
            // Machine-wide services belong to no session, whoever happened to start them.
            let owner = entry.kind.isHostService ? nil
                : owner(of: entry.root, ctx) ?? rememberedOwner(of: entry.root, tree: tree, procs: procs,
                                                                 book: ownerBook, liveByKey: liveByKey, alive: alive)
            let (title, detail) = Self.describe(entry.kind, root: root, procs: procs, simulatorNames: simulatorNames)
            var g = group(id: key, kind: .resource, title: title, detail: detail, members: members,
                          sample: sample, previous: previous, owner: owner, resourceKind: entry.kind)
            g.root = root.identity
            resources.append(g)
        }

        Self.addHints(&resources, docker: sample.docker)

        // 2. Sessions with everything they run that is not a resource.
        var sessions: [Group] = []
        for pid in sessionRoots.sorted() {
            guard let p = procs[pid] else { continue }
            let members = ([pid] + tree.descendants(of: pid, stoppingAt: sessionRoots.subtracting([pid])))
                .filter { assigned.insert($0).inserted }
            let codexChildren = members.filter { codexPids.contains($0) && $0 != pid }.count
            let info: SessionInfo
            let title: String
            if let r = sessionByPid[pid] {
                let folder = r.cwd.map { ($0 as NSString).lastPathComponent }
                info = SessionInfo(sessionId: r.sessionId, name: r.name, folder: folder, cwd: r.cwd, configDir: r.configDir,
                                   desktop: r.isDesktop, sandboxed: p.sandboxed, state: r.state, stateSince: r.stateSince,
                                   resumeCommand: ResumeCommand.build(record: r, process: p, overrides: resumeOverrides,
                                                                       templates: resumeTemplates),
                                   codexChildren: codexChildren, agent: "claude")
                title = Self.sessionLabel(r)
            } else {
                let isCodex = codexPids.contains(pid)
                let folder = p.cwd.map { ($0 as NSString).lastPathComponent }
                info = SessionInfo(sessionId: nil, name: nil, folder: folder, cwd: p.cwd, configDir: nil, desktop: false,
                                   sandboxed: p.sandboxed, state: .unknown, stateSince: nil, resumeCommand: nil,
                                   codexChildren: codexChildren, agent: isCodex ? "codex" : "claude")
                title = (isCodex ? "Codex" : "Claude") + Self.folderSuffix(p.cwd)
            }
            var g = group(id: "session:\(sessionByPid[pid]?.sessionId ?? String(pid))", kind: .session, title: title,
                          detail: Self.sessionDetail(info, title: title), members: members, sample: sample, previous: previous,
                          owner: nil, resourceKind: nil)
            g.session = info
            sessions.append(g)
        }

        // 3. Apps by outermost bundle, 4. everything else by executable. Small ones of either kind
        // go into "Everything else", so the groups still add up to the whole machine.
        var appMembers: [String: [Int32]] = [:]
        var otherMembers: [String: [Int32]] = [:]
        for pid in sortedPids where !assigned.contains(pid) {
            guard let p = procs[pid] else { continue }
            if let bundle = Recognizers.outermostAppBundle(p.path) {
                appMembers[bundle, default: []].append(pid)
            } else {
                otherMembers[p.executableName, default: []].append(pid)
            }
        }
        var apps: [Group] = []
        var other: [Group] = []
        var restMembers: [Int32] = []
        for (bundle, members) in appMembers {
            var g = group(id: "app:\(bundle)", kind: .app,
                          title: Recognizers.sanitizedLabel(((bundle as NSString).lastPathComponent as NSString).deletingPathExtension),
                          detail: members.count > 1 ? "\(members.count) processes" : nil,
                          members: members, sample: sample, previous: previous, owner: nil, resourceKind: nil)
            let memberSet = Set(members)
            g.hostsSessions = sessionRoots.filter { root in tree.ancestors(of: root).contains { memberSet.contains($0) } }.count
            if g.footprint >= appThreshold { apps.append(g) } else { restMembers += members }
        }
        for (exe, members) in otherMembers {
            let g = group(id: "proc:\(exe)", kind: .other, title: Recognizers.sanitizedLabel(exe),
                          detail: members.count > 1 ? "\(members.count) processes" : nil,
                          members: members, sample: sample, previous: previous, owner: nil, resourceKind: nil)
            if g.footprint >= otherThreshold { other.append(g) } else { restMembers += members }
        }
        if !restMembers.isEmpty {
            other.append(group(id: "proc:*", kind: .other, title: "Everything else",
                               detail: "\(restMembers.count) small processes", members: restMembers,
                               sample: sample, previous: previous, owner: nil, resourceKind: nil))
        }

        ownerBook.prune(keeping: alive)
        let bySize: (Group, Group) -> Bool = { $0.footprint > $1.footprint }
        return Snapshot(time: sample.time, memory: sample.memory, resources: resources.sorted(by: bySize),
                        sessions: sessions.sorted(by: bySize), apps: apps.sorted(by: bySize),
                        other: other.sorted(by: bySize), notes: notes)
    }

    // MARK: helpers

    /// The simulator service with no simulator running: nothing uses it. Docker's row lists its
    /// containers, so its memory can be told apart (an empty list does not prove Docker is idle).
    static func addHints(_ resources: inout [Group], docker: DockerStatus?) {
        let simulatorRuns = resources.contains { if case .iosSimulator? = $0.resourceKind { return true }; return false }
        for i in resources.indices {
            switch resources[i].resourceKind {
            case .simulatorService? where !simulatorRuns:
                resources[i].unused = true
                resources[i].hint = "No simulator is running: nothing uses this now."
            case .dockerDesktop?:
                guard let docker else { continue }
                resources[i].containers = docker.containers.sorted { ($0.memory ?? 0) > ($1.memory ?? 0) }
                resources[i].machineMemory = docker.machineMemory
                if docker.containers.isEmpty {
                    // Not "unused": a pull, a build, or Docker's hidden Kubernetes may still run, and
                    // Docker Desktop hides its own containers from the list.
                    resources[i].hint = "None of your containers is running."
                } else {
                    let list = resources[i].containers!.prefix(4).map { c in
                        c.label + (c.memory.map { " " + Format.bytes($0) } ?? "")
                    }.joined(separator: ", ")
                    let more = docker.containers.count > 4 ? ", +\(docker.containers.count - 4) more" : ""
                    let given = docker.machineMemory.map { ", given \(Format.bytes($0))" } ?? ""
                    let atLeast = docker.someUnmeasured ? "at least " : ""
                    resources[i].hint = "Containers use \(atLeast)\(Format.bytes(docker.containerMemory)) of it (\(list)\(more)); "
                        + "the rest is Docker's own Linux machine\(given)."
                }
            default:
                continue
            }
        }
    }

    /// A Codex agent run. Not the Codex app, and not its long-lived background app server.
    static func isCodex(_ p: ProcessSample) -> Bool {
        Recognizers.isCodexBinary(p.executableName) && !p.path.contains("/Codex.app/") && !p.path.contains("/app-server-daemon/")
    }

    /// The highest ancestor-or-self with a recognized kind, without crossing a session. Below a
    /// session, host-service clients (a `docker` CLI) do not count: they are skipped as resources.
    func topMostResource(_ pid: Int32, tree: ProcessTree, procs: [Int32: ProcessSample], sessionRoots: Set<Int32>,
                         ignoreHostServices: Bool) -> Int32 {
        var top = pid
        for a in tree.ancestors(of: pid) {
            if sessionRoots.contains(a) { break }
            guard let ap = procs[a], let kind = Recognizers.kind(of: ap) else { continue }
            if ignoreHostServices && kind.isHostService { continue }
            top = a
        }
        return top
    }

    struct OwnerContext {
        let tree: ProcessTree
        let procs: [Int32: ProcessSample]
        let sessionByPid: [Int32: SessionRecord]
        let codexPids: Set<Int32>
        let orphanClaude: Set<Int32>
    }

    /// Nearest session above the process. A Codex process in between marks it "via Codex"; a
    /// Codex run with no Claude session above it is the owner itself ("Codex in myapp").
    func owner(of pid: Int32, _ c: OwnerContext) -> Owner? {
        var outerCodex: ProcessSample?
        for a in c.tree.ancestors(of: pid) {
            guard let ap = c.procs[a] else { continue }
            if let r = c.sessionByPid[a] {
                return Owner(sessionId: r.sessionId, label: Self.sessionLabel(r), configDir: r.configDir, state: r.state,
                             stateSince: r.stateSince, viaCodex: outerCodex != nil, process: ap.identity)
            }
            if c.orphanClaude.contains(a) {
                return Owner(sessionId: nil, label: "Claude" + Self.folderSuffix(ap.cwd), configDir: nil, state: .unknown,
                             stateSince: nil, viaCodex: outerCodex != nil, process: ap.identity)
            }
            if c.codexPids.contains(a) { outerCodex = ap }
        }
        if let codex = outerCodex {
            return Owner(sessionId: nil, label: "Codex" + Self.folderSuffix(codex.cwd), configDir: nil, state: .unknown,
                         stateSince: nil, viaCodex: true, process: codex.identity)
        }
        return nil
    }

    /// Owner remembered for the process or, if it was started after its parent lost its session,
    /// for the nearest remembered ancestor.
    func rememberedOwner(of pid: Int32, tree: ProcessTree, procs: [Int32: ProcessSample], book: OwnerBook,
                         liveByKey: [String: SessionRecord], alive: Set<ProcessIdentity>) -> Owner? {
        for id in [pid] + tree.ancestors(of: pid) {
            guard let p = procs[id] else { continue }
            if let o = book.lookup(p.identity, liveSessions: liveByKey, alive: alive) { return o }
        }
        return nil
    }

    static func sessionLabel(_ r: SessionRecord) -> String {
        r.name.flatMap { $0.isEmpty ? nil : $0 } ?? r.cwd.map { ($0 as NSString).lastPathComponent } ?? "Claude session"
    }

    static func folderSuffix(_ cwd: String?) -> String {
        cwd.map { " in \(($0 as NSString).lastPathComponent)" } ?? ""
    }

    func group(id: String, kind: GroupKind, title: String, detail: String?, members: [Int32], sample: SystemSample,
               previous: SystemSample?, owner: Owner?, resourceKind: ResourceKind?) -> Group {
        let procs = members.compactMap { sample.processes[$0] }
        let footprint = procs.reduce(UInt64(0)) { $0 &+ ($1.footprint ?? 0) }
        let unmeasured = procs.filter { $0.footprint == nil }.count
        let started = procs.map(\.startTime).min().map { Date(timeIntervalSince1970: $0) } ?? sample.time
        var cpu: Double?
        if let previous, sample.time > previous.time {
            var delta: UInt64 = 0
            for p in procs {
                if let old = previous.processes[p.pid], old.startTime == p.startTime {
                    if p.cpuNanos >= old.cpuNanos { delta &+= p.cpuNanos - old.cpuNanos }
                } else if p.startTime >= previous.time.timeIntervalSince1970 {
                    delta &+= p.cpuNanos   // born during the interval: all its CPU time is new
                }
            }
            cpu = Double(delta) / (sample.time.timeIntervalSince(previous.time) * 1e9) * 100
        }
        return Group(id: id, kind: kind, title: title, detail: detail, footprint: footprint, unmeasured: unmeasured,
                     cpuPercent: cpu, started: started, processCount: procs.count, owner: owner, session: nil,
                     resourceKind: resourceKind)
    }

    static func describe(_ kind: ResourceKind, root: ProcessSample, procs: [Int32: ProcessSample],
                         simulatorNames: [String: String]) -> (String, String?) {
        switch kind {
        case .androidEmulator(let avd):
            return ("Android emulator", avd ?? (root.executableName.hasSuffix("headless") ? "headless" : nil))
        case .iosSimulator(let udid):
            return ("iOS simulator", udid.flatMap { simulatorNames[$0] } ?? udid.map { String($0.prefix(8)) })
        case .simulatorService:
            return ("iOS Simulator service", nil)
        case .dockerDesktop:
            return ("Docker Desktop", nil)
        case .virtualMachine:
            let by = root.responsiblePid.flatMap { procs[$0]?.executableName }
            return ("Virtual machine", by.map { "for \(Recognizers.sanitizedLabel($0))" })
        case .buildDaemon(let name):
            return ("\(name) build daemon", nil)
        case .server(let program, let ports):
            let portText = ports.prefix(3).map { ":\($0)" }.joined(separator: " ")
            return ("Server \(portText)", program)
        }
    }

    static func sessionDetail(_ info: SessionInfo, title: String) -> String {
        var parts: [String] = []
        if let folder = info.folder, !title.lowercased().contains(folder.lowercased()) { parts.append(folder) }
        parts.append(info.agent == "codex" ? "Codex" : (info.desktop ? "desktop app" : "terminal"))
        if info.codexChildren > 0 { parts.append("\(info.codexChildren) Codex") }
        return parts.joined(separator: " · ")
    }
}

/// Parent/child links of one sample.
struct ProcessTree {
    private let parent: [Int32: Int32]
    private let children: [Int32: [Int32]]

    init(_ procs: [Int32: ProcessSample]) {
        var parent: [Int32: Int32] = [:]
        var children: [Int32: [Int32]] = [:]
        for p in procs.values where p.ppid != p.pid {
            // A parent that started after its child is a reused pid, not the real parent.
            if let pp = procs[p.ppid], pp.startTime > p.startTime { continue }
            parent[p.pid] = p.ppid
            children[p.ppid, default: []].append(p.pid)
        }
        self.parent = parent
        self.children = children.mapValues { $0.sorted() }
    }

    /// Parent, grandparent, … up to (not including) launchd. Bounded against loops.
    func ancestors(of pid: Int32) -> [Int32] {
        var result: [Int32] = []
        var current = pid
        while let p = parent[current], p > 1, result.count < 64, !result.contains(p) {
            result.append(p)
            current = p
        }
        return result
    }

    /// All descendants, not entering the subtrees of `stoppingAt`.
    func descendants(of pid: Int32, stoppingAt stops: Set<Int32> = []) -> [Int32] {
        var result: [Int32] = []
        var queue = children[pid] ?? []
        var seen: Set<Int32> = [pid]
        while let next = queue.first {
            queue.removeFirst()
            guard !seen.contains(next), !stops.contains(next) else { continue }
            seen.insert(next)
            result.append(next)
            queue += children[next] ?? []
        }
        return result
    }
}

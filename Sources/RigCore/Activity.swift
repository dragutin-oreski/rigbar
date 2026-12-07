import Foundation

/// How recently a group did something, as far as RigBar has seen.
public enum Activity: Equatable, Sendable {
    /// A working session, or CPU above the group's busy level within the last minute.
    case activeNow
    /// Last busy at this time.
    case idleSince(Date)
    /// Not busy at any point RigBar watched: idle at least since this time (RigBar's start, or the
    /// group's own start if later).
    case idleAtLeast(Date)
    /// No CPU reading yet (the first sample after launch).
    case unknown
}

/// Remembers when each group was last busy. "Busy" is CPU at or above a level per kind for one
/// sample. Measured on one Mac (Dec 2026): idle iOS simulators and Gradle daemons sit at 0–3 %,
/// but an idle Android emulator burns 10–30 % and Docker Desktop spikes to 20 %, so those two get
/// higher levels. An estimate, not proof of use: a simulator showing a still screen to a session
/// that is about to tap it looks idle.
public struct ActivityTracker: Sendable {
    public private(set) var watchingSince: Date?
    private var lastBusy: [String: Date] = [:]
    /// When RigBar first saw each group with a CPU reading: idle time never claims more than that.
    private var firstMeasured: [String: Date] = [:]
    /// Busy within this long counts as "active now" (several samples, so one quiet sample does not flip it).
    public var activeWindow: TimeInterval = 60

    public init() {}

    public static func busyLevel(_ g: Group) -> Double {
        switch g.resourceKind {
        case .androidEmulator?: return 40
        case .dockerDesktop?, .virtualMachine?: return 30
        default: return 5
        }
    }

    public mutating func update(_ s: Snapshot) {
        if watchingSince == nil { watchingSince = s.time }
        var present = Set<String>()
        for g in s.allGroups {
            present.insert(g.id)
            guard let cpu = g.cpuPercent else { continue }
            if firstMeasured[g.id] == nil { firstMeasured[g.id] = s.time }
            if cpu >= Self.busyLevel(g) { lastBusy[g.id] = s.time }
        }
        lastBusy = lastBusy.filter { present.contains($0.key) }
        firstMeasured = firstMeasured.filter { present.contains($0.key) }
    }

    public func activity(of g: Group, now: Date) -> Activity {
        if let info = g.session {
            switch info.state {
            case .working, .ownJob: return .activeNow
            case .waitingForYou: return info.stateSince.map { .idleSince($0) } ?? .unknown
            case .unknown, .gone: break
            }
        }
        if let busy = lastBusy[g.id] {
            return now.timeIntervalSince(busy) <= activeWindow ? .activeNow : .idleSince(busy)
        }
        guard let since = firstMeasured[g.id], g.cpuPercent != nil else { return .unknown }
        return .idleAtLeast(max(since, g.started))
    }

    /// Seconds idle, for sorting: 0 when active or unknown.
    public func idleSeconds(of g: Group, now: Date) -> TimeInterval {
        switch activity(of: g, now: now) {
        case .activeNow, .unknown: return 0
        case .idleSince(let d), .idleAtLeast(let d): return max(0, now.timeIntervalSince(d))
        }
    }
}

public enum GroupSort: String, CaseIterable, Sendable {
    case memory, running, idle

    public var label: String {
        switch self {
        case .memory: return "Memory"
        case .running: return "Running time"
        case .idle: return "Idle time"
        }
    }

    /// Biggest, longest running, or longest idle first; memory breaks ties.
    public func sorted(_ groups: [Group], activity: ActivityTracker, now: Date) -> [Group] {
        groups.sorted { a, b in
            switch self {
            case .memory:
                return a.footprint > b.footprint
            case .running:
                return a.started != b.started ? a.started < b.started : a.footprint > b.footprint
            case .idle:
                let ia = activity.idleSeconds(of: a, now: now), ib = activity.idleSeconds(of: b, now: now)
                return ia != ib ? ia > ib : a.footprint > b.footprint
            }
        }
    }
}

extension Format {
    /// "active now", "idle 2 h", "idle 25 min+" (the "+" means: at least, since RigBar started watching).
    public static func activityText(_ a: Activity, now: Date) -> String? {
        switch a {
        case .activeNow: return "active now"
        case .idleSince(let d): return "idle \(duration(now.timeIntervalSince(d)))"
        case .idleAtLeast(let d): return "idle \(duration(now.timeIntervalSince(d)))+"
        case .unknown: return nil
        }
    }
}

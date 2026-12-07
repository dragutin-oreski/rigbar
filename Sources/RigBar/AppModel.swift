import AppKit
import Foundation
import RigCore
import UserNotifications

/// Samples the machine every 10 seconds, keeps the latest snapshot for the menu, writes a sample
/// line every 5 minutes and sends a memory notification when the kernel reports pressure.
/// RigBar never starts or stops anything by itself: `stop` runs only from a confirmed click.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var snapshot: Snapshot?
    @Published private(set) var lastError: String?
    @Published private(set) var activity = ActivityTracker()
    /// Group id → the stop that was confirmed for it. Cleared when the group is gone.
    @Published private(set) var stopRequested: [String: StopRequest] = [:]

    /// A confirmed stop and exactly which processes it went to: a force step may only reach those,
    /// never an instance started afterwards under the same row.
    typealias Target = (identity: ProcessIdentity, path: String)

    struct StopRequest {
        var date: Date
        var action: StopAction
        var targets: [Target]
        var canForce: Bool
    }

    /// Captured at the first click ("Stop…"): the confirm click acts only on these processes, and
    /// refuses if they changed in between (an app restarted, a second copy opened).
    struct PendingStop {
        var action: StopAction
        var targets: [Target]
    }
    private var pending: [String: PendingStop] = [:]

    enum StopState { case idle, stopping, stillRunning }
    /// After this long a group that is still there may be force-stopped.
    static let stopGrace: TimeInterval = 10

    private var builder = SnapshotBuilder()
    private var configProblem: String?
    /// The settings in effect, reloaded with the details once a minute.
    private var config = RigConfig()
    private var ownerBook = OwnerBook()
    private var previous: SystemSample?
    private var simulatorNames: [String: String] = [:]
    private var alertPolicy = MemoryAlertPolicy()
    private var timer: Timer?
    private var tick = 0
    private var lastLog: Date?
    private var lastPrune: Date?
    private var sampling = false
    private let log = SampleLog(folder: SampleLog.defaultFolder)
    /// File writes stay off the main thread, in order.
    private let logQueue = DispatchQueue(label: "dev.rigbar.samplelog", qos: .utility)

    static let sampleInterval: TimeInterval = 10
    static let detailEvery = 6          // socket/cwd/argument rescan and config reload once a minute
    static let logInterval: TimeInterval = 300

    func start() {
        Notifier.requestPermission()
        refreshInBackground(first: true)
        timer = Timer.scheduledTimer(withTimeInterval: Self.sampleInterval, repeats: true) { _ in
            Task { @MainActor in AppModel.shared.refreshInBackground() }
        }
    }

    /// Synchronous, quiet refresh for snapshot rendering: no notification, no log line.
    func refreshForSnapshot() {
        let config = RigConfig.load()
        let sample = SystemProbe.sample(previous: previous, rescanDetails: true, dockerSocket: config.config.dockerSocket)
        apply(sample: sample, records: SessionRecords.load(configDirs: SessionRecords.configDirs(extra: config.config.claudeConfigDirs)),
              config: config, live: false)
    }

    /// Reading the processes takes a few hundred milliseconds: never on the main thread.
    private func refreshInBackground(first: Bool = false) {
        guard !sampling else { return }
        sampling = true
        tick += 1
        let rescan = first || tick % Self.detailEvery == 0
        let previous = self.previous
        let current = self.config
        Task.detached(priority: .utility) {
            let config = rescan ? RigConfig.load() : nil
            let settings = config?.config ?? current
            let sample = SystemProbe.sample(previous: previous, rescanDetails: rescan, dockerSocket: settings.dockerSocket)
            let records = SessionRecords.load(configDirs: SessionRecords.configDirs(extra: settings.claudeConfigDirs))
            await MainActor.run {
                self.apply(sample: sample, records: records, config: config, live: true)
                self.sampling = false
            }
        }
    }

    /// `live` false (snapshot rendering) never notifies and never writes the log.
    private func apply(sample: SystemSample, records: [SessionRecord], config: (config: RigConfig, problem: String?)?,
                       live: Bool) {
        if let config {
            self.config = config.config
            builder.resumeOverrides = config.config.resumeLaunchers
            builder.resumeTemplates = config.config.resumeTemplates
            configProblem = config.problem
        }
        let udids = Set(sample.processes.values.compactMap { p -> String? in
            if case .iosSimulator(let udid)? = Recognizers.kind(of: p) { return udid }
            return nil
        })
        let missing = udids.subtracting(simulatorNames.keys)
        if !missing.isEmpty {
            simulatorNames.merge(Recognizers.simulatorNames(udids: missing)) { a, _ in a }
        }
        var snap = builder.build(sample: sample, records: records, previous: previous, ownerBook: &ownerBook,
                                 simulatorNames: simulatorNames)
        if let configProblem { snap.notes.append(configProblem) }
        previous = sample
        snapshot = snap
        activity.update(snap)
        let present = Set(snap.allGroups.map(\.id))
        stopRequested = stopRequested.filter { present.contains($0.key) }
        guard live else { return }

        if alertPolicy.update(pressure: snap.memory.pressure, now: sample.time) {
            let message = MemoryAlertPolicy.message(for: snap)
            Notifier.post(title: message.title, body: message.body)
        }
        let writeLine = lastLog.map { sample.time.timeIntervalSince($0) >= Self.logInterval } ?? true
        let prune = lastPrune.map { sample.time.timeIntervalSince($0) >= 86400 } ?? true
        guard writeLine || prune else { return }
        if writeLine { lastLog = sample.time }
        if prune { lastPrune = sample.time }
        let line = writeLine ? SampleLine(snapshot: snap, collectSeconds: sample.collectSeconds) : nil
        let log = self.log
        let time = sample.time
        logQueue.async {
            var problem: String?
            if let line {
                do { try log.append(line, now: time) } catch {
                    problem = "Could not write the sample log: \(error.localizedDescription)"
                }
            }
            if prune { log.prune(now: time) }
            guard line != nil else { return }
            Task { @MainActor in AppModel.shared.lastError = problem }
        }
    }

    // MARK: stopping (only from a confirmed click in the menu)

    func stopPlan(for group: RigCore.Group) -> StopAction? {
        previous.flatMap { StopPlanner.plan(for: group, processes: $0.processes) }
    }

    func stopState(for group: RigCore.Group) -> StopState {
        guard let request = stopRequested[group.id] else { return .idle }
        guard Date().timeIntervalSince(request.date) >= Self.stopGrace else { return .stopping }
        let alive = request.targets.contains { ProcessSignaller.isAlive($0.identity, path: $0.path) }
        return request.canForce && alive ? .stillRunning : .idle
    }

    /// First click: fixes what the confirm click may act on. false when there is nothing to stop.
    func beginStop(_ group: RigCore.Group) -> Bool {
        guard let action = stopPlan(for: group), let targets = currentTargets(action) else {
            lastError = "\(group.title) cannot be stopped from here right now"
            return false
        }
        pending[group.id] = PendingStop(action: action, targets: targets)
        return true
    }

    func cancelStop(_ group: RigCore.Group) {
        pending[group.id] = nil
    }

    /// The live processes an action would reach now. nil when that is ambiguous (two Docker copies).
    private func currentTargets(_ action: StopAction) -> [Target]? {
        switch action {
        case .terminate(let identity, let path):
            return [(identity, path)]
        case .quitApp(let bundle):
            let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.standardizedFileURL.path == bundle }
            return apps.compactMap { ProcessSignaller.identity(of: $0.processIdentifier) }
        case .quitDockerDesktop:
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.docker.docker")
            guard apps.count == 1, let target = ProcessSignaller.identity(of: apps[0].processIdentifier) else { return nil }
            return [target]
        case .shutdownSimulator, .shutdownAllSimulators:
            return []
        }
    }

    private static func sameTargets(_ a: [Target], _ b: [Target]) -> Bool {
        Set(a.map { "\($0.identity.pid)|\($0.identity.startTime)|\($0.path)" })
            == Set(b.map { "\($0.identity.pid)|\($0.identity.startTime)|\($0.path)" })
    }

    /// Confirm click. The plan is made again from a fresh read of the process table and must match
    /// what the first click fixed; a force step reaches only the processes of the first request and
    /// is re-checked the same way (no agent started inside the app meanwhile).
    func stop(_ group: RigCore.Group, force: Bool) {
        lastError = nil
        if force {
            guard let request = stopRequested[group.id], request.canForce else { return }
            Task.detached(priority: .userInitiated) {
                let fresh = SystemProbe.sample(previous: nil, rescanDetails: true, readDocker: false).processes
                let safe = !StopPlanner.endsAgent(request.action, processes: fresh)
                let targets = request.targets.filter { t in
                    guard let p = fresh[t.identity.pid] else { return false }
                    return p.identity == t.identity && p.path == t.path && !StopPlanner.isAgent(p)
                }
                await MainActor.run { AppModel.shared.forceDispatch(group: group, targets: safe ? targets : nil) }
            }
            return
        }
        guard let pend = pending.removeValue(forKey: group.id) else { return }
        stopRequested[group.id] = StopRequest(date: Date(), action: pend.action, targets: [], canForce: false)
        Task.detached(priority: .userInitiated) {
            let fresh = SystemProbe.sample(previous: nil, rescanDetails: true, readDocker: false)
            let valid = StopPlanner.plan(for: group, processes: fresh.processes) == pend.action
                && StopPlanner.stillValid(pend.action, group: group, processes: fresh.processes)
            await MainActor.run { AppModel.shared.dispatch(pend, group: group, valid: valid) }
        }
    }

    private func forceDispatch(group: RigCore.Group, targets: [Target]?) {
        guard let targets else {
            lastError = "Did not force-stop \(group.title): an agent session now runs inside it"
            return
        }
        for target in targets {
            if case .refused(let why) = ProcessSignaller.send(SIGKILL, to: target.identity, path: target.path) {
                lastError = "Could not force-stop \(group.title): \(why)"
            }
        }
        stopRequested[group.id]?.date = Date()
        refreshSoon()
    }

    private func dispatch(_ pend: PendingStop, group: RigCore.Group, valid: Bool) {
        guard valid, let now = currentTargets(pend.action), Self.sameTargets(now, pend.targets) else {
            stopRequested[group.id] = nil
            lastError = "Did not stop \(group.title): it changed since you clicked (check the row again)"
            return
        }
        var reached: [Target] = []
        switch pend.action {
        case .terminate:
            for t in pend.targets {
                switch ProcessSignaller.send(SIGTERM, to: t.identity, path: t.path) {
                case .sent: reached.append(t)
                case .gone: break
                case .refused(let why): lastError = "Could not stop \(group.title): \(why)"
                }
            }
        case .quitApp, .quitDockerDesktop:
            for t in pend.targets {
                guard ProcessSignaller.isAlive(t.identity, path: t.path),
                      let app = NSRunningApplication(processIdentifier: t.identity.pid) else { continue }
                if app.terminate() { reached.append(t) }
            }
            if reached.isEmpty { lastError = "\(group.title) did not accept the quit request" }
        case .shutdownSimulator(let udid):
            runSimctl(["shutdown", udid], title: group.title, thenQuitSimulatorApp: false)
        case .shutdownAllSimulators:
            runSimctl(["shutdown", "all"], title: group.title, thenQuitSimulatorApp: true)
        }
        stopRequested[group.id] = StopRequest(date: Date(), action: pend.action, targets: reached,
                                              canForce: pend.action.canForce(group))
        refreshSoon()
    }

    private func refreshSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { AppModel.shared.refreshInBackground() }
    }

    private func runSimctl(_ args: [String], title: String, thenQuitSimulatorApp: Bool) {
        Task.detached(priority: .userInitiated) {
            let result = CommandRunner.run("/usr/bin/xcrun", ["simctl"] + args)
            await MainActor.run {
                guard result.status == 0 else {
                    AppModel.shared.lastError = "Could not stop \(title): \(result.error ?? "simctl failed")"
                    return
                }
                if thenQuitSimulatorApp {
                    for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.iphonesimulator") {
                        app.terminate()
                    }
                }
            }
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    func openSamplesFolder() {
        try? FileManager.default.createDirectory(at: log.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(log.folder)
    }
}

enum Notifier {
    /// Notifications need a real app bundle; a bare binary (swift run) skips them.
    static var available: Bool { Bundle.main.bundleIdentifier != nil }

    static func requestPermission() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: "rigbar-memory-\(Int(Date().timeIntervalSince1970))",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

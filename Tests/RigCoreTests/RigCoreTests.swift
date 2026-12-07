import XCTest
@testable import RigCore

private let t0: Double = 1_796_000_000
private let gb: UInt64 = 1 << 30
private let mb: UInt64 = 1 << 20
private let claudePath = "/Users/u/.local/share/claude/versions/2.1.334"

private func proc(_ pid: Int32, _ ppid: Int32, _ name: String, path: String? = nil, args: [String] = [],
                  mem: UInt64? = 10 << 20, start: Double = t0, ports: [UInt16] = [], cwd: String? = nil,
                  responsible: Int32? = nil, sandboxed: Bool? = nil) -> ProcessSample {
    ProcessSample(pid: pid, ppid: ppid, startTime: start, name: String(name.prefix(16)), path: path ?? "/usr/bin/\(name)",
                  args: args, footprint: mem, cpuNanos: 0, cwd: cwd, listeningPorts: ports, responsiblePid: responsible,
                  sandboxed: sandboxed)
}

private func sample(_ list: [ProcessSample], at time: Double = t0 + 3600) -> SystemSample {
    let memory = MemoryStatus(physical: 36 * gb, used: 20 * gb, compressed: 2 * gb, swapTotal: 4 * gb, swapUsed: 1 * gb,
                              pressure: .normal)
    return SystemSample(time: Date(timeIntervalSince1970: time), memory: memory,
                        processes: Dictionary(uniqueKeysWithValues: list.map { ($0.pid, $0) }))
}

private func sessionRecord(_ pid: Int32, id: String, status: String, start: Double = t0, cwd: String = "/Users/u/Shop",
                    entry: String = "cli", dir: String = "/Users/u/.claude-work") -> SessionRecord {
    SessionRecord(pid: pid, sessionId: id, cwd: cwd, kind: "interactive", entrypoint: entry, name: "chat-\(pid)",
                  status: status, statusUpdatedAt: (t0 + 1800) * 1000, startedAt: start * 1000, version: "2.1.334",
                  configDir: dir)
}

/// Ghostty → zsh → Claude session 100 → bash → emulator 200 (+ child 201); session also runs Codex 300 →
/// node server 301 on :3030. Docker's VM 500 is held responsible by Docker's backend 400.
private func world() -> [ProcessSample] {
    [
        proc(683, 1, "ghostty", path: "/Applications/Ghostty.app/Contents/MacOS/ghostty", mem: 400 * mb),
        proc(90, 683, "zsh", path: "/bin/zsh"),
        proc(100, 90, "claude", path: claudePath, args: ["claude", "--dangerously-skip-permissions", "--resume", "abc"],
             mem: 500 * mb, cwd: "/Users/u/Shop", sandboxed: true),
        proc(110, 100, "bash", path: "/bin/bash"),
        proc(200, 110, "qemu-system-aarch64-headless", path: "/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
             args: ["qemu", "-avd", "Pixel_7", "-token", "SECRET_TOKEN_123"], mem: 2 * gb, start: t0 + 60),
        proc(201, 200, "crashpad", path: "/sdk/emulator/crashpad_handler", mem: 5 * mb, start: t0 + 61),
        proc(300, 110, "codex", path: "/opt/homebrew/bin/codex", mem: 200 * mb),
        proc(301, 300, "node", path: "/opt/homebrew/bin/node",
             args: ["node", "/w/node_modules/vite/bin/vite.js", "--port", "3030", "--key=SECRET_TOKEN_123"],
             mem: 300 * mb, ports: [3030]),
        proc(400, 1, "com.docker.backend", path: "/Applications/Docker.app/Contents/MacOS/com.docker.backend", mem: 300 * mb),
        proc(500, 1, "com.apple.Virtualization.VirtualMachine",
             path: "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine",
             mem: 8 * gb, responsible: 400),
        proc(600, 1, "Google Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", mem: 1 * gb),
        proc(601, 600, "Google Chrome Helper",
             path: "/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Google Chrome Helper", mem: 500 * mb),
        proc(700, 1, "rapportd", path: "/usr/libexec/rapportd", mem: 14 * mb, ports: [54061]),
    ]
}

final class ParsingTests: XCTestCase {
    func testProcArgsSkipsPathAndPaddingAndIgnoresEnvironment() {
        var bytes: [UInt8] = withUnsafeBytes(of: Int32(2)) { Array($0) }
        bytes += Array("/usr/bin/node".utf8) + [0, 0, 0]
        bytes += Array("node".utf8) + [0] + Array("server.js".utf8) + [0]
        bytes += Array("API_KEY=secret".utf8) + [0]
        XCTAssertEqual(SystemProbe.parseProcArgs(bytes), ["node", "server.js"])
        XCTAssertEqual(SystemProbe.parseProcArgs([1, 2]), [])
    }

    func testClaudeIsRecognizedByPathNotByName() {
        XCTAssertTrue(SessionRecords.looksLikeClaude(proc(1, 0, "2.1.334", path: claudePath, args: ["claude"])))
        // The native binary running a bundled tool is not a session.
        XCTAssertFalse(SessionRecords.looksLikeClaude(proc(1, 0, "ugrep", path: claudePath, args: ["ugrep", "-r"])))
        XCTAssertTrue(SessionRecords.looksLikeClaude(proc(1, 0, "claude",
            path: "/Users/u/Library/Application Support/Claude/claude-code/2.1.334/abc/claude.app/Contents/MacOS/claude")))
        XCTAssertFalse(SessionRecords.looksLikeClaude(proc(1, 0, "Claude", path: "/Applications/Claude.app/Contents/MacOS/Claude")))
    }

    func testStatusMapping() {
        XCTAssertEqual(HolderState(claudeStatus: "busy"), .working)
        XCTAssertEqual(HolderState(claudeStatus: "shell"), .ownJob)
        XCTAssertEqual(HolderState(claudeStatus: "idle"), .waitingForYou)
        XCTAssertEqual(HolderState(claudeStatus: "compacting"), .unknown)
        XCTAssertEqual(HolderState(claudeStatus: nil), .unknown)
    }

    func testRecognizers() {
        XCTAssertEqual(Recognizers.avdName(["emulator", "@Pixel_9"]), "Pixel_9")
        XCTAssertEqual(Recognizers.sanitizedLabel("a;rm -rf /$(x)"), "arm -rf x")
        XCTAssertEqual(Recognizers.serverProgram(proc(1, 0, "node", path: "/bin/node", args: ["node", "/x/node_modules/vite/bin/vite.js"])),
                       "node vite")
        XCTAssertEqual(Recognizers.serverProgram(proc(1, 0, "python3", path: "/bin/python3", args: ["python3", "manage.py", "runserver"])),
                       "python3 manage.py")
        XCTAssertEqual(Recognizers.kind(of: proc(1, 0, "java", path: "/jdk/bin/java", args: ["java", "-cp", "gradle-daemon-main-9.4.1.jar"])),
                       .buildDaemon(name: "Gradle"))
        XCTAssertNil(Recognizers.kind(of: proc(1, 0, "rapportd", path: "/usr/libexec/rapportd", ports: [54061])))
        XCTAssertEqual(Recognizers.simulatorUDID(["launchd_sim", "/U/Library/Developer/CoreSimulator/Devices/4f2a1b3c-1111-2222-3333-444455556666/data/launchd.plist"]),
                       "4F2A1B3C-1111-2222-3333-444455556666")
        XCTAssertEqual(Recognizers.outermostAppBundle("/Applications/A B.app/Contents/Frameworks/H.app/Contents/MacOS/H"), "/Applications/A B.app")
    }
}

final class SessionRecordTests: XCTestCase {
    func testLiveDropsStaleAndReusedPids() {
        let procs = sample(world()).processes
        let good = sessionRecord(100, id: "abc", status: "idle")
        let crashed = sessionRecord(999, id: "dead", status: "busy")                     // pid gone
        let reused = sessionRecord(100, id: "old", status: "busy", start: t0 - 86400)   // same pid, other process
        let notClaude = sessionRecord(110, id: "bash", status: "busy")                  // pid alive but not Claude
        let live = SessionRecords.live([good, crashed, reused, notClaude], processes: procs)
        XCTAssertEqual(live.map(\.sessionId), ["abc"])
    }

    func testLoaderReadsOnlyPidNamedJsonFilesAndKeepsConfigDir() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rigbar-\(UUID().uuidString)")
        let dir = home.appendingPathComponent(".claude-work/sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try #"{"pid":100,"sessionId":"abc","status":"idle","peerToken":"x","unknownField":[1]}"#
            .write(to: dir.appendingPathComponent("100.json"), atomically: true, encoding: .utf8)
        try "not json".write(to: dir.appendingPathComponent("101.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: dir.appendingPathComponent("notes.json"), atomically: true, encoding: .utf8)
        let dirs = SessionRecords.configDirs(home: home)
        XCTAssertEqual(dirs.map(\.lastPathComponent), [".claude-work"])
        let records = SessionRecords.load(configDirs: dirs)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.configDir, home.appendingPathComponent(".claude-work").path)
        XCTAssertEqual(records.first?.state, .waitingForYou)
    }

    func testResumeCommandDefaultsNeedNoWrapper() {
        let plain = proc(100, 90, "claude", path: claudePath, args: ["claude"], sandboxed: false)
        var r = sessionRecord(100, id: "abc-123", status: "idle", cwd: "/Users/u/My Project's")
        r.configDir = "/Users/u/.claude"
        XCTAssertEqual(ResumeCommand.build(record: r, process: plain, home: "/Users/u"),
                       #"cd '/Users/u/My Project'\''s' && claude --resume abc-123"#)
        // Any other config dir is named explicitly, so plain `claude` finds the session.
        r.configDir = "/Users/u/.claude-work"
        XCTAssertEqual(ResumeCommand.build(record: r, process: plain, home: "/Users/u"),
                       #"cd '/Users/u/My Project'\''s' && CLAUDE_CONFIG_DIR=/Users/u/.claude-work claude --resume abc-123"#)
        XCTAssertEqual(ResumeCommand.launcher(configDir: "/Users/u/.claude-my x;y", sandboxed: false, skipsPermissions: false, home: "/Users/u"),
                       "CLAUDE_CONFIG_DIR='/Users/u/.claude-my x;y' claude")
        XCTAssertEqual(ResumeCommand.launcher(configDir: "/opt/claude", sandboxed: false, skipsPermissions: true, home: "/Users/u"),
                       "CLAUDE_CONFIG_DIR=/opt/claude claude")
        // A permission-skipping session resumes with plain `claude`: the flag is never added back.
        XCTAssertEqual(ResumeCommand.launcher(configDir: "/Users/u/.claude", sandboxed: false, skipsPermissions: true, home: "/Users/u"),
                       "claude")
        // Sandboxed, or sandbox unknown, with no launcher configured: no command rather than one that drops the sandbox.
        XCTAssertNil(ResumeCommand.launcher(configDir: "/Users/u/.claude", sandboxed: true, skipsPermissions: false, home: "/Users/u"))
        XCTAssertNil(ResumeCommand.launcher(configDir: "/Users/u/.claude-work", sandboxed: true, skipsPermissions: true, home: "/Users/u"))
        XCTAssertNil(ResumeCommand.launcher(configDir: "/Users/u/.claude", sandboxed: nil, skipsPermissions: false, home: "/Users/u"))
        r.sessionId = "abc; rm -rf ~"
        XCTAssertNil(ResumeCommand.build(record: r, process: plain))
        let desktop = sessionRecord(100, id: "abc", status: "idle", entry: "claude-desktop")
        XCTAssertNil(ResumeCommand.build(record: desktop, process: plain))
    }

    func testResumeCommandFromTemplatesAndOverrides() {
        let templates = ["plain": "claude{profile}", "sandboxed": "safe-claude{profile}", "sandboxed-skip": "safe-claude-yolo{profile}"]
        func launcher(_ dir: String, _ sandboxed: Bool, _ skip: Bool, templates: [String: String] = templates,
                      overrides: [String: String] = [:]) -> String? {
            ResumeCommand.launcher(configDir: dir, sandboxed: sandboxed, skipsPermissions: skip, home: "/Users/u",
                                   overrides: overrides, templates: templates)
        }
        XCTAssertEqual(launcher("/Users/u/.claude-work", true, true), "safe-claude-yolo-work")
        XCTAssertEqual(launcher("/Users/u/.claude-work", true, false), "safe-claude-work")
        XCTAssertEqual(launcher("/Users/u/.claude", true, false), "safe-claude")
        XCTAssertEqual(launcher("/Users/u/.claude-work", false, false), "claude-work")
        XCTAssertEqual(launcher("/Users/u/.claude", false, true), "claude")
        // No "-skip" template: the same kind without it, so the resumed session asks again.
        XCTAssertEqual(launcher("/Users/u/.claude-work", true, true, templates: ["sandboxed": "safe-claude{profile}"]), "safe-claude-work")
        // A template that would not make one plain command word falls back to the defaults.
        XCTAssertEqual(launcher("/Users/u/.claude-my x", false, false), "CLAUDE_CONFIG_DIR='/Users/u/.claude-my x' claude")
        XCTAssertNil(launcher("/Users/u/.claude-my x", true, true))
        // An exact override wins; an unsafe one is ignored.
        XCTAssertEqual(launcher("/Users/u/.claude-my x", true, true, overrides: [".claude-my x|sandboxed|skip": "safe-claude-yolo-x"]),
                       "safe-claude-yolo-x")
        XCTAssertEqual(launcher("/Users/u/.claude", true, false, overrides: [".claude|sandboxed|ask": "bad name; rm"]), "safe-claude")
        XCTAssertEqual(launcher("/Users/u/.claude", false, false, templates: [:], overrides: [".claude|plain|ask": "my-claude"]),
                       "my-claude")

        let p = proc(100, 90, "claude", path: claudePath, args: ["claude", "--dangerously-skip-permissions"], sandboxed: true)
        let r = sessionRecord(100, id: "abc-123", status: "idle", cwd: "/Users/u/My Project's")
        XCTAssertEqual(ResumeCommand.build(record: r, process: p, home: "/Users/u", templates: templates),
                       #"cd '/Users/u/My Project'\''s' && safe-claude-yolo-work --resume abc-123"#)
    }

    func testConfigDirsIncludeEnvironmentAndExtraOnce() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rigbar-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        for dir in [".claude/sessions", ".claude-a/sessions", "elsewhere/sessions", "no-sessions"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        let dirs = SessionRecords.configDirs(home: home,
                                             extra: [home.appendingPathComponent("elsewhere").path, home.appendingPathComponent("no-sessions").path],
                                             environment: ["CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude").path])
        XCTAssertEqual(dirs.map(\.lastPathComponent), [".claude", ".claude-a", "elsewhere"])
    }

}

final class SnapshotBuilderTests: XCTestCase {
    func build(_ procs: [ProcessSample], records: [SessionRecord], book: inout OwnerBook) -> Snapshot {
        SnapshotBuilder().build(sample: sample(procs), records: records, previous: nil, ownerBook: &book)
    }

    func testResourcesGetTheirSessionAsOwner() {
        var book = OwnerBook()
        let snap = build(world(), records: [sessionRecord(100, id: "abc", status: "idle")], book: &book)

        let emulator = snap.resources.first { $0.id.hasPrefix("android:Pixel_7") }
        XCTAssertEqual(emulator?.title, "Android emulator")
        XCTAssertEqual(emulator?.detail, "Pixel_7")
        XCTAssertEqual(emulator?.processCount, 2)
        XCTAssertEqual(emulator?.owner?.sessionId, "abc")
        XCTAssertEqual(emulator?.owner?.state, .waitingForYou)
        XCTAssertEqual(emulator?.owner?.viaCodex, false)

        let server = snap.resources.first { $0.title == "Server :3030" }
        XCTAssertEqual(server?.detail, "node vite")
        XCTAssertEqual(server?.owner?.sessionId, "abc")
        XCTAssertEqual(server?.owner?.viaCodex, true)

        let docker = snap.resources.first { $0.id == "docker-desktop" }
        XCTAssertEqual(docker?.footprint, 8 * gb + 300 * mb, "the VM joins Docker through its responsible process")
        XCTAssertNil(docker?.owner)

        let session = snap.sessions.first
        XCTAssertEqual(snap.sessions.count, 1, "Codex inside a Claude session is part of that session")
        XCTAssertEqual(session?.session?.codexChildren, 1)
        XCTAssertEqual(Set(snap.resources.map(\.title)).contains("Server :54061"), false, "system daemons are not servers")
        XCTAssertEqual(snap.apps.map(\.title), ["Google Chrome", "Ghostty"])
    }

    func testEveryProcessIsCountedExactlyOnce() {
        var book = OwnerBook()
        var builder = SnapshotBuilder()
        builder.appThreshold = 0
        builder.otherThreshold = 0
        let procs = world()
        let snap = builder.build(sample: sample(procs), records: [sessionRecord(100, id: "abc", status: "busy")], previous: nil,
                                 ownerBook: &book)
        XCTAssertEqual(snap.allGroups.reduce(0) { $0 + $1.processCount }, procs.count)
        XCTAssertEqual(snap.allGroups.reduce(UInt64(0)) { $0 + $1.footprint }, procs.reduce(UInt64(0)) { $0 + ($1.footprint ?? 0) })
    }

    func testOwnershipSurvivesReparentingAndShowsTheSessionEnded() {
        var book = OwnerBook()
        _ = build(world(), records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        // The session exits; its emulator is re-parented to launchd.
        var later = world().filter { ![90, 100, 110, 300, 301].contains($0.pid) }
        later = later.map { p in var q = p; if q.pid == 200 { q.ppid = 1 }; return q }
        let snap = build(later, records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        let emulator = snap.resources.first { $0.id.hasPrefix("android:") }
        XCTAssertEqual(emulator?.owner?.sessionId, "abc")
        XCTAssertEqual(emulator?.owner?.state, .gone)
        XCTAssertEqual(emulator?.owner?.remembered, true)
        XCTAssertEqual(Format.ownerLine(emulator?.owner, now: snap.time), "started by chat-100, which has ended [seen earlier]")
    }

    func testPidReuseDoesNotInheritOwnership() {
        var book = OwnerBook()
        _ = build(world(), records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        // A different emulator later gets pid 200 (different start time) with no session above it.
        let reused = proc(200, 1, "qemu-system-aarch64", path: "/sdk/emulator/qemu/qemu-system-aarch64",
                          args: ["qemu", "-avd", "Other"], mem: gb, start: t0 + 5000)
        let snap = build([reused], records: [], book: &book)
        XCTAssertNil(snap.resources.first?.owner)
    }

    func testLiveClaudeWithoutRecordIsUnknownNotGone() {
        var book = OwnerBook()
        let snap = build(world(), records: [], book: &book)
        XCTAssertEqual(snap.sessions.first?.session?.state, .unknown)
        let owner = snap.resources.first { $0.id.hasPrefix("android:") }?.owner
        XCTAssertEqual(owner?.label, "Claude in Shop")
        XCTAssertEqual(owner?.state, .unknown)
        XCTAssertFalse(snap.notes.isEmpty)
    }

    func testSimulatorDeviceGroupsItsProcesses() {
        var book = OwnerBook()
        let udid = "4F2A1B3C-1111-2222-3333-444455556666"
        let procs = [
            proc(10, 1, "launchd_sim", path: "/Library/Developer/CoreSimulator/Volumes/iOS/RuntimeRoot/sbin/launchd_sim",
                 args: ["launchd_sim", "/U/Library/Developer/CoreSimulator/Devices/\(udid)/data/var/run/launchd_bootstrap.plist"],
                 mem: 100 * mb),
            proc(11, 10, "SpringBoard", path: "/Library/Developer/CoreSimulator/Volumes/iOS/RuntimeRoot/System/SpringBoard", mem: 900 * mb),
            proc(20, 1, "SimMetalHost",
                 path: "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/SimMetalHost.xpc/Contents/MacOS/SimMetalHost",
                 mem: 300 * mb, start: t0 - 86400),   // not started with this device: stays with the service
        ]
        let snap = SnapshotBuilder().build(sample: sample(procs), records: [], previous: nil, ownerBook: &book,
                                           simulatorNames: [udid: "iPhone 18 Pro"])
        let device = snap.resources.first { $0.title == "iOS simulator" }
        XCTAssertEqual(device?.detail, "iPhone 18 Pro")
        XCTAssertEqual(device?.footprint, 1000 * mb)
        XCTAssertEqual(snap.resources.first { $0.title == "iOS Simulator service" }?.footprint, 300 * mb)
    }

    func testNoCommandLineReachesJsonOrLog() throws {
        var book = OwnerBook()
        let snap = build(world(), records: [sessionRecord(100, id: "abc", status: "idle")], book: &book)
        let json = String(decoding: try JSONEncoder().encode(snap), as: UTF8.self)
        let line = String(decoding: try JSONEncoder().encode(SampleLine(snapshot: snap, collectSeconds: 0.02)), as: UTF8.self)
        for text in [json, line] {
            XCTAssertFalse(text.contains("SECRET_TOKEN"))
            XCTAssertFalse(text.contains("--dangerously"))
        }
        XCTAssertFalse(line.contains("chat-100"), "session names (conversation titles) stay out of the log")
        XCTAssertTrue(line.contains("\"session\":\"abc\""))
    }

    func testServerLabelNeverRepeatsFreeFormArguments() {
        let script = proc(1, 0, "node", args: ["node", "/tmp/SECRET_TOKEN_123.js", "--port", "8080"], ports: [8080])
        let module = proc(2, 0, "python3", args: ["python3", "-m", "SECRET_TOKEN_123", "serve"], ports: [8081])
        let django = proc(3, 0, "python3", args: ["python3", "/w/manage.py", "runserver", "SECRET_TOKEN_123"], ports: [8000])
        XCTAssertEqual(Recognizers.serverProgram(script), "node")
        XCTAssertEqual(Recognizers.serverProgram(module), "python3")
        XCTAssertEqual(Recognizers.serverProgram(django), "python3 manage.py")
    }

    func testDockerClientStartedByASessionStaysWithTheSession() {
        var book = OwnerBook()
        let client = proc(800, 110, "docker", path: "/Applications/Docker.app/Contents/Resources/bin/docker", mem: 50 * mb)
        let snap = build(world() + [client], records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        let docker = snap.resources.first { $0.id == "docker-desktop" }
        XCTAssertEqual(docker?.footprint, 8 * gb + 300 * mb)
        XCTAssertNil(docker?.owner, "Docker Desktop belongs to no session")
        XCTAssertEqual(snap.sessions.first?.processCount, 4, "claude, bash, codex and the docker client")
    }

    func testMissingRecordWhileTheSessionStillRunsIsUnknownNotEnded() {
        var book = OwnerBook()
        _ = build(world(), records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        // The emulator is re-parented, the session process still runs, but its record cannot be read.
        let later = world().map { p in var q = p; if q.pid == 200 { q.ppid = 1 }; return q }
        let snap = build(later, records: [], book: &book)
        let emulator = snap.resources.first { $0.id.hasPrefix("android:") }
        XCTAssertEqual(emulator?.owner?.label, "chat-100")
        XCTAssertEqual(emulator?.owner?.state, .unknown)
    }

    func testResumedSessionIsNotEnded() {
        var book = OwnerBook()
        _ = build(world(), records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        // The session exits, then `--resume abc` brings it back under a new pid.
        var later = world().filter { ![100, 110, 300, 301].contains($0.pid) }
        later = later.map { p in var q = p; if q.pid == 200 { q.ppid = 1 }; return q }
        later.append(proc(150, 90, "claude", path: claudePath, args: ["claude", "--resume", "abc"], start: t0 + 3000))
        let snap = build(later, records: [sessionRecord(150, id: "abc", status: "idle", start: t0 + 3000)], book: &book)
        let emulator = snap.resources.first { $0.id.hasPrefix("android:") }
        XCTAssertEqual(emulator?.owner?.state, .waitingForYou)
        XCTAssertEqual(emulator?.owner?.remembered, true)
    }

    func testUnreadableRecordDoesNotEraseTheSessionAResumeBringsBack() {
        var book = OwnerBook()
        _ = build(world(), records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        _ = build(world(), records: [], book: &book)          // record unreadable once, ancestry intact
        var later = world().filter { ![100, 110, 300, 301].contains($0.pid) }
        later = later.map { p in var q = p; if q.pid == 200 { q.ppid = 1 }; return q }
        later.append(proc(150, 90, "claude", path: claudePath, args: ["claude", "--resume", "abc"], start: t0 + 3000))
        let snap = build(later, records: [sessionRecord(150, id: "abc", status: "idle", start: t0 + 3000)], book: &book)
        let emulator = snap.resources.first { $0.id.hasPrefix("android:") }
        XCTAssertEqual(emulator?.owner?.sessionId, "abc")
        XCTAssertEqual(emulator?.owner?.state, .waitingForYou)
    }

    func testOwnershipPassesDownADetachedShell() {
        var book = OwnerBook()
        let shell = proc(110, 100, "bash", path: "/bin/bash")   // same identity as in world()
        _ = build(world(), records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        // The session exits; the detached shell starts a server, then exits too.
        let server = proc(250, 110, "node", path: "/opt/homebrew/bin/node", args: ["node", "vite"], start: t0 + 4000, ports: [5173])
        var orphanShell = shell
        orphanShell.ppid = 1
        _ = build([orphanShell, server], records: [], book: &book)
        var orphanServer = server
        orphanServer.ppid = 1
        let snap = build([orphanServer], records: [], book: &book)
        XCTAssertEqual(snap.resources.first?.owner?.sessionId, "abc")
        XCTAssertEqual(snap.resources.first?.owner?.state, .gone)
    }

    func testCodexAloneOwnsWhatItStarts() {
        var book = OwnerBook()
        let procs = [
            proc(300, 1, "codex", path: "/opt/homebrew/bin/codex", cwd: "/Users/u/shop"),
            proc(301, 300, "node", path: "/opt/homebrew/bin/node", args: ["node", "vite"], ports: [5173]),
        ]
        let snap = build(procs, records: [], book: &book)
        let server = snap.resources.first
        XCTAssertEqual(server?.owner?.label, "Codex in shop")
        XCTAssertEqual(server?.owner?.viaCodex, true)
        XCTAssertEqual(snap.sessions.first?.title, "Codex in shop")
    }

    func testParentStartedAfterItsChildIsAReusedPid() {
        let procs = [proc(40, 1, "zsh", start: t0 + 100), proc(50, 40, "node", start: t0)]
        let tree = ProcessTree(Dictionary(uniqueKeysWithValues: procs.map { ($0.pid, $0) }))
        XCTAssertEqual(tree.ancestors(of: 50), [])
    }

    func testSmallAppsStillAddUp() {
        var book = OwnerBook()
        let procs = world() + [proc(900, 1, "Notes", path: "/System/Applications/Notes.app/Contents/MacOS/Notes", mem: 50 * mb)]
        let snap = build(procs, records: [sessionRecord(100, id: "abc", status: "busy")], book: &book)
        XCTAssertFalse(snap.apps.contains { $0.title == "Notes" })
        XCTAssertEqual(snap.allGroups.reduce(UInt64(0)) { $0 + $1.footprint }, procs.reduce(UInt64(0)) { $0 + ($1.footprint ?? 0) })
    }
}

final class AlertTests: XCTestCase {
    func testWarnMustLastAMinuteCriticalIsImmediateAndNoRepeatsWhileTight() {
        var policy = MemoryAlertPolicy()
        let start = Date(timeIntervalSince1970: t0)
        XCTAssertFalse(policy.update(pressure: .warn, now: start))
        XCTAssertFalse(policy.update(pressure: .warn, now: start + 30))
        XCTAssertTrue(policy.update(pressure: .warn, now: start + 61))
        XCTAssertFalse(policy.update(pressure: .critical, now: start + 120), "still the same tight spell")
        // Normal for five minutes re-arms, but the hourly gap still holds.
        XCTAssertFalse(policy.update(pressure: .normal, now: start + 200))
        XCTAssertFalse(policy.update(pressure: .normal, now: start + 520))
        XCTAssertFalse(policy.update(pressure: .critical, now: start + 600))
        XCTAssertTrue(policy.update(pressure: .critical, now: start + 3700))
    }

    func testMessageListsTheBiggestThingsOfAnyKind() {
        var book = OwnerBook()
        let procs = world()
        var snap = SnapshotBuilder().build(sample: sample(procs), records: [sessionRecord(100, id: "abc", status: "busy")],
                                           previous: nil, ownerBook: &book)
        snap.memory.pressure = .critical
        let message = MemoryAlertPolicy.message(for: snap)
        XCTAssertEqual(message.title, "Memory is tight (critical), swap 1.0 GB")
        XCTAssertEqual(message.body, "Biggest: Docker Desktop 8.3 GB, Android emulator 2.0 GB (working), Google Chrome 1.5 GB")
    }

    func testNoReadingNeitherWarnsNorCountsAsCalm() {
        var policy = MemoryAlertPolicy()
        let start = Date(timeIntervalSince1970: t0)
        XCTAssertFalse(policy.update(pressure: .unknown, now: start))
        XCTAssertFalse(policy.update(pressure: .warn, now: start + 1))
        XCTAssertTrue(policy.update(pressure: .warn, now: start + 62))
        // Calm is interrupted by a missing reading, so five calm minutes never pass: no re-arm.
        XCTAssertFalse(policy.update(pressure: .normal, now: start + 100))
        XCTAssertFalse(policy.update(pressure: .unknown, now: start + 300))
        XCTAssertFalse(policy.update(pressure: .normal, now: start + 450))
        XCTAssertFalse(policy.update(pressure: .critical, now: start + 3700))
    }

    func testMemoryReadingsTheKernelRefusedSayUnavailable() throws {
        var book = OwnerBook()
        var s = sample(world())
        s.memory = MemoryStatus(physical: 36 * gb, used: nil, compressed: nil, swapTotal: nil, swapUsed: nil, pressure: .critical)
        let snap = SnapshotBuilder().build(sample: s, records: [], previous: nil, ownerBook: &book)
        XCTAssertTrue(Format.report(snap).hasPrefix("Memory: unavailable used of 36 GB, unavailable compressed, swap unavailable used"))
        XCTAssertEqual(MemoryAlertPolicy.message(for: snap).title, "Memory is tight (critical)")
        let line = SampleLine(snapshot: snap, collectSeconds: 0)
        XCTAssertNil(line.usedMB)
        XCTAssertNil(line.swapMB)
    }
}

final class FormatTests: XCTestCase {
    func testBytesAndDurations() {
        XCTAssertEqual(Format.bytes(1_717_986_918), "1.6 GB")
        XCTAssertEqual(Format.bytes(12 * gb), "12 GB")
        XCTAssertEqual(Format.bytes(420 * mb), "420 MB")
        XCTAssertEqual(Format.duration(45), "45 s")
        XCTAssertEqual(Format.duration(3 * 3600), "3 h")
        XCTAssertEqual(Format.duration(5 * 86400), "5 d")
    }

    func testSampleLogAppendsAndPrunes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rigbar-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var log = SampleLog(folder: folder)
        log.keepDays = 30
        var book = OwnerBook()
        let snap = SnapshotBuilder().build(sample: sample(world()), records: [], previous: nil, ownerBook: &book)
        let now = Date(timeIntervalSince1970: t0)
        try log.append(SampleLine(snapshot: snap, collectSeconds: 0.01), now: now)
        try log.append(SampleLine(snapshot: snap, collectSeconds: 0.01), now: now)
        try "old".write(to: folder.appendingPathComponent("2020-01-01.jsonl"), atomically: true, encoding: .utf8)
        log.prune(now: now)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.count, 1)
        let text = try String(contentsOf: folder.appendingPathComponent(files[0]), encoding: .utf8)
        XCTAssertEqual(text.split(separator: "\n").count, 2)
    }
}

final class ConfigTests: XCTestCase {
    func testConfigKeepsOnlyPlainLauncherNames() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rigbar-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try #"{"resumeLaunchers":{"a|sandboxed|skip":"safe-claude-yolo-x","b|plain|ask":"x; rm -rf ~"}}"#
            .write(to: url, atomically: true, encoding: .utf8)
        let (config, problem) = RigConfig.load(from: url)
        XCTAssertEqual(config.resumeLaunchers, ["a|sandboxed|skip": "safe-claude-yolo-x"])
        XCTAssertNotNil(problem)
        XCTAssertNil(RigConfig.load(from: url.appendingPathExtension("missing")).problem)
    }

    func testConfigReadsEachKeyOnItsOwn() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rigbar-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try #"""
        {"resumeTemplates": {"sandboxed": "safe-claude{profile}", "plain": "x; rm{profile}", "other": "y"},
         "claudeConfigDirs": ["~/work/claude", "relative/dir"],
         "dockerSocket": "unix://~/.colima/default/docker.sock",
         "unknownKey": 1}
        """#.write(to: url, atomically: true, encoding: .utf8)
        let (config, problem) = RigConfig.load(from: url, home: "/Users/u")
        XCTAssertEqual(config.resumeTemplates, ["sandboxed": "safe-claude{profile}"])
        XCTAssertEqual(config.claudeConfigDirs, ["/Users/u/work/claude"])
        XCTAssertEqual(config.dockerSocket, "/Users/u/.colima/default/docker.sock")
        XCTAssertEqual(config.resumeLaunchers, [:])
        XCTAssertTrue(problem?.contains("unknownKey") == true)

        try #"{"resumeLaunchers": {"a|plain|ask": "my-claude"}}"#.write(to: url, atomically: true, encoding: .utf8)
        let old = RigConfig.load(from: url, home: "/Users/u")
        XCTAssertEqual(old.config, RigConfig(resumeLaunchers: ["a|plain|ask": "my-claude"]))
        XCTAssertNil(old.problem)

        try "not json".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(RigConfig.load(from: url).config, RigConfig())
    }

    func testDockerSocketCandidates() {
        XCTAssertEqual(DockerProbe.candidateSockets(home: "/Users/u", configured: "/x/docker.sock",
                                                    environment: ["DOCKER_HOST": "unix:///y.sock"]), ["/x/docker.sock"])
        XCTAssertEqual(DockerProbe.candidateSockets(home: "/Users/u", environment: ["DOCKER_HOST": "unix:///Users/u/.orbstack/run/docker.sock"]),
                       ["/Users/u/.docker/run/docker.sock", "/Users/u/.orbstack/run/docker.sock", "/var/run/docker.sock"])
        // A TCP DOCKER_HOST is not a local socket; the same path twice is asked once.
        XCTAssertEqual(DockerProbe.candidateSockets(home: "/Users/u", environment: ["DOCKER_HOST": "tcp://10.0.0.1:2375"]),
                       ["/Users/u/.docker/run/docker.sock", "/var/run/docker.sock"])
        XCTAssertEqual(DockerProbe.candidateSockets(home: "/Users/u", environment: ["DOCKER_HOST": "unix:///var/run/docker.sock"]),
                       ["/Users/u/.docker/run/docker.sock", "/var/run/docker.sock"])
    }
}

final class ActivityAndSortTests: XCTestCase {
    private func snapshot(_ procs: [ProcessSample], previous: [ProcessSample]?, at time: Double,
                          records: [SessionRecord] = []) -> Snapshot {
        var book = OwnerBook()
        let prev = previous.map { sample($0, at: time - 10) }
        return SnapshotBuilder().build(sample: sample(procs, at: time), records: records, previous: prev, ownerBook: &book)
    }

    private func cpu(_ p: ProcessSample, seconds: Double) -> ProcessSample {
        var q = p
        q.cpuNanos = UInt64(seconds * 1e9)
        return q
    }

    func testBusyLevelsDifferPerKindAndIdleIsTracked() {
        var tracker = ActivityTracker()
        let emu = proc(200, 1, "qemu-system-aarch64", path: "/sdk/emulator/qemu/qemu-system-aarch64",
                       args: ["qemu", "-avd", "Pixel"], mem: 4 * gb)
        let sim = proc(10, 1, "launchd_sim", path: "/x/launchd_sim",
                       args: ["launchd_sim", "/U/Devices/4F2A1B3C-1111-2222-3333-444455556666/data"], mem: 3 * gb)
        let t = t0 + 3600
        // 2 s of CPU in 10 s = 20 %: busy for a simulator (level 5), idle for an emulator (level 40).
        let s1 = snapshot([cpu(emu, seconds: 2), cpu(sim, seconds: 2)], previous: [emu, sim], at: t)
        tracker.update(s1)
        let emuGroup = s1.resources.first { $0.id.hasPrefix("android:") }!
        let simGroup = s1.resources.first { $0.id.hasPrefix("ios-sim:") }!
        XCTAssertEqual(tracker.activity(of: simGroup, now: s1.time), .activeNow)
        XCTAssertEqual(tracker.activity(of: emuGroup, now: s1.time), .idleAtLeast(s1.time))
        // Ten minutes later the simulator has been quiet since t.
        let later = Date(timeIntervalSince1970: t + 600)
        XCTAssertEqual(tracker.activity(of: simGroup, now: later), .idleSince(s1.time))
        XCTAssertEqual(Format.activityText(.idleSince(s1.time), now: later), "idle 10 min")
        XCTAssertEqual(Format.activityText(.idleAtLeast(s1.time), now: later), "idle 10 min+")
    }

    func testFirstSampleHasNoActivityAndSessionsUseTheirState() {
        var tracker = ActivityTracker()
        let s = snapshot(world(), previous: nil, at: t0 + 3600, records: [sessionRecord(100, id: "abc", status: "idle")])
        tracker.update(s)
        XCTAssertEqual(tracker.activity(of: s.resources[0], now: s.time), .unknown)
        let session = s.sessions[0]
        XCTAssertEqual(tracker.activity(of: session, now: s.time), .idleSince(Date(timeIntervalSince1970: t0 + 1800)))
    }

    func testIdleNeverClaimsMoreThanRigBarMeasured() {
        var tracker = ActivityTracker()
        let quiet = proc(1, 0, "node", args: ["node", "vite"], mem: 100 * mb, start: t0, ports: [3000])
        tracker.update(snapshot([quiet], previous: [quiet], at: t0 + 3600))
        var appears = proc(2, 0, "node", args: ["node", "vite"], mem: 100 * mb, start: t0, ports: [3001])
        appears.cpuNanos = 0
        let s = snapshot([quiet, appears], previous: [quiet, appears], at: t0 + 7200)
        tracker.update(s)
        let late = s.resources.first { $0.title == "Server :3001" }!
        XCTAssertEqual(tracker.activity(of: late, now: s.time), .idleAtLeast(s.time), "first measured now, not at RigBar's start")
    }

    func testCpuOfAProcessBornDuringTheIntervalCounts() {
        var worker = proc(5, 0, "node", args: ["node", "vite"], mem: 100 * mb, start: t0 + 3595, ports: [3000])
        worker.cpuNanos = UInt64(8e9)
        let s = snapshot([worker], previous: [], at: t0 + 3600)
        XCTAssertEqual(s.resources.first?.cpuPercent ?? 0, 80, accuracy: 0.1)
    }

    func testSortOrders() {
        var tracker = ActivityTracker()
        let old = proc(1, 0, "node", args: ["node", "vite"], mem: 100 * mb, start: t0, ports: [3000])
        let big = proc(2, 0, "node", args: ["node", "vite"], mem: 900 * mb, start: t0 + 500, ports: [3001])
        tracker.update(snapshot([old, cpu(big, seconds: 5)], previous: [old, big], at: t0 + 3600))
        // Ten minutes later the big one is still busy; the old one never was.
        let s = snapshot([old, cpu(big, seconds: 10)], previous: [old, cpu(big, seconds: 5)], at: t0 + 4200)
        tracker.update(s)
        let titles = { (o: GroupSort) in o.sorted(s.resources, activity: tracker, now: s.time).map(\.title) }
        XCTAssertEqual(titles(.memory), ["Server :3001", "Server :3000"])
        XCTAssertEqual(titles(.running), ["Server :3000", "Server :3001"])
        XCTAssertEqual(titles(.idle), ["Server :3000", "Server :3001"], "the busy one is not idle")
    }
}

final class StopTests: XCTestCase {
    private func snap(_ procs: [ProcessSample], records: [SessionRecord] = []) -> (Snapshot, [Int32: ProcessSample]) {
        var book = OwnerBook()
        let s = sample(procs)
        return (SnapshotBuilder().build(sample: s, records: records, previous: nil, ownerBook: &book), s.processes)
    }

    func testPlansPerKind() {
        let udid = "4F2A1B3C-1111-2222-3333-444455556666"
        let procs = world() + [
            proc(10, 1, "launchd_sim", path: "/x/launchd_sim", args: ["launchd_sim", "/U/Devices/\(udid)/data"], mem: 3 * gb),
            proc(20, 1, "SimMetalHost", path: "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/SimMetalHost", mem: 300 * mb,
                 start: t0 - 86400),
            proc(30, 1, "java", path: "/jdk/bin/java", args: ["java", "org.gradle.launcher.daemon.bootstrap.GradleDaemon"], mem: 2 * gb),
            proc(40, 1, "Finder", path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", mem: 600 * mb),
        ]
        let (s, p) = snap(procs, records: [sessionRecord(100, id: "abc", status: "busy")])
        func plan(_ match: (RigCore.Group) -> Bool) -> StopAction? { s.allGroups.first(where: match).flatMap { StopPlanner.plan(for: $0, processes: p) } }
        XCTAssertEqual(plan { $0.id.hasPrefix("ios-sim:") }, .shutdownSimulator(udid: udid))
        XCTAssertEqual(plan { $0.id == "ios-sim-service" }, .shutdownAllSimulators)
        XCTAssertEqual(plan { $0.id == "docker-desktop" }, .quitDockerDesktop)
        XCTAssertEqual(plan { $0.id.hasPrefix("android:") },
                       .terminate(ProcessIdentity(pid: 200, startTime: t0 + 60), path: "/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"))
        XCTAssertEqual(plan { $0.id.hasPrefix("build-daemon:") }, .terminate(ProcessIdentity(pid: 30, startTime: t0), path: "/jdk/bin/java"))
        XCTAssertEqual(plan { $0.title == "Google Chrome" }, .quitApp(bundlePath: "/Applications/Google Chrome.app"))
        XCTAssertNil(plan { $0.kind == .session }, "agent sessions are never stopped from RigBar")
        XCTAssertNil(plan { $0.id == "proc:*" })
        var builder = SnapshotBuilder()
        builder.appThreshold = 0
        var book = OwnerBook()
        let all = builder.build(sample: sample(procs), records: [], previous: nil, ownerBook: &book)
        XCTAssertNil(all.apps.first { $0.title == "Finder" }.flatMap { StopPlanner.plan(for: $0, processes: p) },
                     "macOS's own apps are not offered")
    }

    func testNoStopForAReusedPidOrAClaudeRoot() {
        let (s, p) = snap(world(), records: [sessionRecord(100, id: "abc", status: "busy")])
        var emulator = s.resources.first { $0.id.hasPrefix("android:") }!
        emulator.root = ProcessIdentity(pid: 200, startTime: t0 + 999)       // not the process now on pid 200
        XCTAssertNil(StopPlanner.plan(for: emulator, processes: p))
        emulator.root = ProcessIdentity(pid: 100, startTime: t0)              // the Claude session itself
        XCTAssertNil(StopPlanner.plan(for: emulator, processes: p))
    }

    func testWarningsNameTheConsequence() {
        let (s, p) = snap(world(), records: [sessionRecord(100, id: "abc", status: "busy")])
        let emulator = s.resources.first { $0.id.hasPrefix("android:") }!
        let action = StopPlanner.plan(for: emulator, processes: p)!
        XCTAssertEqual(StopPlanner.warning(for: emulator, action: action),
                       "A test running on this emulator will fail. chat-100 is working right now.")
        XCTAssertEqual(StopPlanner.warning(for: emulator, action: action, force: true),
                       "Force stop ends it at once, without letting it save or clean up: unsaved work in it is lost.")
    }

    func testNoQuitForAnAppAnAgentRunsInside() {
        var builder = SnapshotBuilder()
        builder.appThreshold = 0
        var book = OwnerBook()
        let s = sample(world())
        let all = builder.build(sample: s, records: [sessionRecord(100, id: "abc", status: "busy")], previous: nil, ownerBook: &book)
        let ghostty = all.apps.first { $0.title == "Ghostty" }!
        XCTAssertEqual(ghostty.hostsSessions, 1)
        XCTAssertNil(StopPlanner.plan(for: ghostty, processes: s.processes), "quitting the terminal would end the session")
        // Chrome may be quit, until a Claude process starts inside it before the click is carried out.
        let chrome = all.apps.first { $0.title == "Google Chrome" }!
        let action = StopPlanner.plan(for: chrome, processes: s.processes)!
        XCTAssertTrue(StopPlanner.stillValid(action, group: chrome, processes: s.processes))
        var later = s.processes
        later[999] = proc(999, 601, "claude", path: claudePath, args: ["claude"])
        XCTAssertFalse(StopPlanner.stillValid(action, group: chrome, processes: later))
    }

    func testConfirmedTerminateIsRefusedIfTheProcessChangedProgram() {
        let (s, p) = snap(world(), records: [sessionRecord(100, id: "abc", status: "busy")])
        let emulator = s.resources.first { $0.id.hasPrefix("android:") }!
        let action = StopPlanner.plan(for: emulator, processes: p)!
        var execd = p
        execd[200]?.path = "/opt/homebrew/bin/something-else"        // same pid and start time after exec
        XCTAssertFalse(StopPlanner.stillValid(action, group: emulator, processes: execd))
        XCTAssertTrue(StopPlanner.stillValid(action, group: emulator, processes: p))
    }

    func testPlainQemuIsAVirtualMachineNotAnEmulatorAndAdbIsNeverOffered() {
        let lima = proc(50, 1, "qemu-system-aarch64", path: "/opt/homebrew/bin/qemu-system-aarch64",
                        args: ["qemu-system-aarch64", "-machine", "virt", "-m", "4096"], mem: 4 * gb)
        let adb = proc(60, 1, "adb", path: "/sdk/platform-tools/adb", mem: 5 * mb, ports: [5037])
        let (s, p) = snap([lima, adb])
        XCTAssertFalse(s.resources.contains { $0.title == "Android emulator" })
        XCTAssertTrue(s.resources.allSatisfy { StopPlanner.plan(for: $0, processes: p) == nil })
    }

    func testDatabasesAndSimulatorsAreNeverForced() {
        let pg = proc(70, 1, "postgres", path: "/opt/homebrew/bin/postgres", mem: 200 * mb, ports: [5432])
        let vite = proc(71, 1, "node", path: "/opt/homebrew/bin/node", args: ["node", "vite"], mem: 200 * mb, ports: [3030])
        let (s, p) = snap([pg, vite])
        let pgGroup = s.resources.first { $0.detail == "PostgreSQL" }!
        let viteGroup = s.resources.first { $0.detail == "node vite" }!
        XCTAssertEqual(StopPlanner.plan(for: pgGroup, processes: p)?.canForce(pgGroup), false)
        XCTAssertEqual(StopPlanner.plan(for: viteGroup, processes: p)?.canForce(viteGroup), true)
        XCTAssertTrue(StopPlanner.warning(for: pgGroup, action: StopPlanner.plan(for: pgGroup, processes: p)!)
            .contains("waits for open connections"))
        XCTAssertFalse(StopAction.shutdownAllSimulators.canForce(pgGroup))
        XCTAssertFalse(StopAction.quitDockerDesktop.canForce(pgGroup))
    }

    func testStaleServerRowIsRefused() {
        let ssh = proc(80, 1, "ssh", path: "/usr/bin/ssh", mem: 20 * mb, ports: [5432])
        let (s, p) = snap([ssh])
        let row = s.resources.first!
        let action = StopPlanner.plan(for: row, processes: p)!
        var fresh = p
        fresh[80]?.listeningPorts = []                      // the forward was cancelled; the shells stay
        XCTAssertFalse(StopPlanner.stillValid(action, group: row, processes: fresh))
        XCTAssertFalse(action.canForce(row), "a program RigBar cannot name is never forced")
    }

    func testNoStopForServerWithAgentInside() {
        let python = "/opt/conda/bin/python3"
        let jupyter = proc(90, 1, "python3", path: python, args: ["python3", "/opt/conda/bin/jupyter-lab"], mem: 300 * mb, ports: [8888])
        let shell = proc(91, 90, "zsh", path: "/bin/zsh", mem: 5 * mb)
        let (s, p) = snap([jupyter])
        let row = s.resources.first!
        let action = StopPlanner.plan(for: row, processes: p)!
        XCTAssertFalse(StopPlanner.endsAgent(action, processes: p))
        var later = p
        later[91] = shell
        later[92] = proc(92, 91, "claude", path: claudePath, args: ["claude"])   // `claude` in a Jupyter terminal
        XCTAssertFalse(StopPlanner.stillValid(action, group: row, processes: later))
        XCTAssertTrue(StopPlanner.endsAgent(action, processes: later), "the force step refuses too")
        XCTAssertNil(StopPlanner.plan(for: row, processes: later))
        later[92] = proc(92, 91, "codex-aarch64-a", path: "/Users/u/bin/codex-aarch64-apple-darwin")   // Codex release download
        XCTAssertTrue(StopPlanner.endsAgent(action, processes: later))
        XCTAssertFalse(StopPlanner.stillValid(action, group: row, processes: later))
    }

    func testForceIsOptInForServers() {
        let maria = proc(81, 1, "mariadbd", path: "/opt/homebrew/opt/mariadb/bin/mariadbd", mem: 300 * mb, ports: [3306])
        let bare = proc(82, 1, "node", path: "/opt/homebrew/bin/node", args: ["node", "/w/server.js"], mem: 100 * mb, ports: [4000])
        let (s, p) = snap([maria, bare])
        for row in s.resources {
            XCTAssertEqual(StopPlanner.plan(for: row, processes: p)?.canForce(row), false, row.title)
        }
    }

    func testOnlyCanonicalSimulatorIdsReachSimctl() {
        XCTAssertTrue(StopPlanner.isUDID("4F2A1B3C-1111-2222-3333-444455556666"))
        XCTAssertFalse(StopPlanner.isUDID(String(repeating: "-", count: 36)))
        XCTAssertFalse(StopPlanner.isUDID("4F2A1B3C11112222333344445555666677-6"))
    }

    func testSignalReachesOnlyTheSameProcess() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let bsd = try XCTUnwrap(SystemProbe.bsdInfo(child.processIdentifier))
        let identity = ProcessIdentity(pid: child.processIdentifier,
                                       startTime: Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000)
        let impostor = ProcessIdentity(pid: identity.pid, startTime: identity.startTime - 100)
        XCTAssertEqual(ProcessSignaller.send(SIGTERM, to: impostor), .gone, "a different start time is another process")
        XCTAssertEqual(ProcessSignaller.send(SIGTERM, to: identity, path: "/bin/other"), .gone, "another program now")
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(ProcessSignaller.send(SIGTERM, to: identity), .sent)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        XCTAssertEqual(ProcessSignaller.send(SIGTERM, to: identity), .gone)
        XCTAssertEqual(ProcessSignaller.send(SIGTERM, to: ProcessIdentity(pid: 1, startTime: 0)), .refused("RigBar does not stop this process"))
    }

    func testCommandRunnerReportsFailure() {
        XCTAssertEqual(CommandRunner.run("/usr/bin/true", []).status, 0)
        XCTAssertNotEqual(CommandRunner.run("/usr/bin/false", []).status, 0)
        XCTAssertEqual(CommandRunner.run("/nonexistent/tool", []).status, -1)
    }
}

final class SharedServiceTests: XCTestCase {
    private let fw = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A"

    private func simulator(_ pid: Int32, udid: String, start: Double) -> ProcessSample {
        proc(pid, 1, "launchd_sim", path: "/Library/Developer/CoreSimulator/Volumes/iOS/RuntimeRoot/sbin/launchd_sim",
             args: ["launchd_sim", "/U/Library/Developer/CoreSimulator/Devices/\(udid)/data/var/run/launchd_bootstrap.plist"],
             mem: 30 * mb, start: start)
    }

    private func helper(_ pid: Int32, _ name: String, start: Double, mem: UInt64 = 200 * mb) -> ProcessSample {
        proc(pid, 1, name, path: "\(fw)/Resources/SimRenderingServices.simdeviceio/Contents/XPCServices/\(name).xpc/Contents/MacOS/\(name)",
             mem: mem, start: start)
    }

    private var service: ProcessSample {
        proc(50, 1, "com.apple.CoreSimulator.CoreSimulatorService",
             path: "\(fw)/XPCServices/com.apple.CoreSimulator.CoreSimulatorService.xpc/Contents/MacOS/com.apple.CoreSimulator.CoreSimulatorService",
             mem: 20 * mb, start: t0 - 86400)
    }

    private func build(_ procs: [ProcessSample], docker: DockerStatus? = nil) -> Snapshot {
        var s = sample(procs)
        s.docker = docker
        var book = OwnerBook()
        return SnapshotBuilder().build(sample: s, records: [], previous: nil, ownerBook: &book)
    }

    func testDrawingHelpersCountWithTheirSimulator() {
        let a = "4F2A1B3C-1111-2222-3333-444455556666", b = "5F2A1B3C-1111-2222-3333-444455556666"
        let snap = build([service, simulator(10, udid: a, start: t0), helper(8, "SimMetalHost", start: t0 + 0.4),
                          helper(9, "SimRenderServer", start: t0 + 1), simulator(20, udid: b, start: t0 + 600),
                          helper(21, "SimMetalHost", start: t0 + 600.2),
                          helper(30, "SimMetalHost", start: t0 + 9000)])            // matches no simulator
        let simA = snap.resources.first { $0.resourceKind == .iosSimulator(udid: a) }!
        XCTAssertEqual(simA.footprint, 430 * mb, "launchd_sim + both helpers, even with lower pids")
        XCTAssertEqual(simA.root?.pid, 10, "the simulator stays the root (Stop uses its UDID)")
        XCTAssertEqual(snap.resources.first { $0.resourceKind == .iosSimulator(udid: b) }!.footprint, 230 * mb)
        let svc = snap.resources.first { $0.resourceKind == .simulatorService }!
        XCTAssertEqual(svc.footprint, 220 * mb, "the service keeps CoreSimulatorService and the unmatched helper")
        XCTAssertFalse(svc.unused)
        XCTAssertNil(svc.hint)
    }

    func testTwoSimulatorsBootedTogetherLeaveHelpersWithTheService() {
        let owners = Recognizers.simulatorHelperOwners(Dictionary(uniqueKeysWithValues: [
            simulator(10, udid: "A", start: t0), simulator(11, udid: "B", start: t0 + 1), helper(12, "SimMetalHost", start: t0 + 0.5),
        ].map { ($0.pid, $0) }))
        XCTAssertTrue(owners.isEmpty)
    }

    func testServiceWithNoSimulatorSaysNothingUsesIt() {
        let snap = build([service, helper(30, "SimRenderServer", start: t0 + 9000)])
        let svc = snap.resources.first { $0.resourceKind == .simulatorService }!
        XCTAssertTrue(svc.unused)
        XCTAssertEqual(svc.hint, "No simulator is running: nothing uses this now.")
        XCTAssertTrue(Format.report(snap).contains("! No simulator is running"))
    }

    private var dockerBackend: ProcessSample {
        proc(400, 1, "com.docker.backend", path: "/Applications/Docker.app/Contents/MacOS/com.docker.backend", mem: 8 * gb)
    }

    func testDockerRowListsContainers() {
        let pg = ContainerInfo(id: String(repeating: "a", count: 64), name: "shop-pg", project: "shop-local",
                               service: "postgres", memory: 384 * mb)
        let redis = ContainerInfo(id: String(repeating: "b", count: 64), name: "shop-redis", project: "shop-local",
                                  service: "redis", memory: 19 * mb)
        let status = DockerStatus(time: Date(timeIntervalSince1970: t0), machineMemory: 7 * gb, containers: [redis, pg])
        let row = build([dockerBackend], docker: status).resources.first { $0.resourceKind == .dockerDesktop }!
        XCTAssertEqual(row.containers?.map(\.name), ["shop-pg", "shop-redis"], "biggest first")
        XCTAssertFalse(row.unused)
        XCTAssertEqual(row.hint, "Containers use 403 MB of it (postgres 384 MB, redis 19 MB); the rest is Docker's own Linux machine, given 7.0 GB.")
        let warning = StopPlanner.warning(for: row, action: .quitDockerDesktop)
        XCTAssertTrue(warning.contains("(shop-pg, shop-redis)"))

        let empty = build([dockerBackend], docker: DockerStatus(time: Date(), machineMemory: nil, containers: []))
            .resources.first { $0.resourceKind == .dockerDesktop }!
        XCTAssertFalse(empty.unused, "a pull or hidden Kubernetes may still use Docker")
        XCTAssertEqual(empty.hint, "None of your containers is running.")

        var partial = status
        partial.containers[0].memory = nil
        let partialRow = build([dockerBackend], docker: partial).resources.first { $0.resourceKind == .dockerDesktop }!
        XCTAssertTrue(partialRow.hint!.hasPrefix("Containers use at least 384 MB"))

        let unknown = build([dockerBackend]).resources.first { $0.resourceKind == .dockerDesktop }!
        XCTAssertFalse(unknown.unused, "Docker not answering (or a sandbox) is not \"nothing runs\"")
        XCTAssertNil(unknown.hint)
    }
}

final class DockerProbeTests: XCTestCase {
    func testContainerListKeepsLabelsOnly() throws {
        let json = """
        [{"Id":"\(String(repeating: "c", count: 64))","Names":["/shop-pg"],"Image":"postgis/postgis:16",
          "Labels":{"com.docker.compose.project":"shop-local","com.docker.compose.service":"postgres","secret":"x"}},
         {"Id":"\(String(repeating: "d", count: 64))","Names":["/we$ird`name"],"Labels":{}}]
        """
        let list = try XCTUnwrap(DockerProbe.parseContainers(Data(json.utf8)))
        XCTAssertEqual(list.map(\.name), ["shop-pg", "weirdname"])
        XCTAssertEqual(list[0].project, "shop-local")
        XCTAssertEqual(list[0].label, "postgres")
        XCTAssertEqual(list[1].label, "weirdname")
        XCTAssertNil(DockerProbe.parseContainers(Data("{}".utf8)))
        XCTAssertNil(DockerProbe.parseContainers(Data(#"[{"Id":"invalid"}]"#.utf8)), "malformed is unknown, not empty")
        XCTAssertEqual(DockerProbe.parseContainers(Data("[]".utf8)), [])
    }

    func testStatsMemoryLikeDockerStats() {
        let v2 = #"{"memory_stats":{"usage":500,"stats":{"inactive_file":100}},"cpu_stats":{"cpu_usage":{"total_usage":7000}}}"#
        XCTAssertEqual(DockerProbe.parseStats(Data(v2.utf8)).memory, 400)
        XCTAssertEqual(DockerProbe.parseStats(Data(v2.utf8)).cpuNanos, 7000)
        let v1 = #"{"memory_stats":{"usage":500,"stats":{"total_inactive_file":50}}}"#
        XCTAssertEqual(DockerProbe.parseStats(Data(v1.utf8)).memory, 450)
        XCTAssertNil(DockerProbe.parseStats(Data(#"{"memory_stats":{}}"#.utf8)).memory, "a stopped container has no usage")
        XCTAssertEqual(DockerProbe.parseInfo(Data(#"{"MemTotal":8319213568,"OperatingSystem":"Docker Desktop"}"#.utf8)),
                       .init(memory: 8_319_213_568, isDockerDesktop: true))
        XCTAssertEqual(DockerProbe.parseInfo(Data(#"{"MemTotal":1,"OperatingSystem":"Ubuntu 24.04"}"#.utf8))?.isDockerDesktop, false,
                       "another engine (Colima) is not Docker Desktop")
    }

    func testHTTPBodies() {
        XCTAssertEqual(DockerProbe.parseHTTP(Data("HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n[1]".utf8)), Data("[1]".utf8))
        let chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n[1,2\r\n1\r\n]\r\n0\r\n\r\n"
        XCTAssertEqual(DockerProbe.parseHTTP(Data(chunked.utf8)), Data("[1,2]".utf8))
        XCTAssertNil(DockerProbe.parseHTTP(Data("HTTP/1.0 404 Not Found\r\n\r\nno".utf8)))
        XCTAssertNil(DockerProbe.parseHTTP(Data("garbage".utf8)))
        XCTAssertNil(DockerProbe.parseHTTP(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n9\r\nshort".utf8)), "truncated chunk")
        XCTAssertNil(DockerProbe.parseHTTP(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-1\r\nx\r\n0\r\n\r\n".utf8)), "negative size")
        XCTAssertNil(DockerProbe.parseHTTP(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n[]0\r\n\r\n".utf8)), "missing CRLF after a chunk")
        XCTAssertNil(DockerProbe.parseHTTP(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n[]\r\n".utf8)), "no final chunk")
        for size in ["7fffffffffffffff", "7ffffffffffffffe", "ffffffffffffffffffff"] {
            XCTAssertNil(DockerProbe.parseHTTP(Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\(size)\r\n".utf8)), size)
        }
    }

    /// A real Unix socket: one canned answer, then the request line is checked.
    func testGetOverUnixSocket() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rig-\(getpid())-\(Int.random(in: 0..<1_000_000))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("d.sock").path
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(server, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in path.utf8.enumerated() { buf[i] = b }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(server, 1), 0)
        let received = UnsafeMutablePointer<UInt8>.allocate(capacity: 512)
        defer { received.deallocate() }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let client = accept(server, nil, nil)
            _ = read(client, received, 511)
            let reply = Array("HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"MemTotal\":42}".utf8)
            _ = reply.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            close(client)
            done.signal()
        }
        let body = DockerProbe.get("/info", socket: path, timeout: 2)
        done.wait()
        close(server)
        XCTAssertEqual(body.flatMap(DockerProbe.parseInfo)?.memory, 42)
        XCTAssertTrue(String(cString: received).hasPrefix("GET /info HTTP/1.0\r\n"))
        XCTAssertNil(DockerProbe.get("/info", socket: dir.appendingPathComponent("none.sock").path, timeout: 1), "no server: nil")
    }
}

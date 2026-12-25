import Foundation
import Testing
@testable import HeatwaveCore

@Suite struct StewardFactFixesTests {
    static let ghostty = Facts.process(800, "ghostty", age: 9000, path: "/Applications/ghostty.app/Contents/MacOS/ghostty")
    let limits = FindingLimits(Config.Steward())
    let device = SimDevice(udid: "A4200FF0-310D-4502-927A-49E8BCF93C15", name: "Phone", launchd: Facts.process(20, "launchd_sim", age: 200).identity)

    func collector(_ details: FakeDetails, sessions: [ClaudeSession]? = []) -> FactCollector {
        let fake = FakeReaders(list: sessions)
        return FactCollector(readers: FactReaders(details: details, sessions: fake, machine: fake, queue: fake, git: FakeGit()))
    }

    func findings(_ processes: [ProcessSample], details: FakeDetails, sessions: [ClaudeSession]? = [], awake hours: Double = 13, asleep: Double = 0) -> [Finding] {
        var facts = collector(details, sessions: sessions)
        let first = Facts.snapshot(processes)
        facts.observe(first, ignoring: [], userID: Facts.user)
        _ = facts.gather(first, problems: [], config: .init(), userID: Facts.user)
        var last = Facts.snapshot(processes, at: hours * 3600)
        last.date = last.date.addingTimeInterval(asleep * 3600)
        facts.observe(last, ignoring: [], userID: Facts.user)
        return FindingRules.evaluate(facts.gather(last, problems: [], config: .init(), userID: Facts.user), limits: limits)
    }

    @Test func aProcessStartedInATerminalIsKilledByItself() throws {
        let ruby = Facts.process(41, "ruby", parent: 40, age: 9000, memory: 318 << 20)
        let found = try #require(findings([Self.ghostty, ruby], details: FakeDetails(apps: [41: 800])).first { $0.key == "unused-41" })
        #expect(found.action == .kill(ruby.identity, name: "ruby"))
        let input = FactInput(now: Facts.now)
        let text = SnapshotText.render(wake: "timer", input: input, findings: [found], uses: [], open: [], rules: [], journal: nil)
        #expect(text.contains("\"ruby\"") && text.contains("button: \"Kill ruby\"."))
    }

    @Test func aMachineStartedInATerminalIsNotTheTerminals() throws {
        let machine = Facts.process(41, FindingRules.virtualMachineName, age: 9000, memory: 3 * Facts.gigabyte)
        let found = try #require(findings([Self.ghostty, machine], details: FakeDetails(apps: [41: 800])).first { $0.kind == .virtualMachine })
        #expect(found.action == .kill(machine.identity, name: FindingRules.virtualMachineName))
        #expect(found.key == "vm-41" && !found.text.contains("ghostty"))
    }

    @Test func aMachineOfAnAppIsQuitWithItsApp() throws {
        let app = Facts.process(40, "Docker", age: 9000, path: "/Applications/Docker.app/Contents/MacOS/Docker")
        let helper = Facts.process(42, "com.docker.virtualization", age: 9000, path: "/Applications/Docker.app/Contents/MacOS/com.docker.virtualization")
        let machine = Facts.process(41, FindingRules.virtualMachineName, age: 9000, memory: 12 * Facts.gigabyte)
        let details = FakeDetails(apps: [41: 40], machineRunners: [helper.path!])
        let found = try #require(findings([app, helper, machine], details: details).first { $0.kind == .virtualMachine })
        #expect(found.action == .quit(app.identity, name: "Docker") && found.key == "vm-docker" && found.text.contains("of Docker"))
    }

    @Test func aHelperIsQuitWithItsAppAndAToolFromABundleIsNot() throws {
        let browser = Facts.process(40, "Browser", age: 9000, path: "/Applications/Browser.app/Contents/MacOS/Browser")
        let helper = Facts.process(41, "Helper", age: 9000, memory: 300 << 20, path: "/Applications/Browser.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper")
        let tool = Facts.process(43, "sourcekit-lsp", age: 9000, memory: 400 << 20, path: "/Applications/Xcode.app/Contents/Developer/usr/bin/sourcekit-lsp")
        let found = findings([Self.ghostty, browser, helper, tool], details: FakeDetails(apps: [41: 40, 43: 800]))
        #expect(found.first { $0.key == "unused-41" }?.action == .quit(browser.identity, name: "Browser"))
        #expect(found.first { $0.key == "unused-43" }?.action == .kill(tool.identity, name: "sourcekit-lsp"))
    }

    @Test func aLongCommandLineIsReadInTime() {
        let run = String(repeating: "aB3x", count: 10_000)
        for arguments in [["node", "-e", run], ["node", "--\(run)", "x"], ["zsh", "-c", String(repeating: "token", count: 8_000)], ["\(run)=1"]] {
            let time = ContinuousClock().measure { _ = CommandLineText.text(arguments) }
            #expect(time < .seconds(1))
        }
        #expect(ContinuousClock().measure { _ = CommandLineText.text("node " + run) } < .seconds(1))
    }

    @Test func aSecretAcrossTheCutIsHidden() {
        let filler = "API_TOKEN=" + String(repeating: "a", count: CommandLineText.readLimit - 60)
        for secret in [
            "redis://user:hunter2hunter2hunter2hunter2hunter2hunter2hunter2hunter2@host", "PASSWORD='hunter2 hunter2 hunter2 hunter2 hunter2 hunter2 hunter2'",
            "--password hunter2hunter2hunter2hunter2hunter2hunter2hunter2hunter2", "Authorization: Bearer hunter2hunter2hunter2hunter2hunter2hunter2",
        ] {
            let script = "\(filler) \(secret) next"
            let spaced = filler + String(repeating: " ", count: 20) + secret
            for text in [CommandLineText.text(["zsh", "-c", script]), CommandLineText.text(script), CommandLineText.text(["zsh", "-c", spaced, "next"])] {
                #expect(text.contains("API_TOKEN=***") && !text.contains("hunter2"), "\(text)")
            }
        }
        #expect(!CommandLineText.text(["x", "--token", String(repeating: "hunter2 ", count: 1000)]).contains("hunter2"))
    }

    @Test func aMissingListOfSessionsEndsNobody() {
        let server = Facts.process(20, "node", age: 60, memory: 900 << 20)
        #expect(findings([server], details: FakeDetails(sessions: [20: "live"]), sessions: nil, awake: 1).allSatisfy { $0.kind != .forgotten })
        #expect(findings([server], details: FakeDetails(sessions: [20: "live"]), awake: 1).allSatisfy { $0.kind != .forgotten })
        let unused = findings([server], details: FakeDetails(sessions: [20: "live"]))
        #expect(unused.map(\.owner) == [.unknown] && unused.first?.notable == true)
    }

    @Test func sleepIsNotIdleTime() {
        let ruby = Facts.process(41, "ruby", age: 9000, memory: 318 << 20)
        #expect(findings([ruby], details: FakeDetails(), awake: 1, asleep: 60).isEmpty)
        #expect(findings([ruby], details: FakeDetails(), awake: 13, asleep: 60).map(\.key) == ["unused-41"])
    }

    func simulatorBootedByAUsedByB(running claude: ProcessSample, session: ClaudeSession, lastUse seconds: Double) -> Finding {
        var input = FactInput(now: Facts.now)
        input.pressure = .warning
        input.userID = Facts.user
        input.processes = [claude, Facts.process(20, "launchd_sim", age: 200, memory: Facts.gigabyte)]
        input.sessions.update([session]) { _ in claude.identity }
        input.simulators = [device]
        var tracker = SimulatorTracker()
        func request(_ ago: Double, _ request: String, _ owner: ProcessIdentity) {
            tracker.record(
                .init(date: Facts.now.addingTimeInterval(-ago), udid: device.udid, peer: "simctl", pid: 1, request: request),
                owner: ProcessOwner(claude: owner, sessionID: nil)
            )
        }
        request(200 * 60, "device_boot", Facts.process(10, "claude", age: 600).identity)
        request(seconds, "io", Facts.process(11, "claude", age: 600).identity)
        input.simulatorUses[device.udid] = tracker.use(of: device)
        return FindingRules.evaluate(input, limits: limits)[0]
    }

    @Test func theLastUserOwnsTheSimulator() {
        let user = Facts.process(11, "claude", age: 600)
        let found = simulatorBootedByAUsedByB(running: user, session: Facts.session(11, "B"), lastUse: 10)
        #expect(found.owner == .session(Facts.session(11, "B")) && !found.notable)
    }

    @Test func anEndedOwnerDoesNotMakeAUsedSimulatorUnneeded() {
        let booter = Facts.process(10, "claude", age: 600)
        let recent = simulatorBootedByAUsedByB(running: booter, session: Facts.session(10, "A"), lastUse: 10)
        #expect(recent.owner == .ended("a session that ended") && !recent.notable)
        #expect(simulatorBootedByAUsedByB(running: booter, session: Facts.session(10, "A"), lastUse: 40 * 60).notable)
    }

    @Test func anIdleServerOfTheSessionIsNotHung() {
        let claude = Facts.process(10, "claude", age: 600), tool = Facts.process(20, "mcpbridge", parent: 10, age: 600)
        var input = FactInput(now: Facts.now)
        input.userID = Facts.user
        input.processes = [claude, tool]
        var tracker = OwnerTracker()
        tracker.update(input.processes, details: FakeDetails(), userID: Facts.user)
        input.owners = tracker.owners
        input.sessions.update([Facts.session(10, "Chat")]) { _ in claude.identity }
        input.activity[tool.identity] = .init(since: Facts.now.addingTimeInterval(-36_000), lastActive: nil)
        input.details[tool.identity] = ProcessDetails(command: "mcpbridge")
        for seconds in [20, 90.0] { input.commands.record("mcpbridge", seconds: seconds) }
        #expect(FindingRules.evaluate(input, limits: limits).isEmpty)
    }

    @Test func queueCommandsHideSecrets() {
        let heavy = Facts.process(50, "heavy"), waiting = Facts.process(51, "heavy")
        let queue = HeavyQueue.assemble(
            pool: "check", status: "slot 0: held by pid 9 for 2s: env DB_PASSWORD=hunter2 deploy --token abc123", log: "", now: Facts.now,
            heavies: [(heavy, ["heavy", "--pool", "check", "--", "sh", "-c", "cd x && API_KEY=hunter2 curl -H 'Authorization: Bearer abc123' u"]),
                      (waiting, ["heavy", "--pool", "check", "--", "deploy", "--token", "abc123"])],
            directory: { _ in nil }, owner: { _ in .unknown }, git: FakeGit()
        )
        let text = SnapshotText.queue(queue)
        #expect(!text.contains("hunter2") && !text.contains("abc123"), "\(text)")
        #expect(text.contains("deploy --token ***"))
    }

    @Test(arguments: [
        (["curl", "-H", "Authorization: Bearer abc123", "https://x"], "curl -H Authorization: *** https://x"),
        (["curl", "-H", "X-Api-Key: abc123", "u"], "curl -H X-Api-Key: *** u"),
        (["serve", "Bearer", "abc123"], "serve Bearer ***"),
        (["sh", "-c", "export A=1; TOKEN=abc123 run --password abc123 x"], "sh -c export A=1; TOKEN=*** run --password *** x"),
    ])
    func headersAndShellTextHideSecrets(arguments: [String], text: String) {
        #expect(CommandLineText.text(arguments) == text)
    }
}

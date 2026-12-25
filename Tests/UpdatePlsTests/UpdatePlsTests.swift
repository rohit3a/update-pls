import XCTest
@testable import UpdatePls

final class UpdatePlsTests: XCTestCase {
    /// Tests log to a throwaway folder, never to the real ~/Library/Logs/Update pls.
    override class func setUp() {
        // The tests of rolling back need saved copies, which are off by default.
        UserDefaults.standard.register(defaults: ["keepVersions": 3])
        super.setUp()
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-tests-log-\(UUID().uuidString)")
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: Log.dir)
        super.tearDown()
    }

    func testVersionExtract() {
        XCTAssertEqual(Version.extract("2.1.303 (Claude Code)"), "2.1.303")
        XCTAssertEqual(Version.extract("codex-cli 0.163.0"), "0.163.0")
        XCTAssertEqual(Version.extract("t3 v0.0.46-nightly.20261005.2676"), "0.0.46-nightly.20261005.2676")
        XCTAssertEqual(Version.extract("2026.10.01-e373342"), "2026.10.01-e373342")
    }

    func testVersionCompare() {
        XCTAssertTrue(Version.isNewer("3.25.9,5d4df96", than: "3.22.12"))
        XCTAssertFalse(Version.isNewer("2.42304.2,af65c0e", than: "2.42304.2"))
        XCTAssertTrue(Version.isNewer("0.1.1-nightly.20261019.3360", than: "0.1.1-nightly.20261018.3331"))
        XCTAssertTrue(Version.isNewer("2026.10.16-e3cb207", than: "2026.10.01-e373342"))
        XCTAssertTrue(Version.isNewer("1.0.0", than: "1.0.0-beta.2"))
        XCTAssertFalse(Version.isNewer("v0.163.0", than: "0.163.0"))
        // Build metadata doesn't order versions; a component with a suffix still counts by its number.
        XCTAssertTrue(Version.isNewer("1.2.4+build.7", than: "1.2.3"))
        XCTAssertFalse(Version.isNewer("1.2.3+build.9", than: "1.2.3"))
        XCTAssertTrue(Version.isNewer("1.3.0~rc1", than: "1.2.9"))
        // Versions read from an app mid-install must not crash the comparison.
        for odd in ["", "-", "v", "-beta", "1.0-"] {
            _ = Version.isNewer(odd, than: "1.0.0")
            _ = Version.isNewer("1.0.0", than: odd)
        }
        XCTAssertFalse(Version.isNewer("", than: ""))
        XCTAssertEqual(Version.channel("0.1.1-nightly.2026"), "nightly")
        XCTAssertNil(Version.channel("2026.10.01-e373342".replacingOccurrences(of: "e", with: "1")))
    }

    func testProbeParse() {
        let out = "OS\tDarwin\tarm64\nBREW\t/opt/homebrew/bin/brew\nCASKS\tcursor zed \n" +
            "CLI\tcodex\tcodex\t/u/.local/bin/codex\t/u/.local/lib/node_modules/@openai/codex/bin/codex.js\tcodex-cli 0.163.0\t@openai/codex\t0.163.0\t/u/.local/bin/npm\t1\n" +
            "CLI\tclaude-code\tclaude\t/u/.local/bin/claude\t/u/.local/share/claude/versions/2.1.303\t2.1.303 (Claude Code)\t\t\t\t0\n" +
            "APP\tcursor\tCursor\t/Applications/Cursor.app\t3.22.12\tcom.todesktop.x\t1\n" +
            "SAVED\tcursor\tCursor\t3.21.0\nSAVED\tcursor\tCursor\t3.22.1\nSAVED\tcursor\tOther\t9.9\n"
        let p = Probe.parse(out)
        XCTAssertEqual(p.os, .mac)
        XCTAssertTrue(p.casks.contains("cursor"))
        let items = Engine.buildItems(p, machine: .local, catalog: Catalog.bundled(), preferDirectDownloads: false)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0].method, .npm(bin: "/u/.local/bin/npm", prefix: "/u/.local", package: "@openai/codex", tag: "latest", writable: true))
        XCTAssertEqual(items[1].method, .selfUpdate(path: "/u/.local/bin/claude", args: "update"))
        XCTAssertEqual(items[1].installed, "2.1.303")
        XCTAssertEqual(items[2].method, .cask("cursor"))
        XCTAssertTrue(items[2].running)
        XCTAssertEqual(items[2].saved, ["3.22.1", "3.21.0"], "saved versions, newest first, only this app's")
        XCTAssertEqual(items[2].arch, "arm64")

        // With direct downloads preferred (the default), cask-installed apps still get APFS rollback and signature checks.
        let directItems = Engine.buildItems(p, machine: .local, catalog: Catalog.bundled(), preferDirectDownloads: true)
        XCTAssertEqual(directItems[2].method, .macDirect(appPath: "/Applications/Cursor.app", bundleID: "com.todesktop.x"))
        XCTAssertTrue(directItems[2].supportsRollback)
    }

    /// apt apps are found, and updated by Update pls only where sudo needs no password.
    func testLinuxDebApps() {
        let out = "OS\tLinux\tx86_64\nSUDO\t1\nDEB\tclaude-desktop\tclaude-desktop\t3.1623.0\t3.6556.1\n" +
            "DEB\tcodex-app\tchatgpt\t26.928.20755\t26.928.20755\t1\n"
        let items = Engine.buildItems(Probe.parse(out), machine: Machine(id: "linux-box", name: "linux-box"), catalog: Catalog.bundled())
        XCTAssertEqual(items.map(\.name), ["Claude Desktop", "Codex App (ChatGPT)"])
        XCTAssertEqual(items.map(\.running), [false, true])
        XCTAssertEqual(Engine.state(items[0]), .available)
        XCTAssertEqual(Engine.state(items[1]), .upToDate)
        XCTAssertTrue(items[0].canUpdate)
        // dpkg orders apt versions (the probe lists a candidate only when it is newer), epochs and all.
        var epoch = items[0]; epoch.installed = "9.0.0-1"; epoch.latest = LatestInfo(version: "1:2.0.0-1")
        XCTAssertEqual(Engine.state(epoch), .available)
        XCTAssertEqual(items[0].command, "sudo -n apt-get update -q && sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install --only-upgrade -y 'claude-desktop'")
        let asks = Engine.buildItems(Probe.parse(out.replacingOccurrences(of: "SUDO\t1\n", with: "")), machine: Machine(id: "linux-box", name: "linux-box"),
                                     catalog: Catalog.bundled())
        XCTAssertTrue(asks[0].needsSudo)
        XCTAssertFalse(asks[0].canUpdate, "a password is never typed for you: shown as a command to copy")
    }

    func testWingetParse() {
        let lines = [
            "\r   - \r   \\ \r",
            "Name                 Id                       Version      Available    Source",
            "-------------------------------------------------------------------------------",
            "Claude               Anthropic.Claude         1.0.2        1.0.5        winget",
            "Cursor (User)        Anysphere.Cursor         3.22.12                   winget",
            "Some App             ARP\\Machine\\X64\\Foo     2.0",
        ]
        let rows = Probe.parseWinget(lines)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].id, "Anthropic.Claude")
        XCTAssertEqual(rows[0].available, "1.0.5")
        XCTAssertEqual(rows[1].available, "")
        let items = Engine.buildItems(ProbeResult(os: .windows, winget: rows), machine: .local, catalog: Catalog.bundled())
        let claude = items.first { $0.defID == "claude-desktop" }
        XCTAssertEqual(claude?.method, .winget("Anthropic.Claude"))
        XCTAssertEqual(Engine.state(claude!), .available)
        XCTAssertEqual(items.first { $0.defID == "cursor" }?.method, .winget("Anysphere.Cursor"))

        // Codex and ChatGPT side by side: both are listed, each under its own key.
        let both = [WingetRow(name: "Codex", id: "OpenAI.Codex", version: "1.0", available: "1.1"),
                    WingetRow(name: "ChatGPT", id: "OpenAI.ChatGPT", version: "2.0", available: "")]
        let openai = Engine.buildItems(ProbeResult(os: .windows, winget: both), machine: .local, catalog: Catalog.bundled())
        XCTAssertEqual(openai.map(\.key), ["local/codex-app:Codex", "local/codex-app:ChatGPT"])
        // winget in another language is reported rather than silently showing nothing.
        XCTAssertTrue(Probe.parse("OS\tWindows\tAMD64\nWL\tNom     ID     Version     Disponible\n").wingetUnreadable)
        XCTAssertFalse(Probe.parse("OS\tWindows\tAMD64\nWL\t" + lines[1] + "\n").wingetUnreadable)
    }

    /// An app that comes in several variants keeps one key whether or not the others are installed,
    /// and what was saved under the old key moves with it.
    func testVariantKeysAreStable() {
        let one = "OS\tDarwin\tarm64\nAPP\tcodex-app\tChatGPT\t/Applications/ChatGPT.app\t26.1\tcom.openai.chat\t0\n"
        let alone = Engine.buildItems(Probe.parse(one), machine: .local, catalog: Catalog.bundled())
        let two = Engine.buildItems(Probe.parse(one + "APP\tcodex-app\tCodex\t/Applications/Codex.app\t26.1\tcom.openai.codex\t0\n"),
                                    machine: .local, catalog: Catalog.bundled())
        XCTAssertEqual(alone.map(\.key), ["local/codex-app:ChatGPT"])
        XCTAssertEqual(two.map(\.key), ["local/codex-app:ChatGPT", "local/codex-app:Codex"])

        let d = UserDefaults.standard
        let keys = ["previousVersions", "excludedFromUpdateAll", "hiddenTools", "heldBackByRollback"]
        let saved = keys.map { d.object(forKey: $0) }
        defer { for (k, v) in zip(keys, saved) { d.set(v, forKey: k) } }
        for k in keys { d.removeObject(forKey: k) }
        d.set(["local/codex-app", "local/cursor"], forKey: "excludedFromUpdateAll")
        d.set(["local/codex-app": "26.0"], forKey: "previousVersions")
        XCTAssertTrue(History.migrateVariantKeys(alone))
        XCTAssertEqual(History.excluded, ["local/codex-app:ChatGPT", "local/cursor"])
        XCTAssertEqual(History.previous, ["local/codex-app:ChatGPT": "26.0"])
        XCTAssertFalse(History.migrateVariantKeys(two), "with two installed, the old key can't be told apart, and nothing is left under it")
    }

    func testElectronYml() {
        let yml = """
        version: '0.1.1-nightly.20261019.3360'
        files:
          - url: T3-Code-0.1.1-arm64.zip
            sha512: abc==
            size: 1
          - url: T3-Code-0.1.1-x64.zip
            sha512: def==
        path: T3-Code-0.1.1-arm64.zip
        sha512: abc==
        """
        let (v, files) = LatestResolver.parseElectronYml(yml)
        XCTAssertEqual(v, "0.1.1-nightly.20261019.3360")
        XCTAssertEqual(files.map(\.url), ["T3-Code-0.1.1-arm64.zip", "T3-Code-0.1.1-x64.zip"])
        XCTAssertEqual(files.first?.sha512, "abc==")
    }

    /// The scan reads versions from package.json or a native installer's versions folder without starting the
    /// tool (each stand-in here hangs if started), asks the rest, and never waits on a hung command.
    func testProbeReadsVersionsWithoutStartingTools() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("up-probe-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        func tool(_ path: String, _ body: String = "sleep 30") throws -> URL {
            let u = root.appendingPathComponent(path)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\n\(body)\n".write(to: u, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
            return u
        }
        func link(_ name: String, _ target: URL) throws {
            try fm.createSymbolicLink(at: bin.appendingPathComponent(name), withDestinationURL: target)
        }
        try link("claude", tool(".local/share/claude/versions/2.1.318"))
        try link("t3", tool(".t3/runtime/versions/0.1.8-nightly.20261106.4262/t3"))
        let codex = try tool("lib/node_modules/@openai/codex/bin/codex.js")
        try "{\n  \"name\": \"@openai/codex\",\n  \"version\": \"0.167.0\"\n}\n"
            .write(to: root.appendingPathComponent("lib/node_modules/@openai/codex/package.json"), atomically: true, encoding: .utf8)
        try link("codex", codex)
        _ = try tool("bin/npm", "exit 0")
        // pyenv keeps Python versions, not the tool's, in a versions folder: this one has to be asked.
        try link("aider", tool(".pyenv/versions/3.12.1/bin/aider", "echo 'aider 0.86.0'"))

        let script = Probe.unixPrelude + Probe.unixFunctions + """
        export PATH=\(Shell.q(bin.path)):"$PATH"
        up_cli claude-code claude; up_cli t3 t3; up_cli codex codex; up_cli aider aider
        s=$(date +%s); up_to 1 sleep 30; r=$?; printf 'UPTO\\t%s\\t%s\\n' "$r" "$(( $(date +%s) - s ))"
        """
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "{\n" + script + "\n} </dev/null"]
        p.standardOutput = out
        let start = Date()
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertLessThan(Date().timeIntervalSince(start), 10, "no tool was started and left to hang:\n" + text)

        let items = Engine.buildItems(Probe.parse(text), machine: .local, catalog: Catalog.bundled())
        let installed = Dictionary(uniqueKeysWithValues: items.map { ($0.defID, $0.installed ?? "") })
        XCTAssertEqual(installed, ["claude-code": "2.1.318", "t3": "0.1.8-nightly.20261106.4262", "codex": "0.167.0", "aider": "0.86.0"], text)
        if case .npm(_, _, "@openai/codex", _, _) = items.first(where: { $0.defID == "codex" })?.method {} else { XCTFail("codex is an npm install: \(text)") }
        let upto = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("UPTO") }).split(separator: "\t")
        XCTAssertNotEqual(upto[1], "0", "the hung command was stopped")
        XCTAssertLessThanOrEqual(Int(upto[2]) ?? 99, 3)
    }

    /// A full disk or quota where the scan keeps its per-tool files must not make tools go missing: it reads
    /// them one by one instead, and finds the same as with somewhere to write.
    func testProbeWithoutAWritableTempFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("up-full-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home"), tmp = root.appendingPathComponent("tmp"), full = root.appendingPathComponent("full")
        let bin = home.appendingPathComponent(".local/bin")
        for d in [bin, tmp, full] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        defer {
            for d in [home, full] { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path) }
            try? fm.removeItem(at: root)
        }
        for (name, v) in [("up-fake-a", "1.2.3"), ("up-fake-b", "4.5.6")] {
            let u = bin.appendingPathComponent(name)
            try "#!/bin/sh\necho \(v)\n".write(to: u, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path)
        }
        let catalog = Catalog(clis: [CLIDef(id: "a", name: "A", binaries: ["up-fake-a"]), CLIDef(id: "b", name: "B", binaries: ["up-fake-b"])], apps: [])
        func scan(tmpdir: URL) throws -> [String] {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", "{\n" + Probe.unixScript(catalog) + "\n} </dev/null"]
            p.environment = ["HOME": home.path, "TMPDIR": tmpdir.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/bash"]
            p.standardOutput = out
            try p.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return Probe.parse(text).clis.map { "\($0.id) \(Version.extract($0.versionOutput) ?? "")" }
        }
        XCTAssertEqual(try scan(tmpdir: tmp), ["a 1.2.3", "b 4.5.6"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: tmp.path), [], "its folder is removed afterwards")
        // Nowhere to write: TMPDIR refuses files, and so does $HOME (no ~/.cache).
        for d in [full, home] { try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: d.path) }
        XCTAssertEqual(try scan(tmpdir: full), ["a 1.2.3", "b 4.5.6"])
    }

    func testRollback() throws {
        func item(_ m: UpdatePls.Method, install: String? = nil) -> Item {
            Item(machine: .local, os: .mac, defID: "t", name: "T", brand: "T", isApp: false, path: "/Applications/T.app",
                 installed: "2.0.0", method: m, installVersion: install)
        }
        let npm = item(.npm(bin: "/u/bin/npm", prefix: "/u", package: "@openai/codex", tag: "latest", writable: true))
        XCTAssertEqual(npm.rollbackCommand(to: "0.162.0"),
                       "'/u/bin/npm' install -g --prefix '/u' --allow-scripts='@openai/codex' '@openai/codex@0.162.0'")
        let claude = item(.selfUpdate(path: "/u/bin/claude", args: "update"), install: "install {version} --force")
        XCTAssertEqual(claude.rollbackCommand(to: "2.1.300"), "'/u/bin/claude' install 2.1.300 --force")
        XCTAssertFalse(item(.selfUpdate(path: "/u/bin/t3", args: "update")).supportsRollback)
        // Factory Droid's standalone install updates and switches versions with its own updater.
        let droid = Probe.parse("CLI\tdroid\tdroid\t/u/.local/bin/droid\t/u/.local/bin/droid\t0.248.0\t\t\t\t0\n")
        let d = try XCTUnwrap(Engine.buildItems(droid, machine: .local, catalog: Catalog.bundled()).first)
        XCTAssertEqual(d.command, "'/u/.local/bin/droid' update")
        XCTAssertEqual(d.rollbackCommand(to: "0.247.0"), "'/u/.local/bin/droid' update --version 0.247.0")
        XCTAssertFalse(item(.cask("cursor")).supportsRollback)
        XCTAssertFalse(item(.npm(bin: "npm", prefix: "/usr", package: "x", tag: "latest", writable: false)).supportsRollback)
        XCTAssertEqual(item(.cask("cursor")).command, "brew upgrade --cask --greedy 'cursor'")

        // Every Mac app script must parse.
        let app = item(.macDirect(appPath: "/Applications/T.app", bundleID: "com.t"))
        XCTAssertTrue(app.supportsRollback)
        let info = LatestInfo(version: "3", url: "https://x/T.zip", sha256: "abc")
        for script in [
            Engine.macStateScript(app: app.path, bundleID: "com.t"),
            Engine.macStageScript(app: app.path, bundleID: "com.t", name: "T", url: "https://x/T.zip", info: info, stage: Engine.stagingPath(app)),
            Engine.macQuitScript(app: app.path, bundleID: "com.t", name: "T"),
            Engine.macWaitUpdaterScript(app: app.path, bundleID: "com.t", name: "T"),
            Engine.macSwapScript(app: app.path, bundleID: "com.t", name: "T", staged: "/tmp/x.app", version: "3", stage: Engine.stagingPath(app),
                                 saved: Engine.savedPath(app), keep: 3),
            Engine.macSwapScript(app: app.path, bundleID: "com.t", name: "T", staged: nil, version: "1", stage: Engine.stagingPath(app),
                                 saved: Engine.savedPath(app), keep: 3),
            Engine.macOpenScript(app: app.path, bundleID: "com.t"),
            Engine.macStateScript(app: app.path, bundleID: "com.t", marker: Engine.swapMarkerPath(app)),
            Engine.macStageScript(app: app.path, bundleID: "com.t", name: "T", url: "x", info: info, stage: Engine.stagingPath(app), local: "/tmp/T.app"),
            Engine.macStageScript(app: app.path, bundleID: "com.t", name: "T", url: "x", info: info, stage: Engine.stagingPath(app), local: "/tmp/T.zip"),
            Engine.macCloneScript(app: app.path, bundleID: "com.t", stage: Engine.stagingPath(app), saved: Engine.savedPath(app)),
            Engine.macDiscardScript(app: app.path, bundleID: "com.t", stage: Engine.stagingPath(app), saved: Engine.savedPath(app), force: true),
            Engine.macSwapScript(app: app.path, bundleID: "com.t", name: "T", staged: "/tmp/x.app", version: "3", stage: Engine.stagingPath(app),
                                 saved: Engine.savedPath(app), keep: 3, expect: "2"),
            Engine.stopShipItScript(app: app.path),
            Engine.macKeepCloneScript(app: app.path, bundleID: "com.t", stage: Engine.stagingPath(app), saved: Engine.savedPath(app), keep: 3),
            Engine.macRecoverScript(marker: Engine.swapMarkerPath(app)),
            Probe.unixScript(Catalog.bundled()),
            Engine.commandScript(Item(machine: Machine(id: "linux-box", name: "linux-box"), os: .linux, defID: "codex-app", name: "ChatGPT", brand: "OpenAI",
                                      isApp: true, path: "chatgpt", method: .deb("chatgpt", passwordless: true)),
                                 "sudo -n apt-get install --only-upgrade -y chatgpt", relaunch: true),
        ] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-n", "-c", "{\n" + script + "\n} </dev/null"]
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, script)
        }
    }

    /// Switches a stand-in app between saved copies, back and forward, inside a throwaway home folder.
    func testSwitchBetweenSavedVersions() async throws {
        let sandbox = try Sandbox()
        let item = sandbox.item(installed: "2")
        let saved = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        try sandbox.makeApp(at: sandbox.app, version: "2")
        // A copy saved by 0.3 sits directly in the folder; it is found and filed under its version.
        try sandbox.makeApp(at: saved.appendingPathComponent("T.app"), version: "1")

        var o = await Engine.installMacApp(item, version: "1", from: .saved, exact: true, relaunch: false, Reporter(), run: sandbox.runner)
        XCTAssertTrue(o.ok, o.message + o.output)
        XCTAssertEqual(o.message, "Switched to 1")
        XCTAssertEqual(o.previous, "2")
        XCTAssertEqual(sandbox.version(sandbox.app), "1")
        XCTAssertEqual(sandbox.version(saved.appendingPathComponent("2/T.app")), "2", "the replaced version is saved")
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.appendingPathComponent("1").path))

        // And forward again.
        o = await Engine.installMacApp(item, version: "2", from: .saved, exact: true, relaunch: false, Reporter(), run: sandbox.runner)
        XCTAssertTrue(o.ok, o.message + o.output)
        XCTAssertEqual(sandbox.version(sandbox.app), "2")
        XCTAssertEqual(sandbox.version(saved.appendingPathComponent("1/T.app")), "1")

        // A version that was never saved is refused and the app is left alone.
        o = await Engine.installMacApp(item, version: "0.9", from: .saved, exact: true, relaunch: false, Reporter(), run: sandbox.runner)
        XCTAssertFalse(o.ok)
        XCTAssertEqual(o.message, "No saved copy of T 0.9 on this machine")
        XCTAssertEqual(sandbox.version(sandbox.app), "2")
    }

    /// Backups are off unless turned on: no copy is left, not even earlier ones of that app or the one made before quitting.
    func testNoBackupsAreKeptWhenTurnedOff() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1")
        var item = sandbox.item(installed: "1")
        let saved = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        try sandbox.makeApp(at: saved.appendingPathComponent("0.9/T.app"), version: "0.9")
        let zip = try sandbox.zippedApp(version: "2")
        item.latest = LatestInfo(version: "2", url: zip.absoluteString)
        let o = await Engine.installMacApp(item, version: "2", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, keep: 0, run: sandbox.runner)
        XCTAssertTrue(o.ok, o.message + "\n" + o.output)
        XCTAssertEqual(sandbox.version(sandbox.app), "2")
        for v in ["0.9", "1"] { XCTAssertFalse(FileManager.default.fileExists(atPath: saved.appendingPathComponent(v).path), "\(v) is gone") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent(Engine.stagingPath(item)).path))
    }

    /// Only the newest `keep` replaced versions stay on disk.
    func testSavedVersionsArePruned() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1")
        var item = sandbox.item(installed: "1")
        for v in ["2", "3", "4"] {
            let zip = try sandbox.zippedApp(version: v)
            item.latest = LatestInfo(version: v, url: zip.absoluteString)
            let o = await Engine.installMacApp(item, version: v, from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                               trust: false, keep: 2, run: sandbox.runner)
            XCTAssertTrue(o.ok, o.message + o.output)
            try await Task.sleep(for: .milliseconds(1100))  // folder times have one-second resolution
        }
        let saved = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: saved.path).sorted(), ["2", "3"])
        XCTAssertEqual(sandbox.version(sandbox.app), "4")
    }

    /// The whole download, check and swap with a stand-in app served from a file:// URL.
    func testMacAppUpdateInstallsAndKeepsBackup() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        let sha = try sandbox.sha256(zip)
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString, sha256: sha)
        // An old saved copy of the version being installed only duplicates it once it's in place.
        let saved = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        try sandbox.makeApp(at: saved.appendingPathComponent("2.0/T.app"), version: "2.0")

        let phases = Box<[String]>([])
        let r = Reporter { text, _ in phases.mutate { $0.append(text) } }
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, r,
                                           trust: false, run: sandbox.runner)
        XCTAssertTrue(o.ok, o.message + "\n" + o.output)
        XCTAssertEqual(o.message, "Updated to 2.0")
        XCTAssertEqual(o.previous, "1.0")
        XCTAssertEqual(sandbox.version(sandbox.app), "2.0")
        XCTAssertEqual(sandbox.version(saved.appendingPathComponent("1.0/T.app")), "1.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.appendingPathComponent("2.0").path), "duplicate of the installed version")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent(Engine.stagingPath(item)).path),
                       "staging is cleaned up")
        let seen = phases.value
        for step in ["Downloading T 2.0", "Checking the download", "Unpacking", "Checking signature", "Installing T 2.0"] {
            XCTAssertTrue(seen.contains(step), "missing step \(step) in \(seen)")
        }
    }

    /// A version the app's own updater (ShipIt, Sparkle) already has ready is used instead of downloading it again.
    /// Its leftovers from older updates are ignored, and its own copy is left where it is.
    func testMacAppUpdateUsesUpdateTheAppAlreadyDownloaded() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let caches = sandbox.home.appendingPathComponent("Library/Caches")
        let ready = caches.appendingPathComponent("com.example.t.ShipIt/update.abc/T.app")
        try sandbox.makeApp(at: ready, version: "2.0")
        try sandbox.makeApp(at: caches.appendingPathComponent("com.example.t/org.sparkle-project.Sparkle/Installation/x/y/T.app"), version: "1.5")
        var item = sandbox.item(installed: "1.0")
        // Nothing to download from: the update has to come from the ready copy.
        item.latest = LatestInfo(version: "2.0", url: "file:///nonexistent/T-2.0.zip")
        let phases = Box<[String]>([])
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false,
                                           Reporter { text, _ in phases.mutate { $0.append(text) } }, trust: false, run: sandbox.runner)
        XCTAssertTrue(o.ok, o.message + "\n" + o.output)
        XCTAssertEqual(o.message, "Updated to 2.0")
        XCTAssertEqual(sandbox.version(sandbox.app), "2.0")
        XCTAssertTrue(phases.value.contains("Using the update T already downloaded"), "\(phases.value)")
        XCTAssertFalse(phases.value.contains { $0.hasPrefix("Downloading") })
        XCTAssertEqual(sandbox.version(ready), "2.0", "the updater's own copy stays")
    }

    /// A ready copy that turns out not to be the right build (say, Sparkle is still patching it) is dropped for a download.
    func testMacAppUpdateDownloadsWhenTheAppsCopyDoesntCheckOut() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let ready = sandbox.home.appendingPathComponent("Library/Caches/com.example.t/org.sparkle-project.Sparkle/Installation/x/y/T.app")
        try sandbox.makeApp(at: ready, version: "2.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString, sha256: try sandbox.sha256(zip))
        let run: Engine.ScriptRunner = { script, timeout, out in
            if script.contains("Using the update") { try? Sandbox.writeInfo(ready, version: "1.9") }
            return await sandbox.runner(script, timeout, out)
        }
        let phases = Box<[String]>([])
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false,
                                           Reporter { text, _ in phases.mutate { $0.append(text) } }, trust: false, run: run)
        XCTAssertTrue(o.ok, o.message + "\n" + o.output)
        XCTAssertEqual(sandbox.version(sandbox.app), "2.0")
        XCTAssertTrue(phases.value.contains("Using the update T already downloaded") && phases.value.contains("Downloading T 2.0"), "\(phases.value)")
    }

    /// electron-updater's downloaded zip is used when its hash is the published one, and ignored otherwise.
    func testMacAppUpdateUsesElectronUpdaterZip() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        let pending = sandbox.home.appendingPathComponent("Library/Caches/t-updater/pending")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: zip, to: pending.appendingPathComponent("T-2.0.zip"))
        let hash = await Shell.run("/bin/bash", ["-c", "openssl dgst -sha512 -binary \(Shell.q(zip.path)) | base64"]).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #"{"fileName":"T-2.0.zip","sha512":"\#(hash)","isAdminRightsRequired":false}"#
            .write(to: pending.appendingPathComponent("update-info.json"), atomically: true, encoding: .utf8)
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "2.0", url: "file:///nonexistent/T-2.0.zip", sha512Base64: hash)
        var o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: sandbox.runner)
        XCTAssertTrue(o.ok, o.message + "\n" + o.output)
        XCTAssertEqual(sandbox.version(sandbox.app), "2.0")

        // A different published hash means it's not that build: download it instead (and fail here, as there's nothing to download).
        try Sandbox.writeInfo(sandbox.app, version: "1.0")
        item.latest = LatestInfo(version: "2.0", url: "file:///nonexistent/T-2.0.zip", sha512Base64: "other")
        o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                       trust: false, run: sandbox.runner)
        XCTAssertFalse(o.ok)
        XCTAssertEqual(o.message.components(separatedBy: ":").first, "Download failed")
    }

    func testItemLockAllowsOneUpdateAtATime() throws {
        let saved = ItemLock.dir
        ItemLock.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-locks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ItemLock.dir); ItemLock.dir = saved }
        let a = try ItemLock.take("local/cursor").get()
        guard case .failure(.busy) = ItemLock.take("local/cursor") else { return XCTFail("a second update of the same tool must wait") }
        XCTAssertNotNil(try? ItemLock.take("local/antigravity").get(), "other tools aren't blocked")
        a.release()
        XCTAssertNotNil(try? ItemLock.take("local/cursor").get())
        // A lock that can't be made stops the update rather than letting it run unlocked.
        let dir = ItemLock.dir
        ItemLock.dir = URL(fileURLWithPath: "/dev/null/locks")
        defer { ItemLock.dir = dir }
        guard case .failure(.failed) = ItemLock.take("local/cursor") else { return XCTFail("must fail closed") }
    }

    /// A swap cut off between its two moves leaves the app missing; it is put back before anything else.
    func testInterruptedSwapIsRecovered() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        var item = sandbox.item(installed: "1.0")
        let kept = sandbox.home.appendingPathComponent(Engine.savedPath(item)).appendingPathComponent("1.0/T.app")
        func interrupt() throws {
            try sandbox.makeApp(at: kept, version: "1.0")
            try? FileManager.default.removeItem(at: sandbox.app)
            let marker = sandbox.home.appendingPathComponent(Engine.swapMarkerPath(item))
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "\(sandbox.app.path)\n\(kept.path)\n\(item.key)\n".write(to: marker, atomically: true, encoding: .utf8)
        }

        // At launch, unless another Update pls holds that tool's lock (its swap may be in progress).
        let savedLocks = ItemLock.dir
        ItemLock.dir = sandbox.home.appendingPathComponent("Locks")
        defer { ItemLock.dir = savedLocks }
        try interrupt()
        let held = try ItemLock.take(item.key).get()
        var restored = await Engine.recoverInterruptedSwaps(home: sandbox.home, run: sandbox.runner)
        XCTAssertEqual(restored, [])
        XCTAssertNil(sandbox.version(sandbox.app))
        held.release()
        restored = await Engine.recoverInterruptedSwaps(home: sandbox.home, run: sandbox.runner)
        XCTAssertEqual(restored, [sandbox.app.path])
        XCTAssertEqual(sandbox.version(sandbox.app), "1.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent(Engine.swapMarkerPath(item)).path))

        // Or by the next update of that app, which then goes ahead.
        try interrupt()
        let zip = try sandbox.zippedApp(version: "2.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString, sha256: try sandbox.sha256(zip))
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: sandbox.runner)
        XCTAssertTrue(o.ok, o.message + "\n" + o.output)
        XCTAssertEqual(o.previous, "1.0")
        XCTAssertEqual(sandbox.version(sandbox.app), "2.0")
        let marker = sandbox.home.appendingPathComponent(Engine.swapMarkerPath(item))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // Cut off while copying to another volume: the app is there but incomplete, so the complete copy goes back.
        try "\(sandbox.app.path)\n\(kept.path)\n\(item.key)\n".write(to: marker, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: sandbox.app.appendingPathComponent("Contents/MacOS/T"))
        restored = await Engine.recoverInterruptedSwaps(home: sandbox.home, run: sandbox.runner)
        XCTAssertEqual(restored, [sandbox.app.path])
        XCTAssertEqual(sandbox.version(sandbox.app), "1.0")

        // If it can't be put back, the marker stays and the next start tries again.
        try interrupt()
        let apps = sandbox.app.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: apps)
        restored = await Engine.recoverInterruptedSwaps(home: sandbox.home, run: sandbox.runner)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: apps)
        XCTAssertEqual(restored, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        restored = await Engine.recoverInterruptedSwaps(home: sandbox.home, run: sandbox.runner)
        XCTAssertEqual(restored, [sandbox.app.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    /// Variants of one app (T3 Code and its Nightly) share a backup folder: each prunes and replaces only its own copies.
    func testVariantsKeepTheirOwnBackups() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1")
        var item = sandbox.item(installed: "1")
        let saved = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        // The other variant's copies, one of them of the version about to be installed.
        for v in ["2", "0.5", "0.6"] { try sandbox.makeApp(at: saved.appendingPathComponent("\(v)/B.app"), version: v) }
        let zip = try sandbox.zippedApp(version: "2")
        item.latest = LatestInfo(version: "2", url: zip.absoluteString)
        let o = await Engine.installMacApp(item, version: "2", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, keep: 1, run: sandbox.runner)
        XCTAssertTrue(o.ok, o.message + "\n" + o.output)
        for v in ["2", "0.5", "0.6"] { XCTAssertNotNil(sandbox.version(saved.appendingPathComponent("\(v)/B.app")), "B \(v) is kept") }
        XCTAssertEqual(sandbox.version(saved.appendingPathComponent("1/T.app")), "1")
    }

    /// An app's own updater that never finishes stops the update instead of having the app swapped under it.
    func testWaitingForTheAppsOwnUpdaterHasADeadline() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1")
        let shipIt = Process()
        shipIt.executableURL = URL(fileURLWithPath: "/bin/bash")
        shipIt.arguments = ["-c", "exec -a \(Shell.q("ShipIt \(sandbox.app.path)/x")) sleep 30"]
        try shipIt.run()
        defer { shipIt.terminate() }
        try await Task.sleep(for: .milliseconds(200))
        let r = await sandbox.runner(Engine.macWaitUpdaterScript(app: sandbox.app.path, bundleID: "com.example.t", name: "T", seconds: 2), 60, nil)
        XCTAssertFalse(r.ok)
        XCTAssertEqual(Engine.failure(r), "T is still installing its own update. Let it finish, then press Retry.")
    }

    /// An open app is only quit once a copy of it is kept for rollback.
    func testMacAppUpdateStopsIfItCantKeepACopy() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString)
        let scripts = Box<[String]>([])
        let runner: Engine.ScriptRunner = { script, timeout, out in
            scripts.mutate { $0.append(script) }
            if script.contains("CLONED") { return await sandbox.runner("echo 'UPFAIL No space left on device' >&2; exit 1", timeout, out) }
            var res = await sandbox.runner(script, timeout, out)
            if script.contains("Downloading") { res.stdout = res.stdout.replacingOccurrences(of: "RUNNING\t0", with: "RUNNING\t1") }
            return res
        }
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: runner)
        XCTAssertFalse(o.ok)
        XCTAssertEqual(o.message, "Couldn't keep a copy of T for rollback, so it wasn't quit or updated: No space left on device")
        XCTAssertFalse(scripts.value.contains { $0.contains("updater_running()") || $0.contains("Installing T") }, "never quit or swapped")
        XCTAssertEqual(sandbox.version(sandbox.app), "1.0")
    }

    /// A feed that points at an older build than the installed one never downgrades the app.
    func testMacAppUpdateRefusesADownloadOlderThanInstalled() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "3.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        var item = sandbox.item(installed: "3.0")
        item.latest = LatestInfo(version: "4.0", url: zip.absoluteString)
        let o = await Engine.installMacApp(item, version: "4.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: sandbox.runner)
        XCTAssertFalse(o.ok)
        XCTAssertEqual(o.message, "The download is T 2.0, not 4.0; nothing was installed")
        XCTAssertEqual(sandbox.version(sandbox.app), "3.0")
    }

    /// A dry run never runs a package manager: only a direct download can be checked without installing.
    func testDryRunInstallsNothing() async throws {
        let dir = ItemLock.dir
        ItemLock.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-locks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: ItemLock.dir); ItemLock.dir = dir }
        let item = Item(machine: .local, os: .mac, defID: "x", name: "X", brand: "X", isApp: false, path: "/x",
                        installed: "1.0", latest: LatestInfo(version: "2.0"), method: .bun(package: "nonexistent-update-pls-test"))
        let o = await Engine.update(item, relaunch: false, reporter: Reporter(), dryRun: true)
        XCTAssertTrue(o.ok)
        XCTAssertFalse(o.changed)
        XCTAssertEqual(o.message, "Would run: bun add -g 'nonexistent-update-pls-test@latest' (dry run, nothing installed)")
    }

    /// A finished job only counts once its machine shows the new version.
    func testJobsAreConfirmedByTheirInstalledVersion() {
        var item = Item(machine: .local, os: .mac, defID: "x", name: "X", brand: "X", isApp: false, path: "/x",
                        installed: "1.0", latest: LatestInfo(version: "3.0"), method: .bun(package: "x"))
        item.state = .available
        let ok = UpdateOutcome(ok: true, message: "Updated", previous: "1.0")
        func fresh(_ v: String) -> Item { var f = item; f.installed = v; f.state = Engine.state(f); return f }
        XCTAssertEqual(Engine.confirm(item, switchedTo: nil, ok, fresh: fresh("3.0"), offline: false).message, "Updated to 3.0")
        XCTAssertEqual(Engine.confirm(item, switchedTo: nil, ok, fresh: fresh("2.0"), offline: false).message, "Updated to 2.0, not 3.0")
        XCTAssertFalse(Engine.confirm(item, switchedTo: nil, ok, fresh: fresh("1.0"), offline: false).ok)
        XCTAssertFalse(Engine.confirm(item, switchedTo: "0.9", ok, fresh: fresh("1.0"), offline: false).ok)
        XCTAssertEqual(Engine.confirm(item, switchedTo: "0.9", ok, fresh: fresh("0.9"), offline: false).message, "Rolled back to 0.9")
        XCTAssertEqual(Engine.confirm(item, switchedTo: nil, ok, fresh: nil, offline: true).message,
                       "Updated (machine went offline before it could be re-checked)")
    }

    func testStagingNeedsFreeSpace() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        let item = sandbox.item(installed: "1.0")
        let info = LatestInfo(version: "2.0", url: zip.absoluteString)
        let r = await sandbox.runner(Engine.macStageScript(app: sandbox.app.path, bundleID: "com.example.t", name: "T", url: zip.absoluteString,
                                                           info: info, stage: Engine.stagingPath(item), trust: false, reserveMB: 1 << 40), 60, nil)
        XCTAssertFalse(r.ok)
        XCTAssertTrue(Engine.failure(r).hasPrefix("Not enough disk space: needs about"), Engine.failure(r))
        XCTAssertFalse(r.combined.contains("Downloading"), "fails before downloading")
    }

    /// GitHub's last answer stands in when it can't answer (here: a repo that doesn't exist).
    func testGitHubLastAnswerIsUsedWhenGitHubRefuses() async throws {
        let saved = GitHubCache.dir
        GitHubCache.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-gh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: GitHubCache.dir); GitHubCache.dir = saved }
        let url = "https://api.github.com/repos/update-pls-test/does-not-exist-\(UUID().uuidString)/releases/latest"
        let body = Data(#"{"tag_name":"v1.2.3"}"#.utf8)
        GitHubCache.save(url, nil, etag: "W/\"x\"", body: body)
        XCTAssertEqual(GitHubCache.load(url, nil)?.etag, "W/\"x\"")
        let got = await LatestResolver.get(url)
        XCTAssertEqual(got, body)
    }

    /// An app that wasn't open is updated in place and stays closed, even with reopening on.
    func testMacAppUpdateLeavesClosedAppClosed() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString, sha256: try sandbox.sha256(zip))
        let opened = Box(false)
        let run: Engine.ScriptRunner = { script, timeout, out in
            if script.contains("open -g") { opened.mutate { $0 = true } }
            return await sandbox.runner(script, timeout, out)
        }
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: true, Reporter(),
                                           trust: false, run: run)
        XCTAssertTrue(o.ok, o.message + "\n" + o.output)
        XCTAssertEqual(sandbox.version(sandbox.app), "2.0")
        XCTAssertFalse(opened.value, "a closed app must not be opened")
    }

    /// An app that already updated itself is left alone: no download, no quit.
    func testMacAppUpdateSkipsWhenAlreadyCurrent() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "3.0")
        var item = sandbox.item(installed: "2.0")
        item.latest = LatestInfo(version: "3.0", url: "file:///nonexistent/T.zip")
        let o = await Engine.installMacApp(item, version: "3.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: sandbox.runner)
        XCTAssertTrue(o.ok)
        XCTAssertEqual(o.message, "Already on 3.0")
        XCTAssertFalse(o.changed)
    }

    /// If the app updates itself while the download runs, the download is thrown away.
    func testMacAppUpdateNoticesSelfUpdateDuringDownload() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString)
        let app = sandbox.app
        let runner: Engine.ScriptRunner = { script, timeout, out in
            if script.contains("Downloading") { try? Sandbox.writeInfo(app, version: "2.0") }
            return await sandbox.runner(script, timeout, out)
        }
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: runner)
        XCTAssertTrue(o.ok, o.output)
        XCTAssertEqual(o.message, "T updated itself to 2.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent(Engine.savedPath(item)).path))
    }

    /// An open app whose own updater replaces it on quit: the version it was on is still kept for rollback.
    func testMacAppUpdateKeepsVersionReplacedByAppsOwnUpdater() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString)
        let app = sandbox.app
        let runner: Engine.ScriptRunner = { script, timeout, out in
            if script.contains("updater_running()") { try? Sandbox.writeInfo(app, version: "2.0") }
            var res = await sandbox.runner(script, timeout, out)
            // Pretend it's open until it is asked to quit.
            if script.contains("Downloading") { res.stdout = res.stdout.replacingOccurrences(of: "RUNNING\t0", with: "RUNNING\t1") }
            return res
        }
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: runner)
        XCTAssertTrue(o.ok, o.output)
        XCTAssertEqual(o.message, "T installed its own update to 2.0")
        XCTAssertEqual(o.previous, "1.0")
        XCTAssertEqual(sandbox.version(sandbox.app), "2.0")
        XCTAssertEqual(sandbox.version(sandbox.home.appendingPathComponent(Engine.savedPath(item)).appendingPathComponent("1.0/T.app")), "1.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent(Engine.stagingPath(item)).path))
    }

    func testMacAppUpdateFailuresSayWhy() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        var item = sandbox.item(installed: "1.0")

        item.latest = LatestInfo(version: "2.0", url: sandbox.home.appendingPathComponent("missing.zip").absoluteString)
        var o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: sandbox.runner)
        XCTAssertFalse(o.ok)
        XCTAssertTrue(o.message.hasPrefix("Download failed: curl: (37)"), o.message)

        let zip = try sandbox.zippedApp(version: "2.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString, sha256: String(repeating: "0", count: 64))
        o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                       trust: false, run: sandbox.runner)
        XCTAssertFalse(o.ok)
        XCTAssertEqual(o.message, "Checksum mismatch: the download isn't what the publisher lists")
        XCTAssertEqual(sandbox.version(sandbox.app), "1.0", "a failed update leaves the app alone")
    }

    func testFailureMessages() {
        XCTAssertEqual(Engine.failure(ShellResult(status: 1, stdout: "==> Unpacking\n", stderr: "ditto: Couldn't read PKZip signature\nUPFAIL Couldn't unpack the download\n")),
                       "Couldn't unpack the download: ditto: Couldn't read PKZip signature")
        let npm = """
        npm error code EACCES
        npm error syscall mkdir
        npm error Error: EACCES: permission denied, mkdir '/usr/lib/node_modules/x'
        npm error A complete log of this run can be found in: /u/.npm/_logs/1.log
        """
        XCTAssertEqual(Engine.failure(ShellResult(status: 243, stdout: "", stderr: npm)),
                       "npm error Error: EACCES: permission denied, mkdir '/usr/lib/node_modules/x'")
        XCTAssertEqual(Engine.failure(ShellResult(status: 2, stdout: "", stderr: "")), "Exited with code 2")
        XCTAssertEqual(Engine.failure(ShellResult(status: 15, stdout: "", stderr: "", timedOut: true)), "Timed out")
    }

    func testReporterProgress() {
        let got = Box<[(String, Double?)]>([])
        let r = Reporter { t, f in got.mutate { $0.append((t, f)) } }
        r.output("==> Downloading Claude 3.6\n")
        r.output("#####          31.")
        r.output("4%\r########     52.0%\r")
        r.output("==> Unpacking\n")
        let seen = got.value
        XCTAssertEqual(seen.map(\.0), ["Downloading Claude 3.6", "Downloading Claude 3.6", "Downloading Claude 3.6", "Unpacking"])
        XCTAssertEqual(seen.map(\.1), [nil, 0.314, 0.52, nil], "a number split across chunks is read whole")
        XCTAssertEqual(Reporter.percent("##O#- 12.5%"), 0.125)
        XCTAssertNil(Reporter.percent("installed 100%"))
    }

    /// A timeout stops the script and everything it started, instead of leaving them running.
    func testShellTimeoutKillsChildren() async throws {
        let marker = "up-test-\(UUID().uuidString)"
        let start = Date()
        let r = await Shell.run("/bin/bash", ["-c", "sleep 300 & exec -a \(marker) sleep 300"], timeout: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        try await Task.sleep(for: .seconds(4))
        let ps = await Shell.run("/bin/ps", ["-axo", "command="])
        XCTAssertFalse(ps.stdout.contains(marker))
    }

    func testShellStreamsOutput() async {
        let chunks = Box("")
        let r = await Shell.run("/bin/bash", ["-c", "echo one; sleep 0.2; echo two >&2"]) { c in chunks.mutate { $0 += c } }
        XCTAssertTrue(r.ok)
        let all = chunks.value
        XCTAssertTrue(all.contains("one") && all.contains("two"))
        XCTAssertEqual(r.stdout, "one\n")
        XCTAssertEqual(r.stderr, "two\n")
    }

    func testDetectOS() {
        XCTAssertEqual(Runner.classify(ShellResult(status: 0, stdout: "Darwin\n", stderr: "")), .os(.mac))
        XCTAssertEqual(Runner.classify(ShellResult(status: 0, stdout: "Linux\n", stderr: "")), .os(.linux))
        XCTAssertEqual(Runner.classify(ShellResult(status: 1, stdout: "", stderr: "'uname' is not recognized as an internal or external command")), .os(.windows))
        XCTAssertEqual(Runner.classify(ShellResult(status: 255, stdout: "", stderr: "ssh: connect to host x port 22: Connection refused")),
                       .offline("ssh: connect to host x port 22: Connection refused"))
        guard case .offline = Runner.classify(ShellResult(status: 127, stdout: "", stderr: "bash: uname: command not found")) else {
            return XCTFail("a broken shell must not be treated as Windows")
        }
    }

    func testLogWritesAndRuns() throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        Log.info("hello\nsecond line")
        Log.error("boom")
        let lines = Log.tail(3)
        XCTAssertTrue(lines[0].hasSuffix("INFO  hello"))
        XCTAssertEqual(lines[1], "    | second line")
        XCTAssertTrue(lines[2].hasSuffix("ERROR boom"))
        let run = Log.newRun("local/cursor")
        Log.appendRun(run, "output\n")
        XCTAssertEqual(try String(contentsOf: run, encoding: .utf8), "output\n")
        XCTAssertTrue(run.lastPathComponent.hasSuffix(" local cursor.log"))
        let again = Log.newRun("local/cursor")
        XCTAssertNotEqual(again, run)
        XCTAssertEqual(try String(contentsOf: run, encoding: .utf8), "output\n", "a second run never empties the first one's file")
    }

    /// Downloads every desktop app in the catalog for this Mac through the real staging script and checks it
    /// the way an update would. Several GB, so only with UPDATEPLS_LIVE=1.
    func testLiveEveryMacAppDownloadsAndVerifies() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UPDATEPLS_LIVE"] == "1", "set UPDATEPLS_LIVE=1 to run")
        let sandbox = try Sandbox()
        let resolver = LatestResolver()
        var arch = "arm64"
        #if arch(x86_64)
        arch = "x86_64"
        #endif
        for def in Catalog.bundled().apps {
            for v in def.mac ?? [] {
                let label = "\(def.id)/\(v.app)"
                guard let info = await resolver.resolve(v.latest, installed: nil, arch: arch) else { XCTFail("\(label): no latest version"); continue }
                guard let url = info.url else { XCTFail("\(label): no download URL"); continue }
                let bid = (try? String(contentsOfFile: "/Applications/\(v.app).app/Contents/Info.plist", encoding: .utf8)) != nil
                    ? Bundle(path: "/Applications/\(v.app).app")?.bundleIdentifier ?? "" : ""
                let fake = sandbox.home.appendingPathComponent("Apps/\(v.app).app").path
                let stage = "Library/Caches/Update pls/Staging/live-\(def.id)"
                // Without a bundle id to match, take the first app in the download.
                let script = Engine.macStageScript(app: fake, bundleID: bid.isEmpty ? "*" : bid, name: v.app, url: url, info: info, stage: stage, trust: false)
                    .replacingOccurrences(of: #"if [ "$(defaults read "$a/Contents/Info" CFBundleIdentifier 2>/dev/null)" = "$BID" ]; then"#,
                                          with: #"if [ "$BID" = "*" ] || [ "$(defaults read "$a/Contents/Info" CFBundleIdentifier 2>/dev/null)" = "$BID" ]; then"#)
                let start = Date()
                let r = await sandbox.runner(script, 1800, nil)
                let f = Engine.fields(r)
                guard r.ok, let staged = f["STAGED"] else { XCTFail("\(label): \(Engine.failure(r))"); continue }
                let sign = await Shell.run("/bin/bash", ["-c", "codesign --verify --deep --strict \(Shell.q(staged)) && spctl --assess --type execute \(Shell.q(staged)) && codesign -dv \(Shell.q(staged)) 2>&1 | sed -n 's/^TeamIdentifier=//p'"], timeout: 600)
                XCTAssertTrue(sign.ok, "\(label): signature/Gatekeeper: \(sign.combined)")
                XCTAssertEqual(f["STAGED_VERSION"].map(Version.clean), Version.clean(info.version), "\(label): download's version differs from the published one")
                print("LIVE \(label): \(info.version) team \(sign.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) sha256:\(info.sha256 != nil) sha512:\(info.sha512Base64 != nil) \(Int(Date().timeIntervalSince(start)))s \(url)")
                _ = await sandbox.runner("rm -rf \"$HOME/\"\(Shell.q(stage))", 60, nil)
            }
        }
    }

    @MainActor
    func testQueueIgnoresRepeatClicksAndKeepsResults() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let previous = UserDefaults.standard.object(forKey: "previousVersions")
        defer { UserDefaults.standard.set(previous, forKey: "previousVersions") }
        UserDefaults.standard.removeObject(forKey: "previousVersions")
        let model = AppModel(autostart: false)
        var a = Item(machine: .local, os: .mac, defID: "a", name: "A", brand: "A", isApp: false, path: "/a",
                     installed: "1.0", latest: LatestInfo(version: "2.0"), method: .bun(package: "a"))
        a.state = .available
        var b = a; b.defID = "b"; b.name = "B"; b.path = "/b"
        model.items = [a, b]
        var runs: [String] = []
        model.perform = { item, _, _, r in
            runs.append(item.key)
            r.phase("Working")
            try? await Task.sleep(for: .milliseconds(200))
            return UpdateOutcome(ok: true, message: "Updated", previous: "1.0")
        }
        // A updates for real; B claims success but is still on the old version afterwards.
        var a2 = a; a2.installed = "2.0"; a2.state = .upToDate
        let found = [a2, b]
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), m.isLocal ? found : []) }
        model.enqueue([(a, .update), (b, .update)])
        model.enqueue([(a, .update)])
        model.updateAll()
        XCTAssertTrue(model.isActive(a) && model.isActive(b))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.queuedMessage(b), "Waiting for A to finish…", "a queued row says what it waits for")
        XCTAssertTrue(model.updatable.isEmpty, "nothing queued can be started again")
        XCTAssertTrue(model.keepsAwake)
        for _ in 0..<50 where model.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(model.keepsAwake)
        XCTAssertEqual(runs, ["local/a", "local/b"], "each tool runs exactly once")
        XCTAssertEqual(model.activity[a.key], .done("Updated to 2.0"))
        XCTAssertEqual(model.activity[b.key], .failed("Still on 1.0 after updating. Updated"))
        XCTAssertEqual(model.previous[a.key], "1.0")
        XCTAssertNil(model.previous[b.key], "an update that didn't take isn't recorded")
        XCTAssertNotNil(model.runFiles[a.key])

        // Results survive the next background check; the failure only clears once the tool is current.
        await model.checkAll(.background)
        XCTAssertEqual(model.activity[b.key], .failed("Still on 1.0 after updating. Updated"))
    }

    /// A slow job (a stalled download) must not leave the jobs before it at "checking…" until it ends.
    @MainActor
    func testEachJobIsConfirmedWithoutWaitingForTheQueue() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let previous = UserDefaults.standard.object(forKey: "previousVersions")
        defer { UserDefaults.standard.set(previous, forKey: "previousVersions") }
        let model = AppModel(autostart: false)
        var a = Item(machine: .local, os: .mac, defID: "a", name: "A", brand: "A", isApp: false, path: "/a",
                     installed: "1.0", latest: LatestInfo(version: "2.0"), method: .bun(package: "a"))
        a.state = .available
        var b = a; b.defID = "b"; b.name = "B"; b.path = "/b"
        var c = a; c.defID = "c"; c.name = "C"; c.path = "/c"
        model.items = [a, b, c]
        model.perform = { item, _, _, _ in
            try? await Task.sleep(for: .milliseconds(item.defID == "b" ? 1500 : 50))
            return UpdateOutcome(ok: true, message: "Updated", previous: "1.0")
        }
        var a2 = a; a2.installed = "2.0"; a2.state = .upToDate
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), m.isLocal ? [a2, b, c] : []) }
        model.enqueue([(a, .update), (b, .update), (c, .update)])
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(model.activity[a.key], .done("Updated to 2.0"), "A is confirmed while B is still running")
        XCTAssertEqual(model.queuedMessage(c), "Waiting for B to finish…", "C names the job it really waits for")
        for _ in 0..<60 where model.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(model.isBusy)
    }

    /// Different package managers on one machine run side by side; the same one never runs twice at once.
    @MainActor
    func testLanesRunDifferentInstallersTogether() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let previous = UserDefaults.standard.object(forKey: "previousVersions")
        defer { UserDefaults.standard.set(previous, forKey: "previousVersions") }
        let model = AppModel(autostart: false)
        func item(_ id: String, _ method: UpdatePls.Method) -> Item {
            var i = Item(machine: .local, os: .mac, defID: id, name: id.uppercased(), brand: id, isApp: false, path: "/\(id)",
                         installed: "1.0", latest: LatestInfo(version: "2.0"), method: method)
            i.state = .available
            return i
        }
        let n1 = item("n1", .npm(bin: "/n1", prefix: "/p", package: "n1", tag: "latest", writable: true))
        let n2 = item("n2", .npm(bin: "/n2", prefix: "/p", package: "n2", tag: "latest", writable: true))
        let app = item("app", .macDirect(appPath: "/Applications/App.app", bundleID: "x.app"))
        let own = item("own", .selfUpdate(path: "/own", args: "update"))
        model.items = [n1, n2, app, own]
        let running = Box(Set<String>()), maxTogether = Box(0), npmTogether = Box(0)
        model.perform = { item, _, _, _ in
            running.mutate { $0.insert(item.defID) }
            let now = running.value
            maxTogether.mutate { $0 = max($0, now.count) }
            npmTogether.mutate { $0 = max($0, now.filter { $0.hasPrefix("n") }.count) }
            try? await Task.sleep(for: .milliseconds(300))
            running.mutate { $0.remove(item.defID) }
            return UpdateOutcome(ok: true, message: "Updated", previous: "1.0")
        }
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), []) }
        let start = Date()
        model.enqueue([(n1, .update), (n2, .update), (app, .update), (own, .update)])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.queuedMessage(n2), "Waiting for N1 to finish…", "a queued row names the job in its own lane")
        for _ in 0..<60 where model.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(maxTogether.value, 3, "npm, the app download and the tool's own updater run at once")
        XCTAssertEqual(npmTogether.value, 1, "npm never runs twice at once")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "two rounds of 300 ms, not four")
        XCTAssertEqual(AppModel.lane(n1), AppModel.lane(n2))
        XCTAssertNotEqual(AppModel.lane(own), AppModel.lane(item("own2", .selfUpdate(path: "/own2", args: "update"))))
    }

    /// A tool that wants a sign-in first is left out of Update all, so it doesn't fail every time, until it updates.
    @MainActor
    func testSignInFailuresAreHeldOutOfUpdateAll() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let before = UserDefaults.standard.object(forKey: "waitingForSignIn")
        defer { UserDefaults.standard.set(before, forKey: "waitingForSignIn") }
        UserDefaults.standard.removeObject(forKey: "waitingForSignIn")
        let model = AppModel(autostart: false)
        var a = Item(machine: .local, os: .mac, defID: "cursor-agent", name: "Cursor Agent", brand: "Cursor", isApp: false, path: "/a",
                     installed: "1.0", latest: LatestInfo(version: "2.0"), method: .selfUpdate(path: "/a", args: "update"))
        a.state = .available
        model.items = [a]
        let signedIn = Box(false)
        model.perform = { _, _, _, _ in
            signedIn.value ? UpdateOutcome(ok: true, message: "Updated", previous: "1.0")
                : .fail(Engine.failure(ShellResult(status: 1, stdout: "", stderr: "Error: Update failed: [unauthenticated] Error")))
        }
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), [a]) }
        XCTAssertEqual(model.pendingUpdates.map(\.key), [a.key])
        model.updateAll()
        for _ in 0..<40 where model.isBusy { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(model.waitingForSignIn.contains(a.key))
        XCTAssertTrue(model.pendingUpdates.isEmpty, "not in Update all or the icon's count")
        XCTAssertEqual(AppModel(autostart: false).waitingForSignIn, [a.key], "remembered after a restart")
        // Its own button still runs it; once it works it's back in Update all.
        signedIn.mutate { $0 = true }
        model.update(a)
        for _ in 0..<40 where model.isBusy { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(model.waitingForSignIn.isEmpty)
    }

    /// Each app is reopened after its update or left closed, by its own choice or else the default.
    @MainActor
    func testReopenChoicesReachTheUpdate() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let keys = ["dontReopenApps", "reopenChoices", "previousVersions"]
        let before = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (k, v) in zip(keys, before) { UserDefaults.standard.set(v, forKey: k) } }
        UserDefaults.standard.removeObject(forKey: "dontReopenApps")
        UserDefaults.standard.removeObject(forKey: "reopenChoices")
        let model = AppModel(autostart: false)
        func app(_ id: String, isApp: Bool = true) -> Item {
            var i = Item(machine: .local, os: .mac, defID: id, name: id, brand: id, isApp: isApp, path: "/nonexistent/\(id).app",
                         installed: "1.0", latest: LatestInfo(version: "2.0"), method: .selfUpdate(path: "/\(id)", args: "update"))
            i.state = .available
            return i
        }
        let a = app("a"), b = app("b"), cli = app("cli", isApp: false)
        model.items = [a, b, cli]
        let seen = Box<[String: Bool]>([:])
        model.perform = { item, _, relaunch, _ in seen.mutate { $0[item.key] = relaunch }; return .fail("not really") }
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), [a, b, cli]) }
        func runAll() async throws -> [String: Bool] {
            seen.mutate { $0 = [:] }
            model.items = [a, b, cli]
            model.updateAll()
            for _ in 0..<80 where model.isBusy { try await Task.sleep(for: .milliseconds(25)) }
            return seen.value
        }
        XCTAssertTrue(model.reopenApps, "apps reopen by default, as before")
        model.setReopens(b, false)
        let first = try await runAll()
        XCTAssertEqual(first, [a.key: true, b.key: false, cli.key: true])
        XCTAssertFalse(AppModel(autostart: false).reopens(b), "remembered after a restart")
        // With the default off, only the apps picked to reopen are opened again.
        model.reopenApps = false
        model.setReopens(a, true)
        model.setReopens(b, false)
        XCTAssertEqual(model.reopenChoices, [a.key: true], "a choice matching the default isn't kept")
        let second = try await runAll()
        XCTAssertEqual(second, [a.key: true, b.key: false, cli.key: true])
    }

    /// Pressing Update with a row's old copy just after its update ended mustn't run it again.
    @MainActor
    func testStalePressAfterAnUpdateDoesNothing() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let previous = UserDefaults.standard.object(forKey: "previousVersions")
        defer { UserDefaults.standard.set(previous, forKey: "previousVersions") }
        let model = AppModel(autostart: false)
        var a = Item(machine: .local, os: .mac, defID: "a", name: "A", brand: "A", isApp: false, path: "/a",
                     installed: "1.0", latest: LatestInfo(version: "2.0"), method: .selfUpdate(path: "/a", args: "update"))
        a.state = .available
        model.items = [a]
        let runs = Box(0)
        model.perform = { _, _, _, _ in runs.mutate { $0 += 1 }; return UpdateOutcome(ok: true, message: "Updated", previous: "1.0") }
        var a2 = a; a2.installed = "2.0"; a2.state = .upToDate
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), [a2]) }
        model.update(a)
        for _ in 0..<40 where model.isBusy { try await Task.sleep(for: .milliseconds(25)) }
        model.update(a)
        model.updateAll()
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(runs.value, 1)
    }

    /// Aliases that reach the same machine (one per key, say) show as one machine with the others as fallbacks.
    func testSSHAliasesForOneMachineShowAsOne() {
        let hosts = ["old-mac", "rog-clipbubble", "rog-t3", "rog-workstation", "pi"]
        let targets = ["old-mac": "rohit@100.87.144.62:22", "rog-clipbubble": "rohit@100.104.83.65:22", "rog-t3": "rohit@100.104.83.65:22",
                       "rog-workstation": "rohit@100.104.83.65:22", "pi": "pi@100.104.83.65:22"]
        // Nothing preferred yet: the first turned-on alias leads, the rest are fallbacks; another user is another machine.
        var m = SSHConfig.machines(hosts: hosts, disabled: ["old-mac"], targets: targets, preferred: [:])
        XCTAssertEqual(m.map(\.id), ["rog-clipbubble", "pi"])
        XCTAssertEqual(m[0].fallbacks, ["rog-t3", "rog-workstation"])
        // The alias that worked last leads.
        m = SSHConfig.machines(hosts: hosts, disabled: [], targets: targets, preferred: ["rohit@100.104.83.65:22": "rog-workstation"])
        XCTAssertEqual(m.map(\.id), ["old-mac", "rog-workstation", "pi"])
        XCTAssertEqual(m[1].fallbacks, ["rog-clipbubble", "rog-t3"])
        // An alias turned off is never used, preferred or not.
        m = SSHConfig.machines(hosts: hosts, disabled: ["rog-workstation", "rog-clipbubble"], targets: targets, preferred: ["rohit@100.104.83.65:22": "rog-workstation"])
        XCTAssertEqual(m.map(\.id), ["old-mac", "rog-t3", "pi"])
        XCTAssertEqual(m[1].fallbacks, [])
        // Machines are told apart by alias only.
        XCTAssertEqual(Machine(id: "a", name: "a", fallbacks: ["b"]), Machine(id: "a", name: "a"))
    }

    func testRunningRowShowsTimeAndQuietSpells() {
        XCTAssertNil(ItemRow.timing(nil))
        XCTAssertNil(ItemRow.timing((elapsed: 9, quiet: 9)), "short steps show no clock")
        XCTAssertEqual(ItemRow.timing((elapsed: 65, quiet: 20)), " · 1:05")
        XCTAssertEqual(ItemRow.timing((elapsed: 160, quiet: 110)), " · 2:40, quiet 1:50")
    }

    /// Runs Update all through the menu's own model on this Mac's real apps, pressing the buttons again
    /// throughout, and prints every row change. It really updates them, so only with UPDATEPLS_LIVE_UPDATE=1.
    /// Anything from Claude is left alone.
    @MainActor
    func testLiveUpdateAllThroughTheMenuModel() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UPDATEPLS_LIVE_UPDATE"] == "1", "set UPDATEPLS_LIVE_UPDATE=1 to run")
        let model = AppModel(autostart: false)
        model.askBeforeQuitting = false
        model.disabledHosts = Set(SSHConfig.hosts())
        await model.checkAll()
        model.excluded = Set(model.items.filter { $0.defID.contains("claude") }.map(\.key))
        let targets = model.updatable
        try XCTSkipIf(targets.isEmpty, "nothing to update")
        let wasOpen = Set(targets.filter { $0.isApp && !LocalApps.instances($0.path).isEmpty }.map(\.key))
        print("LIVE targets: \(targets.map { "\($0.key) \($0.installed ?? "?") -> \($0.latest?.version ?? "?")" }), open: \(wasOpen.sorted())")
        var runs: [String: Int] = [:]
        let real = model.perform
        model.perform = { item, job, relaunch, r in
            runs[item.key, default: 0] += 1
            return await real(item, job, relaunch, r)
        }
        let start = Date()
        func t() -> String { String(format: "%6.1fs", Date().timeIntervalSince(start)) }
        model.updateAll()
        var shown: [String: String] = [:]
        while model.isBusy && Date().timeIntervalSince(start) < 1800 {
            model.updateAll()
            for item in targets { model.update(item) }
            for (key, a) in model.activity {
                let line: String = switch a {
                case .queued: "queued"
                case let .running(text, f): f.map { "\(text) \(Int($0 * 10) * 10)%" } ?? text
                case let .checking(m): "checking: \(m)"
                case let .done(m): "DONE \(m)"
                case let .failed(m): "FAILED \(m)"
                }
                if shown[key] != line { print("LIVE \(t()) \(key): \(line)"); shown[key] = line }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        print("LIVE \(t()) finished")
        for item in targets {
            XCTAssertEqual(runs[item.key], 1, "\(item.key) ran \(runs[item.key] ?? 0) times")
            guard case let .done(message) = model.activity[item.key] else {
                XCTFail("\(item.key): \(String(describing: model.activity[item.key]))"); continue
            }
            let now = model.items.first { $0.key == item.key }
            XCTAssertEqual(now?.state, .upToDate, "\(item.key): \(message)")
            if wasOpen.contains(item.key) {
                XCTAssertFalse(LocalApps.instances(item.path).isEmpty, "\(item.key) wasn't reopened")
            } else if item.isApp {
                XCTAssertTrue(LocalApps.instances(item.path).isEmpty, "\(item.key) was closed but got opened")
            }
        }
    }

    func testRollbackHoldIsLiftedOnlyWhenItsOwn() {
        let d = UserDefaults.standard
        let keys = ["previousVersions", "excludedFromUpdateAll", "heldBackByRollback"]
        let saved = keys.map { d.object(forKey: $0) }
        defer { for (k, v) in zip(keys, saved) { d.set(v, forKey: k) } }
        for k in keys { d.removeObject(forKey: k) }
        var a = Item(machine: .local, os: .mac, defID: "a", name: "A", brand: "A", isApp: false, path: "/a",
                     installed: "2.0", latest: LatestInfo(version: "2.0"), method: .bun(package: "a"))
        a.state = .upToDate
        var b = a; b.defID = "b"
        let ok = UpdateOutcome(ok: true, message: "Installed 1.0", previous: "2.0")

        // A rollback holds A back; switching or updating back to the latest lifts it.
        XCTAssertEqual(History.record(a, switchedTo: "1.0", ok), .added)
        XCTAssertEqual(History.excluded, ["local/a"])
        XCTAssertEqual(History.previous["local/a"], "2.0")
        XCTAssertEqual(History.record(a, UpdateOutcome(ok: true, message: "Updated", previous: "1.0")), .lifted)
        XCTAssertEqual(History.excluded, [])
        XCTAssertEqual(History.record(a, switchedTo: "1.0", ok), .added)
        XCTAssertEqual(History.record(a, switchedTo: "2.0", ok), .lifted)

        // B was skipped by hand: neither a rollback nor getting back to the latest touches that.
        d.set(["local/b"], forKey: "excludedFromUpdateAll")
        XCTAssertNil(History.record(b, switchedTo: "1.0", ok))
        XCTAssertNil(History.record(b, UpdateOutcome(ok: true, message: "Updated")))
        XCTAssertEqual(History.excluded, ["local/b"])

        // Taking over a rollback's skip by hand makes it stick.
        XCTAssertEqual(History.record(a, switchedTo: "1.0", ok), .added)
        History.clearHold("local/a")
        XCTAssertNil(History.record(a, UpdateOutcome(ok: true, message: "Updated")))
        XCTAssertEqual(History.excluded, ["local/a", "local/b"])
        XCTAssertNil(History.record(a, switchedTo: "1.0", .fail("nope")))

        // With the latest unknown (lookup failed), a switch holds the tool, and never lifts a hold.
        var c = a; c.defID = "c"; c.latest = nil
        XCTAssertEqual(History.record(c, switchedTo: "1.0", ok), .added)
        XCTAssertNil(History.record(c, switchedTo: "0.9", ok))
        XCTAssertTrue(History.excluded.contains("local/c"))
    }

    /// Retry repeats the job that failed (here a rollback), and disabled machines are left out of Update all.
    @MainActor
    func testRetryRepeatsTheFailedJob() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let model = AppModel(autostart: false)
        var a = Item(machine: .local, os: .mac, defID: "a", name: "A", brand: "A", isApp: false, path: "/a",
                     installed: "2.0", latest: LatestInfo(version: "2.0"), method: .bun(package: "a"))
        a.state = .upToDate
        model.items = [a]
        let jobs = Box<[AppModel.Job]>([])
        model.perform = { _, job, _, _ in jobs.mutate { $0.append(job) }; return .fail("network down") }
        let found = [a]
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), found) }
        model.enqueue([(a, .install("1.0", .published))])
        for _ in 0..<50 where model.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.activity[a.key], .failed("network down"))
        XCTAssertTrue(model.canRetry(a), "a failed rollback can be retried even though there's no update")
        model.retry(a)
        for _ in 0..<50 where model.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(jobs.value, [.install("1.0", .published), .install("1.0", .published)])

        let host = Machine(id: "elsewhere", name: "elsewhere")
        var remote = a; remote.machine = host; remote.latest = LatestInfo(version: "3.0"); remote.state = .available
        model.hosts = [host.id]
        model.disabledHosts = []
        defer { model.disabledHosts = [] }
        model.items = [remote]
        XCTAssertEqual(model.pendingUpdates.map(\.key), ["elsewhere/a"])
        model.disabledHosts = [host.id]
        XCTAssertTrue(model.pendingUpdates.isEmpty)
    }

    func testChangedPart() {
        XCTAssertEqual(ItemRow.changedPart(of: "0.1.1-nightly.20261019.3373", from: "0.1.1-nightly.20261019.3360"), "3373")
        XCTAssertEqual(ItemRow.changedPart(of: "0.1.1-nightly.20261020.3380", from: "0.1.1-nightly.20261019.3360"), "20261020.3380")
        XCTAssertEqual(ItemRow.changedPart(of: "2.1.304", from: "2.1.303"), "2.1.304")
    }

    /// A CLI wrapper script that delegates directly to a macOS `.app` bundle (like T3 Code's bundled `t3`)
    /// is detected as `.bundledWithApp` instead of failing verification on every Update all.
    func testBundledAppCLIWrapperDetected() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("up-bundled-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let wrapper = bin.appendingPathComponent("t3")
        try """
        #!/bin/sh
        if [ "$1" = "--version" ]; then echo "t3 v0.1.12-nightly.20261123.5151"; exit 0; fi
        app='/Applications/T3 Code (Nightly).app/Contents/MacOS/T3 Code (Nightly)'
        exec "$app" "$@"
        """.write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)

        let script = Probe.unixPrelude(cachedPath: bin.path + ":/usr/bin:/bin") + Probe.unixFunctions + "up_cli t3 t3\n"
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "{\n" + script + "\n} </dev/null"]
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()

        let parsed = Probe.parse(text)
        XCTAssertEqual(parsed.clis.first?.bundledApp, "/Applications/T3 Code (Nightly).app")
        XCTAssertFalse(parsed.resolvedPath.isEmpty)
        let items = Engine.buildItems(parsed, machine: .local, catalog: Catalog.bundled())
        let t3 = try XCTUnwrap(items.first { $0.defID == "t3" })
        XCTAssertEqual(t3.method, .bundledWithApp(appPath: "/Applications/T3 Code (Nightly).app", appName: "T3 Code (Nightly)"))
        XCTAssertFalse(t3.canUpdate)
    }

    /// Targeted single-item verification scripts parse cleanly for CLI, Mac app, and Linux deb items.
    func testVerifyScriptsParseAndRun() throws {
        let cat = Catalog.bundled()
        let cliItem = Item(machine: .local, os: .mac, defID: "claude-code", name: "Claude Code", brand: "Claude",
                           isApp: false, path: "/opt/homebrew/bin/claude", installed: "2.1.330", method: .selfUpdate(path: "/opt/homebrew/bin/claude", args: "update"))
        let appItem = Item(machine: .local, os: .mac, defID: "cursor", name: "Cursor", brand: "Cursor",
                           isApp: true, path: "/Applications/Cursor.app", installed: "3.31.11", method: .macDirect(appPath: "/Applications/Cursor.app", bundleID: "com.todesktop.x"))
        let debItem = Item(machine: Machine(id: "linux", name: "linux"), os: .linux, defID: "cursor", name: "Cursor", brand: "Cursor",
                           isApp: true, path: "cursor", installed: "3.31.11", method: .deb("cursor", passwordless: true))
        for item in [cliItem, appItem, debItem] {
            let script = Probe.verifyScript(for: item, catalog: cat, cachedPath: "/usr/bin:/bin")
            XCTAssertFalse(script.contains("up_login_path"), "cached path skips login shell spawn")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-n", "-c", "{\n" + script + "\n} </dev/null"]
            try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, script)
        }
    }

    /// Cancelling a queued or running update stops it cleanly without marking it as failed.
    @MainActor
    func testCancelQueuedAndRunningJobs() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let model = AppModel(autostart: false)
        var a = Item(machine: .local, os: .mac, defID: "a", name: "A", brand: "A", isApp: false, path: "/a",
                     installed: "1.0", latest: LatestInfo(version: "2.0"), method: .bun(package: "a"))
        a.state = .available
        var b = a; b.defID = "b"; b.name = "B"; b.path = "/b"
        model.items = [a, b]
        model.perform = { _, _, _, r in
            r.phase("Downloading")
            let res = await Shell.run("/bin/sleep", ["30"], timeout: 60)
            return res.cancelled ? .cancelledOutcome() : UpdateOutcome(ok: true, message: "Updated")
        }
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), [a, b]) }
        model.enqueue([(a, .update), (b, .update)])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(model.canCancel(a))
        XCTAssertTrue(model.canCancel(b))
        // Cancel queued B first, then running A.
        model.cancel(b)
        XCTAssertNil(model.activity[b.key])
        model.cancel(a)
        for _ in 0..<60 where model.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(model.isBusy)
        XCTAssertNil(model.activity[a.key], "cancelled job clears its row cleanly")
        XCTAssertEqual(model.failedCount, 0)
    }

    /// Multiple Mac app downloads run in parallel lanes, while `SwapGate` serializes swaps and `macSwapScript` stops ShipIt.
    func testMacDirectAppsUseParallelLanesAndStopShipIt() {
        let a = Item(machine: .local, os: .mac, defID: "claude-desktop", name: "Claude Desktop", brand: "Claude",
                     isApp: true, path: "/Applications/Claude.app", installed: "1.0", method: .macDirect(appPath: "/Applications/Claude.app", bundleID: "com.anthropic.claudefordesktop"))
        let b = Item(machine: .local, os: .mac, defID: "cursor", name: "Cursor", brand: "Cursor",
                     isApp: true, path: "/Applications/Cursor.app", installed: "1.0", method: .macDirect(appPath: "/Applications/Cursor.app", bundleID: "com.todesktop.x"))
        XCTAssertNotEqual(AppModel.lane(a), AppModel.lane(b), "direct Mac apps download in parallel lanes")
        let swap = Engine.macSwapScript(app: a.path, bundleID: "com.anthropic.claudefordesktop", name: a.name, staged: "/tmp/x.app",
                                        version: "2.0", stage: Engine.stagingPath(a), saved: Engine.savedPath(a), keep: 3)
        XCTAssertTrue(swap.contains("up_stop_shipit"))
        XCTAssertTrue(swap.contains("launchctl bootout"))
        XCTAssertNotNil(Engine.releaseNotesURL(for: a, catalog: Catalog.bundled()))
    }

    /// Backup storage stats and pruning work cleanly in a sandboxed home directory.
    func testBackupStatsAndPrune() throws {
        let sandbox = try Sandbox()
        let saved = sandbox.home.appendingPathComponent(Engine.backupsDir).appendingPathComponent("cursor")
        for (idx, v) in ["1.0", "2.0", "3.0"].enumerated() {
            let dir = saved.appendingPathComponent(v)
            try sandbox.makeApp(at: dir.appendingPathComponent("Cursor.app"), version: v)
            let date = Date(timeIntervalSinceNow: TimeInterval(idx * 60))
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: dir.path)
        }
        let before = Engine.backupStats(home: sandbox.home)
        XCTAssertEqual(before.apps, 1)
        XCTAssertEqual(before.versions, 3)
        XCTAssertGreaterThan(before.bytes, 0)
        let removed = Engine.pruneBackups(keep: 1, home: sandbox.home)
        XCTAssertEqual(removed, .success(2))
        let after = Engine.backupStats(home: sandbox.home)
        XCTAssertEqual(after.versions, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: saved.path), ["3.0"])
    }

    /// Open-app updates present an inline confirmation inside the popover when `askBeforeQuitting` is enabled.
    @MainActor
    func testInlineQuitConfirmationFlow() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let askBefore = UserDefaults.standard.object(forKey: "dontAskBeforeQuitting")
        defer { UserDefaults.standard.set(askBefore, forKey: "dontAskBeforeQuitting") }
        let model = AppModel(autostart: false)
        model.askBeforeQuitting = true
        var remoteApp = Item(machine: Machine(id: "srv", name: "srv"), os: .linux, defID: "cursor", name: "Cursor", brand: "Cursor",
                             isApp: true, path: "cursor", installed: "1.0", latest: LatestInfo(version: "2.0"),
                             method: .deb("cursor", passwordless: true), running: true, state: .available)
        model.hosts = ["srv"]
        model.disabledHosts = []
        model.items = [remoteApp]
        let ran = Box(false)
        model.perform = { _, _, _, _ in ran.mutate { $0 = true }; return UpdateOutcome(ok: true, message: "Updated") }
        let updatedRemote: Item = { var x = remoteApp; x.installed = "2.0"; x.state = .upToDate; return x }()
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .linux, state: .online), [updatedRemote]) }

        model.update(model.items[0])
        XCTAssertEqual(model.pendingQuit?.openNames, ["Cursor on srv"])
        XCTAssertFalse(ran.value)

        model.cancelPendingQuit()
        XCTAssertNil(model.pendingQuit)
        XCTAssertFalse(ran.value)

        model.update(model.items[0])
        model.confirmPendingQuit(dontAskAgain: false)
        XCTAssertNil(model.pendingQuit)
        for _ in 0..<40 where model.isBusy { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(ran.value)
    }


    // MARK: 0.5.7: fixes from the 0.5.6 audit

    /// The feed advertises 4 but serves 2; the app updates itself to 3 as it quits. Nothing older than what is
    /// installed now is ever swapped in, and the version it updated itself from is still kept.
    func testDownloadOlderThanTheAppsOwnUpdateIsNotInstalled() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "4.0", url: zip.absoluteString)
        let app = sandbox.app
        let runner: Engine.ScriptRunner = { script, timeout, out in
            if script.contains("updater_running()") { try? Sandbox.writeInfo(app, version: "3.0") }
            var res = await sandbox.runner(script, timeout, out)
            if script.contains("Downloading") { res.stdout = res.stdout.replacingOccurrences(of: "RUNNING\t0", with: "RUNNING\t1") }
            return res
        }
        let o = await Engine.installMacApp(item, version: "4.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: runner)
        XCTAssertFalse(o.ok, o.message)
        XCTAssertTrue(o.message.contains("isn't newer"), o.message)
        XCTAssertEqual(sandbox.version(sandbox.app), "3.0", "never downgraded")
        XCTAssertEqual(sandbox.version(sandbox.home.appendingPathComponent(Engine.savedPath(item)).appendingPathComponent("1.0/T.app")), "1.0")
    }

    /// The swap itself refuses to run if the installed version is no longer the one the update was checked against.
    func testSwapRefusesWhenTheInstalledVersionChanged() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let item = sandbox.item(installed: "1.0")
        let staged = sandbox.home.appendingPathComponent(Engine.stagingPath(item)).appendingPathComponent("x/T.app")
        try sandbox.makeApp(at: staged, version: "2.0")
        let res = await sandbox.runner(Engine.macSwapScript(app: sandbox.app.path, bundleID: "com.example.t", name: "T", staged: staged.path,
                                                            version: "2.0", stage: Engine.stagingPath(item), saved: Engine.savedPath(item),
                                                            keep: 3, trust: false, expect: "0.9"), 60, nil)
        XCTAssertFalse(res.ok)
        XCTAssertTrue(Engine.failure(res).contains("changed to 1.0"), Engine.failure(res))
        XCTAssertEqual(sandbox.version(sandbox.app), "1.0")
    }

    /// If the app's own updater is still busy when Update pls gives up waiting, the copy made before quitting is
    /// kept: that updater is about to replace the version it holds.
    func testSlowSelfUpdateKeepsTheCopyMadeBeforeQuitting() async throws {
        let sandbox = try Sandbox()
        try sandbox.makeApp(at: sandbox.app, version: "1.0")
        let zip = try sandbox.zippedApp(version: "2.0")
        var item = sandbox.item(installed: "1.0")
        item.latest = LatestInfo(version: "2.0", url: zip.absoluteString)
        let runner: Engine.ScriptRunner = { script, timeout, out in
            if script.contains("updater_running()") {
                return ShellResult(status: 1, stdout: "", stderr: "UPFAIL T is still installing its own update. Let it finish, then press Retry.")
            }
            var res = await sandbox.runner(script, timeout, out)
            if script.contains("Downloading") { res.stdout = res.stdout.replacingOccurrences(of: "RUNNING\t0", with: "RUNNING\t1") }
            return res
        }
        let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: false, Reporter(),
                                           trust: false, run: runner)
        XCTAssertFalse(o.ok)
        XCTAssertEqual(sandbox.version(sandbox.home.appendingPathComponent(Engine.savedPath(item)).appendingPathComponent("1.0/T.app")), "1.0")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.home.appendingPathComponent(Engine.stagingPath(item)).path))
    }

    /// Cancel is honoured until the job commits (about to quit or replace an app), and refused after.
    @MainActor
    func testCancelIsRefusedOnceAJobCommits() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let model = AppModel(autostart: false)
        var a = Item(machine: .local, os: .mac, defID: "a", name: "A", brand: "A", isApp: false, path: "/a",
                     installed: "1.0", latest: LatestInfo(version: "2.0"), method: .bun(package: "a"))
        a.state = .available
        let finished = Box(false)
        model.items = [a]
        model.perform = { _, _, _, r in
            r.phase("Downloading")
            try? await Task.sleep(for: .milliseconds(300))
            guard r.commit() else { return .cancelledOutcome() }
            r.phase("Installing")
            _ = await Shell.run("/bin/sleep", ["0.5"], timeout: 10)
            finished.mutate { $0 = true }
            return UpdateOutcome(ok: true, message: "Updated", changed: false)
        }
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), [a]) }
        model.enqueue([(a, .update)])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(model.canCancel(a))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(model.canCancel(a), "past the point of no return")
        model.cancel(a)
        for _ in 0..<60 where model.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(finished.value, "a committed job runs to the end")
        if case .done? = model.activity[a.key] {} else { XCTFail("expected done, got \(String(describing: model.activity[a.key]))") }
    }

    /// A cancelled waiter leaves the swap line at once, and the gate passes straight to the next in line.
    func testSwapGateCancelledWaiterLeavesTheLine() async throws {
        let gate = SwapGate()
        let m = "gate-test"
        let first = await gate.acquire(machineID: m)
        XCTAssertTrue(first)
        let waiter = Task { await gate.acquire(machineID: m) }
        try await Task.sleep(for: .milliseconds(50))
        waiter.cancel()
        let cancelled = await waiter.value
        XCTAssertFalse(cancelled)
        let next = Task { await gate.acquire(machineID: m) }
        try await Task.sleep(for: .milliseconds(50))
        await gate.release(machineID: m)
        let got = await next.value
        XCTAssertTrue(got)
        let busy = await gate.isBusy(m)
        XCTAssertTrue(busy, "handed over, never free in between")
        await gate.release(machineID: m)
        let free = await gate.isBusy(m)
        XCTAssertFalse(free)
    }

    /// Cleanup keeps each variant's own copies, never deletes anything through a symlink, and waits for swaps.
    func testPruneKeepsVariantsApartAndNeverFollowsSymlinks() throws {
        let sandbox = try Sandbox()
        let fm = FileManager.default
        let root = sandbox.home.appendingPathComponent(Engine.backupsDir)
        let t3 = root.appendingPathComponent("t3code")
        try sandbox.makeApp(at: t3.appendingPathComponent("1.0/T3 Code.app"), version: "1.0")
        try sandbox.makeApp(at: t3.appendingPathComponent("2.0-nightly/T3 Code (Nightly).app"), version: "2.0-nightly")
        try sandbox.makeApp(at: t3.appendingPathComponent("3.0-nightly/T3 Code (Nightly).app"), version: "3.0-nightly")
        for (i, v) in ["1.0", "2.0-nightly", "3.0-nightly"].enumerated() {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: TimeInterval(i * 60))], ofItemAtPath: t3.appendingPathComponent(v).path)
        }
        // A link to somewhere else entirely, laid out like saved versions.
        let outside = sandbox.home.appendingPathComponent("Archive")
        try sandbox.makeApp(at: outside.appendingPathComponent("1.0/Keep.app"), version: "1.0")
        try fm.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)

        // A swap in progress: nothing is touched.
        let markers = sandbox.home.appendingPathComponent(Engine.swapMarkersDir)
        try fm.createDirectory(at: markers, withIntermediateDirectories: true)
        try "x".write(to: markers.appendingPathComponent("t3code-T3 Code.app"), atomically: true, encoding: .utf8)
        XCTAssertEqual(Engine.pruneBackups(keep: 0, home: sandbox.home), .failure(.updating))
        try fm.removeItem(at: markers.appendingPathComponent("t3code-T3 Code.app"))

        XCTAssertEqual(Engine.pruneBackups(keep: 1, home: sandbox.home), .success(1))
        XCTAssertTrue(fm.fileExists(atPath: t3.appendingPathComponent("1.0/T3 Code.app").path), "stable keeps its only copy")
        XCTAssertTrue(fm.fileExists(atPath: t3.appendingPathComponent("3.0-nightly/T3 Code (Nightly).app").path))
        XCTAssertFalse(fm.fileExists(atPath: t3.appendingPathComponent("2.0-nightly").path))
        let item = Item(machine: .local, os: .mac, defID: "t3code", name: "T3 Code (Nightly)", brand: "T3", isApp: true,
                        path: "/Applications/T3 Code (Nightly).app", method: .macDirect(appPath: "/Applications/T3 Code (Nightly).app", bundleID: "x"))
        XCTAssertEqual(Engine.savedVersions(of: item, home: sandbox.home), ["3.0-nightly"])

        XCTAssertEqual(Engine.pruneBackups(keep: 0, home: sandbox.home), .success(2))
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("1.0/Keep.app").path), "never through a symlink")
        XCTAssertEqual(Engine.backupStats(home: sandbox.home).versions, 0)
    }

    /// An update that says it worked, after which the tool can't be found or read, isn't reported as done.
    func testUpdateWithoutAReadableVersionIsNotConfirmed() {
        let item = Item(machine: .local, os: .mac, defID: "x", name: "X", brand: "X", isApp: false, path: "/x", installed: "1.0", method: .bun(package: "x"))
        let ok = UpdateOutcome(ok: true, message: "Updated")
        XCTAssertFalse(Engine.confirm(item, switchedTo: nil, ok, fresh: nil, offline: false).ok)
        var unread = item; unread.installed = nil
        XCTAssertFalse(Engine.confirm(item, switchedTo: nil, ok, fresh: unread, offline: false).ok)
        XCTAssertTrue(Engine.confirm(item, switchedTo: nil, UpdateOutcome(ok: true, message: "Already on 1.0", changed: false), fresh: nil, offline: false).ok)
        XCTAssertTrue(Engine.confirm(item, switchedTo: nil, ok, fresh: nil, offline: true).ok)
    }

    /// Each alias has its own shared SSH connection in a private folder, and the socket path fits macOS's limit.
    func testSSHSocketsArePerAliasAndPrivate() throws {
        func path(_ o: [String]) -> String? { o.first { $0.hasPrefix("ControlPath=") } }
        let a = Runner.sshOptions("box-full"), b = Runner.sshOptions("box-limited")
        let pa = try XCTUnwrap(path(a)), pb = try XCTUnwrap(path(b))
        XCTAssertNotEqual(pa, pb)
        // %C is 40 characters, and OpenSSH adds 17 while it sets the socket up.
        XCTAssertLessThan(pa.dropFirst("ControlPath=".count).replacingOccurrences(of: "%C", with: String(repeating: "x", count: 40)).count + 17, 104)
        let open = FileManager.default.temporaryDirectory.appendingPathComponent("up-ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: open, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: open) }
        XCTAssertNil(Runner.controlDir(open.path), "a folder others can write to is never used")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: open.path)
        XCTAssertEqual(Runner.controlDir(open.path), open.path)
    }

    /// Wrapper detection: a comment never counts, a double-quoted path with an apostrophe does, and only apps
    /// that exist.
    func testWrapperDetectionNeedsARealExecTarget() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("up-wrap-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Bob's App.app")
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let cases: [(String, String)] = [
            ("#!/bin/sh\n# runs \(app.path)/Contents/MacOS/x\nexec /usr/bin/true \"$@\"\n", ""),
            ("#!/bin/sh\nexec \"\(app.path)/Contents/MacOS/Bob\" \"$@\"\n", app.path),
            ("#!/bin/sh\nexec '/Applications/Nope Nope.app/Contents/MacOS/x' \"$@\"\n", ""),
            ("#!/bin/sh\nexec /usr/bin/true # docs \"\(app.path)/Contents/MacOS/T\"\n", ""),
            ("#!/bin/sh\nexport APP_BIN=\"\(app.path)/Contents/MacOS/Bob\"\nexec \"${APP_BIN}\" \"$@\"\n", app.path),
            ("#!/bin/bash\nexec -l -a bob \"\(app.path)/Contents/MacOS/Bob\" \"$@\"\n", app.path),
        ]
        for (i, (text, want)) in cases.enumerated() {
            let f = root.appendingPathComponent("w\(i)")
            try text.write(to: f, atomically: true, encoding: .utf8)
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", Probe.bundledFunction + "up_bundled \(Shell.q(f.path))"]
            p.standardOutput = out
            try p.run()
            let got = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            XCTAssertEqual(got, want, text)
        }
    }

    /// An app on another volume than the saved versions is still swapped by renames on its own volume: the new
    /// version is copied next to it and checked there first, and the old one is filed away afterwards.
    func testSwapAcrossVolumesUsesRenamesNextToTheApp() async throws {
        let sandbox = try Sandbox()
        let fm = FileManager.default
        let mnt = try sandbox.secondVolume()
        let app = mnt.appendingPathComponent("T.app")
        try sandbox.makeApp(at: app, version: "1.0")
        let item = sandbox.item(at: app, installed: "1.0")
        let staged = sandbox.home.appendingPathComponent(Engine.stagingPath(item)).appendingPathComponent("x/T.app")
        try sandbox.makeApp(at: staged, version: "2.0")
        let res = await sandbox.runner(Engine.macSwapScript(app: app.path, bundleID: "com.example.t", name: "T", staged: staged.path,
                                                            version: "2.0", stage: Engine.stagingPath(item), saved: Engine.savedPath(item),
                                                            keep: 3, marker: Engine.swapMarkerPath(item), key: item.key, trust: true,
                                                            expect: "1.0", forward: true), 120, nil)
        XCTAssertTrue(res.ok, res.combined)
        XCTAssertEqual(sandbox.version(app), "2.0")
        XCTAssertEqual(sandbox.version(sandbox.home.appendingPathComponent(Engine.savedPath(item)).appendingPathComponent("1.0/T.app")), "1.0")
        let leftovers = try fm.contentsOfDirectory(atPath: mnt.path).filter { $0.contains("update-pls") }
        XCTAssertEqual(leftovers, [], "no temporary copies left next to the app")
        XCTAssertFalse(fm.fileExists(atPath: sandbox.home.appendingPathComponent(Engine.swapMarkerPath(item)).path))
    }

    // MARK: 0.5.7: failure paths from the re-check

    /// Across volumes, the previous version is filed by a checked copy and a rename. If that copy fails, the
    /// marker and the copy next to the app stay, `BACKUP` isn't claimed, the next swap refuses to delete it, and
    /// recovery files it once it can.
    func testCrossVolumeFilingThatFailsIsFinishedLater() async throws {
        let sandbox = try Sandbox()
        let fm = FileManager.default
        let mnt = try sandbox.secondVolume()
        let app = mnt.appendingPathComponent("T.app")
        try sandbox.makeApp(at: app, version: "1.0")
        let item = sandbox.item(at: app, installed: "1.0")
        let saved = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        // The folder for 1.0 can't be written to, so filing 1.0 fails.
        let keep = saved.appendingPathComponent("1.0")
        try fm.createDirectory(at: keep, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: keep.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: keep.path) }
        func swap(_ version: String, expect: String) async throws -> ShellResult {
            let staged = sandbox.home.appendingPathComponent(Engine.stagingPath(item)).appendingPathComponent("x/T.app")
            try? fm.removeItem(at: staged)
            try sandbox.makeApp(at: staged, version: version)
            return await sandbox.runner(Engine.macSwapScript(app: app.path, bundleID: "com.example.t", name: "T", staged: staged.path,
                                                             version: version, stage: Engine.stagingPath(item), saved: Engine.savedPath(item),
                                                             keep: 3, marker: Engine.swapMarkerPath(item), key: item.key, trust: true,
                                                             expect: expect, forward: true), 120, nil)
        }
        let first = try await swap("2.0", expect: "1.0")
        XCTAssertTrue(first.ok, first.combined)
        XCTAssertEqual(sandbox.version(app), "2.0")
        XCTAssertNil(Engine.fields(first)["BACKUP"], "not claimed before it is really saved")
        let old = mnt.appendingPathComponent(".T.app.update-pls-old")
        XCTAssertEqual(sandbox.version(old), "1.0", "the only copy of 1.0 stays next to the app")
        let marker = sandbox.home.appendingPathComponent(Engine.swapMarkerPath(item))
        XCTAssertTrue(fm.fileExists(atPath: marker.path))

        // Another update before it is filed: refused, nothing deleted.
        let second = try await swap("3.0", expect: "2.0")
        XCTAssertFalse(second.ok)
        XCTAssertEqual(sandbox.version(old), "1.0")
        XCTAssertEqual(sandbox.version(app), "2.0")

        // Once it can be written (the empty folder was tidied away meanwhile), recovery files it and clears the marker.
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: keep.path)
        let rec = await sandbox.runner(Engine.macRecoverScript(marker: Engine.swapMarkerPath(item)), 120, nil)
        XCTAssertNotNil(Engine.fields(rec)["FILED"], rec.combined)
        XCTAssertEqual(sandbox.version(keep.appendingPathComponent("T.app")), "1.0")
        XCTAssertFalse(fm.fileExists(atPath: old.path))
        XCTAssertFalse(fm.fileExists(atPath: marker.path))
    }

    /// A copy made before an earlier quit that couldn't be filed is never thrown away by the next attempt.
    func testUnfiledCopyFromBeforeQuittingSurvivesARetry() async throws {
        let sandbox = try Sandbox()
        let fm = FileManager.default
        try sandbox.makeApp(at: sandbox.app, version: "3.0")
        let item = sandbox.item(installed: "3.0")
        let stage = sandbox.home.appendingPathComponent(Engine.stagingPath(item))
        try sandbox.makeApp(at: stage.appendingPathComponent("pre/T.app"), version: "1.0")
        try Data().write(to: stage.appendingPathComponent("pre/.complete"))
        // A file where the 1.0 folder would go: it can't be filed.
        let saved = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        try fm.createDirectory(at: saved, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: saved.appendingPathComponent("1.0"))

        let clone = await sandbox.runner(Engine.macCloneScript(app: sandbox.app.path, bundleID: "com.example.t", stage: Engine.stagingPath(item),
                                                               saved: Engine.savedPath(item)), 60, nil)
        XCTAssertFalse(clone.ok, "nothing goes on while the earlier copy can't be saved")
        XCTAssertEqual(sandbox.version(stage.appendingPathComponent("pre/T.app")), "1.0")
        let discard = await sandbox.runner(Engine.macDiscardScript(app: sandbox.app.path, bundleID: "com.example.t", stage: Engine.stagingPath(item),
                                                                   saved: Engine.savedPath(item), force: true), 60, nil)
        XCTAssertTrue(discard.ok, discard.combined)
        XCTAssertEqual(sandbox.version(stage.appendingPathComponent("pre/T.app")), "1.0", "discarding keeps it too")

        // Once the way is clear it is filed, and only then removed.
        try fm.removeItem(at: saved.appendingPathComponent("1.0"))
        let retry = await sandbox.runner(Engine.macCloneScript(app: sandbox.app.path, bundleID: "com.example.t", stage: Engine.stagingPath(item),
                                                               saved: Engine.savedPath(item)), 60, nil)
        XCTAssertTrue(retry.ok, retry.combined)
        XCTAssertEqual(sandbox.version(saved.appendingPathComponent("1.0/T.app")), "1.0")
        XCTAssertEqual(sandbox.version(stage.appendingPathComponent("pre/T.app")), "3.0", "the new copy")
    }

    /// Cleanup waits for a swap holding the saved versions, and touches nothing through a symlinked folder,
    /// whether it is a parent of the saved versions or a version folder (in the swap's own cleanup too).
    func testCleanupWaitsForSwapsAndNeverFollowsLinkedFolders() async throws {
        let sandbox = try Sandbox()
        let fm = FileManager.default
        let saved = ItemLock.dir
        ItemLock.dir = sandbox.home.appendingPathComponent("Locks")
        defer { ItemLock.dir = saved }

        // Held by a swap: refused.
        let root = sandbox.home.appendingPathComponent(Engine.backupsDir)
        try sandbox.makeApp(at: root.appendingPathComponent("t/1.0/T.app"), version: "1.0")
        guard case let .success(lock) = ItemLock.take(ItemLock.backupsKey) else { return XCTFail("lock") }
        XCTAssertEqual(Engine.pruneBackups(keep: 0, home: sandbox.home), .failure(.updating))
        lock.release()
        XCTAssertEqual(Engine.pruneBackups(keep: 0, home: sandbox.home), .success(1))

        // "Update pls" is a link to somewhere else: nothing there is counted or deleted.
        let elsewhere = sandbox.home.appendingPathComponent("Elsewhere")
        try sandbox.makeApp(at: elsewhere.appendingPathComponent("Backups/t/1.0/T.app"), version: "1.0")
        try Data().write(to: elsewhere.appendingPathComponent("Backups/t/1.0/.hidden"))
        let updatePls = root.deletingLastPathComponent()
        try fm.removeItem(at: updatePls)
        try fm.createSymbolicLink(at: updatePls, withDestinationURL: elsewhere)
        XCTAssertEqual(Engine.pruneBackups(keep: 0, home: sandbox.home), .success(0))
        XCTAssertEqual(Engine.backupStats(home: sandbox.home).versions, 0)
        XCTAssertTrue(fm.fileExists(atPath: elsewhere.appendingPathComponent("Backups/t/1.0/T.app").path))
        try fm.removeItem(at: updatePls)

        // The swap's own pruning: a version folder that is a link is skipped.
        let item = sandbox.item(installed: "1.0")
        let sv = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        let outside = sandbox.home.appendingPathComponent("Outside")
        try sandbox.makeApp(at: outside.appendingPathComponent("T.app"), version: "0.1")
        try fm.createDirectory(at: sv, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: sv.appendingPathComponent("0.1"), withDestinationURL: outside)
        for v in ["0.2", "0.3"] { try sandbox.makeApp(at: sv.appendingPathComponent("\(v)/T.app"), version: v) }
        let prune = "SV=\"$HOME/\"\(Shell.q(Engine.savedPath(item))); AN='T.app'\n" + Engine.macPruneSnippet(keep: 1)
        let res = await sandbox.runner(prune, 30, nil)
        XCTAssertTrue(res.ok, res.combined)
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("T.app").path), "never through a link")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: sv.path).filter { !$0.hasPrefix(".") }.sorted().count, 2)
    }

    /// After a quit, only an updater known to be at work is left to reopen the app; if the check itself fails
    /// (a dropped connection), the app is opened again.
    func testAppIsReopenedUnlessItsOwnUpdaterIsBusy() async throws {
        for busy in [false, true] {
            let sandbox = try Sandbox()
            try sandbox.makeApp(at: sandbox.app, version: "1.0")
            let zip = try sandbox.zippedApp(version: "2.0")
            var item = sandbox.item(installed: "1.0")
            item.latest = LatestInfo(version: "2.0", url: zip.absoluteString)
            let reopened = Box(false)
            let runner: Engine.ScriptRunner = { script, timeout, out in
                if script.contains("updater_running()") {
                    return busy ? ShellResult(status: 1, stdout: "UPDATER_BUSY\t1\n", stderr: "UPFAIL T is still installing its own update.")
                                : ShellResult(status: 255, stdout: "", stderr: "Connection reset")
                }
                if script.contains("open -g") { reopened.mutate { $0 = true }; return ShellResult(status: 0, stdout: "", stderr: "") }
                if script.contains("tell application id") { return ShellResult(status: 0, stdout: "RUNNING\t0\n", stderr: "") }
                var res = await sandbox.runner(script, timeout, out)
                if script.contains("Downloading") { res.stdout = res.stdout.replacingOccurrences(of: "RUNNING\t0", with: "RUNNING\t1") }
                return res
            }
            // A machine other than this Mac, so quitting goes through the (faked) script.
            item.machine = Machine(id: "sandbox-mac", name: "sandbox-mac")
            let o = await Engine.installMacApp(item, version: "2.0", from: .download(item.latest!), exact: false, relaunch: true, Reporter(),
                                               trust: false, run: runner)
            XCTAssertFalse(o.ok)
            XCTAssertEqual(reopened.value, !busy, "busy: \(busy)")
            XCTAssertEqual(sandbox.version(sandbox.app), "1.0")
        }
    }

    /// A whole copy made before quitting by an earlier release (no completion mark) is filed, not thrown away;
    /// a swap never writes through a version folder that is a link; a reopen failure outlives confirmation.
    func testLegacyCopyLinkedVersionFolderAndReopenNote() async throws {
        let sandbox = try Sandbox()
        let fm = FileManager.default
        try sandbox.makeApp(at: sandbox.app, version: "3.0")
        let item = sandbox.item(installed: "3.0")
        let stage = sandbox.home.appendingPathComponent(Engine.stagingPath(item))
        try sandbox.makeApp(at: stage.appendingPathComponent("pre/T.app"), version: "1.0")
        let discard = await sandbox.runner(Engine.macDiscardScript(app: sandbox.app.path, bundleID: "com.example.t", stage: Engine.stagingPath(item),
                                                                   saved: Engine.savedPath(item), force: false), 60, nil)
        XCTAssertTrue(discard.ok, discard.combined)
        let sv = sandbox.home.appendingPathComponent(Engine.savedPath(item))
        XCTAssertEqual(sandbox.version(sv.appendingPathComponent("1.0/T.app")), "1.0")

        // 3.0's version folder is a link to a folder holding someone else's T.app.
        let outside = sandbox.home.appendingPathComponent("Outside")
        try sandbox.makeApp(at: outside.appendingPathComponent("T.app"), version: "9.9")
        try fm.createSymbolicLink(at: sv.appendingPathComponent("3.0"), withDestinationURL: outside)
        let staged = stage.appendingPathComponent("x/T.app")
        try sandbox.makeApp(at: staged, version: "4.0")
        let res = await sandbox.runner(Engine.macSwapScript(app: sandbox.app.path, bundleID: "com.example.t", name: "T", staged: staged.path,
                                                            version: "4.0", stage: Engine.stagingPath(item), saved: Engine.savedPath(item),
                                                            keep: 3, trust: false, expect: "3.0", forward: true), 60, nil)
        XCTAssertTrue(res.ok, res.combined)
        XCTAssertEqual(sandbox.version(outside.appendingPathComponent("T.app")), "9.9", "nothing outside is touched")
        XCTAssertEqual(sandbox.version(sv.appendingPathComponent("3.0/T.app")), "3.0")
        XCTAssertEqual(sandbox.version(sandbox.app), "4.0")

        var o = UpdateOutcome(ok: true, message: "Switched to 1.0 (Couldn't reopen T: x)")
        o.note = "Couldn't reopen T: x"
        var fresh = item; fresh.installed = "1.0"
        XCTAssertTrue(Engine.confirm(item, switchedTo: "1.0", o, fresh: fresh, offline: false).message.contains("Couldn't reopen"))
    }

    /// A queued job whose installer changed since (a check switched it) runs in that installer's lane.
    @MainActor
    func testQueuedJobFollowsItsInstallerToItsLane() async throws {
        let saved = Log.dir
        Log.dir = FileManager.default.temporaryDirectory.appendingPathComponent("up-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: Log.dir); Log.dir = saved }
        let model = AppModel(autostart: false)
        var x = Item(machine: .local, os: .mac, defID: "x", name: "X", brand: "X", isApp: false, path: "/x",
                     installed: "1.0", latest: LatestInfo(version: "2.0"), method: .bun(package: "x"))
        x.state = .available
        var y = x; y.defID = "y"; y.name = "Y"; y.path = "/y"; y.method = .bun(package: "y")
        model.items = [x, y]
        let ran = Box<[String: String]>([:])
        model.perform = { item, _, _, _ in
            ran.mutate { $0[item.defID] = AppModel.lane(item) }
            if item.defID == "x" { try? await Task.sleep(for: .milliseconds(300)) }
            return UpdateOutcome(ok: true, message: "Updated", changed: false)
        }
        let movedY: Item = { var v = y; v.method = .pipx("y"); return v }()
        model.scan = { m, _, _, _ in (MachineStatus(machine: m, os: .mac, state: .online), [x, movedY]) }
        model.enqueue([(x, .update), (y, .update)])
        try await Task.sleep(for: .milliseconds(100))
        // While X runs, a check finds Y is now a pipx install.
        model.items = [x, movedY]
        for _ in 0..<60 where model.isBusy { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(ran.value["y"], "pipx")
    }
}

/// A throwaway home folder with stand-in apps, and a script runner that uses it as $HOME. Removed when the test ends.
final class Sandbox: @unchecked Sendable {
    let home: URL
    var app: URL { home.appendingPathComponent("Apps/T.app") }

    init() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("up-sb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    private var mounts: [URL] = []

    deinit {
        for m in mounts { _ = Self.hdiutil(["detach", m.path, "-force"]) }
        try? FileManager.default.removeItem(at: home)
    }

    @discardableResult
    static func hdiutil(_ args: [String]) -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit(); return p.terminationStatus
    }

    /// A small volume of its own, mounted inside the sandbox (detached when the sandbox goes).
    func secondVolume() throws -> URL {
        let dmg = home.appendingPathComponent("vol-\(mounts.count).dmg"), mnt = home.appendingPathComponent("Vol\(mounts.count)")
        guard Self.hdiutil(["create", "-size", "20m", "-fs", "APFS", "-volname", "UPT", dmg.path]) == 0,
              Self.hdiutil(["attach", "-nobrowse", "-mountpoint", mnt.path, dmg.path]) == 0 else {
            throw XCTSkip("couldn't make a second volume here")
        }
        mounts.append(mnt)
        return mnt
    }

    /// The stand-in app as an item at another path.
    func item(at app: URL, installed: String) -> Item {
        Item(machine: .local, os: .mac, defID: "t", name: "T", brand: "T", isApp: true, path: app.path,
             installed: installed, method: .macDirect(appPath: app.path, bundleID: "com.example.t"))
    }

    func item(installed: String) -> Item {
        Item(machine: .local, os: .mac, defID: "t", name: "T", brand: "T", isApp: true, path: app.path,
             installed: installed, method: .macDirect(appPath: app.path, bundleID: "com.example.t"))
    }

    static func writeInfo(_ app: URL, version: String) throws {
        try (["CFBundleIdentifier": "com.example.t", "CFBundleExecutable": "T", "CFBundleShortVersionString": version] as NSDictionary)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
    }

    /// A tiny ad-hoc signed app.
    func makeApp(at url: URL, version: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try fm.copyItem(atPath: "/usr/bin/true", toPath: url.appendingPathComponent("Contents/MacOS/T").path)
        try Self.writeInfo(url, version: version)
        let sign = try Process.run(URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["-s", "-", "-f", url.path])
        sign.waitUntilExit()
    }

    func zippedApp(version: String) throws -> URL {
        let src = home.appendingPathComponent("build-\(version)/T.app")
        try makeApp(at: src, version: version)
        let zip = home.appendingPathComponent("T-\(version).zip")
        let p = try Process.run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-c", "-k", "--keepParent", src.path, zip.path])
        p.waitUntilExit()
        return zip
    }

    func sha256(_ url: URL) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        p.arguments = ["-a", "256", url.path]
        p.standardOutput = out
        try p.run(); p.waitUntilExit()
        return String(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).prefix(64))
    }

    func version(_ app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    var runner: Engine.ScriptRunner {
        let home = home.path
        return { script, timeout, out in
            await Shell.run("/bin/bash", ["-s"], input: "export HOME=\(Shell.q(home))\n{\n" + script + "\n} </dev/null\n",
                            timeout: timeout, onOutput: out)
        }
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
    var value: T { lock.withLock { v } }
}

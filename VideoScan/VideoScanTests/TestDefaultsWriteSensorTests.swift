// TestDefaultsWriteSensorTests.swift — source sensor (2026-11-25).
//
// A hosted test's standard defaults ARE the app's real domain
// (Rick-Breen.VideoScan): the sealed home does not move them, because cfprefsd
// writes the real user's ~/Library/Preferences whatever HOME /
// CFFIXED_USER_HOME say. Tests that set the Ollama hosts key to a poison and
// "restored" it in a `defer` left Rick's real value at "poison.invalid" when
// their suites crossed in parallel. TestPreferences.swift is the replacement
// (an in-memory override, a scratch suite, a read of the real plist).
//
// This sensor holds the line in every test source — the app tests, the UI
// tests, VideoScanCore's tests — and in scripts/, tests/ and tools/:
//
//   1. no mutating call on the standard instance (set…, removeObject,
//      set/removePersistentDomain, set/removeVolatileDomain);
//   2. no binding of the standard instance to a name (`let d = UserDefaults
//      .standard` hides every later `d.set` from rule 1 — read it in place);
//   3. no `defaults:` argument of `.standard` (hands the real domain to code
//      under test that may write it);
//   4. no UserDefaults suite, and no persistent-domain write, naming the app's
//      bundle domain;
//   5. no `defaults write|delete|import|rename` of the app's domain in a script;
//   6. no `UserDefaults(suiteName:)` / `.init(suiteName:)` outside
//      TestPreferences.swift, and no removePersistentDomain(forName: x.description)
//      (2026-12-10):
//      a suite named by a plain name is a plist in the REAL ~/Library/Preferences,
//      and cfprefsd leaves it there after removePersistentDomain — 34,473 of them
//      had piled up. TestPreferences.defaults(suiteName:) / scratch(_:) name the
//      suite by an absolute path in the run's own scratch, which the runner frees.
//
// ALLOW-LIST (each entry: file, rule, why — nothing else is exempt):
//   * TestPreferences.swift, rule 1 — its set/removeVolatileDomain calls ARE
//     the in-memory override (the volatile argument domain is never persisted).
//   * TestPreferences.swift, rule 6 — it is the one place a suite is opened.
//   * ArchiveAngelFacadeTests.swift, rule 3 — passes the real domain on purpose
//     to prove ArchiveAngel's test-host gate refuses to write it, and asserts
//     the value is unchanged.
//   * this file — its patterns and fixtures spell the forbidden shapes.
//
// (C++: a lint rule over the test tree, run as a unit test so it gates merges.)

import Foundation
import Testing
import VideoScanCore

@Suite("Tests never write the app's real preferences")
struct TestDefaultsWriteSensorTests {

    struct Rule: Sendable {
        let id: Int
        let what: String
        let pattern: String
    }

    static let appDomain = #"Rick-Breen\.VideoScan(?![\w.])"#

    static let swiftRules: [Rule] = [
        Rule(id: 1, what: "mutates the standard instance",
             pattern: #"UserDefaults\s*\.\s*standard\s*\.\s*(set\w*|removeObject|removePersistentDomain|removeVolatileDomain)\s*\("#),
        Rule(id: 2, what: "binds the standard instance to a name",
             pattern: #"\b(let|var)\s+\w+\s*(:\s*UserDefaults\s*=\s*(UserDefaults\s*)?|=\s*UserDefaults\s*)\.\s*standard\b(?!\s*\.)"#),
        Rule(id: 3, what: "passes the standard instance as a defaults argument",
             pattern: #"\b\w*[dD]efaults\w*\s*:\s*(UserDefaults)?\s*\.standard\b"#),
        Rule(id: 4, what: "names the app's bundle domain as a suite or persistent domain",
             pattern: #"(UserDefaults\s*\(\s*suiteName:|PersistentDomain\s*\([^)]*forName:)\s*(""# + appDomain
                 + #""|Bundle\.main\.bundleIdentifier|TestPreferences\.appDomain)"#),
        // Three shapes: the initializer by name; the same initializer with the type
        // inferred (`.init(suiteName:)` — review 2026-12-10); and a cleanup that
        // names the domain by an object's `.description` ("<NSUserDefaults: 0x…>",
        // never the suite), which empties nothing.
        Rule(id: 6, what: "opens a UserDefaults suite outside TestPreferences (it lands in the real ~/Library/Preferences), or removes one by .description",
             pattern: #"\bUserDefaults\s*(\.\s*init\s*)?\(\s*suiteName\s*:"#
                 + #"|\.\s*init\s*\(\s*suiteName\s*:"#
                 + #"|PersistentDomain\s*\(\s*forName\s*:[^)\n]*\.description\b"#),
    ]

    static let scriptRule = Rule(
        id: 5, what: "a defaults write/delete of the app's domain",
        pattern: #"defaults["',\s]+(write|delete|import|rename)["',\s]+("# + appDomain + #"|\$\{?APP_DEFAULTS)"#)

    /// (file name, rule id) pairs that are exempt — see the header for why.
    static let allowed: Set<String> = [
        "TestPreferences.swift#1", "TestPreferences.swift#6",
        "ArchiveAngelFacadeTests.swift#3",
        "TestDefaultsWriteSensorTests.swift#1", "TestDefaultsWriteSensorTests.swift#2",
        "TestDefaultsWriteSensorTests.swift#3", "TestDefaultsWriteSensorTests.swift#4",
        "TestDefaultsWriteSensorTests.swift#5", "TestDefaultsWriteSensorTests.swift#6",
    ]

    static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()        // VideoScanTests/
        .deletingLastPathComponent()        // VideoScan/ (project dir)
        .deletingLastPathComponent()        // repo root

    /// Every file under `relative` (from the repo root) with one of `extensions`.
    static func files(under relative: String, extensions: Set<String>) -> [URL] {
        let root = repoRoot.appendingPathComponent(relative, isDirectory: true)
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var out: [URL] = []
        for case let url as URL in walk where extensions.contains(url.pathExtension) {
            if url.path.contains("/.build/") || url.path.contains("/__pycache__/") { continue }
            out.append(url)
        }
        return out.sorted { $0.path < $1.path }
    }

    static let swiftTestRoots = ["VideoScan/VideoScanTests", "VideoScan/VideoScanUITests",
                                 "VideoScan/VideoScanCore/Tests"]
    static let scriptRoots = ["scripts", "tests", "tools"]

    /// `file:line: what` for every match of `rules` in `text` not on the allow-list.
    static func violations(in text: String, file: String, rules: [Rule]) -> [String] {
        var out: [String] = []
        for rule in rules where !allowed.contains("\(file)#\(rule.id)") {
            guard let re = try? NSRegularExpression(pattern: rule.pattern) else {
                out.append("\(file): rule \(rule.id) does not compile")
                continue
            }
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(m.range, in: text) else { continue }
                let line = text[..<r.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                out.append("\(file):\(line): rule \(rule.id), \(rule.what): \(text[r])")
            }
        }
        return out
    }

    @Test("no test source writes the app's real preferences (rules 1–4, 6)")
    func swiftTestSourcesNeverWriteTheRealDomain() throws {
        var scanned = 0
        var found: [String] = []
        for root in Self.swiftTestRoots {
            for url in Self.files(under: root, extensions: ["swift"]) {
                let code = SourceTree.strippingComments(try String(contentsOf: url, encoding: .utf8))
                found += Self.violations(in: code, file: url.lastPathComponent, rules: Self.swiftRules)
                scanned += 1
            }
        }
        #expect(scanned > 1_000, "read only \(scanned) test sources — the walk lost the tree")
        #expect(found.isEmpty, Comment(rawValue: """
            A test wrote (or may write) the app's real preferences — a hosted test's standard \
            defaults are Rick's plist, the sealed home does not redirect them. Use \
            TestPreferences.overriding/begin (in memory), TestPreferences.scratch or \
            TestPreferences.defaults(suiteName:) (a throwaway suite in the run's scratch, never \
            ~/Library/Preferences) or TestPreferences.persistedAppValue (a read):
            \(found.joined(separator: "\n"))
            """))
    }

    @Test("no script or Python test writes the app's defaults domain (rule 5)")
    func scriptsNeverWriteTheRealDomain() throws {
        var scanned = 0
        var found: [String] = []
        for root in Self.scriptRoots {
            for url in Self.files(under: root, extensions: ["py", "sh", "zsh", "bash"]) {
                let text = try String(contentsOf: url, encoding: .utf8)
                found += Self.violations(in: text, file: url.lastPathComponent, rules: [Self.scriptRule])
                scanned += 1
            }
        }
        #expect(scanned > 100, "read only \(scanned) scripts — the walk lost the tree")
        #expect(found.isEmpty, Comment(rawValue: found.joined(separator: "\n")))
    }

    /// The rules catch the shapes the 2026-11-25 tests used, and pass the
    /// shapes TestPreferences offers — so a green scan is not a blind one.
    @Test("the rules catch every forbidden shape and pass the allowed ones")
    func rulesCatchTheForbiddenShapes() {
        let std = "UserDefaults" + ".standard"
        let forbidden: [(String, Int)] = [
            ("\(std).set(\"x\", forKey: k)", 1),
            ("\(std).removeObject(forKey: k)", 1),
            ("\(std) . setValue(1, forKey: k)", 1),
            ("\(std).removePersistentDomain(forName: n)", 1),
            ("let defaults = \(std)", 2),
            ("var d: UserDefaults = \(std)", 2),
            ("let d: UserDefaults = .standard", 2),
            ("env(root, defaults: .standard)", 3),
            ("Store(userDefaults: \(std))", 3),
            ("UserDefaults(suiteName: \"Rick-Breen.VideoScan\")", 4),
            ("UserDefaults(suiteName: Bundle.main.bundleIdentifier)", 4),
            ("d.setPersistentDomain([:], forName: \"Rick-Breen.VideoScan\")", 4),
            ("UserDefaults(suiteName: \"VideoScanTests.x.\\(UUID())\")", 6),
            ("UserDefaults(suiteName: \"Rick-Breen.VideoScanTests.scratch\")", 6),
            ("try #require(UserDefaults(suiteName: name))", 6),
            ("UserDefaults.init(suiteName: n)", 6),
        ]
        for (text, id) in forbidden {
            let hits = Self.violations(in: text, file: "Fixture.swift", rules: Self.swiftRules)
            #expect(hits.contains { $0.contains("rule \(id),") }, Comment(rawValue: "missed: \(text)"))
        }
        let scripts = ["defaults write Rick-Breen.VideoScan archivist.ollamaHosts x",
                       "[\"defaults\", \"delete\", \"Rick-Breen.VideoScan\", \"k\"]",
                       "defaults write \"$APP_DEFAULTS\" k v"]
        for text in scripts {
            #expect(!Self.violations(in: text, file: "fixture.sh", rules: [Self.scriptRule]).isEmpty,
                    Comment(rawValue: "missed: \(text)"))
        }
        let fine = [
            "let v = \(std).string(forKey: k)",
            "#expect(\(std).object(forKey: k) == nil)",
            "let p = TestPreferences.scratch(\"x\"); p.defaults.set(1, forKey: k)",
            "TestPreferences.overriding([k: \"v\"]) { }",
            "let d = try #require(TestPreferences.defaults(suiteName: name))",
            "let name = TestPreferences.suiteName(\"vs-test-\\(UUID().uuidString)\")",
            "defer { defaults.removePersistentDomain(forName: suiteName) }",
            "defer { scratch.remove() }",
            "Logger(subsystem: \"Rick-Breen.VideoScan\", category: \"x\")",
        ]
        for text in fine {
            #expect(Self.violations(in: text, file: "Fixture.swift", rules: Self.swiftRules).isEmpty,
                    Comment(rawValue: "false alarm: \(text)"))
        }
        #expect(Self.violations(in: "defaults read Rick-Breen.VideoScan archivist.ollamaModel",
                                file: "fixture.sh", rules: [Self.scriptRule]).isEmpty)
    }
}

// MARK: - The leak itself, measured (2026-12-10)
//
// Rule 6 holds the source; this holds the behaviour. A scratch suite is written
// (so cfprefsd really persists it somewhere), removed, and then the REAL
// ~/Library/Preferences — found through the password database, because a
// sealed run moves HOME but cfprefsd ignores that — must hold no file of that
// name: no `<name>.plist`, no `<name>.plist.<random>` temp sibling. Before the
// fix every scratch suite left `VideoScanTests.<label>.<UUID>.plist` there
// for good. Read-only on the real folder: it lists names, it changes nothing.
// The name is unique per run, so a parallel run cannot make this flake.

@Suite("Scratch preferences never reach the real Preferences folder (sensor)")
struct TestPreferencesLeakSensorTests {

    struct NoAccountHome: Error {}

    /// The account's real ~/Library/Preferences (getpwuid, not HOME). Throws when
    /// the password database has no home: no fallback, the sensor never looks
    /// in a folder that cannot hold the leak (review 2026-12-10).
    static func realPreferences() throws -> URL {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { throw NoAccountHome() }
        return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
            .appendingPathComponent("Library/Preferences", isDirectory: true)
    }

    /// Files in the real Preferences folder named for the suite `base`. Throws when
    /// the folder cannot be listed, and requires the listing to be non-empty
    /// (every account's Preferences holds files) — an unreadable or wrong folder
    /// is a red test, never a blind "no leak".
    static func realFiles(for base: String) throws -> [String] {
        let all = try FileManager.default.contentsOfDirectory(atPath: try realPreferences().path)
        try #require(!all.isEmpty, "the real Preferences folder listed empty — the check would be blind")
        return all.filter { $0 == base + ".plist" || $0.hasPrefix(base + ".plist.") }
    }

    /// Poll (bounded, 10 s) until `path` exists — cfprefsd persists asynchronously.
    static func waitForFile(_ path: String) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return FileManager.default.fileExists(atPath: path)
    }

    @Test("scratch(): written, persisted, removed — no file in the real ~/Library/Preferences")
    func scratchSuiteLeavesNothingInTheRealPreferencesFolder() async throws {
        let s = TestPreferences.scratch("LeakSensor")
        let base = (s.name as NSString).lastPathComponent
        s.defaults.set("written", forKey: "leak.sensor")
        // Where cfprefsd persists it: next to the name when the name is a path,
        // else in the real Preferences folder.
        let persisted = s.name.hasPrefix("/")
            ? s.name + ".plist"
            : try Self.realPreferences().appendingPathComponent(base + ".plist").path
        #expect(await Self.waitForFile(persisted), "cfprefsd never persisted \(s.name) — the check below would be blind")
        #expect(s.name.hasPrefix(TestHostScratch.testTempRoot.path + "/"),
                "the suite is not in the run's scratch: \(s.name)")
        s.remove()
        let leftInRealPreferences = try Self.realFiles(for: base)
        #expect(leftInRealPreferences.isEmpty,
                "a test suite was persisted in the real ~/Library/Preferences: \(leftInRealPreferences)")
    }

    @Test("defaults(suiteName:): a plain name lands in the run's scratch, persists, and a foreign path is refused")
    func suiteNamesAreMappedIntoTheRunsScratch() async throws {
        let plain = "LeakSensorPlain.\(UUID().uuidString)"
        let name = TestPreferences.suiteName(plain)
        #expect(name == TestPreferences.suitesDirectory.path + "/" + plain)
        #expect(TestPreferences.suiteName(name) == name, "mapping a mapped name must not nest it")
        #expect(TestPreferences.suiteName("a/b").hasSuffix("/a_b"))
        #expect(TestPreferences.defaults(suiteName: "/private/tmp/not-ours") == nil)

        let a = try #require(TestPreferences.defaults(suiteName: plain))
        a.set(42, forKey: "leak.sensor.n")
        let b = try #require(TestPreferences.defaults(suiteName: name))
        #expect(b.integer(forKey: "leak.sensor.n") == 42, "the same name must be the same suite")
        #expect(await Self.waitForFile(name + ".plist"), "cfprefsd never persisted \(name)")
        a.removePersistentDomain(forName: name)
        #expect(b.object(forKey: "leak.sensor.n") == nil)
        let leftInRealPreferences = try Self.realFiles(for: plain)
        #expect(leftInRealPreferences.isEmpty, "\(leftInRealPreferences)")
    }
}

// MARK: - Review 2026-12-10 (reviewer agent): shapes rule 6 does not see — RED on e183db7b0
//
// Pins TestDefaultsWriteSensorTests.swift:65-66 (rule 6's pattern needs the
// literal token `UserDefaults` directly before `(suiteName:`).
//   * `.init(suiteName:)` with the type inferred opens the same plain-named
//     suite in the real ~/Library/Preferences and passes the scan.
//   * `x.removePersistentDomain(forName: x.description)` names the domain
//     "<NSUserDefaults: 0x…>", never the suite: nine call sites still do it
//     (ArchiveAngelFacadeTests:153/177/239/247/367, ArchiveAngelSweepTests:331,
//     AnalyzeCoverageTests:306, HallieGroundedCompositionTests:447,
//     HallieOwnerFamilySearchIDTests:141) — a cleanup that cleans nothing and
//     addresses a plain (non-scratch) domain.

@Suite("Rule 6 gaps (review 2026-12-10)")
struct TestDefaultsRuleSixGapTests {
    @Test("an inferred-type .init(suiteName:) and a remove by .description are caught")
    func inferredInitAndDescriptionRemoveAreCaught() {
        let missed = [
            "let d: UserDefaults? = .init(suiteName: \"VideoScanTests.plain\")",
            "store(defaults: .init(suiteName: name)!)",
            "defer { suite.removePersistentDomain(forName: suite.description) }",
        ]
        for text in missed {
            let hits = TestDefaultsWriteSensorTests.violations(
                in: text, file: "Fixture.swift", rules: TestDefaultsWriteSensorTests.swiftRules)
            #expect(!hits.isEmpty, Comment(rawValue: "missed: \(text)"))
        }
    }
}

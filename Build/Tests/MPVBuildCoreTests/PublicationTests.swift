import Foundation
@testable import MPVBuildCore
import Testing

struct PublicationTests {

    /// Runs a release manager against a `gh` that keeps one release in a directory and never lists it unless told to.
    private final class Service {

        private static let gh = #"""
        #!/usr/bin/python3
        import json, pathlib, sys, urllib.parse
        state = pathlib.Path(__file__).parent / "state"
        assets = state / "assets"
        assets.mkdir(parents=True, exist_ok=True)
        args = sys.argv[1:]
        with (state / "requests").open("a") as log:
            log.write(" ".join(args) + "\x1e")

        def asset(file):
            return {"id": sum(file.name.encode()), "name": file.name}

        def release():
            return {
                "id": 42, "tag_name": "1.2.3", "draft": not (state / "published").exists(),
                "body": (state / "created").read_text(), "assets": [asset(file) for file in sorted(assets.iterdir())],
                "upload_url": "https://uploads.github.com/repos/owner/fork/releases/42/assets{?name,label}",
            }

        def fail(message):
            sys.exit("gh: " + message)

        assert args[0] == "api", args
        method = args[args.index("--method") + 1] if "--method" in args else "GET"
        path = next(value for value in args[1:] if value.startswith(("repos/", "https://")))
        if method == "GET" and "/releases/tags/" in path:
            if not (state / "published").exists():
                fail("Not Found (HTTP 404)")
            print(json.dumps(release()))
        elif method == "GET" and "/releases/assets/" in path:
            file = next(file for file in assets.iterdir() if asset(file)["id"] == int(path.rsplit("/", 1)[1]))
            sys.stdout.write(file.read_text())
        elif method == "GET":
            print(json.dumps([[release()] if (state / "listed").exists() else []]))
        elif path.startswith("https://uploads.github.com/repos/owner/fork/releases/42/assets?"):
            name = urllib.parse.parse_qs(urllib.parse.urlsplit(path).query)["name"][0]
            if (state / "fail-upload").exists() and (state / "fail-upload").read_text() == name:
                fail("Bad Gateway (HTTP 502)")
            content = pathlib.Path(args[args.index("--input") + 1]).read_text()
            (assets / name).write_text("other bytes" if (state / "corrupt").exists() else content)
            print(json.dumps(asset(assets / name)))
        elif method == "PATCH" and path == "repos/owner/fork/releases/42":
            (state / "published").write_text("1")
            print(json.dumps(release()))
        elif method == "POST" and path == "repos/owner/fork/releases":
            (state / "created").write_text(next(value[5:] for value in args if value.startswith("body=")))
            print(json.dumps(release()))
        else:
            fail("Unexpected request: " + " ".join(args))
        """#
        let root: URL
        let bundle: URL
        let manager: ReleaseManager

        init() throws {
            root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("mpvui-publication-\(UUID().uuidString)")
            bundle = root.appendingPathComponent("bundle")

            let checkout = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            var lock = try #require(JSONSerialization.jsonObject(
                with: Data(contentsOf: checkout.appendingPathComponent("Build/Inputs.lock.json"))
            ) as? [String: Any])
            var apple = try #require(lock["apple"] as? [String: Any])
            var publication = try #require(apple["publication"] as? [String: Any])
            publication["repository"] = "owner/fork"
            apple["publication"] = publication
            lock["apple"] = apple

            let native = try JSONDecoder().decode(NativeLock.self, from: JSONSerialization.data(withJSONObject: lock))
            let tools = root.appendingPathComponent("bin")

            for name in ["Artifacts.lock.json", "Libmpv.xcframework.zip"] {
                try put("bytes of \(name)", bundle.appendingPathComponent(name))
            }

            try put(Self.gh, tools.appendingPathComponent("gh"))
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tools.appendingPathComponent("gh").path)

            let runner = try Runner(
                developer: "/",
                epoch: 0,
                logs: root.appendingPathComponent("logs"),
                path: tools.path + ":/usr/bin:/bin"
            )
            let store = try ManagedStore(root: root.appendingPathComponent("store"))

            manager = ReleaseManager(graph: BuildGraph(
                root: checkout,
                native: native,
                store: store,
                runner: runner,
                inputs: InputStore(store: store, runner: runner, root: checkout, offline: false)
            ))
        }

        deinit { try? remove(root) }

        func publish() throws {
            let marker = "MPVBuild build inputs: f00"
            let verification = root.appendingPathComponent("verification")
            try mkdir(verification)

            try manager.publication(of: "1.2.3", notes: marker + "\n\nNotes.\n") { "abc" }.run(
                bundle: bundle,
                expected: ["Artifacts.lock.json", "Libmpv.xcframework.zip"],
                marker: marker,
                verification: verification
            )
        }

        func receipt() throws -> URL {
            let file = root.appendingPathComponent("receipt.json")
            try put("{}", file)
            return file
        }

        func set(_ name: String, _ value: String) throws {
            try put(value, root.appendingPathComponent("bin/state/" + name))
        }

        func clear(_ name: String) throws {
            try remove(root.appendingPathComponent("bin/state/" + name))
        }

        func state(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("bin/state/" + name), encoding: .utf8)
        }

        func requests() throws -> [String] {
            try state("requests").components(separatedBy: "\u{1e}").filter { !$0.isEmpty }
        }

        func uploads() throws -> [String] {
            let assets = root.appendingPathComponent("bin/state/assets")
            return exists(assets) ? try fm.contentsOfDirectory(atPath: assets.path).sorted() : []
        }
    }

    @Test
    func `publishing finishes when no lookup shows the new draft yet`() throws {
        let service = try Service()
        try service.publish()

        #expect(try service.state("published") == "1")
        #expect(try service.uploads() == ["Artifacts.lock.json", "Libmpv.xcframework.zip"])

        let writes = try service.requests().filter { $0.contains("--method") }
        #expect(writes.count == 4)
        #expect(writes[0].contains("repos/owner/fork/releases --raw-field tag_name=1.2.3 --raw-field target_commitish=abc"))
        #expect(writes[3].contains("--method PATCH repos/owner/fork/releases/42 "))
    }

    @Test
    func `an interrupted publication continues its draft`() throws {
        let service = try Service()
        try service.set("fail-upload", "Libmpv.xcframework.zip")

        #expect(throws: BuildError.self) { try service.publish() }
        #expect(try service.uploads() == ["Artifacts.lock.json"])
        #expect(throws: (any Error).self) { try service.state("published") }

        try service.clear("fail-upload")
        try service.set("listed", "1")
        try service.publish()

        #expect(try service.state("published") == "1")
        #expect(try service.requests().filter { $0.contains("tag_name=") }.count == 1)
        #expect(try service.requests().filter { $0.contains("--input") && $0.contains("Artifacts.lock.json") }.count == 1)
    }

    @Test
    func `an uploaded asset with other bytes stops publication`() throws {
        let service = try Service()
        try service.set("corrupt", "1")

        #expect(throws: BuildError.self) { try service.publish() }
        #expect(throws: (any Error).self) { try service.state("published") }
    }

    @Test
    func `a release without the build marker is left alone`() throws {
        let service = try Service()
        try service.set("listed", "1")
        try service.set("created", "someone else's notes")

        #expect(throws: BuildError.self) { try service.publish() }
        #expect(try service.requests().allSatisfy { !$0.contains("--method") })
    }

    @Test
    func `a passed validation is reused only for the same bundle commit and tools`() throws {
        let service = try Service()
        var runs = 0

        func validate(commit: String = "abc", tests: String = "tests", toolchain: String = "xcode") throws {
            try service.manager.validateOnce("1.2.3", key: {
                try service.manager.validationKey(service.bundle, sourceCommit: commit, tests: tests, toolchain: ["xcode": toolchain])
            }, validate: {
                runs += 1
                return try service.receipt()
            })
        }

        try validate()
        try validate()
        #expect(runs == 1)

        try validate(commit: "def")
        try validate(tests: "other")
        try validate(toolchain: "other")
        #expect(runs == 4)

        try put("changed", service.bundle.appendingPathComponent("Libmpv.xcframework.zip"))
        try validate()
        #expect(runs == 5)
    }

    @Test
    func `a failed validation or a bundle changed during it is not recorded`() throws {
        let service = try Service()
        let file = service.bundle.appendingPathComponent("Libmpv.xcframework.zip")
        let original = try Data(contentsOf: file)
        var runs = 0

        func validate(_ body: () throws -> Void) throws {
            try service.manager.validateOnce("1.2.3", key: {
                try service.manager.validationKey(service.bundle, sourceCommit: "abc", tests: "tests", toolchain: [:])
            }, validate: {
                runs += 1
                try body()
                return try service.receipt()
            })
        }

        #expect(throws: BuildError.self) { try validate { throw BuildError("A consumer test failed") } }
        #expect(throws: BuildError.self) { try validate { try put("changed", file) } }

        try put(original, file)
        try validate {}
        #expect(runs == 3)
    }

    @Test
    func `package commands skip the keychain`() throws {
        let service = try Service()
        _ = try? service.manager.graph.runner.swiftPackage("package", ["--version"])

        let command = try files(service.manager.graph.runner.logs).first { $0.lastPathComponent.hasSuffix("command.json") }
        #expect(try String(contentsOf: #require(command), encoding: .utf8).contains("package\\n--disable-keychain\\n--version"))
    }

    @Test
    func `a command past its time limit fails with its log`() throws {
        let service = try Service()
        let started = Date()

        #expect {
            try service.manager.graph.runner.run("/bin/sleep", ["60"], timeout: 0.2)
        } throws: { String(describing: $0).contains("/bin/sleep did not finish") }

        #expect(Date().timeIntervalSince(started) < 30)
        try service.manager.graph.runner.run("/usr/bin/true", timeout: 60)
    }
}

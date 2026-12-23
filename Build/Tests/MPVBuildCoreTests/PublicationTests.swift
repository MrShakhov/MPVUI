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
            unfinished = state / ("starter-" + file.name)
            return {"id": sum(file.name.encode()), "name": file.name, "state": "starter" if unfinished.exists() else "uploaded"}

        def release():
            return {
                "id": 42, "tag_name": (state / "tag").read_text() if (state / "tag").exists() else "1.2.3", "draft": not (state / "published").exists(),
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
        elif method == "DELETE":
            file = next(file for file in assets.iterdir() if asset(file)["id"] == int(path.rsplit("/", 1)[1]))
            (state / ("starter-" + file.name)).unlink()
            file.unlink()
        elif method == "GET" and not path.endswith("?per_page=100"):
            if not path.endswith("/42"):
                fail("Not Found (HTTP 404)")
            print(json.dumps(release()))
        elif method == "GET":
            print(json.dumps([[release()] if (state / "listed").exists() else []]))
        elif path.startswith("https://uploads.github.com/repos/owner/fork/releases/42/assets?"):
            name = urllib.parse.parse_qs(urllib.parse.urlsplit(path).query)["name"][0]
            if (state / "fail-upload").exists() and (state / "fail-upload").read_text() == name:
                (assets / name).write_text("")
                (state / ("starter-" + name)).write_text("1")
                fail("Bad Gateway (HTTP 502)")
            if (assets / name).exists():
                fail("Validation Failed: already_exists (HTTP 422)")
            content = pathlib.Path(args[args.index("--input") + 1]).read_text()
            (assets / name).write_text("other bytes" if (state / "corrupt").exists() else content)
            print(json.dumps(asset(assets / name)))
        elif method == "PATCH" and path == "repos/owner/fork/releases/42":
            # GitHub removes the tag when the request doesn't name it.
            tag = next((value[9:] for value in args if value.startswith("tag_name=")), "untagged-0f0")
            (state / "tag").write_text(tag)
            if not (state / "keeps-draft").exists():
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
            let source = root.appendingPathComponent("checkout")
            try put("// Tool", source.appendingPathComponent("Build/Sources/MPVBuildCore/Tool.swift"))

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
                root: source,
                native: native,
                store: store,
                runner: runner,
                inputs: InputStore(store: store, runner: runner, root: source, offline: false)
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

        func writes() throws -> [String] {
            try requests().filter { $0.contains("--method") }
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

        let writes = try service.writes()
        #expect(writes.count == 4)
        #expect(writes[0].contains("repos/owner/fork/releases --raw-field tag_name=1.2.3 --raw-field target_commitish=abc"))
        #expect(writes[3].contains("--method PATCH repos/owner/fork/releases/42 "))
    }

    @Test
    func `a published release keeps its tag and gets the current commit`() throws {
        let service = try Service()
        try service.publish()

        #expect(try service.state("tag") == "1.2.3")
        #expect(try #require(service.requests().last { $0.contains("PATCH") }).contains("target_commitish=abc"))
    }

    @Test(arguments: [false, true])
    func `an interrupted publication continues its draft`(isListed: Bool) throws {
        let service = try Service()
        try service.set("fail-upload", "Libmpv.xcframework.zip")

        // The failed upload leaves an empty asset behind, and the listing doesn't show the draft.
        #expect(throws: BuildError.self) { try service.publish() }
        #expect(throws: BuildError.self) { try service.publish() }
        #expect(throws: (any Error).self) { try service.state("published") }

        if isListed {
            try remove(service.manager.draftRecord("1.2.3"))
            try service.set("listed", "1")
        }

        try service.clear("fail-upload")
        try service.publish()

        #expect(try service.state("published") == "1")
        #expect(try service.requests().filter { $0.contains("draft=true") }.count == 1)
        #expect(try service.requests().filter { $0.contains("--input") && $0.contains("Artifacts.lock.json") }.count == 1)
    }

    @Test
    func `a draft deleted by hand is created again`() throws {
        let service = try Service()
        try write(["id": 7], service.manager.draftRecord("1.2.3"))
        try service.publish()

        #expect(try service.state("published") == "1")
    }

    @Test(arguments: [false, true])
    func `a published release is never changed`(isComplete: Bool) throws {
        let service = try Service()
        try service.publish()
        let writes = try service.writes()

        if isComplete {
            try service.publish()
        } else {
            try service.clear("assets/Libmpv.xcframework.zip")
            #expect(throws: BuildError.self) { try service.publish() }
        }

        #expect(try service.writes() == writes)
    }

    @Test
    func `an unexpected asset or a release that stays a draft stops publication`() throws {
        let service = try Service()
        try service.set("listed", "1")
        try service.set("created", "MPVBuild build inputs: f00")
        try service.set("assets/other.zip", "bytes")

        #expect(throws: BuildError.self) { try service.publish() }
        #expect(try service.writes().isEmpty)

        try service.clear("assets/other.zip")
        try service.set("keeps-draft", "1")
        #expect(throws: BuildError.self) { try service.publish() }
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
        #expect(try service.writes().isEmpty)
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

        try put("// Changed", service.manager.graph.codeRoot.appendingPathComponent("Tool.swift"))
        try validate()
        #expect(runs == 5)

        try put("changed", service.bundle.appendingPathComponent("Libmpv.xcframework.zip"))
        try validate()
        #expect(runs == 6)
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

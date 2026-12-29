import Foundation

/// The upload state machine is independent of candidate validation, so interruptions can be tested without a release service.
/// Each write answers with the object it made. A lookup right after a write can miss it, so none follows one.
struct ArtifactPublication {

    let find: () throws -> [String: Any]?
    let create: () throws -> [String: Any]
    let upload: (URL, _ release: [String: Any]) throws -> [String: Any]
    let download: (_ asset: [String: Any], URL) throws -> Void
    let discard: (_ asset: [String: Any]) throws -> Void
    let publish: (_ release: [String: Any]) throws -> [String: Any]

    func run(bundle: URL, expected: [String], marker: String, verification: URL) throws {
        let release = try find() ?? create()
        let isDraft = release["draft"] as? Bool == true

        try require(
            (release["body"] as? String)?.components(separatedBy: .newlines).contains(marker) == true,
            "Existing release is not an owned matching candidate"
        )

        guard let assets = release["assets"] as? [[String: Any]] else { throw BuildError("Missing asset inventory") }

        var existing: [String: [String: Any]] = [:]

        for asset in assets {
            guard let name = asset["name"] as? String else { throw BuildError("Missing asset name") }

            try require(existing[name] == nil && expected.contains(name), "Duplicate or unexpected published asset")

            // GitHub keeps an empty asset for an upload that failed on its side. It holds the name until it's deleted.
            if isDraft, asset["state"] as? String == "starter" {
                try discard(asset)
            } else {
                existing[name] = asset
            }
        }

        for name in expected {
            let file = try contained(bundle, name)
            let asset: [String: Any]

            if let present = existing[name] {
                asset = present
            } else {
                try require(isDraft, "Published release is incomplete; refusing to mutate it")
                asset = try upload(file, release)
                try require(asset["name"] as? String == name, "Uploaded asset missing: \(name)")
            }

            let downloaded = verification.appendingPathComponent("verify-" + name)
            try download(asset, downloaded)
            try require(digest(downloaded) == digest(file), "Existing/uploaded asset differs; refusing overwrite: \(name)")
        }

        if isDraft {
            try require(publish(release)["draft"] as? Bool == false, "Release is still a draft")
        }
    }
}

struct ReleaseRecord: Codable {

    let nativeInputFingerprint: String
    let sourceCommit: String
    let sourceRepository: String?
    let sourceWasDirty: Bool
    let hostArchitecture: String
    let toolchain: [String: String]
    let artifacts: [String: String]
    let tests: ConsumerTestRecord
    let createdAt: String
}

struct ReleaseManager {

    let graph: BuildGraph

    var repository: String {
        graph.native.apple.publication.repository
    }

    var credentials: [String: String] {
        var result: [String: String] = [:]

        for name in ["GH_TOKEN", "GITHUB_TOKEN", "GH_HOST", "GH_CONFIG_DIR"] {
            if let value = ProcessInfo.processInfo.environment[name] {
                result[name] = value
            }
        }

        return result
    }

    static func publishedFiles(_ index: ArtifactIndex) -> [String] {
        index.products.map(\.archive) + ["Artifacts.lock.json", "Inputs.lock.json"]
    }

    static func validateCandidate(_ index: ArtifactIndex, native: NativeLock, fingerprint: String, tag: String?) throws {
        try Generator.validate(index, native: native, release: true)
        try require(index.nativeInputFingerprint == fingerprint, "Candidate build inputs differ from current inputs")

        if let tag {
            try require(index.releaseID == tag, "Candidate release tag differs from --tag")
        }
    }

    static func githubRepository(_ remote: String) throws -> String {
        let prefixes = ["https://github.com/", "ssh://git@github.com/", "git@github.com:"]

        guard let prefix = prefixes.first(where: remote.hasPrefix)
        else { throw BuildError("Publication requires a GitHub origin repository") }

        var name = String(remote.dropFirst(prefix.count))

        if name.hasSuffix(".git") {
            name.removeLast(4)
        }

        try require(
            name.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
            "Invalid GitHub origin repository"
        )

        return name
    }

    static func findRelease(_ tag: String, repository: String, request: ([String]) throws -> String) throws -> [String: Any]? {
        try require(tag.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil, "Invalid release ID")

        do {
            let json = try request(["api", "repos/\(repository)/releases/tags/\(tag)"])

            guard let value = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
            else { throw BuildError("Invalid GitHub release response") }

            return value
        } catch {
            guard String(describing: error).contains("HTTP 404") else { throw error }
        }

        // The tag endpoint only finds published releases. Authenticated listing also
        // includes drafts, including a new draft whose Git tag does not yet exist.
        let json = try request(["api", "--paginate", "--slurp", "repos/\(repository)/releases?per_page=100"])

        guard let pages = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[[String: Any]]]
        else { throw BuildError("Invalid GitHub release listing") }

        let matches = pages.flatMap(\.self).filter { $0["tag_name"] as? String == tag }
        try require(matches.count <= 1, "Multiple releases have the requested tag")

        return matches.first
    }

    func validateCandidate(_ candidate: URL, tag: String?) throws {
        let index = try read(ArtifactIndex.self, candidate.appendingPathComponent("Artifacts.lock.json"))
        try Self.validateCandidate(index, native: graph.native, fingerprint: Packager(graph: graph).nativeFingerprint(), tag: tag)

        try require(
            fingerprint(read(NativeLock.self, candidate.appendingPathComponent("Inputs.lock.json"))) == fingerprint(graph.native),
            "Candidate input lock differs from current inputs"
        )
    }

    func sourceRepository() throws -> String {
        try Self.githubRepository(graph.runner.run("git", ["remote", "get-url", "origin"], cwd: graph.root))
    }

    @discardableResult
    func gh(_ args: [String], output: URL? = nil) throws -> String {
        try require(!graph.inputs.offline, "Release network operations are unavailable with --offline")
        return try graph.runner.run("gh", args, env: credentials, output: output)
    }

    func verifyPublicURL(_ artifact: Artifact) throws {
        try require(!graph.inputs.offline, "Public URL verification requires network access")

        let file = graph.runner.logs.appendingPathComponent("public-\(UUID().uuidString).zip")
        defer { try? remove(file) }

        try graph.runner.run(
            "/usr/bin/curl",
            ["--fail", "--location", "--retry", "3", "--proto", "=https", "--proto-redir", "=https", "--output", file.path, artifact.url]
        )

        try require(digest(file) == artifact.sha256, "Public consumer URL returned different bytes: \(artifact.target)")
    }

    func sourceNotices() throws -> Data {
        var notices = "MPVUI source notices\n\nBuild inputs, dependency artifacts and ordered patches are identified in Inputs.lock.json.\n"

        for source in graph.native.sources(for: .apple) {
            let prepared = try graph.inputs.prepare(source)

            notices += "\n\(source.id) — \(source.commit)\n"

            let names = source.id == "mpv" ? ["Copyright", "LICENSE.GPL", "LICENSE.LGPL"] : [
                "LICENSE.md",
                "COPYING.GPLv3",
                "COPYING.LGPLv3"
            ]

            for name in names {
                try notices += "\n===== \(source.id)/\(name) =====\n" + String(
                    contentsOf: prepared.appendingPathComponent(name),
                    encoding: .utf8
                ) + "\n"
            }
        }

        return Data(notices.utf8)
    }

    func bundle(candidate: URL, receipt: URL) throws -> URL {
        let index = try read(ArtifactIndex.self, candidate.appendingPathComponent("Artifacts.lock.json"))
        try Generator.validate(index, native: graph.native, release: true)

        let tests = try read(ConsumerTestRecord.self, receipt)

        try require(
            tests.complete && tests.key == ConsumerTests(graph: graph).testKey(index, nativeOnly: false),
            "Stale candidate test receipt"
        )

        let artifacts = Dictionary(uniqueKeysWithValues: index.products.map { ($0.archive, $0.sha256) })
        try require(tests.artifactDigests == artifacts, "Tests refer to different artifact bytes")

        let sourceCommit = try graph.runner.run("git", ["rev-parse", "HEAD"], cwd: graph.root)
        let dirty = try !graph.runner.run("git", ["status", "--porcelain"], cwd: graph.root).isEmpty

        let releaseRecord = try ReleaseRecord(
            nativeInputFingerprint: index.nativeInputFingerprint,
            sourceCommit: sourceCommit,
            sourceRepository: sourceRepository(),
            sourceWasDirty: dirty,
            hostArchitecture: graph.runner.run("/usr/bin/uname", ["-m"]),
            toolchain: graph.runner.doctor(graph.native.apple.toolchain),
            artifacts: artifacts,
            tests: tests,
            createdAt: ISO8601DateFormatter().string(from: Date())
        )

        let notices = try sourceNotices()

        let key = try fingerprint([
            "native": index.nativeInputFingerprint,
            "lock": fingerprint(graph.native),
            "tests": tests.key,
            "artifacts": fingerprint(artifacts),
            "commit": sourceCommit,
            "dirty": String(dirty),
            "notices": hash(notices),
            "publication": digest(graph.codeRoot.appendingPathComponent("Publication.swift"))
        ])

        return try graph.store.node(stage: "bundles", name: index.releaseID, key: key) { output in
            for artifact in index.products {
                let file = candidate.appendingPathComponent(artifact.archive)
                try require(digest(file) == artifact.sha256, "Candidate changed before bundling")
                try fm.copyItem(at: file, to: output.appendingPathComponent(artifact.archive))
            }

            for name in ["Artifacts.lock.json", "Inputs.lock.json", "RECIPE_LICENSE"] {
                try fm.copyItem(
                    at: candidate.appendingPathComponent(name),
                    to: output.appendingPathComponent(name)
                )
            }

            try put(notices, output.appendingPathComponent("SOURCE_NOTICES.txt"))
            try write(releaseRecord, output.appendingPathComponent("release-record.json"))

            return ["exact-tested-bytes", "complete-release-inventory", "release-record"]
        }
    }

    func release(_ tag: String, repository selectedRepository: String? = nil) throws -> [String: Any]? {
        try Self.findRelease(tag, repository: selectedRepository ?? repository) { try gh($0) }
    }

    func assets(_ release: [String: Any]) throws -> [String: [String: Any]] {
        guard let values = release["assets"] as? [[String: Any]] else { throw BuildError("Invalid release asset inventory") }

        var result: [String: [String: Any]] = [:]

        for value in values {
            guard let name = value["name"] as? String else { throw BuildError("Asset name missing") }

            try require(result[name] == nil, "Duplicate published asset \(name)")
            result[name] = value
        }

        return result
    }

    func download(_ asset: [String: Any], destination: URL) throws {
        guard let id = asset["id"] as? Int else { throw BuildError("Missing GitHub asset identity") }

        try gh(["api", "-H", "Accept: application/octet-stream", "repos/\(repository)/releases/assets/\(id)"], output: destination)
    }

    /// Sends a GitHub API request whose answer is one object.
    func object(_ args: [String]) throws -> [String: Any] {
        let json = try gh(["api"] + args)

        guard let value = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { throw BuildError("Invalid GitHub API response") }

        return value
    }

    func identity(_ value: [String: Any]) throws -> Int {
        guard let id = value["id"] as? Int else { throw BuildError("Missing GitHub object identity") }

        return id
    }

    func draftRecord(_ tag: String) throws -> URL {
        try graph.store.path("publications/\(repository)/\(tag).json")
    }

    /// Finds the draft this store created by its ID, since a listing can miss a fresh one. Falls back to the tag.
    func releaseInProgress(_ tag: String) throws -> [String: Any]? {
        let record = try draftRecord(tag)

        if exists(record) {
            do {
                let value = try object(["repos/\(repository)/releases/\(read([String: Int].self, record)["id"] ?? 0)"])

                if value["tag_name"] as? String == tag {
                    return value
                }
            } catch {
                guard String(describing: error).contains("HTTP 404") else { throw error }
            }
        }

        return try release(tag)
    }

    /// Connects the upload state machine to GitHub. A draft is addressed by its ID, since lookups by tag can miss it.
    func publication(of tag: String, notes: String, target: @escaping () throws -> String) -> ArtifactPublication {
        ArtifactPublication(
            find: { try releaseInProgress(tag) },
            create: {
                let created = try object([
                    "--method",
                    "POST",
                    "repos/\(repository)/releases",
                    "--raw-field",
                    "tag_name=" + tag,
                    "--raw-field",
                    "target_commitish=" + target(),
                    "--raw-field",
                    "name=" + tag,
                    "--raw-field",
                    "body=" + notes,
                    "--field",
                    "draft=true",
                ])

                try write(["id": identity(created)], draftRecord(tag))
                return created
            },
            upload: { file, release in
                // The upload address ends with a URI template for its query.
                guard let template = release["upload_url"] as? String,
                      let address = template.components(separatedBy: "{").first,
                      var components = URLComponents(string: address)
                else { throw BuildError("Missing GitHub upload address") }

                components.queryItems = [URLQueryItem(name: "name", value: file.lastPathComponent)]

                return try object([
                    "--method",
                    "POST",
                    components.string!,
                    "--header",
                    "Content-Type: application/" + (file.pathExtension == "zip" ? "zip" : "json"),
                    "--input",
                    file.path,
                ])
            },
            download: { asset, destination in try download(asset, destination: destination) },
            discard: { asset in try gh(["api", "--method", "DELETE", "repos/\(repository)/releases/assets/\(identity(asset))"]) },
            publish: { release in
                // Without its tag name in the request, GitHub detaches the release from the tag. A draft from an earlier
                // commit gets this one's target.
                let published = try object([
                    "--method",
                    "PATCH",
                    "repos/\(repository)/releases/\(identity(release))",
                    "--raw-field",
                    "tag_name=" + tag,
                    "--raw-field",
                    "target_commitish=" + target(),
                    "--field",
                    "draft=false",
                ])

                try require(published["tag_name"] as? String == tag, "Published release lost its tag \(tag)")
                return published
            }
        )
    }

    /// Identifies everything a consumer validation of a bundle depends on.
    func validationKey(_ bundle: URL, sourceCommit: String, tests: String, toolchain: [String: String]) throws -> String {
        struct Identity: Encodable {

            let bundle: [String: String]
            let sourceCommit: String
            let implementation: [String: String]
            let tests: String
            let toolchain: [String: String]
            let system: String
        }

        return try fingerprint(Identity(
            bundle: tree(bundle),
            sourceCommit: sourceCommit,
            implementation: tree(graph.codeRoot),
            tests: tests,
            toolchain: toolchain,
            system: ProcessInfo.processInfo.operatingSystemVersionString
        ))
    }

    /// Validates a bundle once, so retrying a failed upload doesn't repeat the consumer tests.
    /// Only a validation that passed with the same key before and after it is recorded.
    func validateOnce(_ name: String, key: () throws -> String, validate: () throws -> URL) throws {
        let expected = try key()

        _ = try graph.store.node(stage: "test-results", name: "publication-" + name, key: expected) { output in
            let receipt = try validate()
            try require(key() == expected, "Bundle, source, or toolchain changed during validation")
            try fm.copyItem(at: receipt, to: output.appendingPathComponent("receipt.json"))

            return ["consumer-tests"]
        }
    }

    func publishArtifacts(_ bundle: URL) throws {
        let index = try read(ArtifactIndex.self, bundle.appendingPathComponent("Artifacts.lock.json"))
        try Generator.validate(index, native: graph.native, release: true)

        try require(
            index.nativeInputFingerprint == Packager(graph: graph).nativeFingerprint(),
            "Candidate build inputs differ from current inputs"
        )

        try require(
            fingerprint(read(NativeLock.self, bundle.appendingPathComponent("Inputs.lock.json"))) == fingerprint(graph.native),
            "Bundled input lock differs from publication inputs"
        )

        try require(
            digest(bundle.appendingPathComponent("RECIPE_LICENSE")) == digest(graph.root.appendingPathComponent("Build/RECIPE_LICENSE")),
            "Bundled recipe license differs from source"
        )

        try require(
            Data(contentsOf: bundle.appendingPathComponent("SOURCE_NOTICES.txt")) == sourceNotices(),
            "Bundled source notices differ from locked sources"
        )

        let releaseRecord = try read(ReleaseRecord.self, bundle.appendingPathComponent("release-record.json"))
        let sourceRepository = try sourceRepository()

        try require(
            (releaseRecord.sourceRepository ?? repository) == sourceRepository,
            "Candidate source repository differs from publication checkout"
        )

        try require(
            releaseRecord.nativeInputFingerprint == index.nativeInputFingerprint && releaseRecord
                .artifacts == Dictionary(uniqueKeysWithValues: index.products.map { (
                    $0.archive,
                    $0.sha256
                ) }),
            "Candidate release record differs from the indexed bytes"
        )

        try require(
            releaseRecord.sourceCommit == graph.runner.run("git", ["rev-parse", "HEAD"], cwd: graph.root),
            "Publication checkout differs from candidate source commit"
        )

        try require(!releaseRecord.sourceWasDirty, "Publication requires a candidate made from committed source")

        try require(
            graph.runner.run("git", ["status", "--porcelain"], cwd: graph.root).isEmpty,
            "Publication requires a clean source checkout"
        )

        // Validate the exact bytes and consumers before publication, including cached candidates.
        let consumers = ConsumerTests(graph: graph)

        try validateOnce(index.releaseID, key: {
            try validationKey(
                bundle,
                sourceCommit: graph.runner.run("git", ["rev-parse", "HEAD"], cwd: graph.root),
                tests: consumers.testKey(index, nativeOnly: false),
                toolchain: graph.runner.doctor(graph.native.apple.toolchain)
            )
        }, validate: { try consumers.run(bundle) })

        let lock = try FileLock(graph.store.path("locks/publish-\(index.releaseID).lock"))
        defer { withExtendedLifetime(lock) {} }

        let marker = "MPVBuild build inputs: " + index.nativeInputFingerprint

        let publication = publication(
            of: index.releaseID,
            notes: marker + "\n\nImmutable build artifacts and verification records. Package adoption is a separate step.\n"
        ) {
            // A separate artifact repository does not contain the package repository's source commit.
            // Its artifact tag identifies stored assets; the release record retains the actual build repository/commit.
            try repository == sourceRepository
                ? releaseRecord.sourceCommit
                : gh(["api", "repos/\(repository)", "--jq", ".default_branch"])
        }

        let expected = Self.publishedFiles(index)

        try publication.run(
            bundle: bundle,
            expected: expected,
            marker: marker,
            verification: graph.runner.logs
        )

        print("Published verified artifact release: \(index.releaseID)")
    }

    func adopt(_ id: String, authenticated: Bool = false) throws {
        guard let published = try release(id),
              published["draft"] as? Bool == false else { throw BuildError("Artifact release must already be published") }

        let available = try assets(published)
        guard let indexAsset = available["Artifacts.lock.json"] else { throw BuildError("Published artifact index missing") }

        let stage = graph.runner.logs.appendingPathComponent("adoption-\(UUID().uuidString)")
        try mkdir(stage)

        let indexPath = stage.appendingPathComponent("Artifacts.lock.json")
        try download(indexAsset, destination: indexPath)

        let index = try read(ArtifactIndex.self, indexPath)
        try Generator.validate(index, native: graph.native, release: true)

        try require(
            index.releaseID == id && index.nativeInputFingerprint == Packager(graph: graph).nativeFingerprint(),
            "Published build inputs differ from current lock/recipes"
        )

        try require(
            Set(available.keys) == Set(Self.publishedFiles(index)),
            "Published release must contain one binary ZIP and two lock files"
        )

        guard let nativeAsset = available["Inputs.lock.json"] else { throw BuildError("Published input lock missing") }

        let nativePath = stage.appendingPathComponent("Inputs.lock.json")
        try download(nativeAsset, destination: nativePath)
        try require(fingerprint(read(NativeLock.self, nativePath)) == fingerprint(graph.native), "Published input lock mismatch")

        for artifact in index.products {
            guard let asset = available[artifact.archive] else { throw BuildError("Published artifact missing: \(artifact.archive)") }

            let file = stage.appendingPathComponent(artifact.archive)
            try download(asset, destination: file)
            try require(digest(file) == artifact.sha256, "Published checksum mismatch: \(artifact.archive)")

            let extracted = stage.appendingPathComponent("inspect-" + artifact.target)
            try Archive.extract(file, to: extracted, runner: graph.runner)

            try Packager(graph: graph).verify(
                extracted.appendingPathComponent(artifact.framework + ".xcframework"),
                product: ProductDefinition.all.first { $0.target == artifact.target }!,
                slices: graph.native.apple.slices
            )

            try verifyEmbeddedBuildRecord(extracted, index: index)
        }

        // Also check unauthenticated consumer URLs, rather than relying on a maintainer's GitHub session.
        // Private GitHub release URLs fail here until a supported authenticated distribution is configured.
        if !authenticated {
            for artifact in index.products {
                try verifyPublicURL(artifact)
            }
        }

        var outputs = try Generator.files(root: graph.root, native: graph.native, index: index)
        outputs["Build/Artifacts.lock.json"] = try canonical(index) + Data([10])
        try Generator.evaluate(outputs["Package.swift"]!, runner: graph.runner)

        if authenticated {
            // Explicit private-repository bootstrap: validate fresh authenticated downloads.
            // This does not claim unauthenticated SwiftPM URLs work before the repo is public.
            _ = try ConsumerTests(graph: graph).run(stage)
        } else {
            try ConsumerTests(graph: graph).validateRemote(index)
        }

        let transaction = try FileTransaction(root: graph.root)
        try transaction.commit(outputs)
        print("Adopted verified artifact release \(id)\(authenticated ? "; authenticated bootstrap, public URL validation pending" : "")")
    }

    func verifyEmbeddedBuildRecord(_ extracted: URL, index: ArtifactIndex) throws {
        let buildRecord = try read(NativeBuildRecord.self, contained(extracted, index.buildRecordPath))

        try require(
            buildRecord.nativeInputFingerprint == index.nativeInputFingerprint,
            "Embedded build record mismatch"
        )

        try require(buildRecord.nativeLockDigest == fingerprint(graph.native), "Embedded input lock digest mismatch")

        for slice in index.products[0].slices {
            for arch in slice.architectures {
                let key = slice.id + "/" + arch
                guard let components = buildRecord.combinedInputs[key] else { throw BuildError("Missing combined library input inventory") }

                let names = ["mpv"] + FFmpegRecipe.libraries + graph.native
                    .apple
                    .dependencies
                    .filter { $0.slices.contains(slice.id) }
                    .flatMap { $0.libraries.map(\.target) }
                try require(Set(components.keys) == Set(names), "Combined library omits library dependencies")

                for sha in components.values {
                    try hex(sha)
                }
            }
        }

        let framework = extracted.appendingPathComponent(index.products[0].framework + ".xcframework")

        try require(
            Data(contentsOf: framework.appendingPathComponent("SOURCE_NOTICES.txt")) == sourceNotices(),
            "Embedded source notices mismatch"
        )

        try require(
            digest(framework.appendingPathComponent("RECIPE_LICENSE")) == digest(graph.root.appendingPathComponent("Build/RECIPE_LICENSE")),
            "Embedded recipe license mismatch"
        )
    }

    func publishPackage(_ tag: String) throws {
        try require(Generator.isVersionTag(tag), "Package tag must be SemVer")

        try require(
            graph.runner.run("git", ["rev-parse", tag + "^{commit}"], cwd: graph.root) == graph.runner.run(
                "git",
                ["rev-parse", "HEAD"],
                cwd: graph.root
            ),
            "Package tag does not identify this checkout"
        )

        try require(graph.runner.run("git", ["status", "--porcelain"], cwd: graph.root).isEmpty, "Tagged package checkout is dirty")
        try Generator.check(root: graph.root, native: graph.native, runner: graph.runner)

        let index = try read(ArtifactIndex.self, graph.root.appendingPathComponent("Build/Artifacts.lock.json"))

        for artifact in index.products {
            try verifyPublicURL(artifact)
        }

        try ConsumerTests(graph: graph).validateRemote(index)

        let packageRepository = try sourceRepository()

        if try release(tag, repository: packageRepository) != nil {
            print("Package release already exists: \(tag)")
            return
        }

        let notes = graph.runner.logs.appendingPathComponent("package-release-notes.md")
        try put("MPVUI \(tag)\n\nUses the verified artifact release `\(index.releaseID)`.\n", notes)
        try gh(["release", "create", tag, "--repo", packageRepository, "--verify-tag", "--title", tag, "--notes-file", notes.path])
    }
}

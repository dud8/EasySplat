import CoreFoundation
import Darwin
import Foundation

extension ToolchainManager {
    func validateToolchain(
        root: URL,
        dataRoot: URL? = nil,
        metallib: URL? = nil,
        requiredCapabilities: Set<ToolchainCapability>,
        repairExecutablePermissions: Bool = true,
        toolchainIdentity: String,
        integrityPolicy: ToolchainIntegrityPolicy = .unsignedDevelopmentTree
    ) async throws -> ToolchainPaths {
        try Task.checkCancellation()
        let payloadRoot = dataRoot ?? root
        let colmap = root.appendingPathComponent("bin/colmap")
        if repairExecutablePermissions { ensureExecutable(at: colmap) }
        guard fileManager.isExecutableFile(atPath: colmap.path) else {
            throw ToolchainError.missingBinary("colmap")
        }

        try await requireArm64Binary(at: colmap, label: "colmap")
        try Task.checkCancellation()

        let colmapCheck = try await runProbe(colmap.path, ["help"], launchError: "COLMAP could not be launched.")
        guard colmapCheck.terminationReason == .exit, colmapCheck.exitCode == 0 else {
            throw ToolchainError.invalidToolchain("COLMAP failed to launch (exit \(colmapCheck.exitCode)).")
        }
        try validateNativeColmapRoot(colmapCheck)

        // grepping -h on every colmap subcommand looks super paranoid until someone drops homebrew
        // colmap in here and spends an evening wondering why matching broke
        let matchesProbe = try await runProbe(
            colmap.path, ["matches_importer", "-h"],
            launchError: "COLMAP matches_importer could not be launched."
        )
        guard matchesProbe.terminationReason == .exit, matchesProbe.exitCode == 0 else {
            throw ToolchainError.invalidToolchain(
                "COLMAP matches_importer self-check failed (exit \(matchesProbe.exitCode))."
            )
        }
        try requireColmapHelpTokens(NativeColmapContract.matchesImporterOptions, in: matchesProbe, subject: "COLMAP matches_importer")

        let mapperProbe = try await runProbe(colmap.path, ["mapper", "-h"], launchError: "COLMAP mapper could not be launched.")
        guard mapperProbe.terminationReason == .exit, mapperProbe.exitCode == 0 else {
            let text = "\(mapperProbe.stdout)\n\(mapperProbe.stderr)".lowercased()
            if text.contains("library not loaded") || text.contains("no lc_rpath") {
                throw ToolchainError.invalidToolchain("COLMAP mapper failed to launch (missing dylib/rpath).")
            }
            if text.contains("not recognized") || text.contains("unknown command") || text.contains("unrecognized command") {
                throw ToolchainError.invalidToolchain("COLMAP does not include the required mapper command.")
            }
            throw ToolchainError.invalidToolchain("COLMAP mapper self-check failed (exit \(mapperProbe.exitCode)).")
        }
        try requireColmapHelpTokens(NativeColmapContract.mapperOptions, in: mapperProbe, subject: "COLMAP mapper")

        let vocabProbe = try await runProbe(
            colmap.path, ["local_vocab_retriever", "-h"],
            launchError: "COLMAP local_vocab_retriever could not be launched."
        )
        guard vocabProbe.terminationReason == .exit, vocabProbe.exitCode == 0 else {
            let text = "\(vocabProbe.stdout)\n\(vocabProbe.stderr)".lowercased()
            if text.contains("not recognized") || text.contains("unknown command") || text.contains("unrecognized command") {
                throw ToolchainError.invalidToolchain("COLMAP does not include the required local_vocab_retriever command.")
            }
            throw ToolchainError.invalidToolchain(
                "COLMAP local_vocab_retriever self-check failed (exit \(vocabProbe.exitCode))."
            )
        }
        try requireColmapHelpTokens(
            NativeColmapContract.vocabularyOptions,
            in: vocabProbe,
            subject: "COLMAP local_vocab_retriever"
        )

        let da3 = try await validateDa3Toolchain(
            root: root,
            requiredCapabilities: requiredCapabilities,
            repairExecutablePermissions: repairExecutablePermissions
        )

        let msplat = root.appendingPathComponent("bin/easysplat-train")
        let msplatMetallib = metallib ?? root.appendingPathComponent("bin/default.metallib")
        let msplatRoot = payloadRoot.appendingPathComponent("msplat", isDirectory: true)
        let msplatBuildInfo = msplatRoot.appendingPathComponent("build_info.json")
        let msplatLicense = msplatRoot.appendingPathComponent("LICENSE")
        try Task.checkCancellation()
        try rejectLegacyMsplatFootprint(root: root, dataRoot: payloadRoot)

        for (url, error) in [
            (msplat, ToolchainError.missingBinary("bin/easysplat-train")),
            (msplatMetallib, ToolchainError.missingLibrary("bin/default.metallib")),
            (msplatBuildInfo, ToolchainError.missingLibrary("msplat/build_info.json")),
            (msplatLicense, ToolchainError.missingLibrary("msplat/LICENSE")),
        ] where !pathExistsIncludingSymlink(url) {
            throw error
        }

        let runtimeVersion = try await validateNativeMsplatClosure(
            integrityPolicy: integrityPolicy,
            root: root,
            dataRoot: payloadRoot,
            executable: msplat,
            metallib: msplatMetallib,
            buildInfo: msplatBuildInfo,
            license: msplatLicense
        )
        try Task.checkCancellation()
        if repairExecutablePermissions { ensureExecutable(at: msplat) }
        guard fileManager.isExecutableFile(atPath: msplat.path) else {
            throw ToolchainError.missingBinary("bin/easysplat-train")
        }
        try await requireArm64Binary(at: msplat, label: "easysplat-train")
        try await validateMsplatSelfCheck(executable: msplat, metallib: msplatMetallib, runtimeVersion: runtimeVersion)

        return ToolchainPaths(
            root: root,
            dataRoot: payloadRoot,
            toolchainIdentity: toolchainIdentity,
            integrityPolicy: integrityPolicy,
            colmap: colmap,
            msplat: msplat,
            metallib: msplatMetallib,
            da3: da3
        )
    }

    private func runProbe(_ path: String, _ args: [String], launchError: String) async throws -> SubprocessResult {
        try Task.checkCancellation()
        do {
            return try await runner.runAsync(path, args)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw ToolchainError.invalidToolchain(launchError)
        }
    }

    private func validateDa3Toolchain(
        root: URL,
        requiredCapabilities: Set<ToolchainCapability>,
        repairExecutablePermissions: Bool
    ) async throws -> Da3Toolchain {
        let da3Root = root.appendingPathComponent("da3_mps", isDirectory: true)
        let sfmTool = da3Root.appendingPathComponent("bin/easysplat_da3_sfm")
        let python = da3Root.appendingPathComponent("python/bin/python3")
        let buildInfo = da3Root.appendingPathComponent("build_info.json")
        let appSentinel = da3Root.appendingPathComponent("app/easysplat_da3_sfm/run.py")
        let models = da3Root.appendingPathComponent("models", isDirectory: true)
        let modelBundle = models.appendingPathComponent("DA3-BASE", isDirectory: true)
        let smallModelBundle = models.appendingPathComponent("DA3-SMALL", isDirectory: true)
        let vendorSentinel = da3Root.appendingPathComponent("vendor/depth-anything-3/src/depth_anything_3/api.py")

        let needsBase = requiredCapabilities.contains(.da3Base)
        let needsSmall = requiredCapabilities.contains(.da3Small)
        if requiredCapabilities.contains(.da3Runtime) || needsBase || needsSmall {
            for (url, error) in [
                (sfmTool, ToolchainError.missingBinary("da3_mps/bin/easysplat_da3_sfm")),
                (python, ToolchainError.missingBinary("da3_mps/python/bin/python3")),
                (buildInfo, ToolchainError.missingLibrary("da3_mps/build_info.json")),
                (appSentinel, ToolchainError.missingLibrary("da3_mps/app/easysplat_da3_sfm/run.py")),
                (vendorSentinel, ToolchainError.missingLibrary("da3_mps/vendor/depth-anything-3")),
            ] where !fileManager.fileExists(atPath: url.path) {
                throw error
            }
            if repairExecutablePermissions {
                ensureExecutable(at: sfmTool)
                ensureExecutable(at: python)
            }
            guard fileManager.isExecutableFile(atPath: sfmTool.path) else {
                throw ToolchainError.missingBinary("da3_mps/bin/easysplat_da3_sfm")
            }
            guard fileManager.isExecutableFile(atPath: python.path) else {
                throw ToolchainError.missingBinary("da3_mps/python/bin/python3")
            }
            try validateBuildInfo(at: buildInfo, expectedToolchainName: "da3_mps")
            try await requireArm64Binary(at: python, label: "da3_mps python")
            let da3Check = try await runProbe(sfmTool.path, ["--help"], launchError: "da3_mps could not be launched.")
            guard da3Check.exitCode == 0 else {
                throw ToolchainError.invalidToolchain("da3_mps failed to launch (exit \(da3Check.exitCode)).")
            }
        }
        if needsBase || needsSmall, !fileManager.fileExists(atPath: models.path) {
            throw ToolchainError.missingLibrary("da3_mps/models")
        }
        if needsBase {
            for name in ["model.safetensors", "config.json", "easysplat_model_info.json"] {
                guard fileManager.fileExists(atPath: modelBundle.appendingPathComponent(name).path) else {
                    throw ToolchainError.missingLibrary("da3_mps/models/DA3-BASE/\(name)")
                }
            }
        }
        if needsSmall {
            for name in ["model.safetensors", "config.json", "easysplat_model_info.json"] {
                guard fileManager.fileExists(atPath: smallModelBundle.appendingPathComponent(name).path) else {
                    throw ToolchainError.missingLibrary("da3_mps/models/DA3-SMALL/\(name)")
                }
            }
        }
        return Da3Toolchain(
            root: da3Root,
            sfmTool: sfmTool,
            python: python,
            models: models,
            modelBundle: modelBundle,
            smallModelBundle: smallModelBundle
        )
    }

    func ensureExecutable(at url: URL) {
        guard fileManager.fileExists(atPath: url.path),
              !fileManager.isExecutableFile(atPath: url.path) else { return }
        try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func validateNativeColmapRoot(_ result: SubprocessResult) throws {
        let lines = colmapHelpLines(in: result)
        var insideCommands = false
        var commands = Set<String>()
        for line in lines {
            if line == "Available commands:" {
                insideCommands = true
                continue
            }
            guard insideCommands else { continue }
            let fields = line.split(whereSeparator: \Character.isWhitespace)
            if fields.count == 1 { commands.insert(String(fields[0])) }
        }
        let missing = NativeColmapContract.rootCommands.subtracting(commands).sorted()
        let unexpected = commands.subtracting(NativeColmapContract.rootCommands).sorted()
        if !missing.isEmpty || !unexpected.isEmpty {
            var details: [String] = []
            if !missing.isEmpty { details.append("missing: \(missing.joined(separator: ", "))") }
            if !unexpected.isEmpty { details.append("unexpected: \(unexpected.joined(separator: ", "))") }
            throw ToolchainError.invalidToolchain("Native COLMAP command surface is invalid (\(details.joined(separator: "; "))).")
        }
    }

    private func requireColmapHelpTokens(
        _ required: Set<String>,
        in result: SubprocessResult,
        subject: String
    ) throws {
        let declared = Set(colmapHelpLines(in: result).compactMap { line -> String? in
            guard line.hasPrefix("--") else { return nil }
            let option = line.dropFirst(2).prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }
            return option.isEmpty ? nil : String(option)
        })
        let missing = required.subtracting(declared).sorted()
        guard missing.isEmpty else {
            let suffix = missing.count == 1 ? "" : "s"
            throw ToolchainError.invalidToolchain("\(subject) is missing required option\(suffix): \(missing.joined(separator: ", ")).")
        }
    }

    private func colmapHelpLines(in result: SubprocessResult) -> [String] {
        "\(result.stdout)\n\(result.stderr)".split(whereSeparator: \Character.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    func validateBuildInfo(at url: URL, expectedToolchainName: String) throws {
        let data: Data
        do {
            data = try BoundedFileReader.readRegularFile(at: url, maximumBytes: 1_048_576)
        } catch {
            throw ToolchainError.invalidToolchain("\(expectedToolchainName) build_info.json could not be read.")
        }
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ToolchainError.invalidToolchain("\(expectedToolchainName) build_info.json is not valid JSON.")
        }
        let requiredKeys = ["toolchain_name", "source_path", "python_version", "torch_version", "torchvision_version"]
        let missing = requiredKeys.filter {
            guard let value = payload[$0] else { return true }
            if let text = value as? String { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }
        if !missing.isEmpty {
            throw ToolchainError.invalidToolchain(
                "\(expectedToolchainName) build_info.json is missing required keys: \(missing.joined(separator: ", "))."
            )
        }
        let toolchainName = (payload["toolchain_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard toolchainName == expectedToolchainName else {
            throw ToolchainError.invalidToolchain(
                "\(expectedToolchainName) build_info.json toolchain_name mismatch (got \(toolchainName ?? "nil"))."
            )
        }
    }

    func validateNativeMsplatClosure(
        integrityPolicy: ToolchainIntegrityPolicy = .unsignedDevelopmentTree,
        root: URL,
        dataRoot: URL,
        executable: URL,
        metallib: URL,
        buildInfo: URL,
        license: URL
    ) async throws -> String {
        try Task.checkCancellation()
        let msplatRoot = dataRoot.appendingPathComponent("msplat", isDirectory: true)
        for (url, container) in [
            (executable, root), (metallib, dataRoot), (msplatRoot, dataRoot), (buildInfo, dataRoot), (license, dataRoot),
        ] {
            if let symlink = firstSymbolicLinkComponent(from: container, through: url) {
                throw ToolchainError.invalidToolchain(
                    "Native msplat closure contains a symbolic link: \(projectRelativePath(symlink, root: container))."
                )
            }
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: msplatRoot.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ToolchainError.missingLibrary("msplat")
        }
        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: msplatRoot,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: []
            )
        } catch {
            throw ToolchainError.invalidToolchain("Native msplat closure could not be enumerated.")
        }
        let names = Set(entries.map(\.lastPathComponent))
        let expectedFiles = Set(["LICENSE", "build_info.json"])
        guard names == expectedFiles else {
            let unexpected = names.subtracting(expectedFiles).sorted()
            let missing = expectedFiles.subtracting(names).sorted()
            var details: [String] = []
            if !unexpected.isEmpty { details.append("unexpected files: \(unexpected.joined(separator: ", "))") }
            if !missing.isEmpty { details.append("missing files: \(missing.joined(separator: ", "))") }
            throw ToolchainError.invalidToolchain("Native msplat closure has \(details.joined(separator: "; ")).")
        }

        for (url, label, maxBytes) in [
            (executable, "bin/easysplat-train", Int64(128 * 1_024 * 1_024)),
            (metallib, "bin/default.metallib", Int64(512 * 1_024 * 1_024)),
            (buildInfo, "msplat/build_info.json", Int64(64 * 1_024)),
            (license, "msplat/LICENSE", Int64(4 * 1_024 * 1_024)),
        ] {
            guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.referenceCount] as? NSNumber)?.intValue ?? 1 == 1,
                  let size = (attrs[.size] as? NSNumber)?.int64Value,
                  size > 0, size <= maxBytes else {
                throw ToolchainError.invalidToolchain("Native msplat closure entry is invalid: \(label).")
            }
        }

        return try await validateMsplatBuildInfo(
            at: buildInfo, executable: executable, metallib: metallib, integrityPolicy: integrityPolicy
        )
    }

    func validateMsplatBuildInfo(
        at url: URL,
        executable: URL,
        metallib: URL,
        integrityPolicy: ToolchainIntegrityPolicy = .unsignedDevelopmentTree
    ) async throws -> String {
        try Task.checkCancellation()
        guard let data = try? Data(contentsOf: url) else {
            throw ToolchainError.invalidToolchain("msplat build_info.json could not be read.")
        }
        guard let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ToolchainError.invalidToolchain("msplat build_info.json is not valid JSON.")
        }
        func requiredString(_ key: String) throws -> String {
            guard let value = payload[key] as? String,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolchainError.invalidToolchain("msplat build_info.json key \(key) must be a non-empty string.")
            }
            return value
        }

        guard try requiredString("toolchain_name") == "msplat" else {
            throw ToolchainError.invalidToolchain("msplat build_info.json toolchain_name mismatch.")
        }
        let execExpected = try requiredString("executable_sha256")
        let metallibExpected = try requiredString("metallib_sha256")
        guard isLowercaseSHA256(execExpected), isLowercaseSHA256(metallibExpected) else {
            throw ToolchainError.invalidToolchain("msplat build_info.json binary hashes must be lowercase SHA-256.")
        }

        if integrityPolicy == .unsignedDevelopmentTree {
            let executableHash = try await sha256Hex(url: executable)
            guard executableHash == execExpected else {
                throw ToolchainError.invalidToolchain("msplat build_info.json executable_sha256 mismatch.")
            }
        }
        try Task.checkCancellation()
        let metallibHash = try await sha256Hex(url: metallib)
        guard metallibHash == metallibExpected else {
            throw ToolchainError.invalidToolchain("msplat build_info.json metallib_sha256 mismatch.")
        }

        let sourceVersion = try requiredString("source_version")
        let sourceCommit = try requiredString("source_commit")
        return "\(sourceVersion) (git \(sourceCommit.prefix(7)))"
    }

    func validateMsplatSelfCheck(executable: URL, metallib: URL, runtimeVersion: String) async throws {
        let result = try await runProbe(
            executable.path,
            ["--self-check", "--events-fd", "1", "--metallib", metallib.path],
            launchError: "easysplat-train self-check could not run."
        )
        guard result.exitCode == 0, result.terminationReason == .exit else {
            throw ToolchainError.invalidToolchain("easysplat-train self-check failed (exit \(result.exitCode)).")
        }
        let line = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.contains("\n"), !line.contains("\r"),
              let data = line.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ToolchainError.invalidToolchain("easysplat-train self-check did not emit exactly one JSONL event.")
        }
        let expectedKeys = Set([
            "event", "isolation_mode_version", "scene_bounds_status",
            "schema_version", "sequence", "status", "version",
        ])
        guard Set(event.keys) == expectedKeys,
              event["event"] as? String == "self_check",
              exactJSONInteger(event["isolation_mode_version"], equals: 1),
              event["scene_bounds_status"] as? String == "ok",
              exactJSONInteger(event["schema_version"], equals: 2),
              exactJSONInteger(event["sequence"], equals: 1),
              event["status"] as? String == "ok",
              event["version"] as? String == runtimeVersion else {
            throw ToolchainError.invalidToolchain("easysplat-train self-check event is invalid.")
        }
    }

    private func exactJSONInteger(_ value: Any?, equals expected: Int64) -> Bool {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number) else { return false }
        return number.int64Value == expected
    }

    func rejectLegacyMsplatFootprint(root: URL, dataRoot: URL) throws {
        let legacyPaths = [
            (root.appendingPathComponent("bin/msplat-train"), root),
            (dataRoot.appendingPathComponent("msplat/bin"), dataRoot),
            (dataRoot.appendingPathComponent("msplat/python"), dataRoot),
            (dataRoot.appendingPathComponent("msplat/core_extension_path.txt"), dataRoot),
        ]
        if let legacy = legacyPaths.first(where: { pathExistsIncludingSymlink($0.0) }) {
            throw ToolchainError.invalidToolchain(
                "Remove the legacy msplat footprint at \(projectRelativePath(legacy.0, root: legacy.1))."
            )
        }
    }

    func pathExistsIncludingSymlink(_ url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path) || isSymbolicLink(url)
    }

    func isSymbolicLink(_ url: URL) -> Bool {
        (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeSymbolicLink
    }

    func firstSymbolicLinkComponent(from root: URL, through candidate: URL) -> URL? {
        let root = root.standardizedFileURL
        var current = candidate.standardizedFileURL
        guard current.path == root.path || current.path.hasPrefix(root.path + "/") else { return current }
        while true {
            if isSymbolicLink(current) { return current }
            if current.path == root.path { return nil }
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { return current }
            current = parent
        }
    }

    func projectRelativePath(_ url: URL, root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : url.lastPathComponent
    }

    func isLowercaseSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            ("0"..."9").contains(Character(String($0))) || ("a"..."f").contains(Character(String($0)))
        }
    }

    func requireArm64Binary(at url: URL, label: String) async throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            throw ToolchainError.invalidToolchain("\(label) architecture check could not run.")
        }
        defer { Darwin.close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
            throw ToolchainError.invalidToolchain("\(label) is not a Mach-O binary.")
        }
        var header = [UInt8](repeating: 0, count: 12)
        var totalRead = 0
        while totalRead < header.count {
            let count = header.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: totalRead), raw.count - totalRead)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            totalRead += count
        }
        guard totalRead >= 4 else {
            throw ToolchainError.invalidToolchain("\(label) is not a Mach-O binary.")
        }
        let magic = UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        let knownMachOMagics: Set<UInt32> = [
            0xFEED_FACF, // MH_MAGIC_64
            0xCFFA_EDFE, // MH_CIGAM_64
            0xFEED_FACE, // MH_MAGIC
            0xCEFA_EDFE, // MH_CIGAM
            0xCAFE_BABE, // FAT_MAGIC / BE
            0xBEBA_FECA, // FAT_CIGAM
            0xCAFE_BABF, // FAT_MAGIC_64 / BE
            0xBFBA_FECA, // FAT_CIGAM_64
        ]
        guard knownMachOMagics.contains(magic) else {
            throw ToolchainError.invalidToolchain("\(label) is not a Mach-O binary.")
        }
        guard magic == 0xFEED_FACF, totalRead == 12 else {
            throw ToolchainError.invalidToolchain("\(label) must be an arm64-only Mach-O binary.")
        }
        let cpuType = UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
        let cpuSubtype = UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) })
        let baseSubtype = cpuSubtype & 0x00FF_FFFF
        guard cpuType == 0x0100_000C, // CPU_TYPE_ARM64
              baseSubtype == 0 || baseSubtype == 1 else { // CPU_SUBTYPE_ARM64_ALL / CPU_SUBTYPE_ARM64_V8
            throw ToolchainError.invalidToolchain("\(label) must be an arm64-only Mach-O binary.")
        }
    }
}

private enum NativeColmapContract {
    static let rootCommands: Set<String> = [
        "feature_extractor", "matches_importer", "local_vocab_retriever", "mapper",
        "point_triangulator", "bundle_adjuster", "model_analyzer", "image_undistorter",
        "model_converter", "help", "version",
    ]

    static let matchesImporterOptions: Set<String> = [
        "database_path", "match_list_path", "match_type", "FeatureMatching.use_gpu",
        "FeatureMatching.num_threads", "FeatureMatching.max_num_matches",
        "SiftMatching.cpu_brute_force_matcher", "EasySplat.require_empty_matching_results",
        "TwoViewGeometry.random_seed",
    ]

    static let mapperOptions: Set<String> = [
        "database_path", "image_path", "output_path", "Mapper.ba_global_frames_ratio",
        "Mapper.ba_global_points_ratio", "Mapper.ba_local_max_refinements",
        "Mapper.ba_global_max_refinements", "Mapper.ba_global_max_num_iterations",
        "Mapper.ba_local_max_num_iterations", "Mapper.ba_local_function_tolerance",
        "Mapper.ba_global_function_tolerance", "Mapper.ba_local_num_images",
        "Mapper.random_seed", "Mapper.min_num_matches", "Mapper.ba_refine_focal_length",
    ]

    static let vocabularyOptions: Set<String> = [
        "database_path", "output_pair_list_path", "request_digest", "query_stride",
        "query_image_list_path", "excluded_pair_list_path", "image_group_list_path",
        "image_group_list_digest", "num_images", "returned_neighbor_count",
        "minimum_frame_separation", "num_visual_words", "max_features_per_image",
        "max_training_descriptors", "num_iterations", "num_rounds", "num_checks", "num_threads",
    ]
}

import CryptoKit
import Darwin
import Foundation

extension ToolchainManager {
    static let installedTreeComponentName = "bundled-helpers"

    private static let installedTreeCapabilities = [
        ToolchainCapability.core.rawValue,
        ToolchainCapability.colmap.rawValue,
        ToolchainCapability.msplat.rawValue,
    ].sorted()

    public func installedTreeEvidence(
        root: URL,
        dataRoot: URL? = nil,
        toolchainIdentity: String,
        integrityPolicy: ToolchainIntegrityPolicy = .unsignedDevelopmentTree
    ) throws -> ToolchainInstallationEvidence {
        var sources = [(root: root, paths: try installedTreeRelativePaths(root: root))]
        if let dataRoot, dataRoot.standardizedFileURL.path != root.standardizedFileURL.path {
            sources.append((dataRoot, try installedTreeRelativePaths(root: dataRoot)))
        }
        let closure = try installedClosureEvidence(sources: sources)
        let paths = closure.fileHashes.keys.sorted()
        let component = ToolchainInstallationEvidence.SignedComponent(
            name: Self.installedTreeComponentName,
            archiveSHA256: "",
            expandedClosureSHA256: closure.contentSHA256,
            capabilities: Self.installedTreeCapabilities,
            declaredContents: paths
        )
        return ToolchainInstallationEvidence(
            toolchainVersion: toolchainIdentity,
            integrityPolicy: integrityPolicy,
            keyID: "",
            canonicalManifestSHA256: "",
            signatureSHA256: "",
            closureSHA256: closure.contentSHA256,
            installationIdentitySHA256: closure.identitySHA256,
            installedArtifacts: [Self.installedTreeComponentName: closure.contentSHA256],
            installedCapabilities: Self.installedTreeCapabilities,
            installedCriticalFileSHA256: closure.fileHashes,
            nativeTrainerBuildDigest: try nativeTrainerBuildDigest(
                root: root,
                metallib: sources.count == 1
                    ? root.appendingPathComponent("bin/default.metallib")
                    : sources[1].root.appendingPathComponent("default.metallib"),
                signedFileHashes: closure.fileHashes
            ),
            signedComponents: [component],
            provenanceRecords: try parsedProvenanceRecords(
                fileURLs: closure.fileURLs,
                files: Set(paths),
                signedHashes: closure.fileHashes
            )
        )
    }

    private func installedTreeRelativePaths(root: URL) throws -> [String] {
        let base = root.standardizedFileURL
        guard let enumerator = fileManager.enumerator(
            at: base,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [],
            errorHandler: { _, _ in false }
        ) else {
            throw ToolchainError.invalidToolchain("Installed toolchain could not be enumerated.")
        }
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        var paths: [String] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else {
                throw ToolchainError.invalidToolchain("Installed toolchain contains a file outside its root.")
            }
            paths.append(String(path.dropFirst(prefix.count)))
        }
        guard !paths.isEmpty else {
            throw ToolchainError.invalidToolchain("Installed toolchain contains no files.")
        }
        return paths.sorted()
    }

    private func installedClosureEvidence(
        sources: [(root: URL, paths: [String])]
    ) throws -> (
        contentSHA256: String,
        identitySHA256: String,
        fileHashes: [String: String],
        fileURLs: [String: URL]
    ) {
        var fileHashes: [String: String] = [:]
        var identities: [String: String] = [:]
        var fileURLs: [String: URL] = [:]
        for source in sources {
            for path in source.paths {
                let evidence = try regularFileEvidence(root: source.root, relativePath: path)
                let key = path == "default.metallib" ? "bin/default.metallib" : path
                guard fileHashes[key] == nil else {
                    throw ToolchainError.invalidToolchain("Installed toolchain declares \(key) twice.")
                }
                fileHashes[key] = evidence.sha256
                identities[key] = evidence.identity
                fileURLs[key] = source.root.appendingPathComponent(path, isDirectory: false)
            }
        }
        var closureHasher = SHA256()
        var identityHasher = SHA256()
        for key in fileHashes.keys.sorted() {
            closureHasher.update(data: Data(key.utf8))
            closureHasher.update(data: Data([0]))
            closureHasher.update(data: Data((fileHashes[key] ?? "").utf8))
            closureHasher.update(data: Data([10]))
            identityHasher.update(data: Data(key.utf8))
            identityHasher.update(data: Data([0]))
            identityHasher.update(data: Data((identities[key] ?? "").utf8))
            identityHasher.update(data: Data([10]))
        }
        return (
            closureHasher.finalize().map { String(format: "%02x", $0) }.joined(),
            identityHasher.finalize().map { String(format: "%02x", $0) }.joined(),
            fileHashes,
            fileURLs
        )
    }

    private func parsedProvenanceRecords(
        fileURLs: [String: URL],
        files: Set<String>,
        signedHashes: [String: String]
    ) throws -> [ToolchainInstallationEvidence.ProvenanceRecord] {
        let paths = files.filter { path in
            path.hasSuffix("/build_info.json")
                || path.hasSuffix("/easysplat_model_info.json")
                || (path.hasPrefix("provenance/") && path.hasSuffix(".json"))
                || path == "supply-chain/components.json"
        }.sorted()
        return try paths.map { path in
            guard let expectedHash = signedHashes[path], let url = fileURLs[path] else {
                throw ToolchainError.invalidToolchain("Installed toolchain provenance was not attested: \(path).")
            }
            let maxBytes = path == "supply-chain/components.json" ? 16 * 1_024 * 1_024 : 1_048_576
            let data = try BoundedFileReader.readRegularFile(at: url, maximumBytes: maxBytes)
            guard sha256Hex(data: data) == expectedHash,
                  let dictionary = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  JSONSerialization.isValidJSONObject(dictionary) else {
                throw ToolchainError.invalidToolchain("Installed toolchain provenance is invalid: \(path).")
            }
            let canonical = try JSONSerialization.data(
                withJSONObject: dictionary,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            var stringFields: [String: String] = [:]
            for (key, value) in dictionary {
                if let s = value as? String { stringFields[key] = s }
                else if let n = value as? NSNumber { stringFields[key] = n.stringValue }
            }
            return ToolchainInstallationEvidence.ProvenanceRecord(
                path: path,
                fileSHA256: expectedHash,
                canonicalJSONSHA256: sha256Hex(data: canonical),
                stringFields: stringFields
            )
        }
    }

    func nativeTrainerBuildDigest(
        root: URL,
        metallib: URL,
        signedFileHashes: [String: String]
    ) throws -> String {
        let executableKey = "bin/easysplat-train"
        let metallibKey = "bin/default.metallib"
        guard let executableSHA256 = signedFileHashes[executableKey],
              let metallibSHA256 = signedFileHashes[metallibKey] else {
            throw ToolchainError.invalidToolchain("Installed toolchain has no attested native trainer.")
        }
        return try Self.nativeTrainerBuildDigest(
            executable: root.appendingPathComponent(executableKey),
            metallib: metallib,
            executableSHA256: executableSHA256,
            metallibSHA256: metallibSHA256
        )
    }

    static func nativeTrainerBuildDigest(
        executable: URL,
        metallib: URL,
        executableSHA256: String? = nil,
        metallibSHA256: String? = nil
    ) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data("EasySplat file digest v1".utf8))
        for (url, name, expectedSHA256) in [
            (executable, executable.lastPathComponent, executableSHA256),
            (metallib, "default.metallib", metallibSHA256),
        ] {
            let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                throw ToolchainError.invalidToolchain("Toolchain file could not be opened safely: \(name).")
            }
            defer { Darwin.close(fd) }

            var initial = stat()
            guard fstat(fd, &initial) == 0,
                  (initial.st_mode & S_IFMT) == S_IFREG,
                  initial.st_nlink == 1,
                  initial.st_size >= 0 else {
                throw ToolchainError.invalidToolchain("Toolchain file is not an ordinary single-link file: \(name).")
            }

            var nameLen = UInt64(name.utf8.count).bigEndian
            withUnsafeBytes(of: &nameLen) { hasher.update(bufferPointer: $0) }
            hasher.update(data: Data(name.utf8))
            var byteCount = UInt64(initial.st_size).bigEndian
            withUnsafeBytes(of: &byteCount) { hasher.update(bufferPointer: $0) }

            var fileHasher = expectedSHA256 != nil ? SHA256() : nil
            var bytesRead: Int64 = 0
            var buffer = [UInt8](repeating: 0, count: 1_024 * 1_024)
            while true {
                let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else {
                    throw ToolchainError.invalidToolchain("Toolchain file could not be read safely: \(name).")
                }
                if n == 0 { break }
                buffer.withUnsafeBytes { raw in
                    let slice = UnsafeRawBufferPointer(rebasing: raw.prefix(n))
                    fileHasher?.update(bufferPointer: slice)
                    hasher.update(bufferPointer: slice)
                }
                bytesRead += Int64(n)
            }

            var final = stat()
            guard fstat(fd, &final) == 0,
                  final.st_dev == initial.st_dev,
                  final.st_ino == initial.st_ino,
                  bytesRead == Int64(initial.st_size) else {
                throw ToolchainError.invalidToolchain("Toolchain file changed while it was being attested: \(name).")
            }
            if let expectedSHA256,
               let computed = fileHasher?.finalize().map({ String(format: "%02x", $0) }).joined(),
               computed != expectedSHA256 {
                throw ToolchainError.invalidToolchain(
                    "Native trainer file changed or did not match its attested hash: \(name)."
                )
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func regularFileEvidence(
        root: URL,
        relativePath: String,
        maximumBytes: UInt64 = UInt64.max,
        checkCancellation: () throws -> Void = {}
    ) throws -> (sha256: String, size: Int64, mode: UInt16, identity: String) {
        try checkCancellation()
        try validateToolchainRelativePath(relativePath)
        return try Self.regularFileEvidence(
            at: root.appendingPathComponent(relativePath, isDirectory: false),
            maximumBytes: maximumBytes,
            checkCancellation: checkCancellation
        )
    }

    func regularFileEvidence(
        at url: URL,
        maximumBytes: UInt64 = UInt64.max,
        checkCancellation: () throws -> Void = {}
    ) throws -> (sha256: String, size: Int64, mode: UInt16, identity: String) {
        try Self.regularFileEvidence(at: url, maximumBytes: maximumBytes, checkCancellation: checkCancellation)
    }

    private static func regularFileEvidence(
        at url: URL,
        maximumBytes: UInt64 = UInt64.max,
        checkCancellation: () throws -> Void = {}
    ) throws -> (sha256: String, size: Int64, mode: UInt16, identity: String) {
        try checkCancellation()
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw ToolchainError.invalidToolchain("Toolchain file could not be opened safely: \(url.lastPathComponent).")
        }
        defer { Darwin.close(fd) }

        var initial = stat()
        guard fstat(fd, &initial) == 0,
              (initial.st_mode & S_IFMT) == S_IFREG,
              initial.st_nlink == 1,
              initial.st_size >= 0,
              UInt64(initial.st_size) <= maximumBytes else {
            throw ToolchainError.invalidToolchain("Toolchain file is not an ordinary single-link file: \(url.lastPathComponent).")
        }

        var hasher = SHA256()
        var bytesRead: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 1_024 * 1_024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else {
                throw ToolchainError.invalidToolchain("Toolchain file could not be read safely: \(url.lastPathComponent).")
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw.prefix(count)))
            }
            bytesRead += Int64(count)
            try checkCancellation()
            guard bytesRead >= 0, UInt64(bytesRead) <= maximumBytes else {
                throw ToolchainError.invalidToolchain("Toolchain file exceeds its attested size bound: \(url.lastPathComponent).")
            }
        }

        var final = stat()
        guard fstat(fd, &final) == 0,
              final.st_dev == initial.st_dev,
              final.st_ino == initial.st_ino,
              bytesRead == Int64(initial.st_size) else {
            throw ToolchainError.invalidToolchain("Toolchain file changed while it was being attested: \(url.lastPathComponent).")
        }
        let identity = [
            String(initial.st_dev), String(initial.st_ino), String(initial.st_nlink),
            String(initial.st_mode), String(initial.st_size),
            String(initial.st_mtimespec.tv_sec), String(initial.st_mtimespec.tv_nsec),
            String(initial.st_ctimespec.tv_sec), String(initial.st_ctimespec.tv_nsec),
        ].joined(separator: ":")
        return (
            hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            Int64(initial.st_size),
            UInt16(initial.st_mode & 0o7777),
            identity
        )
    }

    private func validateToolchainRelativePath(_ relativePath: String) throws {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\\"),
              !relativePath.contains("\0") else {
            throw ToolchainError.invalidToolchain("Toolchain path is unsafe: \(relativePath).")
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains("."), !parts.contains(".."), !parts.contains("") else {
            throw ToolchainError.invalidToolchain("Toolchain path is unsafe: \(relativePath).")
        }
    }
}

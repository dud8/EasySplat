import Foundation
import Security

public enum ToolchainIntegrityPolicy: String, Sendable, Equatable, Codable {
    case signedAppBundle
    case unsignedDevelopmentTree
}

public enum ToolchainSource: Sendable, Equatable {
    case appBundle(root: URL, dataRoot: URL)
    case developmentOverride(root: URL)

    public var root: URL {
        switch self {
        case .appBundle(let root, _): return root
        case .developmentOverride(let root): return root
        }
    }

    public var dataRoot: URL {
        switch self {
        case .appBundle(_, let dataRoot): return dataRoot
        case .developmentOverride(let root): return root
        }
    }

    public var metallib: URL {
        switch self {
        case .appBundle(_, let dataRoot):
            return dataRoot.appendingPathComponent("default.metallib")
        case .developmentOverride(let root):
            return root.appendingPathComponent("bin/default.metallib")
        }
    }

    public var isDevelopmentOverride: Bool {
        if case .developmentOverride = self { return true }
        return false
    }

    public var integrityPolicy: ToolchainIntegrityPolicy {
        switch self {
        case .appBundle: return .signedAppBundle
        case .developmentOverride: return .unsignedDevelopmentTree
        }
    }
}

public struct BundledToolchainLocator: Sendable {
    public static let helpersRelativePath = "Contents/Helpers"
    public static let dataRelativePath = "Contents/Resources/Toolchain"

    private let bundleURL: URL
    private let developmentOverrideRoot: URL?
    private let validateSignature: @Sendable (URL) throws -> Void

    public init(
        bundleURL: URL = Bundle.main.bundleURL,
        developmentOverrideRoot: URL? = nil
    ) {
        self.init(
            bundleURL: bundleURL,
            developmentOverrideRoot: developmentOverrideRoot,
            validateSignature: Self.requireIntactCodeSignature
        )
    }

    init(
        bundleURL: URL,
        developmentOverrideRoot: URL?,
        validateSignature: @escaping @Sendable (URL) throws -> Void
    ) {
        self.bundleURL = bundleURL
        self.developmentOverrideRoot = developmentOverrideRoot
        self.validateSignature = validateSignature
    }

    public func locate() throws -> ToolchainSource {
        if let developmentOverrideRoot {
            return .developmentOverride(root: developmentOverrideRoot)
        }
        guard bundleURL.pathExtension == "app" else {
            throw ToolchainManager.ToolchainError.invalidToolchain(
                "This EasySplat build is not running from an app bundle and has no built-in tools."
            )
        }
        let root = bundleURL.appendingPathComponent(Self.helpersRelativePath, isDirectory: true)
        let dataRoot = bundleURL.appendingPathComponent(Self.dataRelativePath, isDirectory: true)
        try requirePlainDirectory(at: root)
        try requirePlainDirectory(at: dataRoot)
        let colmap = root.appendingPathComponent("bin/colmap")
        guard isSingleLinkRegularFile(at: colmap),
              FileManager.default.isExecutableFile(atPath: colmap.path) else {
            throw ToolchainManager.ToolchainError.invalidToolchain(
                "This EasySplat build is missing its built-in tools. Reinstall EasySplat."
            )
        }
        try validateSignature(bundleURL)
        return .appBundle(root: root, dataRoot: dataRoot)
    }

    static func requireIntactCodeSignature(at bundleURL: URL) throws {
        var staticCode: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(bundleURL as CFURL, SecCSFlags(rawValue: 0), &staticCode)
        guard created == errSecSuccess, let staticCode else {
            throw ToolchainManager.ToolchainError.invalidToolchain(
                "This EasySplat build is not signed. Reinstall EasySplat."
            )
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(staticCode, flags, nil) == errSecSuccess else {
            throw ToolchainManager.ToolchainError.invalidToolchain(
                "This EasySplat build has been modified since it was signed. Reinstall EasySplat."
            )
        }
    }

    private func requirePlainDirectory(at url: URL) throws {
        var status = stat()
        guard lstat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR else {
            throw ToolchainManager.ToolchainError.invalidToolchain(
                "This EasySplat build is missing its built-in tools. Reinstall EasySplat."
            )
        }
    }

    private func isSingleLinkRegularFile(at url: URL) -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return false }
        return (status.st_mode & S_IFMT) == S_IFREG && status.st_nlink == 1
    }
}

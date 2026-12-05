import EasySplatCore
import Foundation

enum AppConfig {
    private static let defaultProjectHomeURLString = "https://github.com/dud8/EasySplat"

    static var releaseVerificationConfiguration: Never? { nil }

    static let allowsDevelopmentOverrides: Bool = {
#if DEBUG
        true
#else
        false
#endif
    }()

    static var projectHomeURL: URL {
        resolvedProjectHomeURL(
            environment: ProcessInfo.processInfo.environment,
            allowsDevelopmentOverrides: allowsDevelopmentOverrides
        )
    }

    static func resolvedProjectHomeURL(
        environment: [String: String],
        allowsDevelopmentOverrides: Bool
    ) -> URL {
        if allowsDevelopmentOverrides,
           let url = urlFromEnvironment("EASYSPLAT_PROJECT_HOME_URL", environment: environment) {
            return url
        }
        if let url = readURLResource(named: "project_home_url") {
            return url
        }
        return URL(string: defaultProjectHomeURLString) ?? URL(fileURLWithPath: "/")
    }

    static var currentDevelopmentOverrides: DevelopmentOverrides {
        developmentOverrides(
            environment: ProcessInfo.processInfo.environment,
            allowsDevelopmentOverrides: allowsDevelopmentOverrides
        )
    }

    static func developmentOverrides(
        environment: [String: String],
        allowsDevelopmentOverrides: Bool
    ) -> DevelopmentOverrides {
        guard allowsDevelopmentOverrides else { return .none }
        return DevelopmentOverrides.fromEnvironment(environment)
    }

    private static func urlFromEnvironment(_ name: String, environment: [String: String]) -> URL? {
        guard let value = environment[name], !value.isEmpty else { return nil }
        return URL(string: value)
    }

    private static func readURLResource(named: String) -> URL? {
        guard let url = Bundle.module.url(forResource: named, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

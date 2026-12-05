import AppKit
import EasySplatCore
import SwiftUI

private struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(width: SettingsWindowController.contentWidth)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct GeneralSettingsPane: View {
    let model: AppModel
    @ObservedObject var preferences: AppPreferences

    private var memoryGB: Double { model.hardwareProfile.memoryGB }

    var body: some View {
        SettingsForm {
            Section {
                Picker("Default quality", selection: detailSelection) {
                    ForEach(HomeView.supportedDetailProfiles(memoryGB: memoryGB), id: \.self) { detail in
                        Text(RunOptionLabels.detailLabel(detail)).tag(detail)
                    }
                }
                Picker("Performance", selection: performanceSelection) {
                    Text(RunOptionLabels.menuTitle(RunOptionLabels.resourceLabel(.automatic))).tag(ResourcePolicy.automatic)
                    Text(RunOptionLabels.menuTitle(RunOptionLabels.resourceLabel(.conserveMemory))).tag(ResourcePolicy.conserveMemory)
                    Text(RunOptionLabels.menuTitle(RunOptionLabels.resourceLabel(.maximumPerformance)))
                        .tag(ResourcePolicy.maximumPerformance)
                        .disabled(!HomeView.maximumPerformanceIsAvailable(memoryGB: memoryGB))
                        .help(HomeView.resourceUseHelp(memoryGB: memoryGB) ?? "")
                }
            }
            Section {
                Toggle("Show progress in the menu bar", isOn: $preferences.showsMenuBarProgress)
                Toggle("Play a sound when a splat finishes", isOn: $preferences.playsCompletionSound)
            }
            Section {
                ProjectsFolderRow(folderURL: model.projectBaseDirectory())
            }
        }
    }

    private var detailSelection: Binding<DetailProfile> {
        Binding(
            get: { preferences.defaultDetail(memoryGB: memoryGB) },
            set: { preferences.defaultDetail = $0 }
        )
    }

    private var performanceSelection: Binding<ResourcePolicy> {
        Binding(
            get: {
                RunPlanResolver.supports(resourcePolicy: preferences.performance, memoryGB: memoryGB)
                    ? preferences.performance : .automatic
            },
            set: { preferences.performance = $0 }
        )
    }
}

private struct ProjectsFolderRow: View {
    let folderURL: URL
    @State private var readout: ProjectLibraryReadout?

    var body: some View {
        LabeledContent {
            HStack(spacing: Theme.Spacing.small) {
                Text(SettingsPresentation.displayPath(folderURL))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(folderURL.path)
                Button("Show in Finder") {
                    SettingsPresentation.reveal(folderURL)
                }
                .fixedSize()
            }
        } label: {
            Text("Projects folder")
            Text(readout.map(SettingsPresentation.libraryText) ?? " ")
                .monospacedDigit()
        }
        .task(id: folderURL) {
            readout = nil
            readout = await ProjectLibraryReadout.measure(folderURL)
        }
    }
}

struct ViewerSettingsPane: View {
    @ObservedObject var preferences: AppPreferences

    var body: some View {
        SettingsForm {
            Section {
                Picker("Scroll gesture", selection: $preferences.scrollGesture) {
                    ForEach(AppPreferences.ScrollGesture.allCases) { gesture in
                        Text(gesture.title).tag(gesture)
                    }
                }
                Toggle("Invert vertical look", isOn: $preferences.invertsVerticalLook)
            }
        }
    }
}

struct ProjectLibraryReadout: Equatable, Sendable {
    var totalBytes: Int64
    var projectCount: Int

    nonisolated static func measure(_ folderURL: URL) async -> ProjectLibraryReadout? {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        let fileManager = FileManager.default
        let projectCount = ((try? fileManager.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []).filter { AppDelegate.isProjectBundle($0) }.count
        guard let enumerator = fileManager.enumerator(
            at: folderURL,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return ProjectLibraryReadout(totalBytes: 0, projectCount: projectCount)
        }
        var total: Int64 = 0
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
            visited += 1
            if visited % 256 == 0 {
                if Task.isCancelled { return nil }
                await Task.yield()
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return Task.isCancelled ? nil : ProjectLibraryReadout(totalBytes: total, projectCount: projectCount)
    }
}

enum SettingsPresentation {
    // NSHomeDirectory() lies inside the sandbox, ask getpwuid directly
    nonisolated static func displayPath(_ url: URL, home: String = realHomeDirectory) -> String {
        let path = url.standardizedFileURL.path
        guard !home.isEmpty, path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    nonisolated static var realHomeDirectory: String {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
            return NSHomeDirectory()
        }
        return String(cString: directory)
    }

    nonisolated static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    nonisolated static func libraryText(_ readout: ProjectLibraryReadout) -> String {
        let count = readout.projectCount
        let projects = count == 1 ? "1 project" : "\(count.formatted()) projects"
        return "\(sizeText(readout.totalBytes)) across \(projects)"
    }

    nonisolated static var toolchainVersion: String {
        if let root = AppConfig.currentDevelopmentOverrides.localToolchainRoot {
            return "local-\(root.lastPathComponent)"
        }
        return EasySplatReleaseIdentity.version()
    }

    @MainActor
    static func reveal(_ folderURL: URL) {
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([folderURL])
    }
}

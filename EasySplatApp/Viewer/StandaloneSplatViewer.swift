#if os(macOS)

import AppKit
import Combine
import EasySplatCore
import MetalSplatter
import SplatIO
import SwiftUI

enum StandaloneSplatLoadError: LocalizedError, Equatable {
    case noPlaceableGeometry
    case memoryAvailabilityUnknown

    var errorDescription: String? {
        switch self {
        case .noPlaceableGeometry:
            "This file has no splats."
        case .memoryAvailabilityUnknown:
            "Memory availability could not be checked. Try opening this splat again."
        }
    }
}

enum StandaloneSplatLoad {
    static let boundsSampleCount = 200_000

    static func isRetryable(_ error: Error) -> Bool {
        if let error = error as? StandaloneSplatLoadError {
            return error == .memoryAvailabilityUnknown
        }
        if let error = error as? SplatSceneBoundsCalculatorError {
            if case .memoryBudgetExceeded = error { return true }
            return false
        }
        return SplatRenderer.isRetryableLoadError(error)
    }

    static func sceneConfiguration(
        for url: URL,
        shouldCancel: @escaping @Sendable () -> Bool = { false }
    ) throws -> SplatViewerSceneConfiguration {
        guard let format = SplatSceneFormat.format(for: url) else {
            throw SplatSceneReaderFactory.Error.unsupportedFormat(
                url.pathExtension.lowercased()
            )
        }
        var decodingBudget = 0
        if format == .spz {
            guard let observation = try? LiveTrainingResourceObserver().observe(),
                  let recommendedBytes = observation.metalRecommendedWorkingSetBytes,
                  let allocatedBytes = observation.metalCurrentAllocatedBytes else {
                throw StandaloneSplatLoadError.memoryAvailabilityUnknown
            }
            decodingBudget = ViewerMemoryAdmissionPolicy.resolveBudgetBytes(
                physicalMemoryBytes: observation.installedMemoryBytes,
                recommendedMaxWorkingSetBytes: recommendedBytes,
                currentAllocatedBytes: allocatedBytes,
                availableHostMemoryBytes: observation.availableHostMemoryBytes,
                memoryPressure: observation.memoryPressure
            )
        }
        guard let bounds = try SplatSceneBoundsCalculator.compute(
            at: url,
            format: format,
            maximumSampleCount: boundsSampleCount,
            maximumDecodingWorkingSetBytes: decodingBudget,
            shouldCancel: shouldCancel
        ) else {
            throw StandaloneSplatLoadError.noPlaceableGeometry
        }
        let viewerBounds = ViewerSceneBounds(
            center: SIMD3<Float>(Float(bounds.center.x), Float(bounds.center.y), Float(bounds.center.z)),
            radius: Float(bounds.radius)
        )
        let viewHint = SplatPlyViewHint.read(from: url, bounds: viewerBounds, isSPZ: format == .spz)
        return SplatViewerSceneConfiguration(
            bounds: viewerBounds,
            openingDirection: nil,
            openingCamera: viewHint?.camera,
            isViewOnlyFlipActive: false
        )
    }
}

struct StandaloneSplatViewerView: View {
    private struct LoadRequest: Hashable {
        let url: URL
        let attempt: Int
    }

    private enum LoadPhase {
        case loading
        case ready(SplatViewerSceneConfiguration)
        case failed(message: String, isRetryable: Bool)
    }

    let splatURL: URL
    var onLoadStateChanged: ((SplatViewerLoadState) -> Void)? = nil

    @State private var phase: LoadPhase = .loading
    @State private var loadAttempt = 0
    @State private var resetCameraToken = 0

    var body: some View {
        Group {
            switch phase {
            case .failed(let message, let isRetryable):
                CanvasUnavailableView(
                    title: SplatViewerController.openFailureTitle,
                    message: message,
                    tryAgain: isRetryable ? { loadAttempt += 1 } : nil
                )
            case .ready(let configuration):
                SplatViewerView(
                    splatURL: splatURL,
                    resetCameraToken: resetCameraToken,
                    sceneConfiguration: configuration,
                    onLoadStateChanged: onLoadStateChanged
                )
            case .loading:
                ViewerOpeningLine()
            }
        }
        .background(Color.black)
        .task(id: LoadRequest(url: splatURL, attempt: loadAttempt)) {
            phase = .loading
            onLoadStateChanged?(.loading)
            let url = splatURL
            let outcome: Result<SplatViewerSceneConfiguration, Error>
            do {
                let value = try await SerialModelLoadExecutor.shared.perform { cancellation in
                    try StandaloneSplatLoad.sceneConfiguration(
                        for: url,
                        shouldCancel: { cancellation.isCancelled }
                    )
                }
                outcome = .success(value)
            } catch {
                outcome = .failure(error)
            }
            guard !Task.isCancelled else { return }
            switch outcome {
            case .success(let value):
                phase = .ready(value)
            case .failure(let error):
                phase = .failed(
                    message: error.localizedDescription,
                    isRetryable: StandaloneSplatLoad.isRetryable(error)
                )
                onLoadStateChanged?(.failed(error.localizedDescription))
            }
        }
    }
}

private struct StandaloneSplatFileVersion: Equatable {
    let volumeIdentifier: NSObject
    let fileIdentifier: NSObject
    let byteCount: Int
    let modificationDate: Date
    let attributeModificationDate: Date

    static func capture(at url: URL) -> Self? {
        let probe = URL(fileURLWithPath: url.resolvingSymlinksInPath().path)
        guard let values = try? probe.resourceValues(forKeys: [
            .volumeIdentifierKey, .fileResourceIdentifierKey, .fileSizeKey,
            .contentModificationDateKey, .attributeModificationDateKey,
        ]),
        let volumeIdentifier = values.volumeIdentifier as? NSObject,
        let fileIdentifier = values.fileResourceIdentifier as? NSObject,
        let byteCount = values.fileSize,
        let modificationDate = values.contentModificationDate,
        let attributeModificationDate = values.allValues[.attributeModificationDateKey] as? Date else {
            return nil
        }
        return Self(
            volumeIdentifier: volumeIdentifier,
            fileIdentifier: fileIdentifier,
            byteCount: byteCount,
            modificationDate: modificationDate,
            attributeModificationDate: attributeModificationDate
        )
    }
}

@MainActor
final class StandaloneSplatWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = StandaloneSplatWindowPresenter()

    nonisolated static let frameAutosaveName = "EasySplatSplatFileWindow"
    nonisolated static let defaultContentSize = NSSize(width: 960, height: 640)
    nonisolated static let minimumContentSize = NSSize(width: 480, height: 360)

    private struct WindowEntry {
        enum LoadState {
            case loading(request: UUID)
            case loaded(StandaloneSplatFileVersion)
            case failed
        }

        let window: NSWindow
        let access: SecurityScopedAccess
        var loadState: LoadState
    }

    private enum WindowPlacement {
        case none
        // autosave names must be unique, so only one open window remembers its frame; the rest cascade from it
        case cascading(autosaved: NSWindow, nextTopLeft: NSPoint)
    }

    private var entries: [URL: WindowEntry] = [:]
    private var windowPlacement: WindowPlacement = .none
    private var appearanceCancellable: AnyCancellable?

    override init() {
        super.init()
        // Increase Contrast swaps the stage appearance, so open windows follow it
        appearanceCancellable = SystemAppearance.shared.$appearance
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                for entry in entries.values { entry.window.appearance = Theme.stageAppearance }
            }
    }

    func present(_ url: URL) {
        let key = url.standardizedFileURL.resolvingSymlinksInPath()
        let existingEntry = entries[key]
        let claim = existingEntry?.access ?? SecurityScopedAccess()
        let previousClaims = claim.snapshot()
        let newClaims = claim.claim([url])
        let version = StandaloneSplatFileVersion.capture(at: key)
        if let existingEntry, let version,
           case .loaded(let loadedVersion) = existingEntry.loadState,
           loadedVersion == version {
            claim.releaseClaims(in: newClaims, retainingExactRoots: [])
            existingEntry.window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let window = existingEntry?.window ?? NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = key.lastPathComponent
        window.subtitle = key.deletingLastPathComponent().path
        window.appearance = Theme.stageAppearance
        window.isReleasedWhenClosed = false
        window.delegate = self
        let request = UUID()
        entries[key] = WindowEntry(
            window: window,
            access: claim,
            loadState: .loading(request: request)
        )
        let host = NSHostingController(rootView: StandaloneSplatViewerView(
            splatURL: key,
            onLoadStateChanged: { [weak self, weak window] state in
                guard let self, let window,
                      var entry = self.entries[key],
                      entry.window === window,
                      case .loading(let activeRequest) = entry.loadState,
                      activeRequest == request else { return }
                if state == .loading { return }
                if state == .ready, let version,
                   StandaloneSplatFileVersion.capture(at: key) == version {
                    entry.loadState = .loaded(version)
                } else {
                    entry.loadState = .failed
                }
                self.entries[key] = entry
                claim.releaseClaims(in: previousClaims, notCovering: [])
            }
        ))
        host.sceneBridgingOptions = [.toolbars]
        host.sizingOptions = []
        let frame = window.frame
        window.contentViewController = host
        window.toolbarStyle = .unified
        if existingEntry == nil {
            place(window)
        } else {
            window.setFrame(frame, display: false)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func place(_ window: NSWindow) {
        window.contentMinSize = Self.minimumContentSize
        let visible = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame
        window.setContentSize(visible.map { WindowFit.fittedSize(Self.defaultContentSize, in: $0) } ?? Self.defaultContentSize)
        switch windowPlacement {
        case .none:
            if !window.setFrameUsingName(Self.frameAutosaveName) {
                if let visible {
                    let size = window.frame.size
                    window.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2))
                } else {
                    window.center()
                }
            }
            WindowFit.fit(window)
            window.setFrameAutosaveName(Self.frameAutosaveName)
            windowPlacement = .cascading(autosaved: window, nextTopLeft: window.cascadeTopLeft(from: .zero))
        case .cascading(let autosaved, let nextTopLeft):
            let updatedTopLeft = window.cascadeTopLeft(from: nextTopLeft)
            WindowFit.fit(window)
            windowPlacement = .cascading(autosaved: autosaved, nextTopLeft: updatedTopLeft)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if case .cascading(let autosaved, _) = windowPlacement, window === autosaved {
            // frees the name for the next window that opens; the frame is already saved
            window.setFrameAutosaveName("")
            windowPlacement = .none
        }
        let closedKeys = entries.compactMap { key, entry in
            entry.window === window ? key : nil
        }
        for key in closedKeys {
            entries.removeValue(forKey: key)?.access.releaseAll()
        }
    }
}

#endif

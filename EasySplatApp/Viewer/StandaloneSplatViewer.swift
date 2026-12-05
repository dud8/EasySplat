#if os(macOS)

import AppKit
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
        let viewHint = format == .ply ? SplatPlyViewHint.read(from: url, bounds: viewerBounds) : nil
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

    let splatURL: URL
    var onLoadStateChanged: ((SplatViewerLoadState) -> Void)? = nil

    @State private var configuration: SplatViewerSceneConfiguration?
    @State private var failure: String?
    @State private var isRetryableFailure = false
    @State private var loadAttempt = 0
    @State private var resetCameraToken = 0

    var body: some View {
        Group {
            if let failure {
                CanvasUnavailableView(
                    title: SplatViewerController.openFailureTitle,
                    message: failure,
                    tryAgain: isRetryableFailure ? { loadAttempt += 1 } : nil
                )
            } else if let configuration {
                SplatViewerView(
                    splatURL: splatURL,
                    resetCameraToken: resetCameraToken,
                    sceneConfiguration: configuration,
                    onLoadStateChanged: onLoadStateChanged
                )
            } else {
                ViewerOpeningLine()
            }
        }
        .background(Color.black)
        .task(id: LoadRequest(url: splatURL, attempt: loadAttempt)) {
            configuration = nil
            failure = nil
            isRetryableFailure = false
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
                configuration = value
            case .failure(let error):
                isRetryableFailure = StandaloneSplatLoad.isRetryable(error)
                failure = error.localizedDescription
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

    private var windows: [URL: NSWindow] = [:]
    private var loadedVersions: [URL: StandaloneSplatFileVersion] = [:]
    private var loadRequests: [URL: UUID] = [:]
    private var access: [URL: SecurityScopedAccess] = [:]

    func present(_ url: URL) {
        let key = url.standardizedFileURL
        let claim = access[key] ?? SecurityScopedAccess()
        let previousClaims = claim.snapshot()
        let newClaims = claim.claim([url])
        let version = StandaloneSplatFileVersion.capture(at: key)
        if let existing = windows[key], let version, loadedVersions[key] == version {
            claim.releaseClaims(in: newClaims, retainingExactRoots: [])
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let existing = windows[key]
        let window = existing ?? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = key.lastPathComponent
        window.subtitle = key.deletingLastPathComponent().path
        window.appearance = Theme.stageAppearance
        window.isReleasedWhenClosed = false
        window.delegate = self
        windows[key] = window
        access[key] = claim
        let request = UUID()
        loadRequests[key] = request
        loadedVersions.removeValue(forKey: key)
        let host = NSHostingController(rootView: StandaloneSplatViewerView(
            splatURL: key,
            onLoadStateChanged: { [weak self, weak window] state in
                guard let self, let window,
                      self.windows[key] === window,
                      self.loadRequests[key] == request else { return }
                if state == .loading { return }
                self.loadedVersions.removeValue(forKey: key)
                if state == .ready, let version,
                   StandaloneSplatFileVersion.capture(at: key) == version {
                    self.loadedVersions[key] = version
                }
                claim.releaseClaims(in: previousClaims, notCovering: [])
            }
        ))
        host.sceneBridgingOptions = [.toolbars]
        host.sizingOptions = []
        let frame = window.frame
        window.contentViewController = host
        window.toolbarStyle = .unified
        if existing == nil {
            window.setContentSize(NSSize(width: 960, height: 640))
            window.center()
        } else {
            window.setFrame(frame, display: false)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let closed = windows.filter { $0.value === window }.map(\.key)
        windows = windows.filter { $0.value !== window }
        for key in closed {
            loadedVersions.removeValue(forKey: key)
            loadRequests.removeValue(forKey: key)
            access.removeValue(forKey: key)?.releaseAll()
        }
    }
}

#endif

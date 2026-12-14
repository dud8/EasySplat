import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct DropZoneView: View {
    let title: String
    var warning: String?
    let onChoose: () -> Void
    let onDropBatch: @MainActor @Sendable (DropURLLoadBatch) -> Void
    var chooseFocus: FocusState<Bool>.Binding

    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: Theme.Spacing.large) {
            Text(title)
                .font(.system(size: Theme.FontSize.title, weight: .semibold))
                .accessibilityAddTraits(.isHeader)

            Button("Choose…", action: onChoose)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .focused(chooseFocus)
                .focusEffectDisabled(!NSApplication.shared.isFullKeyboardAccessEnabled)
                .padding(.top, Theme.Spacing.tight)
                .opacity(isTargeted ? 0 : 1)
                .accessibilityHidden(isTargeted)
                .accessibilityIdentifier("home.chooseInput")

            if let warning {
                SelectionWarning(message: warning)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .captureDropTarget(isTargeted: $isTargeted, onDropBatch: onDropBatch)
    }
}

struct SelectionWarning: View {
    let message: String
    var compact = false

    var body: some View {
        Label {
            Text(message)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.caution)
        }
        .font(.system(size: compact ? Theme.FontSize.small : Theme.FontSize.body))
        .foregroundStyle(.primary)
        .accessibilityIdentifier("home.selectionWarning")
    }
}

extension View {
    func captureDropTarget(
        isTargeted: Binding<Bool>,
        isEnabled: Bool = true,
        onDropBatch: @escaping @MainActor @Sendable (DropURLLoadBatch) -> Void
    ) -> some View {
        fileDropTarget(
            isTargeted: isTargeted,
            isEnabled: isEnabled,
            outlineColor: .white.opacity(0.85),
            onDropBatch: onDropBatch
        )
    }

    func fileDropTarget(
        isTargeted: Binding<Bool>,
        isEnabled: Bool = true,
        outlineColor: Color,
        onDropBatch: @escaping @MainActor @Sendable (DropURLLoadBatch) -> Void
    ) -> some View {
        modifier(FileDropTarget(
            isTargeted: isTargeted,
            isEnabled: isEnabled,
            outlineColor: outlineColor,
            onDropBatch: onDropBatch
        ))
    }
}

private struct FileDropTarget: ViewModifier {
    @Binding var isTargeted: Bool
    let isEnabled: Bool
    let outlineColor: Color
    let onDropBatch: @MainActor @Sendable (DropURLLoadBatch) -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .overlay {
                DropOutline(isShown: isEnabled && isTargeted, color: outlineColor)
            }
            .onDrop(of: isEnabled ? [.fileURL] : [], isTargeted: $isTargeted) { providers in
                guard !providers.isEmpty else { return false }
                let accumulator = DropURLLoadAccumulator(
                    expectedResultCount: providers.count,
                    onCompletion: onDropBatch
                )
                let loader = DropBatchLoader(providers: providers, accumulator: accumulator)
                loader.start()
                return true
            }
    }
}

@MainActor
private final class DropBatchLoader {
    private static let maxConcurrentLoads = 16
    private static let idleTimeout: Duration = .seconds(5)

    private let totalCount: Int
    private let accumulator: DropURLLoadAccumulator
    private var pending: [(index: Int, provider: NSItemProvider)] = []
    private var nextPendingIndex = 0
    private var inFlight = 0
    private var results: [DropURLLoadResult] = []
    private var completed: Set<Int> = []
    private var finished = false
    private var lastProgress = ContinuousClock.now
    private var idleTask: Task<Void, Never>?

    init(providers: [NSItemProvider], accumulator: DropURLLoadAccumulator) {
        totalCount = providers.count
        self.accumulator = accumulator
        results.reserveCapacity(providers.count)
        for (index, provider) in providers.enumerated() {
            if provider.canLoadObject(ofClass: URL.self) {
                pending.append((index: index, provider: provider))
            } else {
                completed.insert(index)
                results.append(DropURLLoadResult(index: index, url: nil, providerFailed: true))
            }
        }
    }

    func start() {
        guard !pending.isEmpty else {
            finish()
            return
        }
        startIdleTimer()
        startNextIfNeeded()
    }

    private func startNextIfNeeded() {
        while !finished, inFlight < Self.maxConcurrentLoads, nextPendingIndex < pending.count {
            let item = pending[nextPendingIndex]
            let index = item.index
            nextPendingIndex += 1
            inFlight += 1
            _ = item.provider.loadObject(ofClass: URL.self) { [weak self] url, error in
                let result = DropURLLoadResult(
                    index: index,
                    url: url,
                    providerFailed: error != nil
                )
                Task { @MainActor [weak self] in
                    self?.record(result)
                }
            }
        }
    }

    private func record(_ result: DropURLLoadResult) {
        guard !finished, completed.insert(result.index).inserted else { return }
        inFlight -= 1
        lastProgress = .now
        results.append(result)
        if completed.count == totalCount {
            finish()
            return
        }
        startNextIfNeeded()
    }

    private func startIdleTimer() {
        lastProgress = .now
        idleTask = Task { @MainActor in
            while !Task.isCancelled && !finished {
                let remaining = ContinuousClock.now.duration(to: lastProgress.advanced(by: Self.idleTimeout))
                guard remaining > .zero else {
                    finish()
                    return
                }
                do {
                    try await Task.sleep(for: remaining)
                } catch {
                    return
                }
            }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        idleTask?.cancel()
        idleTask = nil
        pending.removeAll()
        let delivered = results
        let accumulator = accumulator
        Task {
            _ = await accumulator.complete(with: delivered)
        }
    }
}

actor DropURLLoadAccumulator {
    private let expectedResultCount: Int
    private let onCompletion: (@MainActor @Sendable (DropURLLoadBatch) -> Void)?
    private var results: [Int: DropURLLoadResult] = [:]
    private var finished = false

    init(
        expectedResultCount: Int,
        onCompletion: (@MainActor @Sendable (DropURLLoadBatch) -> Void)? = nil
    ) {
        self.expectedResultCount = expectedResultCount
        self.onCompletion = onCompletion
    }

    func append(_ result: DropURLLoadResult) async -> DropURLLoadBatch? {
        guard !finished,
              result.index >= 0,
              result.index < expectedResultCount,
              results[result.index] == nil else {
            return nil
        }
        results[result.index] = result
        guard results.count == expectedResultCount else { return nil }
        return await finalize()
    }

    func complete(with newResults: [DropURLLoadResult]) async -> DropURLLoadBatch? {
        guard !finished else { return nil }
        for result in newResults
        where result.index >= 0 && result.index < expectedResultCount && results[result.index] == nil {
            results[result.index] = result
        }
        for index in 0..<expectedResultCount where results[index] == nil {
            results[index] = DropURLLoadResult(index: index, url: nil, providerFailed: true)
        }
        return await finalize()
    }

    private func finalize() async -> DropURLLoadBatch {
        finished = true
        let orderedResults = (0..<expectedResultCount).compactMap { results[$0] }
        let batch = DropURLLoadBatch(
            urls: orderedResults.compactMap(\.url),
            failedProviderCount: orderedResults.filter { $0.url == nil }.count
        )
        if let onCompletion {
            await onCompletion(batch)
        }
        return batch
    }
}

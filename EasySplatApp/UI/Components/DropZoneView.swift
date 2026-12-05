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
                let accumulator = DropURLLoadAccumulator(
                    expectedResultCount: providers.count,
                    onCompletion: onDropBatch
                )
                for (index, provider) in providers.enumerated() {
                    _ = provider.loadObject(ofClass: URL.self) { url, error in
                        let result = DropURLLoadResult(
                            index: index,
                            url: url,
                            providerFailed: error != nil
                        )
                        Task {
                            _ = await accumulator.append(result)
                        }
                    }
                }
                return !providers.isEmpty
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

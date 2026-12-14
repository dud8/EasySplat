import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum ExportCommand: Equatable, Sendable {
    case present(ExportOptions.Kind)
    case copyStillImage
}

extension Notification.Name {
    static let exportCommandRequested = Notification.Name("EasySplatExportCommandRequested")
}

extension ExportCommand {
    static let userInfoKey = "command"
}

extension AppModel {
    var canExportStage: Bool {
        viewState == .viewer && currentProjectURL != nil && !isPreparingShare && !isShareSheetActive
    }

    func presentExport(_ kind: ExportOptions.Kind) {
        post(.present(kind))
    }

    func copyStillImage() {
        post(.copyStillImage)
    }

    private func post(_ command: ExportCommand) {
        guard canExportStage else { return }
        NotificationCenter.default.post(
            name: .exportCommandRequested,
            object: self,
            userInfo: [ExportCommand.userInfoKey: command]
        )
    }
}

extension View {
    func exportCommands(model: AppModel, viewport: ViewportModel) -> some View {
        modifier(ExportCommandsModifier(model: model, viewport: viewport))
    }
}

private struct ExportCommandsModifier: ViewModifier {
    let model: AppModel
    let viewport: ViewportModel
    @State private var sheet: ExportSheetModel?
    @State private var copying: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onReceive(
                NotificationCenter.default.publisher(for: .exportCommandRequested, object: model)
            ) { notification in
                guard let command = notification.userInfo?[ExportCommand.userInfoKey] as? ExportCommand else {
                    return
                }
                perform(command)
            }
            .sheet(item: $sheet) { sheet in
                ExportSheet(model: sheet)
            }
            .onDisappear { copying?.cancel() }
    }

    private func perform(_ command: ExportCommand) {
        guard sheet == nil, copying == nil else { return }
        switch command {
        case .present(let kind):
            let next = ExportSheetModel(app: model, viewport: viewport, kind: kind)
            next.dismiss = { [weak next] in
                if sheet === next { sheet = nil }
            }
            sheet = next
        case .copyStillImage:
            copying = Task { @MainActor in
                defer { copying = nil }
                await copyStill()
            }
        }
    }

    private func copyStill() async {
        guard let view = SplatExportView(viewport: viewport) else {
            model.actionFailure = AppModel.ActionFailurePresentation(
                title: "Couldn’t copy image",
                message: ExportRequestError.nothingOnStage.localizedDescription
            )
            return
        }
        let options = ExportOptions.load()
        do {
            let source = try await model.validatedCurrentSplatForPublication()
            try await model.copyStillImage(
                source,
                view: view,
                size: options.imageSize,
                transparentBackground: options.imageTransparentBackground
            )
        } catch is CancellationError {
        } catch {
            model.actionFailure = AppModel.ActionFailurePresentation(
                title: "Couldn’t copy image",
                message: error.localizedDescription
            )
        }
    }
}

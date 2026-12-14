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
    private enum Activity {
        case idle
        case sheet(ExportSheetModel)
        case copyingStill(Task<Void, Never>)
    }

    let model: AppModel
    let viewport: ViewportModel
    @State private var activity: Activity = .idle

    private var sheetBinding: Binding<ExportSheetModel?> {
        Binding(
            get: {
                if case .sheet(let sheet) = activity { return sheet }
                return nil
            },
            set: { next in
                if let next {
                    activity = .sheet(next)
                } else if case .sheet = activity {
                    activity = .idle
                }
            }
        )
    }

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
            .sheet(item: sheetBinding) { sheet in
                ExportSheet(model: sheet)
            }
            .onDisappear {
                if case .copyingStill(let task) = activity {
                    task.cancel()
                    activity = .idle
                }
            }
    }

    private func perform(_ command: ExportCommand) {
        guard case .idle = activity else { return }
        switch command {
        case .present(let kind):
            let next = ExportSheetModel(app: model, viewport: viewport, kind: kind)
            next.dismiss = { [weak next] in
                if case .sheet(let current) = activity, current === next {
                    activity = .idle
                }
            }
            activity = .sheet(next)
        case .copyStillImage:
            let task = Task { @MainActor in
                defer {
                    if case .copyingStill = activity { activity = .idle }
                }
                await copyStill()
            }
            activity = .copyingStill(task)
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

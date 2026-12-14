import AppKit
import EasySplatCore
import SwiftUI

@main
enum EasySplatApplication {
    @MainActor
    static func main() {
        let application = NSApplication.shared
        GeometryMeasurementCache.persist(in: FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.easysplat.app/GeometryMeasurements", isDirectory: true))
        let delegate = AppDelegate(model: AppModel())
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.finishLaunching()
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

struct AppRootView: View {
    // only handed down; observing it here would re-run this body on every model publish
    let model: AppModel
    let shell: WindowShellState

    init(model: AppModel, shell: WindowShellState) {
        self.model = model
        self.shell = shell
    }

    var body: some View {
        RootView(shell: shell)
            .environmentObject(model)
    }
}

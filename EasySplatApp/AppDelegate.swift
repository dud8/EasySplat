import AppKit
import Combine
import EasySplatCore
import SwiftUI
import UniformTypeIdentifiers

private final class WorkspaceWindow: NSWindow {
    weak var model: AppModel?

    // After field editing, the window itself can be first responder.
    private var editHistory: UndoManager? {
        if let editor = firstResponder as? NSTextView { return editor.undoManager }
        guard let model, model.workspaceRoute == .stage, model.viewState == .home else { return undoManager }
        return model.captureUndoManager
    }

    @objc func undo(_ sender: Any?) { editHistory?.undo() }
    @objc func redo(_ sender: Any?) { editHistory?.redo() }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)):
            guard let manager = editHistory else { return false }
            item.title = manager.undoMenuItemTitle
            return manager.canUndo
        case #selector(redo(_:)):
            guard let manager = editHistory else { return false }
            item.title = manager.redoMenuItemTitle
            return manager.canRedo
        default: return super.validateMenuItem(item)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    private enum LaunchWindowState {
        case undecided
        case standaloneOnly
        case main(NSWindow)
    }

    let model: AppModel
    let shell: WindowShellState
    let preferences: AppPreferences
    private var launchWindowState: LaunchWindowState = .undecided
    private var mainWindow: NSWindow? {
        if case .main(let window) = launchWindowState { return window }
        return nil
    }
    private var windowSubtitleCancellable: AnyCancellable?
    private var representedURLCancellable: AnyCancellable?
    private var defaultDetailCancellable: AnyCancellable?
    private var performanceCancellable: AnyCancellable?
    private var runStatusPresenter: RunStatusPresenter?
    private var spotlightIndexer: SpotlightIndexer?
    private var screenFitObservers: [NSObjectProtocol] = []
    private var topInsetObservation: NSKeyValueObservation?
    private var lastLibraryFolderStamp: Date?

    override init() {
        model = AppModel()
        shell = WindowShellState()
        preferences = .shared
        super.init()
        installDeferredQuitHandler()
    }

    init(
        model: AppModel,
        shell: WindowShellState = WindowShellState(),
        preferences: AppPreferences = .shared
    ) {
        self.model = model
        self.shell = shell
        self.preferences = preferences
        super.init()
        installDeferredQuitHandler()
    }

    private func installDeferredQuitHandler() {
        model.resumeDeferredQuit = { [weak self] in
            guard let self, model.exitIntent == .quit else { return }
            switch applicationShouldTerminate(NSApp) {
            case .terminateNow:
                model.finalizeExitIfNeeded()
            case .terminateLater:
                break
            case .terminateCancel:
                model.abortPendingExitAfterStopFailure()
            @unknown default:
                model.abortPendingExitAfterStopFailure()
            }
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        guard let application = notification.object as? NSApplication else { return }
        application.mainMenu = makeMainMenu(for: application)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        _ = open(urls)
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        open([URL(fileURLWithPath: filename)])
    }

    @discardableResult
    func open(_ urls: [URL]) -> Bool {
        let splats = urls.filter { SplatFileType.isViewable($0) }
        splats.forEach(StandaloneSplatWindowPresenter.shared.present)
        let projects = urls.filter(Self.isProjectBundle)
        let inputs = urls.filter { !SplatFileType.isViewable($0) && !Self.isProjectBundle($0) }
        if projects.isEmpty && inputs.isEmpty {
            if case .undecided = launchWindowState, !splats.isEmpty { launchWindowState = .standaloneOnly }
            return !splats.isEmpty
        }
        showMainWindow()
        guard canOpenInWorkspace else {
            NSSound.beep()
            return !splats.isEmpty
        }
        guard let project = projects.first else {
            let accepted = model.openCaptureInputs(inputs)
            if !accepted { model.showSelectionWarningIfNeeded() }
            return accepted || !splats.isEmpty
        }
        guard projects.count == 1, inputs.isEmpty else {
            let message = inputs.isEmpty ? Self.oneProjectMessage : Self.separateProjectMessage
            model.actionFailure = .init(title: "Couldn’t open projects", message: message)
            return !splats.isEmpty
        }
        let opened = model.openProjectBundle(at: project)
        if !opened { NSSound.beep() }
        return opened || !splats.isEmpty
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        guard let projectURL = SpotlightIndexer.projectURL(for: userActivity) else { return false }
        return open([projectURL])
    }

    nonisolated static let projectBundleExtension = "easysplatproj"
    nonisolated static let projectBundleType = UTType(filenameExtension: projectBundleExtension, conformingTo: .package)
    nonisolated static let oneProjectMessage = "Open one EasySplat project at a time."
    nonisolated static let separateProjectMessage = "Open projects separately from new inputs."

    nonisolated static func isProjectBundle(_ url: URL) -> Bool {
        url.pathExtension.caseInsensitiveCompare(projectBundleExtension) == .orderedSame
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task.detached(priority: .utility) {
            _ = ShareSnapshotStorage.reclaimStaleSnapshots()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if case .undecided = launchWindowState { showMainWindow() }
        }
    }

    func showMainWindow() {
        if let mainWindow {
            if !mainWindow.isVisible, model.viewState == .home, !model.isLaunchRoutePending {
                lastLibraryFolderStamp = libraryFolderStamp()
                model.refreshProjectSummariesInBackground()
            }
            mainWindow.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        model.prepareLaunchRoute()
        lastLibraryFolderStamp = libraryFolderStamp()
        let window = makeMainWindow()
        launchWindowState = .main(window)
        SystemConditions.shared.attach(mainWindow: window)
        observeScreenFit(of: window)
        applyDefaultDetail()
        defaultDetailCancellable = preferences.$defaultDetail
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyDefaultDetail() }
        model.applyDefaultResourcePolicy(preferences.performance)
        performanceCancellable = preferences.$performance
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] policy in self?.model.applyDefaultResourcePolicy(policy) }
        spotlightIndexer = SpotlightIndexer.make(for: model)
        model.startProjectPosterBackfill()
        let statusBar = SystemRunStatusBar(
            showApp: { [weak self] in self?.bringMainWindowForward() },
            requestStop: { [weak self] in self?.requestStopRun() }
        )
        runStatusPresenter = RunStatusPresenter(model: model, preferences: preferences, statusBar: statusBar) { [weak window] in
            NSApp.isActive && (window?.occlusionState.contains(.visible) ?? false)
        }
        windowSubtitleCancellable = Self.windowSubtitle(for: model)
            .sink { [weak window] subtitle in window?.subtitle = subtitle }
        representedURLCancellable = model.objectWillChange
            .prepend(())
            .receive(on: DispatchQueue.main)
            .compactMap { [weak model] _ -> URL?? in
                guard let model, !model.isSwappingWorkspace else { return nil }
                return .some(WorkspaceRouter.representedURL(route: model.workspaceRoute, projectURL: model.currentProjectURL))
            }
            .removeDuplicates { $0 == $1 }
            .sink { [weak window] url in
                guard let url else { return }
                window?.representedURL = url
            }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // SwiftUI's search field grabs focus when the window opens, so drop it back off on the next tick
        DispatchQueue.main.async { [weak window] in
            guard let window, window.firstResponder is NSTextView else { return }
            window.makeFirstResponder(nil)
        }
    }

    static func windowSubtitle(for model: AppModel) -> AnyPublisher<String, Never> {
        model.objectWillChange
            .prepend(())
            .receive(on: DispatchQueue.main)
            .map { [weak model] _ in
                guard let model else { return "" }
                return ProcessingPhase.windowSubtitle(stage: model.stage, isRunOnStage: model.isRunOnStage)
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    func applyDefaultDetail() {
        let detail = preferences.defaultDetail(memoryGB: model.hardwareProfile.memoryGB)
        model.defaultDetailProfile = detail
        guard !model.hasPendingInputs else { return }
        if model.requestedRunOptions.detailProfile != detail {
            model.requestedRunOptions.detailProfile = detail
        }
    }

    func bringMainWindowForward() {
        showMainWindow()
    }

    func requestStopRun() {
        guard canRequestStop else { NSSound.beep(); return }
        bringMainWindowForward()
        if model.isRunOffStage, !model.showActiveRun() { NSSound.beep(); return }
        model.stopConfirmationToken = model.currentTaskToken
    }

    private var canRequestStop: Bool {
        RunStatusPresenter.isPipelineRun(model) && !model.isStopping
    }

    nonisolated static let activationRefreshInterval: TimeInterval = 30

    // Cmd-Tab back is frequent; the library is rescanned only when it can have changed behind the app's back
    func applicationDidBecomeActive(_ notification: Notification) {
        guard mainWindow?.isVisible == true, model.viewState == .home, !model.isLaunchRoutePending else { return }
        let folderStamp = libraryFolderStamp()
        let folderChanged = folderStamp != lastLibraryFolderStamp
        lastLibraryFolderStamp = folderStamp
        // no scan time yet with a read in flight is the launch read still going, not a stale list
        let isStale = model.lastLibraryScanAt.map { Date().timeIntervalSince($0) >= Self.activationRefreshInterval }
            ?? (model.projectSummaryRefreshTask == nil)
        // the capture stage only uses summaries for the switcher and estimates, which tolerate staleness
        let needsRefresh = model.workspaceRoute == .gallery ? isStale || folderChanged : isStale
        guard needsRefresh else { return }
        model.refreshProjectSummariesInBackground()
    }

    // adding or removing a bundle in Finder changes the folder's own modification date; one stat
    private func libraryFolderStamp() -> Date? {
        var folder = model.projectBaseDirectory()
        // URL caches resource values per instance, and a stored base URL would keep answering the first stat
        folder.removeAllCachedResourceValues()
        return try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    func applicationDidResignActive(_ notification: Notification) {
        model.flushPendingNotesSave()
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.cancelSharing()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard mainWindow?.isVisible != true, mainWindow?.isMiniaturized != true else { return true }
        showMainWindow()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    nonisolated static let mainWindowFrameAutosaveName = "EasySplatMainWindow"
    nonisolated static let mainWindowDefaultSize = NSSize(width: 1280, height: 820)
    nonisolated static let mainWindowMinimumSize = NSSize(width: 920, height: 640)

    func makeMainWindow() -> NSWindow {
        // seed the minimum from the likely screen so the first SwiftUI pass already agrees with contentMinSize
        if let visible = NSScreen.main?.visibleFrame {
            let minimum = WindowFit.minimum(preferred: Self.mainWindowMinimumSize, in: visible)
            if shell.windowMinimum != minimum { shell.windowMinimum = minimum }
        }
        let controller = NSHostingController(rootView: AppRootView(model: model, shell: shell))
        controller.sizingOptions = [.minSize]
        let window = WorkspaceWindow(
            contentRect: NSRect(origin: .zero, size: Self.mainWindowDefaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.model = model
        window.title = "EasySplat"
        window.contentViewController = controller
        // setting contentViewController with .minSize collapses the window, so restore default size before autosave runs
        window.setContentSize(Self.mainWindowDefaultSize)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.toolbarStyle = .unified
        if !window.setFrameUsingName(Self.mainWindowFrameAutosaveName) {
            if let visible = WindowFit.visibleFrame(for: window) {
                window.setContentSize(WindowFit.fittedSize(Self.mainWindowDefaultSize, in: visible))
            }
            window.center()
        }
        applyScreenFit(to: window)
        window.setFrameAutosaveName(Self.mainWindowFrameAutosaveName)
        return window
    }

    /// keeps the window inside the screen it's on: 920 × 640 stays the minimum wherever the screen can hold it,
    /// smaller screens (1024 × 640 Larger Text with the Dock) get their visible frame, never below 720 × 480.
    /// only shrinks or moves the frame; idempotent. `gently` leaves deliberate placements (partly off an edge,
    /// across displays) alone unless the minimum moved.
    func applyScreenFit(to window: NSWindow, gently: Bool = false) {
        guard let visible = WindowFit.visibleFrame(for: window) else { return }
        let minimum = WindowFit.minimum(preferred: Self.mainWindowMinimumSize, in: visible)
        let minimumChanged = shell.windowMinimum != minimum
        if minimumChanged { shell.windowMinimum = minimum }
        if window.contentMinSize != minimum { window.contentMinSize = minimum }
        if minimumChanged {
            // the SwiftUI minimum (pushed into Auto Layout by .minSize) has to drop before the frame shrinks,
            // and SwiftUI applies the new value at the end of this turn of the run loop
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                WindowFit.fit(window, gently: gently)
            }
        } else {
            WindowFit.fit(window, gently: gently)
        }
        updateTopInset(of: window)
    }

    private func updateTopInset(of window: NSWindow) {
        // the real toolbar height: macOS 26 metrics and the empty launch toolbar differ from the 52 pt fallback
        let inset = window.frame.height - window.contentLayoutRect.height
        guard inset.isFinite, inset > 0, shell.windowTopInset != inset else { return }
        shell.windowTopInset = inset
    }

    private func observeScreenFit(of window: NSWindow) {
        let center = NotificationCenter.default
        for observer in screenFitObservers { center.removeObserver(observer) }
        func refit(gently: Bool) -> @Sendable (Notification) -> Void {
            { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.applyScreenFit(to: window, gently: gently)
                }
            }
        }
        screenFitObservers = [
            // also posts mid-drag across displays
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main, using: refit(gently: true)),
            // resolution, Larger Text and display hot-plug
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: refit(gently: false)),
            // cheap, and catches Dock size or position changes, which post nothing
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main, using: refit(gently: true)),
        ]
        // the toolbar appears after launch and changes height in full screen; contentLayoutRect is KVO compliant
        topInsetObservation = window.observe(\.contentLayoutRect) { [weak self] window, _ in
            MainActor.assumeIsolated { self?.updateTopInset(of: window) }
        }
    }

    func makeMainMenu(for application: NSApplication) -> NSMenu {
        let mainMenu = NSMenu()
        mainMenu.addItem(submenuItem(makeApplicationMenu(for: application)))
        mainMenu.addItem(submenuItem(makeFileMenu()))
        mainMenu.addItem(submenuItem(makeEditMenu()))
        mainMenu.addItem(submenuItem(makeViewMenu()))
        mainMenu.addItem(submenuItem(makeSceneMenu()))
        let windowMenu = makeWindowMenu()
        mainMenu.addItem(submenuItem(windowMenu))
        application.windowsMenu = windowMenu
        let helpMenu = makeHelpMenu()
        mainMenu.addItem(submenuItem(helpMenu))
        application.helpMenu = helpMenu
        return mainMenu
    }

    private func submenuItem(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private func item(
        _ title: String,
        _ action: Selector?,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        target: AnyObject? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty { item.keyEquivalentModifierMask = modifiers }
        item.target = target
        return item
    }

    private func makeApplicationMenu(for application: NSApplication) -> NSMenu {
        let menu = NSMenu(title: "EasySplat")
        menu.addItem(item("About EasySplat", #selector(showAbout(_:)), target: self))
        menu.addItem(item("Settings…", #selector(showSettings(_:)), key: ",", target: self))
        menu.addItem(item("View Releases", #selector(viewReleases(_:)), target: self))
        menu.addItem(.separator())
        let servicesMenu = NSMenu(title: "Services")
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = servicesMenu
        menu.addItem(servicesItem)
        application.servicesMenu = servicesMenu
        menu.addItem(.separator())
        menu.addItem(item("Hide EasySplat", #selector(NSApplication.hide(_:)), key: "h", target: application))
        menu.addItem(item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), key: "h", modifiers: [.command, .option], target: application))
        menu.addItem(item("Show All", #selector(NSApplication.unhideAllApplications(_:)), target: application))
        menu.addItem(.separator())
        menu.addItem(item("Quit EasySplat", #selector(NSApplication.terminate(_:)), key: "q", target: application))
        return menu
    }

    private func makeFileMenu() -> NSMenu {
        let menu = NSMenu(title: "File")
        menu.addItem(item("New Splat", #selector(newSplat(_:)), key: "n", target: self))
        menu.addItem(item("Open…", #selector(openDocument(_:)), key: "o", target: self))
        let recentMenu = NSMenu(title: Self.openRecentTitle)
        recentMenu.delegate = self
        let recentItem = NSMenuItem(title: Self.openRecentTitle, action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu
        menu.addItem(recentItem)
        rebuildRecentMenu(recentMenu)
        menu.addItem(.separator())
        menu.addItem(item("Add Photos or Videos…", #selector(addPhotosOrVideos(_:)), key: "o", modifiers: [.command, .shift], target: self))
        menu.addItem(.separator())
        menu.addItem(item("Export Splat…", #selector(exportSplat(_:)), key: "e", target: self))
        menu.addItem(item("Export Video…", #selector(exportVideo(_:)), key: "e", modifiers: [.command, .option], target: self))
        menu.addItem(item("Export Image…", #selector(exportImage(_:)), key: "s", modifiers: [.command, .shift], target: self))
        menu.addItem(item("Copy Still Image", #selector(copyStillImage(_:)), key: "s", modifiers: [.command, .shift, .control], target: self))
        menu.addItem(.separator())
        menu.addItem(item("Project Info", #selector(showProjectReport(_:)), key: "i", target: self))
        menu.addItem(item("Show in Finder", #selector(showProjectInFinder(_:)), key: "r", modifiers: [.command, .shift], target: self))
        menu.addItem(.separator())
        menu.addItem(item("Close", #selector(NSWindow.performClose(_:)), key: "w"))
        return menu
    }

    private func makeEditMenu() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        menu.addItem(item("Undo", #selector(WorkspaceWindow.undo(_:)), key: "z"))
        menu.addItem(item("Redo", #selector(WorkspaceWindow.redo(_:)), key: "z", modifiers: [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(item("Cut", #selector(NSText.cut(_:)), key: "x"))
        menu.addItem(item("Copy", #selector(NSText.copy(_:)), key: "c"))
        menu.addItem(item("Paste", #selector(NSText.paste(_:)), key: "v"))
        menu.addItem(item("Delete", #selector(NSText.delete(_:))))
        menu.addItem(item("Select All", #selector(NSText.selectAll(_:)), key: "a"))
        menu.addItem(.separator())
        menu.addItem(item("Find", #selector(find(_:)), key: "f", target: self))
        menu.addItem(.separator())
        menu.addItem(item("Rename Project", #selector(renameProject(_:)), target: self))
        return menu
    }

    private func makeViewMenu() -> NSMenu {
        let menu = NSMenu(title: "View")
        menu.addItem(item("Projects", #selector(showProjects(_:)), key: "[", target: self))
        menu.addItem(item("Return to Capture", #selector(returnToCapture(_:)), key: "]", target: self))
        menu.addItem(item("Show Inspector", #selector(toggleInspector(_:)), key: "i", modifiers: [.command, .control], target: self))
        menu.addItem(item("Show Photos", #selector(toggleFrames(_:)), key: "v", modifiers: [], target: self))
        menu.addItem(.separator())
        for (index, mode) in ViewerStageKey.modeOrder.enumerated() {
            let modeItem = item(mode.title, #selector(chooseRenderMode(_:)), key: "\(index + 1)", modifiers: [], target: self)
            modeItem.tag = index
            menu.addItem(modeItem)
        }
        menu.addItem(.separator())
        menu.addItem(item("Cameras", #selector(toggleCameras(_:)), key: "c", modifiers: [], target: self))
        menu.addItem(item("Cameras by Error", #selector(toggleCamerasByError(_:)), target: self))
        menu.addItem(item("Sparse Points", #selector(togglePoints(_:)), target: self))
        menu.addItem(item("Subject Only", #selector(toggleFocus(_:)), key: "b", modifiers: [], target: self))
        menu.addItem(.separator())
        menu.addItem(item("Fit to View", #selector(InteractiveMTKView.fitSplatToView(_:)), key: "f", modifiers: []))
        menu.addItem(item("Reset View", #selector(InteractiveMTKView.resetSplatView(_:)), key: "r", modifiers: []))
        menu.addItem(item("Show Training Preview", #selector(toggleTrainingPreview(_:)), key: "p", modifiers: [.command, .control], target: self))
        menu.addItem(.separator())
        menu.addItem(item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), key: "f", modifiers: [.command, .control]))
        return menu
    }

    private func makeSceneMenu() -> NSMenu {
        let menu = NSMenu(title: "Scene")
        menu.addItem(item("Edit Crop", #selector(toggleCropEditing(_:)), key: "k", modifiers: [], target: self))
        menu.addItem(item("Flip Upright", #selector(toggleUprightFlip(_:)), target: self))
        menu.addItem(item("Auto-Level", #selector(autoLevel(_:)), target: self))
        menu.addItem(item("Set Opening View", #selector(setOpeningView(_:)), target: self))
        menu.addItem(item("Reset Opening View", #selector(resetOpeningView(_:)), target: self))
        menu.addItem(.separator())
        menu.addItem(item("Previous Photo", #selector(previousCamera(_:)), key: "[", modifiers: [], target: self))
        menu.addItem(item("Next Photo", #selector(nextCamera(_:)), key: "]", modifiers: [], target: self))
        menu.addItem(item("Compare with Photo", #selector(toggleCompare(_:)), key: "\\", modifiers: [], target: self))
        menu.addItem(.separator())
        menu.addItem(item("Retrain…", #selector(retrain(_:)), target: self))
        menu.addItem(item("Stop Run…", #selector(stopRun(_:)), key: ".", target: self))
        return menu
    }

    private func makeWindowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        menu.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Console", #selector(showConsole(_:)), key: "c", modifiers: [.command, .shift], target: self))
        menu.addItem(.separator())
        menu.addItem(item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }

    private func makeHelpMenu() -> NSMenu {
        let menu = NSMenu(title: "Help")
        menu.addItem(item("EasySplat Help", #selector(openHelpPage(_:)), key: "?", target: self))
        menu.addItem(item("Viewer Controls", #selector(showViewerControls(_:)), target: self))
        menu.addItem(.separator())
        menu.addItem(item("Copy Diagnostics", #selector(copyDiagnostics(_:)), target: self))
        menu.addItem(item("Save Diagnostics…", #selector(saveDiagnostics(_:)), target: self))
        return menu
    }

    nonisolated static let openRecentTitle = "Open Recent"
    nonisolated static let recentProjectLimit = 10

    nonisolated static func recentProjects(
        _ projects: [ProjectSummary],
        clearedAt: Date?,
        limit: Int = recentProjectLimit
    ) -> [ProjectSummary] {
        projects.compactMap { project -> (ProjectSummary, Date)? in
            guard let openedAt = project.lastOpenedAt else { return nil }
            if let clearedAt, openedAt <= clearedAt { return nil }
            return (project, openedAt)
        }
        .sorted { $0.1 > $1.1 }
        .prefix(max(0, limit))
        .map(\.0)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == Self.openRecentTitle else { return }
        rebuildRecentMenu(menu)
    }

    func rebuildRecentMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let recents = Self.recentProjects(model.switchableProjects, clearedAt: preferences.recentProjectsClearedAt)
        for project in recents {
            let entry = item(project.menuTitle, #selector(openRecentProject(_:)), target: self)
            entry.representedObject = project
            entry.toolTip = SettingsPresentation.displayPath(project.url)
            menu.addItem(entry)
        }
        if !recents.isEmpty { menu.addItem(.separator()) }
        menu.addItem(item("Clear Menu", #selector(clearRecentProjects(_:)), target: self))
    }

    @objc private func openRecentProject(_ sender: NSMenuItem) {
        guard let project = sender.representedObject as? ProjectSummary else { return }
        showMainWindow()
        guard model.checkProjectLocation(project.reference, at: project.url) else { return }
        open([project.url])
    }

    @objc private func clearRecentProjects(_ sender: Any?) {
        preferences.recentProjectsClearedAt = Date()
        NSDocumentController.shared.clearRecentDocuments(sender)
        model.refreshRecentExternalProjects()
    }

    private var hasRecentProjects: Bool {
        !Self.recentProjects(model.switchableProjects, clearedAt: preferences.recentProjectsClearedAt).isEmpty
    }

    private var selectedGalleryProject: ProjectSummary? {
        guard isWorkspaceKeyWindow, model.workspaceRoute == .gallery, let selection = model.gallerySelection else { return nil }
        return model.projectSummaries.first { $0.selectionID == selection }
    }

    private var commandProjectURL: URL? {
        guard isWorkspaceKeyWindow else { return nil }
        return model.workspaceRoute == .stage ? model.currentProjectURL : selectedGalleryProject?.url
    }

    private var reportProjectURL: URL? {
        guard isWorkspaceKeyWindow, model.reportProjectURL == nil else { return nil }
        if let project = selectedGalleryProject, !project.isRunningElsewhere, !model.isActiveRunProject(project.url),
           project.status == .ready || project.hasPreviousResultHint { return project.url }
        return model.stageReportProjectURL
    }

    private var isWorkspaceKeyWindow: Bool { mainWindow.map { NSApp.keyWindow === $0 } ?? false }
    private var canOpenInWorkspace: Bool { mainWindow?.attachedSheet == nil && !model.isNavigationLocked }
    private var isViewerOnStage: Bool { isWorkspaceKeyWindow && model.workspaceRoute == .stage && model.viewState == .viewer }
    private var resultControls: ResultStageControls? { isViewerOnStage ? ResultStageControls.active : nil }

    private enum FindTarget { case console, gallery }

    private var findTarget: FindTarget? {
        guard let keyWindow = NSApp.keyWindow else { return nil }
        if keyWindow === ConsoleWindowController.shared?.window { return .console }
        let showsSearch = GalleryMetrics.showsSearch(projectCount: model.projectSummaries.count, searchText: shell.gallery.searchText)
        return keyWindow === mainWindow && model.workspaceRoute == .gallery && showsSearch ? .gallery : nil
    }

    @objc private func find(_ sender: Any?) {
        switch findTarget {
        case .console: NotificationCenter.default.post(name: ConsoleWindowController.findRequested, object: nil)
        case .gallery: shell.gallery.requestFind()
        case nil: NSSound.beep()
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        validateMenuItem(menuItem, event: NSApp.currentEvent, firstResponder: NSApp.keyWindow?.firstResponder)
    }

    func validateMenuItem(_ menuItem: NSMenuItem, event: NSEvent?, firstResponder: NSResponder?) -> Bool {
        guard StageMenuKeyPolicy.allows(menuItem, event: event, firstResponder: firstResponder) else { return false }
        switch menuItem.action {
        case #selector(copyDiagnostics(_:)), #selector(saveDiagnostics(_:)), #selector(showProjectInFinder(_:)):
            return commandProjectURL != nil
        case #selector(newSplat(_:)), #selector(openDocument(_:)):
            return canOpenInWorkspace
        case #selector(openRecentProject(_:)):
            guard canOpenInWorkspace, let project = menuItem.representedObject as? ProjectSummary else { return false }
            return model.canOpenProject(project)
        case #selector(clearRecentProjects(_:)):
            return hasRecentProjects
        case #selector(find(_:)):
            return findTarget != nil
        case #selector(stopRun(_:)):
            return canRequestStop
        case #selector(showProjects(_:)):
            return isWorkspaceKeyWindow && model.workspaceRoute == .stage && model.canShowGallery && !model.projectSummaries.isEmpty
        case #selector(returnToCapture(_:)):
            return isWorkspaceKeyWindow && model.canReturnToCapture
        case #selector(addPhotosOrVideos(_:)):
            return isWorkspaceKeyWindow && model.workspaceRoute == .stage && model.viewState == .home
                && model.pendingDataset == nil
        case #selector(renameProject(_:)):
            return commandProjectURL.map { model.projectMutationRefusal(for: $0) == nil } ?? false
        case #selector(exportSplat(_:)):
            return resultControls?.scene?.canExportSplat == true && model.canExportStage && model.displayedOutputURL != nil
        case #selector(exportVideo(_:)), #selector(exportImage(_:)), #selector(copyStillImage(_:)):
            return resultControls?.scene?.canPublishView == true && model.canExportStage && model.displayedOutputURL != nil
        case #selector(toggleFocus(_:)):
            let scene = resultControls?.scene
            menuItem.state = scene?.isFocusOn == true ? .on : .off
            return scene?.isFocusAvailable == true && scene?.isEditingCrop != true
        case #selector(toggleCropEditing(_:)):
            let scene = resultControls?.scene
            menuItem.state = scene?.isEditingCrop == true ? .on : .off
            return scene?.canEditCleanup == true
        case #selector(setOpeningView(_:)):
            return resultControls?.scene?.canSetOpeningView == true
        case #selector(resetOpeningView(_:)):
            return resultControls?.scene.map { $0.canEditCleanup && $0.effectiveOpeningView != nil } ?? false
        case #selector(showProjectReport(_:)):
            return reportProjectURL != nil
        case #selector(toggleInspector(_:)):
            menuItem.title = shell.inspector.toggleTitle
            return isWorkspaceKeyWindow && model.workspaceRoute == .stage && shell.inspector.isAvailable
        case #selector(toggleTrainingPreview(_:)):
            menuItem.title = ProcessingView.previewToggleTitle(
                isShown: model.isTrainingPreviewShown,
                isAvailable: model.isTrainingPreviewAvailable
            )
            return isWorkspaceKeyWindow && model.isTrainingPreviewAvailable
        case #selector(chooseRenderMode(_:)):
            let scene = resultControls?.scene
            let mode = ViewerStageKey.modeOrder.indices.contains(menuItem.tag) ? ViewerStageKey.modeOrder[menuItem.tag] : nil
            menuItem.state = scene != nil && scene?.renderMode == mode ? .on : .off
            return scene != nil && mode != nil
        case #selector(toggleCameras(_:)):
            let scene = resultControls?.scene
            menuItem.state = scene?.showsCameras == true ? .on : .off
            return scene?.canShowCameras == true
        case #selector(toggleCamerasByError(_:)):
            menuItem.state = resultControls?.showsCamerasByError == true ? .on : .off
            return resultControls?.canTintCamerasByError == true
        case #selector(togglePoints(_:)):
            let scene = resultControls?.scene
            menuItem.state = scene?.showsPoints == true ? .on : .off
            return scene?.canShowCameras == true
        case #selector(toggleFrames(_:)):
            let scene = resultControls?.scene
            let noun = model.currentInput.map { $0.hasPhotos || $0.isDataset } == false ? "Frames" : "Photos"
            menuItem.title = scene?.showsFilmstrip == true ? "Hide \(noun)" : "Show \(noun)"
            return resultControls?.canToggleFrames == true
        case #selector(toggleUprightFlip(_:)):
            menuItem.state = model.currentViewerPreferences.isUprightFlipActive ? .on : .off
            return isViewerOnStage && model.resultAllowsUprightFlip
        case #selector(autoLevel(_:)):
            return resultControls?.scene.map { $0.canEditCleanup && !$0.splatSpaceCameras.isEmpty } ?? false
        case #selector(previousCamera(_:)), #selector(nextCamera(_:)):
            return resultControls?.scene.map { $0.canShowCameras && $0.canSelectFrame } ?? false
        case #selector(toggleCompare(_:)):
            menuItem.state = resultControls?.isComparing == true ? .on : .off
            return resultControls?.canCompare == true
        case #selector(fitSplatToView(_:)), #selector(resetSplatView(_:)):
            return resultControls != nil
        case #selector(retrain(_:)):
            return resultControls != nil && model.canRetrainResult
        default:
            return true
        }
    }

    @objc private func chooseRenderMode(_ sender: NSMenuItem) {
        guard ViewerStageKey.modeOrder.indices.contains(sender.tag) else { return }
        resultControls?.setRenderMode(ViewerStageKey.modeOrder[sender.tag])
    }

    @objc private func toggleCameras(_ sender: Any?) { if resultControls?.toggleCameras() != true { NSSound.beep() } }
    @objc private func toggleCamerasByError(_ sender: Any?) { if resultControls?.toggleCamerasByError() != true { NSSound.beep() } }
    @objc private func togglePoints(_ sender: Any?) { if resultControls?.togglePoints() != true { NSSound.beep() } }
    @objc private func toggleFrames(_ sender: Any?) { resultControls?.toggleFrames() }
    @objc private func toggleFocus(_ sender: Any?) { if resultControls?.toggleFocus() != true { NSSound.beep() } }
    @objc private func toggleCropEditing(_ sender: Any?) { if resultControls?.toggleCropEditing() != true { NSSound.beep() } }
    @objc private func setOpeningView(_ sender: Any?) { if resultControls?.setOpeningView() != true { NSSound.beep() } }
    @objc private func resetOpeningView(_ sender: Any?) { resultControls?.clearOpeningView() }

    @objc private func toggleUprightFlip(_ sender: Any?) {
        guard isViewerOnStage, model.resultAllowsUprightFlip else { return }
        let next = !model.currentViewerPreferences.isUprightFlipActive
        if let controls = resultControls { controls.setUprightFlip(next, model: model) }
        else { _ = model.applyResultUprightFlip(next) }
    }

    @objc private func autoLevel(_ sender: Any?) {
        guard let controls = resultControls else { return }
        if !controls.autoLevel(), controls.autoLevelNote != ViewerAutoLevel.Outcome.alreadyLevelNote { NSSound.beep() }
    }

    @objc private func previousCamera(_ sender: Any?) { if resultControls?.stepCamera(by: -1) != true { NSSound.beep() } }
    @objc private func nextCamera(_ sender: Any?) { if resultControls?.stepCamera(by: 1) != true { NSSound.beep() } }
    @objc private func toggleCompare(_ sender: Any?) { if resultControls?.toggleCompare() != true { NSSound.beep() } }

    @objc private func retrain(_ sender: Any?) {
        guard model.canRetrainResult else { return }
        resultControls?.isRetrainSheetPresented = true
    }

    @objc private func newSplat(_ sender: Any?) {
        showMainWindow()
        model.beginNewSplat(choosingInputs: true)
    }

    @objc private func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "Open"
        panel.allowedContentTypes = InputImporterState.contentTypes
            + SplatFileType.viewableExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        if let type = Self.projectBundleType, type.isDeclared {
            panel.allowedContentTypes.append(type)
        }
        guard panel.runModal() == .OK else { return }
        open(panel.urls)
    }

    @objc private func addPhotosOrVideos(_ sender: Any?) {
        model.inputImporter.present(.append)
    }

    @objc private func exportSplat(_ sender: Any?) { if isViewerOnStage { model.presentExport(.splat) } }
    @objc private func exportVideo(_ sender: Any?) { if isViewerOnStage { model.presentExport(.video) } }
    @objc private func exportImage(_ sender: Any?) { if isViewerOnStage { model.presentExport(.image) } }
    @objc private func copyStillImage(_ sender: Any?) { if isViewerOnStage { model.copyStillImage() } }

    @objc private func showProjectReport(_ sender: Any?) {
        guard let projectURL = reportProjectURL else { return }
        model.presentReport(for: projectURL)
    }

    @objc private func showProjectInFinder(_ sender: Any?) {
        guard let projectURL = commandProjectURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([projectURL])
    }

    @objc private func renameProject(_ sender: Any?) {
        guard let projectURL = commandProjectURL, model.projectMutationRefusal(for: projectURL) == nil else { return }
        if model.workspaceRoute == .gallery { shell.gallery.renameRequest += 1 }
        else { shell.beginRename() }
    }

    @objc private func showProjects(_ sender: Any?) {
        if !model.showGallery() { NSSound.beep() }
    }

    @objc private func returnToCapture(_ sender: Any?) {
        if !model.returnToCapture() { NSSound.beep() }
    }

    @objc private func showConsole(_ sender: Any?) { ConsoleWindowController.show(for: model) }
    @objc private func showSettings(_ sender: Any?) { SettingsWindowController.show(for: model, preferences: preferences) }
    @objc private func stopRun(_ sender: Any?) { requestStopRun() }

    @objc private func toggleInspector(_ sender: Any?) {
        guard isWorkspaceKeyWindow, model.workspaceRoute == .stage, shell.inspector.isAvailable else { return }
        shell.inspector.toggle()
    }

    @objc private func toggleTrainingPreview(_ sender: Any?) {
        guard isWorkspaceKeyWindow, model.isTrainingPreviewAvailable else { return }
        model.setTrainingPreviewShown(!model.isTrainingPreviewShown)
    }

    @objc private func showAbout(_ sender: Any?) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let credits = NSAttributedString(
            string: Self.aboutCreditsText(toolsVersion: SettingsPresentation.toolchainVersion),
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        )
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "EasySplat",
            .applicationVersion: EasySplatReleaseIdentity.version(),
            .credits: credits,
        ]
        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty {
            options[.version] = build
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    nonisolated static func aboutCreditsText(toolsVersion: String) -> String { "Tools \(toolsVersion)" }

    @objc private func viewReleases(_ sender: Any?) {
        NSWorkspace.shared.open(AppConfig.projectHomeURL.appendingPathComponent("releases", isDirectory: true))
    }

    @objc func fitSplatToView(_ sender: Any?) { resultControls?.fit() }
    @objc func resetSplatView(_ sender: Any?) { resultControls?.resetCamera() }
    @objc private func showViewerControls(_ sender: Any?) { ViewerControlsPanel.show() }
    @objc private func openHelpPage(_ sender: Any?) { NSWorkspace.shared.open(AppConfig.projectHomeURL) }

    @objc private func copyDiagnostics(_ sender: Any?) {
        guard let projectURL = commandProjectURL else { return }
        model.copyDiagnosticBundle(forProjectURL: projectURL)
    }

    @objc private func saveDiagnostics(_ sender: Any?) {
        guard let projectURL = commandProjectURL else { return }
        model.saveDiagnosticBundle(forProjectURL: projectURL)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.finishWindowEdits(in: mainWindow) else { return .terminateCancel }
        return model.requestExit(.quit)
    }
}

// bare single-key shortcuts (1/C/[/r) live in NSMenu to show in the menu bar, so gate them to when InteractiveMTKView actually has focus
enum StageMenuKeyPolicy {
    @MainActor
    static func allows(_ item: NSMenuItem, event: NSEvent?, firstResponder: NSResponder?) -> Bool {
        allows(
            hasBareKeyEquivalent: !item.keyEquivalent.isEmpty
                && item.keyEquivalentModifierMask.isDisjoint(with: [.command, .control, .option]),
            isMatchingKeyEvent: event.map { isKeyDown($0, matching: item.keyEquivalent) } ?? false,
            viewerHasFocus: firstResponder is InteractiveMTKView
        )
    }

    nonisolated static func allows(hasBareKeyEquivalent: Bool, isMatchingKeyEvent: Bool, viewerHasFocus: Bool) -> Bool {
        guard hasBareKeyEquivalent, isMatchingKeyEvent else { return true }
        return viewerHasFocus
    }

    @MainActor
    static func isKeyDown(_ event: NSEvent, matching keyEquivalent: String) -> Bool {
        // AppKit throws if you read charactersIgnoringModifiers on non-key events
        guard event.type == .keyDown,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              let characters = event.charactersIgnoringModifiers else { return false }
        return characters.lowercased() == keyEquivalent.lowercased()
    }
}

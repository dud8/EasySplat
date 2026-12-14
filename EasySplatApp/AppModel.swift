import Combine
import EasySplatCore
import Foundation
import SwiftUI

enum RunValidationRecovery: Equatable, Sendable {
    case retryRetrain
    case restartIncompatibleTraining
    case useUnordered
    case useFast
    case useFastForMemory
    case useBalanced
    case useAutomaticPhotoSelection
    case useMoreTrainingMemory(Int64)

    func apply(to options: inout RequestedRunOptions, memoryGB: Double) {
        switch self {
        case .useUnordered:
            options.inputOrdering = .unordered
        case .useFast:
            options.detailProfile = .fast
            options.resourcePolicy = .conserveMemory
        case .useFastForMemory:
            options.detailProfile = .fast
        case .useBalanced:
            options.detailProfile = .balanced
        case .useAutomaticPhotoSelection:
            options.photoSelection = .automatic
        case .retryRetrain, .restartIncompatibleTraining, .useMoreTrainingMemory:
            break
        }
        if !RunPlanResolver.supports(resourcePolicy: options.resourcePolicy, memoryGB: memoryGB) {
            options.resourcePolicy = .automatic
        }
    }
}

enum PreviousResultAttemptOutcome: Equatable, Sendable {
    case failed
    case interrupted
    case trainerChanged

    var actionTitle: String {
        switch self {
        case .failed: "Try Again"
        case .interrupted: "Resume"
        case .trainerChanged: "Restart Training"
        }
    }
}

struct DatasetInputPreflightOperation: Sendable {
    static let live = DatasetInputPreflightOperation { source, kind, stagingParent in
        try await DatasetInputPreflight.prepare(
            source: source, kind: kind, stagingParent: stagingParent, runner: SubprocessRunner()
        )
    }

    private let operation: @Sendable (DatasetInputSource, DatasetKind, URL) async throws -> PreparedDatasetInput

    init(_ operation: @escaping @Sendable (DatasetInputSource, DatasetKind, URL) async throws -> PreparedDatasetInput) {
        self.operation = operation
    }

    func callAsFunction(_ source: DatasetInputSource, _ kind: DatasetKind, _ stagingParent: URL) async throws -> PreparedDatasetInput {
        try await operation(source, kind, stagingParent)
    }
}

final class AppProjectRunLeaseOwner: @unchecked Sendable {
    private let owner: ProjectRunLeaseOwner

    init(projectURL: URL, acquire: AppModel.ProjectRunLeaseOwnerAcquirer) throws {
        owner = try acquire(projectURL)
    }

    func borrowingLease(in config: PipelineRunner.PipelineConfig) -> PipelineRunner.PipelineConfig {
        config.withBorrowedProjectRunLease(owner)
    }

    func withLockedProjectRootDescriptor<Result>(_ operation: (Int32) throws -> Result) throws -> Result {
        try owner.withLockedProjectRootDescriptor(operation)
    }

    func withValidatedProjectRootDescriptor<Result>(_ operation: (Int32) throws -> Result) throws -> Result {
        try owner.withValidatedProjectRootDescriptor(operation)
    }

    func release() { owner.release() }
}

@MainActor
final class AppModel: ObservableObject {
    typealias FinishedOutputValidator = @Sendable (URL) -> URL?
    typealias PublishedResultResolverOperation = @Sendable (URL) throws -> ResolvedPublishedResult
    typealias PublishedResultPreservationOperation = @Sendable (URL) throws -> ValidatedPublishedResult
    typealias ProjectMetadataMutation = @Sendable (inout ProjectMetadata) throws -> Void
    typealias ProjectMetadataLoader = @Sendable (URL) throws -> ProjectMetadata
    typealias ProjectMetadataDescriptorLoader = @Sendable (Int32) throws -> ProjectMetadata
    typealias ProjectMetadataUpdater = @Sendable (_ projectRootDescriptor: Int32, _ mutation: ProjectMetadataMutation) throws -> ProjectMetadata
    typealias ProjectRunLeaseOwnerAcquirer = @Sendable (_ projectURL: URL) throws -> ProjectRunLeaseOwner
    typealias ResultViewerTimingReceiptUpdater = @Sendable (
        _ seconds: TimeInterval,
        _ expectedPublicationID: UUID,
        _ expectedGeneration: PublishedResultGeneration?,
        _ projectPaths: ProjectPaths,
        _ projectRootDescriptor: Int32?,
        _ operations: PublishedResultPairOperations,
        _ shouldCancel: @escaping @Sendable () -> Bool
    ) throws -> ValidatedPublishedResult

    enum ViewState: Equatable {
        case home, opening, processing, viewer
    }

    enum WorkspaceScreen: Equatable, Sendable {
        case gallery
        case capture
        case opening(URL)
        case processing
        case viewer
    }

    struct ProjectOpenFlight {
        let token: UUID
        let task: Task<Void, Never>
    }

    enum PreflightStep: Equatable, Sendable {
        case preparingProject
        case checkingDataset
        case checkingPhotos
        case checkingVideos
        case preparingTools

        var displayTitle: String {
            switch self {
            case .preparingProject: "Preparing project"
            case .checkingDataset: "Checking dataset"
            case .checkingPhotos: "Checking photos"
            case .checkingVideos: "Checking videos"
            case .preparingTools: "Preparing tools"
            }
        }
    }

    enum FailureRetry: Equatable, Sendable {
        case none
        case resume
        case recover(RunValidationRecovery)

        var isAllowed: Bool {
            if case .none = self { return false }
            return true
        }

        var recovery: RunValidationRecovery? {
            if case .recover(let recovery) = self { return recovery }
            return nil
        }
    }

    struct RunFailure: Equatable, Sendable {
        var message: String
        var details: String? = nil
        var retry: FailureRetry = .none
        var stage: PipelineStage? = nil
        var origin: RunOrigin = .fresh
        var titleOverride: String? = nil
    }

    enum RunActivityState: Equatable, Sendable {
        case idle(title: String = "Ready")
        case openingPreviousResult
        case preflight(step: PreflightStep, progress: Double?)
        case stage(PipelineStage, substep: RunSubstep?, progress: Double?)
        case verifyingResult(previousStage: PipelineStage?, previousTitle: String)
        case stopping(title: String, stage: PipelineStage?)
        case failed(RunFailure)
    }

    struct RunClocks {
        // run clocks and status detail change with every event; views re-poll them, so they don't publish
        var statusDetail: String? = nil
        var stageStartedAt: Date? = nil
        var phaseStartedAt: Date? = nil
        var runSubstepStartedAt: Date? = nil
    }

    struct RunSession {
        enum Phase: Equatable {
            case preflight(pendingProjectURL: URL?)
            case executing(projectURL: URL, isTraining: Bool)
            case stopping(action: StopAction, fromBackground: Bool, wasOpening: Bool)
        }

        enum Placement {
            case foreground
            case background(WorkspacePresentation)
        }

        let token: UUID
        var task: Task<Void, Never>?
        let origin: RunOrigin
        var phase: Phase
        var placement: Placement
        var stopConfirmationToken: UUID?
    }

    enum ActiveTaskState {
        case idle
        case openingPreviousResult(token: UUID, task: Task<Void, Never>?, projectURL: URL)
        case running(RunSession)
        case failedBackgroundRun(WorkspacePresentation)
    }

    enum RunLifecycleEvent: Equatable {
        case started(origin: RunOrigin, projectURL: URL?)
        case becameExecutable
        case stageChanged(PipelineStage?)
        case ended(outcome: RunStatusPresenter.RunOutcome, projectURL: URL?)
    }

    enum DisplayedResultState {
        case current(resolved: ResolvedPublishedResult, outputURL: URL, outputInfo: OutputPlyInfo?)
        case previous(resolved: ResolvedPublishedResult, outputURL: URL, outputInfo: OutputPlyInfo?, outcome: PreviousResultAttemptOutcome)
    }

    struct TrainingPreviewPauseReasons: OptionSet, Sendable, Equatable {
        let rawValue: Int
        static let pressure = TrainingPreviewPauseReasons(rawValue: 1 << 0)
        static let conditions = TrainingPreviewPauseReasons(rawValue: 1 << 1)
    }

    enum TrainingPreviewState: Equatable, Sendable {
        case idle
        case active(url: URL, publication: Int, bounds: SplatSceneBounds)
        case paused(reasons: TrainingPreviewPauseReasons)
        case disabled(reason: String)
    }

    enum StagedCaptureInput: Equatable {
        case empty
        case dataset(PendingDataset)
        case media(
            photos: [URL],
            videos: [URL],
            trims: [URL: VideoTrimRange],
            identities: [URL: SelectedInputIdentity]
        )
    }

    struct PendingNotesSave {
        let url: URL
        let project: ProjectReference?
        let original: String
        let text: String
    }

    enum NotesSave {
        case idle
        case pending(PendingNotesSave, task: Task<Void, Never>?)
        case saved
        case failed(PendingNotesSave, message: String)
    }

    enum LibraryScanState {
        case neverScanned
        case scanning(isLaunch: Bool, task: Task<Void, Never>, lastCompletedAt: Date?)
        case loaded(Date)
    }

    struct WeakWindowBox {
        weak var window: NSWindow?
        init(_ window: NSWindow?) { self.window = window }
    }

    enum PendingExit {
        case none
        case quit(forcedExitTask: Task<Void, Never>?)
        case closeWindow(WeakWindowBox, bypassArmed: Bool, forcedExitTask: Task<Void, Never>?)

        var forcedExitTask: Task<Void, Never>? {
            switch self {
            case .none: nil
            case .quit(let task), .closeWindow(_, _, let task): task
            }
        }
    }

    enum ShareState {
        case idle
        case preparing(token: UUID, task: Task<Void, Never>, videoProgress: Double?)
        case presenting(session: ShareSession, item: PreparedShareItem)
    }

    enum ShareStatus: Equatable {
        case status(String)
        case error(String)
        case inFlight(operationID: UUID, message: String)

        var message: String {
            switch self {
            case .status(let text), .error(let text), .inFlight(_, let text): text
            }
        }

        var isError: Bool {
            if case .error = self { return true }
            return false
        }
    }

    @Published var workspaceScreen: WorkspaceScreen = .capture
    @Published var gallerySelection: URL?
    @Published var launchRouteState: LaunchRouteState = .undecided
    var workspaceSwapDepth = 0
    var isSwappingWorkspace: Bool { workspaceSwapDepth > 0 }

    var workspaceRoute: WorkspaceRoute { workspaceScreen == .gallery ? .gallery : .stage }
    var viewState: ViewState {
        switch workspaceScreen {
        case .gallery, .capture: .home
        case .opening: .opening
        case .processing: .processing
        case .viewer: .viewer
        }
    }

    @Published var runActivity: RunActivityState = .idle(title: "Ready to start") {
        didSet {
            if oldValue.substep?.kind != runActivity.substep?.kind {
                runClocks.runSubstepStartedAt = runActivity.substep == nil ? nil : Date()
            }
            if oldValue.stage != runActivity.stage {
                onRunLifecycleEvent?(.stageChanged(runActivity.stage))
            }
        }
    }
    var runClocks = RunClocks()
    var onRunLifecycleEvent: ((RunLifecycleEvent) -> Void)?

    var stage: PipelineStage? { runActivity.stage }
    var progress: Double? { runActivity.progress }
    var statusTitle: String { runActivity.statusTitle }
    var statusDetail: String? {
        get { runClocks.statusDetail }
        set { runClocks.statusDetail = newValue }
    }
    var stageStartedAt: Date? {
        get { runClocks.stageStartedAt }
        set { runClocks.stageStartedAt = newValue }
    }
    var phaseStartedAt: Date? {
        get { runClocks.phaseStartedAt }
        set { runClocks.phaseStartedAt = newValue }
    }
    var runSubstep: RunSubstep? { runActivity.substep }
    var runSubstepStartedAt: Date? {
        get { runClocks.runSubstepStartedAt }
        set { runClocks.runSubstepStartedAt = newValue }
    }
    var trainingTimeEstimate = TrainingTimeEstimate()
    var lastPipelineEventAt: Date? = nil
    // NOT @Published! 60hz stdout spam would re-diff the whole UI
    let consoleLog = ConsoleLogStore()
    var logLines: [String] {
        get { consoleLog.lines }
        set { consoleLog.replaceLines(newValue) }
    }
    var errorLogLines: [String] {
        get { consoleLog.errorLines }
        set { consoleLog.replaceErrorLines(newValue) }
    }
    var lastError: String? {
        if case .failed(let failure) = runActivity { return failure.message }
        return nil
    }
    var errorDetails: String? {
        if case .failed(let failure) = runActivity { return failure.details }
        return nil
    }
    var validationRecovery: RunValidationRecovery? {
        if case .failed(let failure) = runActivity { return failure.retry.recovery }
        return nil
    }
    var failureRetryAllowed: Bool {
        if case .failed(let failure) = runActivity { return failure.retry.isAllowed }
        return true
    }

    @Published var displayedResult: DisplayedResultState? = nil
    @Published var previousResultFallbackAvailable = false
    var outputPlyURL: URL? {
        switch displayedResult {
        case .current(_, let url, _), .previous(_, let url, _, _): url
        case nil: nil
        }
    }
    var currentOutputPlyInfo: OutputPlyInfo? {
        switch displayedResult {
        case .current(_, _, let info), .previous(_, _, let info, _): info
        case nil: nil
        }
    }
    @Published var currentStageTimings: [StageTimingRecord] = []
    @Published var currentCreateToViewerReadySeconds: TimeInterval? = nil
    @Published var currentRunOptions: RequestedRunOptions? = nil
    @Published var currentInput: InputSpec? = nil
    @Published var currentProjectNotes: String = ""
    @Published var currentViewerPreferences = ViewerPreferences()
    var resolvedPublishedResult: ResolvedPublishedResult? {
        switch displayedResult {
        case .current(let resolved, _, _), .previous(let resolved, _, _, _): resolved
        case nil: nil
        }
    }
    var displayedProject: ProjectReference?
    var hasValidatedPreviousResult: Bool { isShowingPreviousResult || previousResultFallbackAvailable }
    var previousResultAttemptOutcome: PreviousResultAttemptOutcome? {
        if case .previous(_, _, _, let outcome) = displayedResult { return outcome }
        return nil
    }
    @Published var notesSave: NotesSave = .idle
    var notesSaveState: NotesSaveState {
        switch notesSave {
        case .idle: .idle
        case .pending: .saving
        case .saved: .saved
        case .failed(_, let message): .failed(message)
        }
    }
    var pendingNotesSave: PendingNotesSave? {
        switch notesSave {
        case .pending(let save, _), .failed(let save, _): save
        case .idle, .saved: nil
        }
    }
    @Published var currentProjectURL: URL? = nil
    @Published var activeTask: ActiveTaskState = .idle
    var stopAction: StopAction? {
        if case .running(let session) = activeTask, case .stopping(let action, _, _) = session.phase {
            return action
        }
        return nil
    }
    var stopConfirmationToken: UUID? {
        get {
            if case .running(let session) = activeTask { return session.stopConfirmationToken }
            return nil
        }
        set {
            guard case .running(var session) = activeTask else { return }
            session.stopConfirmationToken = newValue
            activeTask = .running(session)
        }
    }
    var isRunActive: Bool {
        if case .running = activeTask { return true }
        return false
    }
    var backgroundRun: BackgroundRunWorkspace? {
        switch activeTask {
        case .running(let session):
            if case .background(let presentation) = session.placement {
                return BackgroundRunWorkspace(presentation: presentation)
            }
            return nil
        case .failedBackgroundRun(let presentation):
            return BackgroundRunWorkspace(presentation: presentation)
        case .idle, .openingPreviousResult:
            return nil
        }
    }
    var isRunBackgroundable: Bool {
        if case .running(let session) = activeTask, case .executing = session.phase { return true }
        return false
    }
    var isTrainingInFlight: Bool {
        if case .running(let session) = activeTask, case .executing(_, let isTraining) = session.phase {
            return isTraining
        }
        return false
    }
    var projectOpenFlight: ProjectOpenFlight?
    @Published var actionFailure: ActionFailurePresentation?
    @Published var reportProjectURL: URL?

    @Published private(set) var trainingPreviewState: TrainingPreviewState = .idle
    var trainingPreviewURL: URL? {
        if case .active(let url, _, _) = trainingPreviewState { return url }
        return nil
    }
    var trainingPreviewPublication: Int {
        if case .active(_, let publication, _) = trainingPreviewState { return publication }
        return 0
    }
    var trainingPreviewSceneBounds: SplatSceneBounds? {
        if case .active(_, _, let bounds) = trainingPreviewState { return bounds }
        return nil
    }
    var isTrainingPreviewMemoryRefused: Bool {
        switch trainingPreviewState {
        case .disabled: true
        case .paused(let reasons): reasons.contains(.pressure)
        case .idle, .active: false
        }
    }
    let memoryPressureProbe: @Sendable () -> MemoryPressureState
    let availableMemoryProbe: @Sendable () -> UInt64?
    private let usesCombinedResourceProbe: Bool
    var trainingPreviewMemoryWatch: AnyCancellable?
    var wakeObservation: AnyCancellable?
    @Published var isTrainingPreviewShown = AppModel.storedTrainingPreviewPreference()
    lazy var liveRun = LiveRunStore.observing(self)

    enum RunOrigin {
        case fresh, resume, retrain
    }

    var currentRunOrigin: RunOrigin {
        switch activeTask {
        case .running(let session): session.origin
        case .openingPreviousResult: .resume
        case .idle, .failedBackgroundRun:
            if case .failed(let failure) = runActivity { failure.origin } else { .fresh }
        }
    }

    @Published var requestedRunOptions = RequestedRunOptions()
    var defaultDetailProfile = DetailProfile.balanced
    @Published var defaultResourcePolicy = ResourcePolicy.automatic
    @Published var stagedInput: StagedCaptureInput = .empty {
        didSet { stagedInputRevision &+= 1 }
    }
    var pendingVideoURLs: [URL] {
        if case .media(_, let videos, _, _) = stagedInput { return videos }
        return []
    }
    var pendingVideoTrims: [URL: VideoTrimRange] {
        if case .media(_, _, let trims, _) = stagedInput { return trims }
        return [:]
    }
    var pendingPhotoURLs: [URL] {
        if case .media(let photos, _, _, _) = stagedInput { return photos }
        return []
    }
    @Published var draftID = UUID()
    let captureWall = CaptureWallStore()
    let captureUndoManager = UndoManager()
    var pendingDataset: PendingDataset? {
        if case .dataset(let dataset) = stagedInput { return dataset }
        return nil
    }
    var stagedInputRevision = 0
    var inputSpecCache: (revision: Int, spec: InputSpec?)?
    var stagedInputIdentities: [URL: SelectedInputIdentity] {
        if case .media(_, _, _, let identities) = stagedInput { return identities }
        return [:]
    }
    var isScanningInputs: Bool { !inputScansInFlight.isEmpty }
    @Published var inputScansInFlight: [Int: InputScan] = [:]
    // cancelled scans whose readers have not returned yet; they hold their claims but block nothing
    var supersededInputScans: [Int: InputScan] = [:]
    var inputScanGeneration = 0
    var stagedCaptureWallEditingCache: CaptureWallEditing?
    @Published var draftTitle: String? = nil
    @Published var inputImporter = InputImporterState()
    @Published var pendingProjectTitle: String? = nil
    @Published var runPhotosFolderName: String? = nil
    @Published var projectSummaries: [ProjectSummary] = [] {
        didSet {
            projectSummariesGeneration &+= 1
            updateSwitchableProjects()
        }
    }
    var projectSummariesGeneration = 0
    private(set) var projectTitlesByID: [URL: String] = [:]
    private(set) var projectTitlesByPlainPath: [String: String] = [:]
    var libraryScanState: LibraryScanState = .neverScanned
    var lastLibraryScanAt: Date? {
        switch libraryScanState {
        case .neverScanned: nil
        case .scanning(_, _, let last): last
        case .loaded(let date): date
        }
    }
    @Published var recentExternalProjects: [ProjectSummary] = [] { didSet { updateSwitchableProjects() } }
    private(set) var switchableProjects: [ProjectSummary] = []

    private func updateSwitchableProjects() {
        projectTitlesByID = Dictionary(
            projectSummaries.map { ($0.selectionID, $0.title) },
            uniquingKeysWith: { first, _ in first }
        )
        projectTitlesByPlainPath = Dictionary(
            projectSummaries.map { (ProjectSummary.plainPath($0.url), $0.title) },
            uniquingKeysWith: { first, _ in first }
        )
        var projects = projectSummaries
        if !recentExternalProjects.isEmpty {
            var seen = Set(projects.map(\.reference.folder))
            projects += recentExternalProjects.filter { seen.insert($0.reference.folder).inserted }
            // Distinguish copies even when the other one is outside the menu.
            ProjectListPresentation.distinguishTitles(in: &projects)
        }
        switchableProjects = ProjectListSort.lastActivityNewest.apply(to: projects)
    }

    @Published var selectionWarning: String? = nil
    @Published var splatOpenRequests: [URL] = []
    @Published var shareState: ShareState = .idle
    @Published var shareStatus: ShareStatus? = nil
    var shareStatusMessage: String? { shareStatus?.message }
    var shareStatusIsError: Bool { shareStatus?.isError ?? false }
    var isShareSheetActive: Bool {
        if case .presenting = shareState { return true }
        return false
    }
    var isPreparingShare: Bool {
        if case .preparing = shareState { return true }
        return false
    }
    var shareVideoProgress: Double? {
        if case .preparing(_, _, let progress) = shareState { return progress }
        return nil
    }
    var activeShareSession: ShareSession? {
        if case .presenting(let session, _) = shareState { return session }
        return nil
    }
    var preparedShareItem: PreparedShareItem? {
        if case .presenting(_, let item) = shareState { return item }
        return nil
    }
    var sharePreparationToken: UUID? {
        if case .preparing(let token, _, _) = shareState { return token }
        return nil
    }
    var sharePreparationTask: Task<Void, Never>? {
        if case .preparing(_, let task, _) = shareState { return task }
        return nil
    }
    var latestShareOperationID: UUID? {
        if case .inFlight(let id, _) = shareStatus { return id }
        return nil
    }

    var inputAccess = SecurityScopedAccess()

    let toolchainManager: ToolchainManaging
    let hardwareProfile: HardwareProfile
    let pipelineRunnerFactory: (URL, PipelineRunner.PipelineConfig) -> PipelineRunning
    let powerAssertion: PowerAssertionManaging
    let finishedOutputValidator: FinishedOutputValidator
    let publishedResultResolver: PublishedResultResolverOperation
    let publishedResultPreserver: PublishedResultPreservationOperation
    let videoInputPreflight: VideoInputPreflight
    let datasetInputPreflight: DatasetInputPreflightOperation
    let projectBaseURL: URL?
    let projectTrashHandler: (URL) throws -> Void
    let projectMetadataLoader: ProjectMetadataLoader
    let projectMetadataDescriptorLoader: ProjectMetadataDescriptorLoader
    let projectMetadataUpdater: ProjectMetadataUpdater
    let projectRunLeaseOwnerAcquirer: ProjectRunLeaseOwnerAcquirer
    let resultViewerTimingReceiptUpdater: ResultViewerTimingReceiptUpdater
    let resultViewerTimingPairOperations: PublishedResultPairOperations
    var currentTask: Task<Void, Never>? {
        switch activeTask {
        case .openingPreviousResult(_, let task, _): task
        case .running(let session): session.task
        case .idle, .failedBackgroundRun: nil
        }
    }
    var currentTaskToken: UUID? {
        switch activeTask {
        case .openingPreviousResult(let token, _, _): token
        case .running(let session): session.token
        case .idle, .failedBackgroundRun: nil
        }
    }
    var pendingRunProjectURL: URL? {
        switch activeTask {
        case .openingPreviousResult(_, _, let url):
            return url
        case .running(let session):
            if case .preflight(let url) = session.phase { return url }
            return nil
        case .idle, .failedBackgroundRun:
            return nil
        }
    }
    var resultViewerTiming: ResultViewerTimingState = .idle
    var deferredProjectMutationTask: Task<Void, Never>?
    var lastProgressLogAt: Date = .distantPast
    var lastProgressLogStage: PipelineStage? = nil
    var lastTrainingImagesBucket: Int = -1
    var lastTrainingSparseBucket: Int = -1
    var lastTrainingStepsBucket: Int = -1
    var lastStageLogAt: Date = .distantPast
    var lastStageLogMessage: String = ""
    var lastStageLogStage: PipelineStage? = nil
    var lastToolchainMilestoneMessage: String = ""
    var toolchainDownloadBucketByLabel: [String: Int] = [:]
    let trainingStepLogInterval = 120
    var projectSummaryRefreshTask: Task<Void, Never>? {
        if case .scanning(_, let task, _) = libraryScanState { return task }
        return nil
    }
    var externalProjectRefreshTask: Task<Void, Never>?
    var confirmedExportTickets: Set<UUID> = []
    var resumeDeferredQuit: (() -> Void)?
    var pendingExit: PendingExit = .none
    var exitIntent: ExitIntent {
        switch pendingExit {
        case .none: .none
        case .quit: .quit
        case .closeWindow: .closeWindow
        }
    }
    var pendingCloseWindow: NSWindow? {
        if case .closeWindow(let box, _, _) = pendingExit { return box.window }
        return nil
    }
    var allowNextWindowClose: Bool {
        if case .closeWindow(_, let armed, _) = pendingExit { return armed }
        return false
    }
    var exitDecisionOverride: (() -> ExitDecision)?
    var replyToTerminationRequest: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    var inFlightShareSessions: [UUID: ShareSession] = [:]
    static let forcedExitTimeoutNanoseconds: UInt64 = 25_000_000_000

    enum StopAction { case keepProject, deleteProject }

    struct StopFailurePresentation: Equatable {
        let title: String
        let detail: String
    }

    struct ActionFailurePresentation: Equatable {
        let title: String
        let message: String
    }

    enum NotesSaveState: Equatable {
        case idle, saving, saved, failed(String)
    }

    struct ExitConfirmationPresentation: Equatable {
        let title: String
        var message: String?
        let primaryActionTitle: String
        let destructiveActionTitle: String?
    }

    enum ExitIntent { case none, quit, closeWindow }
    enum ExitDecision { case save, delete, cancel }

    var isStopping: Bool { stopAction != nil }
    var hasActiveWork: Bool {
        switch activeTask {
        case .openingPreviousResult, .running: true
        case .idle, .failedBackgroundRun: deferredProjectMutationTask != nil
        }
    }
    var displayedOutputURL: URL? { outputPlyURL }
    var displayedOutputPlyInfo: OutputPlyInfo? { currentOutputPlyInfo }
    var displayedOutputSceneBounds: SplatSceneBounds? { displayedPublishedResult?.outputEvidence.sceneBounds }

    var displayedPublishedResult: ValidatedPublishedResult? {
        switch resolvedPublishedResult {
        case .current(.receiptBound(let current)): current.publishedResult
        case .previous(let previous): previous.publishedResult
        case .current(.legacy), .unavailable, nil: nil
        }
    }

    var displayedResultSnapshot: ProjectArtifactSnapshot? {
        switch resolvedPublishedResult {
        case .current(.receiptBound(let current)): current.snapshot
        case .current(.legacy(let legacy)): legacy.snapshot
        case .previous, .unavailable, nil: nil
        }
    }

    var displayedResultPresentation: PublishedResultPresentation? {
        switch resolvedPublishedResult {
        case .current(.receiptBound(let current)): current.presentation
        case .previous(let previous): previous.presentation
        case .current(.legacy), .unavailable, nil: nil
        }
    }

    var displayedResultLiveProject: PublishedResultLiveProject? {
        switch resolvedPublishedResult {
        case .current(.receiptBound(let current)): current.liveProject
        case .current(.legacy(let legacy)): legacy.liveProject
        case .previous(let previous): previous.liveProject
        case .unavailable, nil: nil
        }
    }

    var isShowingPreviousResult: Bool {
        if case .previous = resolvedPublishedResult { return true }
        return false
    }

    var displayedPublicationID: UUID? { displayedPublishedResult?.receipt.publicationID }

    var hasResolvedViewerPresentation: Bool {
        switch resolvedPublishedResult {
        case .current, .previous: true
        case .unavailable, nil: false
        }
    }

    var isTrainingStageActive: Bool { stage == .trainSplat }
    var isTrainingPreviewVisible: Bool { isTrainingPreviewAvailable && isTrainingPreviewShown }
    var isTrainingPreviewAvailable: Bool {
        isTrainingStageActive && trainingPreviewURL != nil && trainingPreviewSceneBounds != nil && lastError == nil
    }

    nonisolated static let trainingPreviewPreferenceKey = "EasySplatTrainingPreviewShown"

    nonisolated static func storedTrainingPreviewPreference() -> Bool {
        UserDefaults.standard.object(forKey: trainingPreviewPreferenceKey) as? Bool ?? true
    }

    func setTrainingPreviewShown(_ shown: Bool) {
        isTrainingPreviewShown = shown
        UserDefaults.standard.set(shown, forKey: Self.trainingPreviewPreferenceKey)
    }

    func clearTrainingPreview() {
        stopTrainingPreviewMemoryWatch()
        trainingPreviewState = .idle
    }

    @discardableResult
    func acceptTrainingPreviewUnderCurrentMemoryPressure() -> Bool {
        switch trainingPreviewState {
        case .disabled, .paused:
            return false
        case .idle, .active:
            break
        }
        if SystemConditions.shared.isConstrained {
            pauseTrainingPreviewForConditions()
            return false
        }
        guard isTrainingPreviewAffordable() else {
            releaseTrainingPreview(reason: "memory pressure", pausesForPressure: true)
            return false
        }
        return true
    }

    func isTrainingPreviewAffordable() -> Bool {
        if usesCombinedResourceProbe {
            let observation = try? LiveTrainingResourceObserver().observe()
            let pressure = observation?.memoryPressure ?? .unknown
            return TrainingPreviewAdmissionPolicy.permitsResidentPreview(
                memoryPressure: pressure,
                availableHostMemoryBytes: pressure == .warning ? observation?.availableHostMemoryBytes : nil
            )
        }
        let pressure = memoryPressureProbe()
        return TrainingPreviewAdmissionPolicy.permitsResidentPreview(
            memoryPressure: pressure,
            availableHostMemoryBytes: pressure == .warning ? availableMemoryProbe() : nil
        )
    }

    func releaseTrainingPreview(reason: String, pausesForPressure: Bool = false) {
        if pausesForPressure {
            switch trainingPreviewState {
            case .disabled:
                return
            case .paused(var reasons):
                guard !reasons.contains(.pressure) else { return }
                reasons.insert(.pressure)
                trainingPreviewState = .paused(reasons: reasons)
            case .idle, .active:
                trainingPreviewState = .paused(reasons: .pressure)
            }
        } else {
            if case .disabled = trainingPreviewState { return }
            trainingPreviewState = .disabled(reason: reason)
        }
        appendLogLine("[Training] Live preview paused (\(reason)).")
    }

    private func pauseTrainingPreviewForConditions() {
        switch trainingPreviewState {
        case .disabled:
            return
        case .paused(var reasons):
            guard !reasons.contains(.conditions) else { return }
            reasons.insert(.conditions)
            trainingPreviewState = .paused(reasons: reasons)
        case .idle, .active:
            trainingPreviewState = .paused(reasons: .conditions)
        }
        appendLogLine("[Training] Live preview paused (low power or heat).")
    }

    func startTrainingPreviewMemoryWatch() {
        stopTrainingPreviewMemoryWatch()
        let conditions = SystemConditions.shared
        // @Published sends before the value lands; hop a turn so the check reads the new state
        trainingPreviewMemoryWatch = conditions.$memoryPressure
            .combineLatest(conditions.$isConstrained)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.trainingPreviewMemoryPressureChanged() }
    }

    func trainingPreviewMemoryPressureChanged() {
        if SystemConditions.shared.isConstrained {
            pauseTrainingPreviewForConditions()
            return
        }
        let wasPausedForConditions: Bool
        if case .paused(var reasons) = trainingPreviewState, reasons.contains(.conditions) {
            wasPausedForConditions = true
            reasons.remove(.conditions)
            trainingPreviewState = reasons.isEmpty ? .idle : .paused(reasons: reasons)
        } else {
            wasPausedForConditions = false
        }
        if isTrainingPreviewAffordable() {
            switch trainingPreviewState {
            case .paused(let reasons) where reasons.contains(.pressure):
                trainingPreviewState = .idle
                appendLogLine("[Training] Live preview resumed.")
            case .idle where wasPausedForConditions:
                appendLogLine("[Training] Live preview resumed.")
            case .idle, .active, .paused, .disabled:
                return
            }
        } else {
            releaseTrainingPreview(reason: "memory pressure", pausesForPressure: true)
        }
    }

    func setTrainingPreview(url: URL, publication: Int, bounds: SplatSceneBounds) {
        trainingPreviewState = .active(url: url, publication: publication, bounds: bounds)
    }

    func stopTrainingPreviewMemoryWatch() {
        trainingPreviewMemoryWatch?.cancel()
        trainingPreviewMemoryWatch = nil
    }

    // the run clocks are wall time; a lid-closed sleep must not read as a stalled run
    func runDidWake() {
        guard isRunActive else { return }
        let slept = SystemConditions.shared.lastSleepDuration
        if slept > 0 {
            stageStartedAt = stageStartedAt?.addingTimeInterval(slept)
            phaseStartedAt = phaseStartedAt?.addingTimeInterval(slept)
            runSubstepStartedAt = runSubstepStartedAt?.addingTimeInterval(slept)
        }
        lastPipelineEventAt = Date()
    }

    func stopFailurePresentation(for action: StopAction) -> StopFailurePresentation {
        if runWorkspaceProjectURL == nil {
            return StopFailurePresentation(title: "Couldn’t stop setup", detail: "Couldn’t stop safely. Try again.")
        }
        if action == .deleteProject {
            return StopFailurePresentation(title: "Couldn’t move project to Trash", detail: "The project stayed in place. Try again.")
        }
        if isTrainingStageActive {
            return StopFailurePresentation(title: "Couldn’t save the project", detail: "The training checkpoint wasn’t saved. Try again.")
        }
        return StopFailurePresentation(title: "Couldn’t save the project", detail: "The project wasn’t saved. Try again.")
    }

    var errorDetailsText: String? {
        var parts: [String] = []
        if let statusDetail, !statusDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(statusDetail) }
        if let errorDetails, !errorDetails.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(errorDetails) }
        if !errorLogLines.isEmpty { parts.append("Error Logs:\n" + errorLogLines.joined(separator: "\n")) }
        if !logLines.isEmpty { parts.append("Logs:\n" + logLines.joined(separator: "\n")) }
        let combined = parts.joined(separator: "\n\n")
        return combined.isEmpty ? nil : combined
    }

    init(
        toolchainManager: ToolchainManaging = AppModel.makeDefaultToolchainManager(),
        projectBaseURL: URL? = nil,
        hardwareProfile: HardwareProfile? = nil,
        videoInputPreflight: VideoInputPreflight = VideoInputPreflight(),
        datasetInputPreflight: DatasetInputPreflightOperation = .live,
        pipelineRunnerFactory: @escaping (URL, PipelineRunner.PipelineConfig) -> PipelineRunning = {
            PipelineRunner(projectURL: $0, config: $1)
        },
        powerAssertion: PowerAssertionManaging = SystemPowerAssertion(),
        projectTrashHandler: @escaping (URL) throws -> Void = AppModel.trashProject,
        projectMetadataLoader: @escaping ProjectMetadataLoader = { try ProjectMetadataStore.load(from: $0) },
        projectMetadataDescriptorLoader: @escaping ProjectMetadataDescriptorLoader = {
            try ProjectMetadataStore.load(fromProjectRootDescriptor: $0)
        },
        projectMetadataUpdater: @escaping ProjectMetadataUpdater = { descriptor, mutation in
            try ProjectMetadataStore.update(atProjectRootDescriptor: descriptor, mutation)
        },
        projectRunLeaseOwnerAcquirer: @escaping ProjectRunLeaseOwnerAcquirer = {
            try ProjectRunLeaseOwner.acquire(projectURL: $0)
        },
        resultViewerTimingReceiptUpdater: @escaping ResultViewerTimingReceiptUpdater = {
            seconds, expectedPublicationID, expectedGeneration, projectPaths, descriptor, operations, shouldCancel in
            try PublishedResultPairStore.recordFirstViewerReadyTiming(
                seconds,
                expectedPublicationID: expectedPublicationID,
                expectedGeneration: expectedGeneration,
                projectPaths: projectPaths,
                projectRootDescriptor: descriptor,
                operations: operations,
                shouldCancel: shouldCancel
            )
        },
        resultViewerTimingPairOperations: PublishedResultPairOperations = .system(),
        publishedResultResolver: @escaping PublishedResultResolverOperation = {
            try PublishedResultResolver.resolve(projectURL: $0)
        },
        publishedResultPreserver: @escaping PublishedResultPreservationOperation = {
            try PublishedResultResolver.preserveCurrentResultForRetraining(projectURL: $0)
        },
        finishedOutputValidator: @escaping FinishedOutputValidator = {
            AppModel.readyOutputURLOnDisk(projectURL: $0, validationDepth: .full)
        },
        memoryPressureProbe: (@Sendable () -> MemoryPressureState)? = nil,
        availableMemoryProbe: (@Sendable () -> UInt64?)? = nil
    ) {
        self.usesCombinedResourceProbe = memoryPressureProbe == nil && availableMemoryProbe == nil
        self.memoryPressureProbe = memoryPressureProbe ?? {
            (try? LiveTrainingResourceObserver().observe())?.memoryPressure ?? .unknown
        }
        self.availableMemoryProbe = availableMemoryProbe ?? {
            (try? LiveTrainingResourceObserver().observe())?.availableHostMemoryBytes
        }
        self.toolchainManager = toolchainManager
        self.projectBaseURL = projectBaseURL
        self.hardwareProfile = hardwareProfile ?? .detect()
        self.finishedOutputValidator = finishedOutputValidator
        self.publishedResultResolver = publishedResultResolver
        self.publishedResultPreserver = publishedResultPreserver
        self.videoInputPreflight = videoInputPreflight
        self.datasetInputPreflight = datasetInputPreflight
        self.projectTrashHandler = projectTrashHandler
        self.projectMetadataLoader = projectMetadataLoader
        self.projectMetadataDescriptorLoader = projectMetadataDescriptorLoader
        self.projectMetadataUpdater = projectMetadataUpdater
        self.projectRunLeaseOwnerAcquirer = projectRunLeaseOwnerAcquirer
        self.resultViewerTimingReceiptUpdater = resultViewerTimingReceiptUpdater
        self.resultViewerTimingPairOperations = resultViewerTimingPairOperations
        self.pipelineRunnerFactory = pipelineRunnerFactory
        self.powerAssertion = powerAssertion
        if self.hardwareProfile.memoryGB <= 8.5 {
            defaultDetailProfile = .fast
            requestedRunOptions.detailProfile = .fast
            requestedRunOptions.resourcePolicy = .conserveMemory
            defaultResourcePolicy = .conserveMemory
        }
        wakeObservation = SystemConditions.shared.$wakeCount
            .dropFirst()
            .sink { [weak self] _ in self?.runDidWake() }
        if projectBaseURL != nil { refreshProjectSummaries() }
    }

    static func makeDefaultToolchainManager(
        developmentOverrides: DevelopmentOverrides = AppConfig.currentDevelopmentOverrides,
        factory: (URL?) -> ToolchainManaging = {
            ToolchainManager(locator: BundledToolchainLocator(developmentOverrideRoot: $0))
        }
    ) -> ToolchainManaging {
        factory(developmentOverrides.localToolchainRoot)
    }

    nonisolated static let isHostedByXCTest = NSClassFromString("XCTestCase") != nil

    nonisolated static let unitTestProjectLibraryURL: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "EasySplat Projects-\(ProcessInfo.processInfo.processIdentifier)",
            isDirectory: true
        )
        FileHandle.standardError.write(Data(
            "AppModel has no injected projects directory; tests must inject one. Using \(url.path)\n".utf8
        ))
        return url
    }()

    nonisolated static func trashProject(at url: URL) throws {
        // hard safety rail, never let a broken test trash ~/Documents
        if isHostedByXCTest, !isInsideTemporaryDirectory(url) {
            throw CocoaError(.fileWriteNoPermission, userInfo: [
                NSFilePathErrorKey: url.path,
                NSLocalizedDescriptionKey: "Tests may only trash items inside the temporary directory.",
            ])
        }
        var resultingURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
    }

    nonisolated static func isInsideTemporaryDirectory(_ url: URL) -> Bool {
        let root = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return candidate.count > root.count && Array(candidate.prefix(root.count)) == root
    }
}

extension AppModel.RunActivityState {
    var stage: PipelineStage? {
        switch self {
        case .stage(let stage, _, _): stage
        case .verifyingResult(let previousStage, _): previousStage
        case .stopping(_, let stage): stage
        case .failed(let failure): failure.stage
        case .idle, .openingPreviousResult, .preflight: nil
        }
    }

    var substep: RunSubstep? {
        switch self {
        case .stage(_, let substep, _): substep
        case .verifyingResult: RunSubstep(kind: .verifyingSplat)
        case .idle, .openingPreviousResult, .preflight, .stopping, .failed: nil
        }
    }

    var progress: Double? {
        switch self {
        case .preflight(_, let progress), .stage(_, _, let progress): progress
        case .idle, .openingPreviousResult, .verifyingResult, .stopping, .failed: nil
        }
    }

    var statusTitle: String {
        switch self {
        case .idle(let title): title
        case .openingPreviousResult: "Opening previous result"
        case .preflight(let step, _): step.displayTitle
        case .stage(let stage, _, _): stage.displayName
        case .verifyingResult(_, let previousTitle): previousTitle
        case .stopping(let title, _): title
        case .failed(let failure): failure.titleOverride ?? failure.message
        }
    }
}

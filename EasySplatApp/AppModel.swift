import EasySplatCore
import Foundation
import SwiftUI

enum RunValidationRecovery: Equatable, Sendable {
    case restartIncompatibleTraining
    case useUnordered
    case useFast
    case useFastForMemory
    case useBalanced
    case useAutomaticPhotoSelection
    case useMoreTrainingMemory(Int64)

    func apply(to options: inout RequestedRunOptions) {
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
        case .restartIncompatibleTraining, .useMoreTrainingMemory:
            break
        }
    }
}

enum PreviousResultAttemptOutcome: Equatable, Sendable {
    case failed
    case interrupted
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

    @Published var viewState: ViewState = .home {
        didSet {
            guard workspaceSwapDepth == 0, WorkspaceRouter.showsProject(viewState) else { return }
            presentStage()
        }
    }
    @Published var workspaceRoute: WorkspaceRoute = .stage
    @Published var gallerySelection: URL?
    @Published var launchRouteState: LaunchRouteState = .undecided
    var workspaceSwapDepth = 0
    @Published var stage: PipelineStage? = nil
    @Published var progress: Double? = nil
    @Published var statusTitle: String = "Ready to start"
    @Published var statusDetail: String? = nil
    @Published var stageStartedAt: Date? = nil
    @Published var phaseStartedAt: Date? = nil
    @Published var runSubstep: RunSubstep? = nil {
        didSet {
            guard oldValue?.kind != runSubstep?.kind else { return }
            runSubstepStartedAt = runSubstep == nil ? nil : Date()
        }
    }
    var runSubstepStartedAt: Date?
    var trainingTimeEstimate = TrainingTimeEstimate()
    @Published var lastPipelineEventAt: Date? = nil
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
    @Published var lastError: String? = nil
    @Published var errorDetails: String? = nil
    @Published var validationRecovery: RunValidationRecovery? = nil
    @Published var failureRetryAllowed = true
    @Published var outputPlyURL: URL? = nil
    @Published var currentStageTimings: [StageTimingRecord] = []
    @Published var currentCreateToViewerReadySeconds: TimeInterval? = nil
    @Published var currentOutputPlyInfo: OutputPlyInfo? = nil
    @Published var currentRunOptions: RequestedRunOptions? = nil
    @Published var currentInput: InputSpec? = nil
    @Published var currentProjectNotes: String = ""
    @Published var currentViewerPreferences = ViewerPreferences()
    @Published var resolvedPublishedResult: ResolvedPublishedResult? = nil
    @Published var hasValidatedPreviousResult = false
    @Published var previousResultAttemptOutcome: PreviousResultAttemptOutcome?
    @Published var notesSaveState: NotesSaveState = .idle
    @Published var currentProjectURL: URL? = nil
    @Published var stopAction: StopAction? = nil
    @Published var isRunActive = false
    @Published var backgroundRun: BackgroundRunWorkspace?
    @Published var isRunBackgroundable = false
    var projectViewingTask: Task<Void, Never>?
    var projectViewingToken: UUID?
    @Published var actionFailure: ActionFailurePresentation?
    @Published var reportProjectURL: URL?

    @Published var trainingPreviewURL: URL? = nil
    @Published var trainingPreviewPublication: Int = 0
    @Published var trainingPreviewSceneBounds: SplatSceneBounds? = nil
    @Published private(set) var isTrainingPreviewMemoryRefused = false
    let memoryPressureProbe: @Sendable () -> MemoryPressureState
    let availableMemoryProbe: @Sendable () -> UInt64?
    var trainingPreviewMemoryWatch: (any DispatchSourceMemoryPressure)?
    var isTrainingPreviewPausedForPressure = false
    @Published var isTrainingPreviewShown = AppModel.storedTrainingPreviewPreference()
    lazy var liveRun = LiveRunStore.observing(self)

    enum RunOrigin {
        case fresh, resume, retrain
    }

    var currentRunOrigin: RunOrigin = .fresh

    @Published var requestedRunOptions = RequestedRunOptions()
    var defaultDetailProfile = DetailProfile.balanced
    @Published var defaultResourcePolicy = ResourcePolicy.automatic
    @Published var pendingVideoURLs: [URL] = [] {
        didSet {
            let staged = Set(pendingVideoURLs)
            if pendingVideoTrims.keys.contains(where: { !staged.contains($0) }) {
                pendingVideoTrims = pendingVideoTrims.filter { staged.contains($0.key) }
            }
        }
    }
    @Published var pendingVideoTrims: [URL: VideoTrimRange] = [:]
    @Published var pendingPhotoURLs: [URL] = []
    @Published var draftID = UUID()
    let captureWall = CaptureWallStore()
    weak var captureUndoManager: UndoManager?
    @Published var pendingDataset: PendingDataset? = nil
    @Published var draftTitle: String? = nil
    @Published var inputImporter = InputImporterState()
    @Published var pendingProjectTitle: String? = nil
    @Published var runPhotosFolderName: String? = nil
    @Published var projectSummaries: [ProjectSummary] = []
    @Published var selectionWarning: String? = nil
    @Published var splatOpenRequests: [URL] = []
    @Published var shareStatusMessage: String? = nil
    @Published var shareStatusIsError: Bool = false
    @Published var isShareSheetActive: Bool = false
    @Published var isPreparingShare: Bool = false
    @Published var shareVideoProgress: Double? = nil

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
    var currentTask: Task<Void, Never>?
    var currentTaskToken: UUID?
    var pendingRunProjectURL: URL?
    var pendingResultViewerTiming: PendingResultViewerTiming?
    var resultViewerTimingTask: Task<Void, Never>?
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
    var notesSaveTask: Task<Void, Never>?
    var projectSummaryRefreshTask: Task<Void, Never>?
    var pendingNotesSave: (url: URL, text: String)?
    var confirmedExportTickets: Set<UUID> = []
    var resumeQuitAfterConfirmedExports: (() -> Void)?
    var exitIntent: ExitIntent = .none
    weak var pendingCloseWindow: NSWindow?
    var allowNextWindowClose = false
    var exitDecisionOverride: (() -> ExitDecision)?
    var replyToTerminationRequest: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    var forcedExitTask: Task<Void, Never>?
    var activeShareSession: ShareSession?
    var inFlightShareSessions: [UUID: ShareSession] = [:]
    var latestShareOperationID: UUID?
    var preparedShareItem: PreparedShareItem?
    var sharePreparationToken: UUID?
    var sharePreparationTask: Task<Void, Never>?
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
    var hasActiveWork: Bool { isRunActive || deferredProjectMutationTask != nil }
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
        trainingPreviewURL = nil
        trainingPreviewPublication = 0
        trainingPreviewSceneBounds = nil
        isTrainingPreviewMemoryRefused = false
        isTrainingPreviewPausedForPressure = false
    }

    @discardableResult
    func acceptTrainingPreviewUnderCurrentMemoryPressure() -> Bool {
        guard !isTrainingPreviewMemoryRefused else { return false }
        guard isTrainingPreviewAffordable() else {
            releaseTrainingPreview(reason: "memory pressure", pausesForPressure: true)
            return false
        }
        return true
    }

    func isTrainingPreviewAffordable() -> Bool {
        let pressure = memoryPressureProbe()
        return TrainingPreviewAdmissionPolicy.permitsResidentPreview(
            memoryPressure: pressure,
            availableHostMemoryBytes: pressure == .warning ? availableMemoryProbe() : nil
        )
    }

    func releaseTrainingPreview(reason: String, pausesForPressure: Bool = false) {
        guard trainingPreviewURL != nil || !isTrainingPreviewMemoryRefused else { return }
        isTrainingPreviewPausedForPressure = pausesForPressure
            && (isTrainingPreviewPausedForPressure || !isTrainingPreviewMemoryRefused)
        isTrainingPreviewMemoryRefused = true
        trainingPreviewURL = nil
        trainingPreviewSceneBounds = nil
        appendLogLine("[Training] Live preview paused (\(reason)).")
    }

    func startTrainingPreviewMemoryWatch() {
        stopTrainingPreviewMemoryWatch()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.trainingPreviewMemoryPressureChanged() }
        }
        source.resume()
        trainingPreviewMemoryWatch = source
    }

    func trainingPreviewMemoryPressureChanged() {
        if isTrainingPreviewAffordable() {
            guard isTrainingPreviewPausedForPressure else { return }
            isTrainingPreviewPausedForPressure = false
            isTrainingPreviewMemoryRefused = false
            appendLogLine("[Training] Live preview resumed.")
        } else {
            releaseTrainingPreview(reason: "memory pressure", pausesForPressure: true)
        }
    }

    func stopTrainingPreviewMemoryWatch() {
        trainingPreviewMemoryWatch?.cancel()
        trainingPreviewMemoryWatch = nil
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
        memoryPressureProbe: @escaping @Sendable () -> MemoryPressureState = {
            (try? LiveTrainingResourceObserver().observe())?.memoryPressure ?? .unknown
        },
        availableMemoryProbe: @escaping @Sendable () -> UInt64? = {
            (try? LiveTrainingResourceObserver().observe())?.availableHostMemoryBytes
        }
    ) {
        self.memoryPressureProbe = memoryPressureProbe
        self.availableMemoryProbe = availableMemoryProbe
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

import EasySplatCore
import SwiftUI

struct ConsoleRunFacts: Equatable {
    struct Registration: Equatable {
        var registered: Int
        var total: Int
    }

    struct Step: Equatable {
        var iteration: Int
        var limit: Int
    }

    var registration: Registration?
    var pointCount: Int?
    var splatCount: Int?
    var step: Step?
    var loss: Double?

    var isEmpty: Bool {
        registration == nil && pointCount == nil && splatCount == nil && step == nil
    }

    static func make(phase: ProcessingPhase?, state: LiveRunState) -> ConsoleRunFacts {
        var facts = ConsoleRunFacts()
        guard !state.isHalted, let phase else { return facts }
        switch phase {
        case .prepare:
            break
        case .reconstruct:
            facts.addSolve(state)
        case .train, .finish:
            if let training = state.latestTraining {
                facts.splatCount = training.gaussianCount
                facts.step = Step(iteration: training.iteration, limit: training.iterationLimit)
                facts.loss = training.loss
            } else if let scene = state.canonicalScene {
                if state.totalImageCount >= scene.cameras.count, state.totalImageCount > 0 {
                    facts.registration = Registration(registered: scene.cameras.count, total: state.totalImageCount)
                }
                if scene.sourcePointCount > 0 { facts.pointCount = scene.sourcePointCount }
            } else {
                facts.addSolve(state)
            }
        }
        return facts
    }

    private mutating func addSolve(_ state: LiveRunState) {
        guard state.mappingAttempt > 0, state.totalImageCount > 0 else { return }
        registration = Registration(registered: state.registeredImageCount, total: state.totalImageCount)
        pointCount = (state.canonicalScene ?? state.rawSnapshot?.scene)
            .map(\.sourcePointCount)
            .flatMap { $0 > 0 ? $0 : nil }
    }

    var fields: [String] {
        var parts: [String] = []
        if let step {
            parts.append("Step \(step.iteration.formatted()) of \(step.limit.formatted())")
        }
        if let splatCount { parts.append("\(splatCount.formatted()) splats") }
        if let loss, loss.isFinite { parts.append("loss \(loss.formatted(.number.precision(.significantDigits(1...3))))") }
        if let registration {
            parts.append("\(registration.registered.formatted()) of \(registration.total.formatted()) photos placed")
        }
        if let pointCount { parts.append("\(pointCount.formatted()) points") }
        return parts
    }
}

struct ConsoleRunFactsBar: View {
    @ObservedObject var live: LiveRunStore
    let phase: ProcessingPhase?

    var body: some View {
        let fields = ConsoleRunFacts.make(phase: phase, state: live.state).fields
        if !fields.isEmpty {
            HStack(spacing: ConsoleMetrics.factSpacing) {
                ForEach(fields, id: \.self) { Text($0).fixedSize() }
            }
            .font(.system(size: Theme.FontSize.caption))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, ConsoleMetrics.horizontalInset)
            .padding(.vertical, ConsoleMetrics.factsVerticalInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .overlay(alignment: .top) { Divider() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(fields.joined(separator: ", "))
        }
    }
}

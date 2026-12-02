import Foundation
import Testing
@testable import DeskFuseCore

@Suite("Workflow optional output")
struct WorkflowOptionalOutputTests {
    private func definition(_ steps: [WorkflowStep]) -> WorkflowDefinition {
        WorkflowDefinition(
            id: UUID().uuidString.lowercased(),
            name: "t",
            inputType: .text,
            steps: steps
        )
    }

    @Test func workflowWithoutOutputStepIsValidAndReturnsResult() throws {
        let def = definition([WorkflowStep(kind: .textTrim)])
        try def.validate()
        let plan = try WorkflowExecutionPlan(definition: def)
        #expect(plan.output == .returnResult)
        let result = try WorkflowExecutor().execute(plan, input: .text("  hi  "))
        #expect(result.text == "hi")
        #expect(result.output == .returnResult)
    }

    @Test func copyAndPasteStillMapToConfiguredOutput() throws {
        let copy = try WorkflowExecutionPlan(
            definition: definition([WorkflowStep(kind: .textTrim), WorkflowStep(kind: .copy)])
        )
        #expect(copy.output == .copy)
        let paste = try WorkflowExecutionPlan(
            definition: definition([WorkflowStep(kind: .textTrim), WorkflowStep(kind: .paste)])
        )
        #expect(paste.output == .paste)
    }

    @Test func outputStepMustStillBeLastAndUnique() {
        #expect(throws: WorkflowError.self) {
            try definition([WorkflowStep(kind: .copy), WorkflowStep(kind: .textTrim)]).validate()
        }
        #expect(throws: WorkflowError.self) {
            try definition([WorkflowStep(kind: .copy), WorkflowStep(kind: .paste)]).validate()
        }
    }

    @Test func emptyWorkflowIsStillRejected() {
        #expect(throws: WorkflowError.self) {
            try definition([]).validate()
        }
    }
}

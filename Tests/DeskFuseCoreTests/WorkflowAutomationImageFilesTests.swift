import Foundation
import Testing
@testable import DeskFuseCore

@Suite("Workflow automation image files")
struct WorkflowAutomationImageFilesTests {
    private let imageFiles = WorkflowAutomationInput(
        contentType: .files, byteCount: 10, isImageOnly: true
    )
    private let otherFiles = WorkflowAutomationInput(contentType: .files, byteCount: 10)

    @Test func imageRuleAcceptsFinderCopiedImageFiles() {
        let rule = WorkflowAutomationConditions(contentTypes: [.image])
        #expect(rule.matches(input: imageFiles, frontmostBundleID: nil))
        #expect(!rule.matches(input: otherFiles, frontmostBundleID: nil))
    }

    @Test func fileRuleStillAcceptsEveryFileInput() {
        let rule = WorkflowAutomationConditions(contentTypes: [.files])
        #expect(rule.matches(input: imageFiles, frontmostBundleID: nil))
        #expect(rule.matches(input: otherFiles, frontmostBundleID: nil))
    }

    @Test func textRuleIgnoresImageFiles() {
        let rule = WorkflowAutomationConditions(contentTypes: [.text])
        #expect(!rule.matches(input: imageFiles, frontmostBundleID: nil))
    }

    @Test func detectsImageFilesAndRejectsOthers() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("img-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = dir.appendingPathComponent("a.PNG")
        let doc = dir.appendingPathComponent("b.pdf")
        let folder = dir.appendingPathComponent("c.png", isDirectory: true)
        try Data([0]).write(to: png)
        try Data([0]).write(to: doc)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(WorkflowAutomationInput.areAllImageFiles([png]))
        #expect(!WorkflowAutomationInput.areAllImageFiles([png, doc]))
        #expect(!WorkflowAutomationInput.areAllImageFiles([folder]))
        #expect(!WorkflowAutomationInput.areAllImageFiles([]))
    }

    @Test func oldPayloadWithoutImageFlagStillDecodes() throws {
        let json = #"{"contentType":"files","byteCount":3}"#.data(using: .utf8)!
        let value = try JSONDecoder().decode(WorkflowAutomationInput.self, from: json)
        #expect(value.isImageOnly == false)
    }
}

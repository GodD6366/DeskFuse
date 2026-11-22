import AppIntents
import Foundation

struct WorkflowEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "工作流")
    static let defaultQuery = WorkflowEntityQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)")
    }
}

struct WorkflowEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WorkflowEntity] {
        try await WorkflowIntentBridge.shared.workflowEntities(for: identifiers)
    }

    func suggestedEntities() async throws -> [WorkflowEntity] {
        try await WorkflowIntentBridge.shared.workflowEntities(for: nil)
    }
}

struct WorkflowRuleEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "自动规则")
    static let defaultQuery = WorkflowRuleEntityQuery()

    let id: String
    let name: String
    let actionCount: Int

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(actionCount) 个动作"
        )
    }
}

struct WorkflowRuleEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WorkflowRuleEntity] {
        try await WorkflowIntentBridge.shared.ruleEntities(for: identifiers)
    }

    func suggestedEntities() async throws -> [WorkflowRuleEntity] {
        try await WorkflowIntentBridge.shared.ruleEntities(for: nil)
    }
}

struct RunWorkflowIntent: AppIntent {
    static let title: LocalizedStringResource = "运行 DeskFuse 工作流"
    static let description = IntentDescription(
        "读取当前剪贴板，运行本机已启用的工作流并返回结果。默认只返回结果，不写入剪贴板、不粘贴；不接受脚本、路径或系统快捷指令 ID。"
    )
    static let openAppWhenRun = false

    @Parameter(title: "工作流")
    var workflow: WorkflowEntity

    @Parameter(
        title: "执行流程末尾输出",
        description: "开启后按工作流配置复制或粘贴；关闭时只返回结果。",
        default: false
    )
    var performOutput: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("运行 \(\.$workflow)") {
            \.$performOutput
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        let result = try await WorkflowIntentBridge.shared.runWorkflow(
            workflowID: workflow.id,
            performOutput: performOutput
        )
        return .result(
            value: result.files,
            dialog: IntentDialog(stringLiteral: result.message)
        )
    }
}

struct RunWorkflowRuleIntent: AppIntent {
    static let title: LocalizedStringResource = "运行 DeskFuse 自动规则"
    static let description = IntentDescription(
        "把当前剪贴板提交给本机已启用的手动自动规则，由现有自动规则授权、条件和串行执行槽处理。不会启动自动规则，也不会取消用户手动任务。"
    )
    static let openAppWhenRun = false

    @Parameter(title: "规则")
    var rule: WorkflowRuleEntity

    static var parameterSummary: some ParameterSummary {
        Summary("运行 \(\.$rule)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let message = try await WorkflowIntentBridge.shared.runRule(ruleID: rule.id)
        return .result(
            value: message,
            dialog: IntentDialog(stringLiteral: message)
        )
    }
}

struct DeskFuseWorkflowAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RunWorkflowIntent(),
            phrases: [
                "用 \(.applicationName) 运行工作流",
                "在 \(.applicationName) 里处理剪贴板",
            ],
            shortTitle: "运行工作流",
            systemImageName: "square.stack.3d.up"
        )
        AppShortcut(
            intent: RunWorkflowRuleIntent(),
            phrases: [
                "用 \(.applicationName) 运行自动规则",
            ],
            shortTitle: "运行自动规则",
            systemImageName: "bolt.horizontal.circle"
        )
    }
}

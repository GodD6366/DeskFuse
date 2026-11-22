import Darwin
import DeskFuseCore
import Foundation

private struct CLIError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

private struct ParsedArguments {
    let command: String
    let config: String?
    let plan: String?
    let output: String?
    let apply: Bool
    let json: Bool
    let v1Stopped: Bool
}

private struct RunSummary: Codable {
    let transactionID: MigrationTransactionID
    let backupRoot: URL
    let targetRoot: URL
    let publishedOutputs: [MigrationPublishedOutput]
    let issues: [MigrationConversionIssue]
    let requiresUserActivation: Bool
}

private struct ResumeSummary: Codable {
    let outcome: String
    let result: RunSummary?
    let rolledBack: RollbackSummary?
}

private struct RollbackSummary: Codable {
    let transactionID: MigrationTransactionID
    let backupRoot: URL
    let withdrawnOutputs: [MigrationPublishedOutput]
}

private let usage = """
usage: deskfuse-migration <command> [options]

commands:
  plan      --config <file> [--out <directory>] [--json]
  status    --plan <directory> [--json]
  run       --plan <directory> [--apply] [--v1-stopped] [--json]
  resume    --plan <directory> --apply --v1-stopped [--json]
  rollback  --plan <directory> --apply --v1-stopped [--json]

All paths are explicit absolute paths.  plan never writes the target; run,
resume and rollback only change the isolated target when --apply is present.
--v1-stopped attests that the v1 app is stopped; the tool still requires the
explicit v1 instance lock file from the plan.
"""

private func parse(_ arguments: [String]) throws -> ParsedArguments {
    guard let command = arguments.first else {
        throw CLIError("missing command\n\n\(usage)")
    }
    if command == "help" || command == "--help" || command == "-h" {
        print(usage)
        exit(0)
    }
    guard ["plan", "status", "run", "resume", "rollback"].contains(command) else {
        throw CLIError("unknown command \(command)\n\n\(usage)")
    }
    var config: String?
    var plan: String?
    var output: String?
    var apply = false
    var json = false
    var v1Stopped = false
    var index = 1
    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--config", "--plan", "--out":
            guard index + 1 < arguments.count else {
                throw CLIError("\(argument) needs a value")
            }
            let value = arguments[index + 1]
            switch argument {
            case "--config":
                guard config == nil else { throw CLIError("--config was supplied twice") }
                config = value
            case "--plan":
                guard plan == nil else { throw CLIError("--plan was supplied twice") }
                plan = value
            default:
                guard output == nil else { throw CLIError("--out was supplied twice") }
                output = value
            }
            index += 2
        case "--apply":
            apply = true
            index += 1
        case "--json":
            json = true
            index += 1
        case "--v1-stopped":
            v1Stopped = true
            index += 1
        case "--help", "-h":
            print(usage)
            exit(0)
        default:
            throw CLIError("unknown argument \(argument)\n\n\(usage)")
        }
    }
    return ParsedArguments(
        command: command,
        config: config,
        plan: plan,
        output: output,
        apply: apply,
        json: json,
        v1Stopped: v1Stopped
    )
}

private func absoluteURL(_ path: String, label: String) throws -> URL {
    guard path.hasPrefix("/") else {
        throw CLIError("\(label) must be an absolute path: \(path)")
    }
    return URL(fileURLWithPath: path).standardizedFileURL
}

private func writeJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(value)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

private func runSummary(_ result: MigrationResult) -> RunSummary {
    RunSummary(
        transactionID: result.transactionID,
        backupRoot: result.backupRoot,
        targetRoot: result.targetRoot,
        publishedOutputs: result.publishedOutputs,
        issues: result.issues,
        requiresUserActivation: result.requiresUserActivation
    )
}

private func printPlan(_ build: NativeMigrationPlanBuild, bundle: URL?, json: Bool) throws {
    if json {
        try writeJSON(build.report)
        return
    }
    print("plan      \(build.planFingerprint)")
    print("input     \(build.inputFingerprint)")
    print("tx        \(build.transactionID.rawValue)")
    if let bundle { print("bundle    \(bundle.path)") }
    print("source    \(build.paths.resolvedSourceRoot.path)")
    print("target    \(build.paths.resolvedTargetRoot.path)")
    print("workspace \(build.paths.resolvedWorkspaceRoot.path)")
    print("staging   \(build.paths.resolvedStagingRoot.path)")
    print("lock      \(build.v1InstanceLock.path)")
    let outputs = build.plan.items.flatMap(\.outputs)
    let issues = build.plan.issues
    print(
        "artifacts \(build.plan.sourceManifest.entries.count); outputs \(outputs.count); "
            + "issues \(issues.count); review required: \(build.plan.requiresUserActivation ? "yes" : "no")"
    )
    for item in build.plan.items {
        print(
            "  \(item.sourceID.rawValue): \(item.disposition.rawValue) / "
                + "\(item.activation.rawValue) / \(item.outputs.count) outputs"
        )
        for output in item.outputs.prefix(20) {
            print("    \(output.relativePath.rawValue)")
        }
        if item.outputs.count > 20 {
            print("    ... \(item.outputs.count - 20) more outputs; use --json for the complete report")
        }
    }
    if !issues.isEmpty {
        print("issues:")
        for issue in issues.prefix(20) {
            print("  [\(issue.severity.rawValue)] \(issue.field): \(issue.reason)")
        }
        if issues.count > 20 {
            print("  ... \(issues.count - 20) more; use --json for the complete report")
        }
    }
}

private func printStatus(_ status: NativeMigrationStatusReport, json: Bool) throws {
    if json {
        try writeJSON(status)
        return
    }
    print("plan      \(status.planFingerprint)")
    print("input     \(status.inputFingerprint)")
    print("tx        \(status.transactionID.rawValue)")
    print("started   \(status.started)")
    if let phase = status.phase { print("phase     \(phase)") }
    print("committed \(status.committed)")
    print("rolledback \(status.rolledBack)")
    if status.failed { print("failed    true") }
    if let failure = status.failure { print("failure   \(failure)") }
    print("published \(status.publishedOutputs)")
    print("backup    \(status.backupRoot.path)")
    print("review    \(status.requiresUserActivation ? "required" : "not required")")
}

private func planCommand(_ arguments: ParsedArguments) throws {
    guard !arguments.apply else {
        throw CLIError("plan is read-only and does not accept --apply")
    }
    guard let config = arguments.config else {
        throw CLIError("plan needs --config <file>")
    }
    let configURL = try absoluteURL(config, label: "--config")
    let data = try Data(contentsOf: configURL)
    guard data.count <= 16 * 1024 * 1024 else {
        throw CLIError("--config must be at most 16 MiB")
    }
    let build = try NativeMigrationPlanner().build(configurationData: data)
    defer { build.cleanup() }
    var bundle: URL?
    if let output = arguments.output {
        let bundleURL = try absoluteURL(output, label: "--out")
        try NativeMigrationPlanBundle.save(build, to: bundleURL)
        bundle = bundleURL
    }
    try printPlan(build, bundle: bundle, json: arguments.json)
}

private func loadedPlan(_ arguments: ParsedArguments) throws -> NativeMigrationLoadedPlan {
    guard let plan = arguments.plan else {
        throw CLIError("\(arguments.command) needs --plan <directory>")
    }
    return try NativeMigrationPlanBundle.load(
        from: try absoluteURL(plan, label: "--plan")
    )
}

private func statusCommand(_ arguments: ParsedArguments) throws {
    guard !arguments.apply else {
        throw CLIError("status is read-only and does not accept --apply")
    }
    guard let plan = arguments.plan else {
        throw CLIError("status needs --plan <directory>")
    }
    let status = try NativeMigrationPlanBundle.status(
        from: try absoluteURL(plan, label: "--plan")
    )
    try printStatus(status, json: arguments.json)
}

private func requireApplyAndAttestation(_ arguments: ParsedArguments) throws {
    guard arguments.apply else {
        throw CLIError(
            "\(arguments.command) did not change anything; pass --apply after reviewing the plan"
        )
    }
    guard arguments.v1Stopped else {
        throw CLIError(
            "\(arguments.command) needs --v1-stopped to attest that the v1 app is stopped"
        )
    }
}

private func precheckOnly(_ loaded: NativeMigrationLoadedPlan, json: Bool) throws {
    let lease = try MigrationQuiescenceLease(url: loaded.v1InstanceLock)
    defer { lease.close() }
    let report = try MigrationPrecheck().run(
        paths: loaded.paths,
        plan: loaded.plan,
        options: MigrationPrecheckOptions(
            sourceIsQuiescent: true,
            quiescenceLockURL: loaded.v1InstanceLock,
            freeSpaceReserveBytes: loaded.freeSpaceReserveBytes
        ),
        quiescenceLease: lease
    )
    if json {
        try writeJSON(report)
        return
    }
    print("precheck  ok")
    print("source    \(report.sourceByteCount) bytes")
    print("output    \(report.outputByteCount) bytes")
    print("workspace \(report.workspaceAvailableBytes) available")
    print("staging   \(report.stagingAvailableBytes) available")
    print("no changes applied; pass --apply to run")
}

private func runCommand(_ arguments: ParsedArguments) throws {
    let loaded = try loadedPlan(arguments)
    guard arguments.apply else {
        let status = try loaded.status()
        guard !status.started else {
            throw CLIError(
                "transaction \(loaded.transactionID.rawValue) already has a journal; use resume or rollback"
            )
        }
        try precheckOnly(loaded, json: arguments.json)
        return
    }
    try requireApplyAndAttestation(arguments)
    let status = try loaded.status()
    guard !status.started else {
        throw CLIError(
            "transaction \(loaded.transactionID.rawValue) already has a journal; use resume or rollback"
        )
    }
    let result = try loaded.transaction().run()
    if arguments.json {
        try writeJSON(runSummary(result))
        return
    }
    print("committed \(result.transactionID.rawValue)")
    print("backup    \(result.backupRoot.path)")
    print("target    \(result.targetRoot.path)")
    print("published \(result.publishedOutputs.count) outputs")
    for output in result.publishedOutputs.prefix(20) {
        print("  \(output.relativePath.rawValue)")
    }
    if result.publishedOutputs.count > 20 {
        print("  ... \(result.publishedOutputs.count - 20) more outputs")
    }
    print("review    \(result.requiresUserActivation ? "required" : "not required")")
}

private func resumeCommand(_ arguments: ParsedArguments) throws {
    let loaded = try loadedPlan(arguments)
    guard arguments.apply else {
        let status = try loaded.status()
        try printStatus(status, json: arguments.json)
        if !arguments.json {
            print("no changes applied; pass --apply --v1-stopped to resume")
        }
        return
    }
    try requireApplyAndAttestation(arguments)
    switch try loaded.transaction().resume() {
    case .committed(let result):
        if arguments.json {
            try writeJSON(ResumeSummary(
                outcome: "committed", result: runSummary(result), rolledBack: nil
            ))
        } else {
            print("resumed   committed \(result.transactionID.rawValue)")
            print("backup    \(result.backupRoot.path)")
            print("published \(result.publishedOutputs.count) outputs")
        }
    case .rolledBack(let result):
        let summary = RollbackSummary(
            transactionID: result.transactionID,
            backupRoot: result.backupRoot,
            withdrawnOutputs: result.withdrawnOutputs
        )
        if arguments.json {
            try writeJSON(ResumeSummary(
                outcome: "rolledBack", result: nil, rolledBack: summary
            ))
        } else {
            print("resumed   rolled back \(result.transactionID.rawValue)")
            print("withdrawn \(result.withdrawnOutputs.count) outputs")
            print("backup    \(result.backupRoot.path)")
        }
    }
}

private func rollbackCommand(_ arguments: ParsedArguments) throws {
    let loaded = try loadedPlan(arguments)
    guard arguments.apply else {
        try printStatus(loaded.status(), json: arguments.json)
        if !arguments.json {
            print("no changes applied; pass --apply --v1-stopped to roll back")
        }
        return
    }
    try requireApplyAndAttestation(arguments)
    let result = try loaded.transaction().rollback()
    let summary = RollbackSummary(
        transactionID: result.transactionID,
        backupRoot: result.backupRoot,
        withdrawnOutputs: result.withdrawnOutputs
    )
    if arguments.json {
        try writeJSON(summary)
        return
    }
    print("rolled back \(result.transactionID.rawValue)")
    print("withdrawn   \(result.withdrawnOutputs.count) outputs")
    for output in result.withdrawnOutputs.prefix(20) {
        print("  \(output.relativePath.rawValue)")
    }
    if result.withdrawnOutputs.count > 20 {
        print("  ... \(result.withdrawnOutputs.count - 20) more outputs")
    }
    print("backup      \(result.backupRoot.path)")
}

do {
    let arguments = try parse(Array(CommandLine.arguments.dropFirst()))
    switch arguments.command {
    case "plan": try planCommand(arguments)
    case "status": try statusCommand(arguments)
    case "run": try runCommand(arguments)
    case "resume": try resumeCommand(arguments)
    case "rollback": try rollbackCommand(arguments)
    default: throw CLIError("unhandled command \(arguments.command)")
    }
} catch let error as CLIError {
    FileHandle.standardError.write(Data("error: \(error.description)\n".utf8))
    exit(2)
} catch let error as MigrationError {
    FileHandle.standardError.write(Data("error: \(error.description)\n".utf8))
    exit(3)
} catch {
    FileHandle.standardError.write(
        Data("error: \(error.localizedDescription)\n".utf8)
    )
    exit(1)
}

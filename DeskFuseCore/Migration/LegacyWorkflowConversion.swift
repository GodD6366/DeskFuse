import CryptoKit
import Foundation

public enum LegacyWorkflowSource: String, Codable, Sendable {
    case workflowsV2 = "workflows_v2"
    case imageWorkflowsV1 = "image_workflows_v1"
    case workflowsV1 = "workflows_v1"
    case workflowCatalog = "workflow_catalog_v2"
}

/// A synchronized logical shortcut step and the v1 native identifier that used
/// to be attached to it.  The identifier is evidence only: it is never written
/// into a v2 binding table without an explicit local choice.
public struct LegacyWorkflowShortcutCandidate: Codable, Equatable, Sendable {
    public let workflowID: String
    public let stepIndex: Int
    public let logicalID: String
    public let legacyIdentifier: String?
    public let name: String

    public init(
        workflowID: String,
        stepIndex: Int,
        logicalID: String,
        legacyIdentifier: String?,
        name: String
    ) {
        self.workflowID = workflowID
        self.stepIndex = stepIndex
        self.logicalID = logicalID
        self.legacyIdentifier = legacyIdentifier
        self.name = name
    }
}

/// A converted automation rule.  Remote rules still need an explicit mapping
/// from the v1 device identifier to a newly paired v2 peer before they can be
/// enabled; that mapping is a caller decision, not inherited trust.
public struct LegacyWorkflowRuleCandidate: Codable, Equatable, Sendable {
    public let automationRuleID: String
    public let workflowID: String
    public let trigger: WorkflowAutomationTrigger
    public let legacySenderID: String?
    public let legacyTargetID: String?
    public let legacyEnabled: Bool
    public let order: UInt32
    public let contentTypes: [WorkflowContentType]

    public init(
        automationRuleID: String,
        workflowID: String,
        trigger: WorkflowAutomationTrigger,
        legacySenderID: String?,
        legacyTargetID: String?,
        legacyEnabled: Bool,
        order: UInt32,
        contentTypes: [WorkflowContentType]
    ) {
        self.automationRuleID = automationRuleID
        self.workflowID = workflowID
        self.trigger = trigger
        self.legacySenderID = legacySenderID
        self.legacyTargetID = legacyTargetID
        self.legacyEnabled = legacyEnabled
        self.order = order
        self.contentTypes = contentTypes
    }
}

public struct LegacyWorkflowConversion: Sendable {
    public let source: LegacyWorkflowSource
    /// `nil` for a rules-only conversion; otherwise a validated v2 catalog.
    public let catalog: WorkflowCatalog?
    public let automation: WorkflowAutomationDocument
    public let shortcutCandidates: [LegacyWorkflowShortcutCandidate]
    public let ruleCandidates: [LegacyWorkflowRuleCandidate]
    public let blocked: [LegacyMigrationBlockedItem]
    public let fieldMappings: [LegacyFieldMapping]
    public let issues: [MigrationConversionIssue]
    public let isPartial: Bool
    public let legacyLocalDeviceID: String?

    init(
        source: LegacyWorkflowSource,
        catalog: WorkflowCatalog?,
        automation: WorkflowAutomationDocument,
        shortcutCandidates: [LegacyWorkflowShortcutCandidate],
        ruleCandidates: [LegacyWorkflowRuleCandidate],
        blocked: [LegacyMigrationBlockedItem],
        fieldMappings: [LegacyFieldMapping],
        issues: [MigrationConversionIssue],
        isPartial: Bool,
        legacyLocalDeviceID: String?
    ) {
        self.source = source
        self.catalog = catalog
        self.automation = automation
        self.shortcutCandidates = shortcutCandidates
        self.ruleCandidates = ruleCandidates
        self.blocked = blocked
        self.fieldMappings = fieldMappings
        self.issues = issues
        self.isPartial = isPartial
        self.legacyLocalDeviceID = legacyLocalDeviceID
    }

    public var hasBlockingIssues: Bool {
        issues.contains { $0.severity == .blocking } || blocked.contains { $0.severity == .blocking }
    }

    /// Non-activated review output.  The catalog and automation values are the
    /// real v2 models, not a copy of the v1 JSON.
    public func reviewOutputs() throws -> [MigrationConvertedOutput] {
        let review = LegacyWorkflowReviewDocument(
            source: source.rawValue,
            localDeviceID: catalog?.localDeviceID,
            catalog: catalog?.document,
            automation: automation,
            shortcutCandidates: shortcutCandidates,
            ruleCandidates: ruleCandidates,
            blocked: blocked,
            fieldMappings: fieldMappings,
            partial: isPartial,
            issues: issues
        )
        let sidecar = LegacyWorkflowSidecar(
            source: source.rawValue,
            legacyLocalDeviceID: legacyLocalDeviceID,
            shortcuts: shortcutCandidates,
            rules: ruleCandidates,
            blocked: blocked,
            fieldMappings: fieldMappings.filter { $0.status != .carried },
            issues: issues
        )
        return [
            try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v2-workflow-migration.review.json"),
                data: try LegacyV1JSON.encode(review)
            ),
            try MigrationConvertedOutput(
                relativePath: MigrationRelativePath("migration/v1-workflow-sidecar.json"),
                data: try LegacyV1JSON.encode(sidecar)
            ),
        ]
    }

    public func conversionResult() throws -> MigrationConversionResult {
        if catalog == nil, automation.rules.isEmpty, automation.hotKeys.isEmpty {
            return try MigrationConversionResult(
                outputs: [],
                issues: issues,
                activation: .backupOnly
            )
        }
        return try MigrationConversionResult(
            outputs: try reviewOutputs(),
            issues: issues,
            activation: .stagedForUserReview
        )
    }

    /// Adds rules exported as a standalone `WorkflowRule[]`.  Existing hot-key
    /// rules and remote rules keep their identifiers; a collision is blocked
    /// instead of overwriting one of them.
    public func addingRules(_ data: Data) throws -> LegacyWorkflowConversion {
        var assembly = WorkflowAssembly(
            source: source,
            localDeviceID: catalog?.localDeviceID,
            legacyLocalDeviceID: legacyLocalDeviceID
        )
        assembly.catalog = catalog
        assembly.shortcutCandidates = shortcutCandidates
        assembly.ruleCandidates = ruleCandidates
        assembly.blocked = blocked
        assembly.mappings = fieldMappings
        assembly.issues = issues
        assembly.partial = isPartial

        // Rebuild the automation document from converted values so collisions
        // can be detected before a new document is validated.
        assembly.rules = automation.rules
        assembly.hotKeys = automation.hotKeys
        assembly.grants = automation.grants
        for rule in automation.rules where rule.trigger == .hotKey {
            if let binding = automation.hotKeys.first(where: { $0.ruleID == rule.id }) {
                assembly.usedHotKeyCombinations.insert(
                    "\(binding.hotKey.keyCode):\(binding.hotKey.modifiers.rawValue)"
                )
            }
        }

        let workflowNames = Dictionary(
            uniqueKeysWithValues: (catalog?.workflows ?? []).map { ($0.id, $0.name) }
        )
        let value = try LegacyV1JSON.parse(data)
        let rawRules = try LegacyV1JSON.array(value, path: "$")
        guard rawRules.count <= 256 else {
            throw MigrationError.unsupportedConversion("v1 workflow rule array is too large")
        }
        for (index, raw) in rawRules.enumerated() {
            try assembly.addLegacyRule(
                raw,
                path: "$[\(index)]",
                workflowNames: workflowNames,
                availableWorkflowIDs: catalog.map { Set($0.workflows.map(\.id)) }
            )
        }
        return try assembly.finish()
    }

    // MARK: - Explicit activation

    /// A local binding chosen by the caller for one logical shortcut step.
    public struct ShortcutChoice: Sendable {
        public let logicalID: String
        public let identifier: String
        public let name: String

        public init(logicalID: String, identifier: String, name: String) {
            self.logicalID = logicalID
            self.identifier = identifier
            self.name = name
        }
    }

    /// An explicit rebinding of a v1 peer identifier to a v2 peer.  Providing a
    /// session and generation also allows the caller to issue a local grant.
    public struct PeerBinding: Sendable {
        public let legacyDeviceID: String
        public let peerID: String
        public let sessionID: String?
        public let generation: UInt64?

        public init(
            legacyDeviceID: String,
            peerID: String,
            sessionID: String? = nil,
            generation: UInt64? = nil
        ) {
            self.legacyDeviceID = legacyDeviceID
            self.peerID = peerID
            self.sessionID = sessionID
            self.generation = generation
        }
    }

    public struct ActivationOptions: Sendable {
        public var shortcutChoices: [ShortcutChoice]
        public var peerBindings: [PeerBinding]
        public var enableRules: Bool
        public var enableHotKeys: Bool
        /// A partial conversion drops v1 items that have no v2 carrier.  The
        /// caller must acknowledge that before any model is enabled.
        public var allowPartial: Bool

        public init(
            shortcutChoices: [ShortcutChoice] = [],
            peerBindings: [PeerBinding] = [],
            enableRules: Bool = false,
            enableHotKeys: Bool = false,
            allowPartial: Bool = false
        ) {
            self.shortcutChoices = shortcutChoices
            self.peerBindings = peerBindings
            self.enableRules = enableRules
            self.enableHotKeys = enableHotKeys
            self.allowPartial = allowPartial
        }
    }

    public struct Activation: Sendable {
        public let catalog: WorkflowCatalog?
        public let automation: WorkflowAutomationDocument
        public let shortcutBindings: [WorkflowShortcutBinding]

        init(
            catalog: WorkflowCatalog?,
            automation: WorkflowAutomationDocument,
            shortcutBindings: [WorkflowShortcutBinding]
        ) {
            self.catalog = catalog
            self.automation = automation
            self.shortcutBindings = shortcutBindings
        }
    }

    /// The only way to obtain enabled automation.  Shortcut identifiers are
    /// validated and returned for the caller to write; remote rules cannot be
    /// enabled without an explicit v1-to-v2 peer binding.
    public func activate(options: ActivationOptions) throws -> Activation {
        if isPartial, !options.allowPartial {
            throw MigrationError.unsupportedConversion(
                "this workflow conversion is partial; review blocked items and pass allowPartial"
            )
        }
        var rules = automation.rules
        var hotKeys = automation.hotKeys

        let candidatesByLogicalID = Dictionary(
            grouping: shortcutCandidates,
            by: \.logicalID
        )
        var bindings: [WorkflowShortcutBinding] = []
        var seenLogicalIDs = Set<String>()
        for choice in options.shortcutChoices {
            guard candidatesByLogicalID[choice.logicalID] != nil else {
                throw MigrationError.invalidArgument(
                    "shortcut binding for unknown legacy logical id \(choice.logicalID)"
                )
            }
            guard seenLogicalIDs.insert(choice.logicalID).inserted else {
                throw MigrationError.invalidArgument(
                    "duplicate shortcut binding for \(choice.logicalID)"
                )
            }
            do {
                bindings.append(try WorkflowShortcutBinding(
                    logicalID: choice.logicalID,
                    identifier: choice.identifier,
                    name: choice.name
                ))
            } catch {
                throw MigrationError.invalidArgument(
                    "shortcut binding for \(choice.logicalID) is not a valid local identifier"
                )
            }
        }

        var peersByLegacyID: [String: PeerBinding] = [:]
        for peer in options.peerBindings {
            guard WorkflowIdentifierRules.isValid(peer.peerID) else {
                throw MigrationError.invalidArgument("invalid v2 peer identifier \(peer.peerID)")
            }
            guard (peer.sessionID == nil) == (peer.generation == nil) else {
                throw MigrationError.invalidArgument(
                    "peer binding for \(peer.legacyDeviceID) needs both session and generation"
                )
            }
            guard peersByLegacyID[peer.legacyDeviceID] == nil else {
                throw MigrationError.invalidArgument(
                    "duplicate peer binding for \(peer.legacyDeviceID)"
                )
            }
            peersByLegacyID[peer.legacyDeviceID] = peer
        }

        let remoteCandidates = ruleCandidates.filter { $0.trigger == .remote }
        if options.enableRules {
            for candidate in remoteCandidates {
                guard let sender = candidate.legacySenderID,
                      peersByLegacyID[sender] != nil else {
                    throw MigrationError.unsupportedConversion(
                        "rule \(candidate.automationRuleID) needs an explicit v2 peer binding for v1 sender \(candidate.legacySenderID ?? "<unknown>")"
                    )
                }
                if let definition = catalog?.workflows.first(where: { $0.id == candidate.workflowID }),
                   !definition.enabled {
                    throw MigrationError.unsupportedConversion(
                        "rule \(candidate.automationRuleID) targets disabled workflow \(candidate.workflowID); enable the workflow explicitly first"
                    )
                }
            }
            let enabledIDs = Set(remoteCandidates.map(\.automationRuleID))
            for index in rules.indices where enabledIDs.contains(rules[index].id) {
                rules[index].isEnabled = true
            }
        }

        if options.enableHotKeys {
            let boundLogicalIDs = Set(bindings.map(\.logicalID))
            for rule in rules where rule.trigger == .hotKey {
                guard let workflowID = rule.actions.first?.workflowID,
                      let definition = catalog?.workflows.first(where: { $0.id == workflowID }) else {
                    continue
                }
                guard definition.enabled else {
                    throw MigrationError.unsupportedConversion(
                        "hot-key workflow \(workflowID) is disabled; enable the workflow explicitly first"
                    )
                }
                if let unbound = definition.steps.first(where: {
                    $0.kind == .systemShortcut && !boundLogicalIDs.contains($0.shortcutID)
                }) {
                    throw MigrationError.unsupportedConversion(
                        "hot-key workflow \(workflowID) still has an unbound System Shortcuts step \(unbound.shortcutID); choose a local binding or leave the hot key disabled"
                    )
                }
            }
            for index in hotKeys.indices { hotKeys[index].isEnabled = true }
            for index in rules.indices where rules[index].trigger == .hotKey {
                rules[index].isEnabled = true
            }
        }

        var grantsByTuple: [String: (peer: String, session: String, generation: UInt64, rules: Set<String>)] = [:]
        if options.enableRules {
            for candidate in remoteCandidates {
                guard let sender = candidate.legacySenderID,
                      let binding = peersByLegacyID[sender],
                      let session = binding.sessionID,
                      let generation = binding.generation else { continue }
                let key = "\(binding.peerID)\u{0}\(session)\u{0}\(generation)"
                var entry = grantsByTuple[key] ?? (
                    peer: binding.peerID,
                    session: session,
                    generation: generation,
                    rules: []
                )
                entry.rules.insert(candidate.automationRuleID)
                grantsByTuple[key] = entry
            }
        }
        let grants: [WorkflowAutomationRemoteGrant]
        do {
            grants = try grantsByTuple.values
                .sorted { $0.peer == $1.peer ? $0.session < $1.session : $0.peer < $1.peer }
                .map { entry in
                    try WorkflowAutomationRemoteGrant(
                        peerID: entry.peer,
                        sessionID: entry.session,
                        generation: entry.generation,
                        ruleIDs: Array(entry.rules)
                    )
                }
        } catch {
            throw MigrationError.invalidArgument(
                "the explicit peer session cannot form a v2 automation grant"
            )
        }

        let document: WorkflowAutomationDocument
        do {
            document = try WorkflowAutomationDocument(rules: rules, hotKeys: hotKeys, grants: grants)
        } catch let error as WorkflowAutomationError {
            throw MigrationError.unsupportedConversion(
                "activated automation failed v2 validation: \(error)"
            )
        }
        return Activation(catalog: catalog, automation: document, shortcutBindings: bindings)
    }
}

public struct LegacyWorkflowConverter: Sendable {
    public init() {}

    /// Mirrors the v1 store precedence: `workflows_v2`, then
    /// `image_workflows_v1`, then `workflows_v1`.  Shadowed documents are not
    /// read; they remain in the protected backup.
    public func convertWorkflowRows(
        workflowsV2: Data?,
        imageWorkflowsV1: Data?,
        workflowsV1: Data?,
        localDeviceID: String,
        legacyLocalDeviceID: String? = nil
    ) throws -> LegacyWorkflowConversion {
        let deviceID = try Self.normalizedDeviceID(localDeviceID)
        let selected: (LegacyWorkflowSource, Data)?
        if let workflowsV2 {
            selected = (.workflowsV2, workflowsV2)
        } else if let imageWorkflowsV1 {
            selected = (.imageWorkflowsV1, imageWorkflowsV1)
        } else if let workflowsV1 {
            selected = (.workflowsV1, workflowsV1)
        } else {
            selected = nil
        }
        guard let (source, data) = selected else {
            throw MigrationError.invalidArgument(
                "no workflow row document was supplied"
            )
        }
        let shadowed = [workflowsV2 != nil, imageWorkflowsV1 != nil, workflowsV1 != nil]
            .filter { $0 }.count - 1
        return try convertDefinitions(
            data,
            source: source,
            localDeviceID: deviceID,
            legacyLocalDeviceID: legacyLocalDeviceID,
            shadowedDocumentCount: max(0, shadowed)
        )
    }

    public func convertDefinitions(
        _ data: Data,
        source: LegacyWorkflowSource,
        localDeviceID: String,
        legacyLocalDeviceID: String? = nil,
        shadowedDocumentCount: Int = 0
    ) throws -> LegacyWorkflowConversion {
        guard source != .workflowCatalog else {
            throw MigrationError.invalidArgument(
                "use convertCatalog for the v1 workflow catalog document"
            )
        }
        let deviceID = try Self.normalizedDeviceID(localDeviceID)
        var assembly = WorkflowAssembly(
            source: source,
            localDeviceID: deviceID,
            legacyLocalDeviceID: legacyLocalDeviceID
        )
        if shadowedDocumentCount > 0 {
            assembly.note(
                "workflowRows",
                "\(shadowedDocumentCount) lower-precedence v1 workflow document(s) were shadowed by \(source.rawValue); they stay in the protected backup."
            )
        }
        assembly.addCommonFieldMappings()
        assembly.mappings.append(LegacyFieldMapping(
            source: source.rawValue,
            target: "WorkflowDefinition",
            status: .carried,
            reason: "row order and legacy version-1 image upgrade follow the v1 store reader"
        ))

        var catalog = try WorkflowCatalog(localDeviceID: deviceID)
        let value = try LegacyV1JSON.parse(data)
        let rawWorkflows = try LegacyV1JSON.array(value, path: "$")
        guard rawWorkflows.count <= 256 else {
            throw MigrationError.unsupportedConversion("v1 workflow array is too large")
        }

        var seenIDs = Set<String>()
        var shortcuts: [(definition: WorkflowDefinition, shortcut: WorkflowHotKey, legacyEnabled: Bool)] = []
        for (index, raw) in rawWorkflows.enumerated() {
            let path = "$[\(index)]"
            do {
                var parsed = try Self.parseWorkflow(raw, path: path, source: source)
                guard seenIDs.insert(parsed.definition.id).inserted else {
                    throw MigrationError.unsupportedConversion(
                        "duplicate v1 workflow id \(parsed.definition.id)"
                    )
                }
                let assignment = try Self.assignLogicalShortcutIDs(
                    parsed.definition,
                    localDeviceID: deviceID
                )
                parsed.definition.steps = assignment.steps
                try parsed.definition.validate()
                try catalog.save(parsed.definition)
                assembly.shortcutCandidates.append(contentsOf: assignment.candidates)
                if let shortcut = parsed.shortcut {
                    shortcuts.append((parsed.definition, shortcut, parsed.definition.enabled))
                }
            } catch let error as MigrationError {
                if case .unsupportedConversion(let reason) = error {
                    assembly.block(path, reason, severity: .unsupported)
                } else {
                    throw error
                }
            } catch let error as WorkflowError {
                assembly.block(
                    path,
                    "converted workflow failed v2 validation: \(error)",
                    severity: .unsupported
                )
            }
        }

        assembly.catalog = catalog.recordCount > 0 ? catalog : nil
        assembly.addHotKeyRules(shortcuts)
        return try assembly.finish()
    }

    public func convertCatalog(
        _ data: Data,
        localDeviceID: String,
        legacyLocalDeviceID: String? = nil
    ) throws -> LegacyWorkflowConversion {
        let deviceID = try Self.normalizedDeviceID(localDeviceID)
        let value = try LegacyV1JSON.parse(data)
        let root = try LegacyV1JSON.object(
            value,
            path: "$",
            required: ["local_device_id", "counter", "records", "conflicts"],
            optional: ["bindings"]
        )
        let v1DeviceID = try LegacyV1JSON.string(root["local_device_id"], path: "$.local_device_id")
        guard v1DeviceID.lowercased() != deviceID.lowercased() else {
            throw MigrationError.invalidArgument(
                "the v2 local device id must be the new P-256 identity, not the v1 catalog device id"
            )
        }
        let counter = try LegacyV1JSON.uint64(root["counter"], path: "$.counter")
        let recordsObject = try LegacyV1JSON.object(
            root["records"],
            path: "$.records",
            required: [],
            allowUnknown: true
        )
        let conflictsObject = try LegacyV1JSON.object(
            root["conflicts"],
            path: "$.conflicts",
            required: [],
            allowUnknown: true
        )
        let bindingsArray: [Any]
        if let bindings = root["bindings"], !LegacyV1JSON.isNull(bindings) {
            bindingsArray = try LegacyV1JSON.array(bindings, path: "$.bindings")
        } else {
            bindingsArray = []
        }

        guard recordsObject.count <= WorkflowLimits.maximumRecords,
              conflictsObject.count <= WorkflowLimits.maximumConflicts,
              bindingsArray.count <= WorkflowLimits.maximumRecords * WorkflowLimits.maximumStepCount else {
            throw MigrationError.unsupportedConversion("v1 workflow catalog exceeds v2 record/conflict/binding bounds")
        }
        var assembly = WorkflowAssembly(
            source: .workflowCatalog,
            localDeviceID: deviceID,
            legacyLocalDeviceID: legacyLocalDeviceID ?? v1DeviceID
        )
        assembly.addCommonFieldMappings()
        assembly.mappings.append(LegacyFieldMapping(
            source: "local_device_id",
            target: "WorkflowCatalogDocument.localDeviceID",
            status: .carriedWithNote,
            reason: "replaced with the explicit v2 P-256 device id; the v1 device id stays in revision authors and the backup"
        ))
        assembly.mappings.append(LegacyFieldMapping(
            source: "revision",
            target: "WorkflowRecord.revision",
            status: .carried,
            reason: "counter and author are preserved"
        ))
        assembly.mappings.append(LegacyFieldMapping(
            source: "clock",
            target: "WorkflowRecord.clock",
            status: .carried,
            reason: "causal counters are preserved"
        ))
        assembly.mappings.append(LegacyFieldMapping(
            source: "definition",
            target: "WorkflowRecord.definition",
            status: .carriedWithNote,
            reason: "the v1 kind/value tag is replaced by the plain v2 definition; JSON text is not reused"
        ))
        assembly.mappings.append(LegacyFieldMapping(
            source: "conflicts",
            target: "WorkflowCatalogDocument.conflicts",
            status: .carriedWithNote,
            reason: "workflow conflicts are re-identified by the v2 canonical record digest"
        ))
        assembly.mappings.append(LegacyFieldMapping(
            source: "bindings",
            target: "migration/v1-workflow-sidecar.json",
            status: .unsupported,
            reason: "v1 native Shortcuts identifiers are never written into a v2 binding table"
        ))

        var document = WorkflowCatalogDocument(localDeviceID: deviceID)
        document.counter = counter
        var workflowNames: [String: String] = [:]
        var pendingRules: [(raw: Any, path: String)] = []

        for key in recordsObject.keys.sorted() {
            let path = "$.records.\(key)"
            let recordObject = try LegacyV1JSON.object(
                recordsObject[key],
                path: path,
                required: ["key", "revision", "clock"],
                optional: ["definition"]
            )
            let recordKey = try LegacyV1JSON.string(recordObject["key"], path: path + ".key")
            guard recordKey == key else {
                throw MigrationError.unsupportedConversion("record index \(key) does not match its key at \(path)")
            }
            let revision = try Self.parseRevision(
                recordObject["revision"], path: path + ".revision"
            )
            let clock = try Self.parseClock(recordObject["clock"], path: path + ".clock")

            guard let rawDefinition = recordObject["definition"],
                  !LegacyV1JSON.isNull(rawDefinition) else {
                let record = try WorkflowRecord(
                    key: recordKey,
                    revision: revision,
                    clock: clock,
                    definition: nil
                )
                guard recordKey.hasPrefix("workflow:") else {
                    assembly.block(
                        path + ".definition",
                        "v2 automation has no revisioned rule tombstone; the v1 tombstone stays in the backup",
                        severity: .unsupported
                    )
                    continue
                }
                document.records[recordKey] = record
                continue
            }

            let definitionObject = try LegacyV1JSON.object(
                rawDefinition,
                path: path + ".definition",
                required: ["kind", "value"]
            )
            let kind = try LegacyV1JSON.string(
                definitionObject["kind"], path: path + ".definition.kind"
            )
            switch kind {
            case "Workflow":
                let parsed = try Self.parseWorkflow(
                    definitionObject["value"],
                    path: path + ".definition.value",
                    source: .workflowCatalog
                )
                guard parsed.legacyVersion == 2 else {
                    throw MigrationError.unsupportedConversion(
                        "synchronized v1 workflow at \(path) is not version 2"
                    )
                }
                guard recordKey == "workflow:\(parsed.definition.id)" else {
                    throw MigrationError.unsupportedConversion(
                        "workflow record key and definition id disagree at \(path)"
                    )
                }
                let definition = parsed.definition
                for (index, step) in definition.steps.enumerated() where step.kind == .systemShortcut {
                    guard step.shortcutID.hasPrefix(Self.logicalShortcutPrefix) else {
                        throw MigrationError.unsupportedConversion(
                            "synchronized v1 workflow step \(index) carries a native Shortcuts identifier; it is not trusted"
                        )
                    }
                    assembly.shortcutCandidates.append(LegacyWorkflowShortcutCandidate(
                        workflowID: definition.id,
                        stepIndex: index,
                        logicalID: step.shortcutID,
                        legacyIdentifier: nil,
                        name: step.shortcutName
                    ))
                }
                try definition.validate()
                let record = try WorkflowRecord(
                    key: recordKey,
                    revision: revision,
                    clock: clock,
                    definition: definition
                )
                document.records[recordKey] = record
                workflowNames[definition.id] = definition.name
            case "Rule":
                let rawRule = try LegacyV1JSON.object(
                    definitionObject["value"],
                    path: path + ".definition.value",
                    required: [],
                    allowUnknown: true
                )
                let ruleID = try LegacyV1JSON.string(
                    rawRule["id"], path: path + ".definition.value.id"
                )
                guard recordKey == "rule:\(ruleID)" else {
                    throw MigrationError.unsupportedConversion(
                        "rule record key and rule id disagree at \(path)"
                    )
                }
                guard let ruleValue = definitionObject["value"] else {
                    throw MigrationError.unsupportedConversion(
                        "rule definition has no value at \(path)"
                    )
                }
                pendingRules.append((ruleValue, path + ".definition.value"))
            default:
                throw MigrationError.unsupportedConversion(
                    "unknown v1 catalog definition kind \(kind) at \(path)"
                )
            }
        }

        if !pendingRules.isEmpty {
            assembly.mappings.append(LegacyFieldMapping(
                source: "records[rule:*].revision/clock",
                target: "WorkflowAutomationRule",
                status: .blocked,
                reason: "v2 automation rules are local configuration without a revisioned catalog; the value becomes a disabled rule and the v1 revision stays in the backup"
            ))
        }
        for pending in pendingRules {
            try assembly.addLegacyRule(
                pending.raw,
                path: pending.path,
                workflowNames: workflowNames,
                availableWorkflowIDs: Set(
                    document.records.values.compactMap { $0.definition?.id }
                )
            )
        }

        for id in conflictsObject.keys.sorted() {
            let path = "$.conflicts.\(id)"
            let conflictObject = try LegacyV1JSON.object(
                conflictsObject[id],
                path: path,
                required: ["id", "record"]
            )
            let conflictID = try LegacyV1JSON.string(conflictObject["id"], path: path + ".id")
            guard conflictID == id else {
                throw MigrationError.unsupportedConversion("conflict index does not match its id at \(path)")
            }
            let recordObject = try LegacyV1JSON.object(
                conflictObject["record"],
                path: path + ".record",
                required: ["key", "revision", "clock"],
                optional: ["definition"]
            )
            let recordKey = try LegacyV1JSON.string(recordObject["key"], path: path + ".record.key")
            let revision = try Self.parseRevision(
                recordObject["revision"], path: path + ".record.revision"
            )
            let clock = try Self.parseClock(recordObject["clock"], path: path + ".record.clock")
            var definition: WorkflowDefinition?
            if let rawDefinition = recordObject["definition"], !LegacyV1JSON.isNull(rawDefinition) {
                let definitionObject = try LegacyV1JSON.object(
                    rawDefinition,
                    path: path + ".record.definition",
                    required: ["kind", "value"]
                )
                let kind = try LegacyV1JSON.string(
                    definitionObject["kind"], path: path + ".record.definition.kind"
                )
                switch kind {
                case "Workflow":
                    let parsed = try Self.parseWorkflow(
                        definitionObject["value"],
                        path: path + ".record.definition.value",
                        source: .workflowCatalog
                    )
                    guard parsed.legacyVersion == 2,
                          recordKey == "workflow:\(parsed.definition.id)" else {
                        throw MigrationError.unsupportedConversion(
                            "conflict workflow record is not a self-consistent version-2 definition at \(path)"
                        )
                    }
                    definition = parsed.definition
                    for (index, step) in parsed.definition.steps.enumerated()
                    where step.kind == .systemShortcut {
                        guard step.shortcutID.hasPrefix(Self.logicalShortcutPrefix) else {
                            throw MigrationError.unsupportedConversion(
                                "conflict workflow step \(index) carries a native Shortcuts identifier"
                            )
                        }
                        assembly.shortcutCandidates.append(LegacyWorkflowShortcutCandidate(
                            workflowID: parsed.definition.id,
                            stepIndex: index,
                            logicalID: step.shortcutID,
                            legacyIdentifier: nil,
                            name: step.shortcutName
                        ))
                    }
                case "Rule":
                    assembly.block(
                        path,
                        "v2 automation keeps no rule conflicts; the losing v1 rule branch stays in the backup",
                        severity: .unsupported
                    )
                    continue
                default:
                    throw MigrationError.unsupportedConversion(
                        "unknown v1 catalog conflict kind \(kind) at \(path)"
                    )
                }
            }
            guard recordKey.hasPrefix("workflow:") else {
                assembly.block(
                    path,
                    "v2 automation keeps no rule conflicts; the v1 rule branch stays in the backup",
                    severity: .unsupported
                )
                continue
            }
            let record = try WorkflowRecord(
                key: recordKey,
                revision: revision,
                clock: clock,
                definition: definition
            )
            let conflict = try WorkflowConflict(
                id: WorkflowCanonical.recordDigest(record),
                record: record
            )
            document.conflicts[conflict.id] = conflict
        }

        for (index, raw) in bindingsArray.enumerated() {
            let path = "$.bindings[\(index)]"
            let binding = try LegacyV1JSON.object(
                raw,
                path: path,
                required: ["workflow_id", "token", "shortcut_id"]
            )
            let workflowID = try LegacyV1JSON.string(binding["workflow_id"], path: path + ".workflow_id")
            let token = try LegacyV1JSON.string(binding["token"], path: path + ".token")
            let shortcutID = try LegacyV1JSON.string(binding["shortcut_id"], path: path + ".shortcut_id")
            guard let record = document.records["workflow:\(workflowID)"],
                  let definition = record.definition,
                  let stepIndex = definition.steps.firstIndex(where: {
                      $0.kind == .systemShortcut && $0.shortcutID == token
                  }) else {
                assembly.block(
                    path,
                    "binding points at a workflow step that is absent or tombstoned",
                    severity: .unsupported
                )
                continue
            }
            if let existing = assembly.shortcutCandidates.firstIndex(where: {
                $0.workflowID == workflowID && $0.stepIndex == stepIndex
            }) {
                let previous = assembly.shortcutCandidates[existing]
                assembly.shortcutCandidates[existing] = LegacyWorkflowShortcutCandidate(
                    workflowID: workflowID,
                    stepIndex: stepIndex,
                    logicalID: token,
                    legacyIdentifier: shortcutID,
                    name: previous.name
                )
            } else {
                assembly.shortcutCandidates.append(LegacyWorkflowShortcutCandidate(
                    workflowID: workflowID,
                    stepIndex: stepIndex,
                    logicalID: token,
                    legacyIdentifier: shortcutID,
                    name: definition.steps[stepIndex].shortcutName
                ))
            }
        }

        let catalog: WorkflowCatalog
        do {
            catalog = try WorkflowCatalog(document: document, localDeviceID: deviceID)
        } catch let error as WorkflowError {
            throw MigrationError.unsupportedConversion(
                "v1 workflow catalog does not form a valid v2 catalog: \(error)"
            )
        }
        assembly.catalog = catalog.recordCount > 0 ? catalog : nil
        return try assembly.finish()
    }

    /// Rules exported without a catalog.  They still produce a valid automation
    /// document; remote rules remain disabled until explicitly activated.
    public func convertRules(
        _ data: Data,
        legacyLocalDeviceID: String? = nil
    ) throws -> LegacyWorkflowConversion {
        var assembly = WorkflowAssembly(
            source: .workflowCatalog,
            localDeviceID: nil,
            legacyLocalDeviceID: legacyLocalDeviceID
        )
        assembly.addCommonFieldMappings()
        let value = try LegacyV1JSON.parse(data)
        let rawRules = try LegacyV1JSON.array(value, path: "$")
        guard rawRules.count <= 256 else {
            throw MigrationError.unsupportedConversion("v1 workflow rule array is too large")
        }
        for (index, raw) in rawRules.enumerated() {
            try assembly.addLegacyRule(
                raw,
                path: "$[\(index)]",
                workflowNames: [:],
                availableWorkflowIDs: nil
            )
        }
        return try assembly.finish()
    }

    // MARK: - Parsing

    static let logicalShortcutPrefix = "deskfuse-workflow-step:"

    private struct ParsedWorkflow {
        var definition: WorkflowDefinition
        var legacyVersion: UInt32
        var shortcut: WorkflowHotKey?
    }

    private static func normalizedDeviceID(_ value: String) throws -> String {
        guard let deviceID = try? DeviceID(fullFingerprint: value) else {
            throw MigrationError.invalidArgument(
                "localDeviceID must be the local v2 P-256 device fingerprint"
            )
        }
        return deviceID.fingerprint
    }

    private static func parseRevision(_ value: Any?, path: String) throws -> WorkflowRevision {
        let object = try LegacyV1JSON.object(value, path: path, required: ["counter", "author"])
        do {
            return try WorkflowRevision(
                counter: LegacyV1JSON.uint64(object["counter"], path: path + ".counter"),
                author: LegacyV1JSON.string(object["author"], path: path + ".author")
            )
        } catch {
            throw MigrationError.unsupportedConversion("invalid v1 revision at \(path)")
        }
    }

    private static func parseClock(_ value: Any?, path: String) throws -> WorkflowVectorClock {
        let object = try LegacyV1JSON.object(
            value,
            path: path,
            required: [],
            allowUnknown: true
        )
        guard object.count <= WorkflowLimits.maximumClockEntries else {
            throw MigrationError.unsupportedConversion("v1 vector clock exceeds the author bound at \(path)")
        }
        var counters: [String: UInt64] = [:]
        for (author, raw) in object {
            counters[author] = try LegacyV1JSON.uint64(raw, path: "\(path).\(author)")
        }
        do {
            return try WorkflowVectorClock(counters)
        } catch {
            throw MigrationError.unsupportedConversion("invalid v1 vector clock at \(path)")
        }
    }

    private static func parseWorkflow(
        _ raw: Any?,
        path: String,
        source: LegacyWorkflowSource
    ) throws -> ParsedWorkflow {
        let workflow = try LegacyV1JSON.object(
            raw,
            path: path,
            required: ["version", "id", "name", "enabled", "steps"],
            optional: ["shortcut", "input_type"]
        )
        let version = try LegacyV1JSON.uint64(workflow["version"], path: path + ".version")
        guard version == 1 || version == 2 else {
            throw MigrationError.unsupportedConversion("unsupported v1 workflow version at \(path)")
        }
        let id = try LegacyV1JSON.string(workflow["id"], path: path + ".id")
        let name = try LegacyV1JSON.string(workflow["name"], path: path + ".name")
        let enabled = try LegacyV1JSON.bool(workflow["enabled"], path: path + ".enabled")
        var inputType = WorkflowContentType.any
        if let rawInput = workflow["input_type"], !LegacyV1JSON.isNull(rawInput) {
            inputType = try mapContentType(rawInput, path: path + ".input_type")
        }
        var shortcut: WorkflowHotKey?
        if let rawShortcut = workflow["shortcut"], !LegacyV1JSON.isNull(rawShortcut) {
            shortcut = try mapShortcut(rawShortcut, path: path + ".shortcut")
        }
        let rawSteps = try LegacyV1JSON.array(workflow["steps"], path: path + ".steps")
        guard (1...WorkflowLimits.maximumStepCount).contains(rawSteps.count) else {
            throw MigrationError.unsupportedConversion("workflow must contain 1...32 steps at \(path)")
        }
        var steps: [WorkflowStep] = []
        for (index, rawStep) in rawSteps.enumerated() {
            steps.append(try parseStep(rawStep, path: "\(path).steps[\(index)]"))
        }

        let isLegacyRow = source == .workflowsV1 || source == .imageWorkflowsV1
        if isLegacyRow, version == 1 {
            inputType = .image
            for index in steps.indices where steps[index].kind == .systemShortcut {
                steps[index].shortcutOutput = .image
            }
        }

        return ParsedWorkflow(
            definition: WorkflowDefinition(
                id: id,
                name: name,
                enabled: enabled,
                inputType: inputType,
                steps: steps
            ),
            legacyVersion: UInt32(version),
            shortcut: shortcut
        )
    }

    private static func parseStep(_ raw: Any?, path: String) throws -> WorkflowStep {
        let step = try LegacyV1JSON.object(
            raw,
            path: path,
            required: ["kind", "quality", "format", "shortcut_id", "shortcut_name", "output_shape"],
            optional: [
                "target_bytes", "max_edge", "scale_percent", "shortcut_output",
                "find", "replacement", "prefix", "suffix",
            ]
        )
        let kind = try mapStepKind(step["kind"], path: path + ".kind")
        let qualityRaw = try LegacyV1JSON.uint64(step["quality"], path: path + ".quality", maximum: 255)
        let targetBytes = try LegacyV1JSON.optionalUInt64(
            step["target_bytes"], path: path + ".target_bytes"
        )
        let maxEdgeRaw = try LegacyV1JSON.optionalUInt64(
            step["max_edge"], path: path + ".max_edge", maximum: UInt64(UInt32.max)
        )
        let scaleRaw = try LegacyV1JSON.optionalUInt64(
            step["scale_percent"], path: path + ".scale_percent", maximum: UInt64(UInt32.max)
        )
        let format = try mapImageFormat(step["format"], path: path + ".format")
        let shortcutID = try LegacyV1JSON.string(step["shortcut_id"], path: path + ".shortcut_id")
        let shortcutName = try LegacyV1JSON.string(step["shortcut_name"], path: path + ".shortcut_name")
        let outputShape = try mapOutputShape(step["output_shape"], path: path + ".output_shape")
        var shortcutOutput = WorkflowContentType.any
        if let rawOutput = step["shortcut_output"], !LegacyV1JSON.isNull(rawOutput) {
            shortcutOutput = try mapContentType(rawOutput, path: path + ".shortcut_output")
        }
        func text(_ key: String) throws -> String {
            guard let value = step[key], !LegacyV1JSON.isNull(value) else { return "" }
            return try LegacyV1JSON.string(value, path: path + "." + key)
        }
        return WorkflowStep(
            kind: kind,
            quality: UInt8(qualityRaw),
            targetBytes: targetBytes,
            maxEdge: maxEdgeRaw.map { UInt32($0) },
            scalePercent: scaleRaw.map { UInt32($0) },
            format: format,
            shortcutID: shortcutID,
            shortcutName: shortcutName,
            outputShape: outputShape,
            shortcutOutput: shortcutOutput,
            find: try text("find"),
            replacement: try text("replacement"),
            prefix: try text("prefix"),
            suffix: try text("suffix")
        )
    }

    private static func assignLogicalShortcutIDs(
        _ definition: WorkflowDefinition,
        localDeviceID: String
    ) throws -> (
        steps: [WorkflowStep],
        candidates: [LegacyWorkflowShortcutCandidate]
    ) {
        var steps = definition.steps
        var candidates: [LegacyWorkflowShortcutCandidate] = []
        for index in steps.indices where steps[index].kind == .systemShortcut {
            let native = steps[index].shortcutID
            guard !native.isEmpty, native.utf8.count <= 256 else {
                throw MigrationError.unsupportedConversion(
                    "system shortcut step \(index) has no usable v1 identifier"
                )
            }
            let logical: String
            if native.hasPrefix(logicalShortcutPrefix) {
                logical = native
            } else {
                logical = logicalShortcutID(
                    localDeviceID: localDeviceID,
                    workflowID: definition.id,
                    stepIndex: index,
                    legacyIdentifier: native
                )
            }
            candidates.append(LegacyWorkflowShortcutCandidate(
                workflowID: definition.id,
                stepIndex: index,
                logicalID: logical,
                legacyIdentifier: native.hasPrefix(logicalShortcutPrefix) ? nil : native,
                name: steps[index].shortcutName
            ))
            steps[index].shortcutID = logical
        }
        return (steps, candidates)
    }

    private static func logicalShortcutID(
        localDeviceID: String,
        workflowID: String,
        stepIndex: Int,
        legacyIdentifier: String
    ) -> String {
        let seed = "\(localDeviceID)|\(workflowID)|\(stepIndex)|\(legacyIdentifier)"
        let digest = SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
        return logicalShortcutPrefix + digest
    }

    private static func mapStepKind(_ value: Any?, path: String) throws -> WorkflowStepKind {
        switch try LegacyV1JSON.string(value, path: path) {
        case "Compress": return .compress
        case "Resize": return .resize
        case "Convert": return .convert
        case "SystemShortcut": return .systemShortcut
        case "TextReplace": return .textReplace
        case "TextTrim": return .textTrim
        case "Rename": return .rename
        case "Zip": return .zip
        case "Copy": return .copy
        case "Paste": return .paste
        case let other:
            throw MigrationError.unsupportedConversion("unknown v1 workflow step kind \(other) at \(path)")
        }
    }

    private static func mapImageFormat(_ value: Any?, path: String) throws -> WorkflowImageFormat {
        switch try LegacyV1JSON.string(value, path: path) {
        case "Png": return .png
        case "Jpeg": return .jpeg
        case "Webp": return .webp
        case "Heic": return .heic
        case let other:
            throw MigrationError.unsupportedConversion("unknown v1 image format \(other) at \(path)")
        }
    }

    private static func mapOutputShape(_ value: Any?, path: String) throws -> WorkflowImageOutputShape {
        switch try LegacyV1JSON.string(value, path: path) {
        case "FollowSource": return .followSource
        case "Image": return .image
        case "File": return .file
        case let other:
            throw MigrationError.unsupportedConversion("unknown v1 output shape \(other) at \(path)")
        }
    }

    fileprivate static func mapContentType(_ value: Any?, path: String) throws -> WorkflowContentType {
        switch try LegacyV1JSON.string(value, path: path) {
        case "Any": return .any
        case "Text": return .text
        case "Image": return .image
        case "Files": return .files
        case let other:
            throw MigrationError.unsupportedConversion("unknown v1 content type \(other) at \(path)")
        }
    }

    private static func mapShortcut(_ raw: Any?, path: String) throws -> WorkflowHotKey {
        let shortcut = try LegacyV1JSON.object(
            raw,
            path: path,
            required: ["key_code", "modifiers"]
        )
        let keyCode = try LegacyV1JSON.uint64(
            shortcut["key_code"], path: path + ".key_code", maximum: UInt64(UInt16.max)
        )
        let modifiers = try LegacyV1JSON.uint64(shortcut["modifiers"], path: path + ".modifiers")
        guard keyCode <= 127 else {
            throw MigrationError.unsupportedConversion("v1 shortcut key code is outside the v1 range at \(path)")
        }
        let knownMask: UInt64 = 0x20000 | 0x40000 | 0x80000 | 0x100000
        guard modifiers & ~knownMask == 0, modifiers & 0x1C0000 != 0 else {
            throw MigrationError.unsupportedConversion("v1 shortcut modifiers are not a supported chord at \(path)")
        }
        if keyCode == 9 && modifiers == 0x100000 {
            throw MigrationError.unsupportedConversion("v1 shortcut is plain Command-V at \(path)")
        }
        if keyCode == 53 && modifiers & 0x1C0000 == 0x1C0000 {
            throw MigrationError.unsupportedConversion("v1 shortcut collides with emergency reclaim at \(path)")
        }
        var mapped = WorkflowHotKeyModifiers()
        if modifiers & 0x100000 != 0 { mapped.insert(.command) }
        if modifiers & 0x20000 != 0 { mapped.insert(.shift) }
        if modifiers & 0x80000 != 0 { mapped.insert(.option) }
        if modifiers & 0x40000 != 0 { mapped.insert(.control) }
        return try WorkflowHotKey(keyCode: UInt32(keyCode), modifiers: mapped)
    }
}

// MARK: - Assembly

private struct LegacyWorkflowReviewDocument: Encodable {
    let schema = "deskfuse.legacy-migration.review.v1"
    let kind = "workflow"
    let source: String
    let activated = false
    let requiresUserActivation = true
    let localDeviceID: String?
    let catalog: WorkflowCatalogDocument?
    let automation: WorkflowAutomationDocument
    let shortcutCandidates: [LegacyWorkflowShortcutCandidate]
    let ruleCandidates: [LegacyWorkflowRuleCandidate]
    let blocked: [LegacyMigrationBlockedItem]
    let fieldMappings: [LegacyFieldMapping]
    let partial: Bool
    let issues: [MigrationConversionIssue]
}

private struct LegacyWorkflowSidecar: Encodable {
    let schema = "deskfuse.legacy-migration.sidecar.v1"
    let kind = "workflow"
    let activated = false
    let requiresUserActivation = true
    let source: String
    let legacyLocalDeviceID: String?
    let shortcuts: [LegacyWorkflowShortcutCandidate]
    let rules: [LegacyWorkflowRuleCandidate]
    let blocked: [LegacyMigrationBlockedItem]
    let fieldMappings: [LegacyFieldMapping]
    let issues: [MigrationConversionIssue]
}

private struct WorkflowAssembly {
    let source: LegacyWorkflowSource
    let localDeviceID: String?
    let legacyLocalDeviceID: String?
    var catalog: WorkflowCatalog?
    var rules: [WorkflowAutomationRule] = []
    var hotKeys: [WorkflowAutomationHotKeyBinding] = []
    var grants: [WorkflowAutomationRemoteGrant] = []
    var shortcutCandidates: [LegacyWorkflowShortcutCandidate] = []
    var ruleCandidates: [LegacyWorkflowRuleCandidate] = []
    var blocked: [LegacyMigrationBlockedItem] = []
    var mappings: [LegacyFieldMapping] = []
    var issues: [MigrationConversionIssue] = []
    var usedHotKeyCombinations: Set<String> = []
    var partial = false

    mutating func note(_ field: String, _ reason: String) {
        issues.append(MigrationConversionIssue(field: field, severity: .note, reason: reason))
    }

    mutating func block(
        _ source: String,
        _ reason: String,
        severity: MigrationConversionIssue.Severity
    ) {
        blocked.append(LegacyMigrationBlockedItem(source: source, reason: reason, severity: severity))
        issues.append(MigrationConversionIssue(field: source, severity: severity, reason: reason))
        partial = true
    }

    mutating func addCommonFieldMappings() {
        mappings.append(contentsOf: [
            LegacyFieldMapping(source: "id", target: "WorkflowDefinition.id", status: .carried),
            LegacyFieldMapping(source: "name", target: "WorkflowDefinition.name", status: .carried),
            LegacyFieldMapping(source: "enabled", target: "WorkflowDefinition.enabled", status: .carried),
            LegacyFieldMapping(source: "input_type", target: "WorkflowDefinition.inputType", status: .carried),
            LegacyFieldMapping(source: "steps", target: "WorkflowDefinition.steps", status: .carried),
            LegacyFieldMapping(source: "steps[].kind", target: "WorkflowStep.kind", status: .carried),
            LegacyFieldMapping(source: "steps[].quality", target: "WorkflowStep.quality", status: .carried),
            LegacyFieldMapping(source: "steps[].target_bytes", target: "WorkflowStep.targetBytes", status: .carried),
            LegacyFieldMapping(source: "steps[].max_edge", target: "WorkflowStep.maxEdge", status: .carried),
            LegacyFieldMapping(source: "steps[].scale_percent", target: "WorkflowStep.scalePercent", status: .carried),
            LegacyFieldMapping(source: "steps[].format", target: "WorkflowStep.format", status: .carried),
            LegacyFieldMapping(source: "steps[].shortcut_id", target: "WorkflowStep.shortcutID", status: .partial),
            LegacyFieldMapping(source: "steps[].shortcut_name", target: "WorkflowStep.shortcutName", status: .carried),
            LegacyFieldMapping(source: "steps[].output_shape", target: "WorkflowStep.outputShape", status: .carried),
            LegacyFieldMapping(source: "steps[].shortcut_output", target: "WorkflowStep.shortcutOutput", status: .carried),
            LegacyFieldMapping(source: "steps[].find", target: "WorkflowStep.find", status: .carried),
            LegacyFieldMapping(source: "steps[].replacement", target: "WorkflowStep.replacement", status: .carried),
            LegacyFieldMapping(source: "steps[].prefix", target: "WorkflowStep.prefix", status: .carried),
            LegacyFieldMapping(source: "steps[].suffix", target: "WorkflowStep.suffix", status: .carried),
            LegacyFieldMapping(
                source: "shortcut",
                target: "WorkflowAutomationRule(trigger: .hotKey) + WorkflowAutomationHotKeyBinding",
                status: .carriedWithNote,
                reason: "workflow-level shortcut has no v2 workflow field; it becomes a disabled hot-key rule"
            ),
        ])
        mappings.append(LegacyFieldMapping(
            source: "steps[].shortcut_id (native identifier)",
            target: "migration/v1-workflow-sidecar.json",
            status: .unsupported,
            reason: "a v1 Shortcuts identifier is local evidence; a person must bind it on this Mac"
        ))
    }

    mutating func addHotKeyRules(
        _ shortcuts: [(definition: WorkflowDefinition, shortcut: WorkflowHotKey, legacyEnabled: Bool)]
    ) {
        for entry in shortcuts.sorted(by: { $0.definition.id < $1.definition.id }) {
            let ruleID = "legacy-hotkey:" + entry.definition.id
            let combination = "\(entry.shortcut.keyCode):\(entry.shortcut.modifiers.rawValue)"
            guard !rules.contains(where: { $0.id == ruleID }) else {
                block(
                    "workflow \(entry.definition.id).shortcut",
                    "generated hot-key rule id collides with an existing rule",
                    severity: .unsupported
                )
                continue
            }
            guard usedHotKeyCombinations.insert(combination).inserted else {
                block(
                    "workflow \(entry.definition.id).shortcut",
                    "another migrated workflow uses the same \(entry.shortcut.displayName) chord",
                    severity: .unsupported
                )
                continue
            }
            let rule = WorkflowAutomationRule(
                id: ruleID,
                name: boundedName("热键 · \(entry.definition.name)", fallback: "legacy hotkey \(entry.definition.id)"),
                trigger: .hotKey,
                actions: [WorkflowAutomationAction(workflowID: entry.definition.id)],
                isEnabled: false,
                order: 0
            )
            do {
                let binding = try WorkflowAutomationHotKeyBinding(
                    id: "legacy-hotkey-binding:" + entry.definition.id,
                    ruleID: ruleID,
                    hotKey: entry.shortcut,
                    isEnabled: false
                )
                rules.append(rule)
                hotKeys.append(binding)
                ruleCandidates.append(LegacyWorkflowRuleCandidate(
                    automationRuleID: ruleID,
                    workflowID: entry.definition.id,
                    trigger: .hotKey,
                    legacySenderID: nil,
                    legacyTargetID: nil,
                    legacyEnabled: entry.legacyEnabled,
                    order: 0,
                    contentTypes: []
                ))
            } catch {
                block(
                    "workflow \(entry.definition.id).shortcut",
                    "could not build a v2 hot-key binding",
                    severity: .unsupported
                )
            }
        }
    }

    mutating func addLegacyRule(
        _ raw: Any?,
        path: String,
        workflowNames: [String: String],
        availableWorkflowIDs: Set<String>?
    ) throws {
        let rule = try LegacyV1JSON.object(
            raw,
            path: path,
            required: [
                "id", "enabled", "sender_id", "target_id", "content_type",
                "workflow_id", "position",
            ]
        )
        let id = try LegacyV1JSON.string(rule["id"], path: path + ".id")
        let enabled = try LegacyV1JSON.bool(rule["enabled"], path: path + ".enabled")
        let sender = try LegacyV1JSON.string(rule["sender_id"], path: path + ".sender_id")
        let target = try LegacyV1JSON.string(rule["target_id"], path: path + ".target_id")
        let workflowID = try LegacyV1JSON.string(rule["workflow_id"], path: path + ".workflow_id")
        let position = try LegacyV1JSON.uint64(
            rule["position"], path: path + ".position", maximum: UInt64(UInt32.max)
        )
        let contentType = try LegacyWorkflowConverter.mapContentType(
            rule["content_type"], path: path + ".content_type"
        )
        guard WorkflowIdentifierRules.isValid(id),
              WorkflowIdentifierRules.isValid(workflowID),
              WorkflowIdentifierRules.isValid(sender) else {
            throw MigrationError.unsupportedConversion("invalid v1 workflow rule identifiers at \(path)")
        }

        guard target.isEmpty || target == legacyLocalDeviceID else {
            block(
                path,
                "rule targets v1 device \(target); it cannot be activated on this Mac without evidence that this is the intended receiver",
                severity: .unsupported
            )
            return
        }
        if let availableWorkflowIDs,
           !availableWorkflowIDs.contains(workflowID) {
            block(
                path,
                "rule references workflow \(workflowID), which is absent or tombstoned in the converted catalog",
                severity: .unsupported
            )
            return
        }
        guard !rules.contains(where: { $0.id == id }) else {
            block(path, "automation rule id \(id) collides with a converted hot-key rule", severity: .unsupported)
            return
        }

        let conditions = WorkflowAutomationConditions(
            contentTypes: contentType == .any ? [] : [contentType]
        )
        let name = boundedName(
            "迁移规则 · \(workflowNames[workflowID] ?? workflowID)",
            fallback: "legacy rule \(id)"
        )
        let converted = WorkflowAutomationRule(
            id: id,
            name: name,
            trigger: .remote,
            conditions: conditions,
            actions: [WorkflowAutomationAction(workflowID: workflowID)],
            isEnabled: false,
            order: UInt32(position)
        )
        rules.append(converted)
        issues.append(MigrationConversionIssue(
            field: path,
            severity: .note,
            reason: "v1 shared rules no longer have verifiable execution code in this repository; review the sender/target meaning before activation. The v2 rule is disabled and a remote grant is issued only from an explicit peer/session choice."
        ))
        ruleCandidates.append(LegacyWorkflowRuleCandidate(
            automationRuleID: id,
            workflowID: workflowID,
            trigger: .remote,
            legacySenderID: sender,
            legacyTargetID: target,
            legacyEnabled: enabled,
            order: UInt32(position),
            contentTypes: conditions.contentTypes
        ))
        mappings.append(LegacyFieldMapping(
            source: path + ".sender_id",
            target: "explicit v1-to-v2 peer binding at activation",
            status: .blocked,
            reason: "v1 sender identity is not a v2 pin and cannot grant remote execution"
        ))
    }

    func finish() throws -> LegacyWorkflowConversion {
        let document: WorkflowAutomationDocument
        do {
            document = try WorkflowAutomationDocument(rules: rules, hotKeys: hotKeys, grants: grants)
        } catch let error as WorkflowAutomationError {
            throw MigrationError.unsupportedConversion(
                "converted automation does not form a valid v2 document: \(error)"
            )
        }
        return LegacyWorkflowConversion(
            source: source,
            catalog: catalog,
            automation: document,
            shortcutCandidates: shortcutCandidates.sorted {
                $0.workflowID == $1.workflowID
                    ? $0.stepIndex < $1.stepIndex
                    : $0.workflowID < $1.workflowID
            },
            ruleCandidates: ruleCandidates,
            blocked: blocked,
            fieldMappings: mappings,
            issues: issues,
            isPartial: partial,
            legacyLocalDeviceID: legacyLocalDeviceID
        )
    }
}

private func boundedName(_ value: String, fallback: String) -> String {
    var name = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty { name = fallback }
    if name.count > WorkflowLimits.maximumNameCharacters {
        name = String(name.prefix(WorkflowLimits.maximumNameCharacters))
    }
    while name.utf8.count > 1024 { name.removeLast() }
    return name.trimmingCharacters(in: .whitespacesAndNewlines)
}

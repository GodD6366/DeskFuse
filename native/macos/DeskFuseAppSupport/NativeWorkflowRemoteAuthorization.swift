import DeskFuseCore
import Foundation

/// Receiver-side authorization helpers. A grant is always created by an
/// explicit local action on this Mac and is bound to one authenticated
/// peer/session/generation. Nothing here imports a grant from the peer.
@MainActor
public enum NativeWorkflowRemoteAuthorization {
    public enum AuthorizationError: Error, Equatable, Sendable {
        case unavailable
        case noEnabledRules
        case noSession
    }

    /// Rules a person may allow a remote request to run. Only already-enabled
    /// rules whose trigger is `.remote` qualify; a remote request can never
    /// enable or create a rule.
    public static func eligibleRules(
        _ controller: NativeWorkflowAutomationController
    ) async throws -> [WorkflowAutomationRule] {
        try await controller.loadDocument()
        let snapshot = await controller.snapshot()
        return snapshot.rules
            .filter { $0.isEnabled && $0.trigger == .remote }
            .sorted { left, right in
                left.order == right.order
                    ? left.id.utf8.lexicographicallyPrecedes(right.id.utf8)
                    : left.order < right.order
            }
    }

    /// Grants every currently enabled `.remote` rule for exactly this binding.
    /// Replaces any older generation for the same peer/session.
    public static func grantAll(
        _ controller: NativeWorkflowAutomationController,
        peerID: String,
        sessionID: String,
        generation: UInt64
    ) async throws -> WorkflowAutomationRemoteGrant? {
        let rules = try await eligibleRules(controller)
        guard !rules.isEmpty else { return nil }
        return try await controller.grantRemoteTrigger(
            peerID: peerID,
            sessionID: sessionID,
            generation: generation,
            ruleIDs: Set(rules.map(\.id))
        )
    }

    public static func currentGrant(
        _ controller: NativeWorkflowAutomationController,
        peerID: String,
        sessionID: String,
        generation: UInt64
    ) async -> WorkflowAutomationRemoteGrant? {
        try? await controller.loadDocument()
        let snapshot = await controller.snapshot()
        return snapshot.grants.first {
            $0.peerID == peerID
                && $0.sessionID == sessionID
                && $0.generation == generation
        }
    }

    /// Removes every grant bound to this peer/session. Called when the person
    /// turns remote triggering off and when the connection closes.
    public static func revoke(
        _ controller: NativeWorkflowAutomationController,
        peerID: String,
        sessionID: String
    ) async throws {
        try await controller.loadDocument()
        let snapshot = await controller.snapshot()
        let matches = snapshot.grants.filter {
            $0.peerID == peerID && $0.sessionID == sessionID
        }
        for grant in matches {
            try await controller.revokeRemoteGrant(id: grant.id)
        }
    }

    public static func descriptors(
        rules: [WorkflowAutomationRule]
    ) -> [WorkflowRemoteRuleDescriptor] {
        rules.prefix(WorkflowRemoteLimits.maximumAvailableRules).compactMap { rule in
            try? WorkflowRemoteRuleDescriptor(id: rule.id, name: rule.name)
        }
    }
}

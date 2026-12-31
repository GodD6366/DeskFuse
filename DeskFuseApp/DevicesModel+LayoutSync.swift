import AppKit
import DeskFuseAppSupport
import DeskFuseCore
import Foundation

extension ScreenLayout {
    func matchesDisplays(of fingerprint: String, _ inventory: [InputDisplayDescriptor]) -> Bool {
        let group = displays(of: fingerprint)
        return !group.isEmpty && group.count == inventory.count && inventory.allSatisfy { descriptor in
            group.contains { $0.key.displayID == descriptor.id && $0.nativeBounds == descriptor.bounds }
        }
    }
}

extension DevicesModel {
    // Preserve first-use handoff without overriding either explicit membership list.
    var implicitLayoutPeer: String? {
        guard freeHandoffEnabled, let env = inputEnvironment, let peer = env.controlledByPeer,
              let prefs = runtime?.preferences, !prefs.hasExplicitScreenIncludedPeers(forSceneKey: currentInputSceneStorageKey),
              !prefs.hasExplicitScreenIncludedPeers(forSceneKey: nil),
              env.sameDeskPeers.contains(peer), sessionForFingerprint(peer)?.inputPeerLinkLocality != .remoteTunnel else { return nil }
        return peer
    }

    private func layoutPeerReady(_ peer: DevicesPeerSession) -> Bool {
        guard !stopping, !inputEmergencyPaused, connectionBlocks.isEmpty,
              runtime?.preferences.isFeatureEnabled(.input) == true,
              peer.screenLayoutSyncAvailable, !peer.isLockScreenConnection, peer.inputAvailable,
              peer.inputPeerLinkLocality != .remoteTunnel,
              let env = inputEnvironment, !env.pendingTransition, !env.receiverPausedByUser,
              !env.peerReceiverPaused.contains(peer.id.fingerprint), env.sameDeskPeers.contains(peer.id.fingerprint),
              peers.contains(where: { $0.deviceID == peer.id }) else { return false }
        return true
    }

    func canSendScreenLayout(to peer: DevicesPeerSession) -> Bool {
        guard layoutPeerReady(peer), !peer.inputRemoteDisplays.isEmpty else { return false }
        return (freeHandoffEnabled || canConfigureInputLayout) && isPeerIncludedInScreenLayout(peer.id.fingerprint)
    }

    // A first-use neighbor can already be visible and editable without being
    // saved. Never promote it or reinstate an explicitly removed peer.
    func canSendLayoutPreview(to peer: DevicesPeerSession) -> Bool {
        if canSendScreenLayout(to: peer) { return true }
        return layoutPeerReady(peer) && temporaryHandoffNeighbor === peer &&
            runtime?.preferences.wasRemovedFromScreenLayout(peer.id.fingerprint, sceneKey: currentInputSceneStorageKey) == false
    }

    func canReceiveLayoutPreview(from peer: DevicesPeerSession) -> Bool {
        guard !gameActive, peer.layoutPreviewAvailable else { return false }
        if freeHandoffEnabled { return canSendLayoutPreview(to: peer) }
        return layoutPeerReady(peer) && !canConfigureInputLayout && inputEnvironment?.controlledByPeer == peer.id.fingerprint
    }

    private func canReceiveScreenLayout(from peer: DevicesPeerSession) -> Bool {
        guard layoutPeerReady(peer) else { return false }
        let sender = peer.id.fingerprint
        if !freeHandoffEnabled { return !canConfigureInputLayout && inputEnvironment?.controlledByPeer == sender }
        if isPeerIncludedInScreenLayout(sender) { return true }
        // Only an authenticated sender's own layout containing this Mac can
        // introduce the pair. Other devices named in it never gain membership.
        return peer.inputEnvironmentAvailable &&
            runtime?.preferences.wasRemovedFromScreenLayout(sender, sceneKey: currentInputSceneStorageKey) == false
    }

    // A provisional row built from overlapping Windows input origins is not
    // authoritative. Wait for the actual multi-monitor frames from that peer.
    private func needsNativePlacement(_ peer: DevicesPeerSession, in layout: ScreenLayout) -> Bool {
        guard layout.revision == 1, !usesArbitraryScreenLayout else { return false }
        let bounds = peer.inputRemoteDisplays.map(\.bounds)
        return bounds.indices.contains { index in
            let a = bounds[index]
            return bounds[..<index].contains { b in
                a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height
            }
        }
    }

    func broadcastScreenLayout(_ layout: ScreenLayout, receivedFrom source: DevicesPeerSession? = nil) {
        guard routingLayoutScene == currentInputSceneKey, showsInputLayout,
              freeHandoffEnabled || usesArbitraryScreenLayout else { return }
        let recipients = sessions.filter {
            canSendScreenLayout(to: $0) && !layout.displays(of: $0.id.fingerprint).isEmpty &&
                !needsNativePlacement($0, in: layout)
        }
        guard !recipients.isEmpty,
              let shared = try? layout.filteringPeers(Set(recipients.map(\.id.fingerprint))) else { return }
        for peer in recipients {
            peer.sendScreenLayout(shared, scene: currentInputSceneKey, alreadyReceived: peer === source)
        }
    }

    func receiveRemoteScreenLayout(_ payload: Data, revision: UInt64, from peer: DevicesPeerSession) {
        guard canReceiveScreenLayout(from: peer), let identity,
              revision > 0, revision <= UInt64(Date().timeIntervalSince1970 * 1000) + 86_400_000,
              let remote = try? ScreenLayoutStore.decode(payload), remote.localDevice == peer.id.fingerprint,
              !remote.displays(of: identity.deviceID.fingerprint).isEmpty else { return }
        let scene = currentInputSceneKey
        if let pending = peer.pendingScreenLayout, pending.scene == scene, pending.layout.revision > revision { return }
        // Older peers used a distinct envelope revision. Only that version orders edits.
        guard let layout = try? remote.retargeted(toLocalDevice: identity.deviceID, revision: revision) else { return }
        peer.pendingScreenLayout = (scene, layout)
        synchronizeScreenLayouts()
    }

    private func canApplyLayout(from peer: DevicesPeerSession) -> Bool {
        // Old explicit lists cannot tell a previously removed peer from a new
        // one. Require an actual authorized input session before filling that gap.
        if freeHandoffEnabled, !isPeerIncludedInScreenLayout(peer.id.fingerprint),
           runtime?.preferences.needsActiveScreenShareForFirstJoin(sceneKey: currentInputSceneStorageKey) == true,
           peer.receivedInputScene != currentInputSceneKey { return false }
        // An incoming lease injects into a physical display. It can remain open
        // indefinitely while the pointer rests here, without using routingLayout.
        if receiveOwner != nil || peer.inputLeaseActive {
            guard freeHandoffEnabled, receiveOwner === peer, peer.inputLeaseActive,
                  peer.canYieldToLocalInput else { return false }
        }
        return canChangeLocalInput && !fileDragSource.isActive && !inputControlling &&
            controlSession == nil && inputCleanup == nil && layoutLoad == nil && layoutController?.model.busy != true &&
            NSEvent.pressedMouseButtons & 1 == 0 &&
            !sessions.contains { $0.inputReleasePending || ($0 !== peer && $0.inputLeaseActive) }
    }

    /// Called on receipt, after topology load, and by the existing environment tick.
    func synchronizeScreenLayouts() {
        let scene = currentInputSceneKey
        for peer in sessions {
            if !canSendScreenLayout(to: peer) { peer.resetScreenLayoutOffer() }
            guard canReceiveScreenLayout(from: peer) else {
                peer.pendingScreenLayout = nil
                peer.receivedInputScene = nil
                continue
            }
            if peer.pendingScreenLayout?.scene != scene { peer.pendingScreenLayout = nil }
            if freeHandoffEnabled, receiveOwner === peer, peer.inputLeaseActive {
                peer.receivedInputScene = scene
            } else if peer.receivedInputScene != scene || !freeHandoffEnabled {
                peer.receivedInputScene = nil
            }
        }
        guard !stopping, !savingLayoutMove, layoutLoad == nil,
              routingLayoutScene == scene, let current = routingLayout else { return }
        for peer in sessions {
            guard let pending = peer.pendingScreenLayout, !peer.inputRemoteDisplays.isEmpty else { continue }
            let remote = pending.layout
            let sender = peer.id.fingerprint
            let joining = freeHandoffEnabled && !isPeerIncludedInScreenLayout(sender)
            // A saved revision for this Mac alone (or for another pair) says
            // nothing about the position of a screen that has never joined.
            if remote.revision < current.revision && !joining {
                peer.pendingScreenLayout = nil
                peer.allowScreenLayoutReply(scene: scene, revision: current.revision)
                continue
            }
            guard canApplyLayout(from: peer) else { continue }
            do {
                let updated = try mergeScreenLayout(remote, from: peer, current: current)
                if updated == current && !joining {
                    peer.pendingScreenLayout = nil
                    continue
                }
                if !joining, remote.revision == current.revision, sender < current.localDevice,
                   !current.displays(of: sender).isEmpty, !needsNativePlacement(peer, in: current) {
                    peer.pendingScreenLayout = nil
                    peer.allowScreenLayoutReply(scene: scene, revision: current.revision)
                    continue
                }
                savingLayoutMove = true
                let store = arbitraryLayoutStore(for: scene)
                Task { [weak self, weak peer] in
                    guard let self else { return }
                    defer { self.savingLayoutMove = false }
                    guard let peer else { return }
                    // A new lease, another edit or a scene change can race disk I/O.
                    // Leave the pending update queued while input is in use.
                    @MainActor func canApply() -> Bool {
                        self.canApplyLayout(from: peer) && self.currentInputSceneKey == scene && self.routingLayoutScene == scene &&
                            self.routingLayout == current && peer.pendingScreenLayout?.layout == remote &&
                            self.canReceiveScreenLayout(from: peer) &&
                            joining == (self.freeHandoffEnabled && !self.isPeerIncludedInScreenLayout(sender))
                    }
                    guard canApply() else { return }
                    do {
                        try await store.save(updated)
                        guard canApply() else { return }
                        if joining, !self.includeInCurrentScreenLayout(sender) {
                            self.recordDiagnostic("screen layout membership could not be saved")
                            return
                        }
                        peer.pendingScreenLayout = nil
                        self.layoutUndo.removeAll()
                        self.layoutRedo.removeAll()
                        self.layoutHistoryRevision = nil
                        self.routingLayout = updated
                        self.usesArbitraryScreenLayout = true
                        self.activeLayoutDisplay = nil
                        self.boundaryPoint = nil
                        self.layoutController?.model.apply(updated)
                        self.layoutController?.model.setUnavailable(self.unavailableLayoutDisplays(updated))
                        self.alignLegacyScreenSides(updated)
                        self.syncFreeHandoffMonitor()
                        self.broadcastScreenLayout(updated, receivedFrom: updated.revision == remote.revision ? peer : nil)
                        if joining { self.tickInputEnvironment() }
                    } catch {
                        self.recordDiagnostic("screen layout save failed: \(error)")
                    }
                }
                return
            } catch {
                peer.pendingScreenLayout = nil
                recordDiagnostic("screen layout sync ignored: \(error)")
            }
        }
        broadcastScreenLayout(current)
    }

    private func mergeScreenLayout(_ incoming: ScreenLayout, from sender: DevicesPeerSession,
                                   current: ScreenLayout) throws -> ScreenLayout {
        let online = sessions.filter {
            $0.mainActive && !$0.inputRemoteDisplays.isEmpty && $0.inputPeerLinkLocality != .remoteTunnel &&
                inputEnvironment?.sameDeskPeers.contains($0.id.fingerprint) == true &&
                ($0 === sender || isPeerIncludedInScreenLayout($0.id.fingerprint))
        }
        let inventories = try online.map { try ScreenLayoutPeerDisplays(device: $0.id, displays: $0.inputRemoteDisplays) }
        let allowed = Set(inventories.filter {
            // Never let an older invitation reposition the rest of this desk.
            ($0.device == sender.id || incoming.revision >= current.revision) &&
                incoming.matchesDisplays(of: $0.device.fingerprint, $0.displays)
        }.map(\.device.fingerprint))
        let shared = try incoming.filteringPeers(allowed)
        guard let identity, let anchor = current.localDisplays.first, let incomingAnchor = shared.display(anchor.key),
              incoming.matchesDisplays(of: current.localDevice, inputLocalDisplays), allowed.contains(sender.id.fingerprint)
        else { throw ScreenLayoutError.noAvailablePlacement }

        // A two-device peer can use a different origin. Align on our screen and keep
        // other devices in place, letting the composer reattach only colliding groups.
        let dx = anchor.frame.x - incomingAnchor.frame.x
        let dy = anchor.frame.y - incomingAnchor.frame.y
        var displays = try shared.displays.map { try $0.withFrame($0.frame.translated(dx: dx, dy: dy)) }
        for group in current.peers where !group.isLocal && isPeerIncludedInScreenLayout(group.deviceFingerprint)
            && shared.displays(of: group.deviceFingerprint).isEmpty {
            let others = current.displays(of: group.deviceFingerprint)
            if !others.contains(where: { other in displays.contains { $0.frame.intersects(other.frame) } }) {
                displays.append(contentsOf: others)
            }
        }
        let seed = try shared.updatingDisplays(displays, revision: incoming.revision)
        // Reserve the incoming positions before attaching any displaced local groups.
        let ordered = inventories.filter { allowed.contains($0.device.fingerprint) } +
            inventories.filter { !allowed.contains($0.device.fingerprint) }
        let merged = try NativeScreenLayout.compose(localDevice: identity.deviceID, localDisplays: inputLocalDisplays,
            peers: ordered, saved: seed, preferredSide: primarySession?.remoteScreenSide)
        let disconnected = Set(merged.diagnostics().disconnectedDisplays)
        guard merged.displays(of: sender.id.fingerprint).contains(where: { !disconnected.contains($0.key) })
        else { throw ScreenLayoutError.noAvailablePlacement }
        return try merged.updatingDisplays(merged.displays, revision: max(incoming.revision, current.revision))
    }

    func alignLegacyScreenSides(_ layout: ScreenLayout) {
        let seams = layout.allSeams().filter { $0.source.deviceFingerprint == layout.localDevice }
        restoringScreenLayout = true
        defer { restoringScreenLayout = false }
        for peer in sessions where peer.mainActive {
            guard let seam = seams.first(where: { $0.target.deviceFingerprint == peer.id.fingerprint }),
                  let side = ScreenSide(rawValue: seam.sourceEdge.rawValue), peer.remoteScreenSide != side else { continue }
            peer.remoteScreenSide = side
        }
    }
}

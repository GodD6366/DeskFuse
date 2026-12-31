import Foundation

/// One peer's current display inventory.
public struct ScreenLayoutPeerDisplays: Equatable, Sendable {
    public let device: DeviceID
    public let displays: [InputDisplayDescriptor]

    public init(device: DeviceID, displays: [InputDisplayDescriptor]) throws {
        guard !displays.isEmpty else {
            throw ScreenLayoutError.emptyPeerDisplays(device.fingerprint)
        }
        guard displays.count <= ScreenLayoutLimits.maximumDisplaysPerDevice else {
            throw ScreenLayoutError.tooManyDisplaysPerDevice(
                device: device.fingerprint,
                limit: ScreenLayoutLimits.maximumDisplaysPerDevice
            )
        }
        let keys = try displays.map { try ScreenLayoutDisplayKey(device: device, displayID: $0.id) }
        guard Set(keys).count == keys.count else {
            throw ScreenLayoutError.duplicateDisplay(keys.first { key in
                keys.filter { $0 == key }.count > 1
            } ?? keys[0])
        }
        self.device = device
        self.displays = displays
    }
}

/// Merges native display inventories into a persisted, editable layout.
///
/// Saved frames win. New local displays inherit their native relative offset.
/// New peer displays are attached as one rigid group to an anchor display,
/// touching it exactly so the shared edge is routable. Nothing here reads CG
/// state or starts input; callers pass the descriptors they already have.
public enum ScreenLayoutComposer {
    public static func compose(
        localDevice: DeviceID,
        localDisplays: [InputDisplayDescriptor],
        peers: [ScreenLayoutPeerDisplays],
        saved: ScreenLayout? = nil,
        preferredSide: ScreenSide? = nil,
        anchor: ScreenLayoutDisplayKey? = nil
    ) throws -> ScreenLayout {
        guard !localDisplays.isEmpty else {
            throw ScreenLayoutError.missingLocalDisplay(device: localDevice.fingerprint)
        }
        guard localDisplays.count <= ScreenLayoutLimits.maximumDisplaysPerDevice else {
            throw ScreenLayoutError.tooManyDisplaysPerDevice(
                device: localDevice.fingerprint,
                limit: ScreenLayoutLimits.maximumDisplaysPerDevice
            )
        }
        let localKeys = try localDisplays.map {
            try ScreenLayoutDisplayKey(device: localDevice, displayID: $0.id)
        }
        if let duplicate = localKeys.first(where: { key in
            localKeys.filter { $0 == key }.count > 1
        }) {
            throw ScreenLayoutError.duplicateDisplay(duplicate)
        }
        guard peers.count + 1 <= ScreenLayoutLimits.maximumDevices else {
            throw ScreenLayoutError.tooManyDevices(limit: ScreenLayoutLimits.maximumDevices)
        }
        guard localDisplays.count + peers.reduce(0, { $0 + $1.displays.count })
            <= ScreenLayoutLimits.maximumDisplays else {
            throw ScreenLayoutError.tooManyDisplays(limit: ScreenLayoutLimits.maximumDisplays)
        }
        var peerDevices = Set<String>()
        var activeDeviceKeys: [String: Set<ScreenLayoutDisplayKey>] = [
            localDevice.fingerprint: Set(localKeys)
        ]
        var currentKeys = Set(localKeys)
        for peer in peers {
            guard peer.device != localDevice else {
                throw ScreenLayoutError.unexpectedLocalDevice(peer.device.fingerprint)
            }
            guard peerDevices.insert(peer.device.fingerprint).inserted else {
                throw ScreenLayoutError.duplicatePeerDevice(peer.device.fingerprint)
            }
            var peerKeys = Set<ScreenLayoutDisplayKey>()
            for display in peer.displays {
                let key = try ScreenLayoutDisplayKey(device: peer.device, displayID: display.id)
                peerKeys.insert(key)
                currentKeys.insert(key)
            }
            activeDeviceKeys[peer.device.fingerprint] = peerKeys
        }

        let base = saved?.localDevice == localDevice.fingerprint ? saved : nil
        let savedDisplays = base?.displays ?? []
        var generation = base?.revision ?? 0

        // 1. Rebuild local displays as one rigid group strictly following their current
        // native macOS relative positions. Never split local physical monitors apart.
        let localNativeMinX = localDisplays.map(\.bounds.x).min() ?? 0
        let localNativeMinY = localDisplays.map(\.bounds.y).min() ?? 0
        let savedLocalByID: [String: ScreenLayoutDisplay] = Dictionary(
            uniqueKeysWithValues: savedDisplays
                .filter { $0.key.deviceFingerprint == localDevice.fingerprint }
                .map { ($0.key.displayID, $0) }
        )
        let localAnchorPair: (descriptor: InputDisplayDescriptor, saved: ScreenLayoutDisplay)? = localDisplays
            .sorted { $0.id < $1.id }
            .compactMap { descriptor in
                savedLocalByID[descriptor.id].map { (descriptor, $0) }
            }
            .first
        // Keep the user's scale when this computer becomes the local side of a
        // shared edit. Native origins and extents must use the same multiplier.
        let scale = localAnchorPair?.saved.layoutScale ?? 1
        let localOffsetX = localAnchorPair.map { $0.saved.frame.minX - $0.descriptor.bounds.x * scale } ?? -localNativeMinX
        let localOffsetY = localAnchorPair.map { $0.saved.frame.minY - $0.descriptor.bounds.y * scale } ?? -localNativeMinY

        let nativeChanged = localDisplays.contains { savedLocalByID[$0.id]?.nativeBounds != $0.bounds } ||
            peers.contains { peer in
                let group = base?.displays(of: peer.device.fingerprint) ?? []
                return peer.displays.contains { descriptor in
                    !group.contains { $0.key.displayID == descriptor.id && $0.nativeBounds == descriptor.bounds }
                }
            }
        let oldContacts = nativeChanged ? base?.allSeams() ?? [] : []
        var placed: [ScreenLayoutDisplayKey: ScreenLayoutDisplay] = [:]
        for descriptor in localDisplays {
            let key = try ScreenLayoutDisplayKey(device: localDevice, displayID: descriptor.id)
            let frame = try ScreenLayoutRect(
                x: descriptor.bounds.x * scale + localOffsetX,
                y: descriptor.bounds.y * scale + localOffsetY,
                width: descriptor.bounds.width * scale,
                height: descriptor.bounds.height * scale
            )
            placed[key] = try ScreenLayoutDisplay(
                key: key,
                name: descriptor.name,
                role: .local,
                frame: frame,
                nativeBounds: descriptor.bounds
            )
        }
        generation &+= 1

        // 2. Rebuild each online peer's displays as one rigid group following its current
        // native relative positions. Keep its saved anchor if it doesn't overlap already-placed
        // devices; otherwise attach the whole peer group cleanly to the nearest open edge.
        for (index, peer) in peers.enumerated() {
            let peerSavedByID: [String: ScreenLayoutDisplay] = Dictionary(
                uniqueKeysWithValues: savedDisplays
                    .filter { $0.key.deviceFingerprint == peer.device.fingerprint }
                    .map { ($0.key.displayID, $0) }
            )
            // A mixed-DPI peer can have overlapping logical input origins. Use
            // its shared frames for placement, keeping injection bounds separate.
            let matchesInventory = peerSavedByID.count == peer.displays.count && peer.displays.allSatisfy {
                peerSavedByID[$0.id]?.nativeBounds == $0.bounds
            }
            let peerScale = peer.displays.compactMap { peerSavedByID[$0.id]?.layoutScale }.first ?? 1
            let frames = try peer.displays.map { descriptor in
                if matchesInventory, let saved = peerSavedByID[descriptor.id] { return saved.frame }
                let bounds = descriptor.bounds
                return try ScreenLayoutRect(x: bounds.x * peerScale, y: bounds.y * peerScale,
                                            width: bounds.width * peerScale, height: bounds.height * peerScale)
            }
            let peerMinX = frames.map(\.minX).min() ?? 0
            let peerMinY = frames.map(\.minY).min() ?? 0
            let overlapping = frames.indices.contains { index in
                frames[..<index].contains { $0.intersects(frames[index]) }
            }
            var nextX = 0.0
            let relativeFrames: [(InputDisplayDescriptor, ScreenLayoutRect)] = try zip(peer.displays, frames).map { descriptor, frame in
                // Before the first layout announcement, keep a valid temporary group.
                let relative = try ScreenLayoutRect(
                    x: overlapping ? nextX : frame.x - peerMinX,
                    y: overlapping ? 0 : frame.y - peerMinY,
                    width: frame.width, height: frame.height
                )
                nextX = relative.maxX
                return (descriptor, relative)
            }

            let peerAnchor = relativeFrames.sorted { $0.0.id < $1.0.id }.first { peerSavedByID[$0.0.id] != nil }
            var placedFromSaved = false
            if let (descriptor, relative) = peerAnchor, let savedAnchor = peerSavedByID[descriptor.id] {
                var dx = savedAnchor.frame.minX - relative.minX
                var dy = savedAnchor.frame.minY - relative.minY
                // A smaller desktop can leave a gap at an otherwise valid old origin.
                // Rejoin a surviving contact at the same fractions of both edges.
                let contacts = oldContacts.filter { seam in
                    seam.source.deviceFingerprint == peer.device.fingerprint && placed[seam.target] != nil &&
                        relativeFrames.contains { $0.0.id == seam.source.displayID }
                }
                if let seam = contacts.max(by: { $0.overlap.length < $1.overlap.length }),
                   let source = relativeFrames.first(where: { $0.0.id == seam.source.displayID })?.1,
                   let target = placed[seam.target]?.frame {
                    let a = (seam.overlap.middle - seam.sourceSpan.lower) / seam.sourceSpan.length
                    let b = (seam.overlap.middle - seam.targetSpan.lower) / seam.targetSpan.length
                    if seam.sourceEdge.isVertical {
                        dx = seam.sourceEdge == .left ? target.maxX - source.minX : target.minX - source.maxX
                        dy = target.minY + b * target.height - source.minY - a * source.height
                    } else {
                        dx = target.minX + b * target.width - source.minX - a * source.width
                        dy = seam.sourceEdge == .above ? target.maxY - source.minY : target.minY - source.maxY
                    }
                }
                let candidateDisplays: [ScreenLayoutDisplay] = try relativeFrames.map { descriptor, relative in
                    let key = try ScreenLayoutDisplayKey(device: peer.device, displayID: descriptor.id)
                    let frame = try relative.translated(dx: dx, dy: dy)
                    return try ScreenLayoutDisplay(
                        key: key,
                        name: descriptor.name,
                        role: .remote,
                        frame: frame,
                        nativeBounds: descriptor.bounds
                    )
                }
                let alreadyPlaced = Array(placed.values)
                if !candidateDisplays.contains(where: { overlapsAny($0.frame, in: alreadyPlaced) }) {
                    for display in candidateDisplays {
                        placed[display.key] = display
                    }
                    placedFromSaved = true
                }
            }

            if !placedFromSaved {
                let anchorKey = anchor.flatMap { placed[$0] }?.key
                    ?? placed.values.filter(\.isLocal).min { $0.key < $1.key }?.key
                    ?? placed.values.min { $0.key < $1.key }?.key
                guard let anchorKey, let anchorDisplay = placed[anchorKey] else {
                    throw ScreenLayoutError.noAvailablePlacement
                }
                let side = index == 0 ? preferredSide : nil
                let avoided = nativeOccupiedSides(of: anchorDisplay, localDisplays: localDisplays)
                let extent = placed.values.filter { currentKeys.contains($0.key) }
                guard let offset = place(
                    relative: relativeFrames.map(\.1),
                    among: Array(placed.values),
                    anchor: anchorDisplay.frame,
                    preferred: side,
                    avoided: avoided,
                    extent: Array(extent)
                ) else {
                    throw ScreenLayoutError.noAvailablePlacement
                }
                for (descriptor, relative) in relativeFrames {
                    let key = try ScreenLayoutDisplayKey(device: peer.device, displayID: descriptor.id)
                    let frame = try relative.translated(dx: offset.dx, dy: offset.dy)
                    placed[key] = try ScreenLayoutDisplay(
                        key: key,
                        name: descriptor.name,
                        role: .remote,
                        frame: frame,
                        nativeBounds: descriptor.bounds
                    )
                }
            }
            generation &+= 1
        }

        // 3. Preserve saved positions for offline peers not present in `peers`,
        // skipping any offline device that now collides with live local/peer displays.
        let offlineGroups = Dictionary(
            grouping: savedDisplays.filter { activeDeviceKeys[$0.key.deviceFingerprint] == nil },
            by: \.key.deviceFingerprint
        )
        for fingerprint in offlineGroups.keys.sorted() {
            guard let displays = offlineGroups[fingerprint], !displays.isEmpty else { continue }
            let alreadyPlaced = Array(placed.values)
            if !displays.contains(where: { overlapsAny($0.frame, in: alreadyPlaced) }) {
                for display in displays {
                    placed[display.key] = display
                }
            }
        }

        return try ScreenLayout(
            localDevice: localDevice,
            displays: Array(placed.values),
            revision: max(1, generation)
        )
    }

    private static func overlapsAny(_ frame: ScreenLayoutRect, in displays: [ScreenLayoutDisplay]) -> Bool {
        displays.contains { $0.frame.intersects(frame) }
    }

    private struct Offset {
        let dx: Double
        let dy: Double
    }

    private static func place(
        relative: [ScreenLayoutRect],
        among displays: [ScreenLayoutDisplay],
        anchor: ScreenLayoutRect,
        preferred: ScreenSide?,
        avoided: Set<ScreenSide>,
        extent: [ScreenLayoutDisplay]
    ) -> Offset? {
        guard !relative.isEmpty else { return nil }
        let groupMinX = relative.map(\.minX).min() ?? 0
        let groupMinY = relative.map(\.minY).min() ?? 0
        let groupMaxX = relative.map(\.maxX).max() ?? 0
        let groupMaxY = relative.map(\.maxY).max() ?? 0
        let width = groupMaxX - groupMinX
        let height = groupMaxY - groupMinY
        let frames = displays.map(\.frame)

        var attempts: [(ScreenLayoutRect, ScreenSide)] = []
        let outer = union(anchor, extent.map(\.frame))
        if let preferred, !avoided.contains(preferred) {
            attempts.append((anchor, preferred))
        }
        if let preferred {
            attempts.append((outer, preferred))
        }
        for side in [ScreenSide.right, .left, .below, .above]
            where side != preferred && !avoided.contains(side) {
            attempts.append((anchor, side))
        }
        for side in [ScreenSide.right, .left, .below, .above] where side != preferred {
            attempts.append((outer, side))
        }
        for (anchorFrame, side) in attempts {
            let dx: Double
            let dy: Double
            switch side {
            case .right:
                dx = anchorFrame.maxX - groupMinX
                dy = anchorFrame.middleY - height / 2 - groupMinY
            case .left:
                dx = anchorFrame.minX - groupMaxX
                dy = anchorFrame.middleY - height / 2 - groupMinY
            case .below:
                dx = anchorFrame.middleX - width / 2 - groupMinX
                dy = anchorFrame.maxY - groupMinY
            case .above:
                dx = anchorFrame.middleX - width / 2 - groupMinX
                dy = anchorFrame.minY - groupMaxY
            }
            let translated = relative.compactMap { try? $0.translated(dx: dx, dy: dy) }
            guard translated.count == relative.count else { continue }
            guard !translated.contains(where: { frame in frames.contains { $0.intersects(frame) } }) else {
                continue
            }
            return Offset(dx: dx, dy: dy)
        }
        return nil
    }

    /// Native local displays already own these physical edges; macOS will move
    /// onto them before any remote handoff. Default placement avoids them.
    private static func nativeOccupiedSides(
        of anchor: ScreenLayoutDisplay,
        localDisplays: [InputDisplayDescriptor]
    ) -> Set<ScreenSide> {
        guard anchor.isLocal else { return [] }
        let first = anchor.nativeBounds
        var sides = Set<ScreenSide>()
        for display in localDisplays where display.id != anchor.key.displayID {
            let second = display.bounds
            let overlapY = min(first.y + first.height, second.y + second.height) - max(first.y, second.y)
            let overlapX = min(first.x + first.width, second.x + second.width) - max(first.x, second.x)
            if overlapY > 0.01 {
                if abs(second.x - (first.x + first.width)) <= ScreenLayoutLimits.contactTolerance {
                    sides.insert(.right)
                }
                if abs(first.x - (second.x + second.width)) <= ScreenLayoutLimits.contactTolerance {
                    sides.insert(.left)
                }
            }
            if overlapX > 0.01 {
                if abs(second.y - (first.y + first.height)) <= ScreenLayoutLimits.contactTolerance {
                    sides.insert(.below)
                }
                if abs(first.y - (second.y + second.height)) <= ScreenLayoutLimits.contactTolerance {
                    sides.insert(.above)
                }
            }
        }
        return sides
    }

    private static func union(_ anchor: ScreenLayoutRect, _ frames: [ScreenLayoutRect]) -> ScreenLayoutRect {
        let minX = frames.map(\.minX).min().map { min($0, anchor.minX) } ?? anchor.minX
        let minY = frames.map(\.minY).min().map { min($0, anchor.minY) } ?? anchor.minY
        let maxX = frames.map(\.maxX).max().map { max($0, anchor.maxX) } ?? anchor.maxX
        let maxY = frames.map(\.maxY).max().map { max($0, anchor.maxY) } ?? anchor.maxY
        return (try? ScreenLayoutRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY))
            ?? anchor
    }
}

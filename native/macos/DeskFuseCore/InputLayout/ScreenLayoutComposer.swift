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
        var currentKeys = Set(localKeys)
        for peer in peers {
            guard peer.device != localDevice else {
                throw ScreenLayoutError.unexpectedLocalDevice(peer.device.fingerprint)
            }
            guard peerDevices.insert(peer.device.fingerprint).inserted else {
                throw ScreenLayoutError.duplicatePeerDevice(peer.device.fingerprint)
            }
            for display in peer.displays {
                currentKeys.insert(try ScreenLayoutDisplayKey(device: peer.device, displayID: display.id))
            }
        }

        let base = saved?.localDevice == localDevice.fingerprint ? saved : nil
        var existing: [ScreenLayoutDisplayKey: ScreenLayoutDisplay] = Dictionary(
            uniqueKeysWithValues: (base?.displays ?? []).map { ($0.key, $0) }
        )
        var generation = base?.revision ?? 0

        // Local displays keep their saved frames. A new local display is placed
        // at the same relative offset it already has in the native desktop.
        let nativeMinX = localDisplays.map(\.bounds.x).min() ?? 0
        let nativeMinY = localDisplays.map(\.bounds.y).min() ?? 0
        let savedLocal = (base?.displays ?? []).filter(\.isLocal)
        let localAnchorX = savedLocal.min { $0.nativeBounds.x < $1.nativeBounds.x }
        let localAnchorY = savedLocal.min { $0.nativeBounds.y < $1.nativeBounds.y }
        var orphanLocal: [(InputDisplayDescriptor, ScreenLayoutRect)] = []
        for descriptor in localDisplays {
            let key = try ScreenLayoutDisplayKey(device: localDevice, displayID: descriptor.id)
            if let old = existing[key] {
                existing[key] = try old.updating(name: descriptor.name, nativeBounds: descriptor.bounds)
                continue
            }
            let frame = try ScreenLayoutRect(
                x: (localAnchorX?.frame.minX ?? 0)
                    + descriptor.bounds.x - (localAnchorX?.nativeBounds.x ?? nativeMinX),
                y: (localAnchorY?.frame.minY ?? 0)
                    + descriptor.bounds.y - (localAnchorY?.nativeBounds.y ?? nativeMinY),
                width: descriptor.bounds.width,
                height: descriptor.bounds.height
            )
            let display = try ScreenLayoutDisplay(
                key: key,
                name: descriptor.name,
                role: .local,
                frame: frame,
                nativeBounds: descriptor.bounds
            )
            if overlapsAny(display.frame, in: Array(existing.values)) {
                orphanLocal.append((descriptor, try ScreenLayoutRect(
                    x: 0, y: 0, width: descriptor.bounds.width, height: descriptor.bounds.height
                )))
            } else {
                existing[key] = display
            }
        }
        generation &+= 1

        for (index, peer) in peers.enumerated() {
            let peerSaved = existing.values.filter { $0.key.deviceFingerprint == peer.device.fingerprint }
            let peerMinX = peer.displays.map(\.bounds.x).min() ?? 0
            let peerMinY = peer.displays.map(\.bounds.y).min() ?? 0
            let savedAnchorX = peerSaved.min { $0.nativeBounds.x < $1.nativeBounds.x }
            let savedAnchorY = peerSaved.min { $0.nativeBounds.y < $1.nativeBounds.y }
            var missing: [(InputDisplayDescriptor, ScreenLayoutRect)] = []
            for descriptor in peer.displays {
                let key = try ScreenLayoutDisplayKey(device: peer.device, displayID: descriptor.id)
                if let old = existing[key] {
                    existing[key] = try old.updating(name: descriptor.name, nativeBounds: descriptor.bounds)
                    continue
                }
                let relative = try ScreenLayoutRect(
                    x: descriptor.bounds.x - peerMinX,
                    y: descriptor.bounds.y - peerMinY,
                    width: descriptor.bounds.width,
                    height: descriptor.bounds.height
                )
                if peerSaved.isEmpty {
                    missing.append((descriptor, relative))
                } else {
                    let frame = try ScreenLayoutRect(
                        x: (savedAnchorX?.frame.minX ?? 0)
                            + descriptor.bounds.x - (savedAnchorX?.nativeBounds.x ?? peerMinX),
                        y: (savedAnchorY?.frame.minY ?? 0)
                            + descriptor.bounds.y - (savedAnchorY?.nativeBounds.y ?? peerMinY),
                        width: descriptor.bounds.width,
                        height: descriptor.bounds.height
                    )
                    let display = try ScreenLayoutDisplay(
                        key: key,
                        name: descriptor.name,
                        role: .remote,
                        frame: frame,
                        nativeBounds: descriptor.bounds
                    )
                    if overlapsAny(frame, in: Array(existing.values)) {
                        missing.append((descriptor, try ScreenLayoutRect(
                            x: 0, y: 0, width: descriptor.bounds.width, height: descriptor.bounds.height
                        )))
                    } else {
                        existing[key] = display
                    }
                }
            }
            if !missing.isEmpty {
                let anchorKey = anchor.flatMap { existing[$0] }?.key
                    ?? existing.values.filter(\.isLocal).min { $0.key < $1.key }?.key
                    ?? existing.values.min { $0.key < $1.key }?.key
                guard let anchorKey, let anchorDisplay = existing[anchorKey] else {
                    throw ScreenLayoutError.noAvailablePlacement
                }
                let side = index == 0 ? preferredSide : nil
                let avoided = nativeOccupiedSides(of: anchorDisplay, localDisplays: localDisplays)
                let extent = existing.values.filter { currentKeys.contains($0.key) }
                guard let offset = place(
                    relative: missing.map(\.1),
                    among: Array(existing.values),
                    anchor: anchorDisplay.frame,
                    preferred: side,
                    avoided: avoided,
                    extent: Array(extent)
                ) else {
                    throw ScreenLayoutError.noAvailablePlacement
                }
                for (descriptor, relative) in missing {
                    let key = try ScreenLayoutDisplayKey(device: peer.device, displayID: descriptor.id)
                    let frame = try relative.translated(dx: offset.dx, dy: offset.dy)
                    existing[key] = try ScreenLayoutDisplay(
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

        if !orphanLocal.isEmpty {
            let anchorDisplay = existing.values.filter(\.isLocal).min { $0.key < $1.key }
                ?? existing.values.min { $0.key < $1.key }
            let extent = existing.values.filter { currentKeys.contains($0.key) }
            guard let anchorDisplay,
                  let offset = place(
                    relative: orphanLocal.map(\.1),
                    among: Array(existing.values),
                    anchor: anchorDisplay.frame,
                    preferred: preferredSide,
                    avoided: [],
                    extent: Array(extent)
                  ) else {
                throw ScreenLayoutError.noAvailablePlacement
            }
            for (descriptor, relative) in orphanLocal {
                let key = try ScreenLayoutDisplayKey(device: localDevice, displayID: descriptor.id)
                let frame = try relative.translated(dx: offset.dx, dy: offset.dy)
                existing[key] = try ScreenLayoutDisplay(
                    key: key,
                    name: descriptor.name,
                    role: .local,
                    frame: frame,
                    nativeBounds: descriptor.bounds
                )
            }
        }

        return try ScreenLayout(
            localDevice: localDevice,
            displays: Array(existing.values),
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

import Foundation

/// The dragged corner, or the centre for a discrete scale change.
public enum ScreenLayoutResizeHandle: CaseIterable, Hashable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight, center
}

extension ScreenLayoutDisplay {
    /// The uniform layout multiplier is already encoded by frame and nativeBounds.
    /// Leave non-uniform or out-of-range legacy frames out of the editor's scale.
    public var layoutScale: Double {
        let rounded = (scaleX * 100).rounded() / 100
        guard ScreenLayout.editableScales.contains(rounded),
              abs(scaleX - rounded) < 1e-8, abs(scaleY - rounded) < 1e-8 else { return 1 }
        return rounded
    }
}

extension ScreenLayout {
    public static let editableScales = 0.5...2.0

    /// Resizes a whole computer in the shared plane, without changing any injection bounds.
    /// Each connected set of neighbours keeps its internal positions. Pin the largest
    /// contact and slide the other sets with their contacts (e.g. resizing B in A-B-C).
    public func resizingDevice(
        _ device: String, scale: Double, handle: ScreenLayoutResizeHandle = .center,
        ignoring unavailable: Set<ScreenLayoutDisplayKey> = []
    ) throws -> ScreenLayout {
        guard Self.editableScales.contains(scale) else { throw ScreenLayoutGeometryError.outOfRange }
        let visible = displays.filter { !unavailable.contains($0.key) }
        guard let first = visible.first(where: { $0.deviceFingerprint == device }) else {
            throw ScreenLayoutError.noAvailablePlacement
        }
        let value = (scale * 100).rounded() / 100
        let ratioX = value / first.scaleX
        let ratioY = value / first.scaleY
        if abs(ratioX - 1) < 1e-8, abs(ratioY - 1) < 1e-8 { return self }

        let links = allSeams().filter {
            $0.source.deviceFingerprint != $0.target.deviceFingerprint &&
                !unavailable.contains($0.source) && !unavailable.contains($0.target)
        }
        let contacts = links.filter { $0.source.deviceFingerprint == device }
            .sorted { $0.overlap.length > $1.overlap.length }
        guard let main = contacts.first else { throw ScreenLayoutError.noAvailablePlacement }
        let pivot = try resizePivot(main, handle: handle)
        var shifts: [String: InputAnchor] = [:]
        var retained: [ScreenLayoutSeam] = []
        for contact in contacts where shifts[contact.target.deviceFingerprint] == nil {
            let point = try resizePivot(contact, handle: handle)
            let shift = InputAnchor(x: (point.x - pivot.x) * (ratioX - 1),
                                    y: (point.y - pivot.y) * (ratioY - 1))
            retained.append(contact)
            var pending = [contact.target.deviceFingerprint]
            while let next = pending.popLast() {
                if shifts[next] != nil { continue }
                shifts[next] = shift
                for link in links where link.source.deviceFingerprint == next && link.target.deviceFingerprint != device {
                    pending.append(link.target.deviceFingerprint)
                }
            }
        }
        var result = try visible.map { display -> ScreenLayoutDisplay in
            let rect = display.frame
            if display.deviceFingerprint == device {
                return try display.withFrame(ScreenLayoutRect(
                    x: pivot.x + (rect.x - pivot.x) * ratioX, y: pivot.y + (rect.y - pivot.y) * ratioY,
                    width: display.nativeBounds.width * value, height: display.nativeBounds.height * value
                ))
            }
            guard let shift = shifts[display.deviceFingerprint] else { return display }
            return try display.withFrame(rect.translated(dx: shift.x, dy: shift.y))
        }
        // As with a move, stale offline placements must not block a visible edit.
        let offline = Dictionary(grouping: displays.filter { unavailable.contains($0.key) }, by: \.deviceFingerprint)
        for group in offline.values where !group.contains(where: { old in
            result.contains { $0.frame.intersects(old.frame) }
        }) {
            result.append(contentsOf: group)
        }
        let updated = try updatingDisplays(result)
        guard retained.allSatisfy({ updated.seam(between: $0.source, and: $0.target)?.sourceEdge == $0.sourceEdge }) else {
            throw ScreenLayoutError.noAvailablePlacement
        }
        return updated
    }

    private func resizePivot(_ seam: ScreenLayoutSeam, handle: ScreenLayoutResizeHandle) throws -> InputAnchor {
        guard let rect = display(seam.source)?.frame else { throw ScreenLayoutError.unknownDisplay(seam.source) }
        let source = seam.sourceSpan
        let target = seam.targetSpan
        let tolerance = ScreenLayoutLimits.contactTolerance
        let along: Double
        if abs(source.middle - target.middle) <= tolerance {
            along = source.middle
        } else if abs(source.lower - target.lower) <= tolerance {
            along = source.lower
        } else if abs(source.upper - target.upper) <= tolerance {
            along = source.upper
        } else if handle == .center {
            along = seam.overlap.middle
        } else {
            let fromStart = seam.sourceEdge.isVertical
                ? handle == .topLeft || handle == .topRight
                : handle == .topLeft || handle == .bottomLeft
            along = fromStart ? seam.overlap.upper : seam.overlap.lower
        }
        switch seam.sourceEdge {
        case .left: return InputAnchor(x: rect.minX, y: along)
        case .right: return InputAnchor(x: rect.maxX, y: along)
        case .above: return InputAnchor(x: along, y: rect.minY)
        case .below: return InputAnchor(x: along, y: rect.maxY)
        }
    }
}

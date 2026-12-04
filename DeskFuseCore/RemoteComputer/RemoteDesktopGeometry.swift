import Foundation

public struct RemoteDesktopGeometry: Sendable {
    private let display: InputDisplayBounds
    private let content: CGRect
    private let generation: UInt64

    public init?(displayBounds: CGRect, encodedSize: CGSize, viewerSize: CGSize, generation: UInt64) {
        guard let display = try? InputDisplayBounds(
            x: displayBounds.origin.x, y: displayBounds.origin.y,
            width: displayBounds.size.width, height: displayBounds.size.height
        ), [encodedSize.width, encodedSize.height, viewerSize.width, viewerSize.height]
            .allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }

        let widthScale = viewerSize.width / encodedSize.width
        let heightScale = viewerSize.height / encodedSize.height
        let scale = min(widthScale, heightScale)
        guard scale.isFinite, scale > 0 else { return nil }

        let width = widthScale <= heightScale ? viewerSize.width : min(viewerSize.width, encodedSize.width * scale)
        let height = heightScale <= widthScale ? viewerSize.height : min(viewerSize.height, encodedSize.height * scale)
        let content = CGRect(x: (viewerSize.width - width) / 2, y: (viewerSize.height - height) / 2,
                             width: width, height: height)
        guard content.minX < content.maxX, content.minY < content.maxY else { return nil }

        self.display = display
        self.content = content
        self.generation = generation
    }

    public func anchor(at point: CGPoint, generation: UInt64) -> InputAnchor? {
        guard generation == self.generation,
              point.x >= content.minX, point.x < content.maxX,
              point.y >= content.minY, point.y < content.maxY else { return nil }

        let horizontal = (point.x - content.minX) / content.width
        let vertical = (point.y - content.minY) / content.height
        return display.clamped(InputAnchor(x: display.x + horizontal * display.width,
                                           y: display.y + vertical * display.height))
    }
}

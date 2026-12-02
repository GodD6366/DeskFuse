import CoreGraphics
import DeskFuseCore

public enum MousePhotoModel: String, CaseIterable, Sendable {
    case g502Lightspeed = "g502-lightspeed"
    case mxMaster3 = "mx-master-3"
    case mxMaster4 = "mx-master-4"

    public init?(name: String) {
        let name = name.lowercased()
        if name.contains("g502 lightspeed") { self = .g502Lightspeed }
        else if name.contains("mx master 3") { self = .mxMaster3 }
        else if name.contains("mx master 4") { self = .mxMaster4 }
        else { return nil }
    }

    public static func receiverLabel(vendor: UInt16, product: UInt16) -> String? {
        vendor == 0x046D && product == 0xC539 ? "G502 LIGHTSPEED 接收器" : nil
    }

    public enum Angle: String, CaseIterable, Sendable { case top, side }

    public enum CanvasMode: String, CaseIterable, Hashable, Sendable {
        case side, top, layout

        public var title: String {
            switch self {
            case .side: "侧面"
            case .top: "顶部"
            case .layout: "按钮布局"
            }
        }
    }

    public static let schematicSize = CGSize(width: 260, height: 420)

    public static func availableModes(for model: MousePhotoModel?) -> [CanvasMode] {
        model == nil ? [.layout] : [.side, .top, .layout]
    }

    public static func defaultMode(for model: MousePhotoModel?) -> CanvasMode {
        model == nil ? .layout : .top
    }

    public enum MappingState: Equatable, Sendable {
        case original, active, disabled, waitingForInputAccess, hardwareUnavailable

        public var allowsNewMapping: Bool { self != .hardwareUnavailable }
        public var reflectsAppliedMapping: Bool { self == .active }
    }

    public struct Control: Identifiable, Equatable, Sendable {
        public let id: UInt16
        public let title: String
        public let standard: Bool

        init(_ id: UInt16, _ title: String, standard: Bool = false) {
            self.id = id
            self.title = title
            self.standard = standard
        }

        public func mappingState(configured: Bool, standardEnabled: Bool, standardActive: Bool) -> MappingState {
            guard standard else { return .hardwareUnavailable }
            guard configured else { return .original }
            guard standardEnabled else { return .disabled }
            return standardActive ? .active : .waitingForInputAccess
        }
    }

    public struct Pin: Identifiable, Equatable, Sendable {
        public let controls: [Control]
        public let anchor: CGPoint
        public let left: Bool
        public var id: UInt16 { controls[0].id }

        fileprivate init(_ controls: [Control], _ x: CGFloat, _ y: CGFloat, left: Bool) {
            self.controls = controls
            anchor = CGPoint(x: x, y: y)
            self.left = left
        }

        public func point(in photo: CGRect) -> CGPoint {
            CGPoint(x: photo.minX + anchor.x * photo.width, y: photo.minY + anchor.y * photo.height)
        }
    }

    public static let standardControls: [Control] = [
        .init(StandardMouseControl.primaryID, "左键", standard: true), .init(1, "右键", standard: true),
        .init(2, "滚轮按下", standard: true), .init(3, "后退侧键", standard: true),
        .init(4, "前进侧键", standard: true),
    ]

    public var photoSize: CGSize {
        self == .g502Lightspeed ? CGSize(width: 1384, height: 1038) : CGSize(width: 2400, height: 2061)
    }

    public func imageName(_ angle: Angle) -> String {
        "\(self == .mxMaster4 ? Self.mxMaster3.rawValue : rawValue)-\(angle.rawValue)"
    }

    public static func fittedPhoto(in frame: CGRect, source: CGSize) -> CGRect {
        let scale = min(frame.width / source.width, frame.height / source.height)
        let size = CGSize(width: source.width * scale, height: source.height * scale)
        return CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    public func pins(_ angle: Angle) -> [Pin] {
        let standard = Self.standardControls
        if self != .g502Lightspeed {
            switch angle {
            case .top:
                return [
                    Pin([standard[0]], 0.46, 0.16, left: true),
                    Pin([standard[2]], 0.56, 0.23, left: true),
                    Pin([standard[1]], 0.65, 0.18, left: false),
                    Pin([.init(0xC4, "滚轮模式切换键")], 0.56, 0.40, left: false),
                ]
            case .side:
                return [
                    Pin([standard[4]], 0.47, 0.485, left: true),
                    Pin([standard[3]], 0.58, 0.445, left: false),
                    Pin([.init(0xC3, "拇指手势键")], 0.61, 0.685, left: false),
                ]
            }
        }
        func pin(_ controls: [Control], _ x: CGFloat, _ y: CGFloat, left: Bool) -> Pin {
            Pin(controls, x / photoSize.width, y / photoSize.height, left: left)
        }
        switch angle {
        case .top:
            return [
                pin([standard[0]], 615, 190, left: true),
                pin([.init(215, "DPI + · G8")], 515, 240, left: true),
                pin([.init(214, "DPI − · G7")], 515, 325, left: true),
                pin([standard[1]], 850, 205, left: false),
                pin([standard[2], .init(217, "滚轮左拨"), .init(218, "滚轮右拨")], 735, 270, left: false),
                pin([.init(216, "顶部 G9")], 740, 490, left: false),
            ]
        case .side:
            return [
                pin([standard[4]], 630, 515, left: true),
                pin([.init(213, "拇指键 · G6")], 540, 620, left: true),
                pin([standard[3]], 840, 480, left: false),
            ]
        }
    }

    /// Unified top-down schematic layout showing every control at once,
    /// used both for the "按钮布局" view on recognized mice and as the
    /// primary visual canvas for generic or disconnected mice.
    public static func schematicPins(for model: MousePhotoModel?) -> [Pin] {
        let standard = Self.standardControls
        switch model {
        case .none:
            return [
                Pin([standard[0]], 0.27, 0.165, left: true),
                Pin([standard[4]], 0.125, 0.455, left: true),
                Pin([standard[3]], 0.115, 0.585, left: true),
                Pin([standard[1]], 0.73, 0.165, left: false),
                Pin([standard[2]], 0.50, 0.255, left: false),
            ]
        case .mxMaster3, .mxMaster4:
            return [
                Pin([standard[0]], 0.27, 0.155, left: true),
                Pin([standard[4]], 0.125, 0.445, left: true),
                Pin([standard[3]], 0.115, 0.565, left: true),
                Pin([.init(0xC3, "拇指手势键")], 0.105, 0.695, left: true),
                Pin([standard[1]], 0.73, 0.155, left: false),
                Pin([standard[2]], 0.50, 0.245, left: false),
                Pin([.init(0xC4, "滚轮模式切换键")], 0.50, 0.37, left: false),
            ]
        case .g502Lightspeed:
            return [
                Pin([standard[0]], 0.27, 0.145, left: true),
                Pin([.init(215, "DPI + · G8")], 0.17, 0.265, left: true),
                Pin([.init(214, "DPI − · G7")], 0.155, 0.38, left: true),
                Pin([standard[4]], 0.13, 0.495, left: true),
                Pin([standard[3]], 0.115, 0.615, left: true),
                Pin([.init(213, "拇指键 · G6")], 0.105, 0.74, left: true),
                Pin([standard[1]], 0.73, 0.145, left: false),
                Pin([standard[2], .init(217, "滚轮左拨"), .init(218, "滚轮右拨")], 0.50, 0.245, left: false),
                Pin([.init(216, "顶部 G9")], 0.50, 0.39, left: false),
            ]
        }
    }
}

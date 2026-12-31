import AVFoundation
import SwiftUI
import UIKit

/// The canvas is exactly the video rectangle. UIKit converts gestures through the zoom transform.
struct DesktopCanvas: UIViewRepresentable {
    @ObservedObject var desktop: MobileDesktop

    func makeUIView(context: Context) -> ZoomView { ZoomView(desktop: desktop) }

    func updateUIView(_ view: ZoomView, context: Context) {
        view.update(size: desktop.logicalSize, operating: desktop.operating)
    }

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        private let desktop: MobileDesktop
        private let picture = UIView()
        private var sourceSize: CGSize = .zero
        private var viewport: CGSize = .zero
        private var dragPoint: CGPoint?

        init(desktop: MobileDesktop) {
            self.desktop = desktop
            super.init(frame: .zero)
            delegate = self
            backgroundColor = .black
            contentInsetAdjustmentBehavior = .never
            maximumZoomScale = 5
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            panGestureRecognizer.maximumNumberOfTouches = 1
            picture.isMultipleTouchEnabled = true
            addSubview(picture)
            picture.layer.addSublayer(desktop.video)

            let tap = UITapGestureRecognizer(target: self, action: #selector(click(_:)))
            let double = UITapGestureRecognizer(target: self, action: #selector(click(_:)))
            double.numberOfTapsRequired = 2
            let right = UITapGestureRecognizer(target: self, action: #selector(click(_:)))
            right.numberOfTouchesRequired = 2
            tap.require(toFail: double)
            tap.require(toFail: right)
            let press = UILongPressGestureRecognizer(target: self, action: #selector(drag(_:)))
            press.minimumPressDuration = 0.38
            panGestureRecognizer.require(toFail: press)
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(wheel(_:)))
            scroll.minimumNumberOfTouches = 2
            scroll.maximumNumberOfTouches = 2
            for gesture in [tap, double, right, press, scroll] as [UIGestureRecognizer] {
                picture.addGestureRecognizer(gesture)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func update(size: CGSize, operating: Bool) {
            if !operating { dragPoint = nil }
            guard sourceSize != size else { return }
            sourceSize = size
            viewport = .zero
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let size = bounds.size
            guard size != viewport, size.width > 0, size.height > 0 else { return }
            viewport = size
            finishDrag()
            setZoomScale(1, animated: false)
            guard sourceSize.width > 0, sourceSize.height > 0 else {
                picture.frame = .zero
                return
            }
            let scale = min(size.width / sourceSize.width, size.height / sourceSize.height)
            let fitted = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
            picture.frame = CGRect(origin: .zero, size: fitted)
            contentSize = fitted
            centerPicture()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            desktop.video.frame = picture.bounds
            CATransaction.commit()
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerPicture() }

        private func centerPicture() {
            picture.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                     y: max(bounds.height, contentSize.height) / 2)
        }

        private func normalized(_ gesture: UIGestureRecognizer, clamp: Bool = false) -> CGPoint? {
            let point = gesture.location(in: picture)
            let rect = picture.bounds
            guard desktop.operating, rect.width > 0, rect.height > 0,
                  point.x.isFinite, point.y.isFinite, clamp || rect.contains(point) else { return nil }
            return CGPoint(x: min(1, max(0, point.x / rect.width)), y: min(1, max(0, point.y / rect.height)))
        }

        @objc private func click(_ gesture: UITapGestureRecognizer) {
            if !desktop.operating, gesture.numberOfTapsRequired == 2 {
                setZoomScale(zoomScale > 1 ? 1 : 2, animated: true)
                return
            }
            guard let point = normalized(gesture) else { return }
            let button: UInt8 = gesture.numberOfTouchesRequired == 2 ? 1 : 0
            for count in 1...gesture.numberOfTapsRequired {
                desktop.mouse(at: point, action: .down, button: button, count: UInt8(count))
                desktop.mouse(at: point, action: .up, button: button, count: UInt8(count))
            }
        }

        @objc private func drag(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                guard let point = normalized(gesture) else { return }
                dragPoint = point
                desktop.mouse(at: point, action: .down)
            case .changed:
                guard dragPoint != nil, let point = normalized(gesture, clamp: true) else { return }
                dragPoint = point
                desktop.mouse(at: point, action: .drag)
            default:
                finishDrag()
            }
        }

        private func finishDrag() {
            if let dragPoint { desktop.mouse(at: dragPoint, action: .up) }
            dragPoint = nil
        }

        @objc private func wheel(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .began || gesture.state == .changed,
                  let point = normalized(gesture), !isZooming else { return }
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            desktop.scroll(at: point, delta: delta)
        }
    }
}

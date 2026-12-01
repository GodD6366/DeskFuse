import DeskFuseAppSupport
import SwiftUI

extension View {
    func historyInfiniteScroll(
        _ request: HistoryPagination.Request?,
        axis: Axis = .vertical,
        load: @escaping @MainActor (HistoryPagination.Request) async -> Void
    ) -> some View {
        overlay {
            GeometryReader { proxy in
                let space = NamedCoordinateSpace.scrollView(axis: axis)
                let viewport = proxy.bounds(of: space) ?? .zero
                let distance = axis == .vertical ? proxy.size.height - viewport.maxY : proxy.size.width - viewport.maxX
                let viewportLength = axis == .vertical ? viewport.height : viewport.width
                let trigger = HistoryPagination.trigger(request, distance: distance, viewportLength: viewportLength)

                Color.clear.onChange(of: trigger, initial: true) { _, request in
                    guard let request else { return }
                    Task { await load(request) }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

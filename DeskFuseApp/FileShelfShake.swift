import AppKit

struct FileShelfShake {
    private static let requiredStrokes = 3 * 2 // Out and back per shake.
    private static let minimumTravel: CGFloat = 24
    private static let maximumGap: TimeInterval = 0.25
    private static let gestureWindow: TimeInterval = 0.8

    private var originCount: Int?
    private var extreme: CGFloat?
    private var direction = 0
    private var strokes: [TimeInterval] = []

    mutating func begin(pasteboardCount: Int) {
        self = Self()
        originCount = pasteboardCount
    }

    mutating func sample(x: CGFloat, time: TimeInterval, pasteboardCount: Int, hasFiles: @autoclosure () -> Bool) -> Bool {
        guard let originCount, pasteboardCount != originCount else { return false }
        guard let extreme else { self.extreme = x; return false }
        if let last = strokes.last, time - last > Self.maximumGap {
            strokes.removeAll(keepingCapacity: true)
            direction = 0
        }
        let movement = x - extreme
        let sign = movement > 0 ? 1 : -1
        if direction == sign { self.extreme = x; return false }
        guard abs(movement) >= Self.minimumTravel else { return false }
        direction = sign
        self.extreme = x
        strokes.removeAll { time - $0 > Self.gestureWindow }
        strokes.append(time)
        guard strokes.count >= Self.requiredStrokes else { return false }
        self = Self()
        return hasFiles()
    }
}

@MainActor
final class FileShelfShakeMonitor {
    private var local: Any?
    private var global: Any?
    private var shake = FileShelfShake()
    private let board = NSPasteboard(name: .drag)
    private let ignore: (NSWindow?) -> Bool
    private let reveal: () -> Void

    init(ignore: @escaping (NSWindow?) -> Bool, reveal: @escaping () -> Void) {
        self.ignore = ignore
        self.reveal = reveal
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
    }

    isolated deinit {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
    }

    private func observe(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if ignore(event.window) { shake = FileShelfShake() }
            else { shake.begin(pasteboardCount: board.changeCount) }
        case .leftMouseDragged:
            if shake.sample(x: NSEvent.mouseLocation.x, time: event.timestamp, pasteboardCount: board.changeCount,
                            hasFiles: board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])) {
                reveal()
            }
        default: shake = FileShelfShake()
        }
    }
}

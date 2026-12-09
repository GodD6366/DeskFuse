import AppKit

struct FileShelfShake {
    private var originCount: Int?
    private var extreme: CGFloat?
    private var direction = 0
    private var turns: [TimeInterval] = []

    mutating func begin(pasteboardCount: Int) {
        self = Self()
        originCount = pasteboardCount
    }

    mutating func sample(x: CGFloat, time: TimeInterval, pasteboardCount: Int, hasFiles: @autoclosure () -> Bool) -> Bool {
        guard let originCount, pasteboardCount != originCount else { return false }
        guard let extreme else { self.extreme = x; return false }
        let movement = x - extreme
        let sign = movement > 0 ? 1 : -1
        if direction == sign { self.extreme = x; return false }
        guard abs(movement) >= 8 else { return false }
        if direction != 0 {
            turns.removeAll { time - $0 > 0.8 }
            turns.append(time)
        }
        direction = sign
        self.extreme = x
        guard turns.count >= 3 else { return false }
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

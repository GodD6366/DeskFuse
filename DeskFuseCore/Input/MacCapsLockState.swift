import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.hidsystem
import Synchronization

/// IOHIDSystem owns the Caps Lock latch. A Quartz `.flagsChanged` event updates
/// the flags applications see but, verified on macOS 27, does not toggle this
/// latch. Capture uses the same connection to undo a toggle that happened before
/// a session-level fallback tap could consume the physical event, and the input
/// sink uses it to make an injected Caps press actually latch on the target.
public enum MacCapsLockState {
    private static let connection = Connection()
    private static let lock = Mutex<Void>(())

    public static var isOn: Bool? {
        connection.flatMap { api in lock.withLock { _ in api.read() } }
    }

    static var currentLatch: Bool {
        isOn ?? CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift)
    }

    @discardableResult
    public static func set(_ on: Bool) -> Bool {
        guard let connection else { return false }
        return lock.withLock { _ in connection.write(on) }
    }

    static func postPhysicalEdge(down: Bool) -> Bool {
        guard let connection else { return false }
        return lock.withLock { _ in connection.postPhysicalEdge(down: down) }
    }
}

private final class Connection: @unchecked Sendable {
    private typealias GetLockFn = @convention(c) (io_connect_t, Int32, UnsafeMutablePointer<DarwinBoolean>) -> Int32
    private typealias SetLockFn = @convention(c) (io_connect_t, Int32, DarwinBoolean) -> Int32
    private static let capsLockSelector: Int32 = 1 // kIOHIDCapsLockState

    private let connect: io_connect_t
    private let getLock: GetLockFn
    private let setLock: SetLockFn

    init?() {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let getSymbol = dlsym(rtldDefault, "IOHIDGetModifierLockState"),
              let setSymbol = dlsym(rtldDefault, "IOHIDSetModifierLockState") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        var connection: io_connect_t = 0
        let status = IOServiceOpen(service, mach_task_self_, 1, &connection)
        IOObjectRelease(service)
        guard status == KERN_SUCCESS else { return nil }
        connect = connection
        getLock = unsafeBitCast(getSymbol, to: GetLockFn.self)
        setLock = unsafeBitCast(setSymbol, to: SetLockFn.self)
    }

    func read() -> Bool? {
        var value = DarwinBoolean(false)
        return getLock(connect, Self.capsLockSelector, &value) == KERN_SUCCESS ? value.boolValue : nil
    }

    func write(_ on: Bool) -> Bool {
        setLock(connect, Self.capsLockSelector, DarwinBoolean(on)) == KERN_SUCCESS
    }

    func postPhysicalEdge(down: Bool) -> Bool {
        var data = NXEventData()
        data.compound.subType = Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS)
        data.compound.misc.L.0 = Int32(NX_KEYTYPE_CAPS_LOCK << 16 | (down ? NX_KEYDOWN : NX_KEYUP) << 8)
        return IOHIDPostEvent(connect, UInt32(NX_SYSDEFINED), IOGPoint(), &data, UInt32(kNXEventDataVersion), 0, 0) == KERN_SUCCESS
    }

}

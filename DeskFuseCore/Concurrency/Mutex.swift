import os

/// macOS 14-compatible mutex backed by `OSAllocatedUnfairLock` (macOS 13+).
///
/// Mirrors the `Synchronization.Mutex` surface used across DeskFuse so targets
/// do not link `libswiftSynchronization.dylib` (which requires macOS 15+).
public struct Mutex<Value>: ~Copyable, @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Value>

    public init(_ initialValue: consuming Value) {
        self.lock = OSAllocatedUnfairLock(uncheckedState: initialValue)
    }

    @discardableResult
    public borrowing func withLock<Result>(
        _ body: (inout Value) throws -> Result
    ) rethrows -> Result {
        try lock.withLockUnchecked(body)
    }

    @discardableResult
    public borrowing func withLockIfAvailable<Result>(
        _ body: (inout Value) throws -> Result
    ) rethrows -> Result? {
        try lock.withLockIfAvailableUnchecked(body)
    }
}

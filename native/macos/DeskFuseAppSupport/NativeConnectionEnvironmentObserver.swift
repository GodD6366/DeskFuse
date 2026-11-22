import AppKit
import Foundation

/// Construction is inert. Sleep and user-session changes retire connections;
/// resuming only permits a fresh authenticated connection, never an old lease.
@MainActor
public final class NativeConnectionEnvironmentObserver {
    public enum Block: Hashable, Sendable { case sleep, inactiveSession, lockedScreen }
    private let changed: @MainActor (Set<Block>) -> Void
    private var workspaceTokens: [NSObjectProtocol] = []
    private var distributedTokens: [NSObjectProtocol] = []
    private var blocks: Set<Block> = []
    private var generation: UInt64 = 0
    private var started = false

    public init(changed: @escaping @MainActor (Set<Block>) -> Void) {
        self.changed = changed
    }

    public func start() {
        guard !started else { return }
        started = true
        generation &+= 1
        let epoch = generation
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, block, adding) in [
            (NSWorkspace.willSleepNotification, Block.sleep, true),
            (NSWorkspace.didWakeNotification, Block.sleep, false),
            (NSWorkspace.sessionDidResignActiveNotification, Block.inactiveSession, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, Block.inactiveSession, false),
        ] {
            workspaceTokens.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // OperationQueue.main delivers synchronously on the main
                // thread. Do not enqueue retirement behind another UI task.
                MainActor.assumeIsolated {
                    self?.update(block, adding: adding, epoch: epoch)
                }
            })
        }
        let distributed = DistributedNotificationCenter.default()
        for (name, adding) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            distributedTokens.append(distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.update(.lockedScreen, adding: adding, epoch: epoch)
                }
            })
        }
    }

    public func stop() {
        guard started else { return }
        started = false
        generation &+= 1
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceTokens.forEach { workspace.removeObserver($0) }
        workspaceTokens.removeAll()
        let distributed = DistributedNotificationCenter.default()
        distributedTokens.forEach { distributed.removeObserver($0) }
        distributedTokens.removeAll()
        blocks.removeAll()
    }

    private func update(_ block: Block, adding: Bool, epoch: UInt64) {
        guard started, epoch == generation else { return }
        let old = blocks
        if adding { blocks.insert(block) } else { blocks.remove(block) }
        guard old != blocks else { return }
        changed(blocks)
    }
}

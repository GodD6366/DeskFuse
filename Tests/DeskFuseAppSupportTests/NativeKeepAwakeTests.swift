import DeskFuseCore
import Foundation
import Testing
@testable import DeskFuseAppSupport

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct NativeKeepAwakeTests {
    @Test(arguments: [false, true])
    func automaticFollowsInputActivity(isController: Bool) {
        let assertions = Assertions()
        let keepAwake = makeController(assertions)
        keepAwake.updateInput(isControlling: isController, isBeingControlled: !isController)
        #expect(assertions.acquired == 0)

        keepAwake.select(.duringInput)
        keepAwake.updateInput(isControlling: isController, isBeingControlled: !isController)
        #expect(assertions.acquired == 1)
        #expect(assertions.released.isEmpty)

        keepAwake.updateInput(isControlling: false, isBeingControlled: false)
        #expect(assertions.released == [1])
        #expect(keepAwake.mode == .duringInput)

        keepAwake.updateInput(isControlling: isController, isBeingControlled: !isController)
        #expect(assertions.acquired == 2)
        keepAwake.select(.off)
        #expect(assertions.released == [1, 2])
    }

    @Test(arguments: [NativeKeepAwakeDuration.thirtyMinutes, .oneHour, .twoHours])
    func timerReleasesAtDeadline(duration: NativeKeepAwakeDuration) async throws {
        let assertions = Assertions()
        let clock = ManualClock()
        let keepAwake = makeController(assertions, clock: clock)
        let timedDelay: Duration? = switch duration {
        case .thirtyMinutes: .seconds(1_800)
        case .oneHour: .seconds(3_600)
        case .twoHours: .seconds(7_200)
        case .untilOff: nil
        }
        let expectedDelay = try #require(timedDelay)
        let start = clock.now
        defer { clock.advance(by: .seconds(8_000)) }
        var sleeps = clock.sleeps.makeAsyncIterator()
        var releases = assertions.releaseEvents.makeAsyncIterator()

        keepAwake.select(.manual(duration))
        let deadline = try #require(await sleeps.next())
        try #require(deadline == start.advanced(by: expectedDelay))
        keepAwake.updateInput(isControlling: true, isBeingControlled: false)
        keepAwake.updateInput(isControlling: false, isBeingControlled: false)
        clock.advance(by: expectedDelay - .seconds(1))
        #expect(assertions.acquired == 1)
        #expect(assertions.released.isEmpty)

        clock.advance(by: .seconds(1))
        #expect(await releases.next() == 1)
        #expect(keepAwake.mode == .off)
        #expect(assertions.released == [1])
    }

    @Test
    func manualUntilOffReleasesOnDisableAndDeinit() throws {
        let assertions = Assertions()
        var keepAwake: NativeKeepAwake? = makeController(assertions)
        try #require(keepAwake).select(.manual(.untilOff))
        #expect(assertions.acquired == 1)
        keepAwake?.select(.off)
        #expect(assertions.released == [1])

        keepAwake?.select(.manual(.untilOff))
        keepAwake = nil
        #expect(assertions.released == [1, 2])
    }

    @Test
    func legacyDurationAloneNeverEnablesPermanentWake() throws {
        let assertions = Assertions()
        var preferences = NativePreferences()
        #expect(!preferences.keepAwakeDuringInput)
        #expect(preferences.keepAwakeManualDuration == .thirtyMinutes)
        preferences.keepAwakeManualDuration = .untilOff

        func decodeLegacy(_ values: NativePreferences) throws -> NativePreferences {
            let data = try JSONEncoder().encode(values)
            var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            old.removeValue(forKey: "keepAwakeAlways")
            return try JSONDecoder().decode(NativePreferences.self, from: JSONSerialization.data(withJSONObject: old))
        }
        let restored = try decodeLegacy(preferences)
        let keepAwake = makeController(assertions)
        keepAwake.select(restored.keepAwakeMode)
        #expect(restored.keepAwakeManualDuration == .untilOff)
        #expect(keepAwake.mode == .off)
        #expect(assertions.acquired == 0)

        preferences.keepAwakeDuringInput = true
        let automatic = try decodeLegacy(preferences)
        keepAwake.select(automatic.keepAwakeMode)
        #expect(keepAwake.mode == .duringInput)
        #expect(assertions.acquired == 0)
    }

    @Test
    func oldPreferencesLeaveKeepAwakeOff() throws {
        let data = try JSONEncoder().encode(NativePreferences())
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "keepAwakeDuringInput")
        old.removeValue(forKey: "keepAwakeAlways")
        old.removeValue(forKey: "keepAwakeManualDuration")
        let decoded = try JSONDecoder().decode(NativePreferences.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.keepAwakeMode == .off)
        #expect(!decoded.keepAwakeDuringInput)
        #expect(decoded.keepAwakeManualDuration == .thirtyMinutes)
    }

    @Test func selectionsSurviveReopeningAndReplaceOneAnother() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let assertions = Assertions()
        let keepAwake = makeController(assertions)
        for mode in [NativeKeepAwake.Mode.manual(.untilOff), .duringInput, .manual(.untilOff), .off] {
            let store = NativePreferencesStore(directory: directory)
            var preferences = try await store.load()
            preferences.keepAwakeMode = mode
            try await store.save(preferences)
            await store.close()

            let reopened = NativePreferencesStore(directory: directory)
            let restored = try await reopened.load(requiringPersisted: true)
            await reopened.close()
            #expect(restored.keepAwakeMode == mode)
            #expect(restored.keepAwakeAlways == (mode == .manual(.untilOff)))
            #expect(restored.keepAwakeDuringInput == (mode == .duringInput))
            keepAwake.select(restored.keepAwakeMode)
            #expect(keepAwake.mode == mode)
            #expect(assertions.acquired - UInt32(assertions.released.count) == (mode == .manual(.untilOff) ? 1 : 0))
        }
        #expect(assertions.released == [1, 2])
    }

    private func makeController(_ assertions: Assertions, clock: ManualClock = ManualClock()) -> NativeKeepAwake {
        NativeKeepAwake(acquire: assertions.acquire, release: assertions.release,
                        now: { clock.now }, sleepUntil: { await clock.sleep(until: $0) })
    }
}

@MainActor
private final class ManualClock {
    let sleeps: AsyncStream<ContinuousClock.Instant>
    private let sleepEvents: AsyncStream<ContinuousClock.Instant>.Continuation
    private(set) var now: ContinuousClock.Instant = .now
    private var waits: [(deadline: ContinuousClock.Instant, wake: CheckedContinuation<Void, Never>)] = []

    init() {
        (sleeps, sleepEvents) = AsyncStream.makeStream()
    }

    func sleep(until deadline: ContinuousClock.Instant) async {
        sleepEvents.yield(deadline)
        guard deadline > now else { return }
        await withCheckedContinuation { continuation in
            waits.append((deadline, continuation))
        }
    }

    func advance(by duration: Duration) {
        now = now.advanced(by: duration)
        let due = waits.filter { $0.deadline <= now }
        waits.removeAll { $0.deadline <= now }
        for wait in due { wait.wake.resume() }
    }
}

private final class Assertions: Sendable {
    let releaseEvents: AsyncStream<UInt32>
    private let continuation: AsyncStream<UInt32>.Continuation
    private let acquiredCount = Mutex<UInt32>(0)
    private let releasedIDs = Mutex<[UInt32]>([])

    var acquired: UInt32 { acquiredCount.withLock { $0 } }
    var released: [UInt32] { releasedIDs.withLock { $0 } }

    init() {
        (releaseEvents, continuation) = AsyncStream.makeStream()
    }

    func acquire() -> UInt32 {
        acquiredCount.withLock { count in
            count += 1
            return count
        }
    }

    func release(_ id: UInt32) {
        releasedIDs.withLock { $0.append(id) }
        continuation.yield(id)
    }
}

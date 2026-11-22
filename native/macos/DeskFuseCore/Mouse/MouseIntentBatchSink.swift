import Foundation

/// A small immutable-snapshot bridge from MainActor configuration/foreground
/// observation to the dedicated input thread. No AppKit call or actor wait
/// occurs on that thread to resolve a hardware button.
public final class MouseIntentContext: @unchecked Sendable {
    private let lock = NSLock()
    private var profiles: [UUID: MouseProfile] = [:]
    private var bundleID: String?
    public init() {}
    public func install(_ profile: MouseProfile) throws {
        try profile.validate()
        try lock.withLock {
            guard profiles[profile.id] != nil || profiles.count < MouseProfileExchange.maximumProfiles else { throw MouseProfileError.capacity }
            if let previous = profiles[profile.id] {
                guard profile.version >= previous.version else { throw MouseProfileError.versionConflict }
                if profile.version == previous.version, try profile.digest() != previous.digest() { throw MouseProfileError.versionConflict }
            }
            profiles[profile.id] = profile
        }
    }
    public func setForegroundBundleID(_ value: String?) { lock.withLock { bundleID = value } }
    public func snapshot(for event: MouseIntentEvent) -> (profile: MouseProfile?, bundleID: String?) {
        lock.withLock {
            let profile = profiles[event.profileID]
            return (profile?.version == event.profileVersion ? profile : nil, bundleID)
        }
    }
}

/// Thread confined; sits in front of the existing native sink. Physical keys
/// and mapped buttons can overlap: a shared modifier is only released when
/// both owners release it. Failure falls through the native emergency path.
public final class MouseIntentBatchSink: InputBatchSink {
    private let sink: any InputBatchSink
    private let context: MouseIntentContext
    private var resolver = MouseIntentResolver()
    private var physicalHeld: Set<InputControl> = []
    private var mappedHeld: Set<InputControl> = []
    public init(sink: any InputBatchSink, context: MouseIntentContext) { self.sink = sink; self.context = context }
    public func apply(_ injections: [InputInjection]) throws {
        guard injections.count <= 1024 else { throw MacInputError.batchTooLarge }
        var nextResolver = resolver, physical = physicalHeld, mapped = mappedHeld
        var expanded: [InputInjection] = []
        for injection in injections {
            guard case let .semantic(semantic) = injection else { expanded.append(injection); continue }
            switch semantic {
            case let .mouseIntent(event):
                let snapshot = context.snapshot(for: event)
                // A missing version is a consumed no-op for this whole press.
                // A later sync cannot turn its Up into a different action.
                let profile: MouseProfile?
                if event.phase == .down, snapshot.profile == nil {
                    profile = try MouseProfile(id: event.profileID, version: event.profileVersion, name: "Unavailable", global: [])
                } else { profile = snapshot.profile }
                let effects = try nextResolver.resolve(event, profile: profile, targetBundleID: snapshot.bundleID, inputAllowed: true)
                for effect in effects {
                    switch effect {
                    case .workflow: throw MouseProfileError.permissionDenied // Requires a separate local workflow integration.
                    case let .input(value):
                        switch value {
                        case let .press(control):
                            mapped.insert(control)
                            if !physical.contains(control) { expanded.append(.semantic(value)) }
                        case let .release(control):
                            mapped.remove(control)
                            if !physical.contains(control) { expanded.append(.semantic(value)) }
                        default: expanded.append(.semantic(value))
                        }
                    }
                }
            case let .press(control):
                physical.insert(control)
                if !mapped.contains(control) { expanded.append(injection) }
            case let .release(control):
                physical.remove(control)
                if !mapped.contains(control) { expanded.append(injection) }
            default: expanded.append(injection)
            }
        }
        // The underlying sink tracks actually submitted controls for emergency
        // release. Keep the logical plan for a failure after partial posting.
        resolver = nextResolver; physicalHeld = physical; mappedHeld = mapped
        try sink.apply(expanded)
    }
    public func emergencyRelease() -> String? {
        _ = resolver.releaseAll(); physicalHeld.removeAll(); mappedHeld.removeAll()
        return sink.emergencyRelease()
    }
    public func fenceMotion() { sink.fenceMotion() }
}

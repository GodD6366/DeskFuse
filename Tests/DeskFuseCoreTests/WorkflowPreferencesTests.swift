import Foundation
import Testing
@testable import DeskFuseCore

struct WorkflowPreferencesTests {
    @Test func freshAndLegacyProfilesDefaultOffAndRememberExplicitChoices() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NativePreferencesStore(directory: directory)
        let fresh = try await store.load()
        #expect(!fresh.isFeatureEnabled(.workflows))

        let data = try JSONEncoder().encode(NativePreferences())
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "hasWorkflowPreference")
        try TransferDirectory(localURL: directory).atomicWrite(
            "preferences.json", data: JSONSerialization.data(withJSONObject: legacy)
        )
        var preferences = try await store.load(requiringPersisted: true)
        #expect(!preferences.isFeatureEnabled(.workflows))
        #expect(preferences.isFeatureEnabled(.clipboard))
        for enabled in [true, false, true] {
            preferences.setFeature(.workflows, enabled: enabled)
            try await store.save(preferences)
            preferences = try await store.load(requiringPersisted: true)
            #expect(preferences.isFeatureEnabled(.workflows) == enabled)
        }
        await store.close()
    }
}

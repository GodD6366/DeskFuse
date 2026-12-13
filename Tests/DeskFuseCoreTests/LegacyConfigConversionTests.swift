import DeskFuseCore
import Foundation
import Testing

struct LegacyConfigConversionTests {
    @Test func fileTransferSettingsCarryTheValidatedQuota() throws {
        let result = try LegacyConfigConverter().convert(
            artifact: .fileTransferSettings,
            data: Self.fileTransferSettings
        )
        #expect(result.activation == .readyForV2)
        let output = try #require(result.outputs.first)
        #expect(result.outputs.count == 1)
        #expect(output.relativePath.description == "Settings/preferences.json")
        #expect(output.finalMode == 0o600)
        let preferences = try JSONDecoder().decode(NativePreferences.self, from: output.data)
        #expect(preferences.transferPayloadBytes == 33_554_432)
    }

    @Test(arguments: [
        (
            #"{"z_unknown":1,"a_unknown":0}"#,
            "unexpected field a_unknown at $"
        ),
        (
            #"{"enabled":true}"#,
            "missing field cache_max_bytes at $"
        ),
        (
            #"{"enabled":1,"small_file_prefetch_enabled":false,"small_file_threshold_bytes":4096,"cache_max_bytes":33554432,"download_directory":"Downloads"}"#,
            "expected a boolean at $.enabled"
        ),
        (
            #"{"enabled":true,"small_file_prefetch_enabled":false,"small_file_threshold_bytes":false,"cache_max_bytes":33554432,"download_directory":"Downloads"}"#,
            "expected an integer at $.small_file_threshold_bytes"
        ),
    ])
    func fileTransferSettingsRejectInvalidFields(document: String, reason: String) throws {
        #expect(throws: MigrationError.unsupportedConversion(reason)) {
            try LegacyConfigConverter().convert(artifact: .fileTransferSettings, data: Data(document.utf8))
        }
    }

    private static let fileTransferSettings = Data(
        #"""
        {
          "enabled": true,
          "small_file_prefetch_enabled": false,
          "small_file_threshold_bytes": 4096,
          "cache_max_bytes": 33554432,
          "download_directory": "Downloads"
        }
        """#.utf8
    )
}
